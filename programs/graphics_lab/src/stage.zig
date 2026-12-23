//! What every piece shares: the command line, the choice between a window and a headless run,
//! the clock, and the window title that reports speed.

const std = @import("std");
const builtin = @import("builtin");
const zwin = @import("zwin");
pub const Pool = @import("zplay_cpu").pool.Pool;

pub const Args = struct {
    headless: bool = false,
    background: bool = false,
    width: u32,
    height: u32,
    frames: u64 = 60,
    threads: usize = 0,
    seed: u32 = 1,
    scale: f32 = 1,
    png: ?[]const u8 = null,
    every: u64 = 0,
    cpu: bool = false,
    hour: ?f32 = null,
    agents: ?u32 = null,

    const usage =
        \\  --headless        no window: render frames on a fixed clock
        \\  --frames N        headless frames (60)
        \\  --png FILE        where the last headless frame goes
        \\  --every N         write each Nth headless frame as FILE-0000.png
        \\  --size WxH        logical pixels
        \\  --scale S         headless screen pixels for each logical one (1)
        \\  --threads N       threads to draw with (all cores but one)
        \\  --seed N          which arrangement to start with
        \\  --cpu             do not use the GPU
        \\  --hour H          island: the time of day, 0 to 24
        \\  --agents N        mycelium: how many (1500000 on the GPU, 300000 on the CPU)
        \\  --background      a window that does not take the keyboard
        \\
    ;

    pub fn parse(init: std.process.Init.Minimal, defaults: Args) Args {
        var a = defaults;
        var it = init.args.iterate();
        const program = it.next() orelse "";
        while (it.next()) |flag| {
            a.take(flag, &it) catch {
                std.debug.print("usage: {s} [options]\n{s}", .{ program, usage });
                std.process.exit(2);
            };
        }
        if (a.threads == 0) a.threads = @max(1, (std.Thread.getCpuCount() catch 2) - 1);
        a.threads = @min(a.threads, 64);
        return a;
    }

    fn take(a: *Args, flag: []const u8, it: anytype) !void {
        const eql = std.mem.eql;
        if (eql(u8, flag, "--headless")) {
            a.headless = true;
        } else if (eql(u8, flag, "--background")) {
            a.background = true;
        } else if (eql(u8, flag, "--cpu")) {
            a.cpu = true;
        } else {
            const v = it.next() orelse return error.Usage;
            if (eql(u8, flag, "--frames")) {
                a.frames = try std.fmt.parseInt(u64, v, 10);
            } else if (eql(u8, flag, "--threads")) {
                a.threads = try std.fmt.parseInt(usize, v, 10);
            } else if (eql(u8, flag, "--seed")) {
                a.seed = try std.fmt.parseInt(u32, v, 10);
            } else if (eql(u8, flag, "--every")) {
                a.every = try std.fmt.parseInt(u64, v, 10);
            } else if (eql(u8, flag, "--scale")) {
                a.scale = try std.fmt.parseFloat(f32, v);
                if (!(a.scale > 0 and a.scale <= 8)) return error.Usage;
            } else if (eql(u8, flag, "--hour")) {
                const h = try std.fmt.parseFloat(f32, v);
                if (!(h >= 0 and h <= 24)) return error.Usage;
                a.hour = h;
            } else if (eql(u8, flag, "--agents")) {
                a.agents = try std.fmt.parseInt(u32, v, 10);
                if (a.agents.? == 0 or a.agents.? > 20_000_000) return error.Usage;
            } else if (eql(u8, flag, "--png")) {
                a.png = v;
            } else if (eql(u8, flag, "--size")) {
                const x = std.mem.indexOfScalar(u8, v, 'x') orelse return error.Usage;
                a.width = try std.fmt.parseInt(u32, v[0..x], 10);
                a.height = try std.fmt.parseInt(u32, v[x + 1 ..], 10);
                if (a.width == 0 or a.height == 0 or a.width > 8192 or a.height > 8192) return error.Usage;
            } else return error.Usage;
        }
    }
};

/// Show `app` in a window, or play it headless and print how long it took.
pub fn run(gpa: std.mem.Allocator, args: Args, options: zwin.Options, app: zwin.App) !void {
    var o = options;
    o.width = args.width;
    o.height = args.height;
    o.background = args.background;
    if (!args.headless) return zwin.run(gpa, o, app);
    const t0 = now();
    var s = try zwin.headless.run(gpa, o, app, .{ .frames = args.frames, .scale = args.scale, .png = args.png, .every = args.every });
    defer s.deinit(gpa);
    const secs = @as(f64, @floatFromInt(now() - t0)) / 1e9;
    std.debug.print("{d} frames of {d}x{d} in {d:.2} s, {d} threads\n", .{ args.frames, s.width, s.height, secs, args.threads });
}

pub fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Puts a line in the window's title about twice a second, with the frames shown in between.
pub const Meter = struct {
    since: u64 = 0,
    frames: u32 = 0,
    fps: f32 = 0,

    /// Count a frame. True when the title is due.
    pub fn tick(m: *Meter) bool {
        m.frames += 1;
        const t = now();
        if (m.since == 0) {
            m.since = t;
            m.frames = 0;
            return true;
        }
        const dt = t - m.since;
        if (dt < 500_000_000) return false;
        m.fps = @floatCast(@as(f64, @floatFromInt(m.frames)) * 1e9 / @as(f64, @floatFromInt(dt)));
        m.since = t;
        m.frames = 0;
        return true;
    }
};
