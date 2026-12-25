const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");

const Address = ipv6.Address;
const Prefix = ipv6.Prefix;
const t = std.testing;

fn expectText(expected: []const u8, input: []const u8) !void {
    var buf: [ipv6.address.max_text]u8 = undefined;
    try t.expectEqualStrings(expected, (try Address.parse(input)).toText(&buf));
}

test "text: CPython ipaddress agrees on every accepted, refused and canonical form" {
    var rows: vectors.Rows = .init(@embedFile("addresses.tsv"));
    var accepted: usize = 0;
    var refused: usize = 0;
    while (rows.next()) |r| {
        var row = r;
        const text = row.str();
        const bytes = row.str();
        errdefer std.debug.print("text: '{s}'\n", .{text});
        if (std.mem.eql(u8, bytes, "-")) {
            refused += 1;
            try t.expectError(error.InvalidAddress, Address.parse(text));
            continue;
        }
        accepted += 1;
        const a = try Address.parse(text);
        var want: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&want, bytes);
        try t.expectEqual(want, a.bytes);
        var buf: [ipv6.address.max_text]u8 = undefined;
        try t.expectEqualStrings(row.str(), a.toText(&buf));
        const flags = row.str();
        const got = [_]bool{
            a.isMulticast(), a.isLinkLocal(), a.isSiteLocal(), a.isLoopback(), a.isUnspecified(), a.isV4Mapped(),
        };
        for (got, flags) |g, f| try t.expectEqual(f != '.', g);
    }
    try t.expect(accepted > 800 and refused > 300);
}

test "text: RFC 5952 examples" {
    // Section 1 and 2: every one of these is 2001:db8::1.
    for ([_][]const u8{
        "2001:db8:0:0:1:0:0:1", "2001:0db8:0:0:1:0:0:1", "2001:db8::1:0:0:1",
        "2001:db8::0:1:0:0:1",  "2001:0db8::1:0:0:1",    "2001:db8:0:0:1::1",
        "2001:db8:0000:0:1::1", "2001:DB8:0:0:1::1",
    }) |text| try expectText("2001:db8::1:0:0:1", text);
    // Section 2.1 and 4.1: leading zeros.
    for ([_][]const u8{
        "2001:db8:aaaa:bbbb:cccc:dddd:eeee:0001", "2001:db8:aaaa:bbbb:cccc:dddd:eeee:001",
        "2001:db8:aaaa:bbbb:cccc:dddd:eeee:01",   "2001:db8:aaaa:bbbb:cccc:dddd:eeee:1",
    }) |text| try expectText("2001:db8:aaaa:bbbb:cccc:dddd:eeee:1", text);
    // Section 4.2.1: shorten as much as possible.
    try expectText("2001:db8::2:1", "2001:db8:0:0:0:0:2:1");
    // Section 4.2.2: one zero group is not shortened.
    try expectText("2001:db8:0:1:1:1:1:1", "2001:db8::1:1:1:1:1");
    // Section 4.2.3: the longest run, and the first of equals.
    try expectText("2001:0:0:1::1", "2001:0:0:1:0:0:0:1");
    try expectText("2001:db8::1:0:0:1", "2001:db8:0:0:1:0:0:1");
    // Section 4.3: lower case.
    try expectText("2001:db8:aaaa:bbbb:cccc:dddd:eeee:aaaa", "2001:db8:aaaa:bbbb:cccc:dddd:eeee:AaAa");
    // Section 5: IPv4-mapped addresses keep the dotted form.
    try expectText("::ffff:192.0.2.1", "0:0:0:0:0:ffff:192.0.2.1");
    try expectText("::ffff:192.0.2.1", "::ffff:c000:201");
}

test "derived addresses: RFC 4291 and RFC 2464 examples" {
    // RFC 4291 section 2.7.1: 4037::01:800:200E:8C6C has solicited-node address FF02::1:FF0E:8C6C.
    const a = try Address.parse("4037::01:800:200E:8C6C");
    const solicited = try Address.parse("FF02::1:FF0E:8C6C");
    try t.expect(a.solicitedNode().eql(solicited));
    try t.expect(solicited.isSolicitedNode() and !a.isSolicitedNode());
    try t.expect(!Address.all_nodes.isSolicitedNode());
    // RFC 2464 section 4: 34-56-78-9A-BC-DE gives 36-56-78-FF-FE-9A-BC-DE.
    try t.expectEqual(
        [8]u8{ 0x36, 0x56, 0x78, 0xff, 0xfe, 0x9a, 0xbc, 0xde },
        ipv6.address.eui64(.{ 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde }),
    );
    // RFC 2464 section 7: 33-33 and the last four octets.
    try t.expectEqual(ipv6.Mac{ 0x33, 0x33, 0xff, 0x0e, 0x8c, 0x6c }, solicited.multicastMac());
}

test "scope: RFC 6724 section 3 and RFC 4291 section 2.7" {
    const Case = struct { []const u8, ipv6.address.Scope };
    for ([_]Case{
        .{ "ff01::1", .interface_local },         .{ "ff02::1", .link_local },
        .{ "ff05::2", .site_local },              .{ "ff08::1", .organization_local },
        .{ "ff0e::1", .global },                  .{ "fe80::1", .link_local },
        .{ "::1", .link_local },                  .{ "fec0::1", .site_local },
        .{ "fd00::1", .global },                  .{ "2001:db8::1", .global },
        .{ "::ffff:169.254.1.1", .link_local },   .{ "::ffff:127.0.0.1", .link_local },
        .{ "::ffff:10.0.0.1", .global },          .{ "::ffff:192.168.1.1", .global },
        .{ "2002:c633:6401::1", .global },
    }) |c| try t.expectEqual(c[1], (try Address.parse(c[0])).scope());
}

test "prefixes: RFC 4291 section 2.3 texts, containment at the bit boundary" {
    // The legal spellings of the 60-bit prefix 20010DB80000CD3 in section 2.3.
    for ([_][]const u8{ "2001:0DB8:0000:CD30:0000:0000:0000:0000/60", "2001:0DB8::CD30:0:0:0:0/60", "2001:0DB8:0:CD30::/60" }) |text| {
        const p = try Prefix.parse(text);
        try t.expectEqual(60, p.len);
        try t.expect(p.contains(try .parse("2001:db8:0:cd3f:ffff::")));
        try t.expect(!p.contains(try .parse("2001:db8:0:cd40::")));
        try t.expect(!p.contains(try .parse("2001:db8:0:cd2f:ffff::")));
    }
    // And the ones it calls not legal.
    for ([_][]const u8{
        "2001:0DB8:0:CD3/60", "2001:0DB8::CD30/60", "2001:0DB8::CD3/60", // the last two leave host bits set
        "2001:db8::/129",     "2001:db8::/",        "2001:db8::/032",
        "2001:db8::/+3",      "2001:db8::",         "/64",
    }) |text| try t.expectError(error.InvalidAddress, Prefix.parse(text));
    try t.expect((try Prefix.parse("::/0")).contains(.all_nodes));
    try t.expect(!(try Prefix.parse("::1/128")).contains(.unspecified));
}

test "reserved interface identifiers: the IANA registry's ranges and their neighbours" {
    const reserved = ipv6.address.isReservedInterfaceId;
    const hex = struct {
        fn f(v: u64) [8]u8 {
            var out: [8]u8 = undefined;
            std.mem.writeInt(u64, &out, v, .big);
            return out;
        }
    }.f;
    for ([_]u64{ 0, 0x02005efffe000000, 0x02005efffe005213, 0x02005efffeffffff, 0xfdffffffffffff80, 0xfdffffffffffffff }) |v|
        try t.expect(reserved(hex(v)));
    for ([_]u64{ 1, 0x02005efffdffffff, 0x02005effff000000, 0xfdffffffffffff7f, 0xfe00000000000000 }) |v|
        try t.expect(!reserved(hex(v)));
}
