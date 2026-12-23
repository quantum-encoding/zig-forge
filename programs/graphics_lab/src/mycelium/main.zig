//! Mycelium: a million agents that each follow a scent, and what they build together.

const std = @import("std");
const zwin = @import("zwin");
const stage = @import("../stage.zig");
const mold = @import("mold.zig");
const metal = zwin.metal;
const sym = zwin.sym;

const Look = struct { light: [3]u24, ground: u24 };
const looks = [_]Look{
    .{ .light = .{ 0xff8a4a, 0x2f9c95, 0xf2d5a0 }, .ground = 0x10141f },
    .{ .light = .{ 0x59d0ff, 0xb14aed, 0xf55d8c }, .ground = 0x0b0a18 },
    .{ .light = .{ 0xb6e36a, 0xf6c445, 0x2f8f5b }, .ground = 0x0d1712 },
    .{ .light = .{ 0xf4efe6, 0xe4572e, 0x5a6c8f }, .ground = 0x15131a },
};

/// Sensor angle, sensor reach, turn and stride that are known to grow something worth seeing.
const habits = [_][4]f32{
    .{ 0.52, 11, 0.62, 1.15 },
    .{ 0.38, 20, 0.42, 1.35 },
    .{ 0.80, 9, 0.95, 1.0 },
    .{ 0.30, 28, 0.30, 1.6 },
    .{ 1.05, 15, 0.50, 1.2 },
};

pub const Mycelium = struct {
    gpa: std.mem.Allocator,
    pool: *stage.Pool,
    seed: u32,
    use_gpu: bool,
    count: u32,
    rules: mold.Rules = undefined,
    field: mold.Field = .{ .agents = &.{}, .trail = &.{}, .next = &.{}, .drops = &.{} },
    gpu: ?Gpu = null,
    width: u32 = 0,
    height: u32 = 0,
    scale: f32 = 1,
    pointer: ?[2]f32 = null,
    pressed: i8 = 0,
    meter: stage.Meter = .{},

    const Gpu = struct {
        device: metal.Device,
        lib: zwin.objc.Id,
        crawl: metal.Kernel,
        settle: metal.Kernel,
        develop: metal.Kernel,
        buffers: ?struct { agents: metal.Buffer(mold.Agent), trail: metal.Buffer([4]f32), next: metal.Buffer([4]f32), drops: metal.Buffer(u32) } = null,

        fn init(d: metal.Device) !Gpu {
            const lib = try d.library(@embedFile("mycelium.metal"));
            return .{ .device = d, .lib = lib, .crawl = try d.kernel(lib, "crawl"), .settle = try d.kernel(lib, "settle"), .develop = try d.kernel(lib, "develop") };
        }
        fn release(g: *Gpu) void {
            const b = g.buffers orelse return;
            inline for (.{ b.agents, b.trail, b.next, b.drops }) |x| x.deinit();
            g.buffers = null;
        }
        fn deinit(g: *Gpu) void {
            g.release();
            g.crawl.deinit();
            g.settle.deinit();
            g.develop.deinit();
            zwin.objc.release(g.lib);
        }
    };

    pub fn init(gpa: std.mem.Allocator, pool: *stage.Pool, seed: u32, use_gpu: bool, count: u32) Mycelium {
        return .{ .gpa = gpa, .pool = pool, .seed = seed, .use_gpu = use_gpu, .count = count };
    }

    pub fn deinit(m: *Mycelium) void {
        if (m.gpu) |*g| g.deinit() else m.freeField();
    }

    fn freeField(m: *Mycelium) void {
        inline for (.{ "agents", "trail", "next", "drops" }) |n| m.gpa.free(@field(m.field, n));
        m.field = .{ .agents = &.{}, .trail = &.{}, .next = &.{}, .drops = &.{} };
    }

    pub fn event(m: *Mycelium, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .motion => |p| m.pointer = .{ p.x, p.y },
            .button => |b| {
                m.pointer = .{ b.x, b.y };
                m.pressed = if (!b.pressed) 0 else if (b.button == zwin.event.button_right or b.mods.ctrl) -1 else 1;
            },
            .leave => m.pointer = null,
            .key => |k| if (k.pressed) switch (k.sym) {
                sym.space => {
                    m.seed +%= 1;
                    // New buffers: the GPU may still be writing the last frame into the old ones.
                    if (m.width != 0) try m.resize(m.width, m.height);
                },
                sym.escape => w.close(),
                else => {},
            },
            .close => w.close(),
            else => {},
        }
        w.requestFrame();
    }

    fn resize(m: *Mycelium, w: u32, h: u32) !void {
        const n = @as(usize, w) * h;
        if (m.gpu) |*g| {
            g.release();
            const d = g.device;
            g.buffers = .{ .agents = try d.buffer(mold.Agent, m.count), .trail = try d.buffer([4]f32, n), .next = try d.buffer([4]f32, n), .drops = try d.buffer(u32, n * 3) };
            const b = &g.buffers.?;
            m.field = .{ .agents = b.agents.items, .trail = b.trail.items, .next = b.next.items, .drops = b.drops.items };
        } else {
            m.freeField();
            m.field.agents = try m.gpa.alloc(mold.Agent, m.count);
            m.field.trail = try m.gpa.alloc([4]f32, n);
            m.field.next = try m.gpa.alloc([4]f32, n);
            m.field.drops = try m.gpa.alloc(u32, n * 3);
        }
        m.width = w;
        m.height = h;
        m.sow();
    }

    /// Start again: agents in a ring, a disc or scattered seeds, with rules drawn from the seed.
    fn sow(m: *Mycelium) void {
        var prng = std.Random.DefaultPrng.init(m.seed);
        const r = prng.random();
        const look = &looks[(m.seed -% 1) % looks.len];
        const w: f32 = @floatFromInt(m.width);
        const h: f32 = @floatFromInt(m.height);
        const unit = h / 900;
        m.rules = .{ .look = undefined, .light = undefined, .ground = linear(look.ground), .keep = 0.935, .spread = 0.75, .width = m.width, .height = m.height, .agents = m.count };
        for (&m.rules.look, &m.rules.light, look.light) |*l, *c, hex| {
            const a = habits[r.uintLessThan(usize, habits.len)];
            l.* = .{ a[0] * (0.9 + 0.2 * r.float(f32)), a[1] * unit * (0.62 + 0.3 * r.float(f32)), a[2], a[3] * unit };
            c.* = linear(hex);
        }
        const start = r.uintLessThan(u32, 3);
        var spots: [9][3]f32 = undefined;
        for (&spots) |*s| s.* = .{ w * (0.12 + 0.76 * r.float(f32)), h * (0.14 + 0.72 * r.float(f32)), h * (0.03 + 0.07 * r.float(f32)) };
        for (m.field.agents, 0..) |*a, i| {
            const kind: u32 = @intCast(i % 3);
            const t = r.float(f32) * std.math.tau;
            const d = @sqrt(r.float(f32));
            a.* = switch (start) {
                // A ring looking inward.
                0 => .{ .x = w / 2 + h * (0.36 + 0.03 * d) * @cos(t), .y = h / 2 + h * (0.36 + 0.03 * d) * @sin(t), .heading = t + std.math.pi, .kind = kind },
                // A disc looking outward.
                1 => .{ .x = w / 2 + h * 0.2 * d * @cos(t), .y = h / 2 + h * 0.2 * d * @sin(t), .heading = t, .kind = kind },
                // Colonies, one kind each.
                else => colony: {
                    const s = spots[r.uintLessThan(usize, spots.len / 3) * 3 + kind];
                    break :colony .{ .x = s[0] + s[2] * d * @cos(t), .y = s[1] + s[2] * d * @sin(t), .heading = t, .kind = kind };
                },
            };
            a.x = std.math.clamp(a.x, 0, w - 1);
            a.y = std.math.clamp(a.y, 0, h - 1);
        }
        @memset(m.field.trail, @splat(0));
        @memset(m.field.next, @splat(0));
        @memset(m.field.drops, 0);
    }

    pub fn draw(m: *Mycelium, w: zwin.Window, f: zwin.Frame) !void {
        const sf = f.surface;
        if (f.metal) |t| if (m.gpu == null) {
            m.gpu = try .init(t.device);
        };
        if (sf.width != m.width or sf.height != m.height) try m.resize(sf.width, sf.height);
        const r = &m.rules;
        r.frame +%= 1;
        r.reach = @as(f32, @floatFromInt(m.height)) * 0.24;
        r.pull = 0;
        if (m.pointer) |p| {
            r.pointer = .{ p[0] * f.scale, p[1] * f.scale };
            r.pull = switch (m.pressed) {
                0 => 0.03,
                1 => 0.3,
                else => -0.3,
            };
        }
        if (f.metal) |t| {
            const g = &m.gpu.?;
            const b = &g.buffers.?;
            const grid = metal.Size{ .w = m.width, .h = m.height };
            t.commands.dispatch(g.crawl, .{ .w = m.count, .h = 1 }, .{ b.agents, b.trail, b.drops, r.* });
            t.commands.dispatch(g.settle, grid, .{ b.trail, b.next, b.drops, r.* });
            std.mem.swap(@TypeOf(b.trail), &b.trail, &b.next);
            std.mem.swap([][4]f32, &m.field.trail, &m.field.next);
            t.commands.dispatch(g.develop, grid, .{ t.texture, b.trail, r.* });
        } else {
            mold.step(m.pool, &m.field, r);
            std.mem.swap([][4]f32, &m.field.trail, &m.field.next);
            const Job = struct { m: *Mycelium, sf: @TypeOf(sf) };
            m.pool.run(sf.height, Job{ .m = m, .sf = sf }, struct {
                fn go(j: Job, y: usize) void {
                    mold.develop(&j.m.field, &j.m.rules, y, j.sf.row(@intCast(y)));
                }
            }.go);
        }
        w.requestFrame();
        if (m.meter.tick()) {
            var buf: [200]u8 = undefined;
            w.setTitle(std.fmt.bufPrint(&buf, "Mycelium  |  {d} agents, {d}x{d}, {s}, {d:.0} fps  |  move to lure, press to pull, right button to scatter, space", .{ m.count, m.width, m.height, if (m.gpu != null) "GPU" else "CPU", m.meter.fps }) catch return);
        }
    }
};

fn linear(hex: u24) [4]f32 {
    var out: [4]f32 = @splat(0);
    for (0..3) |i| {
        const c = @as(f32, @floatFromInt((hex >> @intCast(16 - 8 * i)) & 0xff)) / 255;
        out[i] = c * c;
    }
    return out;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = stage.Args.parse(init, .{ .width = 1100, .height = 720, .frames = 600 });
    var pool: stage.Pool = undefined;
    try pool.init(gpa, args.threads);
    defer pool.deinit();
    var gpu = !args.cpu;
    if (gpu) {
        if (metal.Device.init()) |d| d.deinit() else |_| gpu = false;
    }
    var m = Mycelium.init(gpa, &pool, args.seed, gpu, args.agents orelse if (gpu) 1_500_000 else 300_000);
    defer m.deinit();
    const scale: f32 = if (args.headless) 1 else if (gpu) 1 else 0.5;
    try stage.run(gpa, args, .{ .title = "Mycelium", .render_scale = scale, .graphics = if (gpu) .metal else .cpu }, .from(&m));
}
