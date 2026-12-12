//! In-process live bus for `clanker serve`.
//!
//! HTTP `/api/*` stays the command surface. The web UI watches this bus over
//! `GET /api/events` (SSE) instead of polling. Publishers are native: chat
//! send/receive, run start/end, mesh talk. A slow subscriber drops the oldest
//! queued event rather than blocking a sender.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("../util/log.zig");
const raw_http = @import("../util/raw_http.zig");

pub const Topic = enum { chat, mesh, arena, run, metrics, plugin };

pub const max_subs = 32;
pub const queue_cap = 64;
/// One bus event. `ck_publish` and `POST /api/live` cap the payload at half
/// of this (`host.plugin_publish_cap`) so the wrapped plugin envelope still
/// fits. The host copies the number rather than importing this module.
pub const event_cap = 8 * 1024;
/// The subscriber's idle tick: `idleTickSawHangup` waits this long on the
/// socket, and a readable edge without a hangup flag paces on the clock for
/// the same interval before looking again.
const idle_tick_ms: u32 = 50;
/// Ticks of silence before the SSE keepalive ping (15s at the tick period).
const idle_ping_ticks: u32 = 15_000 / idle_tick_ms;

const Slot = struct {
    used: bool = false,
    mask: u8 = 0,
    q: [queue_cap]Event = undefined,
    head: u16 = 0,
    tail: u16 = 0,
    dropped: u32 = 0,
    /// Whether the falling-behind warning has already fired for this
    /// subscriber's current backlog episode, so a stuck consumer warns once
    /// instead of once per dropped event. Reset by `take` when the queue
    /// drains, so a subscriber that falls behind again warns again.
    drop_warned: bool = false,
};

const Event = struct {
    topic: Topic = .chat,
    len: u16 = 0,
    bytes: [event_cap]u8 = undefined,
};

const Spin = struct {
    raw: std.atomic.Mutex = .unlocked,
    fn lock(self: *Spin) void {
        while (!self.raw.tryLock()) {
            std.Thread.yield() catch {};
        }
    }
    fn unlock(self: *Spin) void {
        self.raw.unlock();
    }
};

var mutex: Spin = .{};
var slots: [max_subs]Slot = @splat(.{});

fn topicBit(t: Topic) u8 {
    return @as(u8, 1) << @backingInt(t);
}

fn allTopics() u8 {
    return topicBit(.chat) | topicBit(.mesh) | topicBit(.arena) | topicBit(.run) | topicBit(.metrics) | topicBit(.plugin);
}

pub fn topicsFromTarget(target: []const u8) []const u8 {
    const qmark = std.mem.findScalar(u8, target, '?') orelse return "";
    var it = std.mem.splitScalar(u8, target[qmark + 1 ..], '&');
    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "topics=")) return pair["topics=".len..];
    }
    return "";
}

fn parseTopics(s: []const u8) u8 {
    if (s.len == 0) return allTopics();
    var mask: u8 = 0;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, p, "chat")) mask |= topicBit(.chat);
        if (std.mem.eql(u8, p, "mesh")) mask |= topicBit(.mesh);
        if (std.mem.eql(u8, p, "arena")) mask |= topicBit(.arena);
        if (std.mem.eql(u8, p, "run")) mask |= topicBit(.run);
        if (std.mem.eql(u8, p, "metrics")) mask |= topicBit(.metrics);
        if (std.mem.eql(u8, p, "plugin")) mask |= topicBit(.plugin);
    }
    return if (mask == 0) allTopics() else mask;
}

pub fn subscribe(mask: u8) ?usize {
    mutex.lock();
    defer mutex.unlock();
    for (&slots, 0..) |*slot, i| {
        if (slot.used) continue;
        slot.* = .{ .used = true, .mask = if (mask == 0) allTopics() else mask };
        return i;
    }
    return null;
}

fn unsubscribe(id: usize) void {
    if (id >= max_subs) return;
    mutex.lock();
    defer mutex.unlock();
    slots[id] = .{};
}

fn qLen(slot: *const Slot) u16 {
    return slot.tail -% slot.head;
}

pub fn publish(topic: Topic, json: []const u8) void {
    if (json.len == 0 or json.len > event_cap) return;
    const bit = topicBit(topic);
    mutex.lock();
    defer mutex.unlock();
    for (&slots, 0..) |*slot, i| {
        if (!slot.used) continue;
        if (slot.mask & bit == 0) continue;
        if (qLen(slot) >= queue_cap) {
            slot.head +%= 1;
            slot.dropped += 1;
            // A dropped event is data loss for the subscriber: the web UI
            // misses a chat line or a run update with no error anywhere. One
            // warn per falling-behind episode, not one per dropped event, so a
            // wedged consumer cannot flood the log.
            if (!slot.drop_warned) {
                slot.drop_warned = true;
                log.log(.warn, "live bus: subscriber {d} fell behind; {d} queued event(s) dropped so far (topic={s})", .{ i, slot.dropped, @tagName(topic) });
            }
        }
        const idx = slot.tail % queue_cap;
        slot.q[idx].topic = topic;
        slot.q[idx].len = @intCast(json.len);
        @memcpy(slot.q[idx].bytes[0..json.len], json);
        slot.tail +%= 1;
    }
}

pub const Taken = struct {
    topic: Topic,
    json: []const u8,
};

/// Frames as many queued events as fit in `out`, oldest first, and returns the
/// byte count (0 when the queue is empty). One lock acquisition and one
/// `write(2)` for the whole batch, where one `take` plus one `writeAll` per
/// event cost one of each per event.
///
/// The lock is held across the framing copies but not across the socket
/// write: by the time this returns the payload is already in `out`, and a
/// publisher arriving during the write queues behind `queue_cap` rather than
/// blocking on this subscriber's socket. Holding it across the `write` would
/// let one slow client stall every publisher on the bus, which is the opposite
/// of what a bounded drop-oldest queue is for.
pub fn drain(id: usize, out: []u8) usize {
    if (id >= max_subs) return 0;
    var len: usize = 0;
    mutex.lock();
    defer mutex.unlock();
    const slot = &slots[id];
    if (!slot.used) return 0;
    while (qLen(slot) > 0) {
        const ev = slot.q[slot.head % queue_cap];
        const json = ev.bytes[0..ev.len];
        const framed_len = sse_frame_len(json.len) orelse break;
        if (len + framed_len > out.len) break;
        // A refusal here is either a payload with a raw newline in it or a
        // framing overflow. Both are droppable: advance the queue so the
        // refusal cannot spin, and let the rest of the batch go out. `take`
        // discarded such an event the same way.
        const wrote = writeSseInto(out[len..], json) orelse {
            slot.head +%= 1;
            continue;
        };
        len += wrote;
        slot.head +%= 1;
    }
    // The backlog is clear again: re-arm the drop warning so the next
    // falling-behind episode reports once more instead of staying silent.
    if (qLen(slot) == 0) slot.drop_warned = false;
    return len;
}

pub const LiveMetrics = struct {
    subscribers: u32,
    dropped_total: u64,
};

/// Subscriber count and cumulative dropped events, for `/api/metrics`. A
/// rising `dropped_total` against a stable subscriber count is a consumer
/// that cannot keep up with the bus; the per-episode warn in `publish` names
/// which subscriber slot is falling behind.
pub fn snapshotMetrics() LiveMetrics {
    mutex.lock();
    defer mutex.unlock();
    var subscribers: u32 = 0;
    var dropped: u64 = 0;
    for (&slots) |*slot| {
        if (!slot.used) continue;
        subscribers += 1;
        dropped += slot.dropped;
    }
    return .{ .subscribers = subscribers, .dropped_total = dropped };
}

pub fn take(id: usize, buf: *[event_cap]u8) ?Taken {
    if (id >= max_subs) return null;
    mutex.lock();
    defer mutex.unlock();
    const slot = &slots[id];
    if (!slot.used or qLen(slot) == 0) return null;
    const ev = slot.q[slot.head % queue_cap];
    slot.head +%= 1;
    @memcpy(buf[0..ev.len], ev.bytes[0..ev.len]);
    // The backlog is clear again: re-arm the drop warning so the next
    // falling-behind episode reports once more instead of staying silent.
    if (qLen(slot) == 0) slot.drop_warned = false;
    return .{ .topic = ev.topic, .json = buf[0..ev.len] };
}

const sse_prefix = "event: live\ndata: ";
const sse_suffix = "\n\n";

/// Bytes `writeSseInto` writes for a payload of `json_len`. Null when the
/// framing itself overflows, which no payload inside `event_cap` can do, so
/// the caller may size a batch buffer from it once.
fn sse_frame_len(json_len: usize) ?usize {
    const total = sse_prefix.len + json_len + sse_suffix.len;
    if (total < json_len) return null; // wrapping
    return total;
}

/// `event: live\ndata: <json>\n\n` into the front of `out`. Both SSE write
/// paths (the single-event `writeSse` and the batched `drain`) frame through
/// here, so the injection refusal and the byte layout have one definition.
fn writeSseInto(out: []u8, json: []const u8) ?usize {
    const total = sse_frame_len(json.len) orelse return null;
    if (out.len < total) return null;
    // A raw newline inside the payload terminates the frame early and the
    // bytes after it are read as fabricated SSE fields (`event:`, `data:`).
    // Every publisher emits compact JSON, which never contains bare `\n`/`\r`
    // bytes, so one here is an injection attempt: drop the event, do not ship
    // a broken or spoofable frame. (An escaped `\\n` inside a JSON string is
    // two characters and passes through untouched.)
    if (std.mem.findAny(u8, json, "\n\r") != null) return null;
    @memcpy(out[0..sse_prefix.len], sse_prefix);
    @memcpy(out[sse_prefix.len .. sse_prefix.len + json.len], json);
    @memcpy(out[sse_prefix.len + json.len .. total], sse_suffix);
    return total;
}

fn writeSse(out: []u8, json: []const u8) ?[]const u8 {
    const total = writeSseInto(out, json) orelse return null;
    return out[0..total];
}

pub fn noteChat(room: []const u8, id: []const u8, from: []const u8, text: []const u8, ts: i64) void {
    var buf: [event_cap]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = std.json.Stringify{ .writer = &w, .options = .{ .emit_null_optional_fields = false } };
    s.write(.{ .t = "chat", .room = room, .id = id, .from = from, .text = text, .ts = ts }) catch return;
    publish(.chat, buf[0..w.end]);
    w.end = 0;
    // A Stringify tracks completion internally (next_punctuation), so the
    // instance from the first write() is "done" and asserts on reuse — a
    // fresh Stringify is required per document, not just a rewound writer.
    var s2 = std.json.Stringify{ .writer = &w, .options = .{ .emit_null_optional_fields = false } };
    s2.write(.{ .t = "talk", .from = from, .room = room, .ts = ts }) catch return;
    publish(.mesh, buf[0..w.end]);
}

pub fn noteRun(working: bool) void {
    var buf: [64]u8 = undefined;
    const json = std.mem.print(&buf, "{{\"t\":\"run\",\"working\":{}}}", .{working}) catch return;
    publish(.run, json);
}

/// Membership and pending JOINs. Fleet and the Mesh plugin reload on `t:mesh`.
pub fn noteMesh(kind: []const u8, id: []const u8) void {
    var buf: [event_cap]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = std.json.Stringify{ .writer = &w, .options = .{ .emit_null_optional_fields = false } };
    s.write(.{ .t = "mesh", .kind = kind, .id = id }) catch return;
    publish(.mesh, buf[0..w.end]);
}

/// Snapshot already includes `"t":"metrics"`. Throttle lives at the caller
/// so a page load of static assets does not fill the bus.
pub fn noteMetrics(json: []const u8) void {
    publish(.metrics, json);
}

/// Wrap a guest or UI-plugin payload as `{"t":"plugin","from":...,"data":...}`.
/// `from` is JSON-stringified (so a quote in a tool name cannot break the
/// frame); `data_json` is already a JSON value and is spliced in raw.
fn pluginEvent(buf: []u8, from: []const u8, data_json: []const u8) ?[]const u8 {
    if (from.len == 0 or data_json.len == 0) return null;
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("{\"t\":\"plugin\",\"from\":") catch return null;
    var s = std.json.Stringify{ .writer = &w, .options = .{ .emit_null_optional_fields = false } };
    s.write(from) catch return null;
    w.writeAll(",\"data\":") catch return null;
    w.writeAll(data_json) catch return null;
    w.writeByte('}') catch return null;
    return buf[0..w.end];
}

/// Guests (`ck_publish`) and UI plugins (`POST /api/live`) land here. They
/// cannot pick `chat`/`run`/`metrics`: the host stamps `t` and `from`.
pub fn notePlugin(from: []const u8, data_json: []const u8) void {
    var buf: [event_cap]u8 = undefined;
    const json = pluginEvent(&buf, from, data_json) orelse return;
    publish(.plugin, json);
}

/// POLLRDHUP, the event a plain client-side close raises while our own half of
/// the socket is still open. It has to be asked for, unlike POLLHUP/POLLERR/
/// POLLNVAL, and POLLHUP does not stand in for it: POLLHUP wants both halves
/// shut, which never happens here because the server half stays open. Zig
/// carries the constant on `EPOLL` but not on `POLL` (0x2000 on every Linux
/// architecture clanker targets), so it is spelled out. Elsewhere this is 0 and
/// the loop falls back to noticing the hangup on its next write.
const poll_hangup: i16 = if (@hasDecl(std.posix.POLL, "RDHUP"))
    std.posix.POLL.RDHUP
else if (builtin.target.os.tag == .linux)
    0x2000
else
    0;
const poll_dead: i16 = poll_hangup | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;

/// The subscriber's 50ms idle tick, waited out on the socket instead of on the
/// clock, so a client that has gone away is noticed now rather than at the next
/// write. Nothing writes to an idle bus, so without this a hung-up subscriber
/// held one of `max_subs` slots and one connection thread until the 15s
/// keepalive ping -- and the web UI opens two streams per page load (a probe
/// fetch it cancels, then the EventSource), so reloads stacked up dead slots.
/// Returns true when the peer is gone. Residual posix: raw-fd SSE push bus.
///
/// `POLL.IN` is requested alongside `poll_hangup`, and is not decoration: on
/// macOS `poll_hangup` is 0 (no `POLLRDHUP` at all), so polling for it alone
/// requested *no event*, and the tick degraded into a 50ms sleep that always
/// answered "still there". Measured on aarch64-macos, a stream socket whose
/// peer has fully closed answers `ready=0 revents=0` for `events=0` and
/// `POLLIN|POLLHUP` for `events=POLLIN` -- the hangup is reported, but only to
/// a caller that asked for something. See
/// docs/reports/bugs/2026-08-23-events-slot-not-released-on-hangup.md.
fn idleTickSawHangup(io: std.Io, fd: std.posix.fd_t) bool {
    var pfd = [1]std.posix.pollfd{.{ .fd = fd, .events = poll_hangup | std.posix.POLL.IN, .revents = 0 }};
    // poll retries EINTR itself, so what is left is NetworkDown /
    // SystemResources / Unexpected. None of those prove the peer is gone;
    // pace the tick on the clock instead and look again next time round.
    const ready = std.posix.poll(&pfd, idle_tick_ms) catch {
        std.Io.sleep(io, .{ .nanoseconds = idle_tick_ms * std.time.ns_per_ms }, .awake) catch {};
        return false;
    };
    if (ready == 0) return false;
    const revents = pfd[0].revents;
    if ((revents & poll_dead) != 0) return true;
    if ((revents & std.posix.POLL.IN) == 0) return false;
    // Readable with no hangup flag. Either the peer shut only its write half
    // -- an EOF `POLLHUP` does not report, because it wants both halves shut
    // and ours stays open -- or it sent bytes on a stream that is one-way
    // after the request. A zero-length peek is the first; anything else is
    // not a hangup and must be paced on the clock, because a readable edge
    // makes poll return at once and the tick would otherwise spin.
    var probe: [1]u8 = undefined;
    if (std.c.recv(fd, &probe, probe.len, std.posix.MSG.PEEK) == 0) return true;
    std.Io.sleep(io, .{ .nanoseconds = idle_tick_ms * std.time.ns_per_ms }, .awake) catch {};
    return false;
}

/// The `/api/events` refusal once every one of `max_subs` slots is taken.
///
/// Framed from the body at comptime rather than spelled out as one literal, so
/// the declared length cannot drift from what is actually sent. The literal
/// said `Content-Length: 52` for a 48-byte body: a client that honors the
/// header waited for four bytes that never came and reported a truncated
/// response instead of the refusal, so the operator saw a transport error
/// where the server had named the cause. `Connection: close` hid it from
/// anything that takes the close as end-of-body, but not from a conforming
/// client -- Python's `http.client` raised `IncompleteRead(48 bytes read, 4
/// more expected)` against a real `clanker serve`.
/// See docs/reports/bugs/2026-08-23-events-cap-503-declares-the-wrong-length.md.
const too_many_subs_body = "{\"ok\":false,\"error\":\"too many live subscribers\"}";
const too_many_subs_response = std.fmt.comptimePrint(
    "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}",
    .{ too_many_subs_body.len, too_many_subs_body },
);

/// Long-lived SSE write loop. Caller must have already decided this
/// connection is not keep-alive. Residual posix: raw-fd SSE push bus, same
/// hand-rolled HTTP family as cli.zig's server.
///
/// Returns the status line it wrote, because it writes the response itself
/// rather than going through cli.zig's `respond`. The caller must store it in
/// `request_status`: a subscription that ran to a client hangup is an ordinary
/// 200, and leaving the status at 0 logged every one of them at ERROR and
/// counted it in `/api/metrics`' `http.errors_total`.
pub fn serveSse(io: std.Io, fd: std.posix.fd_t, topics: []const u8) u16 {
    const id = subscribe(parseTopics(topics)) orelse {
        raw_http.writeAll(fd, too_many_subs_response) catch {};
        return 503;
    };
    defer unsubscribe(id);
    raw_http.writeAll(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\nX-Accel-Buffering: no\r\n\r\nretry: 2000\n\n") catch return 200;
    // Enough frames for a realistic burst, so a batch of small events is one
    // `write(2)`. `drain` stops when the buffer is full and the loop comes
    // straight back for the rest, so this bounds the syscall count without
    // having to hold a whole `queue_cap` of worst-case 8 KiB payloads
    // (half a megabyte) on a connection thread's stack.
    var ssebuf: [64 * 1024]u8 = undefined;
    var idle: u32 = 0;
    while (true) {
        // Drain the whole queue and write once. One write per event cost a
        // syscall and a bus-lock round trip each, on a stream a burst of chat
        // and metrics events fills all at once.
        const batched = drain(id, &ssebuf);
        if (batched > 0) {
            raw_http.writeAll(fd, ssebuf[0..batched]) catch return 200;
            idle = 0;
            continue;
        }
        if (idleTickSawHangup(io, fd)) return 200;
        idle += 1;
        if (idle >= idle_ping_ticks) {
            raw_http.writeAll(fd, ": ping\n\n") catch return 200;
            idle = 0;
        }
    }
}

/// A connected stream socket pair, standing in for one SSE connection: index
/// 0 is the server end `serveSse` polls, index 1 is the subscriber.
fn testSocketPair() ![2]std.posix.fd_t {
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) return error.NoSocketPair;
    return pair;
}

test "the idle tick sees a subscriber that hung up, and leaves a live one alone" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const pair = try testSocketPair();
    defer _ = std.c.close(pair[0]);
    // A live subscriber that has sent nothing must not read as gone: holding
    // the connection open with nothing to say is the normal SSE state.
    try std.testing.expect(!idleTickSawHangup(io, pair[0]));

    _ = std.c.close(pair[1]);
    // The regression. macOS carries no `POLLRDHUP`, so `poll_hangup` is 0 and
    // polling for it alone requested *no event at all*: the tick answered
    // "still there" for a socket nobody was on, and `serveSse` held its
    // `max_subs` slot and its connection thread until the 15s keepalive ping
    // failed to write. Measured on aarch64-macos: events=0 answers ready=0
    // revents=0, events=POLLIN answers POLLIN|POLLHUP.
    try std.testing.expect(idleTickSawHangup(io, pair[0]));
}

test "the idle tick sees a subscriber that shut only its write half" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const pair = try testSocketPair();
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);

    // A half-close leaves our own half open, which is exactly the case
    // `POLLHUP` does not report -- it wants both halves shut. The readable
    // edge plus a zero-length peek is what catches it, and it is why the
    // `POLLIN` branch cannot simply be treated as "not a hangup".
    if (std.c.shutdown(pair[1], std.posix.SHUT.WR) != 0) return error.NoShutdown;
    try std.testing.expect(idleTickSawHangup(io, pair[0]));
}

test "a subscriber that sends bytes is not mistaken for one that left" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const pair = try testSocketPair();
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);

    // Readable with data is not a hangup. Asking for POLLIN means the branch
    // exists at all, so it has to be told apart from EOF rather than assumed.
    try raw_http.writeAll(pair[1], "x");
    try std.testing.expect(!idleTickSawHangup(io, pair[0]));
}

test "the subscriber-cap 503 declares the length of the body it actually sends" {
    const sep = std.mem.find(u8, too_many_subs_response, "\r\n\r\n") orelse return error.NoHeaderEnd;
    const body = too_many_subs_response[sep + 4 ..];
    const declared = raw_http.parseContentLength(too_many_subs_response[0..sep]) orelse return error.NoContentLength;
    // The hand-written literal said 52 for a 48-byte body, so a client that
    // honors Content-Length read the refusal as a truncated response and
    // reported a transport error instead of "too many live subscribers".
    try std.testing.expectEqual(body.len, declared);
    try std.testing.expectEqualStrings(too_many_subs_body, body);
    try std.testing.expect(std.mem.startsWith(u8, too_many_subs_response, "HTTP/1.1 503 Service Unavailable\r\n"));
    // A subscription the server refuses is not one it can keep reading on.
    try std.testing.expect(std.mem.find(u8, too_many_subs_response[0..sep], "Connection: close") != null);
}

test "drain frames a whole burst in one buffer, in order, and empties the queue" {
    const a = subscribe(topicBit(.chat)) orelse return error.NoSlot;
    defer unsubscribe(a);
    // More than one, so a drain that framed a single event per call would
    // stop short and leave bytes behind.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var tmp: [32]u8 = undefined;
        const line = try std.mem.print(&tmp, "{{\"n\":{d}}}", .{i});
        publish(.chat, line);
    }
    var out: [1024]u8 = undefined;
    const written = drain(a, &out);
    try std.testing.expect(written > 0);
    // Every event is present, in publish order, framed exactly as `writeSse`
    // frames one. This is the identity that matters: the batch is a batching
    // of the same bytes, not a second framing that drifted.
    var want: [1024]u8 = undefined;
    var want_len: usize = 0;
    i = 0;
    while (i < 8) : (i += 1) {
        var tmp: [32]u8 = undefined;
        const line = try std.mem.print(&tmp, "{{\"n\":{d}}}", .{i});
        const one = writeSse(want[want_len..], line) orelse return error.NoRoom;
        want_len += one.len;
    }
    try std.testing.expectEqualSlices(u8, want[0..want_len], out[0..written]);
    // A second drain has nothing left: the batch consumed the queue, so
    // `serveSse` writes once per burst rather than once per event.
    try std.testing.expectEqual(@as(usize, 0), drain(a, &out));
}

test "drain leaves a frame that does not fit instead of truncating it" {
    const a = subscribe(topicBit(.chat)) orelse return error.NoSlot;
    defer unsubscribe(a);
    publish(.chat, "{\"n\":1}");
    publish(.chat, "{\"n\":2}");
    // Room for one framed event and not two.
    var out: [40]u8 = undefined;
    const written = drain(a, &out);
    try std.testing.expect(written > 0);
    try std.testing.expect(written <= out.len);
    // The second event is still queued, whole: `serveSse` loops and drains it
    // on the next pass rather than shipping half a frame.
    try std.testing.expect(drain(a, &out) > 0);
}

test "drain drops a newline-bearing payload and still ships the rest" {
    const a = subscribe(topicBit(.chat)) orelse return error.NoSlot;
    defer unsubscribe(a);
    publish(.chat, "{\"a\":1}\n\n{\"b\":2}");
    publish(.chat, "{\"ok\":true}");
    var out: [1024]u8 = undefined;
    const written = drain(a, &out);
    try std.testing.expectEqualStrings("event: live\ndata: {\"ok\":true}\n\n", out[0..written]);
    // The refused payload advanced the queue, so the drain terminates rather
    // than spinning on the same event.
    try std.testing.expectEqual(@as(usize, 0), drain(a, &out));
}

test "subscribe publish take, overflow drops oldest" {
    const a = subscribe(topicBit(.chat)) orelse return error.NoSlot;
    defer unsubscribe(a);
    publish(.mesh, "{\"t\":\"mesh\"}");
    var buf: [event_cap]u8 = undefined;
    try std.testing.expect(take(a, &buf) == null);
    publish(.chat, "{\"t\":\"chat\",\"n\":1}");
    const first = take(a, &buf) orelse return error.Missing;
    try std.testing.expectEqualStrings("{\"t\":\"chat\",\"n\":1}", first.json);
    var i: usize = 0;
    while (i < queue_cap + 3) : (i += 1) {
        var tmp: [32]u8 = undefined;
        const line = std.mem.print(&tmp, "{{\"n\":{d}}}", .{i}) catch unreachable;
        publish(.chat, line);
    }
    const got = take(a, &buf) orelse return error.MissingAfterDrop;
    try std.testing.expect(std.mem.find(u8, got.json, "\"n\":") != null);
    // The burst overflowed the queue: the drop counter that `/api/metrics`
    // reports must reflect it. (>= rather than == because other tests may
    // hold subscribers on the shared bus.)
    const snap = snapshotMetrics();
    try std.testing.expect(snap.dropped_total >= 3);
}

test "parseTopics empty is all, unknown names ignored" {
    try std.testing.expectEqual(allTopics(), parseTopics(""));
    try std.testing.expectEqual(topicBit(.chat) | topicBit(.mesh), parseTopics("chat,mesh"));
    try std.testing.expectEqual(topicBit(.metrics), parseTopics("metrics"));
    try std.testing.expectEqual(topicBit(.plugin), parseTopics("plugin"));
    try std.testing.expectEqual(allTopics(), parseTopics("nope"));
}

test "pluginEvent wraps data and escapes from" {
    var buf: [event_cap]u8 = undefined;
    const got = pluginEvent(&buf, "music", "{\"n\":1}") orelse return error.Short;
    try std.testing.expectEqualStrings("{\"t\":\"plugin\",\"from\":\"music\",\"data\":{\"n\":1}}", got);
    const quoted = pluginEvent(&buf, "a\"b", "true") orelse return error.Short;
    try std.testing.expectEqualStrings("{\"t\":\"plugin\",\"from\":\"a\\\"b\",\"data\":true}", quoted);
    try std.testing.expect(pluginEvent(&buf, "", "{}") == null);
}

test "plugin payload bound is half an event so the envelope fits" {
    try std.testing.expectEqual(@as(usize, 4 * 1024), event_cap / 2);
    // The half-event rule only earns its keep if a payload of exactly the cap
    // still frames. pluginEvent splices `data_json` raw, so a run of filler is
    // a valid worst case: the envelope is the constant overhead around it.
    const payload_cap: usize = 4 * 1024;
    const data = try std.testing.allocator.alloc(u8, event_cap);
    defer std.testing.allocator.free(data);
    @memset(data, 'a');

    var buf: [event_cap]u8 = undefined;
    const got = pluginEvent(&buf, "schedule", data[0..payload_cap]) orelse return error.EnvelopeOverflow;
    try std.testing.expect(got.len <= buf.len);
    const prefix = "{\"t\":\"plugin\",\"from\":\"schedule\",\"data\":";
    try std.testing.expect(std.mem.startsWith(u8, got, prefix));
    try std.testing.expectEqual(@as(u8, '}'), got[got.len - 1]);
    try std.testing.expectEqualStrings(&@as([payload_cap]u8, @splat('a')), got[prefix.len .. got.len - 1]);

    // Past the event's own room the fixed writer refuses rather than
    // truncating: a half-written frame would hand a subscriber broken JSON.
    try std.testing.expect(pluginEvent(&buf, "schedule", data) == null);
}

test "notePlugin publishes on the plugin topic" {
    const a = subscribe(topicBit(.plugin)) orelse return error.NoSlot;
    defer unsubscribe(a);
    notePlugin("health", "{\"ok\":true}");
    var buf: [event_cap]u8 = undefined;
    const ev = take(a, &buf) orelse return error.Missing;
    try std.testing.expectEqual(Topic.plugin, ev.topic);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"t\":\"plugin\"") != null);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"from\":\"health\"") != null);
}

test "writeSse frames one event" {
    var buf: [64]u8 = undefined;
    const got = writeSse(&buf, "{\"t\":\"ping\"}") orelse return error.Short;
    try std.testing.expectEqualStrings("event: live\ndata: {\"t\":\"ping\"}\n\n", got);
}

test "writeSse refuses a payload with a raw newline" {
    var buf: [128]u8 = undefined;
    // A literal \n inside the payload would terminate the data: line and let
    // the following bytes be read as fabricated SSE fields.
    try std.testing.expect(writeSse(&buf, "{\"a\":1}\n\nevent: live\ndata: spoof") == null);
    try std.testing.expect(writeSse(&buf, "{\"a\":1}\r\n") == null);
    // An escaped newline inside a JSON string is two characters and is fine.
    const escaped = writeSse(&buf, "{\"a\":\"\\n\"}") orelse return error.Short;
    try std.testing.expect(std.mem.find(u8, escaped, "\\n") != null);
}

test "noteMesh publishes on the mesh topic" {
    const a = subscribe(topicBit(.mesh)) orelse return error.NoSlot;
    defer unsubscribe(a);
    noteMesh("pending", "guest");
    var buf: [event_cap]u8 = undefined;
    const ev = take(a, &buf) orelse return error.Missing;
    try std.testing.expectEqual(Topic.mesh, ev.topic);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"t\":\"mesh\"") != null);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"kind\":\"pending\"") != null);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"id\":\"guest\"") != null);
}

test "noteMetrics publishes on the metrics topic" {
    const a = subscribe(topicBit(.metrics)) orelse return error.NoSlot;
    defer unsubscribe(a);
    noteMetrics("{\"t\":\"metrics\",\"http\":{}}");
    var buf: [event_cap]u8 = undefined;
    const ev = take(a, &buf) orelse return error.Missing;
    try std.testing.expectEqual(Topic.metrics, ev.topic);
    try std.testing.expect(std.mem.find(u8, ev.json, "\"t\":\"metrics\"") != null);
}

test "noteChat publishes both a chat and a mesh event without reusing a completed Stringify" {
    const a = subscribe(topicBit(.chat) | topicBit(.mesh)) orelse return error.NoSlot;
    defer unsubscribe(a);
    noteChat("general", "m1", "clanker-a", "hi", 123);
    var buf: [event_cap]u8 = undefined;
    const chat_ev = take(a, &buf) orelse return error.MissingChat;
    try std.testing.expectEqual(Topic.chat, chat_ev.topic);
    try std.testing.expect(std.mem.find(u8, chat_ev.json, "\"t\":\"chat\"") != null);
    var buf2: [event_cap]u8 = undefined;
    const mesh_ev = take(a, &buf2) orelse return error.MissingMesh;
    try std.testing.expectEqual(Topic.mesh, mesh_ev.topic);
    try std.testing.expect(std.mem.find(u8, mesh_ev.json, "\"t\":\"talk\"") != null);
}

test "concurrent publishers and one subscriber lose and duplicate nothing" {
    // The bus is process-global and every publisher in `clanker serve` runs on
    // whatever thread produced the event (a mesh fan-out worker, a connection
    // thread, the run thread), so `publish` and `take` really do contend. The
    // single-threaded tests above cannot see that: a lost update to `tail`, a
    // `head`/`tail` pair that overshoots `queue_cap`, or a payload copied out
    // of a slot another thread has already overwritten all need two threads to
    // interleave, and each of them is silent — the SSE stream just skips a
    // line or emits a half-written frame that the browser's JSON.parse drops.
    //
    // The identity asserted is the one that makes those failures visible:
    // everything published is either taken or dropped, and nothing is both.
    // `taken + dropped == published` cannot hold if a slot is overwritten
    // before the consumer reads it (lost), read twice (duplicated), or if the
    // queue overflows without the drop counter moving.
    //
    // The drop baseline is taken after subscribing, so a subscriber left over
    // from another test on the shared bus cannot skew the accounting the way
    // the `>=` in the overflow test above has to allow for.
    const publishers = 6;
    const per_publisher = 400;

    const a = subscribe(topicBit(.chat)) orelse return error.NoSlot;
    defer unsubscribe(a);
    const drops_before = snapshotMetrics().dropped_total;

    const Publisher = struct {
        id: usize,
        fn run(self: *@This()) void {
            var i: usize = 0;
            while (i < per_publisher) : (i += 1) {
                var tmp: [64]u8 = undefined;
                // A per-publisher tag and a per-event index, so a duplicated
                // or half-copied payload is identifiable rather than merely
                // counted wrong.
                publish(.chat, std.mem.print(&tmp, "{{\"p\":{d},\"i\":{d}}}", .{ self.id, i }) catch unreachable);
            }
        }
    };
    var workers: [publishers]Publisher = undefined;
    var threads: [publishers]std.Thread = undefined;
    var started: usize = 0;
    for (&workers, 0..) |*w, i| {
        w.* = .{ .id = i };
        threads[i] = std.Thread.spawn(.{}, Publisher.run, .{w}) catch break;
        started += 1;
    }
    // A spawn that failed leaves only the first `started` handles live, so
    // every join below is bounded by that count rather than by `publishers`.

    var taken: usize = 0;
    var buf: [event_cap]u8 = undefined;
    // Drain while the publishers run, so most events are delivered rather than
    // dropped: an all-drop run would satisfy the identity without ever
    // copying a payload out of a contended slot.
    var joined: usize = 0;
    while (taken < publishers * per_publisher) {
        if (take(a, &buf)) |ev| {
            try std.testing.expectEqual(Topic.chat, ev.topic);
            // A torn payload would fail the brace check: `publish` memcpy's
            // the bytes, `take` memcpy's them back out, and a slot reused
            // mid-copy yields a frame that is neither this event nor the next.
            try std.testing.expect(ev.json.len > 0 and ev.json[0] == '{' and ev.json[ev.json.len - 1] == '}');
            taken += 1;
            continue;
        }
        if (joined < started) {
            threads[joined].join();
            joined += 1;
            continue;
        }
        // Queue empty and every publisher joined: whatever is left was dropped.
        break;
    }
    while (joined < started) : (joined += 1) threads[joined].join();

    const drops_after = snapshotMetrics().dropped_total;
    try std.testing.expectEqual(@as(u64, started * per_publisher), @as(u64, @intCast(taken)) + (drops_after - drops_before));
    try std.testing.expect(take(a, &buf) == null);
}
