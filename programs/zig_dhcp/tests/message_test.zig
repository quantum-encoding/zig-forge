const std = @import("std");
const dhcp = @import("zig_dhcp");
const message = dhcp.message;
const text = dhcp.text;
const Address = dhcp.ip4.Address;
const testing = std.testing;

/// A reply with these octets as its options field.
fn reply(options: []const u8, buf: *[1500]u8) []u8 {
    @memset(buf[0..240], 0);
    buf[0..3].* = .{ 2, 1, 6 };
    buf[236..240].* = .{ 99, 130, 83, 99 };
    @memcpy(buf[240..][0..options.len], options);
    return buf[0 .. 240 + options.len];
}

test "RFC 3396 section 8: a split option is one value" {
    const whole = [_]u8{ 53, 1, 5, 67, 13 } ++ "/diskless/foo".* ++ [_]u8{255};
    const split = [_]u8{ 53, 1, 5, 67, 7 } ++ "/diskle".* ++ [_]u8{ 67, 6 } ++ "ss/foo".* ++ [_]u8{255};
    for ([_][]const u8{ &whole, &split }) |o| {
        var buf: [1500]u8 = undefined;
        const m = try message.Message.parse(reply(o, &buf));
        var v: [64]u8 = undefined;
        try testing.expectEqualStrings("/diskless/foo", (try m.options.get(67, &v)).?);
    }
}

test "RFC 3397 section 3: a search list in three options, with a pointer" {
    const o = [_]u8{ 53, 1, 5 } ++ [_]u8{ 119, 9, 3, 'e', 'n', 'g', 5, 'a', 'p', 'p', 'l' } ++
        [_]u8{ 119, 9, 'e', 3, 'c', 'o', 'm', 0, 9, 'm', 'a' } ++
        [_]u8{ 119, 9, 'r', 'k', 'e', 't', 'i', 'n', 'g', 0xc0, 4, 255 };
    var buf: [1500]u8 = undefined;
    const m = try message.Message.parse(reply(&o, &buf));
    var v: [64]u8 = undefined;
    var names: [4]text.Name = undefined;
    const got = try text.readNames((try m.options.get(119, &v)).?, true, &names);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("eng.apple.com", got[0].slice());
    try testing.expectEqualStrings("marketing.apple.com", got[1].slice());
}

test "RFC 3442: the examples of destination descriptors, both ways" {
    const cases = [_]struct { net: []const u8, octets: []const u8 }{
        .{ .net = "0.0.0.0/0", .octets = &.{0} },
        .{ .net = "10.0.0.0/8", .octets = &.{ 8, 10 } },
        .{ .net = "10.0.0.0/24", .octets = &.{ 24, 10, 0, 0 } },
        .{ .net = "10.17.0.0/16", .octets = &.{ 16, 10, 17 } },
        .{ .net = "10.27.129.0/24", .octets = &.{ 24, 10, 27, 129 } },
        .{ .net = "10.229.0.128/25", .octets = &.{ 25, 10, 229, 0, 128 } },
        .{ .net = "10.198.122.47/32", .octets = &.{ 32, 10, 198, 122, 47 } },
    };
    var all: [128]u8 = undefined;
    var len: usize = 0;
    for (cases) |c| {
        const r: message.Route = .{ .to = try .parse(c.net), .via = .of(192, 0, 2, 1) };
        var b: [9]u8 = undefined;
        const w = message.writeRoute(r, &b);
        try testing.expectEqualSlices(u8, c.octets, w[0 .. w.len - 4]);
        @memcpy(all[len..][0..w.len], w);
        len += w.len;
    }
    var out: [16]message.Route = undefined;
    const got = try message.readRoutes(all[0..len], &out);
    try testing.expectEqual(cases.len, got.len);
    for (cases, got) |c, r| try testing.expectFmt(c.net, "{f}", .{r.to});
    // Every cut inside a route is an error; bits after the prefix are cleared.
    for (1..5) |n| try testing.expectError(error.Malformed, message.readRoutes(all[0..n], &out));
    try testing.expectError(error.Malformed, message.readRoutes(&.{ 33, 1, 1, 1, 1, 1, 1, 1, 1, 1 }, &out));
    try testing.expectFmt("10.0.0.0/7", "{f}", .{(try message.readRoutes(&.{ 7, 11, 1, 1, 1, 1 }, &out))[0].to});
}

test "RFC 2131 section 4.1: options, then file, then sname, joined in that order" {
    var buf: [1500]u8 = undefined;
    const b = reply(&.{ 53, 1, 5, 52, 1, 3, 67, 1, 'a', 255 }, &buf);
    b[108..112].* = .{ 67, 1, 'b', 255 };
    b[44..48].* = .{ 67, 1, 'c', 255 };
    var v: [8]u8 = undefined;
    try testing.expectEqualStrings("abc", (try (try message.Message.parse(b)).options.get(67, &v)).?);
    // Without the overload option those fields are text.
    b[244..246].* = .{ 0, 0 };
    b[243] = 0;
    b[245] = 0;
    try testing.expectEqualStrings("a", (try (try message.Message.parse(b)).options.get(67, &v)).?);
}

test "messages that are refused" {
    var buf: [1500]u8 = undefined;
    const bad = [_][]const u8{
        &.{}, // no message type
        &.{255},
        &.{ 53, 1, 0, 255 }, // no such type
        &.{ 53, 1, 9, 255 },
        &.{ 53, 2, 5, 5, 255 }, // wrong length
        &.{ 53, 1, 5, 53, 1, 5, 255 }, // twice is one value of two octets
        &.{ 53, 1, 5, 6 }, // no length
        &.{ 53, 1, 5, 6, 4, 1, 1, 1 }, // past the end
        &.{ 53, 1, 5, 52, 1, 0, 255 }, // overload 0
        &.{ 53, 1, 5, 52, 1, 4, 255 },
    };
    for (bad) |o| try testing.expectError(error.Malformed, message.Message.parse(reply(o, &buf)));
    const good = reply(&.{ 53, 1, 5 }, &buf);
    _ = try message.Message.parse(good);
    for (0..240) |n| try testing.expectError(error.Malformed, message.Message.parse(good[0..n]));
    good[2] = 17;
    try testing.expectError(error.Malformed, message.Message.parse(good));
    good[2] = 6;
    good[238] ^= 1;
    try testing.expectError(error.Malformed, message.Message.parse(good));
}

test "names: only what can go into resolv.conf, a shell variable or a log" {
    for ([_][]const u8{ "example.net", "a", "xn--bcher-kva.example", "_sip._tcp.x", "a.b.", "x\x00" }) |n| try testing.expect(text.Name.from(n) != null);
    for ([_][]const u8{ "", ".", "a..b", "-a", "a-", "a b", "a\nnameserver 192.0.2.66", "$(reboot)", "`x`", "a;b", "a'b", "a/b", "\xc3\xa9", "a\x00b", "a\t" }) |n| try testing.expect(text.Name.from(n) == null);
    var long: [256]u8 = @splat('a');
    for (0..4) |i| long[63 + i * 64] = '.';
    try testing.expect(text.valid(long[0..253]));
    try testing.expect(!text.valid(long[0..254]));
    const label: [64]u8 = @splat('a');
    try testing.expect(text.valid(label[0..63]) and !text.valid(&label));
}

test "names on the wire: pointers go back only, lengths are bounded" {
    var out: [4]text.Name = undefined;
    const bad = [_][]const u8{
        &.{ 0xc0, 0 }, // to itself
        &.{ 1, 'a', 0xc0, 0 }, // to its own start
        &.{ 1, 'a', 0xc0, 9 }, // forward
        &.{ 1, 'a', 0, 0xc0 },
        &.{ 1, 'a' }, // no end
        &.{5},
        &.{ 0x40, 0 },
        &.{ 0x80, 0 },
    };
    for (bad) |b| try testing.expectError(error.Malformed, text.readNames(b, true, &out));
    // 128 labels of one letter are 257 octets.
    var many: [258]u8 = undefined;
    for (0..128) |i| many[i * 2 ..][0..2].* = .{ 1, 'a' };
    many[256] = 0;
    try testing.expectError(error.Malformed, text.readNames(many[0..257], true, &out));
    many[254] = 0;
    try testing.expectEqual(253, (try text.readNames(many[0..255], true, &out))[0].slice().len);
    // A name that is no host name is left out, the others stay.
    const mixed = [_]u8{ 3, 'a', ' ', 'b', 0, 1, 'c', 0 };
    const got = try text.readNames(&mixed, true, &out);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("c", got[0].slice());
    try testing.expectError(error.Malformed, text.readNames(&.{ 1, 'a', 0, 0xc0, 0 }, false, &out));
}

test "a long option is written in pieces, and never past the buffer" {
    var buf: [900]u8 = undefined;
    var w: message.Writer = .init(&buf, .{ .op = 2, .xid = 1 });
    try w.put(53, &.{5});
    var long: [600]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = @truncate(i);
    try w.put(43, &long);
    try testing.expectError(error.NoSpace, w.put(44, long[0..60]));
    const m = try message.Message.parse(w.finish());
    var v: [600]u8 = undefined;
    try testing.expectEqualSlices(u8, &long, (try m.options.get(43, &v)).?);
    try testing.expectError(error.Malformed, m.options.get(43, v[0..599]));
}

test "netmasks and networks" {
    try testing.expectEqual(24, dhcp.ip4.maskLen(.of(255, 255, 255, 0)).?);
    try testing.expectEqual(0, dhcp.ip4.maskLen(.zero).?);
    try testing.expectEqual(32, dhcp.ip4.maskLen(.broadcast).?);
    try testing.expectEqual(null, dhcp.ip4.maskLen(.of(255, 0, 255, 0)));
    const net: dhcp.ip4.Net = try .parse("192.0.2.128/25");
    try testing.expect(!net.hasHost(.of(192, 0, 2, 128)) and !net.hasHost(.of(192, 0, 2, 255)) and !net.hasHost(.of(192, 0, 2, 1)) and net.hasHost(.of(192, 0, 2, 129)));
    for ([_][]const u8{ "192.0.2.1/24", "1.2.3.4", "1.2.3/8", "1.2.3.4/33", "01.2.3.4/32", "1.2.3.4/+1", "256.0.0.0/8" }) |s| try testing.expectError(error.InvalidAddress, dhcp.ip4.Net.parse(s));
}

test "options of a fixed size: neither shorter nor longer" {
    for ([_][]const u8{ &.{ 53, 1, 5, 51, 3, 0, 0, 9, 57, 1, 9, 1, 3, 255, 255, 255, 255 }, &.{ 53, 1, 5, 51, 5, 0, 0, 0, 9, 9, 57, 3, 9, 9, 9, 1, 5, 255, 255, 255, 0, 0, 255 } }) |o| {
        var buf: [1500]u8 = undefined;
        const m = try message.Message.parse(reply(o, &buf));
        try testing.expectError(error.Malformed, m.options.int32(51));
        try testing.expectError(error.Malformed, m.options.int16(57));
        try testing.expectError(error.Malformed, m.options.address(1));
    }
}

test "frames: a fragment is not a datagram" {
    const good: dhcp.frame.Udp = .{ .src_mac = @splat(2), .dst_mac = @splat(4), .src = .of(192, 0, 2, 1), .dst = .of(192, 0, 2, 2), .src_port = 67, .dst_port = 68, .payload = "" };
    // Don't fragment is allowed; more fragments, and an offset, are not.
    for ([_]struct { [2]u8, bool }{ .{ .{ 0, 0 }, true }, .{ .{ 0x40, 0 }, true }, .{ .{ 0x20, 0 }, false }, .{ .{ 0, 1 }, false } }) |t| {
        var buf: [dhcp.frame.max_frame]u8 = undefined;
        var u = good;
        u.payload = buf[dhcp.frame.headers..][0..7];
        @memcpy(buf[dhcp.frame.headers..][0..7], "payload");
        const n = dhcp.frame.wrapUdp(&buf, u).len;
        buf[20..22].* = t[0];
        buf[24..26].* = .{ 0, 0 };
        var sum: u32 = 0;
        for (0..10) |i| sum += std.mem.readInt(u16, buf[14 + 2 * i ..][0..2], .big);
        sum = (sum & 0xffff) + (sum >> 16);
        std.mem.writeInt(u16, buf[24..26], ~@as(u16, @truncate(sum + (sum >> 16))), .big);
        try testing.expectEqual(t[1], dhcp.frame.parse(buf[0..n], .verify) != null);
    }
}
