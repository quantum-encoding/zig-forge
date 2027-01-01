//! The moving Z without an engine: the faces of the three solids as filled polygons, the farthest first, with the
//! light around them. Meant for a processor that draws alone. All memory is taken at the start.

const std = @import("std");
const zr = @import("zraster");
const mo = @import("motion.zig");
const shape = @import("shape.zig");
const room = @import("room.zig");
const Glow = @import("glow.zig").Glow;
const V = mo.V;
const Point = zr.path.Point;

/// Colours of the faces and of the light, 0 to 1, and how far away the viewer is.
const face_light = Light{};
const Light = struct {
    sun: V = .{ -0.4498, 0.5847, 0.6747 },
    sun_color: V = .{ 2.6, 2.7, 2.8 },
    sky: V = .{ 0.5, 0.75, 1.1 },
    ground: V = .{ 0.07, 0.13, 0.28 },
};
const eye = mo.eye;
const blue: V = .{ 0x78, 0xbe, 0xff };
const red: V = .{ 0xff, 0x6a, 0x5c };

const Face = struct { at: [8]Point, n: u8, color: zr.Pixel, far: f32 };

pub const Flat = struct {
    side: u32,
    /// Pixels for one unit of the drawing.
    unit: f32,
    /// The pieces alone, over nothing.
    layer: zr.Surface,
    /// The pieces and their light, premultiplied: what `render` makes, to be laid over anything.
    picture: zr.Surface,
    paint: zr.Surface,
    mask: zr.Surface,
    cover: []u8,
    glow: Glow,
    fade: []f32,

    /// A multiple of 4 for `side`, and at most `max_side`.
    pub fn init(gpa: std.mem.Allocator, side: u32) !Flat {
        if (side == 0 or side % Glow.cell != 0 or side > max_side) return error.InvalidSize;
        const n = @as(usize, side) * side;
        const pixels = try gpa.alloc(zr.Pixel, 4 * n);
        errdefer gpa.free(pixels);
        const cover = try gpa.alloc(u8, n);
        errdefer gpa.free(cover);
        const fade = try gpa.alloc(f32, side);
        errdefer gpa.free(fade);
        for (fade, 0..) |*o, x| o.* = room.fade(side, x);
        var s: [4]zr.Surface = undefined;
        for (&s, 0..) |*o, i| o.* = try .fromSlice(pixels[i * n ..][0..n], side, side, side);
        return .{ .side = side, .unit = room.unitOf(side), .layer = s[0], .picture = s[1], .paint = s[2], .mask = s[3], .cover = cover, .glow = try .init(gpa, side, side), .fade = fade };
    }
    pub fn deinit(f: *Flat, gpa: std.mem.Allocator) void {
        gpa.free(f.layer.pixels.ptr[0 .. 4 * f.layer.pixels.len]);
        gpa.free(f.cover);
        gpa.free(f.fade);
        f.glow.deinit(gpa);
        f.* = undefined;
    }
    pub const max_side = 1024;

    /// The Z over `ground` into `out`, which are both as large as the square. They may be the same.
    pub fn draw(f: *Flat, p: mo.Pose, ground: zr.Surface, out: zr.Surface) void {
        f.render(p, 1);
        for (0..f.side) |y| {
            const o = out.row(@intCast(y));
            const g = ground.row(@intCast(y));
            if (o.ptr != g.ptr) @memcpy(o, g);
            zr.ops.blitRow(.simd, o, f.picture.row(@intCast(y)), .over);
        }
    }

    /// The Z at `p` into `picture`, with all of it only as strong as `strength` says (0 to 1).
    pub fn render(f: *Flat, p: mo.Pose, strength: f32) void {
        @memset(f.layer.pixels, 0);
        for (p.order()) |i| f.piece(p, i);
        for (f.cover, f.layer.pixels) |*c, q| c.* = @truncate(q >> 24);
        const side = f.side;
        f.glow.take(f.cover, side, side, side, room.glowReach(side), p.wide > 0);

        const Row = @Vector(8, f32);
        const Word = @Vector(8, u32);
        const tint = blue + (red - blue) * @as(V, @splat(p.red));
        const k8: u8 = @intFromFloat(@round(std.math.clamp(strength, 0, 1) * 255));
        var light: [max_side + 8]f32 = @splat(0);
        for (0..side) |y| {
            f.glow.row(f.glow.near, y, 0.55 * p.glow, light[0..side], false);
            if (p.wide > 0) f.glow.row(f.glow.wide, y, 1.1 * p.wide, light[0..side], true);
            const o = f.picture.row(@intCast(y));
            const fy: Row = @splat(f.fade[y]);
            var x: usize = 0;
            while (x < side) : (x += 8) {
                const n = @min(8, side - x);
                const l: Row = light[x..][0..8].*;
                var w: [8]f32 = @splat(0);
                @memcpy(w[0..n], f.fade[x..][0..n]);
                const a = @min(l, @as(Row, @splat(1))) * @as(Row, w) * fy;
                var c: Word = @intFromFloat(a * @as(Row, @splat(255)) + @as(Row, @splat(0.5)));
                inline for (0..3) |k| c = c << @splat(8) | @as(Word, @intFromFloat(a * @as(Row, @splat(tint[k])) + @as(Row, @splat(0.5))));
                const px: [8]u32 = c;
                @memcpy(o[x..][0..n], px[0..n]);
            }
            zr.ops.blitRow(.simd, o, f.layer.row(@intCast(y)), .over);
            if (k8 < 255) for (o) |*q| {
                q.* = zr.color.scale(q.*, k8);
            };
        }
    }

    fn piece(f: *Flat, p: mo.Pose, i: usize) void {
        var l = Lathe{ .f = f, .place = p.piece[i], .pose = p, .back = mo.far(p, i) };
        const d = shape.deep * p.solid;
        if (i == 1) {
            l.wall(&shape.bar_out, d, false);
            l.wall(&shape.bar_in, d, true);
        } else l.wall(&shape.hooks[i / 2], d, false);
        const faces = l.faces[0..l.n];
        std.mem.sort(Face, faces, {}, struct {
            fn farther(_: void, a: Face, b: Face) bool {
                return a.far > b.far;
            }
        }.farther);

        // The cap that is towards the viewer hides the walls, so it comes last.
        var cap: [2][8]Point = undefined;
        const m: usize = if (i == 1) 4 else 8;
        const before = l.place.z[2] * eye > mo.dot(l.place.z, l.place.at);
        const z = if (before) d else -d;
        // Without depth there are no bevels, and the cap is the whole outline.
        const in: f32 = if (d > 0) shape.bevel else 0;
        for (0..m) |k| {
            const pts: []const Point = if (i == 1) &shape.bar_out else &shape.hooks[i / 2];
            cap[0][k] = l.seen(shape.corner(pts, k, in), z);
            if (i == 1) cap[1][k] = l.seen(shape.corner(&shape.bar_in, 3 - k, -in), z);
        }
        const caps = [2][]const Point{ cap[0][0..m], cap[1][0..m] };
        const front = l.shade(if (before) .{ 0, 0, 1 } else .{ 0, 0, -1 });

        // All faces that are seen, taken together, give the piece's own edge, without a seam between two of them.
        var all: [48][]const Point = undefined;
        for (faces, 0..) |*q, k| all[k] = q.at[0..q.n];
        const holes: usize = if (i == 1) 2 else 1;
        for (caps[0..holes], faces.len..) |c, k| all[k] = c;
        // One that is seen from behind goes round the other way.
        if (!before) for (&cap) |*c| std.mem.reverse(Point, c[0..m]);
        const at = box(all[0 .. faces.len + holes], f.side);
        const none = zr.path.Place{ .x = 0, .y = 0, .scale = 1 };
        zr.ops.fill(.simd, f.mask, at, at, 0, .src);
        zr.path.fill(f.mask, at, all[0 .. faces.len + holes], none, 0xffffffff);
        zr.ops.fill(.simd, f.paint, at, at, front, .src);
        for (faces) |*q| zr.path.fill(f.paint, at, &.{q.at[0..q.n]}, none, q.color);
        zr.path.fill(f.paint, at, caps[0..holes], none, front);
        for (@intCast(at.y)..@intCast(at.bottom())) |y| {
            const from: usize = @intCast(at.x);
            const to: usize = @intCast(at.right());
            layRow(f.layer.row(@intCast(y))[from..to], f.paint.row(@intCast(y))[from..to], f.mask.row(@intCast(y))[from..to]);
        }
    }

    fn box(all: []const []const Point, side: u32) zr.Rect {
        var b = [4]f32{ 1e9, 1e9, -1e9, -1e9 };
        for (all) |c| for (c) |q| {
            b = .{ @min(b[0], q[0]), @min(b[1], q[1]), @max(b[2], q[0]), @max(b[3], q[1]) };
        };
        const whole = zr.Rect.init(0, 0, @intCast(side), @intCast(side));
        return zr.Rect.fromEdges(@intFromFloat(@floor(b[0])), @intFromFloat(@floor(b[1])), @intFromFloat(@ceil(b[2])), @intFromFloat(@ceil(b[3]))).intersect(whole);
    }
};

/// `src`, which is opaque, over `dst` as far as the lowest byte of `mask` says. Most of it is nothing or all.
fn layRow(dst: []zr.Pixel, src: []const zr.Pixel, mask: []const u32) void {
    const Word = @Vector(8, u32);
    var x: usize = 0;
    while (x + 8 <= dst.len) : (x += 8) {
        const m: Word = mask[x..][0..8].*;
        if (@reduce(.Or, m) == 0) continue;
        if (@reduce(.And, m) == 0xffff_ffff) dst[x..][0..8].* = src[x..][0..8].* else layPixels(dst[x..][0..8], src[x..], mask[x..]);
    }
    layPixels(dst[x..], src[x..], mask[x..]);
}
fn layPixels(dst: []zr.Pixel, src: []const zr.Pixel, mask: []const u32) void {
    for (dst, src[0..dst.len], mask[0..dst.len]) |*d, c, k| d.* = zr.color.over(zr.color.scale(c, @truncate(k)), d.*);
}

/// Turns a piece's outline into the faces that can be seen.
const Lathe = struct {
    f: *const Flat,
    place: mo.Place,
    pose: mo.Pose,
    back: f32,
    faces: [32]Face = undefined,
    n: usize = 0,

    /// Where a point of the piece is in the square.
    fn seen(l: *const Lathe, q: Point, z: f32) Point {
        const v = l.place.point(.{ q[0], q[1], z });
        const k = l.f.unit * eye / (eye - v[2]);
        const mid = @as(f32, @floatFromInt(l.f.side)) / 2;
        return .{ mid + v[0] * k, mid - v[1] * k };
    }

    fn wall(l: *Lathe, pts: []const Point, d: f32, hole: bool) void {
        if (d <= 0) return;
        const in: f32 = if (hole) -shape.bevel else shape.bevel;
        const low = d * (1 - shape.bevel / shape.deep);
        const levels = [4][2]f32{ .{ d, in }, .{ low, 0 }, .{ -low, 0 }, .{ -d, in } };
        for (0..pts.len) |i| {
            const a, const b = if (hole) .{ (i + 1) % pts.len, i } else .{ i, (i + 1) % pts.len };
            for (levels[0..3], levels[1..]) |hi, lo| {
                const c = [4]Point{ shape.corner(pts, a, hi[1]), shape.corner(pts, b, hi[1]), shape.corner(pts, b, lo[1]), shape.corner(pts, a, lo[1]) };
                const v = [4]Point{ l.seen(c[3], lo[0]), l.seen(c[2], lo[0]), l.seen(c[1], hi[0]), l.seen(c[0], hi[0]) };
                var area: f32 = 0;
                for (v, 0..) |p, k| {
                    const q = v[(k + 1) % 4];
                    area += p[0] * q[1] - q[0] * p[1];
                }
                // Down is down in the square: what goes round clockwise there is seen from outside.
                if (area <= 0) continue;
                // Square to the edge, and leaning with the bevel.
                const along = V{ c[1][0] - c[0][0], c[1][1] - c[0][1], 0 };
                const down = V{ c[3][0] - c[0][0], c[3][1] - c[0][1], lo[0] - hi[0] };
                const normal = mo.cross(along, down);
                const mid = l.place.point(.{ (c[0][0] + c[2][0]) / 2, (c[0][1] + c[2][1]) / 2, (hi[0] + lo[0]) / 2 });
                var o = Face{ .at = undefined, .n = 4, .color = l.shade(normal), .far = -mid[2] };
                o.at[0..4].* = v;
                l.faces[l.n] = o;
                l.n += 1;
            }
        }
    }

    /// The colour of a face that looks along `n`, which may have any length.
    fn shade(l: *const Lathe, n: V) zr.Pixel {
        const k = face_light;
        const w = l.place.dir(n);
        const u = w / @as(V, @splat(@sqrt(mo.dot(w, w))));
        const sun = std.math.clamp((mo.dot(u, k.sun) + 0.12) / 1.12, 0, 1);
        const plain = 1 - @min(1, l.pose.solid);
        const back = V{ 1, 1, 1 } + (V{ 0.1, 0.24, 0.5 } - V{ 1, 1, 1 }) * @as(V, @splat(0.9 * l.back));
        const c = (k.sun_color * @as(V, @splat(sun)) + k.ground + (k.sky - k.ground) * @as(V, @splat(0.5 + 0.5 * u[1]))) * back + @as(V, @splat(4 * plain * plain));
        var o: u32 = 0xff;
        inline for (0..3) |i| {
            const x = c[i];
            const y = std.math.clamp((x * (x * 2.51 + 0.03)) / (x * (x * 2.43 + 0.59) + 0.14), 0, 1);
            o = o << 8 | @as(u32, @intFromFloat(std.math.pow(f32, y, 1.0 / 2.2) * 255 + 0.5));
        }
        return o;
    }
};
