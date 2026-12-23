//! Marbles: a path tracer you can hold. The same picture from the CPU, eight rays at a time or
//! one, and from the GPU.

const std = @import("std");
const zwin = @import("zwin");
const stage = @import("../stage.zig");
const sc = @import("scene.zig");
const tr = @import("trace.zig");
const sym = zwin.sym;

pub const Engine = enum { vector, scalar, gpu };

pub const Marbles = struct {
    gpa: std.mem.Allocator,
    pool: *stage.Pool,
    scene: sc.Scene = .{},
    seed: u32,
    engine: Engine,
    /// The GPU's copy of the accumulated picture, or memory of our own without one.
    sums: [][4]f32 = &.{},
    gpu: ?Gpu = null,
    spheres_sent: bool = false,

    orbit: sc.Orbit = .{},
    aim: sc.Orbit = .{},
    view: sc.View = undefined,
    sample: u32 = 0,
    samples: u32 = 1,
    enough: u32 = 1024,
    width: f32 = 0,
    height: f32 = 0,
    drag: ?[2]f32 = null,
    moved: f32 = 0,
    last_ns: u64 = 0,
    meter: stage.Meter = .{},

    const Gpu = struct {
        device: zwin.metal.Device,
        lib: zwin.objc.Id,
        trace: zwin.metal.Kernel,
        develop: zwin.metal.Kernel,
        sums: ?zwin.metal.Buffer([4]f32) = null,
        spheres: zwin.metal.Buffer(sc.Sphere),
        groups: zwin.metal.Buffer(sc.Group),

        pub fn init(d: zwin.metal.Device) !Gpu {
            const lib = try d.library(@embedFile("marbles.metal"));
            return .{
                .device = d,
                .lib = lib,
                .trace = try d.kernel(lib, "trace_pixels"),
                .develop = try d.kernel(lib, "develop"),
                .spheres = try d.buffer(sc.Sphere, sc.max_spheres),
                .groups = try d.buffer(sc.Group, sc.max_groups),
            };
        }
        fn deinit(g: Gpu) void {
            if (g.sums) |b| b.deinit();
            g.spheres.deinit();
            g.groups.deinit();
            g.trace.deinit();
            g.develop.deinit();
            zwin.objc.release(g.lib);
        }
    };

    pub fn init(gpa: std.mem.Allocator, pool: *stage.Pool, seed: u32, engine: Engine) Marbles {
        var m = Marbles{ .gpa = gpa, .pool = pool, .seed = seed, .engine = engine };
        m.scene.arrange(seed);
        return m;
    }

    pub fn deinit(m: *Marbles) void {
        if (m.gpu) |g| g.deinit() else m.gpa.free(m.sums);
    }

    pub fn event(m: *Marbles, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .resize => |r| {
                m.width = r.width;
                m.height = r.height;
            },
            .button => |b| if (b.pressed) {
                m.drag = .{ b.x, b.y };
                m.moved = 0;
                w.setCursor(.grabbing);
            } else {
                if (m.drag != null and m.moved < 3) m.focusAt(b.x, b.y);
                m.drag = null;
                w.setCursor(.grab);
            },
            .motion => |p| if (m.drag) |from| {
                const dx = p.x - from[0];
                const dy = p.y - from[1];
                m.moved += @abs(dx) + @abs(dy);
                if (m.moved >= 3) {
                    m.aim.yaw -= dx * 0.006;
                    m.aim.pitch = std.math.clamp(m.aim.pitch + dy * 0.006, 0.06, 1.5);
                }
                m.drag = .{ p.x, p.y };
            } else w.setCursor(.grab),
            .scroll => |s| {
                const before = m.aim.distance;
                m.aim.distance = std.math.clamp(before * @exp(s.dy * 0.002), 2.5, 22);
                m.aim.focus = @max(0.5, m.aim.focus + m.aim.distance - before);
            },
            .key => |k| if (k.pressed) switch (k.sym) {
                sym.space => {
                    m.seed +%= 1;
                    m.scene.arrange(m.seed);
                    m.spheres_sent = false;
                    m.sample = 0;
                },
                'g' => if (m.gpu != null) {
                    m.engine = if (m.engine == .gpu) .vector else .gpu;
                    m.restart(w);
                },
                'v' => {
                    m.engine = if (m.engine == .vector) .scalar else .vector;
                    m.restart(w);
                },
                '[' => m.aim.lens = @max(0.0, m.aim.lens - 0.03),
                ']' => m.aim.lens = @min(0.45, m.aim.lens + 0.03),
                sym.escape => w.close(),
                else => {},
            },
            .close => w.close(),
            else => return,
        }
        w.requestFrame();
    }

    /// The CPU draws one pixel for each logical one, the GPU one for each screen pixel.
    pub fn renderScale(engine: Engine) f32 {
        return if (engine == .gpu) 1 else 0.5;
    }

    fn restart(m: *Marbles, w: zwin.Window) void {
        w.setRenderScale(renderScale(m.engine));
        m.sample = 0;
        m.samples = 1;
        m.meter = .{};
    }

    fn focusAt(m: *Marbles, x: f32, y: f32) void {
        const v = &m.view;
        const sx = x / @max(m.width, 1) * 2 - 1;
        const sy = 1 - y / @max(m.height, 1) * 2;
        const f = v.forward[0..3].*;
        const d = sc.normalize(sc.add(f, sc.add(sc.scale(v.right[0..3].*, sx), sc.scale(v.up[0..3].*, sy))));
        const o = v.origin[0..3].*;
        const i = m.scene.pick(o, d) orelse return;
        // Focus is a plane across the view, at the marble's near side.
        m.aim.focus = @max(0.5, sc.dot(sc.sub(m.scene.spheres[i].center, o), f) - m.scene.spheres[i].radius * 0.8);
    }

    pub fn draw(m: *Marbles, w: zwin.Window, f: zwin.Frame) !void {
        const n = @as(usize, f.surface.width) * f.surface.height;
        if (f.metal) |t| if (m.gpu == null) {
            m.gpu = try .init(t.device);
            m.sums = &.{};
        };
        if (m.sums.len != n) {
            if (m.gpu) |*g| {
                const b = try g.device.buffer([4]f32, n);
                if (g.sums) |old| old.deinit();
                g.sums = b;
                m.sums = b.items;
            } else m.sums = try m.gpa.realloc(m.sums, n);
            m.sample = 0;
        }
        if (f.fresh) m.sample = 0;

        const dt = @as(f32, @floatFromInt(f.time_ns -| m.last_ns)) / 1e9;
        m.last_ns = f.time_ns;
        if (m.glide(@min(dt, 0.1))) m.sample = 0;
        m.view.width = f.surface.width;
        m.view.height = f.surface.height;
        m.view.seed = m.seed;
        m.scene.light(&m.view);
        m.orbit.look(&m.view);

        if (m.sample < m.enough) {
            m.view.sample = m.sample;
            m.view.samples = @min(m.samples, m.enough - m.sample);
            if (m.engine == .gpu) {
                const g = &m.gpu.?;
                if (!m.spheres_sent) {
                    @memcpy(g.spheres.items, &m.scene.spheres);
                    @memcpy(g.groups.items, &m.scene.groups);
                }
                m.spheres_sent = true;
                const grid = zwin.metal.Size{ .w = m.view.width, .h = m.view.height };
                f.metal.?.commands.dispatch(g.trace, grid, .{ g.sums.?, g.spheres, g.groups, m.view });
            } else {
                // The kernels may still be reading what the last frame left in the shared memory;
                // a torn row of an accumulating picture is not visible.
                m.traceCpu();
            }
            m.sample += m.view.samples;
            w.requestFrame();
        }
        if (f.metal) |t| {
            const g = &m.gpu.?;
            t.commands.dispatch(g.develop, .{ .w = m.view.width, .h = m.view.height }, .{ t.texture, g.sums.?, m.view });
        } else for (0..f.surface.height) |y| {
            tr.develop(m.sums[y * f.surface.width ..][0..f.surface.width], f.surface.row(@intCast(y)));
        }
        if (m.meter.tick()) m.report(w);
    }

    /// Move the camera part of the way to where it is wanted. False once it is there.
    fn glide(m: *Marbles, dt: f32) bool {
        const k = 1 - @exp(-dt * 14);
        var moving = false;
        inline for (.{ "yaw", "pitch", "distance", "lens", "focus" }) |name| {
            const at = &@field(m.orbit, name);
            const to = @field(m.aim, name);
            if (at.* != to) {
                moving = true;
                at.* = if (@abs(to - at.*) < 1e-3) to else at.* + (to - at.*) * k;
            }
        }
        return moving;
    }

    pub fn traceCpu(m: *Marbles) void {
        const rows_each = 4;
        m.pool.run((m.view.height + rows_each - 1) / rows_each, m, struct {
            fn go(s: *Marbles, i: usize) void {
                const y0 = i * rows_each;
                const y1 = @min(y0 + rows_each, s.view.height);
                switch (s.engine) {
                    .scalar => tr.Tracer(1).rows(&s.view, &s.scene, s.sums, y0, y1),
                    else => tr.Tracer(8).rows(&s.view, &s.scene, s.sums, y0, y1),
                }
            }
        }.go);
    }

    fn report(m: *Marbles, w: zwin.Window) void {
        var buf: [200]u8 = undefined;
        const how = switch (m.engine) {
            .vector => "CPU, 8 lanes",
            .scalar => "CPU, scalar",
            .gpu => "GPU",
        };
        w.setTitle(std.fmt.bufPrint(&buf, "Marbles  |  {s}, {d}x{d}, {d:.0} fps, sample {d}  |  drag, scroll, click to focus, space, G, V, [ ]", .{ how, m.view.width, m.view.height, m.meter.fps, m.sample }) catch return);
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = stage.Args.parse(init, .{ .width = 1100, .height = 720 });
    var pool: stage.Pool = undefined;
    try pool.init(gpa, args.threads);
    defer pool.deinit();
    const engine: Engine = if (args.cpu) .vector else .gpu;
    var m = Marbles.init(gpa, &pool, args.seed, engine);
    defer m.deinit();
    const scale: f32 = if (args.headless) 1 else Marbles.renderScale(engine);
    const options = zwin.Options{ .title = "Marbles", .render_scale = scale, .graphics = .metal };
    stage.run(gpa, args, options, .from(&m)) catch |e| {
        if (e != error.NoGpu) return e;
        m.engine = .vector;
        var plain = options;
        plain.graphics = .cpu;
        plain.render_scale = if (args.headless) 1 else 0.5;
        try stage.run(gpa, args, plain, .from(&m));
    };
}
