//! A model from a .glb, ready to draw: its meshes and materials among the scene's, and a pose to
//! move its nodes and joints by clips.

const std = @import("std");
const m = @import("math.zig");
const mesh = @import("mesh.zig");
const glb = @import("glb.zig");
const tx = @import("texture.zig");
const sc = @import("scene.zig");
const V = m.V;
const all = m.all;
const Placement = m.Placement;
const Trs = glb.Trs;

pub const Options = struct {
    /// Pictures are halved until neither side is longer.
    max_side: u32 = 1024,
    /// Whether surfaces show from behind too, which doubles their triangles. Null does as each
    /// material says; exporters often say yes of closed shapes that do not need it.
    two_sided: ?bool = null,
};

/// Where every node is. Made by `Model.pose`; filled by `rest`, `play` and `mix`, then `settle`.
pub const Pose = struct {
    local: []Trs,
    world: []Placement,

    pub fn deinit(p: *Pose, gpa: std.mem.Allocator) void {
        gpa.free(p.local);
        gpa.free(p.world);
    }
    /// Go part of the way, 0 to 1, from this pose to another of the same model.
    pub fn mix(p: *Pose, to: *const Pose, k: f32) void {
        for (p.local, to.local) |*a, b| a.* = .{ .move = m.mix(a.move, b.move, k), .turn = slerp(a.turn, b.turn, k), .scale = m.mix(a.scale, b.scale, k) };
    }
};

pub const Model = struct {
    file: *const glb.File,
    pieces: []Piece,
    /// A box around it at rest.
    low: V,
    high: V,

    const Piece = struct { node: u16, mesh: sc.MeshId, glass: bool, skin: ?u16 };

    /// Copies meshes and pictures out of `file`, which may then `dropArt` but must outlive the model.
    pub fn init(gpa: std.mem.Allocator, to: *sc.Meshes, file: *const glb.File, o: Options) !Model {
        const base: u16 = @intCast(to.materials.items.len);
        const Seen = struct { image: u16, srgb: bool, id: tx.TextureId };
        var seen: std.ArrayList(Seen) = .empty;
        defer seen.deinit(gpa);
        for (0..file.materials.len + 1) |i| {
            // The last is for parts that name none.
            const f = if (i < file.materials.len) file.materials[i] else glb.Material{ .metal = 0 };
            var q = tx.Material{ .numbers = .{ .base = f.base, .emissive = f.emissive, .metal = f.metal, .rough = f.rough, .bend = f.bend, .occlude = f.occlude }, .glass = f.glass };
            for ([_]?glb.Texture{ f.base_map, f.normal_map, f.rough_map, f.occlude_map, f.emissive_map }, 0..) |map, k| {
                const t = map orelse continue;
                const srgb = k == 0 or k == 4;
                const id = for (seen.items) |s| {
                    if (s.image == t.image and s.srgb == srgb) break s.id;
                } else new: {
                    if (to.textures.items.len == tx.max_textures) return error.TooManyTextures;
                    const id: tx.TextureId = @enumFromInt(to.textures.items.len);
                    var texture = try tx.Texture.init(gpa, file.images[t.image], srgb, o.max_side);
                    errdefer texture.deinit(gpa);
                    try to.textures.append(to.gpa, texture);
                    try seen.append(gpa, .{ .image = t.image, .srgb = srgb, .id = id });
                    break :new id;
                };
                q.maps[k] = .{ .id = id, .wrap = t.wrap };
                q.numbers.has |= @as(u32, 1) << @intCast(k);
            }
            try to.materials.append(to.gpa, q);
        }

        var pieces: std.ArrayList(Piece) = .empty;
        errdefer pieces.deinit(gpa);
        const made = try gpa.alloc([2]?sc.MeshId, file.parts.len);
        defer gpa.free(made);
        @memset(made, @splat(null));
        var model = Model{ .file = file, .pieces = &.{}, .low = all(std.math.inf(f32)), .high = all(-std.math.inf(f32)) };
        var at = try model.pose(gpa);
        defer at.deinit(gpa);
        model.settle(&at);
        for (file.nodes, 0..) |n, i| for (n.first..n.first + n.count) |k| {
            const p = &file.parts[k];
            // A mirrored node shows its faces from behind, so its mesh is turned inside out. Skinned
            // vertices go where the joints do, whatever their node says.
            const mirrored = !p.skinned and at.world[i].det() < 0;
            const id = made[k][@intFromBool(mirrored)] orelse try addPart(to, p, mirrored, base + (p.material orelse @as(u16, @intCast(file.materials.len))), o.two_sided orelse if (p.material) |q| file.materials[q].two_sided else false);
            made[k][@intFromBool(mirrored)] = id;
            const joints = if (n.skin) |s| &file.skins[s] else null;
            try pieces.append(gpa, .{ .node = @intCast(i), .mesh = id, .glass = if (p.material) |q| file.materials[q].glass else false, .skin = if (p.skinned) n.skin else null });
            for (p.verts, p.extras) |v, e| {
                const q = m.v3(v.at[0], v.at[1], v.at[2]);
                var where: V = all(0);
                if (joints) |s| {
                    for (e.joints, e.weights) |j, w| if (w > 0) {
                        where += at.world[s.joints[j]].mul(s.inverse[j]).point(q) * all(@as(f32, @floatFromInt(w)) / 65535);
                    };
                } else where = at.world[i].point(q);
                model.low = @min(model.low, where);
                model.high = @max(model.high, where);
            }
        };
        if (pieces.items.len == 0) return error.NothingToDraw;
        model.pieces = try pieces.toOwnedSlice(gpa);
        return model;
    }
    pub fn deinit(s: *Model, gpa: std.mem.Allocator) void {
        gpa.free(s.pieces);
    }

    /// Two-sided parts get a second set of faces, turned over: the renderers skip backs.
    fn addPart(to: *sc.Meshes, p: *const glb.Part, mirrored: bool, material: u16, two_sided: bool) !sc.MeshId {
        if (to.ranges.items.len == sc.max_meshes) return error.TooManyMeshes;
        const sides: u32 = if (two_sided) 2 else 1;
        const n: u32 = @intCast(p.verts.len);
        const r = sc.Meshes.Range{ .vert = @intCast(to.verts.items.len), .verts = n * sides, .tri = @intCast(to.tris.items.len), .tris = @as(u32, @intCast(p.tris.len)) * sides, .skin = .{ .extra = @intCast(to.extras.items.len), .material = material } };
        for (0..sides) |side| {
            const over = mirrored != (side == 1);
            for (p.verts) |v| {
                var q = v;
                if (over) for (&q.normal) |*x| {
                    x.* = -x.*;
                };
                try to.verts.append(to.gpa, q);
            }
            try to.extras.appendSlice(to.gpa, p.extras);
            const first: u32 = @as(u32, @intCast(side)) * n;
            for (p.tris) |t| try to.tris.append(to.gpa, if (over) .{ first + t[0], first + t[2], first + t[1] } else .{ first + t[0], first + t[1], first + t[2] });
        }
        try to.ranges.append(to.gpa, r);
        return @enumFromInt(to.ranges.items.len - 1);
    }

    /// Room for a pose, at rest.
    pub fn pose(s: *const Model, gpa: std.mem.Allocator) !Pose {
        const local = try gpa.alloc(Trs, s.file.nodes.len);
        errdefer gpa.free(local);
        var p = Pose{ .local = local, .world = try gpa.alloc(Placement, s.file.nodes.len) };
        s.rest(&p);
        s.settle(&p);
        return p;
    }
    pub fn rest(s: *const Model, p: *Pose) void {
        for (p.local, s.file.nodes) |*l, n| l.* = n.rest;
    }
    /// Set what a clip moves to where it is at `t` seconds; before the first key and after the
    /// last it holds still. What the clip leaves alone stays as it is.
    pub fn play(s: *const Model, p: *Pose, clip: u16, t: f32) void {
        for (s.file.clips[clip].tracks) |*k| {
            const v = valueAt(k, t);
            switch (k.path) {
                .move => p.local[k.node].move = v,
                .turn => p.local[k.node].turn = v,
                .scale => p.local[k.node].scale = v,
            }
        }
    }
    /// Work out where every node is from its own setting and its parent's.
    pub fn settle(s: *const Model, p: *Pose) void {
        for (s.file.nodes, p.local, p.world) |*n, l, *w| {
            const own = n.fixed orelse l.placement();
            w.* = if (n.parent) |q| p.world[q].mul(own) else own;
        }
    }

    /// Add the model to a frame. `Look.blend` applies to all of it; left solid, the parts the file
    /// calls transparent are glass.
    pub fn draw(s: *const Model, scene: *sc.Scene, p: *const Pose, where: Placement, look: sc.Look) void {
        var last: ?u16 = null;
        var first: u32 = 0;
        for (s.pieces) |q| {
            var l = look;
            if (q.glass and l.blend == .solid) l.blend = .glass;
            const id = q.skin orelse {
                scene.put(q.mesh, where.mul(p.world[q.node]), l, null);
                continue;
            };
            if (last != id) {
                const k = &s.file.skins[id];
                const got = scene.takeJoints(k.joints.len) orelse {
                    scene.dropped += 1;
                    continue;
                };
                for (got.joints, k.joints, k.inverse) |*o, j, inverse| o.* = sc.rows(p.world[j].mul(inverse));
                first = got.first;
                last = id;
            }
            scene.put(q.mesh, where, l, first);
        }
    }
};

fn valueAt(k: *const glb.Track, t: f32) V {
    const times = k.times;
    const each: usize = if (k.ease == .cubic) 3 else 1;
    const mid = each / 2;
    if (!(t > times[0])) return k.values[mid];
    const end = times.len - 1;
    if (t >= times[end]) return k.values[end * each + mid];
    const i = std.sort.upperBound(f32, times, t, struct {
        fn order(a: f32, b: f32) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) - 1;
    const span = times[i + 1] - times[i];
    const f = (t - times[i]) / span;
    const a = k.values[i * each + mid];
    const b = k.values[(i + 1) * each + mid];
    switch (k.ease) {
        .step => return a,
        .linear => return if (k.path == .turn) slerp(a, b, f) else m.mix(a, b, f),
        .cubic => {
            const out = k.values[i * 3 + 2] * all(span);
            const in = k.values[(i + 1) * 3] * all(span);
            const f2 = f * f;
            const f3 = f2 * f;
            const v = a * all(2 * f3 - 3 * f2 + 1) + out * all(f3 - 2 * f2 + f) + b * all(3 * f2 - 2 * f3) + in * all(f3 - f2);
            return if (k.path == .turn) unit(v) else v;
        },
    }
}

fn unit(v: V) V {
    return v / all(@max(@sqrt(@reduce(.Add, v * v)), 1e-12));
}
/// Between two turns the short way round, at an even speed.
fn slerp(a: V, to: V, f: f32) V {
    var c = @reduce(.Add, a * to);
    const b = if (c < 0) -to else to;
    c = @abs(c);
    if (c > 0.9995) return unit(m.mix(a, b, f));
    const angle = std.math.acos(c);
    const s = @sin(angle);
    return a * all(@sin((1 - f) * angle) / s) + b * all(@sin(f * angle) / s);
}

test "a turn goes the short way round, whichever of its two quaternions a key holds" {
    const t = std.testing;
    const half = @sqrt(0.5);
    var times = [_]f32{ 0, 1 };
    var keys = [_]V{ .{ 0, 0, 0, 1 }, .{ 0, -half, 0, -half } };
    const k = glb.Track{ .node = 0, .path = .turn, .ease = .linear, .times = &times, .values = &keys };
    // An eighth of a turn, half way to a quarter.
    const z = (Trs{ .turn = valueAt(&k, 0.5) }).placement().z;
    try t.expectApproxEqAbs(@as(f32, half), z[0], 1e-5);
    try t.expectApproxEqAbs(@as(f32, half), z[2], 1e-5);
}
