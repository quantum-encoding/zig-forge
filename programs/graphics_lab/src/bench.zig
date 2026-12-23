//! Times each piece without a screen: one lane against eight, one thread against many, CPU
//! against GPU. For each it prints the median time of a frame, and the processor time all
//! threads spent on it, which a busy machine disturbs less.

const std = @import("std");
const zwin = @import("zwin");
const stage = @import("stage.zig");
const Marbles = @import("marbles/main.zig").Marbles;
const Ink = @import("ink/main.zig").Ink;
const Fluid = @import("ink/fluid.zig").Fluid;
const Island = @import("island/main.zig").Island;
const Mycelium = @import("mycelium/main.zig").Mycelium;

extern "c" fn getloadavg(out: [*]f64, n: c_int) c_int;

const max_frames = 256;

/// Passes everything on to a piece and writes down what each frame cost.
const Timed = struct {
    app: zwin.App,
    wall: [max_frames]f64 = undefined,
    cpu: [max_frames]f64 = undefined,
    gpu: [max_frames]f64 = undefined,
    n: usize = 0,
    n_gpu: usize = 0,
    last: ?zwin.metal.Commands = null,

    pub fn event(t: *Timed, w: zwin.Window, e: zwin.Event) !void {
        return t.app.event(w, e);
    }

    pub fn draw(t: *Timed, w: zwin.Window, f: zwin.Frame) !void {
        t.collect();
        if (f.metal) |m| {
            _ = zwin.objc.retain(m.commands.buffer);
            t.last = m.commands;
        }
        const c0 = clock(.PROCESS_CPUTIME_ID);
        const w0 = clock(.MONOTONIC);
        try t.app.draw(w, f);
        t.wall[t.n] = clock(.MONOTONIC) - w0;
        t.cpu[t.n] = clock(.PROCESS_CPUTIME_ID) - c0;
        t.n += 1;
    }

    /// The last frame's commands have finished by the time the next frame is drawn.
    fn collect(t: *Timed) void {
        const c = t.last orelse return;
        t.gpu[t.n_gpu] = c.gpuSeconds();
        t.n_gpu += 1;
        zwin.objc.release(c.buffer);
        t.last = null;
    }
};

fn clock(id: std.c.clockid_t) f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(id, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

/// The median, leaving out the first few frames, which allocate and warm up.
fn median(all: []f64) f64 {
    const v = all[@min(3, all.len - 1)..];
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    return v[v.len / 2];
}

const Bench = struct {
    gpa: std.mem.Allocator,
    args: stage.Args,

    fn time(b: *const Bench, name: []const u8, app: zwin.App, gpu: bool, frames: u64) !void {
        const t = try b.gpa.create(Timed);
        defer b.gpa.destroy(t);
        t.* = .{ .app = app };
        var s = try zwin.headless.run(b.gpa, .{ .width = b.args.width, .height = b.args.height, .graphics = if (gpu) .metal else .cpu }, .from(t), .{ .frames = @min(frames, max_frames) });
        s.deinit(b.gpa);
        t.collect();
        if (gpu) {
            const g = median(t.gpu[0..t.n_gpu]) * 1e3;
            std.debug.print("  {s:<42} {d:>8.2} ms {d:>7.0} fps\n", .{ name, g, 1000 / g });
        } else {
            const w = median(t.wall[0..t.n]) * 1e3;
            std.debug.print("  {s:<42} {d:>8.2} ms {d:>7.0} fps {d:>9.2} ms of CPU\n", .{ name, w, 1000 / w, median(t.cpu[0..t.n]) * 1e3 });
        }
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = stage.Args.parse(init, .{ .width = 1100, .height = 720, .frames = 24 });
    const b = Bench{ .gpa = gpa, .args = args };
    const n = args.frames;
    const gpu = if (zwin.metal.Device.init()) |d| have: {
        std.debug.print("GPU: {s}\n", .{d.name()});
        d.deinit();
        break :have true;
    } else |_| false;
    var load: [1]f64 = .{0};
    _ = getloadavg(&load, 1);
    const cores = std.Thread.getCpuCount() catch 0;
    std.debug.print("{d}x{d}, {d} cores, load {d:.1}{s}\n", .{ args.width, args.height, cores, load[0], if (load[0] > 8) " (busy: provisional)" else "" });

    var one: stage.Pool = undefined;
    try one.init(gpa, 1);
    defer one.deinit();
    var many: stage.Pool = undefined;
    try many.init(gpa, args.threads);
    defer many.deinit();
    var label: [3][40]u8 = undefined;
    const Way = struct { name: []const u8, pool: *stage.Pool, scalar: bool };
    const ways = [_]Way{
        .{ .name = "1 lane, 1 thread", .pool = &one, .scalar = true },
        .{ .name = "8 lanes, 1 thread", .pool = &one, .scalar = false },
        .{ .name = try std.fmt.bufPrint(&label[0], "8 lanes, {d} threads", .{args.threads}), .pool = &many, .scalar = false },
    };

    std.debug.print("Marbles, one path a pixel\n", .{});
    for (ways) |w| {
        var m = Marbles.init(gpa, w.pool, 1, if (w.scalar) .scalar else .vector);
        defer m.deinit();
        try b.time(w.name, .from(&m), false, if (w.scalar) @min(n, 8) else n);
    }
    if (gpu) {
        var m = Marbles.init(gpa, &one, 1, .gpu);
        defer m.deinit();
        try b.time("GPU", .from(&m), true, n * 4);
    }

    std.debug.print("Ink, whole frame (only the pressure solver has lanes)\n", .{});
    for (ways) |w| {
        var s = Ink.init(gpa, w.pool, 1);
        defer s.deinit();
        s.scalar = w.scalar;
        try b.time(w.name, .from(&s), false, n);
    }
    std.debug.print("Ink, the pressure solver alone, 1 thread\n", .{});
    {
        var f = try Fluid.init(gpa, &one, args.width, args.height);
        defer f.deinit();
        for ([_]bool{ true, false }) |scalar| {
            f.scalar = scalar;
            var took: [24]f64 = undefined;
            for (&took) |*v| {
                const c0 = clock(.PROCESS_CPUTIME_ID);
                f.project();
                v.* = clock(.PROCESS_CPUTIME_ID) - c0;
            }
            std.debug.print("  {s:<42} {d:>8.2} ms of CPU\n", .{ if (scalar) "1 lane" else "8 lanes", median(&took) * 1e3 });
        }
    }

    std.debug.print("Island, 4 samples a pixel\n", .{});
    for (ways) |w| {
        const s = try gpa.create(Island);
        defer gpa.destroy(s);
        try s.init(gpa, w.pool, 2);
        defer s.deinit();
        if (w.scalar) {
            s.screen.lanes = .one;
            s.shadow.lanes = .one;
        }
        try b.time(w.name, .from(s), false, n);
        std.debug.print("    last frame: shadows {d:.2} ms, picture {d:.2} ms, {d} triangles\n", .{ s.spent.shadow * 1e3, s.spent.draw * 1e3, s.world.mesh.tris.items.len });
    }

    std.debug.print("Mycelium (no lanes)\n", .{});
    for ([_]Way{ ways[1], ways[2] }) |w| {
        var m = Mycelium.init(gpa, w.pool, 1, false, 300_000);
        defer m.deinit();
        try b.time(if (w.pool == &one) "300000 agents, 1 thread" else try std.fmt.bufPrint(&label[1], "300000 agents, {d} threads", .{args.threads}), .from(&m), false, n);
    }
    if (gpu) for ([_]u32{ 300_000, 1_500_000 }) |count| {
        var m = Mycelium.init(gpa, &one, 1, true, count);
        defer m.deinit();
        try b.time(try std.fmt.bufPrint(&label[2], "{d} agents, GPU", .{count}), .from(&m), true, n * 4);
    };
}
