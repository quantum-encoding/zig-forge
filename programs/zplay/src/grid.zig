//! A board of square cells laid over the world, y up. Surfaces marked `.board` show each cell's
//! colour, pattern and outline; those marked `.fogged` darken where the viewer cannot see. The
//! renderers read `cells` as it is.

const std = @import("std");
const m = @import("math.zig");
const V = m.V;

pub const Pattern = enum(u8) { plain, hatch, dots };

/// 16 bytes, shared with the shaders.
pub const Cell = extern struct {
    /// 0xAArrggbb, sRGB: strength above colour. No strength is no mark.
    fill: u32 = 0,
    /// An outline runs wherever a neighbour's zone differs.
    zone: u8 = 0,
    pattern: Pattern = .plain,
    /// Strength of that outline.
    line: u8 = 0,
    _: u8 = 0,
    /// 0 unseen, 1 seen. Blended between cells.
    seen: f32 = 1,
    /// How strongly this cell's mark shows now, so that marks can fade in.
    show: f32 = 1,
};

pub const Mark = struct { color: u24, strength: f32, zone: u8 = 0, pattern: Pattern = .plain, line: f32 = 1 };

pub const Grid = struct {
    w: u32,
    h: u32,
    /// The corner of cell 0 with the smallest x and z, and a cell's side.
    x: f32,
    z: f32,
    size: f32,
    cells: []Cell,

    /// Centred on the origin.
    pub fn init(gpa: std.mem.Allocator, w: u32, h: u32, size: f32) !Grid {
        const cells = try gpa.alloc(Cell, w * h);
        @memset(cells, .{});
        return .{ .w = w, .h = h, .size = size, .x = -@as(f32, @floatFromInt(w)) * size / 2, .z = -@as(f32, @floatFromInt(h)) * size / 2, .cells = cells };
    }
    pub fn deinit(g: *Grid, gpa: std.mem.Allocator) void {
        gpa.free(g.cells);
    }

    pub fn clear(g: *Grid) void {
        for (g.cells) |*c| {
            c.fill = 0;
            c.zone = 0;
            c.line = 0;
            c.pattern = .plain;
        }
    }
    pub fn mark(g: *Grid, i: usize, k: Mark) void {
        const c = &g.cells[i];
        c.fill = @as(u32, @intFromFloat(std.math.clamp(k.strength, 0, 1) * 255)) << 24 | k.color;
        c.zone = k.zone;
        c.pattern = k.pattern;
        c.line = @intFromFloat(std.math.clamp(k.line, 0, 1) * 255);
    }

    /// The middle of a cell at height y.
    pub fn center(g: *const Grid, i: usize, y: f32) V {
        return m.v3(g.x + (@as(f32, @floatFromInt(i % g.w)) + 0.5) * g.size, y, g.z + (@as(f32, @floatFromInt(i / g.w)) + 0.5) * g.size);
    }
    /// The cell under a point, or null outside the board.
    pub fn cellAt(g: *const Grid, p: V) ?usize {
        const u = (p[0] - g.x) / g.size;
        const v = (p[2] - g.z) / g.size;
        if (!(u >= 0 and v >= 0 and u < @as(f32, @floatFromInt(g.w)) and v < @as(f32, @floatFromInt(g.h)))) return null;
        return @as(usize, @intFromFloat(v)) * g.w + @as(usize, @intFromFloat(u));
    }
    /// The cell a ray meets first, when cell i's ground is at `height(ctx, i)`, one of `levels`
    /// listed from the top down.
    pub fn pick(g: *const Grid, ray: @import("scene.zig").Ray, levels: []const f32, ctx: anytype, comptime height: fn (@TypeOf(ctx), usize) f32) ?usize {
        for (levels) |y| {
            const t = (y - ray.from[1]) / ray.dir[1];
            if (!(t > 0)) continue;
            const i = g.cellAt(ray.from + ray.dir * m.all(t)) orelse continue;
            if (@abs(height(ctx, i) - y) < 1e-3) return i;
        }
        return null;
    }
};
