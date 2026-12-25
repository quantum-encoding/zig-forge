//! Which names a certificate may be asked for: host names (RFC 1123), in lower case. No
//! wildcards, which only dns-01 can prove, and no IP addresses.

const std = @import("std");
const limits = @import("limits.zig");

pub const Error = error{ BadName, WildcardUnsupported, AddressUnsupported };

pub fn check(name: []const u8) Error!void {
    if (std.mem.startsWith(u8, name, "*.")) return error.WildcardUnsupported;
    if (name.len == 0 or name.len > limits.max_name) return error.BadName;
    if (std.mem.indexOfScalar(u8, name, ':') != null) return error.AddressUnsupported;
    var labels = std.mem.splitScalar(u8, name, '.');
    var last: []const u8 = "";
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.BadName;
        if (label[0] == '-' or label[label.len - 1] == '-') return error.BadName;
        for (label) |c| switch (c) {
            'a'...'z', '0'...'9', '-' => {},
            else => return error.BadName,
        };
        last = label;
    }
    // RFC 1123 section 2.1: a dotted-decimal address has a last part that no name has.
    for (last) |c| {
        if (!std.ascii.isDigit(c)) return;
    }
    return error.AddressUnsupported;
}

test check {
    for ([_][]const u8{ "example.com", "a", "xn--bcher-kva.example", "1.example", "a-b.c1" }) |n| try check(n);
    for ([_][]const u8{ "", ".", "a.", ".a", "a..b", "-a.b", "a-.b", "A.b", "a_b.c", "a b", "a/b", "a\x00b", "b\xc3\xbccher.de", &@as([64]u8, @splat('a')) }) |n|
        try std.testing.expectError(error.BadName, check(n));
    try std.testing.expectError(error.WildcardUnsupported, check("*.example.com"));
    for ([_][]const u8{ "192.0.2.1", "::1", "7" }) |n| try std.testing.expectError(error.AddressUnsupported, check(n));
}
