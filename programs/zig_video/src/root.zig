//! AV1 video decoding in pure Zig: containers, OBUs, headers and the decoding process.
//! The core allocates only through the caller's allocator and does no I/O.

pub const container = @import("container/container.zig");
pub const bits = @import("av1/bits.zig");
pub const obu = @import("av1/obu.zig");
pub const header = @import("av1/header.zig");
pub const decoder = @import("av1/decoder.zig");
pub const color = @import("color.zig");
pub const writers = @import("writers.zig");
/// Threads from a std.Io; not part of the freestanding core.
pub const IoExecutor = @import("io_executor.zig").IoExecutor;

pub const Decoder = decoder.Decoder;
pub const Output = decoder.Output;

test {
    _ = container;
    _ = decoder;
    _ = @import("av1/symbol.zig");
    _ = @import("av1/transform.zig");
    _ = @import("av1/inter.zig");
    _ = @import("av1/cdef.zig");
}
