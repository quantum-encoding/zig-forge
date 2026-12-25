//! Compile check: every decoder and encoder without an operating system.

const std = @import("std");
const zi = @import("root.zig");

pub const panic = std.debug.no_panic;

var heap: [1 << 16]u8 = undefined;

export fn zig_image_probe(data: [*]const u8, len: usize, out: [*]u8, room: usize) usize {
    var fba = std.heap.FixedBufferAllocator.init(&heap);
    const gpa = fba.allocator();
    const d = data[0..len];
    _ = zi.info(gpa, d, .{}) catch return 0;
    var w: std.Io.Writer = .fixed(out[0..room]);
    var i = zi.decode(gpa, d, .{ .damage = .keep }) catch return 0;
    defer i.deinit(gpa);
    zi.encode.png(gpa, &w, i, .{}) catch return 0;
    zi.encode.jpeg(gpa, &w, i, .{}) catch return 0;
    zi.encode.webp(gpa, &w, i, .{}) catch return 0;
    const a = zi.Animation.open(gpa, d, .{}) catch return 0;
    defer a.close();
    while (a.next() catch null) |f| w.writeAll(f.pixels) catch return 0;
    return w.end;
}
