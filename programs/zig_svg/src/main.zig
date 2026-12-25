//! zsvg: shows the size of an SVG file, and draws it to a PNG.

const std = @import("std");
const zr = @import("zraster");
const zi = @import("zig_image");
const svg = @import("zig_svg");

const usage =
    \\usage: zsvg COMMAND FILE [OUTPUT.png] [OPTIONS]
    \\
    \\  info FILE            width and height
    \\  png FILE OUT         draw as PNG
    \\  time FILE            read and draw, write nothing, report the time
    \\
    \\  --width=N            pixels across; the height follows
    \\  --height=N           pixels down; the width follows
    \\  --background=COLOR   default: transparent
    \\  --max-work=N         give up on a drawing after so many units, about a nanosecond each
    \\  --font=FILE          a TrueType font for text; give one or more
    \\  --fonts=FOLDER       every .ttf file in a folder
    \\  --serif=NAME --sans-serif=NAME --cursive=NAME --fantasy=NAME --monospace=NAME
    \\                       what the general families stand for
    \\
;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zsvg: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn addFont(init: std.process.Init, fonts: *svg.Fonts, dir: std.Io.Dir, name: []const u8) !void {
    const bytes = dir.readFileAlloc(init.io, name, init.arena.allocator(), .limited(64 << 20)) catch |e| fail("{s}: {t}", .{ name, e });
    fonts.add(init.gpa, bytes) catch |e| std.debug.print("zsvg: font not used: {s}: {t}\n", .{ name, e });
}

fn family(fonts: *svg.Fonts, a: []const u8) bool {
    inline for (.{ "serif", "sans-serif", "cursive", "fantasy", "monospace" }) |g| {
        const option = "--" ++ g ++ "=";
        if (std.mem.startsWith(u8, a, option)) {
            @field(fonts, g) = a[option.len..];
            return true;
        }
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var names: [3][]const u8 = undefined;
    var n: usize = 0;
    var want: [2]?u32 = .{ null, null };
    var background: ?svg.Color = null;
    var o: svg.DrawOptions = .{};
    var fonts: svg.Fonts = .{};
    defer fonts.deinit(gpa);
    for (argv[1..]) |a| {
        if (std.mem.startsWith(u8, a, "--width=")) {
            want[0] = std.fmt.parseInt(u32, a[8..], 10) catch fail("{s}", .{usage});
        } else if (std.mem.startsWith(u8, a, "--height=")) {
            want[1] = std.fmt.parseInt(u32, a[9..], 10) catch fail("{s}", .{usage});
        } else if (std.mem.startsWith(u8, a, "--background=")) {
            background = svg.color(a[13..]) orelse fail("not a colour: {s}", .{a[13..]});
        } else if (std.mem.startsWith(u8, a, "--max-work=")) {
            o.max_work = std.fmt.parseInt(u64, a[11..], 10) catch fail("{s}", .{usage});
        } else if (std.mem.startsWith(u8, a, "--font=")) {
            try addFont(init, &fonts, std.Io.Dir.cwd(), a[7..]);
        } else if (std.mem.startsWith(u8, a, "--fonts=")) {
            var dir = std.Io.Dir.cwd().openDir(io, a[8..], .{ .iterate = true }) catch |e| fail("{s}: {t}", .{ a[8..], e });
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".ttf")) try addFont(init, &fonts, dir, e.name);
        } else if (family(&fonts, a)) {} else if (n < names.len and !std.mem.startsWith(u8, a, "--")) {
            names[n] = a;
            n += 1;
        } else fail("{s}", .{usage});
    }
    const Command = enum { info, png, time };
    const command = (if (n > 0) std.meta.stringToEnum(Command, names[0]) else null) orelse fail("{s}", .{usage});
    if (n != @as(usize, if (command == .png) 3 else 2)) fail("{s}", .{usage});
    const file = names[1];
    const source = std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(64 << 20)) catch |e| fail("{s}: {t}", .{ file, e });
    defer gpa.free(source);

    const from = std.Io.Clock.awake.now(io);
    var why: svg.Diagnostic = .{};
    var s = svg.Svg.parse(gpa, source, .{ .diagnostic = &why, .fonts = &fonts }) catch |e| {
        if (why.reason.len == 0) fail("{s}: {t}", .{ file, e });
        const at = why.position(source);
        fail("{s}:{d}:{d}: {s}", .{ file, at[0], at[1], why.reason });
    };
    defer s.deinit(gpa);
    if (command == .info) {
        var line: [128]u8 = undefined;
        return std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&line, "{d} x {d}\n", .{ s.width, s.height }));
    }
    const size = s.pixelSize(want[0], want[1]);
    var surface = svg.Surface.init(gpa, size[0], size[1]) catch |e| fail("{d} x {d} pixels: {t}", .{ size[0], size[1], e });
    defer surface.deinit(gpa);
    if (background) |c| @memset(surface.pixels, zr.color.premultiply(c.r, c.g, c.b, @intFromFloat(c.a * 255 + 0.5)));
    s.draw(gpa, surface, o) catch |e| fail("{s}: {t}", .{ file, e });
    if (command == .time) {
        const ns = from.untilNow(io, .awake).nanoseconds;
        std.debug.print("{d} x {d}, {d:.2} ms\n", .{ size[0], size[1], @as(f64, @floatFromInt(ns)) / 1e6 });
        return;
    }
    const image: zi.Image = try svg.toImage(gpa, surface);
    defer {
        var i = image;
        i.deinit(gpa);
    }
    const f = std.Io.Dir.cwd().createFile(io, names[2], .{}) catch |e| fail("{s}: {t}", .{ names[2], e });
    defer f.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var w = f.writer(io, &buffer);
    zi.encode.png(gpa, &w.interface, image, .{}) catch |e| fail("{s}: {t}", .{ names[2], e });
    try w.interface.flush();
}
