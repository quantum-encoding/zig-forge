//! Draws a `Scene` without a GPU, on the tile rasterizer. It is the reference the Metal renderer
//! is tested against, and what a machine without Metal gets. Ambient occlusion, bloom and the
//! vignette are not here.

const std = @import("std");
const zr = @import("zraster");
const m = @import("math.zig");
const color = @import("color.zig");
const sc = @import("scene.zig");
const gr = @import("grid.zig");
const ui = @import("ui.zig");
const raster = @import("raster.zig");
const Pool = @import("pool.zig").Pool;
const view = @import("view.zig");
const texture = @import("texture.zig");
const glb = @import("glb.zig");
const V = m.V;
const all = m.all;
const v3 = m.v3;
const dot = m.dot;

const Screen = raster.Raster(4);
const Shadow = raster.Raster(1);

/// What a corner of a placed triangle carries besides its position.
const Corner = struct { normal: V, color: V, uv: V };
const Placed = struct { inst: u32 };

pub const Soft = struct {
    gpa: std.mem.Allocator,
    pool: *Pool,
    screen: Screen,
    layer: Screen,
    shadow: Shadow,
    verts: std.ArrayList(V) = .empty,
    corners: std.ArrayList(Corner) = .empty,
    tris: std.ArrayList([3]u32) = .empty,
    owner: std.ArrayList(Placed) = .empty,
    light: []V = &.{},

    pub fn init(gpa: std.mem.Allocator, pool: *Pool) Soft {
        return .{ .gpa = gpa, .pool = pool, .screen = .{ .gpa = gpa }, .layer = .{ .gpa = gpa }, .shadow = .{ .gpa = gpa } };
    }
    pub fn deinit(s: *Soft) void {
        s.screen.deinit();
        s.layer.deinit();
        s.shadow.deinit();
        s.verts.deinit(s.gpa);
        s.corners.deinit(s.gpa);
        s.tris.deinit(s.gpa);
        s.owner.deinit(s.gpa);
        s.gpa.free(s.light);
    }

    fn unrow(q: *const sc.Rows) m.Placement {
        return .{ .x = .{ q[0][0], q[1][0], q[2][0], 0 }, .y = .{ q[0][1], q[1][1], q[2][1], 0 }, .z = .{ q[0][2], q[1][2], q[2][2], 0 }, .at = .{ q[0][3], q[1][3], q[2][3], 0 } };
    }
    /// Where the joints a vertex follows take it.
    fn joined(scene: *const sc.Scene, first: u32, e: *const glb.Extra) m.Placement {
        var o = m.Placement{ .x = all(0), .y = all(0), .z = all(0), .at = all(0) };
        for (e.joints, e.weights) |j, w| if (w > 0) {
            const q = unrow(&scene.joints[first + j]);
            const k = all(@as(f32, @floatFromInt(w)) / 65535);
            inline for (.{ "x", "y", "z", "at" }) |f| @field(o, f) += @field(q, f) * k;
        };
        return o;
    }

    fn collect(s: *Soft, scene: *const sc.Scene, which: anytype) !void {
        s.verts.clearRetainingCapacity();
        s.corners.clearRetainingCapacity();
        s.tris.clearRetainingCapacity();
        s.owner.clearRetainingCapacity();
        for (scene.items[0..scene.n], 0..) |*it, i| if (which.take(it, i)) {
            const r = scene.meshes.ranges.items[@intFromEnum(it.mesh)];
            const at = unrow(&it.inst.rows);
            const first: u32 = @intCast(s.verts.items.len);
            for (scene.meshes.verts.items[r.vert..][0..r.verts], 0..) |v, i_v| {
                const e = if (r.skin) |k| scene.meshes.extras.items[k.extra + i_v] else glb.Extra{};
                const q = if (it.inst.flags & sc.flag_jointed != 0) at.mul(joined(scene, it.inst.flags >> sc.joint_shift, &e)) else at;
                try s.verts.append(s.gpa, q.point(v3(v.at[0], v.at[1], v.at[2])));
                const n = v3(v.normal[0], v.normal[1], v.normal[2]);
                // Unnormalized, as the vertex shader passes it on.
                const k = m.cross(q.y, q.z) * all(n[0]) + m.cross(q.z, q.x) * all(n[1]) + m.cross(q.x, q.y) * all(n[2]);
                var c = color.decode(color.bytes(@truncate(v.color)));
                c[3] = @as(f32, @floatFromInt(v.color >> 24)) / 255;
                try s.corners.append(s.gpa, .{ .normal = k, .color = c, .uv = v3(e.uv[0], e.uv[1], 0) });
            }
            for (scene.meshes.tris.items[r.tri..][0..r.tris]) |t| {
                try s.tris.append(s.gpa, .{ first + t[0], first + t[1], first + t[2] });
                try s.owner.append(s.gpa, .{ .inst = @intCast(i) });
            }
        };
    }

    pub fn draw(s: *Soft, scene: *const sc.Scene, flat: ?*const ui.Ui, out: zr.Surface) !void {
        const w = out.width;
        const h = out.height;
        const v = view.View.of(scene, w, h);
        s.light = try s.gpa.realloc(s.light, @as(usize, w) * h);
        const lens = raster.Lens{ .right = v.right, .up = v.up, .forward = v.forward, .origin = v.eye, .focal = v.lens[3], .cx = @as(f32, @floatFromInt(w)) / 2, .cy = @as(f32, @floatFromInt(h)) / 2, .perspective = true, .near = v.lens[2] };

        try s.shadow.resize(view.shadow_size, view.shadow_size);
        try s.collect(scene, struct {
            fn take(_: @This(), it: *const sc.Item, _: usize) bool {
                return it.casts;
            }
        }{});
        const half: f32 = view.shadow_size / 2;
        try s.shadow.begin(s.pool, .{ .right = v.sun_right, .up = v.sun_up, .forward = v.sun_forward, .origin = v.sun_eye, .focal = v.sun_lens[0] * half, .cx = half, .cy = half, .perspective = false, .near = 0, .far = 1 / v.sun_lens[1] }, s.verts.items, s.tris.items);
        s.pool.run(s.shadow.tiles(), &s.shadow, Shadow.fill);

        try s.collect(scene, struct {
            fn take(_: @This(), it: *const sc.Item, _: usize) bool {
                return it.blend == .solid;
            }
        }{});
        try s.screen.resize(w, h);
        try s.screen.begin(s.pool, lens, s.verts.items, s.tris.items);
        s.pool.run(s.screen.tiles(), &s.screen, Screen.fill);
        const job = Job{ .s = s, .scene = scene, .v = &v, .w = w, .h = h };
        s.pool.run(h, job, solidRow);

        // Glass and light go over one at a time, in order.
        for ([_]sc.Blend{ .glass, .light }) |kind| for (scene.items[0..scene.n], 0..) |*it, i| if (it.blend == kind) {
            try s.collect(scene, struct {
                i: usize,
                fn take(k: @This(), _: *const sc.Item, j: usize) bool {
                    return j == k.i;
                }
            }{ .i = i });
            try s.layer.resize(w, h);
            try s.layer.begin(s.pool, lens, s.verts.items, s.tris.items);
            s.pool.run(s.layer.tiles(), &s.layer, Screen.fill);
            s.pool.run(h, job, layerRow);
        };

        const Finish = struct { s: *Soft, v: *const view.View, out: zr.Surface };
        s.pool.run(h, Finish{ .s = s, .v = &v, .out = out }, struct {
            fn go(j: Finish, y: usize) void {
                for (j.out.row(@intCast(y)), j.s.light[y * j.out.width ..][0..j.out.width]) |*o, c| o.* = develop(c * all(j.v.haze[3]));
            }
        }.go);
        if (flat) |f| drawFlat(f, out);
    }

    const Job = struct { s: *Soft, scene: *const sc.Scene, v: *const view.View, w: usize, h: usize };

    fn solidRow(j: Job, y: usize) void {
        for (0..j.w) |x| {
            const i = j.s.screen.at(x, y);
            var sum: V = all(0);
            for (0..4) |k| {
                // A triangle that several samples see is shaded once.
                const id = j.s.screen.ids[i + k];
                if (std.mem.indexOfScalar(u32, j.s.screen.ids[i..][0..k], id) != null) continue;
                var n: f32 = 0;
                for (j.s.screen.ids[i..][0..4]) |q| n += @floatFromInt(@intFromBool(q == id));
                sum += (if (id == raster.none) sky(j.v, direction(j, x, y)) else pixel(j, id, x, y)) * all(n / 4);
            }
            j.s.light[y * j.w + x] = sum;
        }
    }

    fn layerRow(j: Job, y: usize) void {
        for (0..j.w) |x| {
            const i = j.s.layer.at(x, y);
            // Every sample goes over the same ground, not over the one before.
            const under = j.s.light[y * j.w + x];
            for (0..4) |k| {
                const id = j.s.layer.ids[i + k];
                if (id == raster.none or j.s.layer.depth[i + k] <= j.s.screen.depth[i + k]) continue;
                const o = &j.s.light[y * j.w + x];
                const p = corner(j, id, x, y);
                const it = &j.scene.items[j.s.owner.items[id].inst];
                if (it.blend == .light) {
                    const c = @max(0, dot(m.normalize(p.normal), m.normalize(@as(V, j.v.eye) - p.at)));
                    o.* += (p.color * rgb(it.inst.tint) + rgb3(it.inst.glow) + p.glow) * all(it.inst.tint[3] * p.alpha * c * @sqrt(c) / 4);
                } else {
                    const c = surface(j, &it.inst, p);
                    o.* += (c - under) * all(c[3] / 4);
                }
            }
        }
    }

    const Point = struct {
        at: V,
        normal: V,
        /// Gloss last.
        color: V,
        metal: f32 = 0,
        /// How much of the sky the occlusion map leaves.
        open: f32 = 1,
        alpha: f32 = 1,
        glow: V = all(0),
    };

    fn pixel(j: Job, id: u32, x: usize, y: usize) V {
        return surface(j, &j.scene.items[j.s.owner.items[id].inst].inst, corner(j, id, x, y));
    }

    inline fn direction(j: Job, x: usize, y: usize) V {
        const v = j.v;
        const px = ((@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(j.w)) * 2 - 1) / v.lens[0];
        const py = (1 - (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(j.h)) * 2) / v.lens[1];
        return @as(V, v.forward) + @as(V, v.right) * all(px) + @as(V, v.up) * all(py);
    }

    /// The point of triangle `id` in the middle of a pixel, its corners' values blended there.
    fn corner(j: Job, id: u32, x: usize, y: usize) Point {
        const s = j.s;
        const t = s.tris.items[id];
        const a = s.verts.items[t[0]];
        const e1 = s.verts.items[t[1]] - a;
        const e2 = s.verts.items[t[2]] - a;
        const b1, const b2 = blend(j, a, e1, e2, x, y);
        const b0 = 1 - b1 - b2;
        const c = [3]Corner{ s.corners.items[t[0]], s.corners.items[t[1]], s.corners.items[t[2]] };
        var p = Point{
            .at = a + e1 * all(b1) + e2 * all(b2),
            .normal = c[0].normal * all(b0) + c[1].normal * all(b1) + c[2].normal * all(b2),
            .color = c[0].color * all(b0) + c[1].color * all(b1) + c[2].color * all(b2),
        };
        const it = &j.scene.items[s.owner.items[id].inst];
        const skin = j.scene.meshes.ranges.items[@intFromEnum(it.mesh)].skin orelse {
            if (it.inst.flags & sc.flag_unlit != 0 or it.blend == .light) p.alpha = p.color[3];
            return p;
        };
        const d1 = c[1].uv - c[0].uv;
        const d2 = c[2].uv - c[0].uv;
        const uv = c[0].uv + d1 * all(b1) + d2 * all(b2);
        // How far the pictures move from one pixel to the next.
        const r1, const r2 = blend(j, a, e1, e2, x + 1, y);
        const l1, const l2 = blend(j, a, e1, e2, x, y + 1);
        const right = d1 * all(r1 - b1) + d2 * all(r2 - b2);
        const down = d1 * all(l1 - b1) + d2 * all(l2 - b2);
        const mat = &j.scene.meshes.materials.items[skin.material];
        dress(j.scene.meshes, mat, &p, .{ uv[0], uv[1] }, right, down, .{ e1, e2 }, .{ d1, d2 });
        return p;
    }
    /// How much of a triangle's second and third corner is under the middle of a pixel. At an
    /// edge that may lie a little outside it, as it does for the GPU.
    inline fn blend(j: Job, a: V, e1: V, e2: V, x: usize, y: usize) [2]f32 {
        const d = direction(j, x, y);
        const q = m.cross(d, e2);
        const inv = 1 / dot(e1, q);
        const from = @as(V, j.v.eye) - a;
        return .{ dot(from, q) * inv, dot(d, m.cross(from, e1)) * inv };
    }

    /// `dressed` in shaders.metal.
    fn dress(meshes: *const sc.Meshes, mat: *const texture.Material, p: *Point, uv: [2]f32, right: V, down: V, e: [2]V, d: [2]V) void {
        const Kind = texture.Material.Kind;
        const read = struct {
            meshes: *const sc.Meshes,
            mat: *const texture.Material,
            uv: [2]f32,
            right: V,
            down: V,

            fn map(r: @This(), k: Kind) ?V {
                const slot = r.mat.maps[@intFromEnum(k)] orelse return null;
                const t = &r.meshes.textures.items[@intFromEnum(slot.id)];
                const size = v3(@floatFromInt(t.w), @floatFromInt(t.h), 0);
                const step = @max(m.length(r.right * size), m.length(r.down * size));
                return t.sample(r.uv, @log2(@max(step, 1e-9)), slot.wrap);
            }
        }{ .meshes = meshes, .mat = mat, .uv = uv, .right = right, .down = down };
        const n = &mat.numbers;
        var base = @as(V, n.base) * p.color;
        if (read.map(.base)) |c| base *= c;
        var rough = n.rough;
        p.metal = n.metal;
        if (read.map(.rough)) |c| {
            rough *= c[1];
            p.metal *= c[2];
        }
        if (read.map(.occlude)) |c| p.open = m.lerp(1, c[0], n.occlude);
        p.glow = rgb3(n.emissive);
        if (read.map(.emissive)) |c| p.glow *= rgb(c);
        p.normal = m.normalize(p.normal);
        if (read.map(.normal)) |c| {
            const q = c * all(2) - all(1);
            const a = m.cross(e[1], p.normal);
            const b = m.cross(p.normal, e[0]);
            const x = a * all(d[0][0]) + b * all(d[1][0]);
            const y = a * all(d[0][1]) + b * all(d[1][1]);
            const big = @max(dot(x, x), dot(y, y));
            if (big > 0) {
                const k = n.bend / @sqrt(big);
                p.normal = m.normalize(x * all(q[0] * k) - y * all(q[1] * k) + p.normal * all(q[2]));
            }
        }
        p.alpha = base[3];
        p.color = .{ base[0], base[1], base[2], 1 - rough };
    }

    fn drawFlat(u: *const ui.Ui, out: zr.Surface) void {
        for (u.quads[0..u.n]) |*q| {
            const x0: usize = @intFromFloat(std.math.clamp(@floor(q.box[0]), 0, @as(f32, @floatFromInt(out.width))));
            const x1: usize = @intFromFloat(std.math.clamp(@ceil(q.box[2]), 0, @as(f32, @floatFromInt(out.width))));
            const y0: usize = @intFromFloat(std.math.clamp(@floor(q.box[1]), 0, @as(f32, @floatFromInt(out.height))));
            const y1: usize = @intFromFloat(std.math.clamp(@ceil(q.box[3]), 0, @as(f32, @floatFromInt(out.height))));
            const w = q.box[2] - q.box[0];
            const h = q.box[3] - q.box[1];
            for (y0..y1) |y| for (x0..x1) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5 - q.box[0];
                const py = @as(f32, @floatFromInt(y)) + 0.5 - q.box[1];
                if (px < 0 or py < 0 or px >= w or py >= h) continue;
                const cover = if (q.kind == 1) glyph(u, q, px, py) else shape(q, px, py, w, h);
                if (cover <= 0) continue;
                const t = py / h;
                var a = m.lerp(@floatFromInt(q.top >> 24), @floatFromInt(q.bottom >> 24), t) / 255 * cover;
                var c = m.mix(color.bytes(@truncate(q.top)), color.bytes(@truncate(q.bottom)), t);
                if (q.kind == 2) {
                    const s = stamp(u.sheet orelse continue, q, px / w, t);
                    a *= s[3];
                    c *= s;
                }
                const old = color.bytes(@truncate(out.get(@intCast(x), @intCast(y))));
                out.set(@intCast(x), @intCast(y), pack(m.mix(old, c, a)));
            };
        }
    }
    /// The sheet's colour and strength at a part of the way across and down a quad.
    fn stamp(s: *const ui.Sheet, q: *const ui.Quad, fx: f32, fy: f32) V {
        const x = std.math.clamp(m.lerp(q.uv[0], q.uv[2], fx), q.uv[0] + 0.5, q.uv[2] - 0.5) - 0.5;
        const y = std.math.clamp(m.lerp(q.uv[1], q.uv[3], fy), q.uv[1] + 0.5, q.uv[3] - 0.5) - 0.5;
        const at = struct {
            fn f(k: *const ui.Sheet, a: f32, b: f32) V {
                const i: usize = @intFromFloat(std.math.clamp(a, 0, @as(f32, @floatFromInt(k.w - 1))));
                const j: usize = @intFromFloat(std.math.clamp(b, 0, @as(f32, @floatFromInt(k.h - 1))));
                const p = k.pixels[j * k.w + i];
                var o = color.bytes(@truncate(p));
                o[3] = @as(f32, @floatFromInt(p >> 24)) / 255;
                return o;
            }
        }.f;
        const i = @floor(x);
        const j = @floor(y);
        return m.mix(m.mix(at(s, i, j), at(s, i + 1, j), x - i), m.mix(at(s, i, j + 1), at(s, i + 1, j + 1), x - i), y - j);
    }
    fn glyph(u: *const ui.Ui, q: *const ui.Quad, px: f32, py: f32) f32 {
        const tx: usize = @intFromFloat(q.uv[0] + px);
        const ty: usize = @intFromFloat(q.uv[1] + py);
        const page: u16 = @intCast(ty / ui.atlas_size);
        return @as(f32, @floatFromInt(u.fonts.cache.atlas.pageData(page)[(ty % ui.atlas_size) * ui.atlas_size + tx])) / 255;
    }
    fn shape(q: *const ui.Quad, px: f32, py: f32, w: f32, h: f32) f32 {
        const dx = @abs(px - w / 2) - (w / 2 - q.soft) + q.radius;
        const dy = @abs(py - h / 2) - (h / 2 - q.soft) + q.radius;
        const ox = @max(dx, 0);
        const oy = @max(dy, 0);
        const d = @sqrt(ox * ox + oy * oy) + @min(@max(dx, dy), 0) - q.radius;
        if (q.soft > 0) return 1 - m.smooth(-q.soft, q.soft, d);
        const c = std.math.clamp(0.5 - d, 0, 1);
        return if (q.ring > 0) c - std.math.clamp(0.5 - (d + q.ring), 0, 1) else c;
    }

    // ---- shading, as in shaders.metal

    fn rgb(a: [4]f32) V {
        return .{ a[0], a[1], a[2], 0 };
    }
    fn rgb3(a: [3]f32) V {
        return .{ a[0], a[1], a[2], 0 };
    }

    fn surface(j: Job, inst: *const sc.Instance, p: Point) V {
        const v = j.v;
        const gloss = p.color[3];
        var base = p.color * rgb(inst.tint);
        const n = m.normalize(p.normal);
        const to_eye = m.normalize(@as(V, v.eye) - p.at);
        if (inst.flags & sc.flag_unlit != 0) {
            var c = base + rgb3(inst.glow) + p.glow;
            c[3] = inst.tint[3] * p.alpha;
            return c;
        }
        if (inst.flags & sc.flag_board != 0) base *= all(0.9 + 0.2 * noise(p.at[0] * 2.3, p.at[2] * 2.3) * (0.6 + 0.4 * noise(p.at[0] * 11, p.at[2] * 11)));

        const toward: V = v.sun;
        var sun = std.math.clamp((dot(n, toward) + 0.12) / 1.12, 0, 1);
        if (sun > 0) sun *= sunlight(j, p.at, n);
        if (v.haze[2] > 0) sun *= 1 - v.haze[2] * m.smooth(0.42, 0.68, noise(p.at[0] * 0.16 + v.effects[3] * 0.09, p.at[2] * 0.16 + v.effects[3] * 0.05));
        const sun_color = rgb(v.sun_color);
        var light = sun_color * all(sun) + m.mix(rgb(v.ground), rgb(v.sky), 0.5 + 0.5 * n[1]) * all(p.open);
        for (v.lamps) |l| {
            const to = v3(l.at[0], l.at[1], l.at[2]) - p.at;
            const r2 = dot(to, to);
            if (r2 >= l.reach * l.reach) continue;
            const fall = 1 - r2 / (l.reach * l.reach);
            const r1 = @sqrt(r2);
            var wrap = std.math.clamp((dot(n, to) / r1 + 0.3) / 1.3, 0, 1);
            if (l.cone > -1) wrap *= m.smooth(l.cone, l.cone + l.soft, -dot(to, v3(l.aim[0], l.aim[1], l.aim[2])) / r1);
            light += rgb3(l.color) * all(fall * fall * wrap * m.lerp(1, p.open, 0.5));
        }
        var c = base * light * all(1 - 0.6 * p.metal);
        const half = m.normalize(toward + to_eye);
        const s = std.math.clamp(dot(n, half), 0, 1);
        c += sun_color * all(std.math.pow(f32, s, 12 + 120 * gloss * gloss) * gloss * 0.7 * sun) * m.mix(all(1), base * all(1.5), p.metal);
        if (p.metal > 0) c += base * m.mix(rgb(v.ground), rgb(v.sky), 0.5 + 0.5 * (2 * dot(n, to_eye) * n[1] - to_eye[1])) * all(p.metal * (0.4 + 0.6 * gloss) * p.open);
        const r1 = 1 - std.math.clamp(dot(n, to_eye), 0, 1);
        const rim = r1 * r1 * r1;
        c += rgb(v.sky) * all(rim * (0.25 + 0.5 * gloss) * (0.4 + 0.6 * std.math.clamp(n[1] + 0.5, 0, 1)) * p.open) * (all(0.35) + base * all(0.65));
        c += rgb3(inst.glow) * all(if (inst.flags & sc.flag_outline != 0) r1 * r1 else 1);
        c += p.glow;

        if (j.scene.grid) |g| {
            if (inst.flags & sc.flag_board != 0 and n[1] > 0.5) c = marks(g, v.effects[3], c, p.at, std.math.clamp((light[0] + light[1] + light[2]) * 0.33 * 0.8, 0, 1));
            if (inst.flags & sc.flag_fogged != 0) {
                const seen = m.smooth(0.05, 0.95, seenAt(g, p.at));
                const lum = c[0] * 0.3 + c[1] * 0.59 + c[2] * 0.11;
                c = m.mix(m.mix(all(lum), c, 0.35) * V{ 0.20, 0.29, 0.44, 0 }, c, seen);
            }
        }
        const far = 1 - @exp(-@max(m.length(@as(V, v.eye) - p.at) - v.haze[0], 0) * v.haze[1]);
        c = m.mix(c, rgb(v.horizon), far);
        c[3] = inst.tint[3] * p.alpha;
        return c;
    }

    fn sunlight(j: Job, p: V, n: V) f32 {
        const v = j.v;
        const size: f32 = view.shadow_size;
        const q = p + n * all(0.045) - @as(V, v.sun_eye);
        const x = dot(q, v.sun_right) * v.sun_lens[0] * 0.5 + 0.5;
        const y = -dot(q, v.sun_up) * v.sun_lens[0] * 0.5 + 0.5;
        if (x < 0.004 or y < 0.004 or x > 0.996 or y > 0.996) return 1;
        // The rasterizer keeps 1 - depth.
        const d = 1 - (dot(q, v.sun_forward) * v.sun_lens[1] - 0.0004);
        const map = &j.s.shadow;
        var sum: f32 = 0;
        for (0..3) |ky| for (0..3) |kx| {
            const u = std.math.clamp(x * size + (@as(f32, @floatFromInt(kx)) - 1) * 1.5 - 0.5, 0, size - 2);
            const w = std.math.clamp(y * size + (@as(f32, @floatFromInt(ky)) - 1) * 1.5 - 0.5, 0, size - 2);
            const iu: usize = @intFromFloat(u);
            const iw: usize = @intFromFloat(w);
            const fu = u - @floor(u);
            const fw = w - @floor(w);
            const lit = struct {
                inline fn f(r: *const Shadow, a: usize, b: usize, e: f32) f32 {
                    return @floatFromInt(@intFromBool(r.depth[r.at(a, b)] <= e));
                }
            }.f;
            sum += m.lerp(m.lerp(lit(map, iu, iw, d), lit(map, iu + 1, iw, d), fu), m.lerp(lit(map, iu, iw + 1, d), lit(map, iu + 1, iw + 1, d), fu), fw);
        };
        return sum / 9;
    }

    fn marks(g: *const gr.Grid, time: f32, in: V, p: V, light: f32) V {
        const u = (p[0] - g.x) / g.size;
        const w = (p[2] - g.z) / g.size;
        const nx: i32 = @intCast(g.w);
        const ny: i32 = @intCast(g.h);
        if (u < 0 or w < 0 or u >= @as(f32, @floatFromInt(nx)) or w >= @as(f32, @floatFromInt(ny))) return in;
        const x: i32 = @intFromFloat(u);
        const y: i32 = @intFromFloat(w);
        const fx = u - @floor(u);
        const fy = w - @floor(w);
        const k = &g.cells[@intCast(y * nx + x)];
        const a = @as(f32, @floatFromInt(k.fill >> 24)) / 255 * k.show;
        if (a <= 0) return in;
        const mc = color.decode(color.bytes(@truncate(k.fill))) * all(m.lerp(1, light, 0.55));
        var pat: f32 = 1;
        switch (k.pattern) {
            .plain => {},
            .hatch => {
                const s = fract((u + w) * 3 - time * 0.12);
                pat = 0.3 + 1.15 * m.smooth(0.2, 0.3, @min(s, 1 - s));
            },
            .dots => {
                const qx = fract(u * 4) - 0.5;
                const qy = fract(w * 4) - 0.5;
                pat = 0.5 + 0.9 * (1 - m.smooth(0.22, 0.32, @sqrt(qx * qx + qy * qy)));
            },
        }
        var c = m.mix(in, mc, std.math.clamp(a * 0.95 * pat, 0, 0.92));
        var edge: f32 = 1;
        for ([4][2]i32{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } }, [4]f32{ fx, 1 - fx, fy, 1 - fy }) |d, dist| {
            const qx = x + d[0];
            const qy = y + d[1];
            const outside = qx < 0 or qy < 0 or qx >= nx or qy >= ny;
            if (outside or g.cells[@intCast(qy * nx + qx)].zone != k.zone) edge = @min(edge, dist);
        }
        const strength = @as(f32, @floatFromInt(k.line)) / 255 * k.show;
        c = m.mix(c, mc * all(1.25), (1 - m.smooth(0, 0.32, edge)) * 0.5 * strength);
        return m.mix(c, m.mix(mc, all(1), 0.55) * all(1.2), (1 - m.smooth(0.05, 0.075, edge)) * strength);
    }

    fn seenAt(g: *const gr.Grid, p: V) f32 {
        const gw: f32 = @floatFromInt(g.w);
        const gh: f32 = @floatFromInt(g.h);
        const u = (p[0] - g.x) / g.size;
        const w = (p[2] - g.z) / g.size;
        const x = std.math.clamp(u - 0.5, 0, gw - 1.001);
        const y = std.math.clamp(w - 0.5, 0, gh - 1.001);
        const i = @as(usize, @intFromFloat(y)) * g.w + @as(usize, @intFromFloat(x));
        const fx = x - @floor(x);
        const s = m.lerp(m.lerp(g.cells[i].seen, g.cells[i + 1].seen, fx), m.lerp(g.cells[i + g.w].seen, g.cells[i + g.w + 1].seen, fx), y - @floor(y));
        const o = @max(@max(-u, u - gw), @max(-w, w - gh)) * g.size;
        return m.lerp(s, 0.8, m.smooth(0, 0.6, o));
    }

    fn sky(v: *const view.View, direct: V) V {
        const d = m.normalize(direct);
        const up = 1 - std.math.clamp(d[1], 0, 1);
        const c = m.mix(rgb(v.horizon), rgb(v.zenith), 1 - up * up * up);
        const k = std.math.clamp(dot(d, v.sun), 0, 1);
        const k2 = k * k;
        const k4 = k2 * k2;
        return c + rgb(v.sun_color) * all(k4 * k4 * 0.12);
    }

    fn fract(x: f32) f32 {
        return x - @floor(x);
    }
};

fn lattice(x: i32, z: i32) f32 {
    var h = @as(u32, @bitCast(x)) *% 0x27d4eb2d ^ @as(u32, @bitCast(z)) *% 0x165667b1;
    h = (h ^ (h >> 15)) *% 0x2c1b3c6d;
    h = (h ^ (h >> 12)) *% 0x297a2d39;
    return @as(f32, @floatFromInt((h ^ (h >> 15)) >> 8)) / 16777216;
}
fn noise(x: f32, z: f32) f32 {
    const fx = @floor(x);
    const fz = @floor(z);
    const i: i32 = @intFromFloat(fx);
    const j: i32 = @intFromFloat(fz);
    const u = m.smooth(0, 1, x - fx);
    return m.lerp(m.lerp(lattice(i, j), lattice(i + 1, j), u), m.lerp(lattice(i, j + 1), lattice(i + 1, j + 1), u), m.smooth(0, 1, z - fz));
}

fn develop(light: V) u32 {
    const c = @max(light, all(0));
    const a = (c * (c * all(2.51) + all(0.03))) / (c * (c * all(2.43) + all(0.59)) + all(0.14));
    var o: V = all(0);
    inline for (0..3) |k| o[k] = std.math.pow(f32, std.math.clamp(a[k], 0, 1), 1.0 / 2.2);
    return pack(o);
}
fn pack(c: V) u32 {
    const q: @Vector(4, u32) = @intFromFloat(@min(@max(c, all(0)), all(1)) * all(255) + all(0.5));
    return 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
}
