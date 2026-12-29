//! picture DIR: the window's pages at 1920x1080 over a pretend system, as PNGs to look at.
//! picture cost: what a second of each page costs, drawn as the window draws it.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const m = @import("zmonitor_ui");
const harness = @import("zraster_testing");
const Process = m.sample.Process;

/// Numbers that wander about, with bursts.
const Made = struct {
    x: std.Random.DefaultPrng,
    v: f32 = 0.2,
    aim: f32 = 0.2,
    often: f32,
    quick: f32,
    total: u64 = 0,

    fn init(seed: u64, often: f32, quick: f32) Made {
        return .{ .x = .init(seed), .often = often, .quick = quick };
    }
    /// 0 to 1.
    fn next(s: *Made) f32 {
        const r = s.x.random();
        if (r.float(f32) < s.often) s.aim = @min(1, r.float(f32) * r.float(f32) * 1.4);
        s.v = std.math.clamp(s.v + (s.aim - s.v) * s.quick + (r.float(f32) - 0.5) * 0.06, 0, 1);
        return s.v;
    }
    /// A counter that goes on by up to `most`.
    fn count(s: *Made, most: f32) u64 {
        s.total += @intFromFloat(s.next() * most);
        return s.total;
    }
};

fn program(pid: u32, name: []const u8, share: u32, megabytes: u64) Process {
    return .{ .pid = pid, .started = pid, .name = name, .uid = 1000, .owner = if (pid < 12) "root" else "alice", .ticks = share, .resident = megabytes * 1_000_000, .virtual = megabytes * 3_000_000, .state = if (share > 90) .running else .sleeping };
}
/// Hundredths of a second in each second.
const programs = [_]Process{
    program(60, "build", 387, 1920), program(61, "compile", 99, 846), program(62, "compile", 98, 803), program(63, "compile", 94, 771),
    program(14, "zcomp", 12, 96),    program(40, "player", 8, 214),   program(41, "browser", 6, 1310), program(8, "zhttpd", 4, 38),
    program(20, "zmonitor", 1, 21),  program(21, "zterm", 1, 34),     program(15, "zpanel", 0, 18),    program(7, "zsshd", 0, 12),
    program(22, "sh", 0, 4),         program(3, "zlogd", 0, 7),       program(4, "zntp", 0, 5),        program(10, "zseatd", 0, 6),
    program(1, "zinit", 0, 3),       program(42, "mail", 0, 164),     program(43, "notes", 0, 88),
};

const System = struct {
    win: m.Window = undefined,
    /// As a system that counts little.
    bare: bool,
    n: usize,
    second: u64 = 0,
    cores: [16]Made = undefined,
    waits: [16]Made = undefined,
    ticks: [16]u64 = @splat(0),
    io: [8]Made = undefined,
    memory: Made = .init(9, 0.05, 0.08),
    heat: Made = .init(14, 0.05, 0.08),

    fn init(s: *System, a: std.mem.Allocator, n: usize, bare: bool) !void {
        s.* = .{ .bare = bare, .n = n };
        for (&s.cores, 0..) |*c, i| c.* = .init(100 + i, if (i % 4 == 0) 0.12 else 0.07, 0.35);
        for (&s.waits, 0..) |*c, i| c.* = .init(200 + i, 0.1, 0.4);
        for (&s.io, 0..) |*c, i| c.* = .init(300 + i, 0.09, 0.4);
        try s.win.init(a, .{ .ctx = s, .vt = &.{ .look = look, .end = end }, .uid = 1000, .pid = 20 });
    }
    fn end(_: *anyopaque, _: u32, _: u64, _: bool) m.window.Fault!void {}

    fn look(ctx: *anyopaque, out: *m.sample.Sample) void {
        const s: *System = @ptrCast(@alignCast(ctx));
        s.fill(out) catch @panic("memory");
    }
    fn fill(s: *System, out: *m.sample.Sample) !void {
        const a = out.arena.allocator();
        s.second += 1;
        out.at = s.second * std.time.ns_per_s;
        out.uptime = 12300 + s.second;
        out.memory = .{ .total = 16_000_000_000, .free = 10_800_000_000 - @as(u64, @intFromFloat(s.memory.next() * 4.6e9)) };
        out.disk = .{ .total = 256_000_000_000, .free = 151_000_000_000 };
        for (programs) |p| {
            var x = p;
            x.ticks *= s.second;
            if (s.bare) x.resident = 0;
            try out.add(x);
        }
        if (s.bare) return;
        out.cache = 3_100_000_000;
        out.vitals_at = out.at;
        out.queue = s.second % 4;
        out.cores = try a.alloc(m.sample.Core, s.n);
        var all: m.proc.Cpu = .{};
        for (out.cores, 0..) |*c, i| {
            s.ticks[i] = s.cores[i].count(100);
            const cpu: m.proc.Cpu = .{ .busy = s.ticks[i], .all = s.second * 100 };
            all.busy += cpu.busy;
            all.all += cpu.all;
            c.* = .{ .cpu = cpu, .lock_wait = s.waits[i].count(s.cores[i].v * 0.5e9), .kilohertz = 3_400_000 - 100_000 * (i % 3), .celsius = 48 + @as(u64, @intFromFloat(s.heat.next() * 30)) - i % 4 };
        }
        out.cpu = all;
        out.cpus = @intCast(s.n);
        out.disks = try a.dupe(m.proc.Disk, &.{
            .{ .name = "nvme0n1", .reads = s.io[0].total / 40_000, .read = s.io[0].count(420e6), .writes = s.io[1].total / 60_000, .written = s.io[1].count(160e6), .busy = s.io[4].count(1000) },
            .{ .name = "sda", .reads = s.io[2].total / 40_000, .read = s.io[2].count(90e6), .writes = s.io[3].total / 60_000, .written = s.io[3].count(30e6), .busy = s.io[5].count(1000) },
        });
        out.cards = try a.dupe(m.proc.Card, &.{.{ .name = "eth0", .received = s.io[6].count(90e6), .frames_in = s.io[6].total / 1400, .sent = s.io[7].count(22e6), .frames_out = s.io[7].total / 900, .errors = 0, .dropped = 3 }});
    }
};

fn picture(a: std.mem.Allocator, dir: []const u8, name: []const u8, page: m.tabs.Page, n: usize, light: bool, bare: bool, width: u32, height: u32) !void {
    var s: System = undefined;
    try s.init(a, n, bare);
    defer s.win.deinit();
    if (light) s.win.ui.theme = try zui.Theme.parse(a, m.light_theme, null);
    s.win.ui.resize(width, height);
    for (0..125) |_| s.win.tick();
    s.win.open(page);
    if (page == .programs) s.win.list.select(2);
    var f = try zr.Surface.init(a, width, height);
    defer f.deinit(a);
    s.win.ui.paintAll(f);
    const png = try harness.encodePng(a, f);
    defer a.free(png);
    var path: [512]u8 = undefined;
    try harness.writeFile(try std.fmt.bufPrint(&path, "{s}/{s}.png", .{ dir, name }), png);
}

/// Processor time of this process.
fn used() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.PROCESS_CPUTIME_ID, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

fn cost(a: std.mem.Allocator) !void {
    for (std.enums.values(m.tabs.Page)) |page| {
        var s: System = undefined;
        try s.init(a, 16, false);
        defer s.win.deinit();
        s.win.ui.resize(1920, 1080);
        var f = try zr.Surface.init(a, 1920, 1080);
        defer f.deinit(a);
        for (0..125) |_| s.win.tick();
        s.win.open(page);
        _ = s.win.ui.paint(f);
        const from = used();
        var pixels: u64 = 0;
        for (0..200) |_| {
            s.win.tick();
            const g = s.win.ui.paint(f);
            for (g.slice()) |r| pixels += r.area();
        }
        const each = (used() - from) / 200;
        std.debug.print("{s}: {d}.{d:0>2} ms a second, {d} % of the window drawn again\n", .{ @tagName(page), each / 1_000_000, each / 10_000 % 100, pixels / 200 * 100 / (1920 * 1080) });
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    const a = std.heap.c_allocator;
    var args = init.args.iterate();
    _ = args.next();
    const dir = args.next() orelse return error.Usage;
    if (std.mem.eql(u8, dir, "cost")) return cost(a);
    for (std.enums.values(m.tabs.Page)) |page| try picture(a, dir, @tagName(page), page, 16, false, false, 1920, 1080);
    try picture(a, dir, "overview-light", .overview, 16, true, false, 1920, 1080);
    try picture(a, dir, "overview-uncounted", .overview, 16, false, true, 1920, 1080);
    try picture(a, dir, "overview-1100", .overview, 12, false, false, 1100, 700);
    try picture(a, dir, "overview-640", .overview, 12, false, false, 640, 400);
}
