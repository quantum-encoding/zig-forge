//! Decoded pictures to 8-bit RGB: matrix coefficients of ITU-T H.273 in 14-bit fixed point, full
//! or limited range, chroma samples replicated.

const std = @import("std");
const decoder = @import("av1/decoder.zig");

pub const Error = error{UnsupportedMatrix};

const one = 1 << 14;

const Matrix = struct { y: i32, rv: i32, gu: i32, gv: i32, bu: i32 };

fn fixed(v: f64) i32 {
    return @intFromFloat(@round(v * one));
}

/// `bits` is the sample depth; the results scale samples to 0..255.
fn matrix(kr: f64, kb: f64, full: bool, bits: u4) Matrix {
    const kg = 1 - kr - kb;
    const unit: f64 = @floatFromInt(@as(u32, 1) << (bits - 8));
    const max: f64 = @floatFromInt((@as(u32, 1) << bits) - 1);
    const ys = 255 / (if (full) max else 219 * unit);
    const cs = 255 / (if (full) max else 224 * unit);
    return .{
        .y = fixed(ys),
        .rv = fixed(cs * 2 * (1 - kr)),
        .gu = fixed(-cs * 2 * kb * (1 - kb) / kg),
        .gv = fixed(-cs * 2 * kr * (1 - kr) / kg),
        .bu = fixed(cs * 2 * (1 - kb)),
    };
}

/// Writes `width * height * 3` bytes. Unspecified matrices are taken as BT.601 below 720 lines
/// and BT.709 from there on, as players do.
pub fn toRgb8(pic: decoder.Output, out: []u8) Error!void {
    const c = pic.color;
    const w: usize = pic.width;
    std.debug.assert(out.len >= w * pic.height * 3);
    const mc: u8 = if (c.matrix_coefficients == 2) (if (pic.height < 720) 6 else 1) else c.matrix_coefficients;
    const m = switch (mc) {
        1 => matrix(0.2126, 0.0722, c.full_range, c.bit_depth),
        4 => matrix(0.30, 0.11, c.full_range, c.bit_depth),
        5, 6 => matrix(0.299, 0.114, c.full_range, c.bit_depth),
        7 => matrix(0.212, 0.087, c.full_range, c.bit_depth),
        9 => matrix(0.2627, 0.0593, c.full_range, c.bit_depth),
        else => return error.UnsupportedMatrix,
    };
    const black: i32 = if (c.full_range) 0 else @as(i32, 16) << (c.bit_depth - 8);
    const mid = @as(i32, 1) << (c.bit_depth - 1);
    for (0..pic.height) |y| {
        const luma = pic.planes[0].row(y);
        const u: []const u16 = if (c.mono_chrome) &.{} else pic.planes[1].row(y >> c.subsampling_y);
        const v: []const u16 = if (c.mono_chrome) &.{} else pic.planes[2].row(y >> c.subsampling_y);
        const row = out[y * w * 3 ..][0 .. w * 3];
        for (luma, 0..) |l, x| {
            const cb: i32 = if (c.mono_chrome) 0 else @as(i32, u[x >> c.subsampling_x]) - mid;
            const cr: i32 = if (c.mono_chrome) 0 else @as(i32, v[x >> c.subsampling_x]) - mid;
            const base = (@as(i32, l) - black) * m.y + one / 2;
            row[3 * x] = clip(base + cr * m.rv);
            row[3 * x + 1] = clip(base + cb * m.gu + cr * m.gv);
            row[3 * x + 2] = clip(base + cb * m.bu);
        }
    }
}

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v >> 14, 0, 255));
}
