//! The parts that run on the processor alone: a thread pool, vector lanes and the tile
//! rasterizer. A program that wants only these imports the `zplay_cpu` module.

pub const pool = @import("pool.zig");
pub const simd = @import("simd.zig");
pub const raster = @import("raster.zig");
pub const Pool = pool.Pool;
pub const Lanes = simd.Lanes;

test {
    _ = pool;
    _ = simd;
    _ = raster;
}
