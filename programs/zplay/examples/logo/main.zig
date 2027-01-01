//! The moving Z of the login screen, drawn by the engine: three pieces with depth and a bevel, and beside them the
//! login box. One moment to a PNG, several to a sheet, or a whole attempt as raw frames for an encoder:
//!
//!     zplay-logo IDEA png OUT.png SECONDS [right|wrong ANSWERED]
//!     zplay-logo IDEA sheet OUT.png [right|wrong ANSWERED]
//! With --flat the Z is drawn without the engine, as a login screen would; --light is the theme by day, --less what
//! those see who want no motion, and --screen W H another size than 1280 by 800.
//!
//!     zplay-logo IDEA film          | ffmpeg -f rawvideo -pix_fmt bgra -s 1280x800 -r 30 -i - ...

const std = @import("std");
const zp = @import("zplay");
const zr = @import("zraster");
const bundled = @import("zfont_bundled");
const mo = @import("motion.zig");
const Glow = @import("glow.zig").Glow;
const shape = @import("shape.zig");
const Flat = @import("flat.zig").Flat;
const room = @import("room.zig");
const m = zp.math;
const v3 = m.v3;
const all = m.all;

/// The screen, and the square on it that the Z moves in; `main` sets them.
var width: u32 = 1280;
var height: u32 = 800;
var square: room.Square = undefined;
var side: u32 = 0;
const box_w = 360;
const box_h = 276;
/// The engine's picture has this many pixels for each of ours, across and down.
const fine = 2;
const deep = shape.deep;
const bevel = shape.bevel;
const hooks = shape.hooks;
const bar_out = shape.bar_out;
const bar_in = shape.bar_in;
/// The quads that fill a hook, by its corners.
const hook_quads = [_][4]usize{ .{ 0, 1, 2, 3 }, .{ 0, 3, 4, 7 }, .{ 4, 5, 6, 7 } };

/// In the engine a unit is a hundred of the drawing's.
fn corner(pts: []const [2]f32, i: usize, by: f32) [2]f32 {
    const c = shape.corner(pts, i, by);
    return .{ c[0] / 100, c[1] / 100 };
}

const Solid = struct {
    b: *zp.mesh.Builder,

    fn face(s: Solid, q: [4]m.V) !void {
        const n = m.normalize(m.cross(q[1] - q[0], q[2] - q[0]));
        const first: u32 = @intCast(s.b.verts.items.len);
        for (q) |p| try s.b.verts.append(s.b.gpa, .{ .at = .{ p[0], p[1], p[2] }, .normal = .{ n[0], n[1], n[2] }, .color = 0x60ffffff });
        for ([2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }) |t| try s.b.tris.append(s.b.gpa, .{ first + t[0], first + t[1], first + t[2] });
    }
    /// The wall along an outline with its bevels; `hole` if the solid is outside of it.
    fn wall(s: Solid, pts: []const [2]f32, hole: bool) !void {
        const d: f32 = deep / 100.0;
        const in: f32 = if (hole) -bevel else bevel;
        for (0..pts.len) |i| {
            const j = (i + 1) % pts.len;
            const a, const b = if (hole) .{ j, i } else .{ i, j };
            const levels = [4]struct { f32, f32 }{ .{ d, in }, .{ d - bevel / 100.0, 0 }, .{ bevel / 100.0 - d, 0 }, .{ -d, in } };
            for (levels[0..3], levels[1..]) |hi, lo| {
                const p = corner(pts, a, hi[1]);
                const q = corner(pts, b, hi[1]);
                const r = corner(pts, b, lo[1]);
                const t = corner(pts, a, lo[1]);
                try s.face(.{ v3(p[0], p[1], hi[0]), v3(q[0], q[1], hi[0]), v3(r[0], r[1], lo[0]), v3(t[0], t[1], lo[0]) });
            }
        }
    }
    /// Front and back.
    fn caps(s: Solid, q: [4][2]f32) !void {
        const d: f32 = deep / 100.0;
        try s.face(.{ v3(q[3][0], q[3][1], d), v3(q[2][0], q[2][1], d), v3(q[1][0], q[1][1], d), v3(q[0][0], q[0][1], d) });
        try s.face(.{ v3(q[0][0], q[0][1], -d), v3(q[1][0], q[1][1], -d), v3(q[2][0], q[2][1], -d), v3(q[3][0], q[3][1], -d) });
    }
};

fn build(gpa: std.mem.Allocator, meshes: *zp.Meshes) ![3]zp.MeshId {
    var b = zp.mesh.Builder{ .gpa = gpa };
    defer b.deinit();
    const s = Solid{ .b = &b };
    var ids: [3]zp.MeshId = undefined;
    for (hooks, [2]usize{ 0, 2 }) |h, to| {
        try s.wall(&h, false);
        for (hook_quads) |q| {
            var c: [4][2]f32 = undefined;
            for (&c, q) |*o, i| o.* = corner(&h, i, bevel);
            try s.caps(c);
        }
        ids[to] = try meshes.add(&b);
    }
    try s.wall(&bar_out, false);
    try s.wall(&bar_in, true);
    for (0..4) |i| {
        const j = (i + 1) % 4;
        try s.caps(.{ corner(&bar_out, i, bevel), corner(&bar_out, j, bevel), corner(&bar_in, j, -bevel), corner(&bar_in, i, -bevel) });
    }
    ids[1] = try meshes.add(&b);
    return ids;
}

const Theme = struct { ground: [4]u24, stops: [4]f32, face: u24, gain: f32, glow: u24, card: u32, edge: u32, field: u32, field_edge: u32, ink: u32, ink2: u32, accent: u32, on_accent: u32, danger: u32 };
const dark = Theme{ .ground = .{ 0x1a2c44, 0x111d33, 0x0b1222, 0x080c18 }, .stops = .{ 0, 0.34, 0.68, 1 }, .face = 0xffffff, .gain = 1, .glow = 0x78beff, .card = 0xff131a26, .edge = 0xff33435a, .field = 0xff1a2432, .field_edge = 0xff4a5b73, .ink = 0xffeef4fb, .ink2 = 0xffa9b8cc, .accent = 0xff62c0f5, .on_accent = 0xff0c1626, .danger = 0xffff9a8f };
const light = Theme{ .ground = .{ 0xfbfdff, 0xe3edf9, 0xc6d7ec, 0xadc3df }, .stops = .{ 0, 0.34, 0.68, 1 }, .face = 0x1d5fa8, .gain = 0.3, .glow = 0x4f9be6, .card = 0xffffffff, .edge = 0xffd0d9e5, .field = 0xffffffff, .field_edge = 0xff738299, .ink = 0xff16202e, .ink2 = 0xff4c5a6e, .accent = 0xff0b67b2, .on_accent = 0xffffffff, .danger = 0xffb91c1c };

fn bytes(c: u24) m.V {
    return zp.color.bytes(c) * all(255);
}

const Says = enum { nothing, checking, welcome, no };

const Studio = struct {
    gpa: std.mem.Allocator,
    meshes: zp.Meshes,
    ids: [3]zp.MeshId,
    scene: zp.Scene,
    soft: zp.Soft,
    ui: zp.Ui,
    theme: Theme,
    big: zr.Surface,
    cover: []u8,
    color: []m.V,
    glow: Glow,
    grounds: [4]zr.Surface,
    out: zr.Surface,
    /// Draws the Z without the engine, if set.
    flat: ?Flat = null,

    fn init(s: *Studio, gpa: std.mem.Allocator, pool: *zp.Pool, fonts: *zp.Fonts, theme: Theme) !void {
        const n = @max(side, 4);
        s.* = .{ .gpa = gpa, .meshes = .{ .gpa = gpa }, .ids = undefined, .scene = undefined, .soft = .init(gpa, pool), .ui = try .init(gpa, fonts, 512), .theme = theme, .big = try .init(gpa, n * fine, n * fine), .cover = try gpa.alloc(u8, n * n), .color = try gpa.alloc(m.V, n * n), .glow = try .init(gpa, n, n), .grounds = undefined, .out = try .init(gpa, width, height) };
        s.ids = try build(gpa, &s.meshes);
        s.scene = try .init(gpa, &s.meshes, 8);
        for (&s.grounds, 0..) |*g, i| g.* = try s.ground(@fromBackingInt(@intCast(i)));
    }

    /// Everything but the Z.
    fn ground(s: *Studio, says: Says) !zr.Surface {
        const t = s.theme;
        const o = try zr.Surface.init(s.gpa, width, height);
        // The engine's flat layer goes over an empty scene; its colours are told from the scene's by drawing twice.
        const u = &s.ui;
        u.begin();
        const x = @as(f32, @floatFromInt((width -| box_w) / 2));
        const y = @as(f32, @floatFromInt((height -| box_h) / 2));
        u.panel(.{ .x = x, .y = y, .w = box_w, .h = box_h }, 10, t.edge);
        u.panel(.{ .x = x + 1, .y = y + 1, .w = box_w - 2, .h = box_h - 2 }, 9, t.card);
        _ = u.text(.bold, 24, x + 24, y + 46, .left, t.ink, "Zigix");
        for ([2]f32{ y + 64, y + 116 }) |fy| {
            u.panel(.{ .x = x + 24, .y = fy, .w = 312, .h = 40 }, 6, t.field_edge);
            u.panel(.{ .x = x + 25, .y = fy + 1, .w = 310, .h = 38 }, 5, t.field);
        }
        _ = u.text(.text, 15, x + 37, y + 89, .left, t.ink, "user");
        if (says == .nothing) {
            for (0..9) |i| u.dot(x + 41 + 10 * @as(f32, @floatFromInt(i)), y + 136, 3, t.ink);
        } else _ = u.text(.text, 15, x + 37, y + 141, .left, t.ink2, "Password");
        u.panel(.{ .x = x + 24, .y = y + 168, .w = 312, .h = 44 }, 6, t.accent);
        _ = u.text(.bold, 15, x + 180, y + 195, .center, t.on_accent, "Sign in");
        _ = u.text(.text, 14, x + 24, y + 243, .left, if (says == .no) t.danger else t.ink2, switch (says) {
            .nothing => "",
            .checking => "Checking",
            .welcome => "Welcome",
            .no => "That name and password do not match.",
        });
        const e = &s.scene;
        e.begin();
        e.light.sun_color = all(0);
        var twice: [2]zr.Surface = .{ try .init(s.gpa, width, height), try .init(s.gpa, width, height) };
        for (&twice, [2]f32{ 0, 1000 }) |q, k| {
            e.light.zenith = all(k);
            e.light.horizon = all(k);
            try s.soft.draw(e, u, q);
        }
        const mx = @as(f32, @floatFromInt(width)) / 2;
        const my = @as(f32, @floatFromInt(height)) / 2;
        const far = @sqrt(mx * mx + my * my);
        for (0..height) |j| for (0..width) |i| {
            const dx = @as(f32, @floatFromInt(i)) + 0.5 - mx;
            const dy = @as(f32, @floatFromInt(j)) + 0.5 - my;
            const d = @sqrt(dx * dx + dy * dy) / far;
            var k: usize = 0;
            while (k < 2 and d > t.stops[k + 1]) k += 1;
            const c = m.mix(bytes(t.ground[k]), bytes(t.ground[k + 1]), (d - t.stops[k]) / (t.stops[k + 1] - t.stops[k]));
            const on_black = bytes(@truncate(twice[0].get(@intCast(i), @intCast(j))));
            const on_white = bytes(@truncate(twice[1].get(@intCast(i), @intCast(j))));
            o.set(@intCast(i), @intCast(j), pack(on_black + c * (on_white - on_black) / all(255)));
        };
        for (&twice) |*q| q.deinit(s.gpa);
        return o;
    }

    /// The pieces alone, as the engine draws them, into `color` and `cover`.
    fn pieces(s: *Studio, p: mo.Pose) !void {
        const e = &s.scene;
        const face = zp.color.decode(zp.color.bytes(s.theme.face));
        for ([2]bool{ true, false }) |mask| {
            e.begin();
            e.camera = .{ .eye = v3(0, 0, 32), .target = all(0), .fov = 2 * std.math.atan(@as(f32, @floatFromInt(side)) / square.unit() / 100 / 2 / 32.0), .near = 1 };
            e.light = .{ .sun = v3(-0.5, 0.65, 0.75), .sun_color = v3(2.6, 2.7, 2.8), .sky = v3(0.5, 0.75, 1.1), .ground = v3(0.07, 0.13, 0.28), .zenith = all(0), .horizon = all(0), .haze = 0, .shadow_reach = 8 };
            if (mask) e.light.sun_color = all(0);
            const shade = (1 - 0.95 * p.dim) * s.theme.gain;
            e.light.sun_color *= all(shade);
            e.light.sky *= all(shade);
            e.light.ground *= all(shade);
            if (p.dim > 0 and !mask) for (0..2) |i| {
                const a = p.lamp + std.math.pi * @as(f32, @floatFromInt(i));
                e.lamp(.{ .at = .{ @cos(a) * 4.2, @sin(a) * 4.2, 2.2 }, .reach = 6.5, .color = .{ 5 * p.dim, 7 * p.dim, 9 * p.dim } });
            };
            for (s.ids, p.piece, 0..) |id, q, i| {
                const thick = @max(p.solid, 0.002);
                const at = zp.Placement{ .x = v3(q.x[0], q.x[1], q.x[2]), .y = v3(q.y[0], q.y[1], q.y[2]), .z = v3(q.z[0], q.z[1], q.z[2]) * all(thick), .at = v3(q.at[0], q.at[1], q.at[2]) / all(100) };
                const plain = (1 - @min(1, p.solid)) * (1 - p.dim);
                const back = m.mix(all(1), v3(0.1, 0.24, 0.5), 0.9 * mo.far(p, i));
                e.add(id, at, if (mask) .{ .lit = false, .tint = all(1000) } else .{ .casts = false, .tint = face * back, .glow = face * all(@as(f32, if (s.theme.gain == 1) 4 else 0.1) * plain * plain) });
            }
            // The engine leaves a light of the sun in the sky, far from white.
            try s.soft.draw(e, null, s.big);
            for (0..side) |y| for (0..side) |x| {
                var sum: m.V = all(0);
                for (0..fine) |j| for (0..fine) |i| {
                    sum += bytes(@truncate(s.big.get(@intCast(x * fine + i), @intCast(y * fine + j))));
                };
                sum /= all(fine * fine);
                if (mask) s.cover[y * side + x] = @intFromFloat(@min(255, sum[1])) else s.color[y * side + x] = sum;
            };
        }
    }

    fn frame(s: *Studio, p: mo.Pose, says: Says) !void {
        const from = s.grounds[@backingInt(says)];
        @memcpy(s.out.pixels, from.pixels);
        if (side == 0) return;
        const left: usize = @intCast(square.x);
        const top: usize = @intCast(square.y);
        if (s.flat) |*f| {
            const at = try zr.Surface.fromSlice(s.out.pixels[top * width + left ..], side, side, width);
            return f.draw(p, at, at);
        }
        try s.pieces(p);
        s.glow.take(s.cover, side, side, side, room.glowReach(side), p.wide > 0);
        const tint = m.mix(bytes(s.theme.glow), bytes(0xff6a5c), p.red);
        var shine_all: [2048]f32 = undefined;
        const shine = shine_all[0..side];
        for (0..side) |y| for (0..side) |x| {
            if (x == 0) {
                s.glow.row(s.glow.near, y, 0.55 * p.glow, shine, false);
                if (p.wide > 0) s.glow.row(s.glow.wide, y, 1.1 * p.wide, shine, true);
            }
            const i = y * side + x;
            const a = @min(1, shine[x]);
            const to = &s.out.pixels[(y + top) * width + x + left];
            const under = m.mix(bytes(@truncate(to.*)), tint, a * edge(x) * edge(y));
            to.* = pack(s.sun(i) + under * all(1 - @as(f32, @floatFromInt(s.cover[i])) / 255));
        };
    }
    /// What the engine drew there, without the sun's trace in an empty sky.
    fn sun(s: *const Studio, i: usize) m.V {
        return if (s.cover[i] == 0) all(0) else s.color[i];
    }
    /// The light is gone before the square ends.
    fn edge(x: usize) f32 {
        return room.fade(side, x);
    }
};

fn pack(c: m.V) u32 {
    const q: @Vector(4, u32) = @intFromFloat(@min(@max(c, all(0)), all(255)) + all(0.5));
    return 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
}

fn save(gpa: std.mem.Allocator, io: std.Io, path: []const u8, s: zr.Surface) !void {
    const png = try zp.zwin.png.encode(gpa, s);
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
}

fn words(a: mo.Motion, now: f32) Says {
    if (now < a.began) return .nothing;
    const q = a.answered orelse return .checking;
    if (now < q.at) return .checking;
    return if (q.what == .right) .welcome else .no;
}
fn look(s: *Studio, a: mo.Motion, now: f32) !void {
    try s.frame(if (now < a.began) .{} else a.at(now), words(a, now));
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var args = init.args.iterate();
    _ = args.skip();
    const idea = std.meta.stringToEnum(mo.Idea, args.next() orelse return error.Usage) orelse return error.NoSuchIdea;
    const what = args.next() orelse return error.Usage;
    var theme = dark;
    var less = false;
    var flat = false;
    var rest: [4][]const u8 = undefined;
    var n: usize = 0;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--light")) theme = light else if (std.mem.eql(u8, a, "--less")) less = true else if (std.mem.eql(u8, a, "--flat")) flat = true else if (std.mem.eql(u8, a, "--screen")) {
            width = try std.fmt.parseInt(u32, args.next() orelse return error.Usage, 10);
            height = try std.fmt.parseInt(u32, args.next() orelse return error.Usage, 10);
        } else if (n < 4) {
            rest[n] = a;
            n += 1;
        }
    }
    if (room.place(width, height, box_w, box_h)) |q| {
        square = q;
        side = q.side;
    }
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 5);
    defer pool.deinit();
    var fonts = try zp.Fonts.init(gpa, bundled.inter_regular, bundled.inter_regular, bundled.inter_regular);
    var s: Studio = undefined;
    try s.init(gpa, &pool, &fonts, theme);
    if (flat and side > 0) s.flat = try .init(gpa, side);

    var a = mo.Motion{ .idea = idea, .less = less, .began = 0 };
    if (std.mem.eql(u8, what, "png")) {
        if (n == 4) a.answered = .{ .what = std.meta.stringToEnum(mo.Answer, rest[2]) orelse return error.Usage, .at = try std.fmt.parseFloat(f32, rest[3]) };
        try look(&s, a, try std.fmt.parseFloat(f32, rest[1]));
        try save(gpa, io, rest[0], s.out);
    } else if (std.mem.eql(u8, what, "sheet")) {
        // Six across, four down: waiting above, then the answer, from a tenth of a second before it.
        if (n == 3) a.answered = .{ .what = std.meta.stringToEnum(mo.Answer, rest[1]) orelse return error.Usage, .at = try std.fmt.parseFloat(f32, rest[2]) };
        if (side == 0) return error.NoRoom;
        const sheet = try zr.Surface.init(gpa, 6 * side, 4 * side);
        for (0..24) |i| {
            const f: f32 = @floatFromInt(i);
            const t = if (a.answered) |q| q.at - 0.1 + f * 0.1 else f * 0.1;
            try look(&s, a, t);
            for (0..side) |y| @memcpy(sheet.row(@intCast(i / 6 * side + y))[i % 6 * side ..][0..side], s.out.row(@intCast(@as(usize, @intCast(square.y)) + y))[@intCast(square.x)..][0..side]);
        }
        try save(gpa, io, rest[0], sheet);
    } else if (std.mem.eql(u8, what, "film")) {
        // Right after a second, right after nearly three, then wrong.
        var file = std.Io.File.stdout();
        for ([_]struct { mo.Answer, f32 }{ .{ .right, 1.0 }, .{ .wrong, 1.3 }, .{ .right, 3.4 } }) |take| {
            a.answered = .{ .what = take[0], .at = take[1] };
            var i: usize = 0;
            while (true) : (i += 1) {
                const now = @as(f32, @floatFromInt(i)) / 30 - 0.7;
                try look(&s, a, now);
                try file.writeStreamingAll(io, std.mem.sliceAsBytes(s.out.pixels));
                if (now > take[1] + 2.5) break;
            }
        }
    } else return error.Usage;
}
