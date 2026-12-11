//! Minimal Zig binding over the vendored SQLite amalgamation (vendor/sqlite).
//!
//! Lives beside its only consumers (the session-event store and the session
//! replica sync) rather than in `util/`: it is host-only by the header below
//! and no guest, `tools/zig/` helper, or second subsystem reaches it, so
//! `util/` would only advertise a shared surface that does not exist.
//!
//! Host-only by design: WASM guests never link SQLite. The surface is the
//! small slice the session event store needs — open/close, exec, prepared
//! statements with text/int binds and columns, last-insert-rowid — plus the
//! constants that make step/status handling read clearly. Everything is
//! host-tested beside the store (src/agent/session_events.zig).

const std = @import("std");
// 0.16 deprecates @cImport: sqlite3.h is translated by the build system
// (`addTranslateC` in build.zig) and linked here as a module. The amalgamation
// itself (vendor/sqlite/sqlite3.c) is compiled into each consuming module.
const c = @import("sqlite3_h");
// The owner-only mode a session database and its journal sidecars are
// tightened to. Not spelled as a literal here: `private_file` is the one
// name for "state that holds conversation text", and sqlite3_open_v2 has no
// std.Io handle to create the file through, so this module chmods the path
// the C library opened for it.
const atomic_write = @import("../util/atomic_write.zig");
const log = @import("../util/log.zig");

pub const Error = error{
    OpenFailed,
    ExecFailed,
    PrepareFailed,
    StepFailed,
    BindFailed,
    ColumnFailed,
    NotOpen,
};

/// One SQLite row constant returned by step().
pub const Step = enum {
    row,
    done,
};

/// sqlite3_errmsg / sqlite3_exec err_msg are NUL-terminated C strings.
/// translate-c types them `[*c]const u8` (nullable); after a null check
/// the same address is a sentinel-terminated string.
fn cSpan(p: [*c]const u8) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}

pub const Connection = struct {
    db: ?*c.sqlite3 = null,
    /// Human-readable diagnostics from the last failure, for the store to
    /// report WHERE the error came from. Always a slice of `err_buf` (or a
    /// static string): sqlite3's own error strings live in memory that
    /// `sqlite3_free`/`sqlite3_close_v2` reclaims before the caller can read
    /// a slice of it, so the text is copied out at the failure site.
    last_error: []const u8 = "",
    err_buf: [256]u8 = undefined,

    fn setErr(self: *Connection, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.last_error = self.err_buf[0..n];
    }

    /// Opens (creating if needed) the database at `path`.
    pub fn open(self: *Connection, path: [:0]const u8) Error!void {
        return self.openVolume(path, false);
    }

    /// Opens an existing database read-only: no file creation, no journal-mode
    /// conversion, no WAL sidecar heal, no mode tightening. A listing that
    /// opens one connection per session must not pay a write-open's DDL-class
    /// setup (a `PRAGMA journal_mode=WAL` write transaction, a reserved-lock
    /// `BEGIN IMMEDIATE`/`COMMIT` pair to materialize sidecars, and four
    /// `chmod` calls) on every row — that was the per-row cost of
    /// `listSessions`. The file must already exist; a missing one is
    /// `Error.OpenFailed`, never a fresh empty database.
    pub fn openReadOnly(self: *Connection, path: [:0]const u8) Error!void {
        return self.openVolume(path, true);
    }

    fn openVolume(self: *Connection, path: [:0]const u8, read_only: bool) Error!void {
        if (self.db != null) self.close();
        const flags: c_int = if (read_only)
            c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_FULLMUTEX
        else
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
        var out: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(path.ptr, &out, flags, null);
        if (rc != c.SQLITE_OK) {
            if (out) |db| {
                // Copy before close: the message lives in the handle being
                // freed on the next line.
                self.setErr(cSpan(c.sqlite3_errmsg(db)));
                _ = c.sqlite3_close_v2(db);
            } else {
                self.last_error = "sqlite3_open_v2 returned no handle";
            }
            return Error.OpenFailed;
        }
        self.db = out;
        // Busy handling: another connection (another thread, another process)
        // may hold the file briefly. Wait rather than fail an append. Set on
        // both volumes: it is connection state, not a file write, and a
        // rollback-journal reader still wants it.
        _ = c.sqlite3_busy_timeout(self.db.?, 5000);
        if (read_only) return;
        // WAL: readers (listing, search, event tails) proceed while a writer
        // (a streaming turn's save, the FTS swap) holds its transaction,
        // instead of queueing on the busy timeout. The mode persists in the
        // database file, so this is a one-time conversion per database; a
        // failure (read-only path, filesystem without shared memory) keeps
        // the default rollback journal and nothing else changes.
        _ = c.sqlite3_exec(self.db.?, "PRAGMA journal_mode=WAL;", null, null, null);
        // sqlite3_open_v2 creates the file with the process umask (typically
        // 0644). WAL sidecars appear on the first write, not on the pragma,
        // so a reserved-lock no-op is what makes them exist to chmod.
        // Conversation text lives in all three files. Matches atomic_write.private_file.
        _ = c.sqlite3_exec(self.db.?, "BEGIN IMMEDIATE;", null, null, null);
        _ = c.sqlite3_exec(self.db.?, "COMMIT;", null, null, null);
        tightenDbFiles(path);
    }

    pub fn close(self: *Connection) void {
        if (self.db) |db| {
            _ = c.sqlite3_close_v2(db);
            self.db = null;
        }
    }

    /// Runs a statement with no result rows (DDL, pragmas).
    pub fn exec(self: *Connection, sql: [:0]const u8) Error!void {
        const db = self.db orelse return Error.NotOpen;
        var err_msg: [*c]u8 = null;
        // sqlite3_free takes `?*anyopaque`; err_msg is the same heap pointer
        // typed as `[*c]u8` by translate-c.
        defer if (err_msg != null) c.sqlite3_free(@ptrCast(err_msg));
        const rc = c.sqlite3_exec(db, sql.ptr, null, null, &err_msg);
        if (rc != c.SQLITE_OK) {
            // Copy, not alias: the deferred sqlite3_free above reclaims
            // err_msg when this function returns, and the one reader of
            // last_error that matters — openDb's duplicate-column check on a
            // fresh database, where CREATE TABLE already carries the column
            // the migration ALTER re-adds — was matching against freed
            // memory and turning the expected "duplicate column name" into
            // a fatal open error.
            if (err_msg != null) self.setErr(cSpan(err_msg)) else self.last_error = "sqlite3_exec failed";
            return Error.ExecFailed;
        }
    }

    /// Prepares a statement against this connection.
    pub fn prepare(self: *Connection, sql: []const u8) Error!Statement {
        const db = self.db orelse return Error.NotOpen;
        var out: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &out, null);
        if (rc != c.SQLITE_OK) {
            // Same copy as exec: sqlite3_errmsg's buffer is only good until
            // the next call on this handle.
            self.setErr(cSpan(c.sqlite3_errmsg(db)));
            return Error.PrepareFailed;
        }
        return .{ .stmt = out, .conn = self };
    }

    /// The row id of the last successful INSERT on this connection.
    pub fn lastInsertRowid(self: *Connection) i64 {
        const db = self.db orelse return 0;
        return c.sqlite3_last_insert_rowid(db);
    }
};

/// `c.SQLITE_TRANSIENT` is `(sqlite3_destructor_type)-1`, and translate-c
/// materializes that cast as a comptime `@ptrFromInt` of all-ones, which zig
/// rejects on targets whose function pointers carry an alignment requirement
/// (aarch64-macos: "pointer type ... requires aligned address"). Redeclare
/// `sqlite3_bind_text` with the destructor parameter as the pointer-sized
/// integer it is at the ABI, so the sentinel never has to exist as a zig
/// function pointer at all.
const sqlite3_bind_text_raw = @extern(
    *const fn (?*c.sqlite3_stmt, c_int, [*c]const u8, c_int, usize) callconv(.c) c_int,
    .{ .name = "sqlite3_bind_text" },
);

/// SQLITE_TRANSIENT: sqlite copies the buffer before the bind returns.
const sqlite_transient: usize = std.math.maxInt(usize);

pub const Statement = struct {
    stmt: ?*c.sqlite3_stmt = null,
    /// The connection that prepared it, so a failed `step` can copy the
    /// driver's message out before the next call on that handle reclaims it.
    conn: *Connection,

    pub fn finalize(self: *Statement) void {
        if (self.stmt) |s| {
            _ = c.sqlite3_finalize(s);
            self.stmt = null;
        }
    }

    pub fn bindText(self: *Statement, index: c_int, value: []const u8) Error!void {
        const s = self.stmt orelse return Error.NotOpen;
        const rc = sqlite3_bind_text_raw(s, index, value.ptr, @intCast(value.len), sqlite_transient);
        if (rc != c.SQLITE_OK) return Error.BindFailed;
    }

    pub fn bindInt(self: *Statement, index: c_int, value: i64) Error!void {
        const s = self.stmt orelse return Error.NotOpen;
        const rc = c.sqlite3_bind_int64(s, index, value);
        if (rc != c.SQLITE_OK) return Error.BindFailed;
    }

    /// Steps once. `.row` means columnText/columnInt are valid for this row;
    /// `.done` means the statement finished.
    ///
    /// A failure copies the driver's message into `conn.last_error`. A refused
    /// write is the data layer refusing a row (a CHECK on `events.kind` or
    /// `messages.role`, a NOT NULL, a foreign key, a busy database), and
    /// `StepFailed` on its own said only that some statement failed: the
    /// caller logging `@errorName` had no way to tell a rejected row from a
    /// locked file. `openDb` already reads the text for the same reason.
    pub fn step(self: *Statement) Error!Step {
        const s = self.stmt orelse return Error.NotOpen;
        const rc = c.sqlite3_step(s);
        return switch (rc) {
            c.SQLITE_ROW => .row,
            c.SQLITE_DONE => .done,
            else => blk: {
                if (self.conn.db) |db| self.conn.setErr(cSpan(c.sqlite3_errmsg(db)));
                break :blk Error.StepFailed;
            },
        };
    }

    /// The text of column `index`, transient: copy it before the next step.
    pub fn columnText(self: *Statement, index: c_int) ?[]const u8 {
        const s = self.stmt orelse return null;
        const ptr = c.sqlite3_column_text(s, index);
        if (ptr == null) return null;
        const len = c.sqlite3_column_bytes(s, index);
        // Non-null after the check; length is sqlite3_column_bytes, not a sentinel.
        return @as([*]const u8, @ptrCast(ptr))[0..@intCast(len)];
    }

    pub fn columnInt(self: *Statement, index: c_int) i64 {
        const s = self.stmt orelse return 0;
        return c.sqlite3_column_int64(s, index);
    }

    /// Rewinds a statement for reuse, clearing its bindings. A bare
    /// `sqlite3_reset` keeps every bound value, so a caller that rebinds only
    /// the columns it cares about re-inserts the previous row's value into the
    /// ones it left alone. `bindText`/`bindInt` take the value they are given,
    /// so clearing here is the only place the leftover can go.
    pub fn reset(self: *Statement) void {
        if (self.stmt) |s| {
            _ = c.sqlite3_clear_bindings(s);
            _ = c.sqlite3_reset(s);
        }
    }
};

/// Convenience: a BEGIN/COMMIT wrapper for the rare multi-statement write.
pub const Transaction = struct {
    conn: *Connection,
    active: bool = false,

    pub fn begin(conn: *Connection) Error!Transaction {
        try conn.exec("BEGIN IMMEDIATE;");
        return .{ .conn = conn, .active = true };
    }

    pub fn commit(self: *Transaction) Error!void {
        try self.conn.exec("COMMIT;");
        self.active = false;
    }

    /// Undoes an unfinished transaction. A failure here leaves the connection
    /// inside an open transaction, so every later statement joins it instead
    /// of autocommitting, and the caller has already returned the error that
    /// sent it down the rollback path. Say so rather than dropping it.
    pub fn rollback(self: *Transaction) void {
        if (self.active) {
            self.conn.exec("ROLLBACK;") catch |err| {
                log.log(.warn, "sqlite rollback failed: {s}", .{@errorName(err)});
            };
            self.active = false;
        }
    }
};

fn chmodOwnerOnly(path: [*:0]const u8) void {
    _ = std.posix.system.chmod(path, @intFromEnum(atomic_write.private_file));
}

/// Owner-only on `path` and the SQLite journal sidecars, at
/// `atomic_write.private_file`'s mode. A missing sidecar is ignored: WAL files
/// appear only after the journal_mode pragma, and a rollback-journal file is
/// only there after a crash.
fn tightenDbFiles(path: [:0]const u8) void {
    chmodOwnerOnly(path.ptr);
    const suffixes = [_][]const u8{ "-wal", "-shm", "-journal" };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (suffixes) |suffix| {
        const n = path.len + suffix.len;
        if (n + 1 > buf.len) continue;
        @memcpy(buf[0..path.len], path);
        @memcpy(buf[path.len..][0..suffix.len], suffix);
        buf[n] = 0;
        chmodOwnerOnly(buf[0..n :0].ptr);
    }
}

const test_env = @import("../util/test_env.zig");

fn expectOwnerOnly(io: std.Io, path: []const u8) !void {
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), @as(std.posix.mode_t, @intFromEnum(st.permissions)) & 0o777);
}

test "open tightens the database and WAL sidecars to owner-only" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/conv.db", .{&env.tmp.sub_path});
    const pathz = try arena.dupeZ(u8, path);

    var conn: Connection = .{};
    try conn.open(pathz);
    defer conn.close();

    try expectOwnerOnly(io, path);
    try expectOwnerOnly(io, try std.fmt.allocPrint(arena, "{s}-wal", .{path}));
    try expectOwnerOnly(io, try std.fmt.allocPrint(arena, "{s}-shm", .{path}));
}

test "reset clears the bindings a previous row left behind" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/reset.db", .{&env.tmp.sub_path});
    const pathz = try arena.dupeZ(u8, path);

    var conn: Connection = .{};
    try conn.open(pathz);
    defer conn.close();
    try conn.exec("CREATE TABLE rows (a TEXT, b TEXT);");

    var stmt = try conn.prepare("INSERT INTO rows (a, b) VALUES (?1, ?2);");
    defer stmt.finalize();
    try stmt.bindText(1, "first");
    try stmt.bindText(2, "second");
    _ = try stmt.step();

    // The everyday reuse shape: only column `a` is rebound, so `b` must come
    // back NULL rather than as the previous row's value.
    stmt.reset();
    try stmt.bindText(1, "third");
    _ = try stmt.step();

    var rd = try conn.prepare("SELECT b FROM rows WHERE a = 'third';");
    defer rd.finalize();
    try std.testing.expectEqual(Step.row, try rd.step());
    try std.testing.expect(rd.columnText(0) == null);
}

test "a failed step names the constraint that refused the row" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const arena = env.arena();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/err.db", .{&env.tmp.sub_path});
    const pathz = try arena.dupeZ(u8, path);

    var conn: Connection = .{};
    try conn.open(pathz);
    defer conn.close();
    try conn.exec("CREATE TABLE rows (role TEXT NOT NULL CHECK (role IN ('user', 'assistant')));");

    var stmt = try conn.prepare("INSERT INTO rows (role) VALUES (?1);");
    defer stmt.finalize();
    try stmt.bindText(1, "root");
    try std.testing.expectError(Error.StepFailed, stmt.step());
    // The driver text is copied out at the failure site, because the buffer
    // sqlite3_errmsg returns is only good until the next call on the handle.
    try std.testing.expect(std.mem.indexOf(u8, conn.last_error, "CHECK constraint failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, conn.last_error, "role") != null);
}

test "a read-only open reads rows and mints no file on a missing path" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/ro.db", .{&env.tmp.sub_path});
    const pathz = try arena.dupeZ(u8, path);

    // A missing file is an error, never a fresh empty database: the listing
    // reaches this with ids a search named, and minting one would litter the
    // store with titleless databases.
    {
        var conn: Connection = .{};
        try std.testing.expectError(Error.OpenFailed, conn.openReadOnly(pathz));
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));

    {
        var conn: Connection = .{};
        try conn.open(pathz);
        defer conn.close();
        try conn.exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
        try conn.exec("INSERT INTO meta (key, value) VALUES ('title', 'hello');");
    }
    _ = std.posix.system.chmod(pathz.ptr, 0o644);
    {
        var conn: Connection = .{};
        try conn.openReadOnly(pathz);
        defer conn.close();
        var stmt = try conn.prepare("SELECT value FROM meta WHERE key = 'title';");
        defer stmt.finalize();
        try std.testing.expectEqual(Step.row, try stmt.step());
        try std.testing.expectEqualStrings("hello", stmt.columnText(0) orelse "");
    }
    // The read-only open must not heal modes: that is the write-open's job,
    // and skipping it is the whole point of the read-only path.
    {
        const st = try std.Io.Dir.cwd().statFile(io, path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), @as(std.posix.mode_t, @intFromEnum(st.permissions)) & 0o777);
    }
}

test "open re-tightens a database that was created world-readable" {
    var env: test_env.Env = .init();
    defer env.deinit();
    const io = env.io();
    const arena = env.arena();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/old.db", .{&env.tmp.sub_path});
    const pathz = try arena.dupeZ(u8, path);

    {
        var conn: Connection = .{};
        try conn.open(pathz);
        conn.close();
    }
    // A file written before the chmod, or by another writer, can sit at 0644.
    // The next open must heal it rather than leave the transcript world-readable.
    _ = std.posix.system.chmod(pathz.ptr, 0o644);
    {
        const st = try std.Io.Dir.cwd().statFile(io, path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), @as(std.posix.mode_t, @intFromEnum(st.permissions)) & 0o777);
    }

    var conn: Connection = .{};
    try conn.open(pathz);
    defer conn.close();
    try expectOwnerOnly(io, path);
}
