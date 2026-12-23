//! zbrowse: a small web browser, in a window or, for agents, as commands without one.

const std = @import("std");
const core = @import("zbrowse_core");
const zwin = @import("zwin");
const zr = @import("zraster");
const Loader = @import("net/loader.zig").Loader;
const Browser = @import("ui/browser.zig").Browser;
const cli = @import("agent/cli.zig");

const Args = struct {
    address: ?[]const u8 = null,
    width: u32 = 1100,
    height: u32 = 800,
    zoom: f32 = 1,
    dark: bool = false,
    background: bool = false,
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zbrowse: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

fn parseArgs(list: []const [:0]const u8) Args {
    var a: Args = .{};
    var i: usize = 1;
    while (i < list.len) : (i += 1) {
        const s = list[i];
        if (!std.mem.startsWith(u8, s, "--")) {
            a.address = s;
            continue;
        }
        const o = std.meta.stringToEnum(enum { width, height, zoom, dark, background }, s[2..]) orelse fail("unknown option {s}\n{s}", .{ s, cli.help });
        const takes = switch (o) {
            .width, .height, .zoom => true,
            else => false,
        };
        if (takes) {
            i += 1;
            if (i >= list.len) fail("{s} needs a value", .{s});
        }
        const v = list[i];
        switch (o) {
            .width => a.width = number(u32, s, v, 200, 8000),
            .height => a.height = number(u32, s, v, 100, 8000),
            .zoom => a.zoom = number(f32, s, v, 0.3, 5),
            .dark => a.dark = true,
            .background => a.background = true,
        }
    }
    return a;
}

fn number(comptime T: type, name: []const u8, s: []const u8, lo: T, hi: T) T {
    const v = (if (T == f32) std.fmt.parseFloat(f32, s) else std.fmt.parseInt(T, s, 10)) catch fail("{s}: not a number: {s}", .{ name, s });
    if (!(v >= lo and v <= hi)) fail("{s}: must be between {d} and {d}", .{ name, lo, hi });
    return v;
}

/// Lets the loader's threads reach the window.
const Waker = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    window: ?zwin.Window = null,
    event: std.Io.Event = .unset,

    fn wake(ctx: *anyopaque) void {
        const w: *Waker = @ptrCast(@alignCast(ctx));
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.window) |x| x.wake();
        w.event.set(w.io);
    }
};

const App = struct {
    b: *Browser,
    waker: *Waker,
    address: ?[]const u8,
    started: bool = false,

    pub fn event(a: *App, w: zwin.Window, e: zwin.Event) !void {
        try a.b.event(w, e);
        if (a.started) return;
        a.started = true;
        a.waker.mutex.lockUncancelable(a.waker.io);
        a.waker.window = w;
        a.waker.mutex.unlock(a.waker.io);
        if (a.address) |u| try a.b.openTyped(u) else try a.b.openHome();
    }

    pub fn draw(a: *App, w: zwin.Window, f: zwin.Frame) !void {
        try a.b.draw(w, f);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const list = try init.minimal.args.toSlice(init.arena.allocator());
    if (list.len > 1) {
        if (std.mem.eql(u8, list[1], "help") or std.mem.eql(u8, list[1], "-h") or std.mem.eql(u8, list[1], "--help"))
            return std.Io.File.stdout().writeStreamingAll(init.io, cli.help);
        if (std.meta.stringToEnum(cli.Command, list[1])) |c| std.process.exit(@intFromEnum(try headless(init, c, list[2..])));
    }
    const args = parseArgs(list);
    const fonts = try core.text.Fonts.init(gpa);
    defer fonts.deinit();
    // A system font fills in the scripts the bundled ones lack.
    const more: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(init.io, "/System/Library/Fonts/Supplemental/Arial Unicode.ttf", gpa, .limited(64 << 20)) catch null;
    defer if (more) |m| gpa.free(m);
    if (more) |m| fonts.setFallback(m) catch {};

    var waker: Waker = .{ .io = init.io };
    const loader = try Loader.init(gpa, init.io, .{ .ctx = &waker, .call = Waker.wake });
    const b = try Browser.init(gpa, fonts, loader);
    b.dark = args.dark;
    b.shade_chosen = args.dark;
    b.zoom = args.zoom;
    var app: App = .{ .b = b, .waker = &waker, .address = args.address };
    try zwin.run(gpa, .{ .title = "zbrowse", .width = args.width, .height = args.height, .min_width = 360, .min_height = 240, .background = args.background }, .from(&app));
    // Fetches still running may take until their deadline; nothing they do outlives us.
    std.process.exit(0);
}

/// Run a command without a window. Only the bundled fonts are used, so every machine draws the
/// same picture.
fn headless(init: std.process.Init, command: cli.Command, rest: []const [:0]const u8) !cli.Exit {
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    var problem: []const u8 = "";
    const exit = blk: {
        const args = cli.parse(init.arena.allocator(), rest, &problem) catch |e| {
            if (e != error.Bad) return e;
            try out.writer.print("zbrowse: {s}\nTry: zbrowse --help\n", .{problem});
            break :blk cli.Exit.usage;
        };
        const fonts = try core.text.Fonts.init(init.gpa);
        defer fonts.deinit();
        break :blk try cli.run(init.gpa, init.io, fonts, command, args, &out.writer);
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
    return exit;
}
