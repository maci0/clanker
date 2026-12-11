//! Bounds for the `image` guest's read, decided before any byte is pulled
//! into the arena. Pure (no guest ABI) so `zig build test` runs it beside
//! the shipped function; see `tools/zig/image.zig`.

const std = @import("std");

/// Largest image file the tool returns, in bytes. Its base64 form plus
/// JSON framing must stay under the guest output cap (`lib.out_cap`,
/// 2 MiB): 1 MiB encodes to ~1.37 MiB. The guest reads at most
/// `max_image_bytes + 1` (see `tools/zig/image.zig`): `fsRead` of a
/// larger file would fill the host arena first and only then be refused,
/// so the size check that actually limits the allocation runs off the
/// stat, before the read.
pub const max_image_bytes: usize = 1 << 20;

/// Whether a file of `file_size` may be read at all. A size over the cap
/// is refused without reading a byte; an unknown size (`null`, the host
/// answered no usable stat) still reads, but only a bounded prefix —
/// the caller passes `max_image_bytes + 1` to `fsReadRange` and the
/// over-cap tail is refused there.
pub fn sizeAccepted(file_size: ?u64) bool {
    const size = file_size orelse return true;
    return size <= max_image_bytes;
}

test "sizeAccepted refuses an over-cap file before any read" {
    try std.testing.expect(sizeAccepted(0));
    try std.testing.expect(sizeAccepted(max_image_bytes));
    try std.testing.expect(!sizeAccepted(max_image_bytes + 1));
    try std.testing.expect(!sizeAccepted(std.math.maxInt(u64)));
    // Unknown size is not a refusal: the bounded-prefix read decides.
    try std.testing.expect(sizeAccepted(null));
}
