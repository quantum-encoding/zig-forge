//! An island grown from a seed: terrain, trees, rocks, a village, a lighthouse, and what moves
//! around it. Everything is flat-coloured triangles, wound counterclockwise seen from outside.

const std = @import("std");
const raster = @import("zplay_cpu").raster;
pub const V = raster.V;
const dot = raster.dot;

/// Units across the terrain, and its cells. The sea is at height 0.
pub const span: f32 = 64;
pub const cells = 176;
const side = cells + 1;

pub const Surface = enum(u8) { solid, water, window, lamp, cloud };

pub const Face = struct { normal: V, color: V, surface: Surface };

pub const Mesh = struct {
    gpa: std.mem.Allocator,
    verts: std.ArrayList(V) = .empty,
    tris: std.ArrayList([3]u32) = .empty,
    faces: std.ArrayList(Face) = .empty,

    pub fn deinit(m: *Mesh) void {
        m.verts.deinit(m.gpa);
        m.tris.deinit(m.gpa);
        m.faces.deinit(m.gpa);
    }

    pub const Mark = struct { verts: usize, tris: usize };
    pub fn mark(m: *const Mesh) Mark {
        return .{ .verts = m.verts.items.len, .tris = m.tris.items.len };
    }
    pub fn cut(m: *Mesh, to: Mark) void {
        m.verts.shrinkRetainingCapacity(to.verts);
        m.tris.shrinkRetainingCapacity(to.tris);
        m.faces.shrinkRetainingCapacity(to.tris);
    }

    fn vert(m: *Mesh, p: V) !u32 {
        try m.verts.append(m.gpa, p);
        return @intCast(m.verts.items.len - 1);
    }

    fn tri(m: *Mesh, a: u32, b: u32, c: u32, color: V, surface: Surface) !void {
        const v = m.verts.items;
        const n = cross(v[b] - v[a], v[c] - v[a]);
        const len = @sqrt(dot(n, n));
        if (len < 1e-9) return;
        try m.tris.append(m.gpa, .{ a, b, c });
        try m.faces.append(m.gpa, .{ .normal = n / @as(V, @splat(len)), .color = color, .surface = surface });
    }

    fn quad(m: *Mesh, p: [4]V, color: V, surface: Surface) !void {
        const a = try m.vert(p[0]);
        const b = try m.vert(p[1]);
        const c = try m.vert(p[2]);
        const d = try m.vert(p[3]);
        try m.tri(a, b, c, color, surface);
        try m.tri(a, c, d, color, surface);
    }

    /// A ring of `n` sides from radius r0 at the bottom to r1 at the top; r1 = 0 is a cone.
    fn frustum(m: *Mesh, base: V, up: V, n: u32, r0: f32, r1: f32, turn: f32, color: V, surface: Surface) !void {
        const first: u32 = @intCast(m.verts.items.len);
        const top = base + up;
        // Two axes across `up`; everything here stands nearly upright.
        const ax = normalize(cross(up, .{ 0, 0, 1, 0 }));
        const az = normalize(cross(ax, up));
        for (0..n) |i| {
            const a = turn + @as(f32, @floatFromInt(i)) * std.math.tau / @as(f32, @floatFromInt(n));
            const d = ax * splat(@cos(a)) - az * splat(@sin(a));
            _ = try m.vert(base + d * splat(r0));
            _ = try m.vert(top + d * splat(r1));
        }
        const tip = try m.vert(top);
        for (0..n) |i| {
            const a = first + 2 * @as(u32, @intCast(i));
            const b = first + 2 * @as(u32, @intCast((i + 1) % n));
            if (r1 > 0) {
                try m.tri(a, b, b + 1, color, surface);
                try m.tri(a, b + 1, a + 1, color, surface);
                try m.tri(a + 1, b + 1, tip, color, surface);
            } else try m.tri(a, b, tip, color, surface);
        }
    }

    /// An icosahedron stretched to `size`, its corners pushed about by `wobble`.
    fn blob(m: *Mesh, c: V, size: V, wobble: f32, r: std.Random, color: V, surface: Surface) !void {
        const g = 1.618034;
        const pts = [12]V{
            .{ -1, g, 0, 0 }, .{ 1, g, 0, 0 },   .{ -1, -g, 0, 0 }, .{ 1, -g, 0, 0 },
            .{ 0, -1, g, 0 }, .{ 0, 1, g, 0 },   .{ 0, -1, -g, 0 }, .{ 0, 1, -g, 0 },
            .{ g, 0, -1, 0 }, .{ g, 0, 1, 0 },   .{ -g, 0, -1, 0 }, .{ -g, 0, 1, 0 },
        };
        const f = [20][3]u32{
            .{ 0, 11, 5 }, .{ 0, 5, 1 },  .{ 0, 1, 7 },   .{ 0, 7, 10 }, .{ 0, 10, 11 },
            .{ 1, 5, 9 },  .{ 5, 11, 4 }, .{ 11, 10, 2 }, .{ 10, 7, 6 }, .{ 7, 1, 8 },
            .{ 3, 9, 4 },  .{ 3, 4, 2 },  .{ 3, 2, 6 },   .{ 3, 6, 8 },  .{ 3, 8, 9 },
            .{ 4, 9, 5 },  .{ 2, 4, 11 }, .{ 6, 2, 10 },  .{ 8, 6, 7 },  .{ 9, 8, 1 },
        };
        const first: u32 = @intCast(m.verts.items.len);
        for (pts) |p| {
            const k = (1 + wobble * (r.float(f32) - 0.5)) / 1.902113;
            _ = try m.vert(c + p * size * splat(k));
        }
        for (f) |t| try m.tri(first + t[0], first + t[1], first + t[2], shade(color, r, 0.05), surface);
    }
};

pub const Tree = struct { at: V, size: f32, kind: u8, born: f32 };

pub const World = struct {
    gpa: std.mem.Allocator,
    /// Terrain and buildings, then trees that have stopped growing, up to `still`. What moves is
    /// appended for each frame and cut off again.
    mesh: Mesh,
    height: [side * side]f32 = undefined,
    young: std.ArrayList(Tree) = .empty,
    trees: usize = 0,
    seed: u32 = 0,
    palette: Palette = undefined,
    homes: [16]V = undefined,
    n_homes: usize = 0,
    /// The lighthouse's foot and its lamp.
    light_at: V = @splat(0),
    lamp: V = @splat(0),
    clouds: [9]V = undefined,
    still: Mesh.Mark = .{ .verts = 0, .tris = 0 },

    const Palette = struct { grass: [2]V, leaf: [3]V, pine: [2]V, sand: V, rock: V, snow: V };

    pub fn deinit(w: *World) void {
        w.mesh.deinit();
        w.young.deinit(w.gpa);
    }

    pub fn grow(w: *World, seed: u32) !void {
        w.seed = seed;
        w.mesh.cut(.{ .verts = 0, .tris = 0 });
        w.young.clearRetainingCapacity();
        w.trees = 0;
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        w.palette = palettes[(seed -% 1) % palettes.len];
        w.shape();
        try w.terrain(r);
        try w.village(r);
        try w.lighthouse();
        try w.forest(r);
        try w.rocks(r);
        for (&w.clouds) |*c| c.* = .{ r.float(f32) * 110 - 55, 15.5 + r.float(f32) * 5, r.float(f32) * 110 - 55, 0.7 + r.float(f32) * 0.8 };
        w.still = w.mesh.mark();
    }

    fn shape(w: *World) void {
        const s = w.seed;
        for (0..side) |j| for (0..side) |i| {
            const p = ground(i, j) / splat(span);
            // Bend the outline so that no two bays are alike.
            const bx = fbm(p[0] * 2.6 + 7, p[2] * 2.6, s, 3) * 0.32;
            const bz = fbm(p[0] * 2.6, p[2] * 2.6 + 19, s, 3) * 0.32;
            const x = p[0] + bx;
            const z = p[2] + bz;
            const d = @sqrt(x * x + z * z) * 2;
            const land = 1 - smooth(0.2, 0.86, d);
            const hills = 0.5 + 0.5 * fbm(p[0] * 3.4 + 40, p[2] * 3.4, s, 5);
            const n = 1 - @abs(fbm(p[0] * 2.4 + 3, p[2] * 2.4 + 90, s, 5)) * 2.1;
            const ridge = @max(n, 0) * @max(n, 0) * (1 - smooth(0.05, 0.62, d));
            w.height[j * side + i] = land * (1.0 + 4.4 * hills * land + 8.5 * ridge * (0.7 + 0.6 * hills)) - 2.6 * (1 - land) - 0.35;
        };
    }

    fn ground(i: usize, j: usize) V {
        const k = span / @as(f32, cells);
        return .{ @as(f32, @floatFromInt(i)) * k - span / 2, 0, @as(f32, @floatFromInt(j)) * k - span / 2, 0 };
    }

    /// The terrain's height anywhere; deep water beyond its edge.
    pub fn heightAt(w: *const World, x: f32, z: f32) f32 {
        const k = @as(f32, cells) / span;
        const u = (x + span / 2) * k;
        const v = (z + span / 2) * k;
        if (!(u >= 0 and v >= 0 and u < cells and v < cells)) return -3;
        const i: usize = @intFromFloat(u);
        const j: usize = @intFromFloat(v);
        const fx = u - @floor(u);
        const fz = v - @floor(v);
        const h = w.height[j * side + i ..];
        const a = h[0] + (h[1] - h[0]) * fx;
        const b = h[side] + (h[side + 1] - h[side]) * fx;
        return a + (b - a) * fz;
    }

    fn slopeAt(w: *const World, x: f32, z: f32) f32 {
        const e = 0.4;
        const dx = w.heightAt(x + e, z) - w.heightAt(x - e, z);
        const dz = w.heightAt(x, z + e) - w.heightAt(x, z - e);
        return @sqrt(dx * dx + dz * dz) / (2 * e);
    }

    fn terrain(w: *World, r: std.Random) !void {
        const m = &w.mesh;
        for (0..side) |j| for (0..side) |i| {
            var p = ground(i, j);
            const k = span / @as(f32, cells);
            // Corners off their grid, or its rows show in the light.
            if (i > 0 and j > 0 and i < cells and j < cells) {
                p[0] += (r.float(f32) - 0.5) * k * 0.55;
                p[2] += (r.float(f32) - 0.5) * k * 0.55;
            }
            p[1] = w.heightAt(p[0], p[2]);
            _ = try m.vert(p);
        };
        for (0..cells) |j| for (0..cells) |i| {
            const a: u32 = @intCast(j * side + i);
            const c = a + side;
            const flip = (i + j) % 2 == 0;
            const two = if (flip) [2][3]u32{ .{ a, c, a + 1 }, .{ a + 1, c, c + 1 } } else [2][3]u32{ .{ a, c, c + 1 }, .{ a, c + 1, a + 1 } };
            for (two) |t| {
                const v = m.verts.items;
                const mid = (v[t[0]] + v[t[1]] + v[t[2]]) / splat(3);
                if (mid[1] < -2.4) continue;
                const n = normalize(cross(v[t[1]] - v[t[0]], v[t[2]] - v[t[0]]));
                try m.tri(t[0], t[1], t[2], shade(w.soil(mid, n[1]), r, 0.035), .solid);
            }
        };
    }

    fn soil(w: *const World, p: V, flat: f32) V {
        const c = &w.palette;
        const patch = fbm(p[0] * 0.16, p[2] * 0.16, w.seed +% 5, 3);
        const snow_line = 7.4 + patch * 2.2;
        if (p[1] > snow_line and flat > 0.55) return c.snow;
        if (p[1] < 0.42 + patch * 0.3) return if (flat > 0.7) c.sand else mixv(c.sand, c.rock, 0.6);
        if (flat < 0.68) return c.rock * splat(0.86 + 0.3 * patch + 0.12 * @sin(p[1] * 3.1 + patch * 6));
        const g = mixv(c.grass[0], c.grass[1], std.math.clamp(0.5 + patch * 1.3, 0, 1));
        return mixv(g, c.rock, smooth(5.5, 8.5, p[1]) * 0.7);
    }

    fn village(w: *World, r: std.Random) !void {
        const m = &w.mesh;
        // The flattest low ground near the shore.
        var best: V = @splat(0);
        var score: f32 = 1e9;
        for (0..700) |_| {
            const p = V{ (r.float(f32) - 0.5) * span * 0.8, 0, (r.float(f32) - 0.5) * span * 0.8, 0 };
            const h = w.heightAt(p[0], p[2]);
            if (h < 0.7 or h > 2.4) continue;
            var s: f32 = @abs(h - 1.2);
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * std.math.tau / 8;
                const q = w.heightAt(p[0] + 3.2 * @cos(a), p[2] + 3.2 * @sin(a));
                s += @abs(q - h) + @as(f32, if (q < 0.4) 0.8 else 0);
            }
            if (s < score) {
                score = s;
                best = p;
            }
        }
        var placed: [16]V = undefined;
        var n: usize = 0;
        for (0..900) |_| {
            if (n == placed.len) break;
            const a = r.float(f32) * std.math.tau;
            const d = 0.4 + 8.5 * @sqrt(r.float(f32));
            const x = best[0] + d * @cos(a);
            const z = best[2] + d * @sin(a);
            const h = w.heightAt(x, z);
            if (h < 0.55 or h > 4.6 or w.slopeAt(x, z) > 0.62) continue;
            const clear = for (placed[0..n]) |q| {
                if ((q[0] - x) * (q[0] - x) + (q[2] - z) * (q[2] - z) < 3.0) break false;
            } else true;
            if (!clear) continue;
            placed[n] = .{ x, h, z, 0.95 };
            n += 1;
            try house(m, placed[n - 1], r);
        }
        w.homes = placed;
        w.n_homes = n;
    }
    fn house(m: *Mesh, at: V, r: std.Random) !void {
        const turn = r.float(f32) * std.math.tau;
        const ax = V{ @cos(turn), 0, @sin(turn), 0 };
        const az = V{ -ax[2], 0, ax[0], 0 };
        const lx = splat(0.46 + 0.2 * r.float(f32));
        const lz = splat(0.36);
        const tall = 0.52 + 0.25 * r.float(f32);
        const lo = V{ at[0], at[1] - 0.35, at[2], 0 };
        const hi = V{ at[0], at[1] + tall, at[2], 0 };
        const ridge = V{ 0, 0.42, 0, 0 };
        const walls = [_]V{ hexv(0xf2e6d0), hexv(0xe9d8c0), hexv(0xd8c3a5), hexv(0xf5efe3) };
        const roofs = [_]V{ hexv(0xb5452f), hexv(0x9c3a2b), hexv(0xc75b39), hexv(0x4f5d6b) };
        const wall = walls[r.uintLessThan(usize, walls.len)];
        const roof = roofs[r.uintLessThan(usize, roofs.len)];
        // The four corners in order, seen from above, then each wall between two of them.
        const c = [4]V{ -ax * lx - az * lz, ax * lx - az * lz, ax * lx + az * lz, -ax * lx + az * lz };
        for (0..4) |i| {
            const j = (i + 1) % 4;
            try m.quad(.{ lo + c[j], lo + c[i], hi + c[i], hi + c[j] }, wall, .solid);
            // A window or two just off the wall.
            const along = c[j] - c[i];
            const out = normalize(c[i] + c[j]) * splat(0.012);
            const panes: usize = if (i % 2 == 0) 2 else 1;
            for (0..panes) |k| {
                const u = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(panes));
                const half = along * splat(0.085 / @sqrt(dot(along, along)));
                const mid = c[i] + along * splat(u) + out + V{ at[0], at[1] + tall * 0.52, at[2], 0 };
                const v = V{ 0, 0.11, 0, 0 };
                try m.quad(.{ mid + half - v, mid - half - v, mid - half + v, mid + half + v }, hexv(0xffc46b), .window);
            }
        }
        const eave = splat(1.18);
        const drop = V{ 0, -0.07, 0, 0 };
        const e = [4]V{ hi + c[0] * eave + drop, hi + c[1] * eave + drop, hi + c[2] * eave + drop, hi + c[3] * eave + drop };
        const a = hi + ridge - ax * lx * eave;
        const b = hi + ridge + ax * lx * eave;
        try m.quad(.{ e[1], e[0], a, b }, roof, .solid);
        try m.quad(.{ e[3], e[2], b, a }, roof, .solid);
        for ([2][3]V{ .{ hi + c[0], hi + c[3], hi + ridge - ax * lx }, .{ hi + c[2], hi + c[1], hi + ridge + ax * lx } }) |g| {
            try m.tri(try m.vert(g[0]), try m.vert(g[1]), try m.vert(g[2]), wall, .solid);
        }
        const flue = hi + ax * lx * splat(0.45) + az * lz * splat(0.4);
        try m.frustum(flue, .{ 0, 0.5, 0, 0 }, 4, 0.08, 0.075, turn, hexv(0x8a7364), .solid);
    }

    fn lighthouse(w: *World) !void {
        // The cape farthest from the village that is dry.
        var at: V = @splat(0);
        var far: f32 = -1;
        const home = if (w.n_homes > 0) w.homes[0] else V{ 0, 0, 0, 0 };
        for (0..360) |i| {
            const a = @as(f32, @floatFromInt(i)) * std.math.tau / 360;
            var d: f32 = span * 0.48;
            while (d > 4 and w.heightAt(d * @cos(a), d * @sin(a)) < 0.6) d -= 0.25;
            const x = (d - 0.6) * @cos(a);
            const z = (d - 0.6) * @sin(a);
            const away = @sqrt((x - home[0]) * (x - home[0]) + (z - home[2]) * (z - home[2])) + d * 0.8;
            if (away > far) {
                far = away;
                at = .{ x, w.heightAt(x, z), z, 0 };
            }
        }
        const m = &w.mesh;
        try m.frustum(at - V{ 0, 0.8, 0, 0 }, .{ 0, 1.0, 0, 0 }, 10, 1.0, 0.9, 0, hexv(0x8d8577), .solid);
        var y: f32 = 0.2;
        for (0..5) |i| {
            const r0 = 0.52 - 0.045 * @as(f32, @floatFromInt(i));
            try m.frustum(at + V{ 0, y, 0, 0 }, .{ 0, 0.72, 0, 0 }, 12, r0, r0 - 0.045, 0, if (i % 2 == 0) hexv(0xf4efe6) else hexv(0xc8372d), .solid);
            y += 0.72;
        }
        try m.frustum(at + V{ 0, y, 0, 0 }, .{ 0, 0.09, 0, 0 }, 12, 0.46, 0.46, 0, hexv(0x3b3f46), .solid);
        try m.frustum(at + V{ 0, y + 0.09, 0, 0 }, .{ 0, 0.4, 0, 0 }, 8, 0.23, 0.23, 0, hexv(0xffe9a8), .lamp);
        try m.frustum(at + V{ 0, y + 0.49, 0, 0 }, .{ 0, 0.34, 0, 0 }, 12, 0.34, 0, 0, hexv(0xa32d25), .solid);
        w.lamp = at + V{ 0, y + 0.29, 0, 0 };
        w.light_at = at;
    }

    fn free(w: *const World, x: f32, z: f32, room: f32) bool {
        for (w.homes[0..w.n_homes]) |h| if ((h[0] - x) * (h[0] - x) + (h[2] - z) * (h[2] - z) < room) return false;
        const l = w.light_at;
        return (l[0] - x) * (l[0] - x) + (l[2] - z) * (l[2] - z) > 1.6;
    }

    fn forest(w: *World, r: std.Random) !void {
        for (0..16000) |_| {
            const x = (r.float(f32) - 0.5) * span;
            const z = (r.float(f32) - 0.5) * span;
            const h = w.heightAt(x, z);
            if (h < 0.75 or h > 8.2 or w.slopeAt(x, z) > 0.95 or !w.free(x, z, 1.1)) continue;
            const wood = fbm(x * 0.13, z * 0.13, w.seed +% 11, 3);
            if (wood * 1.9 + 0.42 < r.float(f32)) continue;
            // Conifers uphill, broad crowns below.
            const high = h + (r.float(f32) - 0.5) * 3 > 3.6;
            try w.tree(.{ .at = .{ x, h, z, 0 }, .size = 0.75 + 0.6 * r.float(f32), .kind = if (high) 1 else 0, .born = 0 }, 1, r);
        }
    }

    /// Add a tree at `grown` (0 to 1) of its size.
    fn tree(w: *World, t: Tree, grown: f32, r: std.Random) !void {
        const m = &w.mesh;
        const s = t.size * grown;
        const lean = V{ (r.float(f32) - 0.5) * 0.12, 1, (r.float(f32) - 0.5) * 0.12, 0 };
        const root = t.at - V{ 0, 0.08, 0, 0 };
        const turn = r.float(f32) * 3;
        const bark = hexv(0x6b4a32);
        const c = &w.palette;
        if (t.kind == 1) {
            const leaf = shade(c.pine[r.uintLessThan(usize, 2)], r, 0.12);
            try m.frustum(root, lean * splat(0.35 * s), 4, 0.07 * s, 0.055 * s, turn, bark, .solid);
            try m.frustum(root + lean * splat(0.27 * s), lean * splat(0.62 * s), 6, 0.42 * s, 0, turn, leaf, .solid);
            try m.frustum(root + lean * splat(0.56 * s), lean * splat(0.55 * s), 6, 0.33 * s, 0, turn + 0.4, leaf * splat(1.08), .solid);
            try m.frustum(root + lean * splat(0.85 * s), lean * splat(0.5 * s), 6, 0.23 * s, 0, turn + 0.9, leaf * splat(1.16), .solid);
        } else {
            const leaf = shade(c.leaf[r.uintLessThan(usize, 3)], r, 0.12);
            try m.frustum(root, lean * splat(0.5 * s), 4, 0.075 * s, 0.05 * s, turn, bark, .solid);
            try m.blob(root + lean * splat(0.76 * s), V{ 0.42, 0.44, 0.42, 0 } * splat(s), 0.45, r, leaf, .solid);
        }
    }

    fn rocks(w: *World, r: std.Random) !void {
        for (0..2600) |_| {
            const x = (r.float(f32) - 0.5) * span;
            const z = (r.float(f32) - 0.5) * span;
            const h = w.heightAt(x, z);
            const shore = h > -0.5 and h < 0.35;
            if (!(shore or h > 6) or r.float(f32) > 0.35 or !w.free(x, z, 1.5)) continue;
            const s = 0.1 + 0.34 * r.float(f32) * r.float(f32);
            try w.mesh.blob(.{ x, h, z, 0 }, V{ 1, 0.7, 0.85, 0 } * splat(s), 0.6, r, w.palette.rock * splat(0.9), .solid);
        }
    }

    /// Plant a tree where someone clicked. It grows over the next second.
    pub fn plant(w: *World, p: V, time: f32) !bool {
        const h = w.heightAt(p[0], p[2]);
        if (h < 0.3 or !w.free(p[0], p[2], 0.8)) return false;
        w.trees += 1;
        try w.young.append(w.gpa, .{ .at = .{ p[0], h, p[2], 0 }, .size = 1.15, .kind = @intFromBool(h > 3.2), .born = time });
        return true;
    }

    /// Put this moment's moving things after the still ones.
    pub fn animate(w: *World, time: f32) !void {
        w.mesh.cut(w.still);
        const m = &w.mesh;
        var i: usize = 0;
        while (i < w.young.items.len) {
            const t = w.young.items[i];
            var prng = std.Random.DefaultPrng.init(@as(u32, @bitCast(t.at[0])) ^ @as(u32, @bitCast(t.at[2])));
            const age = (time - t.born) / 0.9;
            if (age >= 1) {
                // Grown trees join the still ones, before anything that moves is added.
                const keep = m.mark();
                if (keep.tris == w.still.tris) {
                    try w.tree(t, 1, prng.random());
                    w.still = m.mark();
                    _ = w.young.swapRemove(i);
                    continue;
                }
            }
            // Up past its size and back, like a spring.
            const a = std.math.clamp(age, 0, 1);
            const g = 1 - @exp(-6 * a) * @cos(a * 9);
            try w.tree(t, @max(g, 0.02), prng.random());
            i += 1;
        }
        try w.sea();
        for (0..3) |k| try w.boat(time, k);
        for (0..14) |k| try bird(m, time, k);
        for (w.clouds, 0..) |c, k| {
            var prng = std.Random.DefaultPrng.init(w.seed *% 31 +% k);
            const x = @mod(c[0] + 60 + time * 0.55, 120) - 60;
            // Shrink at the ends of the path, where the cloud jumps back.
            const s = c[3] * smooth(0, 7, 60 - @abs(x));
            if (s < 0.02) continue;
            for (0..6) |q| {
                const r = prng.random();
                const o = V{ (@as(f32, @floatFromInt(q)) - 2.5) * 1.35, r.float(f32) * 0.55, (r.float(f32) - 0.5) * 2, 0 };
                const f = 1 - @abs(@as(f32, @floatFromInt(q)) - 2.5) * 0.22;
                try m.blob(V{ x, c[1], c[2], 0 } + o * splat(s), V{ 1.5, 0.85, 1.25, 0 } * splat(s * f), 0.3, r, hexv(0xffffff), .cloud);
            }
        }
    }

    fn sea(w: *World) !void {
        const n = 26;
        const m = &w.mesh;
        const first: u32 = @intCast(m.verts.items.len);
        for (0..n + 1) |j| for (0..n + 1) |i| {
            // Cells grow with distance: small near the island, vast at the horizon.
            const u = @as(f32, @floatFromInt(i)) / n * 2 - 1;
            const v = @as(f32, @floatFromInt(j)) / n * 2 - 1;
            _ = try m.vert(.{ u * (40 + 260 * u * u * u * u), 0, v * (40 + 260 * v * v * v * v), 0 });
        };
        for (0..n) |j| for (0..n) |i| {
            const a = first + @as(u32, @intCast(j * (n + 1) + i));
            const c = a + n + 1;
            try m.tri(a, c, c + 1, @splat(0), .water);
            try m.tri(a, c + 1, a + 1, @splat(0), .water);
        };
    }

    fn boat(w: *World, time: f32, k: usize) !void {
        const m = &w.mesh;
        const f: f32 = @floatFromInt(k);
        const a = time * (0.035 + 0.008 * f) + f * 2.2 + @as(f32, @floatFromInt(w.seed % 7));
        // Follow the shore, a little way out.
        var d: f32 = span * 0.5;
        while (d > 5 and w.heightAt((d - 2.5) * @cos(a), (d - 2.5) * @sin(a)) < -0.7) d -= 0.5;
        const reach = 27 + 3 * f + 0.15 * d;
        const at = V{ reach * @cos(a), 0.04 * @sin(time * 1.7 + f), reach * @sin(a), 0 };
        const ahead = V{ -@sin(a), 0, @cos(a), 0 };
        const roll = 0.08 * @sin(time * 1.3 + f * 2);
        const up = normalize(V{ @cos(a) * roll, 1, @sin(a) * roll, 0 });
        const across = cross(ahead, up);
        const hull = ([3]V{ hexv(0x9b2c2c), hexv(0x2f4858), hexv(0xe0b04a) })[k];
        const bow = at + ahead * splat(1.1) + up * splat(0.34);
        const stern = at - ahead * splat(0.75) + up * splat(0.26);
        const keel = at - up * splat(0.15);
        const l = at - across * splat(0.36) + up * splat(0.24);
        const rr = at + across * splat(0.36) + up * splat(0.24);
        const parts = [_][3]V{ .{ bow, rr, keel }, .{ rr, stern, keel }, .{ stern, l, keel }, .{ l, bow, keel }, .{ l, rr, bow }, .{ stern, rr, l } };
        for (parts, 0..) |p, q| try both(m, p, if (q < 4) hull else hexv(0xc9a26b));
        const mast = at + ahead * splat(0.15) + up * splat(0.25);
        try m.frustum(mast, up * splat(2.0), 4, 0.03, 0.02, 0, hexv(0x6b4a32), .solid);
        const swell = across * splat(0.28);
        try both(m, .{ mast + up * splat(0.25), mast - ahead * splat(0.95) + up * splat(0.3) + swell, mast + up * splat(1.95) }, hexv(0xfaf3e3));
        try both(m, .{ mast + up * splat(0.25) + ahead * splat(0.8), mast + up * splat(0.3) + swell, mast + up * splat(1.7) }, hexv(0xf1e3c8));
    }

    /// A triangle seen from either side.
    fn both(m: *Mesh, p: [3]V, color: V) !void {
        const a = try m.vert(p[0]);
        const b = try m.vert(p[1]);
        const c = try m.vert(p[2]);
        try m.tri(a, b, c, color, .solid);
        try m.tri(a, c, b, color, .solid);
    }

    fn bird(m: *Mesh, time: f32, k: usize) !void {
        const f: f32 = @floatFromInt(k);
        const a = time * 0.23 + f * 0.085 + @sin(time * 0.31 + f) * 0.05;
        const reach = 13 + @mod(f * 2.7, 6) + 2 * @sin(time * 0.17 + f);
        const at = V{ reach * @cos(a) + 3, 9.5 + @sin(time * 0.5 + f * 1.7), reach * @sin(a), 0 };
        const ahead = V{ -@sin(a), 0, @cos(a), 0 };
        const across = V{ @cos(a), 0, @sin(a), 0 };
        const lift = splat(0.2 * @sin(time * 7 + f * 2.1));
        const up = V{ 0, 1, 0, 0 };
        const color = hexv(0xf7f7f2);
        for ([2]f32{ 1, -1 }) |s| {
            const tip = at + across * splat(0.5 * s) + up * lift - ahead * splat(0.12);
            try both(m, .{ at + ahead * splat(0.16), at - ahead * splat(0.14), tip }, color);
        }
    }

    const palettes = [_]Palette{
        // Late summer.
        .{ .grass = .{ hexv(0x5f8f3a), hexv(0x86a845) }, .leaf = .{ hexv(0x5d8a34), hexv(0x779b3a), hexv(0x4b7a36) }, .pine = .{ hexv(0x2f5d3a), hexv(0x3a6b45) }, .sand = hexv(0xe8d3a2), .rock = hexv(0x8b8378), .snow = hexv(0xf4f6f8) },
        // Autumn.
        .{ .grass = .{ hexv(0x8f9440), hexv(0xb09a48) }, .leaf = .{ hexv(0xc8622a), hexv(0xd98f2b), hexv(0xa63d2a) }, .pine = .{ hexv(0x365a3c), hexv(0x44663e) }, .sand = hexv(0xe3cfa0), .rock = hexv(0x857a70), .snow = hexv(0xf4f6f8) },
        // Cherry spring.
        .{ .grass = .{ hexv(0x6fa552), hexv(0x93bd66) }, .leaf = .{ hexv(0xf2a9b8), hexv(0xe98da4), hexv(0xf7c9d0) }, .pine = .{ hexv(0x3f7355), hexv(0x4f8562) }, .sand = hexv(0xf0dfb8), .rock = hexv(0x938d8a), .snow = hexv(0xf8f8fb) },
    };
};

// ---- numbers ----------------------------------------------------------------------------

pub inline fn splat(x: f32) V {
    return @splat(x);
}
pub inline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0], 0 };
}
pub inline fn normalize(a: V) V {
    return a / splat(@sqrt(@max(dot(a, a), 1e-20)));
}
pub inline fn mixv(a: V, b: V, t: f32) V {
    return a + (b - a) * splat(t);
}
pub inline fn smooth(lo: f32, hi: f32, x: f32) f32 {
    const t = std.math.clamp((x - lo) / (hi - lo), 0, 1);
    return t * t * (3 - 2 * t);
}

fn shade(c: V, r: std.Random, much: f32) V {
    return c * splat(1 + (r.float(f32) - 0.5) * 2 * much);
}

/// An sRGB colour as linear light.
pub fn hexv(comptime hex: u24) V {
    return comptime rgb(hex);
}
fn rgb(hex: u24) V {
    @setEvalBranchQuota(20000);
    var out: V = @splat(0);
    for (0..3) |i| {
        const c = @as(f32, @floatFromInt((hex >> @intCast(16 - 8 * i)) & 0xff)) / 255;
        // Gamma 2.2 by squaring and a correction, which is close enough to sRGB for paint.
        out[i] = c * c * (0.8 + 0.2 * c);
    }
    return out;
}

fn lattice(x: i32, z: i32, seed: u32) f32 {
    var h = @as(u32, @bitCast(x)) *% 0x27d4eb2d ^ @as(u32, @bitCast(z)) *% 0x165667b1 ^ seed *% 0x9e3779b1;
    h = (h ^ (h >> 15)) *% 0x2c1b3c6d;
    h = (h ^ (h >> 12)) *% 0x297a2d39;
    return @as(f32, @floatFromInt((h ^ (h >> 15)) >> 8)) / 8388608.0 - 1;
}

/// Value noise, -1 to 1.
fn noise(x: f32, z: f32, seed: u32) f32 {
    const fx = @floor(x);
    const fz = @floor(z);
    const i: i32 = @intFromFloat(fx);
    const j: i32 = @intFromFloat(fz);
    const u = smooth(0, 1, x - fx);
    const v = smooth(0, 1, z - fz);
    const a = lattice(i, j, seed);
    const b = lattice(i + 1, j, seed);
    const c = lattice(i, j + 1, seed);
    const d = lattice(i + 1, j + 1, seed);
    return (a + (b - a) * u) * (1 - v) + (c + (d - c) * u) * v;
}

/// Octaves of noise, about -1 to 1.
pub fn fbm(x: f32, z: f32, seed: u32, octaves: u32) f32 {
    var sum: f32 = 0;
    var k: f32 = 0.5;
    var s: f32 = 1;
    for (0..octaves) |o| {
        sum += k * noise(x * s, z * s, seed +% @as(u32, @intCast(o)) *% 101);
        k *= 0.5;
        s *= 2.03;
    }
    return sum;
}

test "every seed grows a whole island" {
    const t = std.testing;
    const w = try t.allocator.create(World);
    defer t.allocator.destroy(w);
    w.* = .{ .gpa = t.allocator, .mesh = .{ .gpa = t.allocator } };
    defer w.deinit();
    for (1..13) |seed| {
        try w.grow(@intCast(seed));
        try w.animate(1);
        errdefer std.debug.print("seed {d}: {d} homes, lamp at {d}, {d} triangles\n", .{ seed, w.n_homes, w.lamp[1], w.still.tris });
        try t.expect(w.n_homes >= 4);
        try t.expect(w.lamp[1] > 3);
        try t.expect(w.still.tris > 25_000);
        try t.expectEqual(w.mesh.tris.items.len, w.mesh.faces.items.len);
        // Terrain, at least, faces up.
        for (w.mesh.faces.items[0..10_000]) |f| try t.expect(f.normal[1] > 0);
        // No land at the terrain's edge, or it would end in a cliff.
        for (0..side) |i| for ([_]usize{ i, cells * side + i, i * side, i * side + cells }) |k| try t.expect(w.height[k] < 0);
    }
}

test "a planted tree grows and stays; none grows in the sea" {
    const t = std.testing;
    const w = try t.allocator.create(World);
    defer t.allocator.destroy(w);
    w.* = .{ .gpa = t.allocator, .mesh = .{ .gpa = t.allocator } };
    defer w.deinit();
    try w.grow(1);
    const before = w.still.tris;
    try t.expect(!try w.plant(.{ 31, 0, 31, 0 }, 0));
    _ = for (0..4000) |i| {
        const p = V{ @as(f32, @floatFromInt(i % 60)) - 30, 0, @as(f32, @floatFromInt(i / 60)) - 30, 0 };
        if (try w.plant(p, 0)) break p;
    } else return error.NowhereToPlant;
    try w.animate(0.3);
    try t.expectEqual(before, w.still.tris);
    try w.animate(2);
    try t.expect(w.still.tris > before);
    try t.expectEqual(@as(usize, 0), w.young.items.len);
}
