//! Messages of other implementations, and of our own, against what Wireshark reads in them.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const testing = std.testing;

test "captured: every message reads as Wireshark reads it" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("captured.tsv"), '\n');
    var programs: std.StringHashMap(void) = .init(testing.allocator);
    defer programs.deinit();
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        errdefer std.debug.print("{s}\n", .{line});
        var f = std.mem.splitScalar(u8, line, '\t');
        try programs.put(f.next().?, {});
        var raw: [2048]u8 = undefined;
        // Recorded on a virtual link, where the kernel leaves its own checksums open.
        const u = dhcp.frame.parse(try std.fmt.hexToBytes(&raw, f.next().?), .trusted).?.udp;
        const m = try dhcp.message.Message.parse(u.payload);
        try testing.expectEqual(try std.fmt.parseInt(u32, f.next().?, 16), m.header.xid);
        try testing.expect(m.header.yiaddr.eql(try .parse(f.next().?)));
        var it = m.options.iterator();
        var options = std.mem.splitScalar(u8, f.next().?, ',');
        while (options.next()) |o| {
            const colon = std.mem.indexOfScalar(u8, o, ':').?;
            const p = it.next().?;
            try testing.expectEqual(try std.fmt.parseInt(u8, o[0..colon], 10), p.code);
            var v: [255]u8 = undefined;
            try testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&v, o[colon + 1 ..]), p.data);
        }
        try testing.expectEqual(null, it.next());
        count += 1;
    }
    try testing.expect(count >= 20);
    for ([_][]const u8{ "dnsmasq", "udhcpd", "dhcpd", "kea", "udhcpc", "dhclient", "dhcpcd", "zdhcp" }) |p| try testing.expect(programs.contains(p));
}
