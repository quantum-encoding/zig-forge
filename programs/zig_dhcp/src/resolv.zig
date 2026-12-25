//! resolv.conf from a lease. Every name and address has been checked before it gets here.

const std = @import("std");

pub const max_len = 4096;

/// `settings` is a DHCPv4 `client.Lease` or a DHCPv6 `Settings`.
pub fn write(settings: anytype, interface: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const S = @typeInfo(@TypeOf(settings)).pointer.child;
    try w.print("# From DHCP on {s}\n", .{interface});
    if (settings.search.len != 0) {
        try w.writeAll("search");
        for (settings.search.slice()) |*n| try w.print(" {s}", .{n.slice()});
        try w.writeAll("\n");
    } else if (@hasField(S, "domain")) {
        if (settings.domain) |*d| try w.print("search {s}\n", .{d.slice()});
    }
    for (settings.dns.slice()) |a| {
        try w.print("nameserver {f}", .{a});
        // A link-local address means nothing without its link.
        if (@hasDecl(@TypeOf(a), "isLinkLocal") and !@hasField(S, "domain") and a.isLinkLocal()) try w.print("%{s}", .{interface});
        try w.writeAll("\n");
    }
}
