//! AV1 video decoding in pure Zig: containers, OBUs, headers and the decoding process.
//! The core allocates only through the caller's allocator and does no I/O.

pub const container = @import("container/container.zig");
pub const bits = @import("av1/bits.zig");
pub const obu = @import("av1/obu.zig");
pub const header = @import("av1/header.zig");

test {
    _ = container;
    _ = bits;
    _ = obu;
    _ = header;
}
