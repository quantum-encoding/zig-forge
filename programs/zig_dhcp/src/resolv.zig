//! resolv.conf from a lease. Every name and address has been checked before it gets here.

const std = @import("std");
const client = @import("client.zig");

pub const max_len = 4096;

pub fn write(l: *const client.Lease, interface: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("# From DHCP on {s}\n", .{interface});
    if (l.search.len != 0) {
        try w.writeAll("search");
        for (l.search.slice()) |*n| try w.print(" {s}", .{n.slice()});
        try w.writeAll("\n");
    } else if (l.domain) |*d| try w.print("search {s}\n", .{d.slice()});
    for (l.dns.slice()) |a| try w.print("nameserver {f}\n", .{a});
}
