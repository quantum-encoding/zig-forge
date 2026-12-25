//! Every validity check of RFC 4861 on its own: scapy's valid message, one thing wrong.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");

const nd = ipv6.nd;
const ip = vectors.ip;
const t = std.testing;

const Broken = struct {
    what: []const u8,
    ip: *const fn (*ipv6.packet.Header) void = struct {
        fn f(_: *ipv6.packet.Header) void {}
    }.f,
    /// Octet of the ICMPv6 message, and its new value.
    set: ?struct { usize, u8 } = null,
    cut: ?usize = null,
    fragmented: bool = false,
};

fn src(comptime text: []const u8) *const fn (*ipv6.packet.Header) void {
    return struct {
        fn f(h: *ipv6.packet.Header) void {
            h.src = ip(text);
        }
    }.f;
}

fn dst(comptime text: []const u8) *const fn (*ipv6.packet.Header) void {
    return struct {
        fn f(h: *ipv6.packet.Header) void {
            h.dst = ip(text);
        }
    }.f;
}

fn hops(h: *ipv6.packet.Header) void {
    h.hop_limit = 254;
}

fn expectEach(name: []const u8, kind: std.meta.Tag(nd.Message), broken: []const Broken) !void {
    var buf: [2048]u8 = undefined;
    const frame = @constCast(vectors.message(name, &buf));
    const header = (try ipv6.packet.Packet.parse(frame[14..])).header;
    const message = frame[54..];
    try t.expectEqual(kind, std.meta.activeTag(nd.parse(header, false, message).?));
    const always = [_]Broken{
        .{ .what = "hop limit 254", .ip = hops },
        .{ .what = "code 1", .set = .{ 1, 1 } },
        .{ .what = "a Fragment header", .fragmented = true },
        .{ .what = "nothing but a type", .cut = 1 },
    };
    for ([_][]const Broken{ &always, broken }) |list| for (list) |b| {
        errdefer std.debug.print("{s} with {s}\n", .{ name, b.what });
        var h = header;
        b.ip(&h);
        var copy: [2048]u8 = undefined;
        const m = copy[0..message.len];
        @memcpy(m, message);
        if (b.set) |s| m[s[0]] = s[1];
        try t.expectEqual(null, nd.parse(h, b.fragmented, m[0 .. b.cut orelse m.len]));
    };
}

test "validity: solicitations (section 7.1.1)" {
    // Target at 8, Source Link-Layer Address option at 24.
    try expectEach("ns-resolving-tentative", .solicitation, &.{
        .{ .what = "23 octets", .cut = 23 },
        .{ .what = "a multicast target", .set = .{ 8, 0xff } },
        .{ .what = "an option of length 0", .set = .{ 25, 0 } },
        .{ .what = "an option past the end", .set = .{ 25, 2 } },
        .{ .what = "half an option", .cut = 25 },
        .{ .what = "a group link-layer address", .set = .{ 26, 0x03 } },
        .{ .what = "the unspecified source and an option", .ip = src("::") },
    });
    try expectEach("ns-dad-collision", .solicitation, &.{
        .{ .what = "a group that is not solicited-node", .ip = dst("ff02::1") },
    });
    // A two-unit link-layer address option inside the message: wrong for Ethernet.
    var buf: [2048]u8 = undefined;
    const frame = vectors.message("ns-resolving-tentative", &buf);
    var long: [40]u8 = @splat(0);
    @memcpy(long[0..32], frame[54..86]);
    long[25] = 2;
    try t.expectEqual(null, nd.parse((try ipv6.packet.Packet.parse(frame[14..])).header, false, &long));
    long[24] = 200; // an unknown option of that length is skipped
    try t.expect(nd.parse((try ipv6.packet.Packet.parse(frame[14..])).header, false, &long) != null);
}

test "validity: advertisements (section 7.1.2)" {
    try expectEach("na-R1-S1-O1-same", .advertisement, &.{
        .{ .what = "23 octets", .cut = 23 },
        .{ .what = "a multicast target", .set = .{ 8, 0xff } },
        .{ .what = "Solicited and a multicast destination", .ip = dst("ff02::1") },
        .{ .what = "an option of length 0", .set = .{ 25, 0 } },
    });
}

test "validity: router advertisements (section 6.1.2)" {
    try expectEach("ra-full", .router_advertisement, &.{
        .{ .what = "15 octets", .cut = 15 },
        .{ .what = "a global source", .ip = src("2001:db8::1") },
        .{ .what = "the unspecified source", .ip = src("::") },
        .{ .what = "an option of length 0", .set = .{ 17, 0 } },
        .{ .what = "a later option of length 0", .set = .{ 25, 0 } },
    });
}

test "validity: redirects (section 8.1)" {
    // Target at 8, destination at 24, options at 40.
    try expectEach("redirect-router", .redirect, &.{
        .{ .what = "39 octets", .cut = 39 },
        .{ .what = "a global source", .ip = src("2001:db8::fe") },
        .{ .what = "a multicast destination", .set = .{ 24, 0xff } },
        .{ .what = "a target neither link-local nor the destination", .set = .{ 8, 0x20 } },
        .{ .what = "an option of length 0", .set = .{ 41, 0 } },
    });
}
