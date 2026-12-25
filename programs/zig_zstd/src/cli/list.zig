//! `-l`: what is in files, from their headers only.

const std = @import("std");
const Io = std.Io;
const zstd = @import("zstd");
const console = @import("console.zig");
const Size = console.Size;
const name = console.name;
const say = console.say;

const Info = struct {
    frames: u64 = 0,
    skips: u64 = 0,
    in: u64 = 0,
    out: u64 = 0,
    out_unknown: bool = false,
    window: u64 = 0,
    dictionary: u32 = 0,
    check: bool = false,
    sum: u32 = 0,

    fn ratio(i: *const Info) f64 {
        return if (i.in == 0) 0 else @as(f64, @floatFromInt(i.out)) / @as(f64, @floatFromInt(i.in));
    }

    fn row(i: *const Info, w: *Io.Writer, check: []const u8) !void {
        try w.print("{d:>6}  {d:>5}  {f}  ", .{ i.frames + i.skips, i.skips, Size.of(i.in).in(6, 4) });
        if (i.out_unknown) {
            try w.print("                     {s:>5}  ", .{check});
        } else try w.print("{f}  {d:>5.3}  {s:>5}  ", .{ Size.of(i.out).in(8, 4), i.ratio(), check });
    }

    fn details(i: *const Info, w: *Io.Writer, file: []const u8) !void {
        try w.print("{f} \n# Zstandard Frames: {d}\n", .{ name(file), i.frames });
        if (i.skips > 0) try w.print("# Skippable Frames: {d}\n", .{i.skips});
        try w.print("DictID: {d}\n", .{i.dictionary});
        try w.print("Window Size: {f} ({d} B)\n", .{ Size.of(i.window).in(0, 0), i.window });
        try w.print("Compressed Size: {f} ({d} B)\n", .{ Size.of(i.in).in(0, 0), i.in });
        if (!i.out_unknown) {
            try w.print("Decompressed Size: {f} ({d} B)\n", .{ Size.of(i.out).in(0, 0), i.out });
            try w.print("Ratio: {d:.4}\n", .{i.ratio()});
        }
        if (i.check and i.frames == 1) {
            try w.print("Check: XXH64 {x:0>8}\n\n", .{i.sum});
        } else try w.print("Check: {s}\n\n", .{if (i.check) "XXH64" else "None"});
    }
};

pub fn run(io: Io, files: []const []const u8) !u8 {
    for (files) |f| if (std.mem.eql(u8, f, "-")) {
        say(1, "zstd: --list does not support reading from standard input \n", .{});
        return 1;
    };
    if (files.len == 0) {
        if (!try Io.File.stdin().isTty(io)) say(1, "zstd: --list does not support reading from standard input \n", .{});
        say(1, "No files given \n", .{});
        return 1;
    }
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    const w = &out.interface;
    const brief = console.level <= 2;
    if (brief) try w.writeAll("Frames  Skips  Compressed  Uncompressed  Ratio  Check  Filename\n");
    var total: Info = .{ .check = true };
    var count: usize = 0;
    var status: u8 = 0;
    for (files) |f| {
        var i: Info = .{};
        if (analyze(io, f, &i)) |_| {} else |e| {
            status = 1;
            switch (e) {
                error.NotZstd => try w.print("File \"{f}\" not compressed by zstd \n", .{name(f)}),
                error.Truncated => try w.print("File \"{f}\" is truncated \n", .{name(f)}),
                error.Corrupt => say(1, "Error while parsing \"{f}\" \n", .{name(f)}),
                error.NotRegular, error.FileNotFound => say(1, "Error : {f} is not a file \n", .{name(f)}),
                else => say(1, "Error: could not open source file {f}: {s} \n", .{ name(f), console.reason(e) }),
            }
            if (!brief) try w.writeByte('\n');
            continue;
        }
        if (brief) {
            try i.row(w, if (i.check) "XXH64" else "None");
            try w.print("{f}\n", .{name(f)});
        } else try i.details(w, f);
        count += 1;
        total.frames += i.frames;
        total.skips += i.skips;
        total.in += i.in;
        total.out +|= i.out;
        total.out_unknown = total.out_unknown or i.out_unknown;
        total.check = total.check and i.check;
    }
    if (files.len > 1 and brief) {
        try w.writeAll("----------------------------------------------------------------- \n");
        try total.row(w, if (total.check) "XXH64" else "");
        try w.print("{d} files\n", .{count});
    }
    try w.flush();
    return status;
}

fn analyze(io: Io, path: []const u8, i: *Info) !void {
    if ((try Io.Dir.cwd().statFile(io, path, .{})).kind != .file) return error.NotRegular;
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    i.in = (try file.stat(io)).size;
    if (i.in == 0) return error.NotZstd;
    var at: u64 = 0;
    var b: [zstd.frame.Header.max]u8 = undefined;
    while (at < i.in) {
        const n = try file.readPositionalAll(io, &b, at);
        const h = zstd.frame.Header.parse(b[0..n]) catch |e| return e;
        switch (h) {
            .needs => return if (n < 4) error.NotZstd else error.Truncated,
            .skippable => |s| {
                at += s.bytes + @as(u64, s.size);
                i.skips += 1;
            },
            .zstd => |z| {
                if (z.content) |c| i.out +|= c else i.out_unknown = true;
                i.dictionary = if (i.frames > 0 and i.dictionary != z.dictionary) 0 else z.dictionary;
                i.window = z.window;
                at += z.bytes;
                while (true) {
                    if (try file.readPositionalAll(io, b[0..3], at) != 3) return error.Truncated;
                    const block = zstd.frame.BlockHeader.parse(b[0..3]);
                    if (block.kind == .reserved) return error.Corrupt;
                    at += 3 + @as(u64, block.body());
                    if (block.last) break;
                }
                if (z.checksum) {
                    if (try file.readPositionalAll(io, b[0..4], at) != 4) return error.Truncated;
                    i.sum = std.mem.readInt(u32, b[0..4], .little);
                    i.check = true;
                    at += 4;
                }
                i.frames += 1;
            },
        }
    }
    if (at != i.in) return error.Truncated;
}
