//! Compiled for a target without an operating system, to keep zip.zig free of one.

const std = @import("std");
const zip = @import("zip.zig");

var memory: [1 << 20]u8 = undefined;
var buffers: zip.Buffers = undefined;

/// Number of bytes that the entries of an archive decode to, or -1.
export fn zip_check(p: [*]const u8, n: usize) i64 {
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const bytes: []const u8 = p[0..n];
    const z = zip.Archive.open(fixed.allocator(), zip.memorySource(&bytes), .{}) catch return -1;
    var total: i64 = 0;
    for (z.entries) |*e| {
        var none: std.Io.Writer.Discarding = .init(&.{});
        z.extract(e, &none.writer, &buffers) catch return -1;
        total +|= @bitCast(e.size & std.math.maxInt(i64));
    }
    return total;
}

export fn zip_write(p: [*]u8, n: usize) usize {
    var w: std.Io.Writer = .fixed(p[0..n]);
    const e: zip.New = .{ .name = "a", .flags = zip.flag_descriptor };
    zip.writeLocal(&w, &e) catch return 0;
    zip.writeDescriptor(&w, &e) catch return 0;
    zip.writeCentral(&w, &e) catch return 0;
    zip.writeEnd(&w, 1, 47, 47, "", true) catch return 0;
    return w.end;
}
