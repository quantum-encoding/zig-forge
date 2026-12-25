//! Prints what the library finds in archives, as tools/judge.py does for others.

const std = @import("std");
const listing = @import("listing");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip();
    while (args.next()) |path| {
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        var in_buf: [4096]u8 = undefined;
        var in = f.reader(io, &in_buf);
        var buf: [65536]u8 = undefined;
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        try w.print("== {s}\n", .{name});
        // A line that fails half way is not shown.
        var lines: std.Io.Writer.Allocating = .init(init.gpa);
        defer lines.deinit();
        const r = if (std.mem.endsWith(u8, path, ".zip"))
            zipped(init.gpa, io, f, &lines.writer, &buf)
        else
            listing.all(init.gpa, &lines.writer, &in.interface, &buf, .{ .allow_missing_end = true });
        const text = lines.written();
        try w.writeAll(text[0..if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0]);
        r catch |e| try w.print("!! {s}\n", .{@errorName(e)});
    }
    try w.flush();
}

const Input = struct { io: std.Io, file: std.Io.File };

fn readAt(ctx: *anyopaque, at: u64, buf: []u8) error{ReadFailed}!void {
    const x: *Input = @ptrCast(@alignCast(ctx));
    if ((x.file.readPositionalAll(x.io, buf, at) catch return error.ReadFailed) != buf.len) return error.ReadFailed;
}

fn zipped(gpa: std.mem.Allocator, io: std.Io, f: std.Io.File, w: *std.Io.Writer, buf: []u8) !void {
    var x: Input = .{ .io = io, .file = f };
    const src: listing.zip.Source = .{ .ctx = &x, .size = try f.length(io), .readAt = readAt };
    try listing.zipAll(gpa, w, src, buf, .{ .allow_trailing = true });
}
