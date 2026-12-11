//! Global token usage statistics, recorded at the LLM client choke point and
//! aggregated per (provider, model).
//!
//! Every chat completion (agent runs, improve-engine proposals, ck_llm tool
//! calls, subagents) is appended to `<state_dir>/token_stats.jsonl`:
//!   {"ts":...,"provider":"kimi-k3","model":"kimi-k3","prompt_tokens":...,
//!    "completion_tokens":...,"total_tokens":...,"cache_hit":...,
//!    "cache_miss":...,"cost":0.001,"duration_ms":123,"ok":true,
//!    "http_status":200,"err":"","request_id":"http-3"}
//!
//! Aggregation groups the log by provider+model and produces one Stat per
//! group (plus a totals row), newest usage counted exactly once.

const std = @import("std");
const ensure_dir = @import("../util/ensure_dir.zig");
const append_line = @import("../util/append_line.zig");
const file_lock = @import("../util/file_lock.zig");
const log = @import("../util/log.zig");
const atomic_write = @import("../util/atomic_write.zig");
const file_tail = @import("../util/file_tail.zig");
const test_env = @import("../util/test_env.zig");

pub const stat_path = "token_stats.jsonl";
/// Hard cap on the log so a busy harness cannot grow state without bound.
pub const max_log_bytes = 32 << 20;
/// Headroom every reader must allow above the cap. The cap is enforced by the
/// *next* `append`, which trims only after seeing `size > max_log_bytes`, so a
/// log legitimately sits over the cap between the write that crossed it and the
/// write that trims it. A reader limited to exactly `max_log_bytes` fails on
/// that file, and both readers here answer a read failure with "no records",
/// which is indistinguishable from a fresh install.
pub const read_slack_bytes = 1 << 16;

pub const Record = struct {
    ts: i64,
    provider: []const u8,
    model: []const u8,
    prompt_tokens: u64,
    completion_tokens: u64,
    total_tokens: u64,
    cache_hit: u64,
    cache_miss: u64,
    cost: f64,
    duration_ms: u64,
    /// False when the completion never came back (transport, HTTP 4xx/5xx,
    /// parse). Defaults keep older log lines (successes only) readable.
    ok: bool = true,
    /// Provider HTTP status, 0 when the request never got a response.
    http_status: u16 = 0,
    /// Short error name or provider detail. Empty on success. Never a request
    /// body: those can echo prompts and credentials.
    err: []const u8 = "",
    /// Log correlation id when the call happened on an HTTP worker.
    request_id: []const u8 = "",
    /// Classifier result from auto-thinking (`low`/`medium`/`high`/`xhigh`).
    thinking_level: ?[]const u8 = null,
    /// Round-trip ms of the thinking classifier call.
    thinking_classifier_ms: ?u64 = null,
};

/// Aggregated usage for one (provider, model) pair.
pub const Stat = struct {
    provider: []const u8,
    model: []const u8,
    calls: u64 = 0,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cache_hit: u64 = 0,
    cache_miss: u64 = 0,
    cost: f64 = 0,
    duration_ms: u64 = 0,
    ok_calls: u64 = 0,
    error_calls: u64 = 0,
    thinking_low: u64 = 0,
    thinking_medium: u64 = 0,
    thinking_high: u64 = 0,
    thinking_xhigh: u64 = 0,

    pub fn errorRate(self: *const Stat) f64 {
        if (self.calls == 0) return 0;
        return @as(f64, @floatFromInt(self.error_calls)) / @as(f64, @floatFromInt(self.calls)) * 100.0;
    }

    pub fn cacheHitRate(self: *const Stat) f64 {
        // Saturating: both are u64 sums over the log, and plain `+` wraps
        // (ReleaseFast) or panics (Debug) at 2^64. Saturating keeps the
        // ratio finite and near 100% instead of dividing by a wrapped
        // near-zero denominator. Same shape as turn_stats.cacheHitRate.
        const cached = self.cache_hit +| self.cache_miss;
        if (cached == 0) return 0;
        return @as(f64, @floatFromInt(self.cache_hit)) / @as(f64, @floatFromInt(cached)) * 100.0;
    }

    pub fn tokensPerSec(self: *const Stat) f64 {
        if (self.duration_ms == 0) return 0;
        return @as(f64, @floatFromInt(self.total_tokens)) / (@as(f64, @floatFromInt(self.duration_ms)) / 1000.0);
    }
};

/// Adds two costs, saturating at the largest finite f64. A per-1M rate is
/// operator-supplied and only checked for being non-negative, so a running
/// total can reach +inf on an absurd rate or enough turns. Every surface that
/// reports a cost prints it with `{d:.6}`, which writes `inf`: an invalid JSON
/// token in `/api/stats` and in the `cost` field of the next
/// state/token_stats.jsonl record. Saturating keeps the output parseable.
///
/// Saturation is not the negative guard. `addCost(0, -1.5)` is a finite sum,
/// so a negative term survives it and subtracts real spend from a real total.
/// `sanitizedCost` is where that is refused.
pub fn addCost(a: f64, b: f64) f64 {
    if (!std.math.isFinite(a) or !std.math.isFinite(b)) return std.math.floatMax(f64);
    const sum = a + b;
    return if (std.math.isFinite(sum)) sum else std.math.floatMax(f64);
}

/// What a logged cost contributes. A cost is never negative and never
/// non-finite, so a record carrying one is not a cost record: `1e999` parses
/// to `+inf` (`std.json` does not refuse an out-of-range float) and a
/// hand-edited or truncated line can carry a negative.
///
/// Both parsers of the log call this. `parseRecords` carried the rule inline
/// and `aggregateFold` did not, so one file reported one cost through
/// `clanker stats` and another through `loadAll`.
pub fn sanitizedCost(c: f64) f64 {
    return if (std.math.isFinite(c) and c >= 0) c else 0;
}

fn subPath(arena: std.mem.Allocator, state_dir: []const u8) ![]const u8 {
    if (state_dir.len == 0) return stat_path;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ state_dir, stat_path });
}

// ----------------------------------------------------------------- appending --

/// Appends one usage record. Best-effort: failures are logged, never fatal;
/// a stats write must not break a chat completion. O(1) append via a
/// truncate-free open + seek to end.
///
/// The writer is not single: this is the LLM client choke point, so every
/// connection thread, every `ToolWorker` and every subagent thread reaches
/// it, and several clanker processes write the same file. The `file_lock`
/// below, not any caller-side assumption, is what keeps the read-size-then-
/// write pair from two writers landing on the same offset.
pub fn append(base: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, state_dir: []const u8, rec: Record) void {
    if (state_dir.len > 0) ensure_dir.ensureDir(base, io, state_dir) catch |err| {
        log.log(.warn, "[stats] mkdir failed: {s}", .{@errorName(err)});
        return;
    };
    const path = subPath(arena, state_dir) catch |err| {
        log.log(.warn, "[stats] path build failed: {s}", .{@errorName(err)});
        return;
    };

    // Keep trimming and appending in one critical section. Locking the data
    // file itself is insufficient because trimLog replaces its inode: a
    // waiter that already opened the old inode could append to an unlinked
    // file after the replacement and silently lose the record.
    const lock_dir = if (state_dir.len == 0) "." else state_dir;
    var guard = file_lock.acquire(io, base, lock_dir, "token_stats", arena);
    defer guard.release();

    // Trim the log when it outgrows the cap. Done before the file is opened
    // below because trimming atomically replaces it.
    if (base.statFile(io, path, .{})) |st| {
        // Reported, not fatal: the append below still succeeds, but a trim that
        // keeps failing is the difference between a bounded log and one that
        // grows until the disk fills, and nothing else on this path would ever
        // say so. Every other failure here logs; this one used to be the
        // exception.
        if (st.size > max_log_bytes) trimLog(base, io, gpa, arena, path) catch |err|
            log.log(.warn, "[stats] trim of {s} failed ({d} bytes over cap): {s}", .{ path, st.size -| max_log_bytes, @errorName(err) });
    } else |_| {}

    var line_buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line_buf);
    var s = std.json.Stringify{ .writer = &w, .options = .{ .emit_null_optional_fields = false } };
    s.write(rec) catch |err| {
        log.log(.warn, "[stats] encode failed: {s}", .{@errorName(err)});
        return;
    };
    const line = line_buf[0..w.end];

    // Several clanker processes write this file at once: an agent run, the
    // staged evals a promotion gate spawns, anything else driving the CLI. The
    // offset used to come from a stat taken before the file was even opened,
    // so two writers could read the same size and write to the same place,
    // and one record simply replaced the other. Nothing reported it: the file
    // stayed valid JSONL, just short.
    //
    // The lock makes the read-size-then-write pair atomic between cooperating
    // writers, and the size is taken from the locked handle rather than from
    // before it.
    const file = base.createFile(io, path, .{ .truncate = false, .lock = .exclusive, .permissions = atomic_write.private_file }) catch |err| {
        log.log(.warn, "[stats] open failed: {s}", .{@errorName(err)});
        return;
    };
    defer file.close(io);
    append_line.appendLine(io, file, line) catch |err| {
        log.log(.warn, "[stats] append failed: {s}", .{@errorName(err)});
    };
}

/// Rewrites the log keeping only the newest lines (used when it hits the cap).
fn trimLog(base: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) !void {
    _ = arena;
    // A failed earlier trim can leave the file far past the cap. Reading from
    // the end keeps the newest lines in a bounded buffer; a whole-file read
    // limited to the cap plus slack failed with StreamTooLong on exactly the
    // file that needed trimming, so the log kept growing.
    const raw = try file_tail.readTail(base, io, gpa, path, max_log_bytes);
    defer gpa.free(raw);
    const out = try file_tail.joinNewestLines(gpa, raw, 1000);
    defer gpa.free(out);
    try atomic_write.writeFilePerms(io, base, path, out, atomic_write.private_file);
}

// -------------------------------------------------------------- aggregation --

/// Reads the whole log, skipping unparseable lines, as arena-owned Records.
/// Empty/missing log -> empty. Shared by `loadAll` and `aggregate` so the
/// read + line-split + parse loop cannot drift between them.
fn parseRecords(base: std.Io.Dir, io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]Record {
    var out: std.ArrayList(Record) = .empty;
    const raw = base.readFileAlloc(io, path, arena, .limited(max_log_bytes + read_slack_bytes)) catch |err| {
        // Missing is the ordinary case (nothing has run yet) and stays quiet.
        // Anything else -- unreadable, or past the cap plus its slack -- would
        // otherwise report zero usage as if the harness had never run.
        if (err != error.FileNotFound) log.log(.warn, "[stats] read of {s} failed: {s}", .{ path, @errorName(err) });
        return &[_]Record{};
    };
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var rec = std.json.parseFromSliceLeaky(Record, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        // Same rule `aggregateFold` applies below, so one file reports one
        // cost whichever path reads it. See `sanitizedCost` for why a logged
        // cost needs refusing at all: `1e999` parses to +inf, and the surface
        // that prints it (`{d:.6}` in statsJSON) then writes the invalid JSON
        // token `inf` back into this file.
        rec.cost = sanitizedCost(rec.cost);
        try out.append(arena, rec);
    }
    return out.toOwnedSlice(arena);
}

/// Parses the whole log (arena-owned Records). Empty/missing log -> empty.
/// An alloc failure building the path propagates like `aggregate`'s: it is
/// not the same fact as an empty log, and every caller here already handles
/// the error union.
pub fn loadAll(base: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, state_dir: []const u8) ![]Record {
    _ = gpa;
    const path = try subPath(arena, state_dir);
    return parseRecords(base, io, arena, path);
}

/// One stat-validated cache entry for `aggregate`.
///
/// The log is capped at 32 MiB (~150k records), and every stats surface
/// (`clanker stats`, `/api/stats`, `ck_stats` from the model_stats guest)
/// lands here. Between appends the file is unchanged, so the second and later
/// calls re-read and re-parse up to 32 MiB for a handful of rows they already
/// produced. The cache is validated by the file's stat (inode + size + mtime):
/// appends change size, and a trim's atomic rename changes the inode, so a
/// stat match is a sound "nothing changed" answer. One entry, replaced (old
/// freed) on any change -- the same page-allocator-owned, stat-validated shape
/// as the wasm cache in src/sandbox/runtime.zig.
///
/// The entry is never handed out. A replaced entry is freed the moment the
/// version moves, and a reader from an earlier call may still be walking its
/// rows: `store` freeing the old version was a use-after-free for every
/// concurrent `ck_stats` that overlapped an append, and no amount of locking
/// inside the cache closes that window once the slice has escaped the lock.
/// `get` therefore copies the rows into the caller's arena under the lock, and
/// `store` takes ownership of whatever it is handed, freeing what it keeps no
/// longer. The result is arena-owned, so callers must not free it (none do:
/// ckStats consumes it into a fresh arena immediately).
const AggregateCache = struct {
    const gpa = std.heap.page_allocator;

    const Entry = struct {
        path: []const u8,
        inode: u64,
        size: u64,
        mtime_ns: i96,
        stats: []Stat,
    };

    var mutex: std.atomic.Mutex = .unlocked;
    var entry: ?Entry = null;

    /// Spin on the raw mutex: the critical section is one stat-field compare,
    /// so a parked thread would cost more than it saves (same shape as the
    /// live bus's Spin in src/serve/live.zig).
    fn lock() void {
        while (!mutex.tryLock()) std.Thread.yield() catch {};
    }

    /// Copies the cached rows into `arena` when `(path, st)` is the cached
    /// version, and answers null on a miss. The copy is what makes handing out
    /// a hit safe: the entry can be freed by a later `store` at any moment
    /// after this lock is dropped, and a caller reading the cache's own memory
    /// from outside the lock would be reading freed pages.
    fn get(path: []const u8, st: FileStat, arena: std.mem.Allocator) ?[]Stat {
        lock();
        defer mutex.unlock();
        const e = entry orelse return null;
        if (e.inode != @as(u64, @intCast(st.inode))) return null;
        if (e.size != st.size) return null;
        if (e.mtime_ns != st.mtime.nanoseconds) return null;
        if (!std.mem.eql(u8, e.path, path)) return null;
        return copyOut(arena, e.stats) catch null;
    }

    /// Stores `stats` for `(path, st)`, taking ownership of the slice: it is
    /// either kept as the entry or freed here. When an entry for the same
    /// version is already present, the first store wins and this call's freshly
    /// computed copy is freed instead -- two threads can miss on the same file
    /// version at once, both fold, and both store. A different version replaces
    /// the old entry; that free is only sound because no reader holds the old
    /// entry's memory. An allocation failure for the path keeps the previous
    /// entry and frees the new one rather than leaking it.
    fn store(path: []const u8, st: FileStat, stats: []Stat) void {
        lock();
        defer mutex.unlock();
        if (entry) |old| {
            const same_version = old.inode == @as(u64, @intCast(st.inode)) and
                old.size == st.size and
                old.mtime_ns == st.mtime.nanoseconds and
                std.mem.eql(u8, old.path, path);
            if (same_version) {
                freeStats(stats);
                return;
            }
            freeEntry(old);
        }
        const owned_path = gpa.dupe(u8, path) catch {
            freeStats(stats);
            return;
        };
        entry = .{
            .path = owned_path,
            .inode = @as(u64, @intCast(st.inode)),
            .size = st.size,
            .mtime_ns = st.mtime.nanoseconds,
            .stats = stats,
        };
    }

    /// Rows plus their two names, copied into the caller's arena. Names are
    /// re-duped rather than aliased, since the source may be cache-owned memory
    /// that a later `store` frees.
    fn copyOut(arena: std.mem.Allocator, stats: []const Stat) ![]Stat {
        const out = try arena.alloc(Stat, stats.len);
        for (stats, out) |src, *dst| {
            dst.* = src;
            dst.provider = try arena.dupe(u8, src.provider);
            dst.model = try arena.dupe(u8, src.model);
        }
        return out;
    }

    fn freeStats(stats: []Stat) void {
        for (stats) |s| {
            gpa.free(s.provider);
            gpa.free(s.model);
        }
        gpa.free(stats);
    }

    fn freeEntry(e: Entry) void {
        freeStats(e.stats);
        gpa.free(e.path);
    }
};

const FileStat = std.Io.File.Stat;

/// The cached entry's rows, for tests that assert a hit did not rebuild it.
/// The cache never hands this out to production callers (see `copyOut`).
fn cachedEntryPtr() ?[*]const Stat {
    AggregateCache.lock();
    defer AggregateCache.mutex.unlock();
    const e = AggregateCache.entry orelse return null;
    return e.stats.ptr;
}

/// Groups records by (provider, model), newest-first by total tokens.
///
/// The result belongs to `arena`, never to the cache: a concurrent call that
/// sees a newer log replaces the cached entry and frees it, so a slice handed
/// out from under the cache lock would be reading freed memory for as long as
/// the caller walked it. Folding the log line by line rather than through
/// `parseRecords` keeps the per-line parse in a scratch arena that resets
/// immediately; only a group's first sighting copies its names into the cache
/// allocator.
pub fn aggregate(base: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, state_dir: []const u8) ![]Stat {
    // An alloc failure here is not "no usage recorded": the one caller
    // (ck_stats) already turns an aggregate error into a visible invalid-arg
    // reply, while an empty slice reads as a harness that never ran. Propagate.
    const path = try subPath(arena, state_dir);
    const st = base.statFile(io, path, .{}) catch |err| {
        // Missing is the ordinary case (nothing has run yet) and stays quiet.
        // Anything else -- unreadable, or past the cap plus its slack -- would
        // otherwise report zero usage as if the harness had never run.
        if (err != error.FileNotFound) log.log(.warn, "[stats] read of {s} failed: {s}", .{ path, @errorName(err) });
        return &.{};
    };
    if (AggregateCache.get(path, st, arena)) |cached| return cached;
    const stats = aggregateFold(base, io, gpa, path) catch |err| switch (err) {
        // A read that fails after a successful stat (a mid-flight trim, a
        // permission flip) must not be stored: an entry would pin "no usage"
        // until the log next changes. Answer nothing this call; the next one
        // re-stats and retries.
        error.LogUnreadable => return &.{},
        else => return err,
    };
    // Copy out before storing: `store` takes ownership of what it is handed,
    // so the caller's rows have to exist independently of the entry.
    const out = try AggregateCache.copyOut(arena, stats);
    AggregateCache.store(path, st, stats);
    return out;
}

/// The read + fold half of `aggregate`, allocating the group rows from the
/// cache's allocator so the public function can hand back process-stable
/// memory. A read that fails after the stat returns `error.LogUnreadable`
/// rather than an empty slice, so the caller can leave the cache alone; a
/// genuinely empty log reads as zero rows and is cached like any other
/// version. OutOfMemory propagates. The map keys are scratch-only (each `Stat`
/// row carries its own duped names) and are freed with the map; the row names
/// in `out` are freed by `AggregateCache.store`.
fn freeGroupKeys(alloc: std.mem.Allocator, by_key: *std.array_hash_map.String(Stat)) void {
    var it = by_key.iterator();
    while (it.next()) |e| alloc.free(e.key_ptr.*);
}

fn aggregateFold(base: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]Stat {
    const raw = base.readFileAlloc(io, path, gpa, .limited(max_log_bytes + read_slack_bytes)) catch |err| {
        if (err != error.FileNotFound) log.log(.warn, "[stats] read of {s} failed: {s}", .{ path, @errorName(err) });
        return error.LogUnreadable;
    };
    defer gpa.free(raw);

    const alloc = AggregateCache.gpa;

    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var by_key: std.array_hash_map.String(Stat) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        defer _ = scratch_state.reset(.retain_capacity);
        const r = std.json.parseFromSliceLeaky(Record, scratch, line, .{ .ignore_unknown_fields = true }) catch continue;
        const key = std.fmt.allocPrint(scratch, "{s}/{s}", .{ r.provider, r.model }) catch continue;
        const gop = try by_key.getOrPut(alloc, key);
        if (!gop.found_existing) {
            // The key and both names live in `scratch`, which is about to be
            // reset; a group survives the loop, so it owns copies in the
            // cache allocator (freed when the cache entry is replaced).
            gop.key_ptr.* = try alloc.dupe(u8, key);
            gop.value_ptr.* = .{
                .provider = try alloc.dupe(u8, r.provider),
                .model = try alloc.dupe(u8, r.model),
            };
        }
        // Saturating throughout (`+|`): plain `+=` wraps in ReleaseFast and
        // panics in Debug once a hand-edited or corrupt log line carries a
        // near-max token count. A wrapped total then reads as near-zero
        // usage and breaks every rate derived from it.
        gop.value_ptr.calls +|= 1;
        gop.value_ptr.prompt_tokens +|= r.prompt_tokens;
        gop.value_ptr.completion_tokens +|= r.completion_tokens;
        gop.value_ptr.total_tokens +|= r.total_tokens;
        gop.value_ptr.cache_hit +|= r.cache_hit;
        gop.value_ptr.cache_miss +|= r.cache_miss;
        gop.value_ptr.cost = addCost(gop.value_ptr.cost, sanitizedCost(r.cost));
        gop.value_ptr.duration_ms +|= r.duration_ms;
        if (r.ok) gop.value_ptr.ok_calls +|= 1 else gop.value_ptr.error_calls +|= 1;
        if (r.ok) if (r.thinking_level) |level| {
            if (std.mem.eql(u8, level, "low")) gop.value_ptr.thinking_low +|= 1;
            if (std.mem.eql(u8, level, "medium")) gop.value_ptr.thinking_medium +|= 1;
            if (std.mem.eql(u8, level, "high")) gop.value_ptr.thinking_high +|= 1;
            if (std.mem.eql(u8, level, "xhigh")) gop.value_ptr.thinking_xhigh +|= 1;
        };
    }
    const out = alloc.alloc(Stat, by_key.count()) catch |err| {
        freeGroupKeys(alloc, &by_key);
        return err;
    };
    var idx: usize = 0;
    var it = by_key.iterator();
    while (it.next()) |kv| {
        out[idx] = kv.value_ptr.*;
        idx += 1;
    }
    // The keys are scratch: every `Stat` row owns its own duped provider and
    // model, and nothing past this point reads the map. `deinit` frees the
    // slots, not what they point at, so without this every refold leaked one
    // string per (provider, model) group from the page allocator -- and a
    // serve process refolds on every log append, since an append is exactly
    // what invalidates the cached entry.
    freeGroupKeys(alloc, &by_key);
    by_key.deinit(alloc);
    // provider/model within an equal total. The rows are gathered from a hash
    // map, so a sort on `total_tokens` alone (or on nothing, for the
    // never-used models that all sit at zero) leaves the order to the map's
    // iteration order, which is a fact about insertion sequence and capacity
    // rather than about the log. The table then printed rows in an order
    // nothing in it explains.
    std.mem.sort(Stat, out, {}, struct {
        fn lessThan(_: void, a: Stat, b: Stat) bool {
            if (a.total_tokens != b.total_tokens) return a.total_tokens > b.total_tokens;
            if (!std.mem.eql(u8, a.provider, b.provider)) {
                return std.mem.lessThan(u8, a.provider, b.provider);
            }
            return std.mem.lessThan(u8, a.model, b.model);
        }
    }.lessThan);
    return out;
}

/// Sums a slice of stats into one totals row (empty provider/model).
/// Saturating (`+|`) for the same reason `aggregateFold` is: two rows each
/// near u64 max must not wrap the total to a near-zero value.
pub fn totals(stats: []const Stat) Stat {
    var t = Stat{ .provider = "", .model = "" };
    for (stats) |s| {
        t.calls +|= s.calls;
        t.prompt_tokens +|= s.prompt_tokens;
        t.completion_tokens +|= s.completion_tokens;
        t.total_tokens +|= s.total_tokens;
        t.cache_hit +|= s.cache_hit;
        t.cache_miss +|= s.cache_miss;
        t.cost = addCost(t.cost, s.cost);
        t.duration_ms +|= s.duration_ms;
        t.ok_calls +|= s.ok_calls;
        t.error_calls +|= s.error_calls;
        t.thinking_low +|= s.thinking_low;
        t.thinking_medium +|= s.thinking_medium;
        t.thinking_high +|= s.thinking_high;
        t.thinking_xhigh +|= s.thinking_xhigh;
    }
    return t;
}

/// Serializes {ok, stats, totals} for the ck_stats host fn and /api/stats.
///
/// The body grows to fit. It used to be built in a fixed 64 KiB buffer, which
/// is a ceiling on a list with no bound: one row per (provider, model) pair
/// ever recorded, at roughly 400 bytes each. Past ~150 pairs -- an OpenRouter
/// or `clanker compare` user reaches that without trying -- the write failed
/// and `ck_stats` answered `too_large`, so the whole stats surface went from
/// working to erroring on a threshold nothing announced.
pub fn statsJSON(arena: std.mem.Allocator, stats: []const Stat, total: Stat) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var s = std.json.Stringify{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("stats");
    try s.beginArray();
    for (stats) |st| {
        try s.beginObject();
        try s.objectField("provider");
        try s.write(st.provider);
        try s.objectField("model");
        try s.write(st.model);
        try s.objectField("calls");
        try s.print("{d}", .{st.calls});
        try s.objectField("prompt_tokens");
        try s.print("{d}", .{st.prompt_tokens});
        try s.objectField("completion_tokens");
        try s.print("{d}", .{st.completion_tokens});
        try s.objectField("total_tokens");
        try s.print("{d}", .{st.total_tokens});
        try s.objectField("cache_hit");
        try s.print("{d}", .{st.cache_hit});
        try s.objectField("cache_miss");
        try s.print("{d}", .{st.cache_miss});
        try s.objectField("cache_hit_rate");
        try s.print("{d:.1}", .{st.cacheHitRate()});
        try s.objectField("tokens_per_sec");
        try s.print("{d:.1}", .{st.tokensPerSec()});
        try s.objectField("cost");
        try s.print("{d:.6}", .{st.cost});
        try s.objectField("duration_ms");
        try s.print("{d}", .{st.duration_ms});
        try s.objectField("ok_calls");
        try s.print("{d}", .{st.ok_calls});
        try s.objectField("error_calls");
        try s.print("{d}", .{st.error_calls});
        try s.objectField("error_rate");
        try s.print("{d:.1}", .{st.errorRate()});
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("totals");
    try s.beginObject();
    try s.objectField("calls");
    try s.print("{d}", .{total.calls});
    try s.objectField("prompt_tokens");
    try s.print("{d}", .{total.prompt_tokens});
    try s.objectField("completion_tokens");
    try s.print("{d}", .{total.completion_tokens});
    try s.objectField("total_tokens");
    try s.print("{d}", .{total.total_tokens});
    try s.objectField("cache_hit_rate");
    try s.print("{d:.1}", .{total.cacheHitRate()});
    try s.objectField("tokens_per_sec");
    try s.print("{d:.1}", .{total.tokensPerSec()});
    try s.objectField("cost");
    try s.print("{d:.6}", .{total.cost});
    try s.objectField("ok_calls");
    try s.print("{d}", .{total.ok_calls});
    try s.objectField("error_calls");
    try s.print("{d}", .{total.error_calls});
    try s.objectField("error_rate");
    try s.print("{d:.1}", .{total.errorRate()});
    try s.objectField("thinking_distribution");
    try s.beginObject();
    try s.objectField("low");
    try s.print("{d}", .{total.thinking_low});
    try s.objectField("medium");
    try s.print("{d}", .{total.thinking_medium});
    try s.objectField("high");
    try s.print("{d}", .{total.thinking_high});
    try s.objectField("xhigh");
    try s.print("{d}", .{total.thinking_xhigh});
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return out.toOwnedSlice();
}

// ------------------------------------------------------------------- tests --

test "a non-finite or absurd cost in the log cannot reach the JSON surfaces" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    // Hand-written lines: `1e999` parses to +inf, `-1` is not a cost, and
    // two 1e308 records sum past the largest finite f64. Every stats surface
    // prints cost with `{d:.6}`, which writes `inf` -- an invalid JSON token
    // that breaks the next reader of /api/stats and of this file.
    const lines =
        \\{"ts":1,"provider":"p","model":"m","prompt_tokens":10,"completion_tokens":1,"total_tokens":11,"cache_hit":0,"cache_miss":0,"cost":1e999,"duration_ms":10,"ok":true}
        \\{"ts":2,"provider":"p","model":"m","prompt_tokens":10,"completion_tokens":1,"total_tokens":11,"cache_hit":0,"cache_miss":0,"cost":-1,"duration_ms":10,"ok":true}
        \\{"ts":3,"provider":"p","model":"m","prompt_tokens":10,"completion_tokens":1,"total_tokens":11,"cache_hit":0,"cache_miss":0,"cost":1e308,"duration_ms":10,"ok":true}
        \\{"ts":4,"provider":"p","model":"m","prompt_tokens":10,"completion_tokens":1,"total_tokens":11,"cache_hit":0,"cache_miss":0,"cost":1e308,"duration_ms":10,"ok":true}
        \\
    ;
    try env.tmp.dir.writeFile(io, .{ .sub_path = stat_path, .data = lines });

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), stats.len);
    try std.testing.expect(std.math.isFinite(stats[0].cost));
    try std.testing.expect(stats[0].cost >= 0);

    const t = totals(stats);
    try std.testing.expect(std.math.isFinite(t.cost));

    // The whole point: the serialized row is parseable JSON again.
    const json = try statsJSON(arena, stats, t);
    try std.testing.expect(std.mem.indexOf(u8, json, "inf") == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    try std.testing.expectEqual(@as(i64, 4), parsed.object.get("stats").?.array.items[0].object.get("calls").?.integer);
}

test "near-max token counts saturate instead of wrapping the totals" {
    const rows = [_]Stat{
        .{ .provider = "a", .model = "m", .calls = std.math.maxInt(u64), .prompt_tokens = std.math.maxInt(u64) - 5, .total_tokens = std.math.maxInt(u64) - 5, .cache_hit = std.math.maxInt(u64), .cache_miss = std.math.maxInt(u64), .duration_ms = std.math.maxInt(u64) - 5 },
        .{ .provider = "b", .model = "m", .calls = 10, .prompt_tokens = 100, .total_tokens = 100, .cache_hit = 1, .cache_miss = 1, .duration_ms = 100 },
    };
    const t = totals(&rows);
    try std.testing.expectEqual(std.math.maxInt(u64), t.calls);
    try std.testing.expectEqual(std.math.maxInt(u64), t.prompt_tokens);
    try std.testing.expectEqual(std.math.maxInt(u64), t.total_tokens);
    try std.testing.expectEqual(std.math.maxInt(u64), t.duration_ms);
    // Both hit and miss saturate at max, so the rate stays 100; a wrapped
    // pair would both read 0 and the rate would fall to 0.
    try std.testing.expectApproxEqAbs(@as(f64, 100), t.cacheHitRate(), 0.001);
}

test "a negative cost in the log reads as zero, on the cached path too" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    // The non-finite test above only proves the SUM is finite: its `-1` rides
    // along with two 1e308 records, so the sum saturates and the negative is
    // invisible. A log whose only damage is the negative is the shape that
    // shows it. `parseRecords` (the `loadAll` path) has always refused a
    // negative cost outright; `aggregateFold` -- the cached path every
    // `clanker stats`, `GET /api/stats` and `ck_stats` takes -- folded it in
    // unguarded, so the same file reported no cost on one path and a negative
    // cost on the other.
    const lines =
        \\{"ts":1,"provider":"p","model":"m","prompt_tokens":10,"completion_tokens":1,"total_tokens":11,"cache_hit":0,"cache_miss":0,"cost":-1.5,"duration_ms":10,"ok":true}
        \\
    ;
    try env.tmp.dir.writeFile(io, .{ .sub_path = stat_path, .data = lines });

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), stats.len);
    try std.testing.expect(stats[0].cost >= 0);
    try std.testing.expectEqual(@as(f64, 0), stats[0].cost);

    // Same rule through the other parser of the same file, so the two cannot
    // drift again: the divergence was that only one of them had the guard.
    const all = try loadAll(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqual(@as(f64, 0), all[0].cost);
}

test "append + aggregate groups by provider/model and sums" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    const mk = struct {
        fn r(provider: []const u8, model: []const u8, prompt: u64, comp: u64, hit: u64, miss: u64) Record {
            return .{
                .ts = 1,
                .provider = provider,
                .model = model,
                .prompt_tokens = prompt,
                .completion_tokens = comp,
                .total_tokens = prompt + comp,
                .cache_hit = hit,
                .cache_miss = miss,
                .cost = 0.01,
                .duration_ms = 100,
            };
        }
    }.r;

    append(env.tmp.dir, io, std.testing.allocator, arena, "", mk("kimi-k3", "kimi-k3", 100, 20, 80, 20));
    append(env.tmp.dir, io, std.testing.allocator, arena, "", mk("kimi-k3", "kimi-k3", 200, 30, 200, 30));
    append(env.tmp.dir, io, std.testing.allocator, arena, "", mk("deepseek", "deepseek-v4-flash", 1000, 50, 900, 100));

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 2), stats.len);
    // Sorted by total tokens desc: deepseek (1050) before kimi (350).
    try std.testing.expectEqualStrings("deepseek", stats[0].provider);
    try std.testing.expectEqual(@as(u64, 1), stats[0].calls);
    try std.testing.expectEqual(@as(u64, 1050), stats[0].total_tokens);
    try std.testing.expectEqual(@as(u64, 900), stats[0].cache_hit);
    try std.testing.expectEqual(@as(u64, 100), stats[0].cache_miss);
    try std.testing.expectEqual(@as(u64, 2), stats[1].calls);
    try std.testing.expectEqual(@as(u64, 350), stats[1].total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 90.0), stats[0].cacheHitRate(), 0.01);
    // Saturating denominator: a log whose hit+miss crosses u64 max must
    // read ~100%, not divide by a wrapped near-zero total.
    const saturated = Stat{ .provider = "p", .model = "m", .cache_hit = std.math.maxInt(u64), .cache_miss = std.math.maxInt(u64) };
    try std.testing.expectApproxEqAbs(@as(f64, 100), saturated.cacheHitRate(), 0.001);
    try std.testing.expectEqual(@as(u64, 1), stats[0].ok_calls);
    try std.testing.expectEqual(@as(u64, 0), stats[0].error_calls);

    const t = totals(stats);
    try std.testing.expectEqual(@as(u64, 3), t.calls);
    try std.testing.expectEqual(@as(u64, 3), t.ok_calls);
    try std.testing.expectEqual(@as(u64, 0), t.error_calls);
    try std.testing.expectEqual(@as(u64, 1400), t.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.03), t.cost, 0.0001);
}

test "models that tie on tokens list in provider/model order, not map order" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    // Three models with identical totals: the shape every never-used model
    // contributes, since they all sit at zero. Aggregate gathers them from a
    // hash map, so a sort on the total alone leaves the order to the map's
    // per-run layout and `clanker stats` prints a different table each run.
    for ([_]struct { []const u8, []const u8 }{
        .{ "openai", "gpt-5" },
        .{ "anthropic", "claude-sonnet-5" },
        .{ "anthropic", "claude-opus-5" },
    }) |pair| {
        append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
            .ts = 1,
            .provider = pair[0],
            .model = pair[1],
            .prompt_tokens = 10,
            .completion_tokens = 2,
            .total_tokens = 12,
            .cache_hit = 0,
            .cache_miss = 10,
            .cost = 0,
            .duration_ms = 20,
        });
    }

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 3), stats.len);
    const expect = [_]struct { provider: []const u8, model: []const u8 }{
        .{ .provider = "anthropic", .model = "claude-opus-5" },
        .{ .provider = "anthropic", .model = "claude-sonnet-5" },
        .{ .provider = "openai", .model = "gpt-5" },
    };
    for (stats, expect) |got, want| {
        try std.testing.expectEqualStrings(want.provider, got.provider);
        try std.testing.expectEqualStrings(want.model, got.model);
    }
}

test "failed records count toward error_rate and older lines stay successes" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 1,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 10,
        .completion_tokens = 2,
        .total_tokens = 12,
        .cache_hit = 0,
        .cache_miss = 10,
        .cost = 0,
        .duration_ms = 20,
    });
    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 2,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 0,
        .completion_tokens = 0,
        .total_tokens = 0,
        .cache_hit = 0,
        .cache_miss = 0,
        .cost = 0,
        .duration_ms = 5,
        .ok = false,
        .http_status = 503,
        .err = "service_unavailable",
        .request_id = "http-9",
    });

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), stats.len);
    try std.testing.expectEqual(@as(u64, 2), stats[0].calls);
    try std.testing.expectEqual(@as(u64, 1), stats[0].ok_calls);
    try std.testing.expectEqual(@as(u64, 1), stats[0].error_calls);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), stats[0].errorRate(), 0.01);

    // A pre-field line (no ok/err) must parse as a success so historical
    // logs do not suddenly look like a 100% error rate.
    const recs = try loadAll(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expect(recs[0].ok);
    try std.testing.expectEqual(@as(u16, 0), recs[0].http_status);
    try std.testing.expect(!recs[1].ok);
    try std.testing.expectEqual(@as(u16, 503), recs[1].http_status);
    try std.testing.expectEqualStrings("http-9", recs[1].request_id);

    const json_out = try statsJSON(arena, stats, totals(stats));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_out, .{});
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("totals").?.object.get("error_calls").?.integer);
}

test "legacy token_stats lines without ok default to success" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line =
        \\{"ts":1,"provider":"p","model":"m","prompt_tokens":1,"completion_tokens":1,"total_tokens":2,"cache_hit":0,"cache_miss":1,"cost":0.0,"duration_ms":1}
    ;
    const rec = try std.json.parseFromSliceLeaky(Record, arena, line, .{ .ignore_unknown_fields = true });
    try std.testing.expect(rec.ok);
    try std.testing.expectEqual(@as(u16, 0), rec.http_status);
    try std.testing.expectEqualStrings("", rec.err);
    try std.testing.expectEqualStrings("", rec.request_id);
}

test "statsJSON serializes stats + totals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stats = [_]Stat{.{ .provider = "kimi-k3", .model = "kimi-k3", .calls = 2, .total_tokens = 350, .cache_hit = 280, .cache_miss = 70 }};
    const json_out = try statsJSON(arena, &stats, totals(&stats));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_out, .{});
    try std.testing.expect(parsed.object.get("ok").?.bool);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("stats").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 350), parsed.object.get("stats").?.array.items[0].object.get("total_tokens").?.integer);
    const totals_obj = parsed.object.get("totals").?.object;
    try std.testing.expectEqual(@as(i64, 2), totals_obj.get("calls").?.integer);
    try std.testing.expectEqual(@as(i64, 350), totals_obj.get("total_tokens").?.integer);
    try std.testing.expect(totals_obj.get("cost") != null);
}

test "statsJSON serializes more pairs than a fixed buffer held" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One row per (provider, model) pair ever recorded, and nothing bounds how
    // many of those a harness accumulates. At ~400 bytes a row the old 64 KiB
    // buffer ran out around 150, and `ck_stats` turned that into `too_large`.
    const pairs = 600;
    const stats = try arena.alloc(Stat, pairs);
    for (stats, 0..) |*st, i| {
        st.* = .{
            .provider = try std.fmt.allocPrint(arena, "openrouter-{d}", .{i}),
            .model = try std.fmt.allocPrint(arena, "vendor/some-fairly-long-model-name-{d}", .{i}),
            .calls = 1,
            .total_tokens = 2,
            .ok_calls = 1,
        };
    }

    const json_out = try statsJSON(arena, stats, totals(stats));
    try std.testing.expect(json_out.len > 64 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_out, .{});
    try std.testing.expectEqual(@as(usize, pairs), parsed.object.get("stats").?.array.items.len);
    try std.testing.expectEqual(@as(i64, pairs), parsed.object.get("totals").?.object.get("calls").?.integer);
}

test "an over-cap log still aggregates instead of reporting no usage" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    // `append` trims only on the write *after* the cap is crossed, so a log
    // sitting just over it is a state the writer produces on purpose. A reader
    // limited to exactly the cap failed here and answered "no records", which
    // reads as a fresh install rather than as a read that did not happen.
    const line =
        \\{"ts":1,"provider":"p","model":"m","prompt_tokens":1,"completion_tokens":1,"total_tokens":2,"cache_hit":0,"cache_miss":1,"cost":0.0,"duration_ms":1}
    ;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    while (body.items.len <= max_log_bytes) {
        try body.appendSlice(std.testing.allocator, line);
        try body.append(std.testing.allocator, '\n');
    }
    try env.tmp.dir.writeFile(io, .{ .sub_path = stat_path, .data = body.items });

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), stats.len);
    try std.testing.expect(stats[0].calls > 0);
    try std.testing.expectEqual(stats[0].calls * 2, stats[0].total_tokens);
}

test "an unreadable log is not cached as zero usage" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    // The slot is process-wide and other tests fill it; start empty so the
    // assertion below sees only what this test stored.
    AggregateCache.lock();
    if (AggregateCache.entry) |e| AggregateCache.freeEntry(e);
    AggregateCache.entry = null;
    AggregateCache.mutex.unlock();

    // A directory at the log path stats fine but fails to read: exactly the
    // post-stat read failure (a mid-flight trim, a permission flip) that must
    // answer "nothing this call", never be remembered as "no usage".
    try env.tmp.dir.createDirPath(io, stat_path);
    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 0), stats.len);

    {
        AggregateCache.lock();
        defer AggregateCache.mutex.unlock();
        try std.testing.expect(AggregateCache.entry == null);
    }

    // The same path serving a real log afterwards aggregates normally.
    try env.tmp.dir.deleteDir(io, stat_path);
    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 1,
        .provider = "p",
        .model = "m",
        .prompt_tokens = 1,
        .completion_tokens = 1,
        .total_tokens = 2,
        .cache_hit = 0,
        .cache_miss = 1,
        .cost = 0.0,
        .duration_ms = 1,
    });
    const after = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(@as(u64, 1), after[0].calls);
}

test "thinking metadata aggregates into CLI and API distributions" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    for ([_][]const u8{ "low", "high", "high", "xhigh" }) |level| {
        append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
            .ts = 1,
            .provider = "p",
            .model = "m",
            .prompt_tokens = 1,
            .completion_tokens = 1,
            .total_tokens = 2,
            .cache_hit = 0,
            .cache_miss = 1,
            .cost = 0,
            .duration_ms = 1,
            .thinking_level = level,
            .thinking_classifier_ms = 12,
        });
    }
    // Failed main calls do not skew the distribution of selected effort on
    // completed calls, even though their metadata remains useful in JSONL.
    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 2,
        .provider = "p",
        .model = "m",
        .prompt_tokens = 0,
        .completion_tokens = 0,
        .total_tokens = 0,
        .cache_hit = 0,
        .cache_miss = 0,
        .cost = 0,
        .duration_ms = 1,
        .ok = false,
        .thinking_level = "medium",
    });

    const stats = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    const total = totals(stats);
    try std.testing.expectEqual(@as(u64, 1), total.thinking_low);
    try std.testing.expectEqual(@as(u64, 0), total.thinking_medium);
    try std.testing.expectEqual(@as(u64, 2), total.thinking_high);
    try std.testing.expectEqual(@as(u64, 1), total.thinking_xhigh);

    // The table rendering of the distribution lives in the model_stats guest
    // (tools/zig/model_stats_logic.zig, host-tested); the host surface of the
    // distribution is the totals row and the statsJSON serialization below.
    const json_out = try statsJSON(arena, stats, total);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_out, .{});
    const dist = parsed.object.get("totals").?.object.get("thinking_distribution").?.object;
    try std.testing.expectEqual(@as(i64, 2), dist.get("high").?.integer);
    try std.testing.expectEqual(@as(i64, 1), dist.get("xhigh").?.integer);
}

test "an unchanged log aggregates from cache; an append invalidates it" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();

    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 1,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 100,
        .completion_tokens = 20,
        .total_tokens = 120,
        .cache_hit = 80,
        .cache_miss = 20,
        .cost = 0.01,
        .duration_ms = 100,
    });

    // A repeat read of an unchanged log answers from the same cache entry, not
    // a freshly parsed one. The caller gets its own copy (the entry is freed
    // as soon as the version moves), so the evidence is the entry itself: same
    // rows, same entry pointer, log not re-read.
    const first = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(u64, 1), first[0].calls);
    const entry_ptr = cachedEntryPtr();
    const second = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(u64, 1), second[0].calls);
    try std.testing.expect(cachedEntryPtr() != null);
    try std.testing.expect(cachedEntryPtr().? == entry_ptr.?);
    // Same arena, so a copy would alias; distinct memory is the point.
    try std.testing.expect(first.ptr != second.ptr or first.len == 0);

    // An append changes the file's size, so the next aggregate must see it.
    append(env.tmp.dir, io, std.testing.allocator, arena, "", .{
        .ts = 2,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 200,
        .completion_tokens = 30,
        .total_tokens = 230,
        .cache_hit = 200,
        .cache_miss = 30,
        .cost = 0.02,
        .duration_ms = 90,
    });
    const third = try aggregate(env.tmp.dir, io, std.testing.allocator, arena, "");
    try std.testing.expectEqual(@as(u64, 2), third[0].calls);
    try std.testing.expectEqual(@as(u64, 300), third[0].prompt_tokens);
    try std.testing.expectEqual(@as(u64, 350), third[0].total_tokens);
}

test "a store for a version already cached keeps the first entry" {
    // Deterministic half of the concurrent-miss race: two calls that miss on
    // the same file version both fold and both store, and the loser must free
    // only its own copy. `store` owns whatever it is handed, so a version that
    // loses is freed rather than leaked.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "" });
    const st = try tmp.dir.statFile(io, "log", .{});

    const gpa = AggregateCache.gpa;
    const a = try gpa.alloc(Stat, 1);
    a[0] = .{ .provider = try gpa.dupe(u8, "p-a"), .model = try gpa.dupe(u8, "m-a") };
    AggregateCache.store("log", st, a);
    try std.testing.expect(cachedEntryPtr().? == a.ptr);

    // Same path and version: the first entry wins, so the entry still points at
    // `a` after `b` is handed over and freed.
    const b = try gpa.alloc(Stat, 1);
    b[0] = .{ .provider = try gpa.dupe(u8, "p-b"), .model = try gpa.dupe(u8, "m-b") };
    AggregateCache.store("log", st, b);
    try std.testing.expect(cachedEntryPtr().? == a.ptr);

    // Same version, different path: a different entry, so this replaces.
    const c = try gpa.alloc(Stat, 1);
    c[0] = .{ .provider = try gpa.dupe(u8, "p-c"), .model = try gpa.dupe(u8, "m-c") };
    AggregateCache.store("other", st, c);
    try std.testing.expect(cachedEntryPtr().? == c.ptr);

    // Different version (mtime moved): replaces the old entry.
    var st2 = st;
    st2.mtime.nanoseconds += 1;
    const d = try gpa.alloc(Stat, 1);
    d[0] = .{ .provider = try gpa.dupe(u8, "p-d"), .model = try gpa.dupe(u8, "m-d") };
    AggregateCache.store("log", st2, d);
    try std.testing.expect(cachedEntryPtr().? == d.ptr);
}

test "a cached hit is copied, not the entry's own memory" {
    // The contract the concurrency fix rests on: a caller's rows outlive the
    // entry they came from. If `get` handed out the entry's slice, a later
    // store freeing that entry would pull the ground out from under the caller.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const gpa = AggregateCache.gpa;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "" });
    const st = try tmp.dir.statFile(io, "log", .{});

    const entry_stats = try gpa.alloc(Stat, 1);
    entry_stats[0] = .{ .provider = try gpa.dupe(u8, "p"), .model = try gpa.dupe(u8, "m") };
    AggregateCache.store("log", st, entry_stats);

    const hit = AggregateCache.get("log", st, arena) orelse return error.TestUnexpectedResult;
    try std.testing.expect(hit.ptr != entry_stats.ptr);
    try std.testing.expectEqualStrings("p", hit[0].provider);
    try std.testing.expectEqualStrings("m", hit[0].model);
    // The copy owns its own names, so freeing the entry leaves it readable.
    AggregateCache.freeStats(entry_stats);
    AggregateCache.lock();
    AggregateCache.entry = null;
    AggregateCache.mutex.unlock();
    try std.testing.expectEqualStrings("p", hit[0].provider);
    try std.testing.expectEqualStrings("m", hit[0].model);
}

test "concurrent aggregates on one log version all read a live copy" {
    // Every reader misses together (the log is unchanged between their stat
    // and their fold), so each folds, each stores, and each used to be handed
    // whichever entry won. All of them must come back with correct rows, and
    // the rows must be the caller's own: the losing stores free their copy, and
    // a later version frees the winner.
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "state");
    var seed_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer seed_arena.deinit();
    append(tmp.dir, io, std.testing.allocator, seed_arena.allocator(), "state", .{
        .ts = 1,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 100,
        .completion_tokens = 20,
        .total_tokens = 120,
        .cache_hit = 80,
        .cache_miss = 20,
        .cost = 0.01,
        .duration_ms = 100,
    });

    const readers = 8;
    const Worker = struct {
        dir: std.Io.Dir,
        io: std.Io,
        gpa: std.mem.Allocator,
        // Kept alive past the join on purpose: the rows have to stay readable
        // once every other thread is gone and the cache has moved on.
        arena: *std.heap.ArenaAllocator,
        result: ?[]Stat = null,

        fn run(self: *@This()) void {
            self.result = aggregate(self.dir, self.io, self.gpa, self.arena.allocator(), "state") catch null;
        }
    };

    var arenas: [readers]std.heap.ArenaAllocator = undefined;
    var workers: [readers]Worker = undefined;
    var threads: [readers]std.Thread = undefined;
    for (&workers, &arenas, 0..) |*w, *a, i| {
        a.* = std.heap.ArenaAllocator.init(std.testing.allocator);
        w.* = .{ .dir = tmp.dir, .io = io, .gpa = std.testing.allocator, .arena = a };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (&threads) |*t| t.join();

    for (&workers) |*w| {
        const r = w.result orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), r.len);
        try std.testing.expectEqualStrings("kimi-k3", r[0].provider);
        try std.testing.expectEqualStrings("kimi-k3", r[0].model);
        try std.testing.expectEqual(@as(u64, 120), r[0].total_tokens);
    }

    // An append moves the version, so every reader's earlier rows are read
    // after the entry they came from has been freed. With the cache handing
    // out its own memory these are freed pages by now.
    append(tmp.dir, io, std.testing.allocator, seed_arena.allocator(), "state", .{
        .ts = 2,
        .provider = "kimi-k3",
        .model = "kimi-k3",
        .prompt_tokens = 200,
        .completion_tokens = 30,
        .total_tokens = 230,
        .cache_hit = 200,
        .cache_miss = 30,
        .cost = 0.02,
        .duration_ms = 90,
    });
    var after_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer after_arena.deinit();
    const after = try aggregate(tmp.dir, io, std.testing.allocator, after_arena.allocator(), "state");
    try std.testing.expectEqual(@as(u64, 2), after[0].calls);

    for (&workers) |*w| {
        const r = w.result.?;
        try std.testing.expectEqual(@as(usize, 1), r.len);
        try std.testing.expectEqualStrings("kimi-k3", r[0].provider);
        try std.testing.expectEqual(@as(u64, 120), r[0].total_tokens);
    }
    for (&arenas) |*a| a.deinit();
}

test "concurrent appends all survive" { // The offset used to come from a stat taken before the file was opened, so
    // two writers racing between the stat and the write landed on the same
    // offset and one record replaced the other. The file stayed valid JSONL,
    // just missing a line, which is why nothing ever noticed.
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "state");

    const writers = 8;
    const per_writer = 12;

    const Worker = struct {
        dir: std.Io.Dir,
        io: std.Io,
        gpa: std.mem.Allocator,
        id: u64,

        fn run(self: *@This()) void {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            var i: u64 = 0;
            while (i < per_writer) : (i += 1) {
                append(self.dir, self.io, self.gpa, arena_state.allocator(), "state", .{
                    .ts = @intCast(self.id * 1000 + i),
                    .provider = "p",
                    .model = "m",
                    .prompt_tokens = 1,
                    .completion_tokens = 1,
                    .total_tokens = 2,
                    .cache_hit = 0,
                    .cache_miss = 1,
                    .cost = 0.0,
                    .duration_ms = 1,
                });
            }
        }
    };

    var workers: [writers]Worker = undefined;
    var threads: [writers]std.Thread = undefined;
    for (&workers, 0..) |*w, i| {
        w.* = .{ .dir = tmp.dir, .io = io, .gpa = std.testing.allocator, .id = i };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (&threads) |*t| t.join();

    const raw = try tmp.dir.readFileAlloc(io, "state/token_stats.jsonl", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(raw);

    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        // A lost record shows up as a short count; a half-overwritten one as a
        // line that no longer parses.
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        lines += 1;
    }
    try std.testing.expectEqual(@as(usize, writers * per_writer), lines);
}
