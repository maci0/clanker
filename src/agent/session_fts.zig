//! Cross-session full-text index (FTS5, trigram tokenizer) over message
//! content, in one global database `state/session_fts.db`. The trigram
//! tokenizer matches arbitrary substrings of 3+ characters, so the index
//! preserves the linear scan's substring semantics exactly.
//!
//! Maintained by session.saveSession (delete the session's rows, insert each
//! message's content); read by session.searchSessions to get candidate
//! sessions before the per-session exact scan. A missing or corrupt index
//! degrades to the linear scan.

const std = @import("std");
const sqlite = @import("../util/sqlite.zig");
const log = @import("../util/log.zig");
const types = @import("../llm/types.zig");

/// The index database path; a module var so tests can point it at a temp
/// file instead of the real store.
pub var index_path: []const u8 = "state/session_fts.db";

const schema: [:0]const u8 =
    \\CREATE VIRTUAL TABLE IF NOT EXISTS session_fts USING fts5(
    \\  session_id UNINDEXED,
    \\  role UNINDEXED,
    \\  content,
    \\  tokenize = 'trigram'
    \\);
    \\CREATE TABLE IF NOT EXISTS fts_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
;

/// Per-session progress record for incremental indexing, in `fts_meta` under
/// key `idx:<session_id>`: `<message-count> <wyhash64>`. The count covers all
/// messages (empty-content ones included) and the hash is over the first
/// `count` message contents, length-delimited. On the next save the stored
/// pair is re-derived from the messages being written: a match means that
/// prefix is already indexed and only the tail needs inserting, so a long
/// conversation costs one append per turn instead of re-tokenizing its whole
/// transcript into trigrams on every save.
///
/// Sessions are append-only once saved (`types.Message` content of an already
/// sent message is never rewritten), which is what makes the prefix check
/// sound. Any other shape — shorter list (compaction), changed middle
/// content, missing or corrupt record — falls back to the full delete +
/// reinsert rebuild, so the index can drift stale but never wrong.
fn indexKey(arena: std.mem.Allocator, session_id: []const u8) ?[]const u8 {
    return std.fmt.allocPrint(arena, "idx:{s}", .{session_id}) catch null;
}

const IndexState = struct {
    count: usize,
    hash: u64,
};

fn readIndexState(conn: *sqlite.Connection, arena: std.mem.Allocator, key: []const u8) ?IndexState {
    var stmt = conn.prepare("SELECT value FROM fts_meta WHERE key = ?1;") catch return null;
    defer stmt.finalize();
    stmt.bindText(1, key) catch return null;
    if ((stmt.step() catch return null) != .row) return null;
    const raw = arena.dupe(u8, stmt.columnText(0) orelse "") catch return null;
    const sp = std.mem.findScalar(u8, raw, ' ') orelse return null;
    const count = std.fmt.parseInt(usize, raw[0..sp], 10) catch return null;
    const hash = std.fmt.parseInt(u64, raw[sp + 1 ..], 10) catch return null;
    return .{ .count = count, .hash = hash };
}

fn writeIndexState(conn: *sqlite.Connection, key: []const u8, st: IndexState) !void {
    var buf: [48]u8 = undefined;
    const value = try std.fmt.bufPrint(&buf, "{d} {d}", .{ st.count, st.hash });
    var stmt = try conn.prepare(
        \\INSERT INTO fts_meta (key, value) VALUES (?1, ?2)
        \\ON CONFLICT(key) DO UPDATE SET value = excluded.value;
    );
    defer stmt.finalize();
    try stmt.bindText(1, key);
    try stmt.bindText(2, value);
    _ = try stmt.step();
}

/// Wyhash over message contents, length-delimited so boundaries cannot alias:
/// ("ab","c") must never hash like ("a","bc").
fn hashUpdate(h: *std.hash.Wyhash, messages: []const types.Message) void {
    for (messages) |m| {
        const content = m.content orelse "";
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, content.len, .little);
        h.update(&len_buf);
        h.update(content);
    }
}

fn hashContents(messages: []const types.Message) u64 {
    var h = std.hash.Wyhash.init(0);
    hashUpdate(&h, messages);
    return h.final();
}

pub fn open(arena: std.mem.Allocator) !sqlite.Connection {
    var conn: sqlite.Connection = .{};
    const path = try arena.dupeZ(u8, index_path);
    try conn.open(path);
    conn.exec(schema) catch |err| {
        conn.close();
        return err;
    };
    return conn;
}

/// Brings a session's index rows in line with `messages`: appends only the
/// messages past the indexed prefix when that prefix verifies against the
/// stored state, else rebuilds from scratch. Fail-open: a missing index only
/// costs speed.
///
/// The whole swap is one transaction. Without it every insert autocommits,
/// and in SQLite's default rollback-journal mode each autocommit is its own
/// journal write and fsync cycle: a long transcript's rebuild cost one commit
/// per message on every `saveSession` (every turn). The wrap also makes the
/// swap atomic, so a crash mid-rebuild cannot leave the session half-deleted
/// in the index — and it covers the `fts_meta` progress record with the rows,
/// so a rolled-back append also rolls back the count and is re-derived (and
/// re-inserted) next time.
pub fn replaceSession(arena: std.mem.Allocator, session_id: []const u8, messages: []const types.Message) void {
    // Fail-open like `removeSession`, but named: this runs on every save, so a
    // silently broken index (disk full, read-only state dir) would otherwise
    // look exactly like a healthy one that simply has no hits -- search
    // degrades to the linear scan either way, but only one of those is worth
    // an operator's attention. Each early return below is a stage that left
    // the previously committed index untouched (the defer rolls back), so
    // the warning says which stage and that the next save retries.
    var conn = open(arena) catch |err| {
        log.log(.warn, "session search: index unavailable, session {s} not indexed ({s})", .{ session_id, @errorName(err) });
        return;
    };
    defer conn.close();
    const key = indexKey(arena, session_id) orelse {
        log.log(.warn, "session search: could not build the index key for session {s}; its text is not indexed", .{session_id});
        return;
    };
    var tx = sqlite.Transaction.begin(&conn) catch |err| {
        log.log(.warn, "session search: no transaction to index session {s} ({s}); its text is not indexed", .{ session_id, @errorName(err) });
        return;
    };
    defer tx.rollback();

    // Incremental append only when the stored prefix state matches what the
    // caller is writing. Anything else (first save, compaction-shrunk list,
    // edited content, corrupt record) takes the full rebuild.
    const stored = readIndexState(&conn, arena, key);
    // Hash the prefix once and keep the hasher: the full-transcript hash
    // stamped below extends it with the tail instead of re-hashing every
    // earlier message's content a second time on every save.
    var hasher = std.hash.Wyhash.init(0);
    var prefix_hash: u64 = 0;
    if (stored) |st| {
        if (st.count <= messages.len) {
            hashUpdate(&hasher, messages[0..st.count]);
            prefix_hash = hasher.final();
        }
    }
    const prefix_ok = if (stored) |st|
        st.count <= messages.len and prefix_hash == st.hash
    else
        false;
    if (!prefix_ok) hasher = std.hash.Wyhash.init(0);

    var ins = conn.prepare("INSERT INTO session_fts (session_id, role, content) VALUES (?1, ?2, ?3);") catch |err| {
        log.log(.warn, "session search: could not prepare the index insert for session {s} ({s}); its old indexed text stays", .{ session_id, @errorName(err) });
        return;
    };
    defer ins.finalize();
    const from: usize = if (prefix_ok)
        stored.?.count
    else blk: {
        var del = conn.prepare("DELETE FROM session_fts WHERE session_id = ?1;") catch |err| {
            log.log(.warn, "session search: could not prepare the index rebuild for session {s} ({s}); its old indexed text stays", .{ session_id, @errorName(err) });
            return;
        };
        defer del.finalize();
        del.bindText(1, session_id) catch |err| {
            log.log(.warn, "session search: could not bind the index rebuild for session {s} ({s}); its old indexed text stays", .{ session_id, @errorName(err) });
            return;
        };
        _ = del.step() catch |err| {
            log.log(.warn, "session search: rebuilding the index for session {s} failed ({s}); its old indexed text stays", .{ session_id, @errorName(err) });
            return;
        };
        break :blk 0;
    };
    for (messages[from..]) |m| {
        const content = m.content orelse continue;
        if (content.len == 0) continue;
        ins.reset();
        // A failed bind or insert aborts the whole swap: stamping the
        // progress record past a row that never landed would mark text the
        // index does not hold as indexed forever. The defer rolls back the
        // partial inserts and any rebuild's deletes, leaving the previous
        // committed state; the next save re-derives and retries.
        ins.bindText(1, session_id) catch |err| {
            log.log(.warn, "session search: indexing session {s} failed ({s}); the previous index state stays and the next save retries", .{ session_id, @errorName(err) });
            return;
        };
        ins.bindText(2, m.role.asStr()) catch |err| {
            log.log(.warn, "session search: indexing session {s} failed ({s}); the previous index state stays and the next save retries", .{ session_id, @errorName(err) });
            return;
        };
        ins.bindText(3, content) catch |err| {
            log.log(.warn, "session search: indexing session {s} failed ({s}); the previous index state stays and the next save retries", .{ session_id, @errorName(err) });
            return;
        };
        _ = ins.step() catch |err| {
            log.log(.warn, "session search: indexing session {s} failed ({s}); the previous index state stays and the next save retries", .{ session_id, @errorName(err) });
            return;
        };
    }
    if (prefix_ok) hashUpdate(&hasher, messages[from..]);
    writeIndexState(&conn, key, .{ .count = messages.len, .hash = if (prefix_ok) hasher.final() else hashContents(messages) }) catch |err| {
        log.log(.warn, "session search: could not record index progress for session {s} ({s}); the next save retries", .{ session_id, @errorName(err) });
        return;
    };
    tx.commit() catch |err| {
        log.log(.warn, "session search: committing the index for session {s} failed ({s}); the next save retries", .{ session_id, @errorName(err) });
    };
}

/// Removes a deleted session's rows from the index: without this, the full
/// text of a conversation the operator deleted stays findable in
/// `state/session_fts.db` forever. The progress record goes too, so a later
/// session reusing the id rebuilds instead of appending onto nothing.
/// Fail-open like the writer — a missing index means there is nothing to
/// forget. A *failed* forget is not that, though: the transcript `.db` is
/// already gone by the time this runs, so every swallowed error here leaves
/// the deleted conversation's text searchable with no other trace. Each step
/// names itself instead, the same way `forgetReasoningForSession` does for
/// the reasoning log.
pub fn removeSession(arena: std.mem.Allocator, session_id: []const u8) void {
    var conn = open(arena) catch |err| {
        log.log(.warn, "session search: index unavailable, session {s} stays searchable in the index ({s})", .{ session_id, @errorName(err) });
        return;
    };
    defer conn.close();
    var tx = sqlite.Transaction.begin(&conn) catch |err| {
        log.log(.warn, "session search: no transaction to forget session {s} ({s}); its text stays in the index", .{ session_id, @errorName(err) });
        return;
    };
    defer tx.rollback();
    if (indexKey(arena, session_id)) |key| {
        var delm = conn.prepare("DELETE FROM fts_meta WHERE key = ?1;") catch |err| {
            log.log(.warn, "session search: could not prepare the index-row delete for session {s} ({s})", .{ session_id, @errorName(err) });
            return;
        };
        defer delm.finalize();
        delm.bindText(1, key) catch |err| {
            log.log(.warn, "session search: could not bind the index row for session {s} ({s})", .{ session_id, @errorName(err) });
            return;
        };
        _ = delm.step() catch |err| {
            log.log(.warn, "session search: could not delete the index row for session {s} ({s}); it rebuilds from the transcript instead", .{ session_id, @errorName(err) });
            return;
        };
    }
    var del = conn.prepare("DELETE FROM session_fts WHERE session_id = ?1;") catch |err| {
        log.log(.warn, "session search: could not prepare the row delete for session {s} ({s}); its text stays in the index", .{ session_id, @errorName(err) });
        return;
    };
    defer del.finalize();
    del.bindText(1, session_id) catch |err| {
        log.log(.warn, "session search: could not bind the row delete for session {s} ({s}); its text stays in the index", .{ session_id, @errorName(err) });
        return;
    };
    _ = del.step() catch |err| {
        log.log(.warn, "session search: deleting session {s} from the index failed ({s}); its text stays in the index", .{ session_id, @errorName(err) });
        return;
    };
    tx.commit() catch |err| {
        log.log(.warn, "session search: committing the forget of session {s} failed ({s}); its text stays in the index", .{ session_id, @errorName(err) });
    };
}

/// Safety bound on one FTS candidate page. Without it a common substring
/// matching every conversation allocates an id per session and the caller
/// then opens that many databases. Newest-first order is applied after this
/// list is loaded (the index does not store `updated`), so this is a ceiling,
/// not a "first N newest" page.
const candidate_cap: usize = 4096;

/// Session ids whose content matches `query` (3+ chars, substring semantics
/// via the trigram tokenizer). Returns null when the index is unavailable,
/// signalling the caller to fall back to the linear scan.
///
/// The length guard counts codepoints, not bytes, because that is the unit the
/// trigram tokenizer matches in. Counting bytes let a two-character CJK query
/// (6 bytes) take the index path, where a trigram over two codepoints matches
/// nothing, and `session.zig` treats any non-null answer from here as
/// authoritative, so the linear scan that would have found it never ran and
/// the search reported zero hits.
pub fn candidates(arena: std.mem.Allocator, query: []const u8) ?[]const []const u8 {
    if (std.unicode.utf8CountCodepoints(query) catch 0 < 3) return null;
    var conn = open(arena) catch return null;
    defer conn.close();
    var quoted: std.ArrayList(u8) = .empty;
    quotePhrase(&quoted, arena, query) catch return null;
    var stmt = conn.prepare("SELECT DISTINCT session_id FROM session_fts WHERE session_fts MATCH ?1 LIMIT ?2;") catch return null;
    defer stmt.finalize();
    stmt.bindText(1, quoted.items) catch return null;
    stmt.bindInt(2, @intCast(candidate_cap)) catch return null;
    var out: std.ArrayList([]const u8) = .empty;
    while (out.items.len < candidate_cap) {
        if ((stmt.step() catch return null) != .row) break;
        out.append(arena, arena.dupe(u8, stmt.columnText(0) orelse "") catch return null) catch return null;
    }
    return out.toOwnedSlice(arena) catch null;
}

/// FTS5 phrase quoting: wrap in double quotes, doubling embedded ones.
fn quotePhrase(out: *std.ArrayList(u8), arena: std.mem.Allocator, query: []const u8) !void {
    try out.append(arena, '"');
    for (query) |ch| {
        if (ch == '"') try out.appendSlice(arena, "\"\"");
        try out.append(arena, ch);
    }
    try out.append(arena, '"');
}

// ------------------------------------------------------------------- tests --

const test_env = @import("../util/test_env.zig");

fn testIndexPath(arena: std.mem.Allocator, env: *test_env.Env) ![:0]const u8 {
    const rel = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/session_fts.db", .{&env.tmp.sub_path});
    return arena.dupeZ(u8, rel);
}

test "fts candidates find substring matches across sessions" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path; // restore before env.deinit frees the path

    const messages = [_]types.Message{.{ .role = .user, .content = "the needleword is hidden here" }};
    replaceSession(arena, "sess-a", &messages);
    const none = [_]types.Message{.{ .role = .user, .content = "nothing to see" }};
    replaceSession(arena, "sess-b", &none);

    const hits = candidates(arena, "needleword") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("sess-a", hits[0]);

    const st = try std.Io.Dir.cwd().statFile(io, index_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), @as(std.posix.mode_t, @intFromEnum(st.permissions)) & 0o777);

    // A mid-word substring still matches via the trigram tokenizer.
    const mid = candidates(arena, "needle") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), mid.len);
}

test "replaceSession drops a session's previous text" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path; // restore before env.deinit frees the path

    const first = [_]types.Message{.{ .role = .user, .content = "the staleword lives here" }};
    replaceSession(arena, "sess-r", &first);
    const second = [_]types.Message{.{ .role = .user, .content = "the freshword lives here" }};
    replaceSession(arena, "sess-r", &second);

    const gone = candidates(arena, "staleword") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 0), gone.len);
    const hits = candidates(arena, "freshword") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("sess-r", hits[0]);
}

test "removeSession forgets a session's text; other sessions keep theirs" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path; // restore before env.deinit frees the path

    const gone = [_]types.Message{.{ .role = .user, .content = "the doomedword lives here" }};
    replaceSession(arena, "sess-gone", &gone);
    const kept = [_]types.Message{.{ .role = .user, .content = "the survivorword lives here" }};
    replaceSession(arena, "sess-kept", &kept);

    removeSession(arena, "sess-gone");

    const hits = candidates(arena, "doomedword") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 0), hits.len);
    const still = candidates(arena, "survivorword") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), still.len);
    try std.testing.expectEqualStrings("sess-kept", still[0]);
}

/// Row count for one session in the raw index table, so tests can tell an
/// append from a duplicate-inserting one.
fn indexedRowCount(arena: std.mem.Allocator, session_id: []const u8) !usize {
    var conn = try open(arena);
    defer conn.close();
    var stmt = try conn.prepare("SELECT COUNT(*) FROM session_fts WHERE session_id = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, session_id);
    if ((try stmt.step()) != .row) return error.TestUnexpectedResult;
    return @intCast(stmt.columnInt(0));
}

test "an appended turn indexes incrementally without duplicating earlier rows" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path;

    const first = [_]types.Message{
        .{ .role = .user, .content = "first turn about lighthouses" },
        .{ .role = .assistant, .content = "" }, // empty content is never a row
    };
    replaceSession(arena, "sess-inc", &first);
    try std.testing.expectEqual(@as(usize, 1), try indexedRowCount(arena, "sess-inc"));

    // The everyday save: same prefix, one more message. The prefix must not
    // be reinserted behind its already-indexed copy.
    const second = first ++ [_]types.Message{.{ .role = .assistant, .content = "second turn about giraffes" }};
    replaceSession(arena, "sess-inc", &second);
    try std.testing.expectEqual(@as(usize, 2), try indexedRowCount(arena, "sess-inc"));

    const old = candidates(arena, "lighthouses") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), old.len);
    const fresh = candidates(arena, "giraffes") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), fresh.len);

    // An id reused after deletion rebuilds rather than appending onto
    // nothing.
    removeSession(arena, "sess-inc");
    replaceSession(arena, "sess-inc", &first);
    try std.testing.expectEqual(@as(usize, 1), try indexedRowCount(arena, "sess-inc"));
}

test "failed FTS progress write rolls back appended rows before retry" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path;

    const first = [_]types.Message{.{ .role = .user, .content = "original lighthouse" }};
    replaceSession(arena, "sess-failure", &first);
    var conn = try open(arena);
    defer conn.close();
    try conn.exec(
        \\CREATE TRIGGER refuse_progress BEFORE INSERT ON fts_meta
        \\BEGIN SELECT RAISE(ABORT, 'progress write failed'); END;
    );
    const second = first ++ [_]types.Message{.{ .role = .assistant, .content = "new giraffe" }};
    replaceSession(arena, "sess-failure", &second);
    try std.testing.expectEqual(@as(usize, 1), try indexedRowCount(arena, "sess-failure"));
    const state = readIndexState(&conn, arena, "idx:sess-failure").?;
    try std.testing.expectEqual(@as(usize, 1), state.count);
    try std.testing.expectEqual(hashContents(&first), state.hash);
    const absent = candidates(arena, "giraffe").?;
    try std.testing.expectEqual(@as(usize, 0), absent.len);

    try conn.exec("DROP TRIGGER refuse_progress;");
    replaceSession(arena, "sess-failure", &second);
    try std.testing.expectEqual(@as(usize, 2), try indexedRowCount(arena, "sess-failure"));
    const hits = candidates(arena, "giraffe").?;
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("sess-failure", hits[0]);
}

test "same-count edited content fails the prefix check and rebuilds" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const saved_index_path = index_path;
    index_path = try testIndexPath(arena, &env);
    defer index_path = saved_index_path;

    const original = [_]types.Message{.{ .role = .user, .content = "meeting moved to tuesday" }};
    replaceSession(arena, "sess-edit", &original);
    const edited = [_]types.Message{.{ .role = .user, .content = "meeting moved to wednesday" }};
    replaceSession(arena, "sess-edit", &edited);

    const stale = candidates(arena, "tuesday") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 0), stale.len);
    const fresh = candidates(arena, "wednesday") orelse return error.FtsUnavailable;
    try std.testing.expectEqual(@as(usize, 1), fresh.len);
    try std.testing.expectEqual(@as(usize, 1), try indexedRowCount(arena, "sess-edit"));
}
