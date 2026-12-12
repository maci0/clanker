//! The build mode this binary was compiled in, as the word a person timing or
//! profiling it reads (`zig build -Doptimize=*`).
//!
//! Zig's default is Debug, so a plain `zig build` binary is unoptimized and
//! reads far slower than the ReleaseFast build the same tree produces; the
//! wasm interpreter is built with the host's mode too. Nothing printed the
//! mode, so a hyperfine/perf figure taken from the default binary looked like
//! a result for the shipped ReleaseSafe binary. The version and doctor
//! surfaces stamp this beside the version so a figure recorded from the
//! binary carries its mode with it.

const std = @import("std");

/// Keep the existing CLI labels when Zig's optimization tags change.
pub const name: []const u8 = switch (@import("builtin").mode) {
    .debug => "Debug",
    .safe => "ReleaseSafe",
    .fast => "ReleaseFast",
    .small => "ReleaseSmall",
};

/// True for all three optimized build modes.
pub const is_optimized: bool = @import("builtin").mode != .debug;

test "build mode name is one of the four documented words" {
    const known = [_][]const u8{ "Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall" };
    var found = false;
    for (known) |word| {
        if (std.mem.eql(u8, name, word)) found = true;
    }
    try std.testing.expect(found);
    // The name and the optimized flag cannot disagree: Debug is the only
    // unoptimized word.
    try std.testing.expectEqual(std.mem.eql(u8, name, "Debug"), !is_optimized);
}
