//! Pure ledger logic for the autoresearch engine, shared between the native
//! loop (`src/autoresearch/loop.zig`) and the `autoresearch` WASM tool
//! (`tools/zig/autoresearch.zig`). The tool owns the ledger write
//! (`op: "append"`, fs-scoped to state/autoresearch/); the loop imports the
//! same module for the per-iteration compare and for the stdout/stderr tails
//! it must cap before sending them through the guest arena.
//!
//! Host-tested: pure `std` logic, no guest ABI, no filesystem.

const std = @import("std");

pub const Entry = struct {
    iter: u32,
    ts: i64,
    summary: []const u8 = "",
    ok: bool = false,
    metric: ?f64 = null,
    metric_name: []const u8 = "",
    duration_ms: u64 = 0,
    detail: []const u8 = "",
    stdout_tail: []const u8 = "",
    stderr_tail: []const u8 = "",
};

/// Bytes of harness output kept in a ledger entry: enough to re-read what the
/// harness printed without bloating the run record. The tails are cut by
/// `tail.onLineBoundary` (`src/util/tail.zig`), shared with the logs and
/// autolearn guests.
pub const output_tail_bytes = 2000;

/// Renders one ledger line, the exact shape the loop used to write natively:
///   {"iter":N,"ts":N,"summary":"...","ok":true,"metric":1.0,"metric_name":"x",
///    "duration_ms":N,"detail":"..."[,"stdout_tail":"..."][,"stderr_tail":"..."]}
/// `ts` is an epoch-seconds instant (the same unit every other persisted
/// timestamp in the harness uses), while `duration_ms` is an elapsed-time
/// span in milliseconds; the two are never compared.
pub fn entryLine(arena: std.mem.Allocator, entry: Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    var s = std.json.Stringify{ .writer = &out.writer, .options = .{} };
    try s.beginObject();
    try s.objectField("iter");
    try s.print("{d}", .{entry.iter});
    try s.objectField("ts");
    try s.print("{d}", .{entry.ts});
    try s.objectField("summary");
    try s.write(entry.summary);
    try s.objectField("ok");
    try s.write(entry.ok);
    if (entry.metric) |m| {
        try s.objectField("metric");
        try s.print("{d}", .{m});
        try s.objectField("metric_name");
        try s.write(entry.metric_name);
    }
    try s.objectField("duration_ms");
    try s.print("{d}", .{entry.duration_ms});
    if (entry.detail.len > 0) {
        try s.objectField("detail");
        try s.write(entry.detail);
    }
    if (entry.stdout_tail.len > 0) {
        try s.objectField("stdout_tail");
        try s.write(entry.stdout_tail);
    }
    if (entry.stderr_tail.len > 0) {
        try s.objectField("stderr_tail");
        try s.write(entry.stderr_tail);
    }
    try s.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn isBetter(new_val: f64, best_val: ?f64, direction: []const u8) bool {
    // A non-finite candidate is never better: NaN and Inf comparisons are all
    // false, so adopting either wedges the loop (nothing can ever beat it) and
    // a patch gets promoted on a measurement that is not a number. Extraction
    // rejects non-finite values too; this keeps the decision correct even when
    // one reaches it directly.
    if (!std.math.isFinite(new_val)) return false;
    if (best_val == null) return true;
    if (std.mem.eql(u8, direction, "max")) return new_val > best_val.?;
    return new_val < best_val.?;
}

/// Best metric among the `ok: true` entries of a raw ledger dump. Pure over
/// the ledger text so the same scan serves host code and (if ever needed) a
/// guest op without an fs dependency.
pub fn bestMetricOf(arena: std.mem.Allocator, raw: []const u8, direction: []const u8) ?f64 {
    var best: ?f64 = null;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch continue;
        if (v != .object) continue;
        const ok_val = v.object.get("ok") orelse continue;
        if (ok_val != .bool or !ok_val.bool) continue;
        const m_val = v.object.get("metric") orelse continue;
        const m: f64 = switch (m_val) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .number_string => |str| std.fmt.parseFloat(f64, str) catch continue,
            else => continue,
        };
        // A ledger line written as `1e999` parses to +inf; adopting it makes
        // it un-beatable and the run stops improving. Skip non-finite metrics.
        if (!std.math.isFinite(m)) continue;
        if (best == null or isBetter(m, best.?, direction)) best = m;
    }
    return best;
}

test "isBetter respects direction" {
    try std.testing.expect(isBetter(1.0, null, "min"));
    try std.testing.expect(isBetter(0.5, 1.0, "min"));
    try std.testing.expect(!isBetter(2.0, 1.0, "min"));
    try std.testing.expect(isBetter(2.0, 1.0, "max"));
    try std.testing.expect(!isBetter(0.5, 1.0, "max"));
    // equal values are not better in either direction
    try std.testing.expect(!isBetter(1.0, 1.0, "min"));
    try std.testing.expect(!isBetter(1.0, 1.0, "max"));
}

test "isBetter never adopts a non-finite candidate" {
    try std.testing.expect(!isBetter(std.math.inf(f64), null, "min"));
    try std.testing.expect(!isBetter(std.math.nan(f64), null, "max"));
    try std.testing.expect(!isBetter(std.math.inf(f64), 1.0, "max"));
    try std.testing.expect(!isBetter(std.math.nan(f64), 1.0, "min"));
}

test "bestMetricOf skips non-finite ledger metrics" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `1e999` parses to +inf; it must not shadow the real 2.0, and a ledger
    // holding only non-finite metrics reports no best at all.
    const raw = "{\"iter\":0,\"ts\":1,\"ok\":true,\"metric\":1e999}\n" ++
        "{\"iter\":1,\"ts\":2,\"ok\":true,\"metric\":2.0}\n";
    const best = bestMetricOf(arena, raw, "max");
    try std.testing.expect(best != null and best.? == 2.0);
    const inf_only = "{\"iter\":0,\"ts\":1,\"ok\":true,\"metric\":1e999}\n";
    try std.testing.expect(bestMetricOf(arena, inf_only, "max") == null);
}

test "entryLine renders the ledger shape" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const line = try entryLine(arena_state.allocator(), .{
        .iter = 0,
        .ts = 1,
        .summary = "s",
        .ok = true,
        .metric = 2.0,
        .metric_name = "x",
        .duration_ms = 3,
        .detail = "d",
        .stdout_tail = "out",
        .stderr_tail = "err",
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(i64, 0), parsed.object.get("iter").?.integer);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("ts").?.integer);
    try std.testing.expectEqualStrings("s", parsed.object.get("summary").?.string);
    try std.testing.expect(parsed.object.get("ok").?.bool);
    // `{d}` renders 2.0 as "2", so the metric round-trips as integer.
    const mv = parsed.object.get("metric").?;
    const m: f64 = switch (mv) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return error.UnexpectedMetricType,
    };
    try std.testing.expect(m == 2.0);
    try std.testing.expectEqualStrings("x", parsed.object.get("metric_name").?.string);
    try std.testing.expectEqual(@as(i64, 3), parsed.object.get("duration_ms").?.integer);
    try std.testing.expectEqualStrings("d", parsed.object.get("detail").?.string);
    try std.testing.expectEqualStrings("out", parsed.object.get("stdout_tail").?.string);
    try std.testing.expectEqualStrings("err", parsed.object.get("stderr_tail").?.string);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
}

/// True when `text` already holds an ok line for this run and iteration.
/// The ledger is the dedup record: a rerun of the loop after a crash lands
/// back on the same iteration and must not append its line a second time,
/// which would double-read that iteration in `bestMetricOf`. A failed line
/// (`ok: false`) does not count, so the retry that replaces it still appends.
pub fn ledgerContains(text: []const u8, run: []const u8, iter: u32) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, line, .{}) catch continue;
        if (v != .object) continue;
        const ok_v = v.object.get("ok") orelse continue;
        if (ok_v != .bool or !ok_v.bool) continue;
        // Lines are filed per run (`state/autoresearch/<run>/ledger.jsonl`),
        // so a line without a `run` field -- the shape `entryLine` renders --
        // is already scoped to this run by its path. A line that does name a
        // run must name this one.
        if (v.object.get("run")) |run_v| {
            if (run_v != .string or !std.mem.eql(u8, run_v.string, run)) continue;
        }
        const iter_v = v.object.get("iter") orelse continue;
        // Every u32 is exactly representable as f64.
        const matches = switch (iter_v) {
            .integer => |i| i == iter,
            .float => |f| f == @as(f64, @floatFromInt(iter)),
            else => false,
        };
        if (matches) return true;
    }
    return false;
}

/// `text` plus `line` when the iteration is not stored yet, `text` unchanged
/// when it is. A line that is not newline-terminated gets one first, so the
/// append never glues onto a torn tail left by a crash mid-write.
pub fn ledgerAppend(buf: []u8, text: []const u8, run: []const u8, iter: u32, line: []const u8) ![]const u8 {
    if (ledgerContains(text, run, iter)) return text;
    const sep: usize = if (text.len > 0 and text[text.len - 1] != '\n') @as(usize, 1) else 0;
    if (text.len + sep + line.len > buf.len) return error.TooLarge;
    if (text.len > 0) @memcpy(buf[0..text.len], text);
    if (sep == 1) buf[text.len] = '\n';
    if (line.len > 0) @memcpy(buf[text.len + sep ..][0..line.len], line);
    return buf[0 .. text.len + sep + line.len];
}

test "ledgerContains finds a stored run and iteration" {
    const text =
        "{\"ok\":true,\"run\":\"r1\",\"iter\":1,\"uniq\":0}\n" ++
        "{\"ok\":true,\"run\":\"r1\",\"iter\":2,\"uniq\":0}\n" ++
        "{\"ok\":false,\"run\":\"r1\",\"iter\":3}\n";
    try std.testing.expect(ledgerContains(text, "r1", 1));
    try std.testing.expect(ledgerContains(text, "r1", 2));
    try std.testing.expect(!ledgerContains(text, "r1", 3));
    try std.testing.expect(!ledgerContains(text, "r1", 4));
    try std.testing.expect(!ledgerContains(text, "r2", 1));
    try std.testing.expect(!ledgerContains("", "r1", 1));
    try std.testing.expect(!ledgerContains("{\"ok\":false,\"run\":\"r1\",\"iter\":1}\n", "r1", 1));
    try std.testing.expect(!ledgerContains("{\"ok\":true,\"run\":\"x\",\"iter\":1,\"note\":\"r1\"}\n", "r1", 1));
    // A line with no run field is filed under this run by its path, so it counts.
    try std.testing.expect(ledgerContains("{\"ok\":true,\"iter\":1,\"metric\":2}\n", "r1", 1));
    try std.testing.expect(ledgerContains("{\"ok\":true,\"iter\":4294967295.0}\n", "r1", std.math.maxInt(u32)));
    try std.testing.expect(!ledgerContains("{\"ok\":true,\"iter\":9223372036854775808.0}\n", "r1", 1));
}

test "ledgerAppend refuses a second line for a stored run and iteration" {
    const first = "{\"ok\":true,\"run\":\"r1\",\"iter\":1,\"metric\":2}\n";
    var buf: [512]u8 = undefined;
    const added = try ledgerAppend(&buf, first, "r1", 1, "{\"ok\":true,\"run\":\"r1\",\"iter\":1,\"metric\":2}\n");
    try std.testing.expectEqualStrings(first, added);
    const second = try ledgerAppend(&buf, first, "r1", 2, "{\"ok\":true,\"run\":\"r1\",\"iter\":2,\"metric\":3}\n");
    try std.testing.expectEqualStrings(first ++ "{\"ok\":true,\"run\":\"r1\",\"iter\":2,\"metric\":3}\n", second);
    const empty = try ledgerAppend(&buf, "", "r1", 1, "{\"ok\":true,\"run\":\"r1\",\"iter\":1,\"metric\":2}\n");
    try std.testing.expectEqualStrings("{\"ok\":true,\"run\":\"r1\",\"iter\":1,\"metric\":2}\n", empty);
}

test "bestMetricOf reads a ledger dump" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.print("{s}{s}{s}", .{
        try entryLine(arena, .{ .iter = 0, .ts = 1, .ok = true, .metric = 2.0, .metric_name = "x" }),
        try entryLine(arena, .{ .iter = 1, .ts = 2, .ok = true, .metric = 1.0, .metric_name = "x" }),
        try entryLine(arena, .{ .iter = 2, .ts = 3, .ok = false, .metric = 0.1, .metric_name = "x" }),
    });
    const best_min = bestMetricOf(arena, raw, "min");
    try std.testing.expect(best_min != null and best_min.? == 1.0);
    const best_max = bestMetricOf(arena, raw, "max");
    try std.testing.expect(best_max != null and best_max.? == 2.0);
}
