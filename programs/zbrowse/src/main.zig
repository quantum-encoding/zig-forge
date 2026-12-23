//! zbrowse: a small web browser. With `--shot` it draws a page into a PNG and opens no window.

const std = @import("std");
const core = @import("zbrowse_core");
const zwin = @import("zwin");
const zr = @import("zraster");
const Loader = @import("net/loader.zig").Loader;
const Browser = @import("ui/browser.zig").Browser;

const usage =
    \\usage: zbrowse [options] [address]
    \\
    \\  --shot FILE.png   draw the page into a picture instead of opening a window
    \\  --window          with --shot: the window with its bar, not the whole page
    \\  --width N         window width in CSS pixels (default 1100)
    \\  --height N        window height (default 800)
    \\  --scale N         device pixels per CSS pixel for --shot (default 2)
    \\  --zoom N          page zoom, 1 is normal
    \\  --dark            dark pages
    \\  --find TEXT       with --shot: search the page
    \\  --scroll N        with --shot --window: scroll down N CSS pixels
    \\  --background      open the window without taking the keyboard
    \\  --stats           print sizes and times
    \\
;

const Args = struct {
    address: ?[]const u8 = null,
    shot: ?[:0]const u8 = null,
    window: bool = false,
    width: u32 = 1100,
    height: u32 = 800,
    scale: f32 = 2,
    zoom: f32 = 1,
    dark: bool = false,
    find: ?[]const u8 = null,
    scroll: f32 = 0,
    background: bool = false,
    stats: bool = false,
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
        const o = std.meta.stringToEnum(enum { help, shot, window, width, height, scale, zoom, dark, find, scroll, background, stats }, s[2..]) orelse fail("unknown option {s}\n{s}", .{ s, usage });
        const takes = switch (o) {
            .shot, .width, .height, .scale, .zoom, .find, .scroll => true,
            else => false,
        };
        if (takes) {
            i += 1;
            if (i >= list.len) fail("{s} needs a value", .{s});
        }
        const v = list[i];
        switch (o) {
            .help => {
                std.debug.print("{s}", .{usage});
                std.process.exit(0);
            },
            .shot => a.shot = v,
            .window => a.window = true,
            .width => a.width = number(u32, s, v, 200, 8000),
            .height => a.height = number(u32, s, v, 100, 8000),
            .scale => a.scale = number(f32, s, v, 0.25, 4),
            .zoom => a.zoom = number(f32, s, v, 0.3, 5),
            .dark => a.dark = true,
            .find => a.find = v,
            .scroll => a.scroll = number(f32, s, v, 0, 1e7),
            .background => a.background = true,
            .stats => a.stats = true,
        }
    }
    return a;
}

fn number(comptime T: type, name: []const u8, s: []const u8, lo: T, hi: T) T {
    const v = (if (T == f32) std.fmt.parseFloat(f32, s) else std.fmt.parseInt(T, s, 10)) catch fail("{s}: not a number: {s}", .{ name, s });
    if (!(v >= lo and v <= hi)) fail("{s}: must be between {d} and {d}", .{ name, lo, hi });
    return v;
}

/// Lets the loader's threads reach whoever is waiting: the window, or `--shot`'s loop.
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
    const args = parseArgs(try init.minimal.args.toSlice(init.arena.allocator()));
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
    b.zoom = args.zoom;
    if (args.shot) |path| {
        defer loader.deinit();
        defer b.deinit();
        return shot(init, args, b, &waker, path);
    }
    var app: App = .{ .b = b, .waker = &waker, .address = args.address };
    try zwin.run(gpa, .{ .title = "zbrowse", .width = args.width, .height = args.height, .min_width = 360, .min_height = 240, .background = args.background }, .from(&app));
    // Fetches still running may take until their deadline; nothing they do outlives us.
    std.process.exit(0);
}

fn milliseconds(io: std.Io, since: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(since.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds)) / 1e6;
}

fn shot(init: std.process.Init, args: Args, b: *Browser, waker: *Waker, path: [:0]const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    b.width = @floatFromInt(args.width);
    b.height = @floatFromInt(args.height);
    b.scale = args.scale;
    const start = std.Io.Timestamp.now(io, .awake);
    if (args.address) |u| try b.openTyped(u) else try b.openHome();
    while (b.loader.busy() > 0 or b.loading) {
        if (!try b.pump()) waker.event.waitUncancelable(io);
        waker.event.reset();
    }
    const loaded = milliseconds(io, start);
    if (args.find) |t| std.debug.print("{d} found\n", .{try b.findText(t)});
    const p = b.page.?;
    if (args.scroll > 0) b.scroll_y = @min(args.scroll, @max(0, p.display.height - b.height));

    const draw_h: f32 = if (args.window) @floatFromInt(args.height) else std.math.clamp(p.display.height * b.zoom, 1, 16000 / args.scale);
    var s = try zr.Surface.init(gpa, @intFromFloat(@round(b.width * args.scale)), @intFromFloat(@max(1, @round(draw_h * args.scale))));
    defer s.deinit(gpa);
    const before = std.Io.Timestamp.now(io, .awake);
    if (args.window) b.paint(s, args.scale) else b.paintPage(s, args.scale);
    const drawn = milliseconds(io, before);
    try zwin.png.write(gpa, path, s);
    if (args.stats) {
        const again = std.Io.Timestamp.now(io, .awake);
        try b.layout();
        const laid = milliseconds(io, again);
        const second = std.Io.Timestamp.now(io, .awake);
        if (args.window) b.paint(s, args.scale) else b.paintPage(s, args.scale);
        std.debug.print("{s}\nloaded in {d:.0} ms; style and layout {d:.1} ms; first drawing {d:.1} ms, again {d:.1} ms; {d}x{d} px\n{d} nodes, {d} boxes, {d} items; page {d:.0} px tall\n", .{ p.title, loaded, laid, drawn, milliseconds(io, second), s.width, s.height, p.doc.nodes.items.len, p.tree.boxes.items.len, p.display.items.len, p.display.height });
    }
}
