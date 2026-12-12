//! Session-scoped subprocess registry. Kernel (PRD 0016) and DAP (PRD 0017)
//! share this: register by `<session-id>/<kind>`, SIGTERM the group on
//! session end. Callers own spawn; the registry stores the live Child (pipes
//! included) so later tool calls can talk to the same process.

const std = @import("std");
const session = @import("session.zig");
const spin_mutex = @import("../util/spin_mutex.zig");

pub fn childCwd(dir: std.Io.Dir) std.process.Child.Cwd {
    // Darwin's spawn file actions require a real descriptor for .dir.
    return if (dir.handle == std.Io.Dir.cwd().handle) .inherit else .{ .dir = dir };
}

/// Bounds each pipe read; the leftover assembly below handles arbitrary
/// line lengths up to `max_leftover_bytes`, so this only caps how much is
/// read per syscall.
const stdout_chunk_bytes: usize = 4096;

/// Hard cap on bytes buffered in a handle's `leftover` while waiting for a
/// newline. The line readers (`readStdoutLine`, kernel and ACP) have no
/// other bound: a child that never emits `\n` — a kernel spewing a giant
/// repr, a vendor CLI streaming one endless JSON line — grows this `gpa`
/// list without limit, one 4 KiB chunk per read, until the host OOMs.
/// 16 MiB matches DAP's `max_frame_bytes` (`src/debug/dap.zig`); the kernel
/// supervisor's reply fields are capped at 1 MiB each (`_drain_max` there),
/// so equality with the DAP cap refuses only lines that could never be
/// consumed. A legitimate kernel response or ACP message that outgrows it
/// is reported as `error.LineTooLong` and the caller terminates the child,
/// instead of trading the whole heap for it. DAP never appends here
/// (`readStdout` bypasses the leftover only when it is empty, and drains
/// it otherwise), so this does not narrow DAP frames.
pub const max_leftover_bytes: usize = 16 << 20;

pub const Handle = struct {
    session_id: []const u8,
    kind: []const u8,
    pid: std.posix.pid_t,
    child: ?std.process.Child = null,
    leftover: std.ArrayList(u8) = .empty,
};

pub const Registry = struct {
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(Handle) = .empty,
    gpa: std.mem.Allocator,
    io: std.Io,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Registry {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Registry) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.items.items.len > 0) {
            self.killAtLocked(0);
        }
        self.items.deinit(self.gpa);
    }

    pub fn key(session_id: []const u8, kind: []const u8, buf: []u8) ![]const u8 {
        return std.mem.print(buf, "{s}/{s}", .{ session_id, kind });
    }

    /// Replaces any existing handle for the same session+kind. PID-only:
    /// tests and callers that do not need pipes. Prefer `adopt` when the
    /// process must stay open across tool calls.
    pub fn register(self: *Registry, session_id: []const u8, kind: []const u8, pid: std.posix.pid_t) !void {
        if (!session.validSessionId(session_id)) return error.InvalidSessionId;
        if (kind.len == 0) return error.EmptyKind;
        const sid = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid);
        const kind_owned = try self.gpa.dupe(u8, kind);
        errdefer self.gpa.free(kind_owned);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.removeMatchingLocked(session_id, kind);
        try self.items.append(self.gpa, .{
            .session_id = sid,
            .kind = kind_owned,
            .pid = pid,
        });
    }

    /// Takes ownership of a spawned Child (stdio pipes stay open). Replaces
    /// any existing handle for the same session+kind and SIGTERMs it.
    pub fn adopt(self: *Registry, session_id: []const u8, kind: []const u8, child: std.process.Child) !std.posix.pid_t {
        if (!session.validSessionId(session_id)) return error.InvalidSessionId;
        if (kind.len == 0) return error.EmptyKind;
        const pid = child.id orelse return error.DeadChild;
        const sid = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid);
        const kind_owned = try self.gpa.dupe(u8, kind);
        errdefer self.gpa.free(kind_owned);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.removeMatchingLocked(session_id, kind);
        try self.items.append(self.gpa, .{
            .session_id = sid,
            .kind = kind_owned,
            .pid = pid,
            .child = child,
        });
        return pid;
    }

    pub fn get(self: *Registry, session_id: []const u8, kind: []const u8) ?std.posix.pid_t {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.findLocked(session_id, kind)) |h| return h.pid;
        return null;
    }

    pub fn writeStdin(self: *Registry, session_id: []const u8, kind: []const u8, bytes: []const u8) !void {
        const f = self.stdinFile(session_id, kind) orelse return error.NoStdin;
        try f.writeStreamingAll(self.io, bytes);
    }

    /// Reads one newline-terminated line from the child's stdout. The newline
    /// is not included. Blocks until a line arrives or the pipe closes.
    pub fn readStdoutLine(self: *Registry, arena: std.mem.Allocator, session_id: []const u8, kind: []const u8) ![]u8 {
        while (true) {
            if (try self.takeLine(arena, session_id, kind)) |line| return line;
            var tmp: [stdout_chunk_bytes]u8 = undefined;
            const n = try self.readStdoutInto(session_id, kind, &tmp);
            if (n == 0) return error.KernelExited;
            try self.appendLeftover(session_id, kind, tmp[0..n]);
        }
    }

    /// Reads up to `max` bytes from leftover or the pipe. Blocks until at
    /// least one byte or EOF. Used by DAP framing, which is not line-oriented.
    pub fn readStdout(self: *Registry, arena: std.mem.Allocator, session_id: []const u8, kind: []const u8, max: usize) ![]u8 {
        if (try self.takeLeftover(arena, session_id, kind, max)) |got| return got;
        var tmp: [stdout_chunk_bytes]u8 = undefined;
        const n = try self.readStdoutInto(session_id, kind, tmp[0..@min(max, tmp.len)]);
        if (n == 0) return error.KernelExited;
        return arena.dupe(u8, tmp[0..n]);
    }

    fn stdinFile(self: *Registry, session_id: []const u8, kind: []const u8) ?std.Io.File {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const h = self.findLocked(session_id, kind) orelse return null;
        const child = if (h.child) |*c| c else return null;
        return child.stdin;
    }

    fn stdoutFile(self: *Registry, session_id: []const u8, kind: []const u8) ?std.Io.File {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const h = self.findLocked(session_id, kind) orelse return null;
        const child = if (h.child) |*c| c else return null;
        return child.stdout;
    }

    fn readStdoutInto(self: *Registry, session_id: []const u8, kind: []const u8, dest: []u8) !usize {
        const f = self.stdoutFile(session_id, kind) orelse return error.NoStdout;
        return f.readStreaming(self.io, &.{dest}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
    }

    fn takeLine(self: *Registry, arena: std.mem.Allocator, session_id: []const u8, kind: []const u8) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const h = self.findLocked(session_id, kind) orelse return null;
        const line_bytes = std.mem.sliceTo(h.leftover.items, '\n');
        if (line_bytes.len == h.leftover.items.len) return null;
        const line = try arena.dupe(u8, std.mem.trimEnd(u8, line_bytes, "\r"));
        const rest = h.leftover.items[line_bytes.len + 1 ..];
        std.mem.copyForwards(u8, h.leftover.items, rest);
        h.leftover.shrinkRetainingCapacity(rest.len);
        return line;
    }

    fn takeLeftover(self: *Registry, arena: std.mem.Allocator, session_id: []const u8, kind: []const u8, max: usize) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const h = self.findLocked(session_id, kind) orelse return null;
        if (h.leftover.items.len == 0) return null;
        const n = @min(h.leftover.items.len, max);
        const out = try arena.dupe(u8, h.leftover.items[0..n]);
        const rest = h.leftover.items[n..];
        std.mem.copyForwards(u8, h.leftover.items, rest);
        h.leftover.shrinkRetainingCapacity(rest.len);
        return out;
    }

    /// True when a `readStdout` call cannot block: leftover bytes are
    /// already queued, or poll(2) reports the pipe readable (data or EOF)
    /// within `timeout_ms`. 0 answers immediately, so a caller can drain
    /// exactly what has already arrived without ever blocking on a quiet
    /// pipe — DAP event attribution depends on that (src/debug/dap.zig).
    /// Residual posix: raw-fd poll on a child pipe, same family as
    /// serve/live.zig's idleTickSawHangup.
    pub fn stdoutReadable(self: *Registry, session_id: []const u8, kind: []const u8, timeout_ms: i32) !bool {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const h = self.findLocked(session_id, kind) orelse return error.NotRegistered;
            if (h.leftover.items.len > 0) return true;
        }
        const f = self.stdoutFile(session_id, kind) orelse return error.NoStdout;
        var pfd = [1]std.posix.pollfd{.{ .fd = f.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        // poll retries EINTR itself; anything left is unexpected enough to
        // surface rather than spin on.
        const ready = std.posix.poll(&pfd, timeout_ms) catch return error.PollFailed;
        if (ready == 0) return false;
        return (pfd[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
    }

    fn appendLeftover(self: *Registry, session_id: []const u8, kind: []const u8, bytes: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const h = self.findLocked(session_id, kind) orelse return error.NotRegistered;
        // Checked under the lock, before the append: once the cap is hit
        // no more pipe bytes are accumulated, so the caller's read loop
        // surfaces `LineTooLong` instead of growing `gpa` heap forever.
        if (h.leftover.items.len + bytes.len > max_leftover_bytes) return error.LineTooLong;
        try h.leftover.appendSlice(self.gpa, bytes);
    }

    /// Drops a pid-only row without signalling. Used after a waiter has
    /// already reaped the child, so a later session cleanup cannot SIGTERM
    /// a recycled pid. Missing keys are a no-op. Must not be used on an
    /// adopted Child (that would leak the pipes); jobs register pids only.
    pub fn forget(self: *Registry, session_id: []const u8, kind: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.items.items.len) {
            const h = self.items.items[i];
            if (std.mem.eql(u8, h.session_id, session_id) and std.mem.eql(u8, h.kind, kind)) {
                var removed = self.items.orderedRemove(i);
                self.destroyHandle(&removed);
                return;
            }
            i += 1;
        }
    }

    /// SIGTERM + wait one process. Missing keys are a no-op.
    pub fn terminate(self: *Registry, session_id: []const u8, kind: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.items.items.len) {
            const h = self.items.items[i];
            if (std.mem.eql(u8, h.session_id, session_id) and std.mem.eql(u8, h.kind, kind)) {
                self.killAtLocked(i);
                return;
            }
            i += 1;
        }
    }

    /// Waits up to `timeout_ms` for one process to exit on its own before
    /// terminating it. DAP's `disconnect` uses this: the adapter was just
    /// asked to shut down (`terminateDebuggee`), so give it the configured
    /// window to exit cleanly instead of SIGTERMing it the moment it
    /// answers (PRD 0017, `debug.disconnect_timeout_ms`). The process is
    /// reaped and the row dropped either way. Missing keys are a no-op.
    /// Returns true when the process exited within the window.
    pub fn terminateWithin(self: *Registry, session_id: []const u8, kind: []const u8, timeout_ms: u32) bool {
        self.mutex.lockUncancelable(self.io);
        var taken: ?Handle = null;
        for (self.items.items, 0..) |h, i| {
            if (std.mem.eql(u8, h.session_id, session_id) and std.mem.eql(u8, h.kind, kind)) {
                taken = self.items.orderedRemove(i);
                break;
            }
        }
        self.mutex.unlock(self.io);
        var h = taken orelse return true;
        defer self.destroyHandle(&h);
        if (h.child) |*c| {
            const exited = waitChildWithin(self.io, c, h.pid, timeout_ms);
            // No-op when the wait above already reaped it; SIGTERM + reap
            // when the window lapsed or the wait was interrupted.
            c.kill(self.io);
            return exited;
        }
        // Residual posix: signal delivery has no std.Io equivalent.
        std.posix.kill(h.pid, std.posix.SIG.TERM) catch {};
        return false;
    }

    /// SIGTERM every process for this session. Missing pids are ignored.
    pub fn terminateSession(self: *Registry, session_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.items.items.len) {
            const h = self.items.items[i];
            if (std.mem.eql(u8, h.session_id, session_id)) {
                self.killAtLocked(i);
            } else {
                i += 1;
            }
        }
    }

    /// True when any process is registered for this session. Session-end
    /// sweeps ask this before treating a sibling `state/kernels/` directory
    /// as an orphan.
    pub fn sessionLive(self: *Registry, session_id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.items.items) |h| {
            if (std.mem.eql(u8, h.session_id, session_id)) return true;
        }
        return false;
    }

    pub fn count(self: *Registry) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.items.items.len;
    }

    pub const Row = struct {
        session_id: []const u8,
        kind: []const u8,
        pid: std.posix.pid_t,
    };

    /// Copies identity rows under the lock. Caller owns the strings.
    pub fn snapshot(self: *Registry, arena: std.mem.Allocator) ![]Row {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList(Row) = .empty;
        for (self.items.items) |h| {
            try out.append(arena, .{
                .session_id = try arena.dupe(u8, h.session_id),
                .kind = try arena.dupe(u8, h.kind),
                .pid = h.pid,
            });
        }
        return out.toOwnedSlice(arena);
    }

    fn findLocked(self: *Registry, session_id: []const u8, kind: []const u8) ?*Handle {
        for (self.items.items) |*h| {
            if (std.mem.eql(u8, h.session_id, session_id) and std.mem.eql(u8, h.kind, kind))
                return h;
        }
        return null;
    }

    fn removeMatchingLocked(self: *Registry, session_id: []const u8, kind: []const u8) void {
        var i: usize = 0;
        while (i < self.items.items.len) {
            const h = self.items.items[i];
            if (std.mem.eql(u8, h.session_id, session_id) and std.mem.eql(u8, h.kind, kind)) {
                self.killAtLocked(i);
            } else {
                i += 1;
            }
        }
    }

    fn destroyHandle(self: *Registry, h: *Handle) void {
        h.leftover.deinit(self.gpa);
        self.gpa.free(h.session_id);
        self.gpa.free(h.kind);
    }

    fn killAtLocked(self: *Registry, i: usize) void {
        var h = self.items.orderedRemove(i);
        if (h.child) |*c| {
            killChildBounded(self.io, c);
        } else {
            // Residual posix: signal delivery has no std.Io equivalent.
            std.posix.kill(h.pid, std.posix.SIG.TERM) catch {};
        }
        self.destroyHandle(&h);
    }
};

/// How long a SIGTERMed child gets to die before escalating to SIGKILL.
/// Every caller of this holds a registry mutex across the release, so a
/// child that traps SIGTERM and stalls (a language server that installs a
/// handler and hangs is the ordinary case, not an exotic one) parked the
/// thread inside an uncancelable `wait4` with the mutex held, and every
/// later `ck_debug`, `ck_kernel` and session end in the process blocked
/// behind it. SIGKILL is not catchable, so the wait it bounds is the reap.
const kill_term_grace_ns: i96 = 2 * std.time.ns_per_s;

/// SIGTERM, then SIGKILL after `kill_term_grace_ns`, then reap. `Child.kill`
/// signals SIGTERM and blocks in an uncancelable `wait4` with no ceiling.
/// Also the release for the `ck_exec`/hook/python-cell children the sandbox
/// host spawns, whose defers call this rather than their own copy.
///
/// The pid is captured once, before the waiter exists, and every signal goes
/// to that copy. Re-reading `child.id` to escalate is a use-after-free read
/// against the waiter: `child.wait` runs `childCleanupPosix`, which sets
/// `child.id = null` and closes the child's fds, and only *after* that does
/// `childWaitWorker`'s `defer done.set(io)` publish. So "the flag is set
/// after the reap" means the window between the reap and the flag is exactly
/// where `child.id` no longer names this child, and `child.id.?` unwrapped
/// null there. `waitChildWithin` takes its pid as a parameter for the same
/// reason, and `dap.runBounded` reads the registry's copy instead of the
/// child. A stale captured pid is not a hazard: `cancel` joins the waiter
/// before this returns, so the child is already reaped and its pid freed for
/// reuse only after every signal here has been sent.
pub fn killChildBounded(io: std.Io, child: *std.process.Child) void {
    // The child is ours for the whole call: every path either reaps it (the
    // waiter) or returns only after `cancel` joined the waiter.
    const pid = child.id orelse return;
    // Residual posix: signal delivery has no std.Io equivalent.
    std.posix.kill(pid, std.posix.SIG.TERM) catch {};
    var done: std.Io.Event = .unset;
    var fut = io.concurrent(childWaitWorker, .{ io, child, &done }) catch {
        // No spare unit of concurrency for the wait; fall back to the
        // unbounded reap, which still reaps.
        child.kill(io);
        return;
    };
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .{ .nanoseconds = kill_term_grace_ns },
    });
    while (!done.isSet()) {
        done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            // Spurious wakeups report Timeout too; the deadline decides.
            error.Timeout => {
                if (done.isSet()) break;
                if (deadline.durationFromNow(io).raw.nanoseconds > 0) continue;
                std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                fut.cancel(io);
                return;
            },
            error.Canceled => {
                std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                fut.cancel(io);
                return;
            },
        };
    }
    fut.await(io);
}

fn childWaitWorker(io: std.Io, child: *std.process.Child, done: *std.Io.Event) void {
    defer done.set(io);
    _ = child.wait(io) catch {};
}

/// Blocks until `child` exits or `timeout_ms` lapses, whichever is first.
/// On expiry the child is SIGTERMed *before* the worker is cancelled — a
/// blocked waitpid is not a cancelable syscall, so the signal is what makes
/// the worker's wait return and the cancel complete instead of wedging
/// (same ordering as `pingWithTimeout` in cli.zig).
fn waitChildWithin(io: std.Io, child: *std.process.Child, pid: std.posix.pid_t, timeout_ms: u32) bool {
    if (timeout_ms == 0) return false;
    var done: std.Io.Event = .unset;
    var fut = io.concurrent(childWaitWorker, .{ io, child, &done }) catch {
        // No spare unit of concurrency for the wait; skip the grace window
        // rather than block without a ceiling on a child that never exits.
        return false;
    };
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .{ .nanoseconds = @as(i96, timeout_ms) * std.time.ns_per_ms },
    });
    while (!done.isSet()) {
        done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            // Spurious wakeups report Timeout too; the deadline decides.
            error.Timeout => {
                if (done.isSet()) break;
                if (deadline.durationFromNow(io).raw.nanoseconds > 0) continue;
                std.posix.kill(pid, std.posix.SIG.TERM) catch {};
                fut.cancel(io);
                return false;
            },
            // The caller itself was canceled: terminate hard and unwind.
            error.Canceled => {
                std.posix.kill(pid, std.posix.SIG.TERM) catch {};
                fut.cancel(io);
                return false;
            },
        };
    }
    fut.await(io);
    return true;
}

var process_mu: spin_mutex.SpinMutex = .{};
var process_reg: ?Registry = null;
var process_io: ?std.Io.Threaded = null;

/// Process-wide registry so a REPL (new Agent per turn) keeps kernel/DAP
/// processes across turns. Tests should construct a local Registry instead.
///
/// The registry outlives every caller, so it owns its own I/O context rather
/// than borrowing the caller's. A parallel tool worker creates a
/// `std.Io.Threaded` per tool call and deinits it when the call returns, and
/// every `Registry` method reaches for the stored `io` (mutex lock, child
/// kill, wait); capturing a worker's would leave the process-wide registry
/// driving freed state on the next kernel or DAP call.
pub fn processRegistry(gpa: std.mem.Allocator) !*Registry {
    process_mu.lock();
    defer process_mu.unlock();
    if (process_reg == null) {
        process_io = std.Io.Threaded.init(gpa, .{});
        process_reg = Registry.init(gpa, process_io.?.io());
    }
    return &process_reg.?;
}

/// The process-global registry if one was ever created; never allocates.
/// Ordinary runs that made no privileged kernel/DAP call get null, and a
/// session-end sweep skips its liveness check with nothing to be alive.
pub fn existingRegistry() ?*Registry {
    process_mu.lock();
    defer process_mu.unlock();
    if (process_reg) |*reg| return reg;
    return null;
}

/// Ends a session only when a privileged kernel or DAP call actually created
/// the process registry. Ordinary runs must not allocate a process-global
/// registry merely to discover there is nothing to clean up.
pub fn endSession(session_id: []const u8) void {
    process_mu.lock();
    defer process_mu.unlock();
    if (process_reg) |*reg| reg.terminateSession(session_id);
}

/// Releases the process-global registry before its backing allocator exits.
/// This also SIGTERMs any process that survived a caller forgetting to close
/// its session, rather than reporting the registry itself as a debug leak.
pub fn deinitProcessRegistry() void {
    process_mu.lock();
    defer process_mu.unlock();
    if (process_reg) |*reg| reg.deinit();
    process_reg = null;
    // After the registry: deinit() locks the mutex through this context.
    if (process_io) |*t| t.deinit();
    process_io = null;
}

fn testIo() std.Io.Threaded {
    return std.Io.Threaded.init(std.testing.allocator, .{});
}

test "readStdoutLine refuses a line past the leftover cap instead of growing without bound" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    // A child that writes forever without a newline: before the cap, every
    // 4 KiB chunk appended to leftover for the life of the process.
    const script =
        \\import sys
        \\sys.stdout.write("x" * 20000000)
        \\sys.stdout.flush()
    ;
    const child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try reg.adopt("flood-1", "python", child);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.LineTooLong, reg.readStdoutLine(arena_state.allocator(), "flood-1", "python"));
    reg.terminateSession("flood-1");
}

test "register and get by session+kind" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &child);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try reg.register("sess-1", "python", child.id.?);
    try std.testing.expectEqual(child.id.?, reg.get("sess-1", "python").?);
    try std.testing.expect(reg.get("sess-1", "js") == null);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    var snap_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snap_arena.deinit();
    const rows = try reg.snapshot(snap_arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("sess-1", rows[0].session_id);
    try std.testing.expectEqualStrings("python", rows[0].kind);
}

test "register replaces the previous pid for the same key" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var first = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &first);
    var second = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &second);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try reg.register("sess-1", "python", first.id.?);
    try reg.register("sess-1", "python", second.id.?);
    try std.testing.expectEqual(second.id.?, reg.get("sess-1", "python").?);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
}

test "terminateSession drops every kind for that session" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var first = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &first);
    var second = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &second);
    var other = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &other);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try reg.register("a", "python", first.id.?);
    try reg.register("a", "js", second.id.?);
    try reg.register("b", "python", other.id.?);
    reg.terminateSession("a");
    try std.testing.expect(reg.get("a", "python") == null);
    try std.testing.expectEqual(other.id.?, reg.get("b", "python").?);
}

test "forget removes a pid-only row without requiring the process" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &child);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try reg.register("sess-1", "job-abc", child.id.?);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    reg.forget("sess-1", "job-abc");
    try std.testing.expectEqual(@as(usize, 0), reg.count());
    reg.forget("sess-1", "job-abc");
}

test "invalid session id is refused" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &child);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try std.testing.expectError(error.InvalidSessionId, reg.register("../x", "python", child.id.?));
}

test "adopt a live process, write/read a line, SIGTERM on session end" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();

    const script =
        \\import sys
        \\for line in sys.stdin:
        \\    sys.stdout.write(line)
        \\    sys.stdout.flush()
    ;
    const child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const pid = try reg.adopt("live-1", "echo", child);
    try std.testing.expect(pid > 1);
    try std.testing.expectEqual(pid, reg.get("live-1", "echo").?);

    try reg.writeStdin("live-1", "echo", "hello-registry\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const line = try reg.readStdoutLine(arena_state.allocator(), "live-1", "echo");
    try std.testing.expectEqualStrings("hello-registry", line);

    reg.terminateSession("live-1");
    try std.testing.expect(reg.get("live-1", "echo") == null);
    try std.testing.expectEqual(@as(usize, 0), reg.count());
    // A second terminate is a no-op, not a crash on a stale pid.
    reg.terminateSession("live-1");
}

test "readStdoutLine refuses a line past max_leftover_bytes instead of buffering it forever" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();

    // A child that writes far past the cap and never a newline: before the
    // cap this loop appended 4 KiB chunks to `leftover` (gpa heap) without
    // bound until OOM; now it must stop at the cap, name the reason, and
    // leave the bounded buffer in place for the caller to terminate on.
    const mib = 1024 * 1024;
    const script = try std.testing.allocator.print("import sys; sys.stdout.buffer.write(b'x' * {d}); sys.stdout.buffer.flush()", .{max_leftover_bytes + mib});
    defer std.testing.allocator.free(script);
    const child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try reg.adopt("runaway-1", "flood", child);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.LineTooLong, reg.readStdoutLine(arena_state.allocator(), "runaway-1", "flood"));

    // The buffer stopped at the cap instead of holding the child's whole
    // flood, and terminating the session still reaps the child.
    reg.mutex.lockUncancelable(io);
    const held = blk: {
        const h = reg.findLocked("runaway-1", "flood") orelse break :blk @as(usize, 0);
        break :blk h.leftover.items.len;
    };
    reg.mutex.unlock(io);
    try std.testing.expect(held <= max_leftover_bytes);
    reg.terminateSession("runaway-1");
    try std.testing.expectEqual(@as(usize, 0), reg.count());
}

test "terminateWithin reports a child that exits inside the window" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();

    const child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", "raise SystemExit(0)" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try reg.adopt("grace-1", "dap", child);
    try std.testing.expect(reg.terminateWithin("grace-1", "dap", 10_000));
    try std.testing.expect(reg.get("grace-1", "dap") == null);
    try std.testing.expectEqual(@as(usize, 0), reg.count());
    // Missing keys are a no-op that reports "nothing left running".
    try std.testing.expect(reg.terminateWithin("grace-1", "dap", 10_000));
}

test "terminateWithin SIGTERMs a child that outlives the window" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();

    const child = std.process.spawn(io, .{
        .argv = &.{ "python3", "-c", "import time; time.sleep(600)" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    _ = try reg.adopt("grace-2", "dap", child);
    try std.testing.expect(!reg.terminateWithin("grace-2", "dap", 50));
    try std.testing.expect(reg.get("grace-2", "dap") == null);
    try std.testing.expectEqual(@as(usize, 0), reg.count());
}

test "register refuses an empty kind" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "600" } });
    defer killChildBounded(io, &child);
    var reg = Registry.init(std.testing.allocator, io);
    defer reg.deinit();
    try std.testing.expectError(error.EmptyKind, reg.register("sess-1", "", child.id.?));
}

test "killChildBounded escalates to SIGKILL without touching a reaped child" {
    // The bug this pins: the waiter thread's `child.wait` runs
    // `childCleanupPosix`, which sets `child.id = null` and closes the
    // child's fds, and only *then* does `childWaitWorker`'s `defer
    // done.set(io)` publish. So the window where `done` is unset and
    // `child.id` no longer names this child is real, and the escalation's
    // unwrap of it hit that window. The old doc comment asserted the
    // opposite ("the flag is set after the reap, so `done` unset still
    // means the pid names this child"), which is exactly what made the
    // forced unwrap look safe while it was the thing that was wrong.
    //
    // Every trial ignores SIGTERM, so the grace window always lapses and
    // the escalation branch really runs: a child that dies on its own
    // returns before it and never reaches the code being pinned. The
    // second shape exits near the grace boundary, where the reap and the
    // deadline read race.
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();

    const shapes = [_][]const u8{
        "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(600)",
        "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(2.02)",
    };
    for (shapes) |script| {
        var trial: usize = 0;
        while (trial < 3) : (trial += 1) {
            var child = std.process.spawn(io, .{
                .argv = &.{ "python3", "-c", script },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch |err| switch (err) {
                error.FileNotFound => return error.SkipZigTest,
                else => return err,
            };
            // Reaping is the whole job here: a leaked child outlives the
            // test binary, and a null id is the shipped signal that the
            // waiter got to it.
            killChildBounded(io, &child);
            try std.testing.expect(child.id == null);
        }
    }
}

test "register and adopt free the identity strings when an allocation fails" {
    var threaded = testIo();
    defer threaded.deinit();
    const io = threaded.io();

    for ([_]bool{ false, true }) |adopt_child| {
        for (0..4) |fail_index| {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            var reg = Registry.init(failing.allocator(), io);
            {
                defer reg.deinit();
                var child = try std.process.spawn(io, .{
                    .argv = &.{"true"},
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .ignore,
                });
                var adopted = false;
                defer if (!adopted) child.kill(io);
                if (adopt_child) {
                    if (fail_index < 3) {
                        try std.testing.expectError(error.OutOfMemory, reg.adopt("sess-oom", "python", child));
                    } else {
                        const pid = try reg.adopt("sess-oom", "python", child);
                        adopted = true;
                        try std.testing.expectEqual(child.id.?, pid);
                    }
                } else {
                    defer reg.forget("sess-oom", "python");
                    if (fail_index < 3) {
                        try std.testing.expectError(error.OutOfMemory, reg.register("sess-oom", "python", child.id.?));
                    } else {
                        try reg.register("sess-oom", "python", child.id.?);
                        try std.testing.expectEqual(child.id.?, reg.get("sess-oom", "python").?);
                    }
                }
                try std.testing.expectEqual(@as(usize, if (adopted) 1 else 0), reg.count());
            }
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}
