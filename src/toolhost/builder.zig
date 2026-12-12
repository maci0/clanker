//! Spawns `zig build` / `zig build test` as child processes, the compile and
//! test gates used by the eval harness and the self-improvement engine.

const std = @import("std");
const log = @import("../util/log.zig");
const subprocess = @import("../agent/subprocess.zig");

/// Ceiling on one gate child, mirroring `gate/checks.zig`'s. Without it a
/// wedged compiler holds the eval harness for the life of the process;
/// `error.Timeout` surfaces as a failed gate instead of a hang.
pub const gate_timeout_ms: u32 = 15 * 60 * 1000;

pub const GateResult = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *GateResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

pub fn runZig(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    args: []const []const u8,
    out_cap: usize,
) !GateResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "zig");
    for (args) |a| try argv.append(gpa, a);

    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = subprocess.childCwd(cwd),
        .stdout_limit = .limited(out_cap),
        .stderr_limit = .limited(out_cap),
        .timeout = .{ .deadline = .fromNow(io, .{
            .clock = .awake,
            .raw = .{ .nanoseconds = @as(i96, gate_timeout_ms) * std.time.ns_per_ms },
        }) },
    }) catch |err| switch (err) {
        error.Timeout => {
            log.log(.warn, "zig {s} did not finish within {d}ms (killed)", .{ args[0], gate_timeout_ms });
            return .{
                .ok = false,
                .stdout = try gpa.print("zig {s} timed out after {d}ms", .{ args[0], gate_timeout_ms }),
                .stderr = &.{},
            };
        },
        else => return err,
    };
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        var term_buf: [64]u8 = undefined;
        const term_desc = switch (result.term) {
            .exited => |c| std.mem.print(&term_buf, "exit {d}", .{c}) catch "exit ?",
            else => |t| std.mem.print(&term_buf, "{s}", .{@tagName(t)}) catch "?",
        };
        log.log(.warn, "zig {s} failed (term={s})", .{ args[0], term_desc });
    }
    return .{ .ok = ok, .stdout = result.stdout, .stderr = result.stderr };
}

/// Runs `zig build` (with `build_args` after `--`) in `dir`; returns whether
/// the build succeeded and a trimmed error tail for feeding back to the model.
pub fn buildGate(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, build_args: []const []const u8) !GateResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "build");
    try argv.append(gpa, "--summary");
    try argv.append(gpa, "all");
    for (build_args) |a| try argv.append(gpa, a);
    return runZig(gpa, io, dir, argv.items, 1 << 20);
}

pub fn testGate(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !GateResult {
    return runZig(gpa, io, dir, &.{ "build", "test", "--summary", "all" }, 1 << 20);
}
