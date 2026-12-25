//! Every example of RFC 6724 section 10.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const ip = @import("vectors.zig").ip;

const select = ipv6.select;
const t = std.testing;

/// "address" and flags: d deprecated, t temporary, h home, c care-of. IPv4 in dotted form.
fn source(text: []const u8) select.Source {
    var s: select.Source = .{ .addr = undefined };
    var it = std.mem.splitScalar(u8, text, ' ');
    s.addr = any(it.next().?);
    if (s.addr.isV4Mapped()) s.prefix_len = 120;
    for (it.next() orelse "") |c| switch (c) {
        'd' => s.deprecated = true,
        't' => s.temporary = true,
        'h' => s.home = true,
        'c' => s.care_of = true,
        else => unreachable,
    };
    return s;
}

fn any(text: []const u8) ipv6.Address {
    if (std.mem.findScalar(u8, text, ':') != null) return ip(text);
    var buf: [64]u8 = undefined;
    return ip(std.fmt.bufPrint(&buf, "::ffff:{s}", .{text}) catch @panic("too long"));
}

fn sources(texts: []const []const u8, out: *[4]select.Source) []select.Source {
    for (texts, 0..) |text, i| out[i] = source(text);
    return out[0..texts.len];
}

test "RFC 6724 section 10.1: source address selection" {
    const Case = struct { dst: []const u8, from: []const []const u8, want: []const u8 };
    for ([_]Case{
        .{ .dst = "2001:db8:1::1", .from = &.{ "2001:db8:3::1", "fe80::1" }, .want = "2001:db8:3::1" },
        .{ .dst = "ff05::1", .from = &.{ "2001:db8:3::1", "fe80::1" }, .want = "2001:db8:3::1" },
        .{ .dst = "2001:db8:1::1", .from = &.{ "2001:db8:1::1 d", "2001:db8:2::1" }, .want = "2001:db8:1::1" },
        .{ .dst = "fe80::1", .from = &.{ "fe80::2 d", "2001:db8:1::1" }, .want = "fe80::2" },
        .{ .dst = "2001:db8:1::1", .from = &.{ "2001:db8:1::2", "2001:db8:3::2" }, .want = "2001:db8:1::2" },
        .{ .dst = "2001:db8:1::1", .from = &.{ "2001:db8:1::2 c", "2001:db8:3::2 h" }, .want = "2001:db8:3::2" },
        .{ .dst = "2002:c633:6401::1", .from = &.{ "2002:c633:6401::d5e3:7953:13eb:22e8 t", "2001:db8:1::2" }, .want = "2002:c633:6401::d5e3:7953:13eb:22e8" },
        .{ .dst = "2001:db8:1::d5e3:0:0:1", .from = &.{ "2001:db8:1::2", "2001:db8:1::d5e3:7953:13eb:22e8 t" }, .want = "2001:db8:1::d5e3:7953:13eb:22e8" },
        // Section 10.6, multicast: "ff00:1" there is a misprint for an address of global scope.
        .{ .dst = "ff0e::1", .from = &.{ "2001:db8:1::1", "fd11:1111:1111:1::1" }, .want = "2001:db8:1::1" },
    }) |c| {
        var list: [4]select.Source = undefined;
        const from = sources(c.from, &list);
        errdefer std.debug.print("to {s}\n", .{c.dst});
        for (0..2) |_| {
            try t.expect(from[select.source(ip(c.dst), from, .{}).?].addr.eql(ip(c.want)));
            std.mem.reverse(select.Source, from); // order must not matter
        }
    }
}

const default = select.default_policy;

fn with(comptime extra: []const struct { []const u8, u8, u8 }) []const select.Policy {
    const table = comptime blk: {
        @setEvalBranchQuota(20_000);
        var rows: []const select.Policy = &.{};
        next: for (default) |d| {
            for (extra) |e| if (d.prefix.eql(ipv6.Prefix.parse(e[0]) catch unreachable)) continue :next; // zig-lens-ignore: CATCH-UNREACHABLE comptime literal
            rows = rows ++ .{d};
        }
        for (extra) |e| rows = rows ++ .{select.Policy{
            .prefix = ipv6.Prefix.parse(e[0]) catch unreachable, // zig-lens-ignore: CATCH-UNREACHABLE comptime literal
            .precedence = e[1],
            .label = e[2],
        }};
        break :blk rows;
    };
    return table;
}

test "RFC 6724 sections 10.2 to 10.7: destination address selection" {
    const Case = struct { policy: []const select.Policy = &default, from: []const []const u8, to: [2][]const u8, src: [2][]const u8 };
    const prefer_v4 = comptime with(&.{.{ "::ffff:0:0/96", 100, 4 }});
    const link_local_last = comptime with(&.{.{ "fe80::/10", 33, 1 }});
    const two_sites = comptime with(&.{ .{ "2001:db8:1aaa::/48", 43, 6 }, .{ "2001:db8:1bbb::/48", 43, 6 } });
    const ula = comptime with(&.{.{ "fd11:1111:1111::/48", 45, 14 }});
    const sixtofour = comptime with(&.{.{ "2002:c633:6401::/48", 45, 14 }});
    // `to` is in the order of the result, `src` the source of each.
    for ([_]Case{
        // 10.2
        .{ .from = &.{ "2001:db8:1::2", "fe80::1", "169.254.13.78" }, .to = .{ "2001:db8:1::1", "198.51.100.121" }, .src = .{ "2001:db8:1::2", "169.254.13.78" } },
        .{ .from = &.{ "fe80::1", "198.51.100.117" }, .to = .{ "198.51.100.121", "2001:db8:1::1" }, .src = .{ "198.51.100.117", "fe80::1" } },
        .{ .from = &.{ "2001:db8:1::2", "fe80::1", "10.1.2.4" }, .to = .{ "2001:db8:1::1", "10.1.2.3" }, .src = .{ "2001:db8:1::2", "10.1.2.4" } },
        .{ .from = &.{ "2001:db8:1::2", "fe80::2" }, .to = .{ "fe80::1", "2001:db8:1::1" }, .src = .{ "fe80::2", "2001:db8:1::2" } },
        .{ .from = &.{ "2001:db8:1::2 c", "2001:db8:3::1 h", "fe80::2 c" }, .to = .{ "2001:db8:1::1", "fe80::1" }, .src = .{ "2001:db8:3::1", "fe80::2" } },
        .{ .from = &.{ "2001:db8:1::2", "fe80::2 d" }, .to = .{ "2001:db8:1::1", "fe80::1" }, .src = .{ "2001:db8:1::2", "fe80::2" } },
        .{ .from = &.{ "2001:db8:1::2", "2001:db8:3f44::2", "fe80::2" }, .to = .{ "2001:db8:1::1", "2001:db8:3ffe::1" }, .src = .{ "2001:db8:1::2", "2001:db8:3f44::2" } },
        .{ .from = &.{ "2002:c633:6401::2", "fe80::2" }, .to = .{ "2002:c633:6401::1", "2001:db8:1::1" }, .src = .{ "2002:c633:6401::2", "2002:c633:6401::2" } },
        .{ .from = &.{ "2002:c633:6401::2", "2001:db8:1::2", "fe80::2" }, .to = .{ "2001:db8:1::1", "2002:c633:6401::1" }, .src = .{ "2001:db8:1::2", "2002:c633:6401::2" } },
        // 10.3
        .{ .policy = prefer_v4, .from = &.{ "2001:db8::2", "fe80::1", "169.254.13.78" }, .to = .{ "2001:db8::1", "198.51.100.121" }, .src = .{ "2001:db8::2", "169.254.13.78" } },
        .{ .policy = prefer_v4, .from = &.{ "fe80::1", "198.51.100.117" }, .to = .{ "198.51.100.121", "2001:db8::1" }, .src = .{ "198.51.100.117", "fe80::1" } },
        .{ .policy = prefer_v4, .from = &.{ "2001:db8::2", "fe80::1", "10.1.2.4" }, .to = .{ "10.1.2.3", "2001:db8::1" }, .src = .{ "10.1.2.4", "2001:db8::2" } },
        // 10.4
        .{ .policy = link_local_last, .from = &.{ "2001:db8::2", "fe80::2" }, .to = .{ "2001:db8::1", "fe80::1" }, .src = .{ "2001:db8::2", "fe80::2" } },
        .{ .policy = link_local_last, .from = &.{ "2001:db8::2 d", "fe80::2" }, .to = .{ "fe80::1", "2001:db8::1" }, .src = .{ "fe80::2", "2001:db8::2" } },
        // 10.5
        .{ .from = &.{ "2001:db8:1aaa::a", "2001:db8:70aa::a", "fe80::a" }, .to = .{ "2001:db8:70bb::b", "2001:db8:1bbb::b" }, .src = .{ "2001:db8:70aa::a", "2001:db8:1aaa::a" } },
        .{ .from = &.{ "2001:db8:1aaa::a", "2001:db8:70aa::a", "fe80::a" }, .to = .{ "2001:db8:1ccc::c", "2001:db8:6ccc::c" }, .src = .{ "2001:db8:1aaa::a", "2001:db8:70aa::a" } },
        .{ .policy = two_sites, .from = &.{ "2001:db8:1aaa::a", "2001:db8:70aa::a", "fe80::a" }, .to = .{ "2001:db8:1bbb::b", "2001:db8:70bb::b" }, .src = .{ "2001:db8:1aaa::a", "2001:db8:70aa::a" } },
        .{ .policy = two_sites, .from = &.{ "2001:db8:1aaa::a", "2001:db8:70aa::a", "fe80::a" }, .to = .{ "2001:db8:6ccc::c", "2001:db8:1ccc::c" }, .src = .{ "2001:db8:70aa::a", "2001:db8:70aa::a" } },
        // 10.6
        .{ .from = &.{ "2001:db8:1::1", "fd11:1111:1111:1::1" }, .to = .{ "2001:db8:2::2", "fd22:2222:2222:2::2" }, .src = .{ "2001:db8:1::1", "fd11:1111:1111:1::1" } },
        .{ .policy = ula, .from = &.{ "2001:db8:1::1", "fd11:1111:1111:1::1" }, .to = .{ "2001:db8:2::2", "fd22:2222:2222:2::2" }, .src = .{ "2001:db8:1::1", "fd11:1111:1111:1::1" } },
        .{ .policy = ula, .from = &.{ "2001:db8:1::1", "fd11:1111:1111:1::1" }, .to = .{ "fd11:1111:1111:2::2", "2001:db8:2::2" }, .src = .{ "fd11:1111:1111:1::1", "2001:db8:1::1" } },
        // 10.7
        .{ .from = &.{ "2002:c633:6401::2", "10.1.2.3" }, .to = .{ "203.0.113.1", "2001:db8:1::1" }, .src = .{ "10.1.2.3", "2002:c633:6401::2" } },
        .{ .policy = sixtofour, .from = &.{ "2002:c633:6401:1::1", "10.1.2.3" }, .to = .{ "2002:c633:6401:2::2", "203.0.113.1" }, .src = .{ "2002:c633:6401:1::1", "10.1.2.3" } },
    }, 0..) |c, n| {
        errdefer std.debug.print("example {d}: {s} before {s}\n", .{ n, c.to[0], c.to[1] });
        var list: [4]select.Source = undefined;
        const from = sources(c.from, &list);
        for ([2][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
            var dsts: [2]select.Destination = undefined;
            for (order, &dsts) |i, *d| {
                const addr = any(c.to[i]);
                // Source selection is per family (section 5): IPv4 has its own.
                var family: [4]select.Source = undefined;
                var len: usize = 0;
                for (from) |s| if (s.addr.isV4Mapped() == addr.isV4Mapped()) {
                    family[len] = s;
                    len += 1;
                };
                const src = family[select.source(addr, family[0..len], .{ .policy = c.policy }).?];
                try t.expect(src.addr.eql(any(c.src[i])));
                d.* = .{ .addr = addr, .source = src };
            }
            select.sortDestinations(&dsts, c.policy);
            for (dsts, c.to) |d, want| try t.expect(d.addr.eql(any(want)));
        }
    }
}

test "rules the examples leave out: 1, 5, 5.5, 7 reversed, 7 for tunnels, 10" {
    const a: select.Source = .{ .addr = ip("2001:db8:1::1") };
    const b: select.Source = .{ .addr = ip("2001:db8:2::1") };
    const dst = ip("2001:db8:2::9"); // b matches longer
    try t.expectEqual(1, select.source(dst, &.{ a, b }, .{}));
    var far = b;
    far.outgoing = false;
    try t.expectEqual(0, select.source(dst, &.{ a, far }, .{}));
    var near = a;
    near.from_next_hop = true;
    try t.expectEqual(0, select.source(dst, &.{ near, b }, .{}));
    var temp = a;
    temp.temporary = true;
    try t.expectEqual(0, select.source(dst, &.{ temp, b }, .{}));
    try t.expectEqual(1, select.source(dst, &.{ temp, b }, .{ .prefer_public = true }));
    // Section 2.2: CommonPrefixLen(fe80::1, fe80::2) is 64, so within a prefix nothing is longer.
    const close: select.Source = .{ .addr = ip("2001:db8:2::8") };
    try t.expectEqual(0, select.source(dst, &.{ b, close }, .{}));
    try t.expectEqual(0, select.source(dst, &.{ close, b }, .{}));
    try t.expectEqual(null, select.source(dst, &.{.{ .addr = .all_nodes }}, .{}));
    try t.expectEqual(null, select.source(dst, &.{.{ .addr = .unspecified }}, .{}));

    var list = [_]select.Destination{
        .{ .addr = ip("2001:db8:5::1"), .source = null },
        .{ .addr = ip("2001:db8:2::2"), .source = b, .encapsulated = true },
        .{ .addr = ip("2001:db8:8000::1"), .source = b },
        .{ .addr = ip("2001:db8:8001::1"), .source = b },
    };
    select.sortDestinations(&list, &default);
    try t.expect(list[0].addr.eql(ip("2001:db8:8000::1"))); // equal to the next: order kept
    try t.expect(list[1].addr.eql(ip("2001:db8:8001::1")));
    try t.expect(list[2].encapsulated);
    try t.expectEqual(null, list[3].source);
}
