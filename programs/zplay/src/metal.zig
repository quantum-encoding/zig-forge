//! Draws a `Scene` with Metal: a shadow map, a half-size depth picture for ambient occlusion, the
//! scene with four samples a pixel in high range, bloom, and a last pass that develops the picture
//! and lays the flat layer over it.
//!
//! Everything a frame writes lives in one of three slots, so the CPU can fill the next while the
//! GPU still reads the last. Drawing a frame allocates nothing unless the picture's size, the
//! meshes or a list's capacity changed.

const std = @import("std");
const zwin = @import("zwin");
const objc = zwin.objc;
const mt = zwin.metal;
const gpu = @import("gpu.zig");
const sc = @import("scene.zig");
const ui = @import("ui.zig");
const gr = @import("grid.zig");
const mesh = @import("mesh.zig");
const view = @import("view.zig");
const glb = @import("glb.zig");
const tx = @import("texture.zig");
const Id = objc.Id;

const slots = 3;
const levels = 5;
const max_batches = 1024;

const Slot = struct {
    view: mt.Buffer(view.View),
    instances: mt.Buffer(sc.Instance),
    cells: mt.Buffer(gr.Cell),
    quads: mt.Buffer(ui.Quad),
    joints: ?mt.Buffer(sc.Rows) = null,
    /// The flat layer's own pictures, and which version of them. One a slot, so that a program may
    /// change them every frame.
    sheet: ?Id = null,
    sheet_size: [2]u32 = .{ 0, 0 },
    sheet_version: u32 = 0,
    /// The commands that read this slot, until they are known to be done.
    running: ?Id = null,
};

const Pictures = struct {
    w: u32,
    h: u32,
    color: Id,
    depth: Id,
    picture: Id,
    small_depth: Id,
    open: [2]Id,
    down: [levels]Id,
    up: [levels - 1]Id,

    fn release(p: *const Pictures) void {
        for ([_]Id{ p.color, p.depth, p.picture, p.small_depth, p.open[0], p.open[1] }) |t| objc.release(t);
        for (p.down) |t| objc.release(t);
        for (p.up) |t| objc.release(t);
    }
};

/// The same drawing for meshes made in code and for meshes from files.
const Pair = struct {
    plain: Id,
    model: Id,

    fn release(p: Pair) void {
        objc.release(p.plain);
        objc.release(p.model);
    }
};

pub const Renderer = struct {
    device: mt.Device,
    lib: Id,
    solid: Pair,
    glass: Pair,
    light: Pair,
    sky: Id,
    depth_only: Pair,
    shadow: Pair,
    finish: Id,
    flat: Id,
    nearer: Id,
    nearer_same: Id,
    always: Id,
    closer_to_sun: Id,
    occlude: mt.Kernel,
    soften: mt.Kernel,
    shrink: mt.Kernel,
    grow: mt.Kernel,
    shadow_map: Id,
    glyphs: Id,
    glyphs_drawn: u64 = 0,
    verts: ?mt.Buffer(mesh.Vertex) = null,
    index: ?mt.Buffer(u32) = null,
    extras: ?mt.Buffer(glb.Extra) = null,
    /// The scene's textures, as many as are loaded, and one white texel for a map a material lacks.
    maps: [tx.max_textures]Id = undefined,
    n_maps: usize = 0,
    white: Id,
    /// By how each axis wraps.
    samplers: [3][3]Id,
    loaded: usize = 0,
    slot: [slots]Slot,
    frame: usize = 0,
    pictures: ?Pictures = null,
    batches: [max_batches]sc.Scene.Batch = undefined,
    /// Seconds the GPU spent on the last frame known to be done.
    gpu_seconds: f64 = 0,

    /// The most of each in one frame; drawing more is an error.
    pub const Limits = struct { items: usize, quads: usize, cells: usize = 1024 };

    pub fn init(d: mt.Device, limits: Limits) !Renderer {
        const lib = try d.library(@embedFile("shaders.metal"));
        var r: Renderer = .{
            .device = d,
            .lib = lib,
            .solid = try pair(d, lib, .{ .vertex = "scene_vertex", .fragment = "solid_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4 }, "model_vertex", "model_solid_fragment"),
            .glass = try pair(d, lib, .{ .vertex = "scene_vertex", .fragment = "glass_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4, .blend = .premultiplied }, "model_vertex", "model_glass_fragment"),
            .light = try pair(d, lib, .{ .vertex = "scene_vertex", .fragment = "light_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4, .blend = .add }, "model_vertex", "model_light_fragment"),
            .sky = try gpu.pipeline(d, lib, .{ .vertex = "screen_vertex", .fragment = "sky_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4 }),
            .depth_only = try pair(d, lib, .{ .vertex = "depth_vertex", .depth = .depth32 }, "model_depth_vertex", null),
            .shadow = try pair(d, lib, .{ .vertex = "shadow_vertex", .depth = .depth32 }, "model_shadow_vertex", null),
            .finish = try gpu.pipeline(d, lib, .{ .vertex = "screen_vertex", .fragment = "finish_fragment", .color = .bgra8 }),
            .flat = try gpu.pipeline(d, lib, .{ .vertex = "flat_vertex", .fragment = "flat_fragment", .color = .bgra8, .blend = .over }),
            .nearer = gpu.depthState(d, .greater_equal, true),
            .nearer_same = gpu.depthState(d, .greater_equal, false),
            .always = gpu.depthState(d, .always, false),
            .closer_to_sun = gpu.depthState(d, .less_equal, true),
            .occlude = try d.kernel(lib, "occlude"),
            .soften = try d.kernel(lib, "soften"),
            .shrink = try d.kernel(lib, "shrink"),
            .grow = try d.kernel(lib, "grow"),
            .shadow_map = try gpu.texture(d, .{ .format = .depth32, .w = view.shadow_size, .h = view.shadow_size, .target = true }),
            .glyphs = try gpu.texture(d, .{ .format = .r8, .w = ui.atlas_size, .h = ui.atlas_size, .layers = ui.atlas_pages, .shared = true }),
            .white = try gpu.texture(d, .{ .format = .bgra8, .w = 1, .h = 1, .shared = true }),
            .samplers = undefined,
            .slot = undefined,
        };
        gpu.uploadLevel(r.white, 0, &.{0xffffffff}, 1, 1);
        for (&r.samplers, 0..) |*row, x| for (row, 0..) |*o, y| {
            o.* = gpu.sampler(d, wrap(@enumFromInt(x)), wrap(@enumFromInt(y)));
        };
        for (&r.slot) |*s| s.* = .{
            .view = try d.buffer(view.View, 1),
            .instances = try d.buffer(sc.Instance, limits.items),
            .cells = try d.buffer(gr.Cell, limits.cells),
            .quads = try d.buffer(ui.Quad, limits.quads),
        };
        return r;
    }

    fn pair(d: mt.Device, lib: Id, o: gpu.PipelineOptions, vertex: []const u8, fragment: ?[]const u8) !Pair {
        var q = o;
        q.vertex = vertex;
        q.fragment = fragment;
        return .{ .plain = try gpu.pipeline(d, lib, o), .model = try gpu.pipeline(d, lib, q) };
    }
    fn wrap(w: glb.Wrap) gpu.Wrap {
        return switch (w) {
            .repeat => .repeat,
            .clamp => .clamp,
            .mirror => .mirror,
        };
    }

    pub fn deinit(r: *Renderer) void {
        for (&r.slot) |*s| {
            r.settle(s);
            s.view.deinit();
            s.instances.deinit();
            s.cells.deinit();
            s.quads.deinit();
            if (s.joints) |b| b.deinit();
            if (s.sheet) |t| objc.release(t);
        }
        if (r.pictures) |*p| p.release();
        if (r.verts) |b| b.deinit();
        if (r.index) |b| b.deinit();
        if (r.extras) |b| b.deinit();
        for (r.maps[0..r.n_maps]) |t| objc.release(t);
        for (r.samplers) |row| for (row) |q| objc.release(q);
        inline for (.{ "solid", "glass", "light", "depth_only", "shadow" }) |n| @field(r, n).release();
        inline for (.{ "occlude", "soften", "shrink", "grow" }) |n| @field(r, n).deinit();
        inline for (.{ "white", "sky", "finish", "flat", "nearer", "nearer_same", "always", "closer_to_sun", "shadow_map", "glyphs", "lib" }) |n| objc.release(@field(r, n));
    }

    /// Wait until the GPU has let go of a slot.
    fn settle(r: *Renderer, s: *Slot) void {
        const b = s.running orelse return;
        const c = mt.Commands{ .buffer = b };
        // Commands that were never committed, because the frame ended in an error, never finish.
        const committed: usize = 2;
        if (objc.msg(usize, b, "status", .{}) >= committed) {
            c.wait() catch {};
            r.gpu_seconds = c.gpuSeconds();
        }
        objc.release(b);
        s.running = null;
    }

    /// Copy meshes that were added since the last frame.
    fn load(r: *Renderer, m: *const sc.Meshes) !void {
        if (r.loaded == m.ranges.items.len) return;
        for (&r.slot) |*s| r.settle(s);
        if (r.verts) |b| b.deinit();
        if (r.index) |b| b.deinit();
        r.verts = null;
        r.index = null;
        r.verts = try r.device.buffer(mesh.Vertex, m.verts.items.len);
        r.index = try r.device.buffer(u32, m.tris.items.len * 3);
        @memcpy(r.verts.?.items, m.verts.items);
        @memcpy(std.mem.sliceAsBytes(r.index.?.items), std.mem.sliceAsBytes(m.tris.items));
        if (r.extras) |b| b.deinit();
        r.extras = null;
        r.extras = try r.device.buffer(glb.Extra, @max(m.extras.items.len, 1));
        @memcpy(r.extras.?.items[0..m.extras.items.len], m.extras.items);
        for (m.textures.items[r.n_maps..]) |*t| {
            const id = try gpu.texture(r.device, .{ .format = if (t.srgb) .bgra8_srgb else .bgra8, .w = t.w, .h = t.h, .levels = t.levels, .shared = true });
            for (0..t.levels) |k| {
                const l = t.level(@intCast(k));
                gpu.uploadLevel(id, k, l.pixels, l.w, l.h);
            }
            r.maps[r.n_maps] = id;
            r.n_maps += 1;
        }
        r.loaded = m.ranges.items.len;
    }

    fn resize(r: *Renderer, w: u32, h: u32) !void {
        if (r.pictures) |*p| {
            if (p.w == w and p.h == h) return;
            for (&r.slot) |*s| r.settle(s);
            p.release();
            r.pictures = null;
        }
        const d = r.device;
        var p: Pictures = undefined;
        p.w = w;
        p.h = h;
        p.color = try gpu.texture(d, .{ .format = .rgba16f, .w = w, .h = h, .samples = 4, .target = true, .memoryless = true });
        p.depth = try gpu.texture(d, .{ .format = .depth32, .w = w, .h = h, .samples = 4, .target = true, .memoryless = true });
        p.picture = try gpu.texture(d, .{ .format = .rgba16f, .w = w, .h = h, .target = true });
        const hw = @max(w / 2, 1);
        const hh = @max(h / 2, 1);
        p.small_depth = try gpu.texture(d, .{ .format = .depth32, .w = hw, .h = hh, .target = true });
        for (&p.open) |*t| t.* = try gpu.texture(d, .{ .format = .r8, .w = hw, .h = hh, .write = true });
        for (&p.down, 1..) |*t, i| t.* = try gpu.texture(d, .{ .format = .rgba16f, .w = @max(w >> @intCast(i), 1), .h = @max(h >> @intCast(i), 1), .write = true });
        for (&p.up, 1..) |*t, i| t.* = try gpu.texture(d, .{ .format = .rgba16f, .w = @max(w >> @intCast(i), 1), .h = @max(h >> @intCast(i), 1), .write = true });
        r.pictures = p;
    }

    /// Encode a frame into the window's commands.
    pub fn draw(r: *Renderer, scene: *const sc.Scene, flat: ?*const ui.Ui, target: mt.Target) !void {
        if (scene.n > r.slot[0].instances.items.len) return error.TooManyItems;
        if (scene.grid) |g| if (g.cells.len > r.slot[0].cells.items.len) return error.GridTooLarge;
        if (flat) |u| if (u.n > r.slot[0].quads.items.len) return error.TooManyQuads;
        try r.load(scene.meshes);
        try r.resize(target.width, target.height);
        const s = &r.slot[r.frame % slots];
        r.frame += 1;
        r.settle(s);
        s.running = objc.retain(target.commands.buffer);

        s.view.items[0] = view.View.of(scene, target.width, target.height);
        const sorted = scene.sort(s.instances.items, &r.batches);
        if (scene.grid) |g| @memcpy(s.cells.items[0..g.cells.len], g.cells);
        if (s.joints == null or s.joints.?.items.len < scene.joints.len) {
            if (s.joints) |b| b.deinit();
            s.joints = null;
            s.joints = try r.device.buffer(sc.Rows, @max(scene.joints.len, 1));
        }
        @memcpy(s.joints.?.items[0..scene.n_joints], scene.joints[0..scene.n_joints]);
        const c = target.commands;
        const p = &r.pictures.?;
        const solid = sorted.all[0..sorted.solid];
        const fx = scene.effects;

        {
            const pass = gpu.Pass.begin(c, .{ .depth = r.shadow_map, .clear_depth = 1, .keep_depth = true });
            pass.depth(r.closer_to_sun);
            pass.cullBack();
            r.bind(pass, s);
            // Casters come first.
            var casters: usize = 0;
            while (casters < solid.len and solid[casters].casts) casters += 1;
            r.run(pass, scene.meshes, solid[0..casters], r.shadow, false);
            pass.end();
        }
        if (fx.occlusion > 0) {
            const pass = gpu.Pass.begin(c, .{ .depth = p.small_depth, .clear_depth = 0, .keep_depth = true });
            pass.depth(r.nearer);
            pass.cullBack();
            r.bind(pass, s);
            r.run(pass, scene.meshes, solid, r.depth_only, false);
            pass.end();
            const half = mt.Size{ .w = @max(p.w / 2, 1), .h = @max(p.h / 2, 1) };
            c.dispatch(r.occlude, half, .{ p.small_depth, p.open[0], s.view });
            c.dispatch(r.soften, half, .{ p.open[0], p.open[1], p.small_depth });
        }
        {
            const pass = gpu.Pass.begin(c, .{ .color = p.color, .resolve = p.picture, .depth = p.depth, .clear_depth = 0 });
            pass.fragmentBuffer(s.view.id, 0, 0);
            pass.fragmentBuffer(s.cells.id, 0, 1);
            pass.fragmentTexture(r.shadow_map, 0);
            pass.fragmentTexture(p.open[1], 1);
            pass.use(r.sky);
            pass.depth(r.always);
            pass.triangle();
            pass.depth(r.nearer);
            pass.cullBack();
            r.bind(pass, s);
            r.run(pass, scene.meshes, solid, r.solid, true);
            pass.depth(r.nearer_same);
            r.run(pass, scene.meshes, sorted.all[sorted.solid..][0..sorted.glass], r.glass, true);
            r.run(pass, scene.meshes, sorted.all[sorted.solid + sorted.glass ..], r.light, true);
            pass.end();
        }
        if (fx.bloom > 0) {
            var from = p.picture;
            for (p.down, 1..) |t, i| {
                c.dispatch(r.shrink, .{ .w = @max(p.w >> @intCast(i), 1), .h = @max(p.h >> @intCast(i), 1) }, .{ from, t, @as(f32, if (i == 1) 1.15 else 0) });
                from = t;
            }
            var i: usize = levels - 1;
            while (i > 0) : (i -= 1) {
                c.dispatch(r.grow, .{ .w = @max(p.w >> @intCast(i), 1), .h = @max(p.h >> @intCast(i), 1) }, .{ from, p.down[i - 1], p.up[i - 1] });
                from = p.up[i - 1];
            }
        }
        const pass = gpu.Pass.begin(c, .{ .color = target.texture });
        pass.use(r.finish);
        pass.fragmentBuffer(s.view.id, 0, 0);
        pass.fragmentTexture(p.picture, 0);
        pass.fragmentTexture(p.up[0], 1);
        pass.triangle();
        if (flat) |u| if (u.n > 0) {
            const drawn = u.fonts.cache.rasterized;
            if (drawn != r.glyphs_drawn) {
                for (u.fonts.cache.atlas.pages.items, 0..) |q, k| gpu.upload(r.glyphs, k, q.data, ui.atlas_size, ui.atlas_size);
                r.glyphs_drawn = drawn;
            }
            if (u.sheet) |q| if (q.version != s.sheet_version or s.sheet == null) {
                if (s.sheet == null or s.sheet_size[0] != q.w or s.sheet_size[1] != q.h) {
                    if (s.sheet) |t| objc.release(t);
                    s.sheet = null;
                    s.sheet = try gpu.texture(r.device, .{ .format = .bgra8, .w = q.w, .h = q.h, .shared = true });
                    s.sheet_size = .{ q.w, q.h };
                }
                gpu.uploadLevel(s.sheet.?, 0, q.pixels, q.w, q.h);
                s.sheet_version = q.version;
            };
            @memcpy(s.quads.items[0..u.n], u.quads[0..u.n]);
            pass.use(r.flat);
            pass.vertexBuffer(s.quads.id, 0, 0);
            pass.vertexBuffer(s.view.id, 0, 1);
            pass.fragmentBuffer(s.quads.id, 0, 0);
            pass.fragmentTexture(r.glyphs, 0);
            pass.fragmentTexture(s.sheet orelse r.white, 1);
            pass.quads(u.n);
        };
        pass.end();
    }

    fn bind(r: *Renderer, pass: gpu.Pass, s: *const Slot) void {
        pass.vertexBuffer(r.verts.?.id, 0, 0);
        pass.vertexBuffer(s.instances.id, 0, 1);
        pass.vertexBuffer(s.view.id, 0, 2);
        pass.vertexBuffer(s.joints.?.id, 0, 4);
    }
    /// Draw batches in order, changing pipelines where meshes from files begin and end.
    fn run(r: *Renderer, pass: gpu.Pass, m: *const sc.Meshes, batches: []const sc.Scene.Batch, with: Pair, painted: bool) void {
        var now: ?bool = null;
        for (batches) |b| {
            const g = &m.ranges.items[@intFromEnum(b.mesh)];
            if (now == null or now.? != (g.skin != null)) {
                now = g.skin != null;
                pass.use(if (now.?) with.model else with.plain);
                pass.vertexBuffer(r.verts.?.id, 0, 0);
            }
            const skin = g.skin orelse {
                pass.indexed(r.index.?.id, g.tri * 3, g.tris * 3, g.vert, b.first, b.count);
                continue;
            };
            pass.vertexBuffer(r.verts.?.id, g.vert * @sizeOf(mesh.Vertex), 0);
            pass.vertexBuffer(r.extras.?.id, skin.extra * @sizeOf(glb.Extra), 3);
            if (painted) {
                const q = &m.materials.items[skin.material];
                pass.fragmentValue(&q.numbers, 2);
                for (q.maps, 0..) |map, k| {
                    pass.fragmentTexture(if (map) |t| r.maps[@intFromEnum(t.id)] else r.white, 2 + k);
                    const w = if (map) |t| t.wrap else .{ .repeat, .repeat };
                    pass.fragmentSampler(r.samplers[@intFromEnum(w[0])][@intFromEnum(w[1])], k);
                }
            }
            pass.indexed(r.index.?.id, g.tri * 3, g.tris * 3, 0, b.first, b.count);
        }
    }
};
