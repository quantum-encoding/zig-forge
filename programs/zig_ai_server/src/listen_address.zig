//! What `--host` accepts: an IP address, or `localhost`.

const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

/// Null for anything else: a name must never widen to all addresses.
pub fn parse(host: []const u8, port: u16) ?IpAddress {
    const text = if (std.ascii.eqlIgnoreCase(host, "localhost")) "127.0.0.1" else host;
    return IpAddress.parse(text, port) catch null;
}

test "--host: addresses and localhost" {
    const expectEqual = std.testing.expectEqual;
    const loopback4 = IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 8080 } };
    try expectEqual(loopback4, parse("127.0.0.1", 8080).?);
    try expectEqual(loopback4, parse("localhost", 8080).?);
    try expectEqual(IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 8080 } }, parse("0.0.0.0", 8080).?);

    const loopback6 = parse("::1", 8080).?;
    try expectEqual([_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, loopback6.ip6.bytes);
    try expectEqual(8080, loopback6.ip6.port);
}

test "--host: names and nonsense are refused" {
    for ([_][]const u8{ "", "example.com", "my-server", "127.0.0", "127.0.0.1:80", "256.0.0.1" }) |host|
        try std.testing.expect(parse(host, 8080) == null);
}
