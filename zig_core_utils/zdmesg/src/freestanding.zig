//! Compiled for a target without an operating system, to keep kmsg.zig free of one.

const kmsg = @import("kmsg.zig");
const std = @import("std");

/// Write the records in `p[0..n]` as text; returns the length.
export fn kmsg_show(p: [*]const u8, n: usize, out: [*]u8, room: usize) usize {
    var w: std.Io.Writer = .fixed(out[0..room]);
    var f: kmsg.Syslog = .{ .rest = p[0..n] };
    while (f.next()) |r| kmsg.writeText(&w, r.text, true, 0) catch break;
    var k: kmsg.KmsgFile = .{ .rest = p[0..n] };
    while (k.next()) |r| kmsg.writeText(&w, r.text, true, 0) catch break;
    return w.end;
}
