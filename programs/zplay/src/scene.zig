//! One frame, described: a camera, lights and a list of placed meshes. A program fills a `Scene`
//! each frame; either renderer draws it. Nothing here allocates after `init`.

const std = @import("std");
const m = @import("math.zig");
const mesh = @import("mesh.zig");
const glb = @import("glb.zig");
const textures = @import("texture.zig");
const Grid = @import("grid.zig").Grid;
const V = m.V;
const v3 = m.v3;
const all = m.all;
const Placement = m.Placement;

pub const MeshId = enum(u16) { _ };
pub const max_meshes = 512;

/// Every mesh, end to end in one pair of arrays. Filled while loading.
pub const Meshes = struct {
    gpa: std.mem.Allocator,
    verts: std.ArrayList(mesh.Vertex) = .empty,
    tris: std.ArrayList([3]u32) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    /// What meshes from files have besides: a second array of vertex data, and materials.
    extras: std.ArrayList(glb.Extra) = .empty,
    materials: std.ArrayList(textures.Material) = .empty,
    textures: std.ArrayList(textures.Texture) = .empty,

    /// Triangles count vertices from the mesh's own first.
    pub const Range = struct { vert: u32, verts: u32, tri: u32, tris: u32, skin: ?Skin = null };
    /// Where a textured mesh's extras begin, and its material.
    pub const Skin = struct { extra: u32, material: u16 };

    pub fn deinit(s: *Meshes) void {
        s.verts.deinit(s.gpa);
        s.tris.deinit(s.gpa);
        s.ranges.deinit(s.gpa);
        s.extras.deinit(s.gpa);
        s.materials.deinit(s.gpa);
        for (s.textures.items) |*t| t.deinit(s.gpa);
        s.textures.deinit(s.gpa);
    }
    /// Take what a builder holds, and empty it.
    pub fn add(s: *Meshes, b: *mesh.Builder) !MeshId {
        if (s.ranges.items.len == max_meshes) return error.TooManyMeshes;
        const r = Range{ .vert = @intCast(s.verts.items.len), .verts = @intCast(b.verts.items.len), .tri = @intCast(s.tris.items.len), .tris = @intCast(b.tris.items.len) };
        try s.verts.appendSlice(s.gpa, b.verts.items);
        try s.tris.appendSlice(s.gpa, b.tris.items);
        try s.ranges.append(s.gpa, r);
        b.clear();
        return @enumFromInt(s.ranges.items.len - 1);
    }
};

pub const Blend = enum(u2) {
    solid,
    /// Mixed over what is behind by `Look.alpha`. Drawn in the order added.
    glass,
    /// Added to what is behind.
    light,
};

pub const Look = struct {
    /// Multiplies the mesh's own colours.
    tint: V = .{ 1, 1, 1, 0 },
    alpha: f32 = 1,
    /// Light it gives off itself.
    glow: V = .{ 0, 0, 0, 0 },
    /// `glow` shows only where the shape turns away: an outline against a dark ground.
    outline: bool = false,
    blend: Blend = .solid,
    /// Shaded, and shadowed; otherwise its colour is final.
    lit: bool = true,
    casts: bool = true,
    /// Shows the grid's marks on what faces up.
    board: bool = false,
    /// Darkens where the grid is not seen.
    fogged: bool = false,
};

pub const flag_unlit: u32 = 1;
pub const flag_board: u32 = 2;
pub const flag_fogged: u32 = 4;
pub const flag_outline: u32 = 8;
/// The vertices follow joints; the first joint's number is in the bits from `joint_shift`.
pub const flag_jointed: u32 = 16;
pub const joint_shift = 8;

/// A placement by rows, as the shaders take it.
pub const Rows = [3][4]f32;
pub fn rows(at: Placement) Rows {
    var o: Rows = undefined;
    inline for (0..3) |k| o[k] = .{ at.x[k], at.y[k], at.z[k], at.at[k] };
    return o;
}

/// 80 bytes, read by the shaders: the placement by rows, then the look.
pub const Instance = extern struct {
    rows: Rows,
    tint: [4]f32,
    glow: [3]f32,
    flags: u32,
};

pub const Item = struct { mesh: MeshId, blend: Blend, casts: bool, inst: Instance };

pub const Camera = struct {
    eye: V = v3(0, 10, 10),
    target: V = all(0),
    /// Turns the picture about its middle; for shake.
    roll: f32 = 0,
    /// Height of the view over its distance.
    fov: f32 = 0.52,
    near: f32 = 0.5,

    pub const Axes = struct { right: V, up: V, forward: V };
    pub fn axes(c: Camera) Axes {
        const f = m.normalize(c.target - c.eye);
        const r0 = m.normalize(m.cross(f, v3(0, 1, 0)));
        const up0 = m.cross(r0, f);
        const r = r0 * all(@cos(c.roll)) + up0 * all(@sin(c.roll));
        return .{ .right = r, .up = m.cross(r, f), .forward = f };
    }
    /// Pixels for one unit at distance 1, for a picture `h` pixels high.
    pub fn focal(c: Camera, h: f32) f32 {
        return h / (2 * @tan(c.fov / 2));
    }
    /// Where a point falls in a w by h picture, and its distance along the view; behind the
    /// camera is null.
    pub fn project(c: Camera, p: V, w: f32, h: f32) ?[3]f32 {
        const a = c.axes();
        const q = p - c.eye;
        const z = m.dot(q, a.forward);
        if (z < c.near) return null;
        const f = c.focal(h) / z;
        return .{ w / 2 + m.dot(q, a.right) * f, h / 2 - m.dot(q, a.up) * f, z };
    }
    pub fn ray(c: Camera, x: f32, y: f32, w: f32, h: f32) Ray {
        const a = c.axes();
        const f = c.focal(h);
        return .{ .from = c.eye, .dir = m.normalize(a.forward + a.right * all((x - w / 2) / f) + a.up * all((h / 2 - y) / f)) };
    }
};

pub const Ray = struct {
    from: V,
    dir: V,

    /// How far along the ray an upright capsule is, if the ray passes within `r` of it.
    pub fn capsule(s: Ray, foot: V, top: V, r: f32) ?f32 {
        const u = top - foot;
        const w = s.from - foot;
        const b = m.dot(s.dir, u);
        const c = m.dot(u, u);
        const d = m.dot(s.dir, w);
        const e = m.dot(u, w);
        const den = c - b * b;
        const k = std.math.clamp(if (den > 1e-6) (e - b * d) / den else 0, 0, 1);
        const t = @max(0, m.dot(foot + u * all(k) - s.from, s.dir));
        const gap = s.from + s.dir * all(t) - (foot + u * all(k));
        return if (m.dot(gap, gap) < r * r) t else null;
    }
};

pub const Lamp = extern struct {
    at: [3]f32 = .{ 0, 0, 0 },
    /// Where its light ends.
    reach: f32 = 1,
    color: [3]f32 = .{ 0, 0, 0 },
    /// Cosine of the angle from `aim` where a spotlight's edge ends; -1 shines all round.
    cone: f32 = -1,
    aim: [3]f32 = .{ 0, -1, 0 },
    /// How far inside that edge, in cosine, the light is full.
    soft: f32 = 0.06,
};
pub const max_lamps = 16;

pub const Light = struct {
    /// Toward the sun.
    sun: V = .{ -0.45, 0.8, 0.35, 0 },
    sun_color: V = .{ 2.6, 2.3, 1.9, 0 },
    /// Light from above and from below, on what faces there.
    sky: V = .{ 0.5, 0.62, 0.8, 0 },
    ground: V = .{ 0.3, 0.24, 0.18, 0 },
    /// The picture behind everything, and what far things fade to.
    zenith: V = .{ 0.1, 0.25, 0.5, 0 },
    horizon: V = .{ 0.5, 0.6, 0.7, 0 },
    /// Distance at which fading begins, and how fast it goes from there.
    haze_from: f32 = 60,
    haze: f32 = 0.01,
    /// Half the side of the square around `shadow_at` that has shadows.
    shadow_reach: f32 = 14,
    shadow_at: V = .{ 0, 0, 0, 0 },
    /// Slow patches of shade drifting over the ground, 0 to 1.
    clouds: f32 = 0,
    exposure: f32 = 1,
};

/// Effects only the GPU has. All off, it draws what the software renderer draws.
pub const Effects = struct {
    occlusion: f32 = 1,
    bloom: f32 = 0.5,
    vignette: f32 = 0.35,

    pub const none = Effects{ .occlusion = 0, .bloom = 0, .vignette = 0 };
};

pub const Scene = struct {
    meshes: *const Meshes,
    items: []Item,
    n: usize = 0,
    /// Items refused because the list was full; a program should see 0.
    dropped: usize = 0,
    n_lamps: usize = 0,
    joints: []Rows = &.{},
    n_joints: usize = 0,
    camera: Camera = .{},
    light: Light = .{},
    lamps: [max_lamps]Lamp = @splat(.{}),
    grid: ?*const Grid = null,
    effects: Effects = .{},
    time: f32 = 0,

    pub fn init(gpa: std.mem.Allocator, meshes: *const Meshes, max_items: usize) !Scene {
        return .{ .meshes = meshes, .items = try gpa.alloc(Item, max_items) };
    }
    pub fn deinit(s: *Scene, gpa: std.mem.Allocator) void {
        gpa.free(s.items);
        gpa.free(s.joints);
    }

    /// Start a frame.
    pub fn begin(s: *Scene) void {
        s.n = 0;
        s.dropped = 0;
        s.n_lamps = 0;
        s.n_joints = 0;
        s.lamps = @splat(.{});
    }

    pub fn lamp(s: *Scene, l: Lamp) void {
        if (s.n_lamps == max_lamps) {
            s.dropped += 1;
            return;
        }
        s.lamps[s.n_lamps] = l;
        s.n_lamps += 1;
    }

    /// Room for this many moving joints a frame, over all models.
    pub fn allowJoints(s: *Scene, gpa: std.mem.Allocator, n: usize) !void {
        s.joints = try gpa.realloc(s.joints, n);
    }
    /// Set joints aside for this frame. Null if they do not fit.
    pub fn takeJoints(s: *Scene, n: usize) ?struct { first: u32, joints: []Rows } {
        if (n > s.joints.len - s.n_joints) return null;
        defer s.n_joints += n;
        return .{ .first = @intCast(s.n_joints), .joints = s.joints[s.n_joints..][0..n] };
    }

    pub fn add(s: *Scene, id: MeshId, at: Placement, look: Look) void {
        s.put(id, at, look, null);
    }
    /// `first` is where the mesh's joints begin in this frame's.
    pub fn put(s: *Scene, id: MeshId, at: Placement, look: Look, first: ?u32) void {
        if (s.n == s.items.len) {
            s.dropped += 1;
            return;
        }
        var flags: u32 = 0;
        if (!look.lit) flags |= flag_unlit;
        if (look.board) flags |= flag_board;
        if (look.fogged) flags |= flag_fogged;
        if (look.outline) flags |= flag_outline;
        var i = Instance{ .rows = undefined, .tint = .{ look.tint[0], look.tint[1], look.tint[2], look.alpha }, .glow = .{ look.glow[0], look.glow[1], look.glow[2] }, .flags = flags };
        if (first) |k| i.flags |= flag_jointed | k << joint_shift;
        i.rows = rows(at);
        s.items[s.n] = .{ .mesh = id, .blend = look.blend, .casts = look.casts and look.blend == .solid, .inst = i };
        s.n += 1;
    }

    pub const Batch = struct { mesh: MeshId, first: u32, count: u32, casts: bool };

    /// Put the solid items in `out` by mesh, those that cast shadows first, then the rest in
    /// order. Returns the batches and how many of them are solid and how many glass.
    pub fn sort(s: *const Scene, out: []Instance, batches: []Batch) struct { all: []Batch, solid: usize, glass: usize } {
        std.debug.assert(out.len >= s.n);
        var count: [2][max_meshes]u32 = @splat(@splat(0));
        for (s.items[0..s.n]) |*i| if (i.blend == .solid) {
            count[@intFromBool(!i.casts)][@intFromEnum(i.mesh)] += 1;
        };
        var at: u32 = 0;
        var nb: usize = 0;
        for (0..2) |k| for (0..s.meshes.ranges.items.len) |id| {
            const c = count[k][id];
            if (c == 0) continue;
            batches[nb] = .{ .mesh = @enumFromInt(id), .first = at, .count = c, .casts = k == 0 };
            nb += 1;
            count[k][id] = at;
            at += c;
        };
        const solid = nb;
        for (s.items[0..s.n]) |*i| if (i.blend == .solid) {
            const c = &count[@intFromBool(!i.casts)][@intFromEnum(i.mesh)];
            out[c.*] = i.inst;
            c.* += 1;
        };
        var glass: usize = 0;
        for ([_]Blend{ .glass, .light }) |kind| {
            for (s.items[0..s.n]) |*i| if (i.blend == kind) {
                out[at] = i.inst;
                const same = nb > solid and batches[nb - 1].mesh == i.mesh and (kind == .glass or nb > glass);
                if (same) batches[nb - 1].count += 1 else {
                    if (nb == batches.len) break;
                    batches[nb] = .{ .mesh = i.mesh, .first = at, .count = 1, .casts = false };
                    nb += 1;
                }
                at += 1;
            };
            if (kind == .glass) glass = nb;
        }
        return .{ .all = batches[0..nb], .solid = solid, .glass = glass - solid };
    }
};

test "projecting a point and casting a ray back meet" {
    const t = std.testing;
    const c = Camera{ .eye = v3(3, 9, 11), .target = v3(0, 1, 0), .roll = 0.1 };
    const p = v3(1.5, 0.4, -2);
    const s = c.project(p, 800, 500).?;
    const r = c.ray(s[0], s[1], 800, 500);
    const d = p - r.from;
    try t.expectApproxEqAbs(m.length(d), m.dot(d, r.dir), 1e-3);
    try t.expect(r.capsule(p, p + v3(0, 1, 0), 0.05) != null);
    try t.expect(r.capsule(p + v3(1, 0, 0), p + v3(1, 1, 0), 0.05) == null);
    try t.expect(c.project(v3(6, 17, 22), 800, 500) == null);
}

test "sorting keeps every item once, casters first, and glass in order" {
    const t = std.testing;
    var ms = Meshes{ .gpa = t.allocator };
    defer ms.deinit();
    var b = mesh.Builder{ .gpa = t.allocator };
    defer b.deinit();
    var ids: [3]MeshId = undefined;
    for (&ids) |*id| {
        try b.egg(mesh.paint(0), .{ 0, 0, 0 }, .{ 0.03, 0.03, 0.03 }, .{ 0, 0, 0 });
        id.* = try ms.add(&b);
    }
    var s = try Scene.init(t.allocator, &ms, 100);
    defer s.deinit(t.allocator);
    for (0..100) |i| s.add(ids[i * 7 % 3], .move(v3(@floatFromInt(i), 0, 0)), .{ .blend = @enumFromInt(i % 3), .casts = i % 4 != 0 });
    s.add(ids[0], .{}, .{});
    try t.expectEqual(@as(usize, 1), s.dropped);
    var out: [100]Instance = undefined;
    var batches: [100]Scene.Batch = undefined;
    const r = s.sort(&out, &batches);
    var seen: [100]bool = @splat(false);
    var last: f32 = -1;
    for (r.all, 0..) |q, k| for (out[q.first..][0..q.count]) |i| {
        const id: usize = @intFromFloat(i.rows[0][3]);
        try t.expect(!seen[id]);
        seen[id] = true;
        try t.expectEqual(ids[id * 7 % 3], q.mesh);
        try t.expectEqual(k < r.solid, id % 3 == 0);
        if (k < r.solid) try t.expectEqual(id % 4 != 0, q.casts);
        if (k >= r.solid and k < r.solid + r.glass) {
            try t.expect(id % 3 == 1 and i.rows[0][3] > last);
            last = i.rows[0][3];
        }
    };
    for (seen) |x| try t.expect(x);
}
