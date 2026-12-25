//! DHCPv6 messages of other implementations, and of our own, against what Wireshark reads in
//! them, field by field.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const message = dhcp.v6.message;
const code = message.code;
const testing = std.testing;

/// The columns, as tools/vectors.py names them.
const Column = enum { msgtype, hopcount, linkaddr, peeraddr, xid, option_type, option_length, duid, iaid, t1, t2, address, address_preferred, address_valid, prefix, prefix_len, prefix_valid, status, dns, search };
const Row = struct {
    lists: [std.enums.values(Column).len]std.ArrayList(u8) = @splat(.empty),
    a: std.mem.Allocator,

    fn add(r: *Row, c: Column, comptime fmt: []const u8, args: anytype) !void {
        const l = &r.lists[@intFromEnum(c)];
        const s = try std.fmt.allocPrint(r.a, fmt, args);
        if (l.items.len != 0) try l.append(r.a, ',');
        try l.appendSlice(r.a, s);
    }

    fn read(r: *Row, bytes: []const u8) anyerror!void {
        if (try message.Relay.parse(bytes)) |x| {
            try r.add(.msgtype, "{d}", .{@intFromEnum(x.type)});
            try r.add(.hopcount, "{d}", .{x.hops});
            try r.add(.linkaddr, "{f}", .{x.link});
            try r.add(.peeraddr, "{f}", .{x.peer});
            return r.options(try .parse(bytes[34..]));
        }
        const m = try message.Message.parse(bytes);
        try r.add(.msgtype, "{d}", .{@intFromEnum(m.type)});
        try r.add(.xid, "0x{x:0>6}", .{m.xid});
        try r.options(m.options);
        const s = dhcp.v6.client.readSettings(m.options);
        for (s.dns.slice()) |x| try r.add(.dns, "{f}", .{x});
        for (s.search.slice()) |*x| try r.add(.search, "{s}.", .{x.slice()});
    }

    fn options(r: *Row, o: message.Options) anyerror!void {
        var it = o.iterator();
        while (it.next()) |x| {
            try r.add(.option_type, "{d}", .{x.code});
            try r.add(.option_length, "{d}", .{x.data.len});
            switch (x.code) {
                code.client_id, code.server_id => {
                    try testing.expect(message.validDuid(x.data));
                    try r.add(.duid, "{x}", .{x.data});
                },
                code.status => try r.add(.status, "{d}", .{std.mem.readInt(u16, x.data[0..2], .big)}),
                code.relay_message => try r.read(x.data),
                code.ia_na, code.ia_pd => {
                    const ia = (try message.Association.parse(x)).?;
                    try r.add(.iaid, "{x}", .{&ia.id});
                    try r.add(.t1, "{d}", .{ia.t1});
                    try r.add(.t2, "{d}", .{ia.t2});
                    try r.options(ia.options);
                    var items = ia.items();
                    while (try items.next()) |i| if (ia.kind == .address) {
                        try r.add(.address, "{f}", .{i.address});
                        try r.add(.address_preferred, "{d}", .{i.preferred});
                        try r.add(.address_valid, "{d}", .{i.valid});
                    } else {
                        try r.add(.prefix, "{f}", .{i.address});
                        try r.add(.prefix_len, "{d}", .{i.len});
                        try r.add(.prefix_valid, "{d}", .{i.valid});
                    };
                },
                else => {},
            }
        }
    }
};

test "v6 captured: every message reads as Wireshark reads it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, @embedFile("captured6.tsv"), '\n');
    var programs: std.StringHashMap(void) = .init(a);
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        errdefer std.debug.print("{s}\n", .{line});
        var f = std.mem.splitScalar(u8, line, '\t');
        try programs.put(f.next().?, {});
        var raw: [message.max_len]u8 = undefined;
        var row: Row = .{ .a = a };
        try row.read(try std.fmt.hexToBytes(&raw, f.next().?));
        for (std.enums.values(Column)) |c| {
            errdefer std.debug.print("{t}\n", .{c});
            try testing.expectEqualStrings(f.next().?, row.lists[@intFromEnum(c)].items);
        }
        count += 1;
    }
    try testing.expect(count >= 25);
    for ([_][]const u8{ "dnsmasq", "dnsmasq-relay", "kea", "dhclient", "dhcpcd", "dhcp6c", "zdhcp" }) |p| try testing.expect(programs.contains(p));
}
