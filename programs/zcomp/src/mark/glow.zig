//! The light around a shape: how much of each pixel the shape covers, made small, blurred, and laid under it.

const std = @import("std");

pub const Glow = struct {
    /// Side of the square of pixels that becomes one.
    pub const cell = 4;
    w: usize,
    h: usize,
    small: []f32,
    near: []f32,
    wide: []f32,
    spare: []f32,

    pub fn init(gpa: std.mem.Allocator, w: usize, h: usize) !Glow {
        const sw = (w + cell - 1) / cell;
        const sh = (h + cell - 1) / cell;
        const all = try gpa.alloc(f32, sw * sh * 4);
        const n = sw * sh;
        return .{ .w = sw, .h = sh, .small = all[0..n], .near = all[n..][0..n], .wide = all[2 * n ..][0..n], .spare = all[3 * n ..][0..n] };
    }
    pub fn deinit(g: *Glow, gpa: std.mem.Allocator) void {
        gpa.free(g.small.ptr[0 .. 4 * g.small.len]);
    }

    /// `px` is the near light's reach in pixels (one sigma); the wide one's is 2.5 times that.
    pub fn take(g: *Glow, cover: []const u8, stride: usize, w: usize, h: usize, px: f32, with_wide: bool) void {
        @memset(g.small, 0);
        const k: f32 = 1.0 / @as(f32, 255 * cell * cell);
        for (0..h) |y| {
            const to = g.small[y / cell * g.w ..][0..g.w];
            const line = cover[y * stride ..][0..w];
            for (to, 0..) |*o, x| {
                var sum: u32 = 0;
                for (line[x * cell .. @min(w, (x + 1) * cell)]) |c| sum += c;
                o.* += @as(f32, @floatFromInt(sum)) * k;
            }
        }
        @memcpy(g.near, g.small);
        g.blur(g.near, px / cell);
        if (!with_wide) return;
        @memcpy(g.wide, g.near);
        g.blur(g.wide, px * 2.3 / cell);
    }
    /// Three running means, which together are near to a Gaussian.
    fn blur(g: *Glow, p: []f32, sigma: f32) void {
        const r: usize = @max(1, @as(usize, @intFromFloat(@round((@sqrt(4 * sigma * sigma + 1) - 1) / 2))));
        for (0..3) |_| {
            for (0..g.h) |y| mean(p[y * g.w ..], g.spare[y * g.w ..], 1, g.w, r);
            for (0..g.w) |x| mean(g.spare[x..], p[x..], g.w, g.h, r);
        }
    }
    fn mean(from: []const f32, to: []f32, step: usize, n: usize, r: usize) void {
        const k = 1 / @as(f32, @floatFromInt(2 * r + 1));
        var sum: f32 = 0;
        for (0..@min(r, n)) |i| sum += from[i * step];
        for (0..n) |i| {
            if (i + r < n) sum += from[(i + r) * step];
            if (i > r) sum -= from[(i - r - 1) * step];
            to[i * step] = sum * k;
        }
    }
    /// A row of `p` at full size times `by`, between the small pixels; added to what is there, or instead of it.
    pub fn row(g: *const Glow, p: []const f32, y: usize, by: f32, out: []f32, add: bool) void {
        const fy = @max(0, (@as(f32, @floatFromInt(y)) + 0.5) / cell - 0.5);
        const j: usize = @intFromFloat(fy);
        const b = fy - @floor(fy);
        const up = p[j * g.w ..][0..g.w];
        const low = p[@min(j + 1, g.h - 1) * g.w ..][0..g.w];
        const half = cell / 2;
        const Cell = @Vector(cell, f32);
        const part: Cell = comptime blk: {
            var v: [cell]f32 = undefined;
            for (&v, 0..) |*o, k| o.* = (@as(f32, k) + 0.5) / cell;
            break :blk v;
        };
        var last = (up[0] * (1 - b) + low[0] * b) * by;
        // From the middle of a small pixel to that of the next lie `cell` pixels; before the first and after the last, half as many.
        for (0..g.w + 1) |i| {
            const next = if (i < g.w) (up[i] * (1 - b) + low[i] * b) * by else last;
            const v: [cell]f32 = @as(Cell, @splat(last)) + @as(Cell, @splat(next - last)) * part;
            last = next;
            const from: usize = if (i == 0) half else 0;
            const at = i * cell + from - half;
            if (at >= out.len) break;
            const n = @min(cell - from, out.len - at);
            if (add) {
                for (out[at..][0..n], v[from..][0..n]) |*o, q| o.* += q;
            } else @memcpy(out[at..][0..n], v[from..][0..n]);
        }
    }
};
