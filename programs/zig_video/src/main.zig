//! zvideo: inspects and decodes AV1 files.

const std = @import("std");
const zv = @import("zig_video");

const usage =
    \\usage: zvideo COMMAND FILE [OUTPUT] [OPTIONS]
    \\
    \\  packets FILE       list the temporal units: pts, seconds, size
    \\  headers FILE       print every sequence and frame header as JSON
    \\  md5 FILE           MD5 of every frame, as libaom's --rawvideo --md5 hashes it, then of the
    \\                     whole stream (without the chroma of monochrome pictures)
    \\  y4m FILE OUT       write YUV4MPEG2 ("-" for standard output)
    \\  yuv FILE OUT       write raw planar samples ("-" for standard output)
    \\  png FILE PREFIX    write PREFIX0001.png, PREFIX0002.png, ...
    \\  time FILE          decode, write nothing, report the speed
    \\
    \\  --threads N        worker threads (default: one per CPU)
    \\  --frames N         stop after N pictures
    \\  --no-grain         leave film grain out
    \\  --oppoint N        operating point of a scalable stream (default 0)
    \\  --all-layers       output every spatial layer
    \\  --max-samples N    refuse frames with more luma samples than this (default 35651584)
    \\
;

const Command = enum { packets, headers, md5, y4m, yuv, png, time };

const Args = struct {
    command: Command,
    file: []const u8,
    output: []const u8 = "",
    threads: usize = 0,
    frames: usize = std.math.maxInt(usize),
    options: zv.decoder.Options = .{},
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zvideo: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn parseArgs(argv: []const []const u8) ?Args {
    if (argv.len < 3) return null;
    var a: Args = .{ .command = std.meta.stringToEnum(Command, argv[1]) orelse return null, .file = argv[2] };
    var i: usize = 3;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--no-grain")) {
            a.options.film_grain = false;
        } else if (std.mem.eql(u8, arg, "--all-layers")) {
            a.options.all_layers = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            i += 1;
            if (i >= argv.len) return null;
            const n = std.fmt.parseInt(usize, argv[i], 10) catch return null;
            if (std.mem.eql(u8, arg, "--threads")) {
                a.threads = n;
            } else if (std.mem.eql(u8, arg, "--frames")) {
                a.frames = n;
            } else if (std.mem.eql(u8, arg, "--max-samples")) {
                a.options.max_frame_samples = n;
            } else if (std.mem.eql(u8, arg, "--oppoint")) {
                a.options.operating_point = std.math.cast(u5, n) orelse return null;
            } else return null;
        } else if (a.output.len == 0) {
            a.output = arg;
        } else return null;
    }
    const needs_output = a.command == .y4m or a.command == .yuv or a.command == .png;
    return if (needs_output == (a.output.len > 0)) a else null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = parseArgs(try init.minimal.args.toSlice(arena)) orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const data = std.Io.Dir.cwd().readFileAlloc(init.io, args.file, arena, .limited(1 << 32)) catch |err|
        fail("{s}: {t}", .{ args.file, err });

    const to_file = (args.command == .y4m or args.command == .yuv) and !std.mem.eql(u8, args.output, "-");
    const file = if (to_file) try std.Io.Dir.cwd().createFile(init.io, args.output, .{}) else std.Io.File.stdout();
    var out_buf: [1 << 16]u8 = undefined;
    var file_out = file.writer(init.io, &out_buf);
    const out = &file_out.interface;

    if (args.threads == 0) args.threads = std.Thread.getCpuCount() catch 1;
    var pool = zv.IoExecutor.init(init.io, args.threads);
    if (args.threads > 1) args.options.executor = pool.executor();

    const res = switch (args.command) {
        .packets => packets(data, out),
        .headers => headers(data, out),
        else => decode(init, args, data, out),
    };
    // What was decoded before an error is still written.
    try out.flush();
    // A Debug build shows where the error came from.
    if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) return res;
    res catch |err| fail("{s}: {t}", .{ args.file, err });
}

fn packets(data: []const u8, out: *std.Io.Writer) !void {
    var d = try zv.container.Demuxer.init(data);
    const info = d.info();
    const tick = @as(f64, @floatFromInt(info.timebase_num)) / @as(f64, @floatFromInt(info.timebase_den));
    while (try d.next()) |p| try out.print("{d} {d:.6} {d}\n", .{ p.pts, @as(f64, @floatFromInt(p.pts)) * tick, p.data.len });
}

const HeaderState = struct {
    seq: ?zv.header.SequenceHeader = null,
    refs: [8]zv.header.RefMeta = @splat(.{}),
};

fn headers(data: []const u8, out: *std.Io.Writer) !void {
    var d = try zv.container.Demuxer.init(data);
    var state: HeaderState = .{};
    while (try d.next()) |p| switch (p.format) {
        .low_overhead => {
            var it: zv.obu.Iterator = .{ .data = p.data };
            try unitHeaders(&state, &it, out);
        },
        .annex_b => {
            var it: zv.obu.AnnexBIterator = .{ .data = p.data };
            try unitHeaders(&state, &it, out);
        },
    };
}

fn unitHeaders(state: *HeaderState, it: anytype, out: *std.Io.Writer) !void {
    var seen = false;
    while (try it.next()) |o| switch (o.type) {
        .temporal_delimiter => seen = false,
        .sequence_header => {
            state.seq = try zv.header.SequenceHeader.parse(o.payload);
            try dump(out, "sequence", state.seq.?);
        },
        .frame, .frame_header => {
            if (seen) continue;
            if (state.seq == null) return error.InvalidBitstream;
            const s = &state.seq.?;
            var r = zv.bits.BitReader.init(o.payload);
            const h = try zv.header.parseFrameHeader(&r, s, &state.refs, .{ .temporal_id = o.temporal_id, .spatial_id = o.spatial_id });
            try dump(out, "frame", h);
            for (&state.refs, 0..) |*ref, i| {
                if (h.refresh_frame_flags >> @intCast(i) & 1 == 1) ref.* = h.refMeta(s);
            }
            seen = o.type == .frame_header and !h.show_existing_frame;
        },
        // Good enough for a listing: a header after a tile group is a new frame's.
        .tile_group => seen = false,
        else => {},
    };
}

fn dump(out: *std.Io.Writer, name: []const u8, value: anytype) !void {
    try out.print("{s} ", .{name});
    try std.json.Stringify.value(value, .{}, out);
    try out.writeByte('\n');
}

fn decode(init: std.process.Init, args: Args, data: []const u8, out: *std.Io.Writer) !void {
    const gpa = init.gpa;
    var demux = try zv.container.Demuxer.init(data);
    const info = demux.info();
    var dec = zv.Decoder.init(gpa, args.options);
    defer dec.deinit();
    var total = std.crypto.hash.Md5.init(.{});
    var n: usize = 0;
    const start = std.Io.Clock.awake.now(init.io);
    outer: while (try demux.next()) |p| {
        switch (p.format) {
            .low_overhead => try dec.decode(p.data),
            .annex_b => try dec.decodeAnnexB(p.data),
        }
        while (try dec.next()) |pic| {
            if (n == args.frames) break :outer;
            n += 1;
            switch (args.command) {
                .md5 => {
                    var h = std.crypto.hash.Md5.init(.{});
                    hashPicture(&h, pic, true);
                    hashPicture(&total, pic, false);
                    try out.print("{x}  {d}x{d}\n", .{ h.finalResult(), pic.width, pic.height });
                },
                .y4m => {
                    if (n == 1) {
                        // The format wants a rate; containers with a fine time base do not name one.
                        const named = info.timebase_den > 1 and info.timebase_den <= 1000;
                        try zv.writers.writeY4mHeader(out, pic, if (named) info.timebase_den else 25, if (named) info.timebase_num else 1);
                    }
                    try zv.writers.writeY4mFrame(out, pic);
                },
                .yuv => try zv.writers.writePlanes(out, pic),
                .png => try writePng(init, gpa, args.output, n, pic),
                else => {},
            }
        }
    }
    switch (args.command) {
        .md5 => try out.print("{x}  total\n", .{total.finalResult()}),
        .time => {
            const ms: f64 = @floatFromInt(start.untilNow(init.io, .awake).toMilliseconds());
            try out.print("{d} pictures in {d:.0} ms: {d:.1} per second, {d} threads\n", .{ n, ms, @as(f64, @floatFromInt(n)) * 1000 / @max(ms, 1), args.threads });
        },
        else => {},
    }
}

fn writePng(init: std.process.Init, gpa: std.mem.Allocator, prefix: []const u8, n: usize, pic: zv.Output) !void {
    const rgb = try gpa.alloc(u8, @as(usize, pic.width) * pic.height * 3);
    defer gpa.free(rgb);
    try zv.color.toRgb8(pic, rgb);
    const name = try std.fmt.allocPrint(gpa, "{s}{d:0>4}.png", .{ prefix, n });
    defer gpa.free(name);
    const file = try std.Io.Dir.cwd().createFile(init.io, name, .{});
    defer file.close(init.io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(init.io, &buf);
    try zv.writers.writePng(gpa, &w.interface, rgb, pic.width, pic.height);
    try w.interface.flush();
}

/// 8-bit samples are hashed as bytes, deeper ones as 16-bit little endian, plane after plane.
/// libaom writes neutral chroma planes for monochrome pictures.
fn hashPicture(h: *std.crypto.hash.Md5, pic: zv.Output, neutral_chroma: bool) void {
    const c = pic.color;
    var line: [1 << 17]u8 = undefined;
    for (0..if (c.mono_chrome and !neutral_chroma) 1 else 3) |i| {
        const sx: u1 = if (i > 0) c.subsampling_x else 0;
        const sy: u1 = if (i > 0) c.subsampling_y else 0;
        const w = (@as(usize, pic.width) + sx) >> sx;
        const grey = @as(u16, 1) << (c.bit_depth - 1);
        for (0..(@as(usize, pic.height) + sy) >> sy) |y| {
            const absent = i > 0 and c.mono_chrome;
            const row: []const u16 = if (absent) &.{} else pic.planes[i].row(y);
            if (c.bit_depth == 8) {
                for (line[0..w], 0..) |*o, x| o.* = @intCast(if (absent) grey else row[x]);
                h.update(line[0..w]);
            } else {
                for (0..w) |x| std.mem.writeInt(u16, line[2 * x ..][0..2], if (absent) grey else row[x], .little);
                h.update(line[0 .. 2 * w]);
            }
        }
    }
}
