//! Clanker mesh (PRD 0011) wire codec: length-prefixed frames, admission,
//! leave-vs-unreachable, simultaneous-open tie-break. Pure functions so
//! `zig build test` needs no NIC; `serve/mesh_net.zig` drives these over the
//! sockets `clanker serve` owns.

const std = @import("std");
const fuzz_corpus = @import("../util/fuzz_corpus.zig");
const dm_room = @import("dm_room.zig");
const config_mod = @import("../config.zig");

pub const protocol_version = "1.0";
pub const default_max_frame_bytes: u32 = 1 << 20;
pub const max_members: u16 = 32;

pub const Kind = enum {
    join,
    join_ack,
    leave,
    ping,
    pong,
    chat,
    chat_sync,

    pub fn fromStr(s: []const u8) ?Kind {
        const map = std.StaticStringMap(Kind).initComptime(.{
            .{ "JOIN", .join },
            .{ "JOIN_ACK", .join_ack },
            .{ "LEAVE", .leave },
            .{ "PING", .ping },
            .{ "PONG", .pong },
            .{ "CHAT", .chat },
            .{ "CHAT_SYNC", .chat_sync },
        });
        return map.get(s);
    }

    pub fn asStr(self: Kind) []const u8 {
        return switch (self) {
            .join => "JOIN",
            .join_ack => "JOIN_ACK",
            .leave => "LEAVE",
            .ping => "PING",
            .pong => "PONG",
            .chat => "CHAT",
            .chat_sync => "CHAT_SYNC",
        };
    }
};

pub fn encodeFrame(alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len > std.math.maxInt(u32)) return error.FrameTooLarge;
    const out = try alloc.alloc(u8, frame_prefix_bytes + payload.len);
    std.mem.writeInt(u32, out[0..frame_prefix_bytes], @intCast(payload.len), .big);
    @memcpy(out[frame_prefix_bytes..], payload);
    return out;
}

pub const Decoded = struct {
    payload: []const u8,
    consumed: usize,
};

pub const frame_prefix_bytes = 4;

pub fn decodeFrame(buf: []const u8, max_frame_bytes: u32) !?Decoded {
    if (buf.len < frame_prefix_bytes) return null;
    const n = std.mem.readInt(u32, buf[0..frame_prefix_bytes], .big);
    if (n > max_frame_bytes) return error.FrameTooLarge;
    // `n` widens before the sum: `4 + n` in u32 traps on a header claiming
    // 0xfffffffc..0xffffffff bytes, which passes the cap whenever an operator
    // raises mesh.max_frame_bytes near maxInt(u32) and turns four attacker-chosen
    // bytes into a remote crash of `clanker serve`.
    const total = @as(usize, n) + frame_prefix_bytes;
    if (buf.len < total) return null;
    return .{ .payload = buf[frame_prefix_bytes..total], .consumed = total };
}

pub const Header = struct {
    version: []const u8,
    kind: Kind,
    id: []const u8,
    from: []const u8,
    to: ?[]const u8 = null,
};

pub fn parseHeader(arena: std.mem.Allocator, payload: []const u8) !Header {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{});
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.InvalidFrame,
    };
    const version = switch (obj.get("version") orelse return error.InvalidFrame) {
        .string => |s| s,
        else => return error.InvalidFrame,
    };
    if (!compatibleVersion(version)) return error.VersionMismatch;
    const kind_s = switch (obj.get("kind") orelse return error.InvalidFrame) {
        .string => |s| s,
        else => return error.InvalidFrame,
    };
    const kind = Kind.fromStr(kind_s) orelse return error.UnknownKind;
    const id = switch (obj.get("id") orelse return error.InvalidFrame) {
        .string => |s| s,
        else => return error.InvalidFrame,
    };
    const from = switch (obj.get("from") orelse return error.InvalidFrame) {
        .string => |s| s,
        else => return error.InvalidFrame,
    };
    const to: ?[]const u8 = switch (obj.get("to") orelse std.json.Value{ .null = {} }) {
        .string => |s| s,
        else => null,
    };
    return .{ .version = version, .kind = kind, .id = id, .from = from, .to = to };
}

/// Major must match. Minor may advance; unknown optional fields are ignored.
fn compatibleVersion(v: []const u8) bool {
    if (v.len == 0) return false;
    const dot = std.mem.findScalar(u8, v, '.') orelse return false;
    const major = v[0..dot];
    return std.mem.eql(u8, major, "1");
}

pub const Admission = enum { allowlist, prompt, open };

pub const PeerSeed = struct {
    name: []const u8,
    id: []const u8 = "",
};

pub const Decision = enum { accept, refuse, pending };

pub fn admit(
    mode: Admission,
    our_id: []const u8,
    join_id: []const u8,
    join_name: []const u8,
    seeds: []const PeerSeed,
) Decision {
    if (join_id.len == 0) return .refuse;
    if (std.mem.eql(u8, join_id, our_id)) return .refuse;
    if (matchesSeed(join_id, join_name, seeds)) return .accept;
    return switch (mode) {
        .allowlist => .refuse,
        .prompt => .pending,
        .open => .accept,
    };
}

fn matchesSeed(join_id: []const u8, join_name: []const u8, seeds: []const PeerSeed) bool {
    for (seeds) |s| {
        if (s.id.len > 0) {
            if (std.mem.eql(u8, s.id, join_id)) return true;
        } else if (std.mem.eql(u8, s.name, join_name)) return true;
    }
    return false;
}

/// One configured or admitted clanker for the Fleet map.
pub const MapPeer = struct {
    name: []const u8,
    id: []const u8 = "",
    url: []const u8 = "",
    path: []const u8 = "http",
    state: []const u8 = "configured",
};

pub const MapRoom = struct {
    room: []const u8,
    messages: usize = 0,
    last_from: []const u8 = "",
    last_ts: i64 = 0,
};

pub const MapNode = struct {
    id: []const u8,
    name: []const u8,
    path: []const u8,
    state: []const u8,
    working: bool,
};

pub const MapLink = struct {
    from: []const u8,
    to: []const u8,
    count: u32,
    last_ts: i64,
};

pub const MapPulse = struct {
    from: []const u8,
    to: []const u8,
    ts: i64,
};

pub const Map = struct {
    mesh: bool,
    self_id: []const u8,
    nodes: []MapNode,
    links: []MapLink,
    pulses: []MapPulse,
};

pub const MapInput = struct {
    self_id: []const u8,
    self_name: []const u8,
    self_working: bool,
    mesh_enabled: bool,
    /// Unix seconds. Chat `last_ts` is seconds (`chatrooms.sendMessageOpts`),
    /// not milliseconds: a ms clock here would make every pulse look stale.
    /// The two clocks are independent, since a room's `last_ts` can be a
    /// remote peer's, so a stamp ahead of this one is a skewed peer rather
    /// than a message from the future.
    now: i64,
    pulse_window: i64 = 15,
    peers: []const MapPeer,
    rooms: []const MapRoom,
};

fn nodeKey(peer: MapPeer) []const u8 {
    return if (peer.id.len > 0) peer.id else peer.name;
}

fn sameName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn resolveName(self_id: []const u8, self_name: []const u8, peers: []const MapPeer, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    if (sameName(name, self_name) or sameName(name, self_id)) return self_id;
    for (peers) |p| {
        if (sameName(name, p.name) or (p.id.len > 0 and sameName(name, p.id))) return nodeKey(p);
    }
    return null;
}

fn addLink(alloc: std.mem.Allocator, links: *std.ArrayList(MapLink), from: []const u8, to: []const u8, count: u32, last_ts: i64) !void {
    if (from.len == 0 or to.len == 0 or std.mem.eql(u8, from, to)) return;
    for (links.items) |*l| {
        const same = (std.mem.eql(u8, l.from, from) and std.mem.eql(u8, l.to, to)) or
            (std.mem.eql(u8, l.from, to) and std.mem.eql(u8, l.to, from));
        if (!same) continue;
        l.count += count;
        if (last_ts >= l.last_ts) {
            l.last_ts = last_ts;
            l.from = from;
            l.to = to;
        }
        return;
    }
    try links.append(alloc, .{ .from = from, .to = to, .count = if (count == 0) 1 else count, .last_ts = last_ts });
}

/// The hostname of a configured peer URL, or null when the URL does not
/// parse or carries no host. One spelling for the HTTP mesh routes
/// (`cli.zig`) and the host tests: a peer is admitted by the host its URL
/// names, never by a name the request itself supplies.
pub fn peerUrlHost(url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    return switch (uri.host orelse return null) {
        .raw => |h| h,
        .percent_encoded => |h| h,
    };
}

/// Whether `hostname` is the local machine (`localhost` or a loopback IP
/// literal), so a request arriving via loopback is the operator's own, not a
/// peer's impersonation. Same loopback set `serve/proxy.zig` earns for a
/// bind host, plus the 127.0.0.0/8 block a same-host client may use.
pub fn isLoopbackHostname(hostname: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(hostname, "localhost")) return true;
    _ = std.Io.net.IpAddress.parseIp4(hostname, 0) catch return false;
    return std.mem.startsWith(u8, hostname, "127.");
}

/// Whether a request naming `hostname` may speak for a configured mesh
/// peer: it is loopback (this machine), or it is the host of a configured
/// `[[peers]]` URL. The HTTP mesh routes (`POST /api/chat/message`, the
/// session-events pair) carry no credential of their own, so admission is
/// the configured peer list the fan-out already targets; a host that is
/// neither loopback nor configured is refused even when it can route to a
/// `--host 0.0.0.0` listener.
pub fn meshHttpAllowed(cfg: *const config_mod.Config, hostname: []const u8) bool {
    if (isLoopbackHostname(hostname)) return true;
    for (cfg.peers) |peer| {
        const allowed = peerUrlHost(peer.url) orelse continue;
        if (std.ascii.eqlIgnoreCase(allowed, hostname)) return true;
    }
    return false;
}

/// The `from` a mesh HTTP message may carry: the configured peer whose URL
/// host is `hostname`, else this instance's own name for a loopback caller.
/// A caller-supplied author outside that set is the impersonation this
/// check exists to refuse, including a caller naming this instance itself
/// from the network.
pub fn meshHttpAuthor(cfg: *const config_mod.Config, hostname: []const u8) ?[]const u8 {
    if (isLoopbackHostname(hostname)) return cfg.instance.name;
    for (cfg.peers) |peer| {
        const allowed = peerUrlHost(peer.url) orelse continue;
        if (std.ascii.eqlIgnoreCase(allowed, hostname)) return peer.name;
    }
    return null;
}

/// Builds the Fleet mesh map: self + configured/admitted peers, wires from
/// chat (especially `dm:a|b` rooms), pulses when the last talk is recent.
pub fn buildMap(arena: std.mem.Allocator, in: MapInput) !Map {
    var nodes: std.ArrayList(MapNode) = .empty;
    try nodes.append(arena, .{
        .id = in.self_id,
        .name = if (in.self_name.len > 0) in.self_name else in.self_id,
        .path = "local",
        .state = "self",
        .working = in.self_working,
    });
    for (in.peers) |p| {
        if (p.name.len == 0 and p.id.len == 0) continue;
        const id = nodeKey(p);
        if (std.mem.eql(u8, id, in.self_id)) continue;
        try nodes.append(arena, .{
            .id = id,
            .name = if (p.name.len > 0) p.name else id,
            .path = p.path,
            .state = p.state,
            .working = false,
        });
    }

    var links: std.ArrayList(MapLink) = .empty;
    var pulses: std.ArrayList(MapPulse) = .empty;
    for (in.rooms) |room| {
        var left: ?[]const u8 = null;
        var right: ?[]const u8 = null;
        if (dm_room.parse(room.room)) |pair| {
            left = resolveName(in.self_id, in.self_name, in.peers, pair.a);
            right = resolveName(in.self_id, in.self_name, in.peers, pair.b);
        } else if (resolveName(in.self_id, in.self_name, in.peers, room.last_from)) |other| {
            if (!std.mem.eql(u8, other, in.self_id)) {
                left = in.self_id;
                right = other;
            }
        }
        const a = left orelse continue;
        const b = right orelse continue;
        const speaker = resolveName(in.self_id, in.self_name, in.peers, room.last_from) orelse a;
        const listener = if (std.mem.eql(u8, speaker, a)) b else a;
        const n: u32 = if (room.messages == 0) 1 else @intCast(@min(room.messages, std.math.maxInt(u32)));
        try addLink(arena, &links, speaker, listener, n, room.last_ts);
        // A negative age is a peer's clock running ahead of this instance's,
        // not a message from the future, and it is not "just spoke" either:
        // clamping it to zero pinned the wire pulsing and painted the speaker
        // `working` for as long as the skew lasted, an hour for a peer one
        // hour fast. A stamp ahead of now simply fails the window test.
        const age = in.now - room.last_ts;
        if (room.last_ts > 0 and age >= 0 and age <= in.pulse_window) {
            try pulses.append(arena, .{ .from = speaker, .to = listener, .ts = room.last_ts });
            for (nodes.items) |*node| {
                if (std.mem.eql(u8, node.id, speaker) and !std.mem.eql(u8, node.id, in.self_id))
                    node.working = true;
            }
        }
    }

    return .{
        .mesh = in.mesh_enabled,
        .self_id = in.self_id,
        .nodes = try nodes.toOwnedSlice(arena),
        .links = try links.toOwnedSlice(arena),
        .pulses = try pulses.toOwnedSlice(arena),
    };
}

pub fn writeMap(s: *std.json.Stringify, map: Map) !void {
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("mesh");
    try s.write(map.mesh);
    try s.objectField("self");
    try s.write(map.self_id);
    try s.objectField("nodes");
    try s.beginArray();
    for (map.nodes) |n| {
        try s.write(.{ .id = n.id, .name = n.name, .path = n.path, .state = n.state, .working = n.working });
    }
    try s.endArray();
    try s.objectField("links");
    try s.beginArray();
    for (map.links) |l| {
        try s.write(.{ .from = l.from, .to = l.to, .count = l.count, .last_ts = l.last_ts });
    }
    try s.endArray();
    try s.objectField("pulses");
    try s.beginArray();
    for (map.pulses) |p| {
        try s.write(.{ .from = p.from, .to = p.to, .ts = p.ts });
    }
    try s.endArray();
    try s.endObject();
}

test "frame encode/decode is length-prefixed and rejects oversized" {
    const payload = "{\"kind\":\"PING\"}";
    const frame = try encodeFrame(std.testing.allocator, payload);
    defer std.testing.allocator.free(frame);
    try std.testing.expectEqual(@as(usize, frame_prefix_bytes + payload.len), frame.len);
    try std.testing.expectEqual(@as(u32, @intCast(payload.len)), std.mem.readInt(u32, frame[0..frame_prefix_bytes], .big));

    const dec = (try decodeFrame(frame, default_max_frame_bytes)).?;
    try std.testing.expectEqualStrings(payload, dec.payload);
    try std.testing.expectEqual(frame.len, dec.consumed);

    try std.testing.expect((try decodeFrame(frame[0 .. frame_prefix_bytes - 1], default_max_frame_bytes)) == null);
    try std.testing.expectError(error.FrameTooLarge, decodeFrame(frame, 1));
}

test "a length prefix near maxInt(u32) reads as incomplete, never as an overflow" {
    // The prefix is attacker-chosen and the cap is operator-configurable, so
    // the sum of the two has to be computed where it cannot wrap. u32
    // arithmetic trapped on any header claiming 0xfffffffc..0xffffffff bytes
    // with the cap raised to match, taking `clanker serve` down from four
    // bytes on the wire.
    const cases = [_]struct { header: []const u8, cap: u32 }{
        .{ .header = "\xff\xff\xff\xff", .cap = std.math.maxInt(u32) },
        .{ .header = "\xff\xff\xff\xfc", .cap = 0xfffffffc },
        .{ .header = "\x80\x00\x00\x00", .cap = 0x80000000 },
    };
    for (cases) |c| {
        // A prefix the cap accepts is an incomplete frame, not a sum that
        // wrapped, and lowering the cap by one byte is the same refusal.
        try std.testing.expect((try decodeFrame(c.header, c.cap)) == null);
        try std.testing.expectError(error.FrameTooLarge, decodeFrame(c.header, c.cap - 1));
    }
}

test "header parse binds version and known kinds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const h = try parseHeader(arena,
        \\{"version":"1.0","kind":"JOIN","id":"f1","from":"aaa","to":"bbb"}
    );
    try std.testing.expectEqual(Kind.join, h.kind);
    try std.testing.expectEqualStrings("aaa", h.from);
    try std.testing.expectError(error.VersionMismatch, parseHeader(arena,
        \\{"version":"2.0","kind":"PING","id":"x","from":"a"}
    ));
    try std.testing.expectError(error.UnknownKind, parseHeader(arena,
        \\{"version":"1.0","kind":"FILE_OFFER","id":"x","from":"a"}
    ));
    try std.testing.expect(compatibleVersion("1.3"));
    try std.testing.expect(!compatibleVersion("0.9"));
}

test "fuzz: no byte sequence crashes mesh frame decode or header parse" {
    // decodeFrame and parseHeader see whatever a peer writes on the mesh
    // socket. Liveness alone is not the contract: a decoded frame's payload
    // is exactly the declared slice, FrameTooLarge is the only error and
    // only when the length prefix exceeds the cap, a parsed header is a
    // compatible v1 kind, and encode/decode is a round trip.
    const Ctx = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [4096]u8 = undefined;
            const len = smith.slice(&buf);
            const input = buf[0..len];

            // Cap below the buffer so both a complete frame and FrameTooLarge
            // are reachable from the same 4 KiB of Smith bytes.
            const max: u32 = 1024;
            if (decodeFrame(input, max)) |maybe| {
                if (maybe) |d| {
                    try std.testing.expect(d.consumed >= frame_prefix_bytes);
                    try std.testing.expectEqual(@as(usize, frame_prefix_bytes + d.payload.len), d.consumed);
                    try std.testing.expect(d.consumed <= input.len);
                    try std.testing.expect(d.payload.len <= max);
                    try std.testing.expectEqualSlices(u8, input[frame_prefix_bytes..d.consumed], d.payload);
                }
            } else |err| {
                try std.testing.expectEqual(error.FrameTooLarge, err);
                try std.testing.expect(input.len >= 4);
                try std.testing.expect(std.mem.readInt(u32, input[0..4], .big) > max);
            }

            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            if (parseHeader(arena_state.allocator(), input)) |h| {
                try std.testing.expect(compatibleVersion(h.version));
                try std.testing.expectEqual(h.kind, Kind.fromStr(h.kind.asStr()).?);
            } else |_| {}

            const payload = input[0..@min(input.len, 512)];
            const frame = encodeFrame(std.testing.allocator, payload) catch return;
            defer std.testing.allocator.free(frame);
            const dec = (try decodeFrame(frame, default_max_frame_bytes)).?;
            try std.testing.expectEqualSlices(u8, payload, dec.payload);
            try std.testing.expectEqual(frame.len, dec.consumed);
        }
    };
    try std.testing.fuzz({}, Ctx.one, .{
        .corpus = &.{
            fuzz_corpus.entry("{\"version\":\"1.0\",\"kind\":\"PING\",\"id\":\"a\",\"from\":\"b\"}"),
            fuzz_corpus.entry("{\"version\":\"1.0\",\"kind\":\"JOIN\",\"id\":\"f1\",\"from\":\"aaa\",\"to\":\"bbb\"}"),
            fuzz_corpus.entry("{\"version\":\"1.0\",\"kind\":\"CHAT\",\"id\":\"c\",\"from\":\"a\"}"),
            fuzz_corpus.entry("{\"version\":\"2.0\",\"kind\":\"PING\",\"id\":\"x\",\"from\":\"a\"}"),
            fuzz_corpus.entry("{\"version\":\"1.0\",\"kind\":\"FILE_OFFER\",\"id\":\"x\",\"from\":\"a\"}"),
            fuzz_corpus.entry("\x00\x00\x00\x05hello"),
            fuzz_corpus.entry("\xff\xff\xff\xff"),
            fuzz_corpus.entry("{"),
            fuzz_corpus.entry(""),
        },
    });
}

test "admission: allowlist / prompt / open / self / empty" {
    const seeds = [_]PeerSeed{
        .{ .name = "alice", .id = "aaa" },
        .{ .name = "bob" },
    };
    try std.testing.expectEqual(Decision.refuse, admit(.allowlist, "me", "", "x", &seeds));
    try std.testing.expectEqual(Decision.refuse, admit(.open, "me", "me", "me", &seeds));
    try std.testing.expectEqual(Decision.accept, admit(.allowlist, "me", "aaa", "alice", &seeds));
    try std.testing.expectEqual(Decision.accept, admit(.allowlist, "me", "zzz", "bob", &seeds));
    try std.testing.expectEqual(Decision.refuse, admit(.allowlist, "me", "zzz", "carol", &seeds));
    try std.testing.expectEqual(Decision.pending, admit(.prompt, "me", "zzz", "carol", &seeds));
    try std.testing.expectEqual(Decision.accept, admit(.open, "me", "zzz", "carol", &seeds));
}

test "mesh map is self plus peers, wires from dm rooms, pulse when recent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const peers = [_]MapPeer{
        .{ .name = "alice", .id = "aaa" },
        .{ .name = "bob" },
    };
    const rooms = [_]MapRoom{
        .{ .room = "dm:me|alice", .messages = 4, .last_from = "alice", .last_ts = 1_700_000_010 },
        .{ .room = "ops", .messages = 2, .last_from = "bob", .last_ts = 1_699_999_000 },
    };
    const map = try buildMap(arena, .{
        .self_id = "self-1",
        .self_name = "me",
        .self_working = true,
        .mesh_enabled = false,
        .now = 1_700_000_015,
        .pulse_window = 15,
        .peers = &peers,
        .rooms = &rooms,
    });
    try std.testing.expectEqual(@as(usize, 3), map.nodes.len);
    try std.testing.expect(map.nodes[0].working);
    try std.testing.expectEqualStrings("self", map.nodes[0].state);
    try std.testing.expectEqual(@as(usize, 2), map.links.len);
    try std.testing.expectEqual(@as(usize, 1), map.pulses.len);
    try std.testing.expectEqualStrings("aaa", map.pulses[0].from);
    try std.testing.expectEqualStrings("self-1", map.pulses[0].to);
    var alice_working = false;
    for (map.nodes) |n| {
        if (std.mem.eql(u8, n.id, "aaa")) alice_working = n.working;
    }
    try std.testing.expect(alice_working);

    var out: std.Io.Writer.Allocating = .init(arena);
    var s = std.json.Stringify{ .writer = &out.writer };
    try writeMap(&s, map);
    const json = out.written();
    try std.testing.expect(std.mem.find(u8, json, "\"working\":true") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"from\":\"aaa\"") != null);
}

test "a room stamped ahead of now does not pulse or mark the speaker working" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const peers = [_]MapPeer{.{ .name = "alice", .id = "aaa" }};
    // The last word in this DM is stamped an hour ahead of this instance:
    // alice's clock is fast. The wire still exists, but alice is not
    // "talking" and the map must not hold a pulse until the clocks agree.
    const rooms = [_]MapRoom{
        .{ .room = "dm:me|alice", .messages = 1, .last_from = "alice", .last_ts = 1_700_000_015 + 3600 },
    };
    const map = try buildMap(arena, .{
        .self_id = "self-1",
        .self_name = "me",
        .self_working = false,
        .mesh_enabled = false,
        .now = 1_700_000_015,
        .pulse_window = 15,
        .peers = &peers,
        .rooms = &rooms,
    });
    try std.testing.expectEqual(@as(usize, 0), map.pulses.len);
    for (map.nodes) |n| {
        if (std.mem.eql(u8, n.id, "aaa")) try std.testing.expect(!n.working);
    }
}

test "mesh HTTP admission is loopback or a configured peer host" {
    var cfg = config_mod.Config{};
    cfg.peers = &.{
        .{ .name = "alice", .url = "http://192.168.1.10:17921" },
        .{ .name = "bob", .url = "http://box.tailnet.ts.net:17921" },
    };
    try std.testing.expect(meshHttpAllowed(&cfg, "127.0.0.1"));
    try std.testing.expect(meshHttpAllowed(&cfg, "127.9.9.9"));
    try std.testing.expect(meshHttpAllowed(&cfg, "localhost"));
    try std.testing.expect(meshHttpAllowed(&cfg, "LOCALHOST"));
    try std.testing.expect(meshHttpAllowed(&cfg, "192.168.1.10"));
    try std.testing.expect(meshHttpAllowed(&cfg, "Box.Tailnet.Ts.Net"));
    // A host that merely routes to a 0.0.0.0 listener is not a peer.
    try std.testing.expect(!meshHttpAllowed(&cfg, "192.168.1.11"));
    try std.testing.expect(!meshHttpAllowed(&cfg, "evil.example"));
    try std.testing.expect(!meshHttpAllowed(&cfg, ""));
    // A name the URL does not carry is not admitted by spelling it here.
    try std.testing.expect(!meshHttpAllowed(&cfg, "alice"));
}

test "mesh HTTP author is the configured peer for that host, never a claimed name" {
    var cfg = config_mod.Config{};
    cfg.instance.name = "self";
    cfg.peers = &.{
        .{ .name = "alice", .url = "http://192.168.1.10:17921" },
    };
    try std.testing.expectEqualStrings("self", meshHttpAuthor(&cfg, "127.0.0.1").?);
    try std.testing.expectEqualStrings("alice", meshHttpAuthor(&cfg, "192.168.1.10").?);
    try std.testing.expect(meshHttpAuthor(&cfg, "192.168.1.11") == null);
    try std.testing.expectEqualStrings("192.168.1.10", peerUrlHost("http://192.168.1.10:17921/api/chat/message").?);
    try std.testing.expect(peerUrlHost("not a url") == null);
    try std.testing.expect(peerUrlHost("/relative/path") == null);
}
