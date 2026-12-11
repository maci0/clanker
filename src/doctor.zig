//! `clanker doctor` and `clanker setup`.
//!
//! doctor answers "why is it not working" without the user having to know
//! where clanker keeps things. Every check is read-only and offline: the
//! failures it looks for are the ones this project actually produces (a
//! missing `zig build tools`, an unset key env var, a `default_provider`
//! naming nothing), not a generic health checklist. Connectivity needs the
//! network and belongs to `clanker providers check`, which doctor points at
//! rather than doing itself.
//!
//! setup is the guided first run: scaffold what `init` scaffolds, then look
//! at which provider keys are actually in the environment and say which
//! provider that makes usable, finishing with the same checks doctor runs.

const std = @import("std");
const config = @import("config.zig");
const registry = @import("toolhost/registry.zig");
const log = @import("util/log.zig");
const ensure_dir = @import("util/ensure_dir.zig");
const vertex_token = @import("llm/vertex_token.zig");
const llm_registry = @import("llm/registry.zig");
const oauth_store = @import("llm/oauth_store.zig");
/// For the one list of paths a linked worktree gets as symlinks back to its
/// main checkout. Reading the names from the module that creates the links is
/// what keeps the assertion here from drifting away from the linking there.
const worktree = @import("improve/worktree.zig");
/// Snapshot stamps are UTC civil dates. The conversion lives in one place
/// (`schedule_cron.zig`); a second Hinnant copy here used to accept 31 April
/// and 29 February in a non-leap year, which then overflowed into a later
/// real day and won the newest-name scan.
/// The shared 80-column word wrap, so doctor detail lines stay inside the
/// same column the records help uses rather than scrolling sideways.
const records_common = @import("records/common.zig");
const cron = @import("schedule_cron");
const build_options = @import("build_options");
const build_mode = @import("util/build_mode.zig");
const plat_os: []const u8 = switch (@import("builtin").os.tag) {
    .linux => "linux",
    .macos => "macos",
    .windows => "windows",
    else => "other",
};
const plat_arch: []const u8 = switch (@import("builtin").cpu.arch) {
    .x86_64 => "x86_64",
    .aarch64 => "aarch64",
    else => "other",
};

const Status = enum {
    ok,
    warn,
    fail,

    fn mark(self: Status) []const u8 {
        return switch (self) {
            .ok => "ok  ",
            .warn => "warn",
            .fail => "FAIL",
        };
    }
};

/// Wraps one doctor detail at the help column: the first line continues the
/// label line at `detail_col`, later lines hang at `label_col`. Words stay
/// whole (a path split across lines is no longer copy-pasteable).
const wrap_spaces = " " ** 64;

fn wrapDetail(w: *std.Io.Writer, detail: []const u8, detail_col: usize, label_col: usize) !void {
    const cols = records_common.help_columns;
    var col: usize = detail_col;
    var it = std.mem.tokenizeAny(u8, detail, " \t\n");
    var first = true;
    while (it.next()) |word| {
        if (col == detail_col and first) {
            try w.writeAll(word);
            col += word.len;
            first = false;
            continue;
        }
        if (col == label_col) {
            try w.writeAll(wrap_spaces[0..label_col]);
            try w.writeAll(word);
            col = label_col + word.len;
            continue;
        }
        if (col + 1 + word.len > cols) {
            try w.writeByte('\n');
            try w.writeAll(wrap_spaces[0..label_col]);
            try w.writeAll(word);
            col = label_col + word.len;
            continue;
        }
        try w.writeByte(' ');
        try w.writeAll(word);
        col += 1 + word.len;
    }
    try w.writeByte('\n');
}

const DoctorItem = struct {
    section: []const u8,
    status: []const u8,
    label: []const u8,
    detail: []const u8,
};

const Report = struct {
    w: *std.Io.Writer,
    failures: usize = 0,
    warnings: usize = 0,
    default_provider: []const u8 = "",
    /// JSON mode collects one item per check and skips the text layout.
    /// Defaults keep every `Report{ .w = ... }` literal compiling.
    json: bool = false,
    arena: std.mem.Allocator = std.heap.page_allocator,
    section_name: []const u8 = "",
    items: std.ArrayList(DoctorItem) = .empty,

    fn statusWord(status: Status) []const u8 {
        return switch (status) {
            .ok => "ok",
            .warn => "warn",
            .fail => "fail",
        };
    }

    fn line(self: *Report, status: Status, label: []const u8, detail: []const u8) void {
        switch (status) {
            .fail => self.failures += 1,
            .warn => self.warnings += 1,
            .ok => {},
        }
        if (self.json) {
            self.items.append(self.arena, .{
                .section = self.section_name,
                .status = statusWord(status),
                .label = label,
                .detail = detail,
            }) catch {};
            return;
        }
        if (detail.len > 0) {
            // Wrapped at the records help column so a piped or 80-column
            // reading never has to scroll sideways for the explanation; the
            // words themselves stay whole, so a path in the detail is still
            // copy-pasteable on its own line. The continuation hangs at the
            // label column (after "  [warn] ") rather than under the detail,
            // which would leave only 45 columns for the words.
            const label_col: usize = 2 + 1 + 4 + 1 + 1;
            const detail_col: usize = label_col + 26 + 1;
            if (detail_col + detail.len <= records_common.help_columns) {
                self.w.print("  [{s}] {s: <26} {s}\n", .{ status.mark(), label, detail }) catch {};
            } else {
                self.w.print("  [{s}] {s: <26} ", .{ status.mark(), label }) catch {};
                wrapDetail(self.w, detail, detail_col, label_col) catch {};
            }
        } else {
            self.w.print("  [{s}] {s}\n", .{ status.mark(), label }) catch {};
        }
    }

    fn section(self: *Report, title: []const u8) void {
        self.section_name = title;
        if (self.json) return;
        self.w.print("\n{s}\n", .{title}) catch {};
    }
};

fn writeDoctorJson(io: std.Io, rep: *Report) void {
    const pretty = std.Io.File.stdout().isTty(io) catch false;
    var aw: std.Io.Writer.Allocating = .init(rep.arena);
    var s = std.json.Stringify{
        .writer = &aw.writer,
        .options = .{ .whitespace = if (pretty) .indent_2 else .minified },
    };
    s.beginObject() catch return;
    s.objectField("items") catch return;
    s.beginArray() catch return;
    for (rep.items.items) |item| {
        s.beginObject() catch return;
        s.objectField("section") catch return;
        s.write(item.section) catch return;
        s.objectField("status") catch return;
        s.write(item.status) catch return;
        s.objectField("label") catch return;
        s.write(item.label) catch return;
        s.objectField("detail") catch return;
        s.write(item.detail) catch return;
        s.endObject() catch return;
    }
    s.endArray() catch return;
    s.objectField("failures") catch return;
    s.write(rep.failures) catch return;
    s.objectField("warnings") catch return;
    s.write(rep.warnings) catch return;
    s.endObject() catch return;
    aw.writer.writeByte('\n') catch return;
    rep.w.writeAll(aw.written()) catch {};
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn dirHasEntries(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    const entry = it.next(io) catch null;
    return entry != null;
}

/// One gitignored path a linked worktree gets as a SYMLINK back to its main
/// checkout, and what a private file in its place costs.
const LinkedPath = struct {
    name: []const u8,
    /// Severity when the name holds a real file instead of the link.
    replaced: Status,
    /// What the detached copy costs, printed after the target.
    cost: []const u8,
};

/// The names come from `improve/worktree.zig`, never a second copy here:
/// `local_config_names` is what `prepareLinked` (and `clanker worktree
/// prepare`) links, `shared_state_link_names` what `linkSharedState` links for
/// an improve run. A list restated here would drift the moment either grows.
///
/// The two halves differ in severity, not in kind. A worktree may legitimately
/// hold its own `config.local.toml` -- `prepareLinked` never overwrites an
/// existing name for exactly that reason -- so a real file there is worth
/// saying and not worth failing over. The shared-state pair has no such
/// reading: a private ledger is silent data loss, which is the defect in
/// docs/reports/bugs/2026-08-17-improve-ledger-written-to-a-worktree-copy.md.
const linked_worktree_paths = blk: {
    var out: [worktree.local_config_names.len + worktree.shared_state_link_names.len]LinkedPath = undefined;
    var i: usize = 0;
    for (worktree.local_config_names) |name| {
        out[i] = .{
            .name = name,
            .replaced = .warn,
            .cost = "edits here never reach the checkout, and its edits never reach this tree",
        };
        i += 1;
    }
    for (worktree.shared_state_link_names) |name| {
        out[i] = .{
            .name = name,
            .replaced = .fail,
            .cost = "every write lands in a copy thrown away with the worktree",
        };
        i += 1;
    }
    break :blk out;
};

/// The cadence of the state backup (`scripts/systemd/clanker-state-backup.timer`
/// fires every 30 minutes) and how far past one interval the newest snapshot
/// may lag before doctor calls the schedule missed. Two hours rides out a
/// suspended machine catching up through the timer's `Persistent=true`
/// without crying wolf four times a day.
const backup_interval_min: i64 = 30;
const backup_stale_after_s: i64 = 2 * 60 * 60;

/// `scripts/backup-state.sh` names snapshots `<YYYYmmddTHHMMSS>Z` in UTC.
fn isSnapshotName(name: []const u8) bool {
    if (!isSnapshotShape(name)) return false;
    // The digits being a real date is part of the shape: month 13 sorts
    // lexicographically like any other name and would otherwise win the
    // newest-name scan or be reported as the schedule.
    return snapshotEpoch(name) != null;
}

/// Byte shape only: `<YYYYmmddTHHMMSS>Z`, which is what keeps `latest`,
/// `.incomplete` staging dirs, and anything else out of the scan.
fn isSnapshotShape(name: []const u8) bool {
    if (name.len != 16) return false;
    if (name[8] != 'T' or name[15] != 'Z') return false;
    for (name[0..8]) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    for (name[9..15]) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

/// A snapshot name to unix seconds, or null when the date is not real.
/// Field ranges (month 13, hour 25) are not enough: Hinnant's civil-from-days
/// overflows 31 April into 1 May and 29 February of a non-leap year into
/// 1 March, which would then sort as a later, "newer" snapshot.
fn snapshotEpoch(name: []const u8) ?i64 {
    if (name.len != 16) return null;
    if (name[8] != 'T' or name[15] != 'Z') return null;
    const p = struct {
        fn digits(s: []const u8) ?i64 {
            var v: i64 = 0;
            for (s) |ch| {
                if (ch < '0' or ch > '9') return null;
                v = v * 10 + (ch - '0');
            }
            return v;
        }
    };
    const year = p.digits(name[0..4]) orelse return null;
    const month = p.digits(name[4..6]) orelse return null;
    const day = p.digits(name[6..8]) orelse return null;
    const hour = p.digits(name[9..11]) orelse return null;
    const minute = p.digits(name[11..13]) orelse return null;
    const second = p.digits(name[13..15]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    // Four name digits fit i32; the range checks above fit u8.
    const epoch = cron.epochFromCivil(
        @intCast(year),
        @intCast(month),
        @intCast(day),
        @intCast(hour),
        @intCast(minute),
        @intCast(second),
    );
    const back = cron.civilFromEpoch(epoch);
    if (@as(i64, back.year) != year or
        @as(i64, back.month) != month or
        @as(i64, back.day) != day or
        @as(i64, back.hour) != hour or
        @as(i64, back.minute) != minute or
        @as(i64, back.second) != second) return null;
    return epoch;
}

/// The inverse of `snapshotEpoch`: unix seconds to the UTC stamp a snapshot
/// directory is named with. Written into `buf`, which must be >= 16 bytes.
/// The digits are placed by hand rather than `std.fmt.bufPrint` because the
/// fixed-buffer writer of this std refuses an exactly-full final write
/// (NoSpaceLeft at 16 bytes into a 16-byte buffer).
fn writeStamp(buf: []u8, epoch: i64) []const u8 {
    const c = cron.civilFromEpoch(epoch);
    const put2 = struct {
        fn f(out: []u8, v: i64) void {
            out[0] = '0' + @as(u8, @intCast(@divTrunc(v, 10)));
            out[1] = '0' + @as(u8, @intCast(@mod(v, 10)));
        }
    }.f;
    put2(buf[0..2], @divTrunc(@as(i64, c.year), 100));
    put2(buf[2..4], @mod(@as(i64, c.year), 100));
    put2(buf[4..6], c.month);
    put2(buf[6..8], c.day);
    buf[8] = 'T';
    put2(buf[9..11], c.hour);
    put2(buf[11..13], c.minute);
    put2(buf[13..15], c.second);
    buf[15] = 'Z';
    return buf[0..16];
}

/// The newest snapshot-shaped directory name under an open backup root, and
/// how many there are. Null when the root holds no snapshot, so callers report
/// the root's state themselves. Names are fixed-width UTC stamps, so
/// lexicographic order IS chronological order (the prune in backup-state.sh
/// relies on the same).
const NewestSnapshot = struct { name: []const u8, count: usize };

fn scanNewest(io: std.Io, arena: std.mem.Allocator, bdir: *std.Io.Dir) !?NewestSnapshot {
    var newest: []const u8 = "";
    var count: usize = 0;
    var it = bdir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!isSnapshotName(entry.name)) continue;
        count += 1;
        if (newest.len == 0 or std.mem.order(u8, entry.name, newest) == .gt) {
            newest = try arena.dupe(u8, entry.name);
        }
    }
    if (count == 0) return null;
    return NewestSnapshot{ .name = newest, .count = count };
}

fn newestSnapshot(io: std.Io, arena: std.mem.Allocator, backup_root: []const u8) !?NewestSnapshot {
    var bdir = std.Io.Dir.cwd().openDir(io, backup_root, .{ .iterate = true }) catch return null;
    defer bdir.close(io);
    return scanNewest(io, arena, &bdir);
}

/// An rsync remote spec (`host:path`, `user@host:path`) is a colon with no
/// slash before it; a local path never has one. The mirror can only be read
/// when it is local, so this decides whether its freshness is checkable at
/// all rather than guessing at the colon.
fn isRemoteRsyncDest(dest: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, dest, ':') orelse return false;
    return std.mem.indexOfScalar(u8, dest[0..colon], '/') == null;
}

/// Second failure domain. `local_newest` is the newest snapshot in the
/// checked-out store, or null when the store has none. A configured mirror is
/// only a second copy if it actually holds one: the mirror write fails loudly
/// on the run that breaks, and nothing after it re-asserts, so a destination
/// that stopped being reachable leaves a stale copy that still reads as
/// healthy. A remote destination has no local directory to read, so it is
/// reported as configured-and-unchecked rather than counted as a pass.
fn reportOffsiteMirror(
    io: std.Io,
    arena: std.mem.Allocator,
    offsite_dest: []const u8,
    local_newest: ?NewestSnapshot,
    rep: *Report,
) !void {
    if (offsite_dest.len == 0) {
        rep.line(
            .warn,
            "offsite mirror",
            "CLANKER_BACKUP_OFFSITE_DEST is unset: every copy shares the store's disk; set it to an rsync destination outside that volume",
        );
        return;
    }
    if (isRemoteRsyncDest(offsite_dest)) {
        // A warning, not an ok: the destination is configured but nothing
        // here has read it, so counting it as a healthy second copy would
        // report a pass the check never earned. The mirror run failing is
        // the only signal, and it fires once.
        rep.line(
            .warn,
            "offsite mirror",
            try std.fmt.allocPrint(arena, "{s} is remote, so its freshness is not checked from here; a mirror run that fails fails the backup service loudly", .{offsite_dest}),
        );
        return;
    }
    if (!dirExists(io, offsite_dest)) {
        rep.line(
            .warn,
            "offsite mirror",
            try std.fmt.allocPrint(arena, "{s} is not readable from this host: the second failure domain is not being written", .{offsite_dest}),
        );
        return;
    }
    const mirrored = try newestSnapshot(io, arena, offsite_dest) orelse {
        rep.line(
            .warn,
            "offsite mirror",
            try std.fmt.allocPrint(arena, "{s} holds no snapshot: the second failure domain is empty or stale", .{offsite_dest}),
        );
        return;
    };
    if (local_newest) |local| {
        if (std.mem.order(u8, mirrored.name, local.name) == .lt) {
            rep.line(
                .warn,
                "offsite mirror",
                try std.fmt.allocPrint(arena, "{s}: newest is {s}, behind the local {s}; the mirror stopped following the store", .{ offsite_dest, mirrored.name, local.name }),
            );
            return;
        }
        rep.line(.ok, "offsite mirror", try std.fmt.allocPrint(arena, "{s}: newest {s} ({d} present)", .{ offsite_dest, mirrored.name, mirrored.count }));
        return;
    }
    rep.line(.ok, "offsite mirror", try std.fmt.allocPrint(arena, "{s}: newest {s} ({d} present)", .{ offsite_dest, mirrored.name, mirrored.count }));
}

/// Reports the durability posture of the runtime-local store: whether the
/// state backup is installed and current, and whether a second failure
/// domain exists at all. Read-only and offline, like every doctor check; the
/// facts come from the layout `scripts/backup-state.sh` creates, so the
/// check cannot drift into describing an arrangement the script would
/// refuse. A backup whose failures live only in the systemd journal is a
/// backup nobody notices losing -- this section is the proactive surface.
///
/// `offsite_dest` is the `CLANKER_BACKUP_OFFSITE_DEST` value (empty when
/// unset) and `now_s` the wall clock, both passed rather than read here so
/// tests can pin them.
fn checkStateBackups(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    offsite_dest: []const u8,
    now_s: i64,
    rep: *Report,
) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // Derived from the same name the backup script reads: wherever `state`
    // resolves, its parent holds `backups/`. A relative link target composes
    // against cwd exactly as the kernel would resolve it, so opening the
    // derived backup root lands in the same place the script writes.
    const n = dir.readLink(io, "state", &buf) catch |err| switch (err) {
        // Never scaffolded: the directories section already reported that,
        // and there is no store here to back up yet.
        error.FileNotFound => return,
        // What scripts/backup-state.sh refuses outright: snapshots would land
        // inside the checkout, on the data's own disk, and a re-clone or
        // `git clean` deletes them. The timer shows this as a failed service
        // in its journal only; say it where an operator looks.
        error.NotLink => {
            rep.line(
                .warn,
                "state",
                "a real directory in the checkout, not a link into external storage; scripts/backup-state.sh refuses to back this up",
            );
            return;
        },
        else => {
            rep.line(.warn, "state", @errorName(err));
            return;
        },
    };
    const resolved = buf[0..n];
    const storage_root = std.fs.path.dirname(resolved) orelse return;
    const backup_root = try std.fmt.allocPrint(arena, "{s}/backups", .{storage_root});
    var bdir = std.Io.Dir.cwd().openDir(io, backup_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            rep.line(
                .warn,
                "snapshots",
                try std.fmt.allocPrint(arena, "none under {s}: the state backup has never run; install it with scripts/install-state-backup.sh", .{backup_root}),
            );
            return;
        },
        else => {
            rep.line(.warn, "snapshots", @errorName(err));
            return;
        },
    };
    defer bdir.close(io);

    const found = try scanNewest(io, arena, &bdir);
    if (found == null) {
        rep.line(
            .warn,
            "snapshots",
            try std.fmt.allocPrint(arena, "no snapshot under {s}; every timer run is failing -- see docs/runbooks/state-backups-not-running.md", .{backup_root}),
        );
    } else {
        const newest = found.?.name;
        const count = found.?.count;
        var stamp_buf: [16]u8 = undefined;
        const cutoff = writeStamp(&stamp_buf, now_s - backup_stale_after_s);
        const ts = snapshotEpoch(newest) orelse 0;
        const age_s = @max(now_s - ts, 0);
        if (std.mem.order(u8, newest, cutoff) == .lt) {
            rep.line(
                .warn,
                "snapshots",
                try std.fmt.allocPrint(arena, "newest is {s}, over {d} min old (timer runs every {d} min): the schedule is being missed -- docs/runbooks/state-backups-not-running.md", .{ newest, backup_stale_after_s / 60, backup_interval_min }),
            );
        } else if (age_s >= 90 * 60) {
            rep.line(.ok, "snapshots", try std.fmt.allocPrint(arena, "{d} present, newest {s} ({d} h old)", .{ count, newest, @divTrunc(age_s, 3600) }));
        } else {
            rep.line(.ok, "snapshots", try std.fmt.allocPrint(arena, "{d} present, newest {s}, {d} min old", .{ count, newest, @divTrunc(age_s, 60) }));
        }
    }

    // Second failure domain. Snapshots live beside the store they protect
    // (accepted posture, documented in the script and the restore runbook),
    // so without an off-site mirror one dead volume takes every copy. The
    // variable is read from the environment the way the timer's service
    // inherits it.
    try reportOffsiteMirror(io, arena, offsite_dest, found, rep);
}

/// `clanker-state-backup.service` is a systemd *user* service: it reads its
/// configuration from `EnvironmentFile=`, not from the login shell, so a
/// `CLANKER_BACKUP_OFFSITE_DEST` exported in a profile never reaches the timer.
/// Reading the process environment here would report a second failure domain
/// the scheduled run has never written to. The file wins, and the process
/// environment is the fallback so a hand-run `backup-state.sh` is still
/// described when no service file exists.
fn serviceOffsiteDest(
    io: std.Io,
    arena: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
) []const u8 {
    if (backupEnvFileValue(io, arena, environ_map, "CLANKER_BACKUP_OFFSITE_DEST")) |v| return v;
    return environ_map.get("CLANKER_BACKUP_OFFSITE_DEST") orelse "";
}

/// `KEY=value` out of the service environment file, or null when the file is
/// absent or leaves the key commented out. One `KEY=value` per line, matching
/// what `EnvironmentFile=` accepts; the written template ships every setting
/// commented, so a commented key must read as unset rather than as an empty
/// destination.
///
/// The path is `$HOME/.config/clanker/backup.env` and deliberately not
/// `$XDG_CONFIG_HOME/...`: both units name `EnvironmentFile=-%h/.config/clanker/backup.env`
/// literally, because a unit expands no variable there. Reading a different
/// file than the timer reads is how doctor came to report an off-site mirror
/// as configured while the scheduled run never wrote one.
fn backupEnvFileValue(
    io: std.Io,
    arena: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    key: []const u8,
) ?[]const u8 {
    const path = backupEnvPath(arena, environ_map) orelse return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_backup_env_bytes)) catch return null;
    return envFileLookup(arena, text, key);
}

/// The `EnvironmentFile=` path both backup units name, or null when there is
/// no `HOME` to anchor it to. It ignores `XDG_CONFIG_HOME` on purpose; see
/// `backupEnvFileValue`.
fn backupEnvPath(arena: std.mem.Allocator, environ_map: *std.process.Environ.Map) ?[]const u8 {
    const home = environ_map.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}/.config/clanker/backup.env", .{home}) catch null;
}

const max_backup_env_bytes = 64 * 1024;

/// systemd `EnvironmentFile=` syntax, restricted to what the template the
/// installer writes can contain: a leading `#` comment, `KEY=value`, and an
/// optional pair of matching quotes around the value.
fn envFileLookup(arena: std.mem.Allocator, text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key)) continue;
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (value.len >= 2 and
            (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0])
        {
            value = value[1 .. value.len - 1];
        }
        if (value.len == 0) return null;
        return arena.dupe(u8, value) catch null;
    }
    return null;
}

/// The main checkout a linked worktree's `.git` FILE points back at, or null
/// when this is not a linked worktree. In an ordinary checkout `.git` is a
/// DIRECTORY, so the read fails and doctor skips the whole section rather than
/// reporting on names that were never meant to be links.
fn worktreeMainCheckout(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir) ?[]const u8 {
    const contents = dir.readFileAlloc(io, ".git", arena, .limited(4096)) catch return null;
    return worktree.mainCheckoutFromGitFile(contents);
}

/// Asserts that the entries a linked worktree is given as symlinks are still
/// symlinks.
///
/// Nothing else checks this. `atomic_write.writeFile` resolves a leaf link
/// before renaming, which is where the defect lived and where its unit tests
/// sit, but any other writer that renames onto one of these names replaces the
/// link with a private regular file and nothing says so: the run keeps working,
/// keeps writing, and its writes stop being visible to anyone else.
fn checkWorktreeLinks(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    main_checkout: []const u8,
    rep: *Report,
) !void {
    for (linked_worktree_paths) |entry| {
        const target = try std.fmt.allocPrint(arena, "{s}/{s}", .{ main_checkout, entry.name });
        // Nothing in the main checkout to link TO: both linkers skip a name
        // the checkout does not have, so a real file at that name here is the
        // worktree's own and never was a link. Absolute, so the cwd handle is
        // ignored and this asks about the checkout rather than about `dir`.
        std.Io.Dir.cwd().access(io, target, .{}) catch continue;

        var buf: [4096]u8 = undefined;
        const n = dir.readLink(io, entry.name, &buf) catch |err| switch (err) {
            // Never provisioned. A fresh worktree legitimately has neither
            // half of the pair, and `clanker worktree prepare` is the fix for
            // the config half; absent is not detached.
            error.FileNotFound => continue,
            // The whole reason this check exists. A link is replaced by a
            // regular file whenever a writer renames onto the link's own name
            // instead of onto its target, and the run then reads and writes a
            // copy nobody else sees.
            error.NotLink => {
                rep.line(entry.replaced, entry.name, try std.fmt.allocPrint(
                    arena,
                    "a private copy, not a link to {s}: {s}",
                    .{ target, entry.cost },
                ));
                continue;
            },
            else => {
                rep.line(.warn, entry.name, @errorName(err));
                continue;
            },
        };
        // The target is printed, not just "ok": a link pointing at the wrong
        // checkout reads the same as a correct one until you can see where it
        // goes.
        rep.line(.ok, entry.name, try std.fmt.allocPrint(arena, "links to {s}", .{buf[0..n]}));
    }
}

/// How far the config reaches off this machine. `clanker serve` warns about
/// one case (a proxy on a broad host with no token); the rest of the listener
/// surface, and every grant a tool inherits, was only visible by reading the
/// config, and these are the values an operator changes when moving a
/// deployment off a laptop.
///
/// `isLoopbackHost` and `tokenInEffect` are the same two answers `cmdServe`
/// warns from, so the report cannot disagree with the startup log about what
/// "unprotected" means.
const proxy = @import("serve/proxy.zig");
///
/// A non-loopback bind is a warning, not a failure: it is a legitimate LAN or
/// container setup. What it says is the part that is otherwise invisible,
/// that `/api` has no credential of its own and is held back by the Host and
/// Origin guards (`serve/http.zig`) alone.
///
/// The host read here is the one the process actually binds: `CLANKER_HOST`
/// wins over `[serve].host` in `resolveListen`, and reading only the file
/// reported a LAN-exposed, token-less proxy as `.ok` under the env var every
/// service file sets. A `--host` flag is still invisible from here, so the
/// line names the layer it read.
fn checkNetworkExposure(
    arena: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    cfg: *const config.Config,
    rep: *Report,
) !void {
    // Same two layers `resolveListen` resolves the bind from, weakest first:
    // `[serve].host`, then `CLANKER_HOST`. The flag is not visible here.
    const env_host: ?[]const u8 = blk: {
        const v = environ_map.get("CLANKER_HOST") orelse break :blk null;
        const trimmed = std.mem.trim(u8, v, " \t");
        break :blk if (trimmed.len > 0) trimmed else null;
    };
    const from_env = env_host != null and cfg.serve.host == null;
    const host = env_host orelse cfg.serve.host;
    const broad = host != null and !proxy.isLoopbackHost(host.?);
    const source = if (from_env) " (CLANKER_HOST)" else if (host != null) " (config.toml)" else "";
    if (broad) {
        rep.line(.warn, "serve.host", try std.fmt.allocPrint(
            arena,
            "{s}{s} is reachable off this machine; /api takes no token, so a Host/Origin guard is all that holds it (a --host flag overrides this value)",
            .{ host.?, source },
        ));
    } else {
        rep.line(.ok, "serve.host", if (host) |h|
            try std.fmt.allocPrint(arena, "{s}{s} (loopback)", .{ h, source })
        else
            "unset (loopback default)");
    }
    if (cfg.serve.proxy) {
        const unprotected = broad and !proxy.tokenInEffect(&cfg.serve, environ_map);
        rep.line(
            if (unprotected) .warn else .ok,
            "serve.proxy",
            if (unprotected)
                try std.fmt.allocPrint(arena, "mounted on {s}{s} without proxy_token_env; anyone reaching it spends the configured keys", .{ host.?, source })
            else if (proxy.tokenInEffect(&cfg.serve, environ_map))
                "mounted; proxy_token_env is set"
            else
                "mounted; loopback, no token needed",
        );
    }
    for (cfg.web.allow) |allowed| {
        if (std.mem.eql(u8, allowed, "*")) {
            rep.line(.warn, "web.allow", "\"*\" lets the research tools reach any host");
        }
    }
}

/// What a provider's `base_url` tells doctor. An empty one is a legitimate
/// "use the provider default" for the two Vertex kinds, which build their
/// endpoint from `location`; every other kind also has a default, but its
/// entry is expected to carry the URL, so doctor still says so (as a warning
/// for a non-default entry). `llm_registry.unconfiguredReason` is the canonical
/// availability gate and exempts the same Vertex pair, so the two must not
/// disagree about what counts as configured.
const BaseUrlVerdict = enum { ok, default_url, lacks_scheme, empty };

fn baseUrlVerdict(p: *const config.Provider) BaseUrlVerdict {
    if (p.base_url.len > 0) {
        const has_scheme = std.mem.startsWith(u8, p.base_url, "http://") or
            std.mem.startsWith(u8, p.base_url, "https://");
        return if (has_scheme) .ok else .lacks_scheme;
    }
    return if (llm_registry.forKind(p.kind).auth.needs_project_location) .default_url else .empty;
}

/// Every check doctor runs, so `setup` can end with the same report rather
/// than a second, drifting copy of it.
fn runChecks(
    io: std.Io,
    arena: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    rep: *Report,
) !void {
    rep.section("config");
    if (!fileExists(io, "config.toml")) {
        rep.line(.fail, "config.toml", "missing; run `clanker setup`");
        // Even without config, surface whether tools were ever built so the
        // user knows which half of the problem to tackle first.
        if (dirExists(io, "zig-out/tools"))
            rep.line(.ok, "zig-out/tools/", "present (tools were previously built)")
        else
            rep.line(.warn, "zig-out/tools/", "absent; `zig build tools` has not been run");
        // skills/ and state/ are scaffolded by setup; their absence alongside a
        // missing config.toml means first-run initialization never completed.
        if (!dirExists(io, "skills"))
            rep.line(.warn, "skills/", "absent; run `clanker setup` to scaffold")
        else
            rep.line(.ok, "skills/", "");
        if (!dirExists(io, "state"))
            rep.line(.warn, "state/", "absent; run `clanker setup` to scaffold")
        else
            rep.line(.ok, "state/", "");
        return;
    }
    rep.line(.ok, "config.toml", "");
    if (fileExists(io, "config.local.toml"))
        rep.line(.ok, "config.local.toml", "")
    else
        rep.line(.warn, "config.local.toml", "absent; defaults from config.toml only");
    // TOML is canonical and the loader reads nothing else; a leftover
    // pre-migration file silently does nothing, which is worth saying. The
    // old primary `config.json` is the one most likely to hold settings a
    // person thinks are still in effect, so it gets a check too, not just
    // the local override.
    if (fileExists(io, "config.json"))
        rep.line(.warn, "config.json", "ignored; convert it to config.toml and delete it");
    if (fileExists(io, "config.local.json"))
        rep.line(.warn, "config.local.json", "ignored; convert to config.local.toml and delete it");

    const cfg = config.Config.load(io, arena, std.Io.Dir.cwd(), "config.toml", "config.local.toml") catch |err| {
        rep.line(.fail, "config parses", @errorName(err));
        return;
    };
    rep.line(.ok, "config parses", "");
    rep.default_provider = cfg.default_provider;

    // A default_provider naming nothing is refused at load, so reaching here
    // means it resolves; the useful thing left to say is which one it is, and
    // which of the two files won it.
    rep.line(.ok, "default_provider", if (cfg.default_provider_from) |from|
        try std.fmt.allocPrint(arena, "{s} (from {s})", .{ cfg.default_provider, from })
    else
        cfg.default_provider);

    rep.section("providers and keys");
    var it = cfg.providers.iterator();
    var usable: usize = 0;
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        const is_default = std.mem.eql(u8, p.name, cfg.default_provider);
        const label = if (is_default) try std.fmt.allocPrint(arena, "{s} (default)", .{p.name}) else p.name;
        // A base_url without a scheme produces an opaque runtime connection
        // failure; surface the typo at startup instead. An *empty* base_url is
        // not that typo: the two Vertex kinds build their endpoint from
        // `location`, so `base_url = ""` is the shipped way to say "use the
        // provider default", and `llm_registry.unconfiguredReason` exempts
        // exactly that pair. Without the same exemption doctor failed the
        // operator's own valid configuration for the default provider.
        switch (baseUrlVerdict(p)) {
            .ok => {},
            .default_url => rep.line(.ok, label, try std.fmt.allocPrint(
                arena,
                "base_url is empty; the {s} endpoint is built from location '{s}'",
                .{ p.name, p.location },
            )),
            .lacks_scheme => rep.line(
                if (is_default) .fail else .warn,
                label,
                try std.fmt.allocPrint(arena, "{s} lacks http(s):// scheme", .{p.base_url}),
            ),
            .empty => rep.line(if (is_default) .fail else .warn, label, "base_url is empty"),
        }
        if (p.api_key_env) |env_name| {
            const set = if (environ_map.get(env_name)) |v| v.len > 0 else false;
            const oauth_set = if (!set and p.oauth_plugin.len > 0)
                (try oauth_store.load(io, std.Io.Dir.cwd(), arena, cfg.agent.state_dir, p.oauth_plugin)) != null
            else
                false;
            if (set or oauth_set) usable += 1;
            // The value is never printed: doctor output gets pasted into
            // issues. Only whether the variable holds something.
            rep.line(
                if (set or oauth_set) .ok else if (is_default) .fail else .warn,
                label,
                if (set) env_name else if (oauth_set) "OAuth login" else try std.fmt.allocPrint(arena, "{s} is not set; OAuth is logged out", .{env_name}),
            );
        } else if (llm_registry.forKind(p.kind).auth.file_credential) {
            // The path is not printed: it is usually under a home directory
            // and its name tends to carry the cloud project.
            if (vertex_token.resolveCredentialsPath(arena, p.service_account_file, environ_map)) |path| {
                const present = fileExists(io, path);
                if (present) usable += 1;
                const kind_label: []const u8 = if (p.service_account_file.len > 0)
                    "service account file"
                else
                    "gcloud ADC";
                rep.line(
                    if (present) .ok else if (is_default) .fail else .warn,
                    label,
                    if (present)
                        try std.fmt.allocPrint(arena, "{s} present", .{kind_label})
                    else
                        try std.fmt.allocPrint(arena, "{s} missing", .{kind_label}),
                );
            } else {
                rep.line(
                    if (is_default) .fail else .warn,
                    label,
                    "no service_account_file or gcloud ADC",
                );
            }
        } else if (p.service_account_file.len > 0) {
            const present = fileExists(io, p.service_account_file);
            if (present) usable += 1;
            // The path itself is not printed: it is usually under a home
            // directory and its name tends to carry the cloud project. Whether
            // the file is there is the whole answer.
            rep.line(
                if (present) .ok else if (is_default) .fail else .warn,
                label,
                if (present) "service account file present" else "service account file missing",
            );
        } else {
            // A local runtime (ollama, vllm) needs no credential.
            usable += 1;
            rep.line(.ok, label, "no credential needed");
        }
    }
    if (cfg.providers.count() == 0) {
        rep.line(.fail, "providers declared", "none; add at least one provider to config.toml or config.local.toml");
    } else if (usable == 0) {
        rep.line(.fail, "any usable provider", "no provider has a credential");
    }

    rep.section("network exposure");
    try checkNetworkExposure(arena, environ_map, &cfg, rep);

    rep.section("directories");
    for (cfg.agent.tools_dir) |tools_dir| {
        const present = dirExists(io, tools_dir);
        rep.line(
            if (present) .ok else .fail,
            "tools_dir",
            if (present) tools_dir else try std.fmt.allocPrint(arena, "{s} missing; run `clanker setup`", .{tools_dir}),
        );
    }
    const broad_sandbox = std.mem.eql(u8, cfg.agent.sandbox_root, "/") or cfg.agent.sandbox_root.len == 0;
    inline for (.{
        .{ "skills_dir", cfg.agent.skills_dir },
        .{ "state_dir", cfg.agent.state_dir },
        .{ "sandbox_root", cfg.agent.sandbox_root },
    }) |pair| {
        const present = dirExists(io, pair[1]);
        // A sandbox root of "/" or "" grants every tool unrestricted filesystem
        // access; surface that as a warning rather than silently reporting OK.
        const broad_grant = std.mem.eql(u8, pair[0], "sandbox_root") and (std.mem.eql(u8, pair[1], "/") or pair[1].len == 0);
        if (broad_grant and cfg.agent.sandbox_follow_symlinks) {
            rep.line(.fail, "sandbox_root", "unrestricted filesystem access combined with symlink following makes every path on the system reachable");
        } else {
            rep.line(
                if (broad_grant) .warn else if (present) .ok else .fail,
                pair[0],
                if (broad_grant) "grants unrestricted filesystem access to every tool" else if (present) pair[1] else try std.fmt.allocPrint(arena, "{s} missing; run `clanker setup`", .{pair[1]}),
            );
        }
    }
    // sandbox_follow_symlinks lets a link inside a granted prefix reach its
    // target outside the sandbox; surface that at startup rather than letting it
    // silently weaken the boundary. Suppressed when already escalated to FAIL above.
    if (cfg.agent.sandbox_follow_symlinks and !broad_sandbox) {
        rep.line(.warn, "sandbox_follow_symlinks", "enabled: symlinks inside granted prefixes escape the sandbox");
    }
    rep.line(
        if (fileExists(io, cfg.agent.system_prompt_file)) .ok else .warn,
        "system prompt",
        cfg.agent.system_prompt_file,
    );
    if (dirExists(io, cfg.agent.skills_dir) and !dirHasEntries(io, cfg.agent.skills_dir)) {
        rep.line(.warn, "skills", try std.fmt.allocPrint(arena, "{s} is empty; no skill files found", .{cfg.agent.skills_dir}));
    }

    // Durability of everything under `state/`: whether the backup timer's
    // snapshots are appearing and whether a second failure domain exists.
    rep.section("state backups");
    try checkStateBackups(
        io,
        arena,
        std.Io.Dir.cwd(),
        serviceOffsiteDest(io, arena, environ_map),
        @intCast(@divTrunc(log.unixMilliseconds(), std.time.ms_per_s)),
        rep,
    );
    // A shell export and the service file naming different destinations is
    // the shape that reads healthy here and is not: the timer writes the one
    // in the file, the operator believes the other is being written.
    if (backupEnvFileValue(io, arena, environ_map, "CLANKER_BACKUP_OFFSITE_DEST")) |from_file| {
        const from_shell = environ_map.get("CLANKER_BACKUP_OFFSITE_DEST") orelse "";
        if (!std.mem.eql(u8, from_file, from_shell)) {
            rep.line(.warn, "offsite mirror", try std.fmt.allocPrint(
                arena,
                "this shell's CLANKER_BACKUP_OFFSITE_DEST is '{s}' but the backup service is configured for '{s}'; the timer uses the service value",
                .{ from_shell, from_file },
            ));
        }
    }

    // Only inside a linked worktree, where these names are supposed to be
    // symlinks back to the main checkout. An ordinary checkout has no main
    // checkout and no section.
    if (worktreeMainCheckout(io, arena, std.Io.Dir.cwd())) |main_checkout| {
        rep.section("worktree links");
        rep.line(.ok, "main checkout", main_checkout);
        try checkWorktreeLinks(io, arena, std.Io.Dir.cwd(), main_checkout, rep);
    }

    rep.section("tools");
    const reg = registry.Registry.load(io, arena, std.Io.Dir.cwd(), cfg.agent.tools_dir) catch |err| {
        rep.line(.fail, "tool manifests", @errorName(err));
        return;
    };
    var missing: usize = 0;
    var first_missing: []const u8 = "";
    var abs_count: usize = 0;
    var first_abs: []const u8 = "";
    var tools_it = reg.tools.iterator();
    while (tools_it.next()) |entry| {
        if (!fileExists(io, entry.value_ptr.wasm)) {
            missing += 1;
            if (first_missing.len == 0) first_missing = entry.value_ptr.wasm;
        }
        if (std.mem.startsWith(u8, entry.value_ptr.wasm, "/")) {
            abs_count += 1;
            if (first_abs.len == 0) first_abs = entry.value_ptr.wasm;
        }
    }
    const tool_count = reg.tools.count();
    rep.line(
        if (tool_count > 0) .ok else .fail,
        "manifests",
        try std.fmt.allocPrint(arena, "{d} registered", .{tool_count}),
    );
    if (missing == 0) {
        rep.line(.ok, "compiled modules", "every tool has its .wasm");
    } else {
        // The single most common broken state in this project: `zig build`
        // does not compile the guest modules, so a fresh checkout has
        // manifests pointing at files that were never built.
        rep.line(.fail, "compiled modules", try std.fmt.allocPrint(
            arena,
            "{d} missing (e.g. {s}); run `zig build tools`",
            .{ missing, first_missing },
        ));
    }
    if (abs_count > 0) {
        rep.line(.warn, "absolute wasm paths", try std.fmt.allocPrint(
            arena,
            "{d} manifest{s} point outside the project tree (e.g. {s}); another local user could swap the binary",
            .{ abs_count, if (abs_count == 1) "" else "s", first_abs },
        ));
    }

    // A zero-length array means no command can ever execute; an empty-string
    // entry within a non-empty array wildcard-matches every command. Both
    // weaken the exec permission boundary and are surfaced distinctly.
    inline for (.{
        .{ "exec_pattern_allow", cfg.agent.exec_pattern_allow },
        .{ "repl_exec_allow", cfg.agent.repl_exec_allow },
    }) |pair| {
        if (pair[1].len == 0) {
            rep.line(.fail, pair[0], "zero-length array: no command can ever execute");
        } else {
            var wildcard_count: usize = 0;
            for (pair[1]) |p| {
                if (p.len == 0 or std.mem.eql(u8, p, "*")) wildcard_count += 1;
            }
            if (wildcard_count > 0) {
                rep.line(.warn, pair[0], try std.fmt.allocPrint(arena, "{d} entr{s} wildcard-match every command", .{ wildcard_count, if (wildcard_count == 1) "y" else "ies" }));
            }
        }
    }
}

/// True when at least one check failed. The caller owns the exit so JSON
/// mode can put the error envelope after the tally.
pub fn cmdDoctor(init: std.process.Init, json_mode: bool) !bool {
    const io = init.io;
    const arena = init.arena.allocator();

    var out = std.Io.File.stdout().writer(io, &.{});
    var rep = Report{ .w = &out.interface, .json = json_mode, .arena = arena };
    if (!json_mode) {
        rep.w.print("clanker doctor {s} ({s}/{s}) optimize={s}\n", .{ build_options.version, plat_os, plat_arch, build_mode.name }) catch {};
    }

    try runChecks(io, arena, init.environ_map, &rep);
    if (json_mode) writeDoctorJson(io, &rep);
    out.interface.flush() catch {};

    // The tally, the advice and the diagnostic line are status, not report:
    // they are the same whatever stdout is attached to, and `clanker doctor >
    // report.txt` is how a CI step keeps the evidence. They go to stderr, so
    // a redirected stdout holds the check list alone and `clanker doctor |
    // tail -n +2` no longer swallows the verdict. The exit code was always
    // the real contract; this makes the stream match it.
    var err = std.Io.File.stderr().writer(io, &.{});
    const ew = &err.interface;
    ew.print("\n{d} failing, {d} warning\n", .{ rep.failures, rep.warnings }) catch {};
    if (rep.failures > 0) {
        ew.writeAll("Fix the failures above, then run `clanker providers check` for connectivity.\n") catch {};
    } else if (rep.warnings > 0) {
        ew.writeAll("Warnings are fine if those providers are not needed. Run `clanker providers check` for connectivity.\n") catch {};
    } else {
        ew.writeAll("Everything looks good. Run `clanker providers check` for connectivity.\n") catch {};
    }
    // Compact diagnostic line designed for copy-paste into bug reports and
    // support threads: version, platform, and outcome in one string.
    ew.print(
        "diagnostic: clanker/{s} {s}/{s} optimize={s} provider={s} failures={d} warnings={d}\n",
        .{ build_options.version, plat_os, plat_arch, build_mode.name, rep.default_provider, rep.failures, rep.warnings },
    ) catch {};
    ew.flush() catch {};
    return rep.failures > 0;
}

/// Provider name to the env var it reads, for the "what could I use" hint.
/// Only providers clanker ships in config.toml need an entry; anything else
/// is reported by name from the config itself.
fn wouldWork(io: std.Io, environ_map: *std.process.Environ.Map, cfg: *const config.Config, arena: std.mem.Allocator) !?[]const u8 {
    var it = cfg.providers.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (p.api_key_env) |env_name| {
            if (environ_map.get(env_name)) |v| {
                if (v.len > 0) return try arena.dupe(u8, p.name);
            }
            if (p.oauth_plugin.len > 0 and (try oauth_store.load(io, std.Io.Dir.cwd(), arena, cfg.agent.state_dir, p.oauth_plugin)) != null)
                return try arena.dupe(u8, p.name);
        } else if (llm_registry.forKind(p.kind).auth.file_credential) {
            if (vertex_token.resolveCredentialsPath(arena, p.service_account_file, environ_map)) |path| {
                if (fileExists(io, path)) return try arena.dupe(u8, p.name);
            }
        } else if (p.service_account_file.len > 0) {
            if (fileExists(io, p.service_account_file)) return try arena.dupe(u8, p.name);
        } else {
            // Local runtime: no credential needed.
            return try arena.dupe(u8, p.name);
        }
    }
    return null;
}

pub fn cmdSetup(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const dir = std.Io.Dir.cwd();

    var out = std.Io.File.stdout().writer(io, &.{});
    const w = &out.interface;
    w.writeAll("clanker setup\n\n") catch {};

    // Scaffolding is what `init` does; setup does it too rather than telling
    // the user to run a second command first.
    // cli.zig scaffolds before calling this, so a missing file here means the
    // write itself failed rather than that it was never attempted.
    if (!fileExists(io, "config.local.toml")) {
        w.writeAll("  config.local.toml could not be written. Check the directory is writable.\n") catch {};
        out.interface.flush() catch {};
        std.process.exit(1);
    }
    ensure_dir.ensureDir(dir, io, "state") catch |err| {
        log.log(.warn, "setup: mkdir 'state' failed: {s}", .{@errorName(err)});
        w.print("  state/ could not be created: {s}. Check the directory is writable.\n", .{@errorName(err)}) catch {};
    };

    const cfg = config.Config.load(io, arena, dir, "config.toml", "config.local.toml") catch |err| {
        w.print("  config does not load: {s}\n", .{@errorName(err)}) catch {};
        out.interface.flush() catch {};
        std.process.exit(1);
    };

    const active = cfg.default_provider;
    const active_ok = blk: {
        const p = cfg.provider(active) catch break :blk false;
        if (p.api_key_env) |env_name| {
            if (init.environ_map.get(env_name)) |v| if (v.len > 0) break :blk true;
            if (p.oauth_plugin.len > 0 and (try oauth_store.load(io, dir, arena, cfg.agent.state_dir, p.oauth_plugin)) != null) break :blk true;
            break :blk false;
        }
        if (llm_registry.forKind(p.kind).auth.file_credential) {
            const path = vertex_token.resolveCredentialsPath(arena, p.service_account_file, init.environ_map) orelse break :blk false;
            break :blk fileExists(io, path);
        }
        break :blk true;
    };

    if (active_ok) {
        w.print("  Default provider '{s}' has what it needs.\n", .{active}) catch {};
    } else {
        w.print("  Default provider '{s}' has no credential in this environment.\n", .{active}) catch {};
        if (try wouldWork(io, init.environ_map, &cfg, arena)) |other| {
            w.print("  '{s}' does. Set default_provider = \"{s}\" in config.local.toml to use it.\n", .{ other, other }) catch {};
        } else {
            const p = cfg.provider(active) catch null;
            if (p) |prov| {
                if (prov.api_key_env) |env_name| {
                    if (prov.oauth_plugin.len > 0)
                        w.print("  Export {s}, run `clanker auth login {s}`, or point default_provider at a local runtime.\n", .{ env_name, prov.oauth_plugin }) catch {}
                    else
                        w.print("  Export {s}, or point default_provider at a local runtime.\n", .{env_name}) catch {};
                }
            }
        }
    }

    var rep = Report{ .w = w };
    try runChecks(io, arena, init.environ_map, &rep);
    w.print("\n{d} failing, {d} warning\n", .{ rep.failures, rep.warnings }) catch {};
    if (rep.failures == 0) {
        w.writeAll("\nReady. Try: clanker \"summarise this repo\"\n") catch {};
    }
    out.interface.flush() catch {};
    if (rep.failures > 0) std.process.exit(1);
}

test "doctor reads the effective bind host, so CLANKER_HOST can widen the exposure it reports" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = config.Config{ .default_provider = "p" };
    try cfg.providers.put(gpa, "p", .{ .name = "p", .base_url = "https://p.test" });
    defer cfg.providers.deinit(gpa);
    // The proxy is mounted and no token is configured, so the only thing
    // between a LAN client and the provider keys is the bind host.
    cfg.serve.proxy = true;
    cfg.serve.proxy_token_env = null;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    // The layer that wins over the file: `resolveListen` binds this, so this
    // is the host the server is reachable on. The file leaves `host` unset,
    // which read as loopback and made every line below `.ok`.
    try env.put("CLANKER_HOST", "0.0.0.0");

    var buf: [2048]u8 = undefined;
    var wout: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &wout };
    try checkNetworkExposure(arena, &env, &cfg, &rep);
    const text = buf[0..wout.end];

    try std.testing.expect(std.mem.indexOf(u8, text, "0.0.0.0") != null);
    // Both lines, not one: the bind is off-loopback and the proxy mounted on
    // it has no token. Each is a separate fact the operator has to act on.
    try std.testing.expectEqual(@as(usize, 2), rep.warnings);
    // The detail wraps at the help column, so the phrase may straddle a
    // break; collapse the wraps before matching it as the check composed it.
    const collapsed = std.mem.replaceOwned(u8, arena, text, "\n         ", " ") catch text;
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "spends the configured keys") != null);
}

test "a report counts what it prints" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    rep.line(.ok, "fine", "");
    rep.line(.warn, "iffy", "detail");
    rep.line(.fail, "broken", "why");
    rep.line(.fail, "also broken", "");
    try std.testing.expectEqual(@as(usize, 2), rep.failures);
    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    // The detail is printed when there is one, and the label alone otherwise.
    const text = buf[0..w.end];
    try std.testing.expect(std.mem.find(u8, text, "iffy") != null);
    try std.testing.expect(std.mem.find(u8, text, "detail") != null);
    try std.testing.expect(std.mem.find(u8, text, "FAIL") != null);
}

test "doctor wraps a long detail inside the help column, words whole" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    // Longer than the 80-column help width once the label column is counted:
    // a piped reading must stay inside it, with each word intact.
    rep.line(.warn, "state", "a real directory in the checkout, not a link into an external storage root; scripts/backup-state.sh refuses to back this up");
    const text = buf[0..w.end];
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        try std.testing.expect(ln.len <= records_common.help_columns);
    }
    // The path survives whole on its own line: splitting it would make it
    // no longer copy-pasteable, which is worse than one long line.
    try std.testing.expect(std.mem.find(u8, text, "scripts/backup-state.sh") != null);
}

// The short-circuit in `Report.line` must use the columns the line actually
// occupies: "  [warn] " (9) + the 26-wide label field + 1 space = 36, and
// the continuation hangs at that label column. Counting 35 placed the
// wrap's columns one left of the printed line, so a 45-byte detail the
// short-circuit took for an exact fit printed at 81 columns, and every
// wrapped continuation started a column left of where the check believed
// it did -- breaking phrases the checks compose across a wrap ("5 min old",
// "spends the configured keys", "refuses to back this up") mid-phrase.
test "doctor keeps every printed line inside the help column" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    // 45 bytes: with the columns counted one short, 35 + 45 took the
    // unwrapped branch and printed a line of 36 + 45 = 81 columns.
    rep.line(.ok, "snapshots", "2 present, newest 20270116T021000Z (5 min old)");
    const text = buf[0..w.end];
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        try std.testing.expect(ln.len <= records_common.help_columns);
    }
    // The words survive whole across the break: collapsing the wraps
    // (the break plus the continuation indent) recovers the detail.
    const collapsed = std.mem.replaceOwned(u8, std.testing.allocator, text, "\n         ", " ") catch text;
    defer if (collapsed.ptr != text.ptr) std.testing.allocator.free(collapsed);
    try std.testing.expect(std.mem.find(u8, collapsed, "(5 min old)") != null);
}

// The shape `linkSharedState` produces, with one entry already detached: a
// worktree whose `state/history` link survived (nothing renames over a
// directory) beside a `state/improvements.jsonl` that a whole-file rewrite
// replaced with a private copy. That is the exact pair the ledger bug found
// in ten worktrees, and it is what this check exists to name.
test "doctor fails a worktree whose linked state entry is a private copy" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "checkout/state/history");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/state/improvements.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/config.local.toml", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/.env", .data = "" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const main_checkout = try std.fmt.allocPrint(arena, "{s}/checkout", .{root});

    try tmp.dir.createDirPath(io, "wt/state");
    try tmp.dir.symLink(
        io,
        try std.fmt.allocPrint(arena, "{s}/state/history", .{main_checkout}),
        "wt/state/history",
        .{ .is_directory = true },
    );
    try tmp.dir.symLink(
        io,
        try std.fmt.allocPrint(arena, "{s}/config.local.toml", .{main_checkout}),
        "wt/config.local.toml",
        .{},
    );
    // The defect: a real file where the link was.
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/state/improvements.jsonl", .data = "{}\n{}\n" });

    var wt = try tmp.dir.openDir(io, "wt", .{});
    defer wt.close(io);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkWorktreeLinks(io, arena, wt, main_checkout, &rep);
    const text = buf[0..w.end];

    // The detached ledger is a failure, and the diagnostic names both the path
    // and the file it should be pointing at.
    try std.testing.expectEqual(@as(usize, 1), rep.failures);
    try std.testing.expectEqual(@as(usize, 0), rep.warnings);
    const expected_target = try std.fmt.allocPrint(arena, "{s}/state/improvements.jsonl", .{main_checkout});
    try std.testing.expect(std.mem.find(u8, text, expected_target) != null);
    try std.testing.expect(std.mem.find(u8, text, "FAIL") != null);
    // The surviving link is reported as fine, with what it points at.
    try std.testing.expect(std.mem.find(u8, text, "state/history") != null);
    // `.env` is in the main checkout but was never given to this worktree.
    // Absent is not detached, so it must produce no line at all.
    try std.testing.expect(std.mem.find(u8, text, ".env") == null);
}

test "doctor passes a worktree whose links are intact" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "checkout/state");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/state/improvements.jsonl", .data = "{}\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const main_checkout = try std.fmt.allocPrint(arena, "{s}/checkout", .{root});

    try tmp.dir.createDirPath(io, "wt/state");
    try tmp.dir.symLink(
        io,
        try std.fmt.allocPrint(arena, "{s}/state/improvements.jsonl", .{main_checkout}),
        "wt/state/improvements.jsonl",
        .{},
    );

    var wt = try tmp.dir.openDir(io, "wt", .{});
    defer wt.close(io);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkWorktreeLinks(io, arena, wt, main_checkout, &rep);
    try std.testing.expectEqual(@as(usize, 0), rep.failures);
    try std.testing.expectEqual(@as(usize, 0), rep.warnings);
    try std.testing.expect(std.mem.find(u8, buf[0..w.end], "links to") != null);
}

// An ordinary checkout has no main checkout to link back to: `.git` is a
// directory, so the read fails and doctor prints nothing about links.
test "a checkout that is not a linked worktree has no main checkout" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try std.testing.expect(worktreeMainCheckout(io, arena_state.allocator(), tmp.dir) == null);
}

// Anchors are well-known instants, not round-trips of each other, so a bug
// in either direction cannot hide behind the other.
test "snapshot stamps convert to and from unix seconds" {
    try std.testing.expectEqual(@as(i64, 0), snapshotEpoch("19700101T000000Z").?);
    try std.testing.expectEqual(@as(i64, 1_000_000_000), snapshotEpoch("20010909T014640Z").?);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), snapshotEpoch("20231114T221320Z").?);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("19700101T000000Z", writeStamp(&buf, 0));
    try std.testing.expectEqualStrings("20010909T014640Z", writeStamp(&buf, 1_000_000_000));
    try std.testing.expectEqualStrings("20231114T221320Z", writeStamp(&buf, 1_700_000_000));
    // A leap day round-trips rather than landing on 1 March.
    const leap = snapshotEpoch("20240229T000000Z").?;
    try std.testing.expectEqualStrings("20240229T000000Z", writeStamp(&buf, leap));
}

test "snapshot stamps reject impossible dates and foreign names" {
    try std.testing.expect(snapshotEpoch("20261301T000000Z") == null); // month 13
    try std.testing.expect(snapshotEpoch("20260100T000000Z") == null); // day 0
    try std.testing.expect(snapshotEpoch("20260101T250000Z") == null); // hour 25
    try std.testing.expect(snapshotEpoch("latest") == null);
    try std.testing.expect(snapshotEpoch(".20260101T000000Z.incomplete") == null);
    try std.testing.expect(!isSnapshotName("latest"));
    // A staging dir's first byte hides it behind the dot convention; the
    // shape check must not mistake its tail for a timestamp.
    try std.testing.expect(!isSnapshotName(".not-a-snapshot"));
    try std.testing.expect(isSnapshotName("20260826T095913Z"));
    // Civil overflow, not just field range: these used to convert into a
    // later real day (1 March, 1 May) and win the newest-name scan.
    try std.testing.expect(snapshotEpoch("20250229T000000Z") == null); // 2025 is not a leap year
    try std.testing.expect(snapshotEpoch("21000229T000000Z") == null); // 2100 is not (century rule)
    try std.testing.expect(snapshotEpoch("20250431T000000Z") == null); // April has 30 days
    try std.testing.expect(snapshotEpoch("20260231T000000Z") == null); // February has 28
    try std.testing.expect(!isSnapshotName("20250229T000000Z"));
    // Real leap days still count, including the 400-year exception.
    try std.testing.expect(snapshotEpoch("20240229T000000Z") != null);
    try std.testing.expect(snapshotEpoch("20000229T120000Z") != null);
    try std.testing.expect(isSnapshotName("20240229T000000Z"));
}

// The layout scripts/backup-state.sh maintains: `state` links into an
// external storage root whose parent holds timestamped snapshots plus the
// `latest` pointer, and doctor must read the schedule from the names alone.
const backup_layout_now: i64 = 1_800_000_000;

fn setupBackupLayout(
    io: std.Io,
    arena: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
) !std.Io.Dir {
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    try tmp.dir.createDirPath(io, "store/state/sessions");
    try tmp.dir.createDirPath(io, "checkout");
    try tmp.dir.symLink(
        io,
        try std.fmt.allocPrint(arena, "{s}/store/state", .{root}),
        "checkout/state",
        .{ .is_directory = true },
    );
    return try tmp.dir.openDir(io, "checkout", .{});
}

test "doctor reports a current schedule and the missing second failure domain" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    try tmp.dir.createDirPath(io, "store/backups/20260101T000000Z");
    var stamp_buf: [16]u8 = undefined;
    const newest = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 5 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{newest}));
    try tmp.dir.symLink(io, newest, "store/backups/latest", .{ .is_directory = true });

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, "", backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 0), rep.failures);
    // Exactly one warning: the unset offsite mirror, which is a real gap
    // even when the local schedule is healthy.
    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, "2 present") != null);
    try std.testing.expect(std.mem.find(u8, text, newest) != null);
    // "(5 min old)" wraps after "min" at the help column; collapse the
    // break before matching the phrase as composed.
    const collapsed = std.mem.replaceOwned(u8, arena, text, "\n         ", " ") catch text;
    try std.testing.expect(std.mem.find(u8, collapsed, "min old") != null);
    try std.testing.expect(std.mem.find(u8, text, "CLANKER_BACKUP_OFFSITE_DEST") != null);
}

test "doctor flags a missed backup schedule" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var stamp_buf: [16]u8 = undefined;
    const stale = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 3 * 60 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{stale}));

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, "", backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 0), rep.failures);
    try std.testing.expectEqual(@as(usize, 2), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, stale) != null);
    try std.testing.expect(std.mem.find(u8, text, "schedule is being missed") != null);
}

test "doctor points at the installer when no snapshot was ever taken" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, "", backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, "install-state-backup.sh") != null);
}

test "doctor names the checkout-confined state the backup script refuses" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "checkout/state");
    var ck = try tmp.dir.openDir(io, "checkout", .{});
    defer ck.close(io);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, "/mnt/offsite/backups", backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    // The detail wraps at the help column before "this up"; collapse the
    // break before matching the phrase as composed.
    const collapsed = std.mem.replaceOwned(u8, arena, text, "\n         ", " ") catch text;
    try std.testing.expect(std.mem.find(u8, collapsed, "refuses to back this up") != null);
}

test "doctor flags a mirror that stopped following the store" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    var stamp_buf: [16]u8 = undefined;
    const newest = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 5 * 60));
    const older = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 3 * 60 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{newest}));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "mirror/{s}", .{older}));
    const mirror = try std.fmt.allocPrint(arena, "{s}/mirror", .{root});

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, mirror, backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, "stopped following the store") != null);
    try std.testing.expect(std.mem.find(u8, text, older) != null);
}

test "doctor flags a mirror holding no snapshot" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    var stamp_buf: [16]u8 = undefined;
    const newest = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 5 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{newest}));
    try tmp.dir.createDirPath(io, "mirror");

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, try std.fmt.allocPrint(arena, "{s}/mirror", .{root}), backup_layout_now, &rep);
    const text = buf[0..w.end];

    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, "empty or stale") != null);
}

test "doctor calls a caught-up mirror a second copy" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    var stamp_buf: [16]u8 = undefined;
    const newest = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 5 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{newest}));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "mirror/{s}", .{newest}));

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, try std.fmt.allocPrint(arena, "{s}/mirror", .{root}), backup_layout_now, &rep);

    try std.testing.expectEqual(@as(usize, 0), rep.warnings);
}

test "doctor says a remote mirror cannot be read from here" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ck = try setupBackupLayout(io, arena, &tmp);
    defer ck.close(io);

    var stamp_buf: [16]u8 = undefined;
    const newest = try arena.dupe(u8, writeStamp(&stamp_buf, backup_layout_now - 5 * 60));
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "store/backups/{s}", .{newest}));

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var rep = Report{ .w = &w };
    try checkStateBackups(io, arena, ck, "backup@nas:/vol/clanker-backups", backup_layout_now, &rep);
    const text = buf[0..w.end];

    // Exactly one warning: the remote mirror is configured but unread here,
    // so it is not a pass this check earned.
    try std.testing.expectEqual(@as(usize, 1), rep.warnings);
    try std.testing.expect(std.mem.find(u8, text, "is remote") != null);
}

test "backup service env file wins over a shell export" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The shape the installer writes: every setting ships commented, so a
    // commented key must read as unset rather than as an empty destination
    // (which backup-state.sh treats as a configured mirror of nothing).
    const text =
        \\# Configuration for clanker-state-backup.service.
        \\#CLANKER_BACKUP_OFFSITE_DEST=
        \\#CLANKER_BACKUP_RETENTION_DAYS=30
        \\
    ;
    try std.testing.expect(envFileLookup(arena, text, "CLANKER_BACKUP_OFFSITE_DEST") == null);
    try std.testing.expect(envFileLookup(arena, text, "CLANKER_BACKUP_RETENTION_DAYS") == null);

    const with_value =
        \\
        \\CLANKER_BACKUP_OFFSITE_DEST=/mnt/second-disk/clanker-backups
        \\CLANKER_BACKUP_RETENTION_DAYS=7
    ;
    try std.testing.expectEqualStrings(
        "/mnt/second-disk/clanker-backups",
        envFileLookup(arena, with_value, "CLANKER_BACKUP_OFFSITE_DEST").?,
    );
    try std.testing.expectEqualStrings("7", envFileLookup(arena, with_value, "CLANKER_BACKUP_RETENTION_DAYS").?);

    // systemd accepts a quoted value; a destination with spaces in it must
    // survive the parse rather than be cut at the first space.
    const quoted = "CLANKER_BACKUP_OFFSITE_DEST=\"/mnt/backup disk/clanker\"\n";
    try std.testing.expectEqualStrings("/mnt/backup disk/clanker", envFileLookup(arena, quoted, "CLANKER_BACKUP_OFFSITE_DEST").?);

    // A key that is present but empty is still an unset mirror, and an
    // unterminated quote is a line systemd would reject: neither may be
    // reported as a destination.
    try std.testing.expect(envFileLookup(arena, "CLANKER_BACKUP_OFFSITE_DEST=\n", "CLANKER_BACKUP_OFFSITE_DEST") == null);
    try std.testing.expectEqualStrings("\"/unterminated", envFileLookup(arena, "CLANKER_BACKUP_OFFSITE_DEST=\"/unterminated\n", "CLANKER_BACKUP_OFFSITE_DEST").?);
}

test "the backup env file is the one the units read, not the XDG one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/op");
    try std.testing.expectEqualStrings(
        "/home/op/.config/clanker/backup.env",
        backupEnvPath(arena, &env).?,
    );

    // A unit expands no variable in EnvironmentFile=, so both units name
    // %h/.config/clanker/backup.env literally. Reading the XDG path here is
    // what let doctor report an off-site mirror as configured while the
    // scheduled run never wrote one.
    try env.put("XDG_CONFIG_HOME", "/home/op/.custom-config");
    try std.testing.expectEqualStrings(
        "/home/op/.config/clanker/backup.env",
        backupEnvPath(arena, &env).?,
    );

    // No HOME means no path, rather than a file rooted at "/".
    var bare = std.process.Environ.Map.init(std.testing.allocator);
    defer bare.deinit();
    try std.testing.expect(backupEnvPath(arena, &bare) == null);
}

test "doctor reads an empty Vertex base_url as the provider default, not a typo" {
    // Both Vertex kinds build their endpoint from `location`, so an empty
    // `base_url` is the shipped way to say "use the provider default" -- and
    // the shipped config.toml carries exactly that on both entries.
    // `unconfiguredReason` exempts it too, so failing it here reported a valid
    // configuration as broken and took the whole doctor exit code with it.
    for ([_]config.ProviderKind{ .vertex, .vertex_anthropic }) |kind| {
        var p = config.Provider{ .name = "probe", .kind = kind, .base_url = "" };
        try std.testing.expectEqual(BaseUrlVerdict.default_url, baseUrlVerdict(&p));

        // A real Vertex endpoint is still what an explicit URL must look like.
        p.base_url = "https://us-central1-aiplatform.googleapis.com";
        try std.testing.expectEqual(BaseUrlVerdict.ok, baseUrlVerdict(&p));

        // And a scheme-less one is the typo the check exists for, on either kind.
        p.base_url = "us-central1-aiplatform.googleapis.com";
        try std.testing.expectEqual(BaseUrlVerdict.lacks_scheme, baseUrlVerdict(&p));
    }

    // A provider whose default lives in the registry still has an entry that
    // is expected to carry its URL, so an empty one is reported, not ok.
    var other = config.Provider{ .name = "probe", .kind = .openai_compat, .base_url = "" };
    try std.testing.expectEqual(BaseUrlVerdict.empty, baseUrlVerdict(&other));

    other.base_url = "http://127.0.0.1:8080/v1";
    try std.testing.expectEqual(BaseUrlVerdict.ok, baseUrlVerdict(&other));
}
