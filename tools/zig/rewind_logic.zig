//! Pure rewind-log logic shared by the `rewind` WASM tool and its host tests:
//! the record shape, git-hash validation, the per-session log path, and the
//! session-id alphabet. The guest owns the git calls and the file I/O; this
//! module only decides what a valid record looks like, so a malformed line can
//! never be appended by a path that skipped the checks.

const std = @import("std");

pub const Record = struct {
    ts: i64 = 0,
    session: []const u8 = "",
    hash: []const u8 = "",
    tool: []const u8 = "",
};

pub fn isGitHash(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| {
        const hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!hex) return false;
    }
    return true;
}

/// The session-id alphabet the rest of the harness uses: alphanumeric plus
/// `-` and `_`, at most 64 bytes. A rewind log path is built from the id, so
/// an id that could smuggle a separator would be a path bug; the check is
/// repeated here so the guest never has to trust its caller. One shared
/// definition in `util/session_id.zig`, imported by name.
pub const validSessionId = @import("session_id").validSessionId;

pub fn writeRecord(w: *std.Io.Writer, r: Record) !void {
    var s = std.json.Stringify{ .writer = w, .options = .{} };
    try s.beginObject();
    try s.objectField("ts");
    try s.write(r.ts);
    try s.objectField("session");
    try s.write(r.session);
    try s.objectField("hash");
    try s.write(r.hash);
    try s.objectField("tool");
    try s.write(r.tool);
    try s.endObject();
    try w.writeByte('\n');
}

/// `state/rewinds/<session>.jsonl`, with an invalid or empty id mapped to
/// "default" so the log can never be written outside its directory.
pub fn logPath(session_id: []const u8, buf: []u8) ![]u8 {
    const sid = if (validSessionId(session_id)) session_id else "default";
    return std.mem.print(buf, "state/rewinds/{s}.jsonl", .{sid});
}

test "isGitHash accepts sha1 and sha256 and rejects noise" {
    try std.testing.expect(isGitHash("0123456789abcdef0123456789abcdef01234567"));
    try std.testing.expect(isGitHash("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!isGitHash("not-a-hash"));
    try std.testing.expect(!isGitHash(""));
    try std.testing.expect(!isGitHash("0123456789abcdef0123456789abcdef0123456g"));
}

test "validSessionId accepts the harness alphabet" {
    try std.testing.expect(validSessionId("abc-123_DEF"));
    try std.testing.expect(!validSessionId(""));
    try std.testing.expect(!validSessionId("a/b"));
    try std.testing.expect(!validSessionId(&@as([65]u8, @splat('x'))));
}

test "writeRecord is one json object per line" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRecord(&w, .{ .ts = 1, .session = "s", .hash = "0123456789abcdef0123456789abcdef01234567", .tool = "edit_file" });
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "{\"ts\":1,"));
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "}\n"));
}

/// Hashes already recorded in a rewind log dump, in file order. A snapshot
/// whose `git stash create` produced a tree the log already holds is the
/// same checkpoint arriving twice (a retried pre-mutating hook, or the
/// loop's own snapshot racing a manual one), and appending it again only
/// grows the log restore has to read. Unparseable lines are skipped, in
/// `bestMetricOf`'s spirit: a torn tail must not hide the lines before it.
pub fn loggedHashes(text: []const u8, buf: [][]const u8) [][]const u8 {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or n >= buf.len) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, line, .{}) catch continue;
        if (v != .object) continue;
        const h = v.object.get("hash") orelse continue;
        if (h != .string or !isGitHash(h.string)) continue;
        buf[n] = h.string;
        n += 1;
    }
    return buf[0..n];
}

pub fn ledgerHasHash(text: []const u8, hash: []const u8) bool {
    // A full scan, not one slot: loggedHashes stops at the buffer, so a
    // one-slot probe would miss every hash after the first line.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, line, .{}) catch continue;
        if (v != .object) continue;
        const h = v.object.get("hash") orelse continue;
        if (h == .string and std.mem.eql(u8, h.string, hash)) return true;
    }
    return false;
}

test "ledgerHasHash skips a checkpoint the log already holds" {
    const hash = "0123456789abcdef0123456789abcdef01234567";
    const text = "{\"ts\":1,\"session\":\"s\",\"hash\":\"" ++ hash ++ "\",\"tool\":\"edit_file\"}\n";
    try std.testing.expect(ledgerHasHash(text, hash));
    try std.testing.expect(!ledgerHasHash(text, "ffffffffffffffffffffffffffffffffffffffff"));
    try std.testing.expect(!ledgerHasHash("", hash));
    // A hash-shaped substring in another field is not a stored checkpoint.
    const stray = "{\"ts\":1,\"session\":\"s\",\"hash\":\"ffffffffffffffffffffffffffffffffffffffff\",\"tool\":\"" ++ hash ++ "\"}\n";
    try std.testing.expect(!ledgerHasHash(stray, hash));
}

test "loggedHashes collects stored checkpoint hashes" {
    const a = "0123456789abcdef0123456789abcdef01234567";
    const b = "89abcdef0123456789abcdef0123456789abcdef";
    const text = "{\"ts\":1,\"session\":\"s\",\"hash\":\"" ++ a ++ "\",\"tool\":\"t\"}\n" ++
        "not json\n" ++
        "{\"ts\":2,\"session\":\"s\",\"hash\":\"" ++ b ++ "\",\"tool\":\"t\"}\n";
    var buf: [2][]const u8 = undefined;
    const got = loggedHashes(text, &buf);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings(a, got[0]);
    try std.testing.expectEqualStrings(b, got[1]);
}

test "logPath maps invalid ids to default and fits the longest valid id" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("state/rewinds/default.jsonl", try logPath("", &buf));
    try std.testing.expectEqualStrings("state/rewinds/default.jsonl", try logPath("bad/id", &buf));
    const long = try logPath(&@as([64]u8, @splat('x')), &buf);
    try std.testing.expectEqualStrings("state/rewinds/" ++ (&@as([64]u8, @splat('x'))) ++ ".jsonl", long);
}
