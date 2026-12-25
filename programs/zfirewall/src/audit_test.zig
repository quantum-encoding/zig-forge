//! What a filter must keep doing while others misbehave: fixed tables that a flood goes through,
//! rule files that cost too much, addresses no packet on a link can have.

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");
const firewall = @import("firewall.zig");
const lang = @import("lang.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const s = std.time.ns_per_s;

var mem: firewall.Memory(.{ .connections = 64, .fragments = 8, .sources = 16 }) = undefined;

fn start(rules: []const u8) !firewall.Firewall {
    var fw = firewall.Firewall.init(mem.storage(), .{ .hash_key = @splat(3) });
    var report: lang.Report = .{};
    try fw.load(rules, &report, .recheck, 0);
    return fw;
}

/// Judge, and insist that `explain` said the same just before.
fn judge(fw: *firewall.Firewall, data: []const u8, d: t.Direction, now: u64) !t.Reason {
    const meta: firewall.Meta = .{ .direction = d, .iface = t.Iface.init("eth0").?, .now = now, .verify_checksum = false };
    var tr: firewall.Trace = undefined;
    const dry = fw.explain(data, meta, &tr);
    try expectEqual(dry, fw.filter(data, meta));
    return dry.reason;
}

const here: [4]u8 = .{ 10, 0, 0, 1 };
const there: [4]u8 = .{ 192, 0, 2, 1 };

/// Sixteen payload octets of a UDP datagram to port 53 over IPv4, whole or in part.
fn udp4(buf: *[44]u8, src: [4]u8, dst: [4]u8, id: u16, field: u16) []const u8 {
    @memset(buf, 0);
    buf[0] = 0x45;
    buf[3] = 44;
    std.mem.writeInt(u16, buf[4..6], id, .big);
    std.mem.writeInt(u16, buf[6..8], field, .big);
    buf[8] = 64;
    buf[9] = 17;
    buf[12..16].* = src;
    buf[16..20].* = dst;
    std.mem.writeInt(u16, buf[10..12], ~packet.sum(buf[0..20], 0), .big);
    if (field & 0x1FFF == 0) buf[20..28].* = .{ 0x13, 0x88, 0, 53, 0, 24, 0, 1 };
    return buf;
}

fn v6(buf: *[128]u8, src: [16]u8, dst: [16]u8, next: u8, body: []const u8) []const u8 {
    buf[0..8].* = .{ 0x60, 0, 0, 0, 0, @intCast(body.len), next, 255 };
    buf[8..24].* = src;
    buf[24..40].* = dst;
    @memcpy(buf[40..][0..body.len], body);
    return buf[0 .. 40 + body.len];
}

fn ip6(comptime text: []const u8) [16]u8 {
    return (lang.parseAddr(text) orelse @panic("not an address")).bytes;
}

const more = 0x2000;

test "fragments: a full table gives up its oldest inbound datagram" {
    var fw = try start("accept in udp to port 53");
    var buf: [44]u8 = undefined;
    // Two of the host's own, then six slots of others' unfinished ones.
    for ([_]t.Reason{ .default_policy, .connection }, 0..) |r, i| {
        try expectEqual(r, try judge(&fw, udp4(&buf, here, there, @intCast(i), more), .out, i));
    }
    for (0..200) |i| {
        const r = try judge(&fw, udp4(&buf, there, here, @intCast(i + 100), more), .in, 10 + i);
        try expect(r == .rule or r == .connection);
    }
    // The newest goes on, the oldest is forgotten, and the host's own are untouched.
    try expectEqual(.fragment_of_accepted, try judge(&fw, udp4(&buf, there, here, 299, 3), .in, 300));
    try expectEqual(.fragment_without_first, try judge(&fw, udp4(&buf, there, here, 100, 3), .in, 300));
    for (0..2) |i| try expectEqual(.fragment_of_accepted, try judge(&fw, udp4(&buf, here, there, @intCast(i), 3), .out, 300));
}

test "fragments: the host's own take the place of inbound ones, never the other way round" {
    var fw = try start("accept in udp to port 53");
    var buf: [44]u8 = undefined;
    for (0..6) |i| _ = try judge(&fw, udp4(&buf, there, here, @intCast(i + 100), more), .in, i);
    for (0..8) |i| {
        const r = try judge(&fw, udp4(&buf, here, there, @intCast(i), more), .out, 10 + i);
        try expect(r == .connection or r == .default_policy);
    }
    for (fw.fragments.slots) |slot| try expect(slot.used and slot.direction == .out);
    try expectEqual(.fragment_table_full, try judge(&fw, udp4(&buf, there, here, 200, more), .in, 20));
    // Only its own kind is left to give way.
    _ = try judge(&fw, udp4(&buf, here, there, 50, more), .out, 21);
    try expectEqual(.fragment_without_first, try judge(&fw, udp4(&buf, here, there, 0, 3), .out, 22));
    try expectEqual(.fragment_of_accepted, try judge(&fw, udp4(&buf, here, there, 1, 3), .out, 22));
}

test "rules: a table left unfinished by an error cannot be switched to" {
    var fw = try start("accept in udp to port 53");
    var report: lang.Report = .{};
    try testing.expectError(error.Invalid, lang.compile("default in accept\ndrop in udp to prt 53", fw.standby(), &report));
    try testing.expectError(error.Invalid, fw.commit(.recheck, 0));
    var buf: [44]u8 = undefined;
    try expectEqual(.rule, try judge(&fw, udp4(&buf, there, here, 1, 0), .in, 0));
    // Nor can one that was never written.
    fw = firewall.Firewall.init(mem.storage(), .{ .hash_key = @splat(3) });
    try testing.expectError(error.Invalid, fw.commit(.recheck, 0));
    try expectEqual(.not_configured, try judge(&fw, udp4(&buf, there, here, 1, 0), .in, 0));
}

test "addresses that cannot be on a link are refused before any rule" {
    var fw = try start("accept in\naccept out");
    var buf: [44]u8 = undefined;
    const Case = struct { [4]u8, [4]u8, bool };
    for ([_]Case{
        .{ there, here, true },
        .{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, true }, // DHCP
        .{ there, .{ 224, 0, 0, 251 }, true },
        .{ .{ 127, 0, 0, 1 }, here, false },
        .{ there, .{ 127, 0, 0, 1 }, false },
        .{ .{ 127, 255, 0, 9 }, here, false },
        .{ .{ 224, 0, 0, 1 }, here, false },
        .{ .{ 239, 1, 1, 1 }, here, false },
        .{ .{ 255, 255, 255, 255 }, here, false },
        .{ there, .{ 0, 0, 0, 0 }, false },
    }, 0..) |c, i| {
        for ([_]t.Direction{ .in, .out }) |d| {
            const r = try judge(&fw, udp4(&buf, c[0], c[1], 1, 0), d, i * 1000 * s);
            try expectEqual(!c[2], r == .bad_address);
        }
    }
    var b6: [128]u8 = undefined;
    const datagram = [_]u8{ 0x13, 0x88, 0, 53, 0, 8, 0, 1 };
    const a = ip6("2001:db8::1");
    const Case6 = struct { [16]u8, [16]u8, bool };
    for ([_]Case6{
        .{ a, ip6("2001:db8::2"), true },
        .{ ip6("::"), ip6("ff02::1"), true },
        .{ ip6("::1"), a, false },
        .{ a, ip6("::1"), false },
        .{ a, ip6("::"), false },
        .{ ip6("ff02::1"), a, false },
        .{ ip6("::ffff:10.0.0.1"), a, false },
        .{ a, ip6("::ffff:10.0.0.1"), false },
        .{ a, ip6("ff01::1"), false },
        .{ a, ip6("ff00::1"), false },
    }, 0..) |c, i| {
        const r = try judge(&fw, v6(&b6, c[0], c[1], 17, &datagram), .in, i * 1000 * s);
        try expectEqual(!c[2], r == .bad_address);
    }
}

test "neighbour discovery never comes in fragments (RFC 6980)" {
    var fw = try start("accept in icmpv6");
    var buf: [128]u8 = undefined;
    const src, const dst = .{ ip6("fe80::1"), ip6("fe80::2") };
    const ns = [_]u8{ 135, 0, 0, 0, 0, 0, 0, 0 } ++ ip6("fe80::2");
    const mld = [_]u8{ 130, 0, 0, 0, 0, 0, 0, 0 } ++ ip6("ff02::5");
    try expectEqual(.rule, try judge(&fw, v6(&buf, src, dst, 58, &ns), .in, 0));
    for ([_]u8{ 0, 1 }) |m| { // an atomic fragment, and a real one
        const fh = [_]u8{ 58, 0, 0, m, 0, 0, 0, 9 };
        try expectEqual(.icmp_unexpected, try judge(&fw, v6(&buf, src, dst, 44, &(fh ++ ns)), .in, 0));
    }
    try expectEqual(.rule, try judge(&fw, v6(&buf, src, dst, 44, &([_]u8{ 58, 0, 0, 0, 0, 0, 0, 9 } ++ mld)), .in, 0));
}

test "an ICMP error must quote a query with its one code" {
    var fw = try start("default in drop\ndefault out accept");
    var buf: [128]u8 = undefined;
    const host, const far, const router = .{ ip6("2001:db8::1"), ip6("2001:db8:1::1"), ip6("2001:db8:2::1") };
    const query = [_]u8{ 128, 0, 0, 0, 0x12, 0x34, 0, 1 };
    try expectEqual(.default_policy, try judge(&fw, v6(&buf, host, far, 58, &query), .out, 0));
    for ([_]t.Reason{ .related_error, .icmp_error_unmatched }, 0..) |want, code| {
        var body: [56]u8 = undefined;
        body[0..8].* = .{ 1, 4, 0, 0, 0, 0, 0, 0 };
        var inner: [128]u8 = undefined;
        @memcpy(body[8..], v6(&inner, host, far, 58, &query));
        body[8 + 40 + 1] = @intCast(code);
        try expectEqual(want, try judge(&fw, v6(&buf, router, host, 58, &body), .in, 1));
    }
}

/// `body` behind an IPv4 header with a right checksum. `opts` is a multiple of four octets.
fn v4(buf: *[256]u8, src: [4]u8, dst: [4]u8, proto: u8, field: u16, opts: []const u8, body: []const u8) []const u8 {
    const h = 20 + opts.len;
    buf[0..10].* = .{ @intCast(0x40 | h / 4), 0, 0, @intCast(h + body.len), 0, 7, 0, 0, 64, proto };
    std.mem.writeInt(u16, buf[6..8], field, .big);
    buf[10..12].* = .{ 0, 0 };
    buf[12..16].* = src;
    buf[16..20].* = dst;
    @memcpy(buf[20..h], opts);
    @memcpy(buf[h..][0..body.len], body);
    std.mem.writeInt(u16, buf[10..12], ~packet.sum(buf[0..h], 0), .big);
    return buf[0 .. h + body.len];
}

fn verdictOn(data: []const u8) ?t.Reason {
    return switch (packet.parse(data, .{ .verify_checksum = false })) {
        .ok => null,
        .bad => |r| r,
    };
}

const dns = [_]u8{ 0x13, 0x88, 0, 53, 0, 8, 0, 1 };

test "IPv4: options and fragment sizes (RFC 791 section 3.1)" {
    var buf: [256]u8 = undefined;
    const no: []const u8 = &.{};
    try expectEqual(null, verdictOn(v4(&buf, there, here, 17, 0, &.{ 7, 4, 4, 0 }, &dns)));
    try expectEqual(.bad_ip_option, verdictOn(v4(&buf, there, here, 17, 0, &.{ 7, 5, 4, 0 }, &dns)));
    try expectEqual(.bad_ip_option, verdictOn(v4(&buf, there, here, 17, 0, &.{ 7, 1, 4, 0 }, &dns)));
    const zeros: [64]u8 = @splat(0);
    try expectEqual(null, verdictOn(v4(&buf, there, here, 17, more | 2, no, zeros[0..16])));
    try expectEqual(.fragment_bad, verdictOn(v4(&buf, there, here, 17, more | 2, no, zeros[0..12])));
    try expectEqual(.fragment_bad, verdictOn(v4(&buf, there, here, 17, more | 2, no, no)));
    // 20 + 65504 + 11 is the largest datagram there is.
    try expectEqual(null, verdictOn(v4(&buf, there, here, 17, 65504 / 8, no, zeros[0..11])));
    try expectEqual(.fragment_bad, verdictOn(v4(&buf, there, here, 17, 65504 / 8, no, zeros[0..12])));
    try expectEqual(.bad_l4_header, verdictOn(v4(&buf, there, here, 58, 0, no, &.{ 128, 0, 0, 0, 0, 1, 0, 1 })));
}

test "IPv6: how extension headers may follow each other (RFC 8200 section 4, RFC 4302 section 2.2)" {
    var buf: [128]u8 = undefined;
    const a, const b = .{ ip6("2001:db8::1"), ip6("2001:db8::2") };
    const options = [_]u8{ 60, 0, 1, 4, 0, 0, 0, 0 };
    const last = [_]u8{17} ++ options[1..].*;
    const atomic = [_]u8{ 17, 0, 0, 0, 0, 0, 0, 1 };
    try expectEqual(null, verdictOn(v6(&buf, a, b, 60, &(options ++ options ++ options ++ options ++ options ++ options ++ options ++ last ++ dns))));
    try expectEqual(.bad_extension_header, verdictOn(v6(&buf, a, b, 60, &(options ++ options ++ options ++ options ++ options ++ options ++ options ++ options ++ last ++ dns))));
    try expectEqual(null, verdictOn(v6(&buf, a, b, 44, &(atomic ++ dns))));
    try expectEqual(.bad_extension_header, verdictOn(v6(&buf, a, b, 44, &([_]u8{44} ++ atomic[1..].* ++ atomic ++ dns))));
    const auth = [_]u8{ 17, 2, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 9, 9, 9, 9 };
    try expectEqual(null, verdictOn(v6(&buf, a, b, 51, &(auth ++ dns))));
    try expectEqual(.bad_extension_header, verdictOn(v6(&buf, a, b, 51, &([_]u8{ 17, 3 } ++ auth[2..].* ++ [_]u8{ 0, 0, 0, 0 } ++ dns))));
    try expectEqual(.bad_l4_header, verdictOn(v6(&buf, a, b, 1, &.{ 8, 0, 0, 0, 0, 1, 0, 1 })));
}

test "a window scale above 14 means 14 (RFC 7323 section 2.3)" {
    var buf: [256]u8 = undefined;
    for ([_][2]u8{ .{ 0, 0 }, .{ 14, 14 }, .{ 15, 14 }, .{ 255, 14 } }) |x| {
        const syn = [_]u8{ 0x13, 0x88, 0, 80, 0, 0, 0, 1, 0, 0, 0, 0, 0x60, 2, 4, 0, 0, 0, 0, 0, 1, 3, 3, x[0] };
        const p = packet.parse(v4(&buf, there, here, 6, 0, &.{}, &syn), .{ .verify_checksum = false }).ok;
        try expectEqual(x[1], p.l4.tcp.scale.?);
    }
}

test "what an ICMP error quotes must begin the quoted packet" {
    var b4: [256]u8 = undefined;
    try expectEqual(53, packet.parseQuoted(.v4, v4(&b4, here, there, 17, more, &.{}, &dns)).?.dport);
    try expectEqual(null, packet.parseQuoted(.v4, v4(&b4, here, there, 17, more | 1, &.{}, &dns)));
    var b6: [128]u8 = undefined;
    const a, const b = .{ ip6("2001:db8::1"), ip6("2001:db8::2") };
    for ([_]u8{ 0, 8 }) |offset| {
        const q = packet.parseQuoted(.v6, v6(&b6, a, b, 44, &([_]u8{ 17, 0, 0, offset | 1, 0, 0, 0, 1 } ++ dns)));
        try expectEqual(offset == 0, q != null);
    }
}

test "queries and neighbour discovery have code 0, and discovery comes from this link (RFC 4861)" {
    var fw = try start("accept in icmpv6");
    var buf: [128]u8 = undefined;
    const a, const b = .{ ip6("2001:db8::1"), ip6("2001:db8::2") };
    for ([_]u8{ 128, 133, 134, 135, 136, 137 }) |kind| for ([_]u8{ 0, 1 }) |code| {
        const data = v6(&buf, a, b, 58, &([_]u8{ kind, code, 0, 0, 0, 1, 0, 0 } ++ ip6("2001:db8::2")));
        try expectEqual(if (code == 0) t.Reason.rule else .icmp_unexpected, try judge(&fw, data, .in, 0));
        fw.connections.clear();
        buf[7] = 254;
        try expectEqual(if (code == 0 and kind == 128) t.Reason.rule else .icmp_unexpected, try judge(&fw, data, .in, 0));
        fw.connections.clear();
    };
}

fn segment(sport: u16, seq: u32, ack: u32, flags: u8) [24]u8 {
    var b: [24]u8 = @splat(0);
    std.mem.writeInt(u16, b[0..2], sport, .big);
    b[3] = 80;
    std.mem.writeInt(u32, b[4..8], seq, .big);
    std.mem.writeInt(u32, b[8..12], ack, .big);
    b[12..16].* = .{ 0x50, flags, 0x10, 0 };
    return b;
}

test "TCP fragments: no SYN or RST among them, and the end belongs to the connection that began them" {
    var fw = try start("accept in tcp to port 80");
    var buf: [256]u8 = undefined;
    const S, const A, const R = .{ 2, 16, 4 };
    try expectEqual(.fragment_bad, try judge(&fw, v4(&buf, there, here, 6, more, &.{}, &segment(5000, 1, 0, S)), .in, 0));
    try expectEqual(.rule, try judge(&fw, v4(&buf, there, here, 6, 0, &.{}, segment(5000, 1, 0, S)[0..20]), .in, 0));
    var answer = segment(80, 9, 2, S | A);
    std.mem.writeInt(u16, answer[2..4], 5000, .big);
    try expectEqual(.connection, try judge(&fw, v4(&buf, here, there, 6, 0, &.{}, answer[0..20]), .out, 0));
    try expectEqual(.connection, try judge(&fw, v4(&buf, there, here, 6, 0, &.{}, segment(5000, 2, 10, A)[0..20]), .in, 0));
    try expectEqual(.fragment_bad, try judge(&fw, v4(&buf, there, here, 6, more, &.{}, &segment(5000, 2, 10, R)), .in, 0));

    // A segment begins, its connection is reset, and another takes the same slot before it ends.
    try expectEqual(.connection, try judge(&fw, v4(&buf, there, here, 6, more, &.{}, &segment(5000, 2, 10, A)), .in, 0));
    try expectEqual(.connection, try judge(&fw, v4(&buf, there, here, 6, 0, &.{}, segment(5000, 6, 0, R)[0..20]), .in, 0));
    try expectEqual(.rule, try judge(&fw, v4(&buf, there, here, 6, 0, &.{}, segment(5000, 0xF000_0000, 0, S)[0..20]), .in, 0));
    try expectEqual(1, fw.connections.len());
    var before: [2]@import("tcp.zig").Connection = undefined;
    for (fw.connections.entries) |*e| if (e.used) {
        before[0] = e.tcp;
    };
    try expectEqual(.fragment_of_accepted, try judge(&fw, v4(&buf, there, here, 6, 3, &.{}, &dns), .in, 0));
    for (fw.connections.entries) |*e| if (e.used) {
        before[1] = e.tcp;
    };
    try testing.expectEqualDeep(before[0], before[1]);
}

test "fragments: one end, nothing past it, and one identity (RFC 791, RFC 8200 section 4.5)" {
    var fw = try start("accept in udp to port 53");
    var buf: [256]u8 = undefined;
    const Piece = struct { offset: u16, len: u16, more: bool, proto: u8 = 17, d: t.Direction = .in, want: t.Reason = .fragment_of_accepted };
    for ([_][]const Piece{
        &.{ .{ .offset = 48, .len = 8, .more = false }, .{ .offset = 64, .len = 8, .more = false, .want = .fragment_overlap } },
        &.{ .{ .offset = 48, .len = 8, .more = true }, .{ .offset = 32, .len = 8, .more = false, .want = .fragment_overlap } },
        &.{ .{ .offset = 48, .len = 8, .more = false }, .{ .offset = 64, .len = 8, .more = true, .want = .fragment_overlap } },
        &.{.{ .offset = 48, .len = 8, .more = true, .proto = 1, .want = .fragment_without_first }},
        &.{.{ .offset = 48, .len = 8, .more = true, .d = .out, .want = .fragment_without_first }},
    }) |pieces| {
        fw.fragments.clear();
        fw.connections.clear();
        try expectEqual(.rule, try judge(&fw, v4(&buf, there, here, 17, more, &.{}, &(dns ++ dns)), .in, 0));
        for (pieces) |p| {
            const body: [64]u8 = @splat(0);
            const field = p.offset / 8 | if (p.more) @as(u16, more) else 0;
            try expectEqual(p.want, try judge(&fw, v4(&buf, there, here, p.proto, field, &.{}, body[0..p.len]), p.d, 0));
        }
    }
}

test "an ICMP error comes from beyond, never from the side that sent the quoted packet" {
    var fw = try start("default out accept");
    var buf: [256]u8 = undefined;
    var inner: [256]u8 = undefined;
    try expectEqual(.default_policy, try judge(&fw, v4(&buf, here, there, 17, 0, &.{}, &dns), .out, 0));
    const quote = v4(&inner, here, there, 17, 0, &.{}, &dns);
    const body = [_]u8{ 3, 3, 0, 0, 0, 0, 0, 0 } ++ quote[0..28].*;
    const router: [4]u8 = .{ 198, 51, 100, 1 };
    try expectEqual(.wrong_direction, try judge(&fw, v4(&buf, router, here, 1, 0, &.{}, &body), .out, 1));
    try expectEqual(.related_error, try judge(&fw, v4(&buf, router, here, 1, 0, &.{}, &body), .in, 1));
    // Rules that refuse the connection refuse what is said about it, and forget it.
    var report: lang.Report = .{};
    try fw.load("default out drop", &report, .recheck, 2);
    try expectEqual(.default_policy, try judge(&fw, v4(&buf, router, here, 1, 0, &.{}, &body), .in, 3));
    try expectEqual(0, fw.connections.len());
}

test "a clock that steps back refills no bucket" {
    const l: @import("limit.zig").Limit = .{ .count = 1, .period = s, .burst = 1, .per_source = false };
    const b: @import("limit.zig").Bucket = .{ .level = 0, .updated = 100 * s };
    try expectEqual(null, b.take(l, 99 * s));
    try expect(b.take(l, 101 * s) != null);
}

test "connections of two protocols are never the same" {
    const Key = @import("conntrack.zig").Key;
    const tcp, _ = Key.of(6, .v4(here), 1000, .v4(there), 53);
    const udp, _ = Key.of(17, .v4(there), 53, .v4(here), 1000);
    const back, _ = Key.of(6, .v4(there), 53, .v4(here), 1000);
    try expect(!tcp.eql(udp));
    try expect(tcp.eql(back));
}

var tab: @import("table.zig").Table = undefined;

test "rules: looking for unreachable ones costs a bounded amount of work" {
    // Two sets of 512 prefixes; the last of the second is the only one the first lacks. Ports
    // grow from rule to rule, so that no rule hides a later one, but only the addresses tell.
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("set a = { ");
    for (0..512) |i| try w.print("10.{d}.{d}.0/24, ", .{ i >> 8, i & 255 });
    try w.writeAll("}\nset b = { ");
    for (0..511) |i| try w.print("10.{d}.{d}.0/24, ", .{ (511 - i) >> 8, (511 - i) & 255 });
    try w.writeAll("11.0.0.0/24 }\n");
    for (0..128) |i| try w.print("accept in tcp from $a to port 1-{d}\n", .{200 + i});
    for (0..128) |i| try w.print("accept in tcp from $b to port 1-{d}\n", .{2 + i});
    var report: lang.Report = .{};
    try lang.compile(text.written(), &tab, &report);
    try expect(tab.valid());
    try expectEqual(1, report.n_warnings);
    try expectEqual(.not_all_compared, report.warnings[0].kind);
}

test "rules: an unreachable one is found behind a large set" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("set a = { ");
    for (0..1000) |i| try w.print("10.{d}.{d}.0/24, ", .{ i >> 8, i & 255 });
    try w.writeAll("}\n");
    for (0..255) |i| try w.print("accept in tcp from $a to port {d}\n", .{i + 1});
    try w.writeAll("drop in tcp from $a to port 255\n");
    var report: lang.Report = .{};
    try lang.compile(text.written(), &tab, &report);
    try expectEqual(1, report.n_warnings);
    try expectEqual(.unreachable_rule, report.warnings[0].kind);
    try expectEqual(254, report.warnings[0].by);
}

test "rules: a negated list hides only what it matches" {
    for ([_][]const u8{
        "drop in tcp to port ! 80\naccept in tcp to port 80",
        "drop in tcp from ! 192.0.2.0/24\naccept in tcp from 192.0.2.1",
        "drop in tcp to port 80\naccept in tcp to port ! 80",
    }) |text| {
        var report: lang.Report = .{};
        try lang.compile(text, &tab, &report);
        for (report.warningSlice()) |x| try expect(x.kind != .unreachable_rule);
    }
}

/// What the host said to whom: from the host's side, whoever sent the packet.
const Talk = struct { family: t.Family, proto: u8, host: u8, peer: u8, hport: u16, pport: u16 };

/// Packets between two hosts and three peers, with few ports and small sequence numbers, so that
/// they keep meeting each other's connections.
const Chatter = struct {
    rng: std.Random,
    said: std.AutoHashMapUnmanaged(Talk, void) = .empty,
    /// Datagrams whose first fragment came in.
    begun: std.AutoHashMapUnmanaged(struct { t.Family, u8, u8, u8, u32 }, void) = .empty,

    fn addr(family: t.Family, host: bool, n: u8) t.Addr {
        return switch (family) {
            .v4 => .v4(.{ 10, 0, if (host) 0 else 1, n + 1 }),
            .v6 => .v6(.{ 0x20, 1, 0x0d, 0xb8, 0, if (host) 0 else 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, n + 1 }),
        };
    }

    fn whole(buf: *[256]u8, src: t.Addr, dst: t.Addr, proto: u8, body: []const u8) []const u8 {
        if (src.family == .v4) return v4(buf, src.bytes[0..4].*, dst.bytes[0..4].*, proto, 0, &.{}, body);
        return v6(buf[0..128], src.bytes, dst.bytes, proto, body);
    }

    fn transport(c: *Chatter, k: Talk, out: bool, buf: *[32]u8) []const u8 {
        @memset(buf, 0);
        const rng = c.rng;
        const from, const to = if (out) .{ k.hport, k.pport } else .{ k.pport, k.hport };
        std.mem.writeInt(u16, buf[0..2], from, .big);
        std.mem.writeInt(u16, buf[2..4], to, .big);
        switch (k.proto) {
            6 => {
                std.mem.writeInt(u32, buf[4..8], rng.uintLessThan(u32, 6), .big);
                std.mem.writeInt(u32, buf[8..12], rng.uintLessThan(u32, 6), .big);
                buf[12] = 0x50;
                buf[13] = ([_]u8{ 2, 2, 18, 18, 16, 16, 17, 4, 20, rng.int(u8) & 63 })[rng.uintLessThan(usize, 10)];
                buf[15] = rng.int(u8);
                return buf[0 .. 20 + rng.uintLessThan(usize, 4)];
            },
            17 => {
                buf[5] = 8;
                buf[7] = 1;
                return buf[0..8];
            },
            1, 58 => {
                const ask: u8 = if (k.proto == 1) 8 else 128;
                const reply: u8 = if (k.proto == 1) 0 else 129;
                buf[0..8].* = .{ if (rng.uintLessThan(u8, 4) == 0) ask else if (out) ask else reply, 0, 0, 0, 0, @intCast(k.hport), 0, 1 };
                return buf[0..8];
            },
            else => return buf[0..8],
        }
    }

    fn talk(c: *Chatter) Talk {
        const rng = c.rng;
        const family: t.Family = if (rng.boolean()) .v4 else .v6;
        const proto = ([_]u8{ 6, 6, 6, 17, if (family == .v4) 1 else 58, 89 })[rng.uintLessThan(usize, 6)];
        const ports = proto == 6 or proto == 17;
        return .{
            .family = family,
            .proto = proto,
            .host = rng.uintLessThan(u8, 2),
            .peer = rng.uintLessThan(u8, 3),
            .hport = if (proto == 89) 0 else 1 + rng.uintLessThan(u16, 3),
            .pport = if (ports) 1 + rng.uintLessThan(u16, 3) else 0,
        };
    }

    fn step(c: *Chatter, fw: *firewall.Firewall, now: u64) !void {
        const rng = c.rng;
        const k = c.talk();
        const out = rng.uintLessThan(u8, 3) == 0;
        const host, const peer = .{ addr(k.family, true, k.host), addr(k.family, false, k.peer) };
        const src, const dst = if (out) .{ host, peer } else .{ peer, host };
        var small: [32]u8 = undefined;
        var buf: [256]u8 = undefined;
        const body = c.transport(k, out, &small);
        const dir: t.Direction = if (out) .out else .in;
        switch (rng.uintLessThan(u8, 8)) {
            else => {
                const r = try judge(fw, whole(&buf, src, dst, k.proto, body), dir, now);
                if (out) {
                    if (r == .default_policy or r == .connection) try c.said.put(testing.allocator, k, {});
                } else if (r == .connection) try expect(c.said.contains(k)) else try expect(!passed(r));
            },
            0 => { // an error about something the host may have said, from anyone, to anyone
                if (out) return;
                var inner: [256]u8 = undefined;
                const quoted = whole(&inner, host, peer, k.proto, c.transport(k, true, &small));
                var data: [128]u8 = @splat(0);
                data[0] = if (k.family == .v4) 3 else 1;
                @memcpy(data[8..][0..quoted.len], quoted);
                const to = addr(k.family, true, rng.uintLessThan(u8, 2));
                const from = addr(k.family, false, 9);
                var outer: [256]u8 = undefined;
                const data_in = whole(&outer, from, to, if (k.family == .v4) 1 else 58, data[0..@min(8 + quoted.len, 88)]);
                const r = try judge(fw, data_in, .in, now);
                if (r == .related_error) {
                    try expect(to.eql(host) and c.said.contains(k));
                } else try expect(!passed(r));
            },
            1 => { // pieces of UDP datagrams, inwards
                if (out or k.proto != 17) return;
                const first = rng.boolean();
                const id: u32 = rng.uintLessThan(u32, 4);
                const offset: u16 = if (first) 0 else 1 + rng.uintLessThan(u16, 3);
                const m = first or rng.boolean();
                const data = if (k.family == .v4) piece: {
                    const p = v4(&buf, src.bytes[0..4].*, dst.bytes[0..4].*, 17, offset | if (m) @as(u16, more) else 0, &.{}, body);
                    buf[5] = @intCast(id);
                    buf[10..12].* = .{ 0, 0 };
                    std.mem.writeInt(u16, buf[10..12], ~packet.sum(buf[0..20], 0), .big);
                    break :piece p;
                } else v6(buf[0..128], src.bytes, dst.bytes, 44, &([_]u8{ 17, 0, 0, @intCast(offset * 8 | @intFromBool(m)), 0, 0, 0, @intCast(id) } ++ body[0..8].*));
                const r = try judge(fw, data, .in, now);
                if (r == .connection) {
                    try expect(first and c.said.contains(k));
                    try c.begun.put(testing.allocator, .{ k.family, 17, k.host, k.peer, id }, {});
                } else if (r == .fragment_of_accepted) {
                    try expect(c.begun.contains(.{ k.family, 17, k.host, k.peer, id }));
                } else try expect(!passed(r));
            },
        }
    }

    fn passed(r: t.Reason) bool {
        return switch (r) {
            .rule, .connection, .related_error, .fragment_of_accepted, .skipped_interface => true,
            else => false, // the default for inbound is drop
        };
    }
};

const chatter_steps = 100_000;

test "fuzz: with nothing let in, only answers come in" {
    var prng = std.Random.DefaultPrng.init(testing.random_seed);
    var now: u64 = 0;
    for (0..20) |_| {
        var fw = try start("default in drop\ndefault out accept");
        var c: Chatter = .{ .rng = prng.random() };
        defer c.said.deinit(testing.allocator);
        defer c.begun.deinit(testing.allocator);
        for (0..chatter_steps / 20) |i| {
            now += c.rng.uintLessThan(u64, 2 * s);
            try c.step(&fw, now);
            if (i % 64 == 0) try fw.connections.check();
        }
        try expect(c.said.count() > 50);
    }
}
