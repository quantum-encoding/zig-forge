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
const Id = objc.Id;

const slots = 3;
const levels = 5;
const max_batches = 1024;

const Slot = struct {
    view: mt.Buffer(view.View),
    instances: mt.Buffer(sc.Instance),
    cells: mt.Buffer(gr.Cell),
    quads: mt.Buffer(ui.Quad),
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

pub const Renderer = struct {
    device: mt.Device,
    lib: Id,
    solid: Id,
    glass: Id,
    light: Id,
    sky: Id,
    depth_only: Id,
    shadow: Id,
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
    loaded: usize = 0,
    slot: [slots]Slot,
    frame: usize = 0,
    pictures: ?Pictures = null,
    batches: [max_batches]sc.Scene.Batch = undefined,
    /// Seconds the GPU spent on the last frame known to be done.
    gpu_seconds: f64 = 0,

    pub const Limits = struct { items: usize, quads: usize, cells: usize = 1024 };

    pub fn init(d: mt.Device, limits: Limits) !Renderer {
        const lib = try d.library(@embedFile("shaders.metal"));
        var r: Renderer = .{
            .device = d,
            .lib = lib,
            .solid = try gpu.pipeline(d, lib, .{ .vertex = "scene_vertex", .fragment = "solid_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4 }),
            .glass = try gpu.pipeline(d, lib, .{ .vertex = "scene_vertex", .fragment = "glass_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4, .blend = .premultiplied }),
            .light = try gpu.pipeline(d, lib, .{ .vertex = "scene_vertex", .fragment = "light_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4, .blend = .add }),
            .sky = try gpu.pipeline(d, lib, .{ .vertex = "screen_vertex", .fragment = "sky_fragment", .color = .rgba16f, .depth = .depth32, .samples = 4 }),
            .depth_only = try gpu.pipeline(d, lib, .{ .vertex = "depth_vertex", .depth = .depth32 }),
            .shadow = try gpu.pipeline(d, lib, .{ .vertex = "shadow_vertex", .depth = .depth32 }),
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
            .slot = undefined,
        };
        for (&r.slot) |*s| s.* = .{
            .view = try d.buffer(view.View, 1),
            .instances = try d.buffer(sc.Instance, limits.items),
            .cells = try d.buffer(gr.Cell, limits.cells),
            .quads = try d.buffer(ui.Quad, limits.quads),
        };
        return r;
    }

    pub fn deinit(r: *Renderer) void {
        for (&r.slot) |*s| {
            r.settle(s);
            s.view.deinit();
            s.instances.deinit();
            s.cells.deinit();
            s.quads.deinit();
        }
        if (r.pictures) |*p| p.release();
        if (r.verts) |b| b.deinit();
        if (r.index) |b| b.deinit();
        inline for (.{ "occlude", "soften", "shrink", "grow" }) |n| @field(r, n).deinit();
        inline for (.{ "solid", "glass", "light", "sky", "depth_only", "shadow", "finish", "flat", "nearer", "nearer_same", "always", "closer_to_sun", "shadow_map", "glyphs", "lib" }) |n| objc.release(@field(r, n));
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
        try r.load(scene.meshes);
        try r.resize(target.width, target.height);
        const s = &r.slot[r.frame % slots];
        r.frame += 1;
        r.settle(s);
        s.running = objc.retain(target.commands.buffer);

        s.view.items[0] = view.View.of(scene, target.width, target.height);
        const sorted = scene.sort(s.instances.items, &r.batches);
        if (scene.grid) |g| @memcpy(s.cells.items[0..g.cells.len], g.cells);
        const c = target.commands;
        const p = &r.pictures.?;
        const solid = sorted.all[0..sorted.solid];
        const fx = scene.effects;

        {
            const pass = gpu.Pass.begin(c, .{ .depth = r.shadow_map, .clear_depth = 1, .keep_depth = true });
            pass.use(r.shadow);
            pass.depth(r.closer_to_sun);
            pass.cullBack();
            r.bind(pass, s);
            for (solid) |b| if (b.casts) r.instances(pass, scene.meshes, b);
            pass.end();
        }
        if (fx.occlusion > 0) {
            const pass = gpu.Pass.begin(c, .{ .depth = p.small_depth, .clear_depth = 0, .keep_depth = true });
            pass.use(r.depth_only);
            pass.depth(r.nearer);
            pass.cullBack();
            r.bind(pass, s);
            for (solid) |b| r.instances(pass, scene.meshes, b);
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
            pass.use(r.solid);
            pass.depth(r.nearer);
            pass.cullBack();
            r.bind(pass, s);
            for (solid) |b| r.instances(pass, scene.meshes, b);
            pass.depth(r.nearer_same);
            if (sorted.glass > 0) pass.use(r.glass);
            for (sorted.all[sorted.solid..][0..sorted.glass]) |b| r.instances(pass, scene.meshes, b);
            const lights = sorted.all[sorted.solid + sorted.glass ..];
            if (lights.len > 0) pass.use(r.light);
            for (lights) |b| r.instances(pass, scene.meshes, b);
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
            @memcpy(s.quads.items[0..u.n], u.quads[0..u.n]);
            pass.use(r.flat);
            pass.vertexBuffer(s.quads.id, 0, 0);
            pass.vertexBuffer(s.view.id, 0, 1);
            pass.fragmentBuffer(s.quads.id, 0, 0);
            pass.fragmentTexture(r.glyphs, 0);
            pass.quads(u.n);
        };
        pass.end();
    }

    fn bind(r: *Renderer, pass: gpu.Pass, s: *const Slot) void {
        pass.vertexBuffer(r.verts.?.id, 0, 0);
        pass.vertexBuffer(s.instances.id, 0, 1);
        pass.vertexBuffer(s.view.id, 0, 2);
    }
    fn instances(r: *Renderer, pass: gpu.Pass, m: *const sc.Meshes, b: sc.Scene.Batch) void {
        const g = m.ranges.items[@intFromEnum(b.mesh)];
        pass.indexed(r.index.?.id, g.tri * 3, g.tris * 3, g.vert, b.first, b.count);
    }
};
