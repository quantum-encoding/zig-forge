//! Uses all of the core, so that it is compiled where there is no operating system.

const std = @import("std");
const archive = @import("root.zig");

var memory: [1 << 16]u8 = undefined;

export fn use(in: [*]const u8, len: usize, out: [*]u8, room: usize) usize {
    return run(in[0..len], out[0..room]) catch 0;
}

fn run(bytes: []const u8, out: []u8) !usize {
    var fba: std.heap.FixedBufferAllocator = .init(&memory);
    const gpa = fba.allocator();
    var w: std.Io.Writer = .fixed(out);
    {
        var in: std.Io.Reader = .fixed(bytes);
        var r: archive.tar.Reader = .init(gpa, &in, .{});
        defer r.deinit();
        var t: archive.tar.Writer = .init(gpa, &w, .{});
        defer t.deinit();
        while (try r.next()) |e| {
            try t.begin(e);
            _ = r.skipHole();
            try r.stream(&w);
        }
        try t.add(.{ .name = "a" }, "b");
        try t.finish();
    }
    var in: std.Io.Reader = .fixed(bytes);
    var r: archive.cpio.Reader = .init(gpa, &in, .{});
    defer r.deinit();
    var c: archive.cpio.Writer = .init(&w, .{});
    while (try r.next()) |e| {
        try c.begin(e);
        try r.stream(&w);
    }
    try c.add(.{ .name = "a" }, "b");
    try c.finish();
    const all: []const u8 = bytes;
    var z: archive.zip.Reader = try .init(gpa, .fixed(&all), .{});
    defer z.deinit();
    var p2: archive.zip.Writer = .init(gpa, &w);
    defer p2.deinit();
    for (z.entries) |*e| {
        const contents = try z.readAlloc(gpa, e, 1 << 12);
        try p2.add(.{ .name = e.name, .method = .zstd }, contents);
        try p2.begin(.{ .name = e.name, .mtime = e.mtime() }, null);
        try p2.write(contents);
        try p2.end();
    }
    try p2.finish("");
    if (try z.unlisted() > 0) return 0;
    if (try z.find("a")) |e| if (e.kind() == .dir) return 1;
    var path: [archive.names.path_max]u8 = undefined;
    const p = try archive.names.clean(&path, bytes);
    return w.end + @intFromBool(archive.names.linkStays(p, bytes));
}
