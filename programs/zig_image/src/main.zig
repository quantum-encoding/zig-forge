//! zimg: shows what a picture file holds, and converts it.

const std = @import("std");
const zi = @import("zig_image");

const usage =
    \\usage: zimg COMMAND FILE [OUTPUT] [OPTIONS]
    \\
    \\  info FILE          format, size, orientation, frames
    \\  raw FILE OUT       every frame: a line "WIDTH HEIGHT DELAY", then RGBA bytes
    \\  png FILE OUT       write as PNG
    \\  webp FILE OUT      write as lossless WebP
    \\  jpeg FILE OUT      write as JPEG: --quality=1..100 --4:4:4 --4:2:2 --gray --usual-tables
    \\  time FILE          decode, write nothing, report the time
    \\
    \\  --as-stored        neither turn the picture nor convert its colours
    \\  --stored-colours   do not convert its colours
    \\  --still            only the still picture, not an animation's frames
    \\  --keep-damaged     show what can be read of a damaged file
    \\
;

const Command = enum { info, raw, time, png, jpeg, webp };

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zimg: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var options: zi.Options = .{};
    var still = false;
    var jpeg: zi.encode.JpegOptions = .{};
    var names: [3][]const u8 = undefined;
    var n: usize = 0;
    for (argv[1..]) |a| {
        if (std.mem.eql(u8, a, "--as-stored")) {
            options.orient = false;
            options.to_srgb = false;
        } else if (std.mem.eql(u8, a, "--stored-colours")) {
            options.to_srgb = false;
        } else if (std.mem.eql(u8, a, "--still")) {
            still = true;
        } else if (std.mem.eql(u8, a, "--keep-damaged")) {
            options.damage = .keep;
        } else if (std.mem.startsWith(u8, a, "--quality=")) {
            jpeg.quality = std.fmt.parseInt(u8, a[10..], 10) catch fail("{s}", .{usage});
        } else if (std.mem.eql(u8, a, "--4:4:4")) {
            jpeg.subsampling = .@"4:4:4";
        } else if (std.mem.eql(u8, a, "--4:2:2")) {
            jpeg.subsampling = .@"4:2:2";
        } else if (std.mem.eql(u8, a, "--gray")) {
            jpeg.gray = true;
        } else if (std.mem.eql(u8, a, "--usual-tables")) {
            jpeg.optimize = false;
        } else if (n < names.len and !std.mem.startsWith(u8, a, "--")) {
            names[n] = a;
            n += 1;
        } else fail("{s}", .{usage});
    }
    const command = if (n > 0) std.meta.stringToEnum(Command, names[0]) else null;
    if (command == null or n != @as(usize, switch (command.?) {
        .info, .time => 2,
        else => 3,
    })) fail("{s}", .{usage});
    const d = std.Io.Dir.cwd().readFileAlloc(io, names[1], gpa, .limited(1 << 30)) catch |e| fail("{s}: {t}", .{ names[1], e });
    defer gpa.free(d);
    switch (command.?) {
        .info => {
            const i = zi.info(gpa, d, options) catch |e| fail("{s}: {t}", .{ names[1], e });
            var line: [256]u8 = undefined;
            const s = try std.fmt.bufPrint(&line, "{t} {d}x{d} orientation {t} frames {d}{s}\n", .{ i.format, i.width, i.height, i.orientation, i.frames, if (i.has_profile) " profile" else "" });
            try std.Io.File.stdout().writeStreamingAll(io, s);
        },
        .raw => {
            const f = std.Io.Dir.cwd().createFile(io, names[2], .{}) catch |e| fail("{s}: {t}", .{ names[2], e });
            defer f.close(io);
            var buffer: [1 << 16]u8 = undefined;
            var w = f.writer(io, &buffer);
            if (still) {
                var i = zi.decode(gpa, d, options) catch |e| fail("{s}: {t}", .{ names[1], e });
                defer i.deinit(gpa);
                try w.interface.print("{d} {d} 0\n", .{ i.width, i.height });
                try w.interface.writeAll(i.pixels);
            } else {
                const a = zi.Animation.open(gpa, d, options) catch |e| fail("{s}: {t}", .{ names[1], e });
                defer a.close();
                while (a.next() catch |e| fail("{s}: {t}", .{ names[1], e })) |frame| {
                    try w.interface.print("{d} {d} {d}\n", .{ a.width, a.height, frame.delay_ms });
                    try w.interface.writeAll(frame.pixels);
                }
            }
            try w.interface.flush();
        },
        .png, .jpeg, .webp => |kind| {
            var i = zi.decode(gpa, d, options) catch |e| fail("{s}: {t}", .{ names[1], e });
            defer i.deinit(gpa);
            const f = std.Io.Dir.cwd().createFile(io, names[2], .{}) catch |e| fail("{s}: {t}", .{ names[2], e });
            defer f.close(io);
            var buffer: [1 << 16]u8 = undefined;
            var w = f.writer(io, &buffer);
            (switch (kind) {
                .png => zi.encode.png(gpa, &w.interface, i, .{}),
                .jpeg => zi.encode.jpeg(gpa, &w.interface, i, jpeg),
                else => zi.encode.webp(gpa, &w.interface, i, .{}),
            }) catch |e| fail("{s}: {t}", .{ names[2], e });
            try w.interface.flush();
        },
        .time => {
            const from = std.Io.Clock.awake.now(io);
            const a = zi.Animation.open(gpa, d, options) catch |e| fail("{s}: {t}", .{ names[1], e });
            defer a.close();
            var frames: usize = 0;
            while (a.next() catch |e| fail("{s}: {t}", .{ names[1], e })) |_| frames += 1;
            const ns = from.untilNow(io, .awake).nanoseconds;
            std.debug.print("{d}x{d}, {d} frames, {d:.2} ms\n", .{ a.width, a.height, frames, @as(f64, @floatFromInt(ns)) / 1e6 });
        },
    }
}
