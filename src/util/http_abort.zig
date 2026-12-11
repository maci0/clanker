//! Rescuing a blocked `std.http.Client` read from another thread.
//!
//! This lived in `llm/client.zig` until the token minters (`llm/vertex_token`,
//! `llm/oauth_native`) had to import the whole LLM client — via `auth` — just
//! to name `Abort`, closing a cycle: the client mints tokens through `auth`,
//! and the minters waited through the client's watchdog. The mechanism is
//! HTTP machinery, not LLM machinery (the sandbox's `ck_http` and the proxy
//! wait through it too), so it sits with the other single-purpose HTTP helpers
//! in `util/` and the client re-exports it for its internal callers.
//!
//! **Why this has to exist.** `Io.Future.cancel` does not rescue a thread
//! parked in a blocking read on an established connection: `Threaded` only
//! signals a thread it believes is parked in a *cancelable* syscall, and a
//! blocking read is not one, so cancel itself futex-waits forever. `std.http`
//! has no read timeout either (`ConnectTcpOptions.timeout` is declared and
//! never referenced). A host that accepts a connection and then says nothing
//! otherwise hangs the waiter forever.
//!
//! **The lever.** `shutdown(2)` on the socket makes the blocked read return
//! end-of-stream and lets the owner unwind on its own. `close` also unblocks
//! it, but closing an fd another thread is reading invites the
//! descriptor-reuse race; shutting down leaves the fd valid. `trigger` only
//! shuts sockets down — it frees nothing and closes nothing — and `disarm`
//! takes the same mutex, so a returning call cannot pull the client out from
//! under an in-flight `trigger`.
//!
//! Lock order is `Abort.mutex` then the connection pool's mutex, and nothing
//! takes them the other way round.

const std = @import("std");

pub const Abort = struct {
    mutex: std.Io.Mutex = .init,
    /// Non-null only while a request on some thread is using this client.
    client: ?*std.http.Client = null,
    /// Latched by `trigger`, including a trigger that found nothing armed.
    /// Retry loops read it to refuse a retry after a deliberate abort: the
    /// transport error a shutdown produces is retryable by shape, and a
    /// retried attempt opens a fresh connection the one-shot watchdog which
    /// already fired would never shut down.
    triggered: std.atomic.Value(bool) = .init(false),

    /// Point this handle at the client a request is about to use.
    pub fn arm(self: *Abort, io: std.Io, c: *std.http.Client) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.client = c;
    }

    /// Stop pointing at a client that is about to be destroyed. Blocks until
    /// any concurrent `trigger` has finished with it.
    pub fn disarm(self: *Abort, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.client = null;
    }

    /// Shut down every connection the armed client currently holds, so a read
    /// blocked on any of them returns instead of waiting forever. Safe to call
    /// when nothing is armed (does nothing) and safe to call more than once.
    pub fn trigger(self: *Abort, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Latch before checking what is armed: a trigger that raced ahead of
        // `arm` still means "this call is over", and the request must see
        // that the moment it next consults the flag.
        self.triggered.store(true, .release);
        const c = self.client orelse return;

        c.connection_pool.mutex.lockUncancelable(io);
        defer c.connection_pool.mutex.unlock(io);
        var it = c.connection_pool.used.first;
        while (it) |node| : (it = node.next) {
            const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            // Both directions: the read is what is stuck, but a half-written
            // request should not be left to dribble out either. A connection
            // that has already been torn down reports an error here, which is
            // exactly the state we were trying to reach.
            conn.stream_reader.stream.shutdown(io, .both) catch {};
        }
    }
};

/// Waits for one concurrent fetch task under a wall-clock budget, returning
/// false when the budget is spent or the wait itself was cancelled. The task
/// must set `done` on every exit, or the waiter is never woken.
///
/// On timeout the armed connections are shut down *before* the task is
/// cancelled: `Io.Future.cancel` cannot rescue a thread parked in a blocking
/// read on an established connection and would wedge the canceller alongside
/// it, whereas `shutdown(2)` makes that read return end-of-stream so the task
/// unwinds on its own (see `Abort`).
pub fn awaitTaskWithTimeout(
    io: std.Io,
    done: *std.Io.Event,
    future: anytype,
    abort: *Abort,
    timeout_ms: u32,
) bool {
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
        .clock = .awake,
        .raw = .{ .nanoseconds = @as(i96, timeout_ms) * std.time.ns_per_ms },
    });
    while (!done.isSet()) {
        done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            // Spurious wakeups report Timeout too, so the deadline decides
            // whether the budget is really spent, not this return.
            error.Timeout => {
                if (done.isSet()) break;
                if (deadline.durationFromNow(io).raw.nanoseconds > 0) continue;
                abort.trigger(io);
                // cancel() joins the task, so nothing is left writing into
                // caller memory after this returns.
                _ = future.cancel(io);
                return false;
            },
            error.Canceled => {
                abort.trigger(io);
                _ = future.cancel(io);
                return false;
            },
        };
    }
    return true;
}

test "Abort.trigger with nothing armed latches and does not crash" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var abort: Abort = .{};
    try std.testing.expect(!abort.triggered.load(.acquire));
    abort.trigger(io);
    try std.testing.expect(abort.triggered.load(.acquire));
    // A second trigger is a no-op beyond the latch.
    abort.trigger(io);
    try std.testing.expect(abort.triggered.load(.acquire));
}

test "Abstract: a task that finishes before the budget awaits true" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Job = struct {
        io: std.Io,
        done: *std.Io.Event,
        fn run(job: *@This()) void {
            job.done.set(job.io);
        }
    };

    var done: std.Io.Event = .unset;
    var job = Job{ .io = io, .done = &done };
    var future = try io.concurrent(Job.run, .{&job});
    defer _ = future.cancel(io);
    _ = &future;

    var abort: Abort = .{};
    try std.testing.expect(awaitTaskWithTimeout(io, &done, &future, &abort, 5_000));
    try std.testing.expect(!abort.triggered.load(.acquire));
}
