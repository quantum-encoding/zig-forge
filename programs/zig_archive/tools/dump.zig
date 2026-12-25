//! Prints what the library finds in archives, as tools/judge.py does for others.

const std = @import("std");
const listing = @import("listing");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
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
        const r = listing.all(init.gpa, &lines.writer, &in.interface, &buf, .{ .allow_missing_end = true });
        const text = lines.written();
        try w.writeAll(text[0..if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0]);
        r catch |e| try w.print("!! {s}\n", .{@errorName(e)});
    }
    try w.flush();
}
