//! The whole filter, packet by packet. `build` below makes the packets; its checksums come
//! from the filter's own `packet.sum`, so correctness of parsing rests on the kernel's
//! verdicts on scapy's packets (testdata, replayed at the end), not on these tests.

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");
const firewall = @import("firewall.zig");
const conntrack = @import("conntrack.zig");
const fragments = @import("fragments.zig");
const lim = @import("limit.zig");
const lang = @import("lang.zig");
const replay = @import("replay.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const s = std.time.ns_per_s;

const Mem = firewall.Memory(.{ .connections = 16, .fragments = 8, .sources = 16 });
var mem: Mem = undefined;

fn start(rules: []const u8) !firewall.Firewall {
    var fw = firewall.Firewall.init(mem.storage(), .{ .hash_key = @splat(3) });
    var report: lang.Report = .{};
    try fw.load(rules, &report, .recheck, 0);
    return fw;
}

const Spec = struct {
    src: [4]u8 = .{ 192, 0, 2, 1 },
    dst: [4]u8 = .{ 10, 0, 0, 1 },
    proto: u8 = 6,
    sport: u16 = 5000,
    dport: u16 = 22,
    flags: u8 = 2,
    seq: u32 = 100,
    ack: u32 = 0,
    data: []const u8 = "",
    /// Fragment: byte offset, more.
    frag: ?struct { u16, bool } = null,
    id: u16 = 1,
};

var packet_buf: [2048]u8 = undefined;

fn build(p: Spec) []const u8 {
    const b = &packet_buf;
    const later = p.frag != null and p.frag.?[0] != 0;
    const header: usize = if (later) 0 else if (p.proto == 6) 20 else 8;
    const total = 20 + header + p.data.len;
    @memset(b[0..total], 0);
    b[0] = 0x45;
    std.mem.writeInt(u16, b[2..4], @intCast(total), .big);
    std.mem.writeInt(u16, b[4..6], p.id, .big);
    if (p.frag) |f| std.mem.writeInt(u16, b[6..8], f[0] / 8 | @as(u16, @intFromBool(f[1])) << 13, .big);
    b[8] = 64;
    b[9] = p.proto;
    b[12..16].* = p.src;
    b[16..20].* = p.dst;
    std.mem.writeInt(u16, b[10..12], ~packet.sum(b[0..20], 0), .big);
    if (!later) {
        std.mem.writeInt(u16, b[20..22], p.sport, .big);
        std.mem.writeInt(u16, b[22..24], p.dport, .big);
        if (p.proto == 6) {
            std.mem.writeInt(u32, b[24..28], p.seq, .big);
            std.mem.writeInt(u32, b[28..32], p.ack, .big);
            b[32] = 0x50;
            b[33] = p.flags;
            std.mem.writeInt(u16, b[34..36], 1000, .big);
        } else std.mem.writeInt(u16, b[24..26], @intCast(8 + p.data.len), .big);
    }
    @memcpy(b[20 + header ..][0..p.data.len], p.data);
    return b[0..total];
}

fn at(d: t.Direction, now: u64) firewall.Meta {
    return .{ .direction = d, .iface = t.Iface.init("eth0").?, .now = now, .verify_checksum = false };
}

fn reply(p: Spec) Spec {
    var r = p;
    r.src = p.dst;
    r.dst = p.src;
    r.sport = p.dport;
    r.dport = p.sport;
    return r;
}

/// Bring a TCP connection to established, starting with an inbound SYN.
fn handshake(fw: *firewall.Firewall, p: Spec, now: u64) !void {
    try expect(fw.filter(build(p), at(.in, now)).accepted());
    var r = reply(p);
    r.flags = 0x12;
    r.seq = 500;
    r.ack = p.seq + 1;
    try expect(fw.filter(build(r), at(.out, now)).accepted());
    var a = p;
    a.flags = 0x10;
    a.seq = p.seq + 1;
    a.ack = 501;
    try expect(fw.filter(build(a), at(.in, now)).accepted());
}

fn ack(p: Spec) Spec {
    var a = p;
    a.flags = 0x10;
    a.seq = p.seq + 1;
    a.ack = 501;
    return a;
}

test "before any rule set, and with an empty one" {
    var fw = firewall.Firewall.init(mem.storage(), .{ .hash_key = @splat(3) });
    try expectEqual(t.Reason.not_configured, fw.filter(build(.{}), at(.in, 0)).reason);
    try expectEqual(t.Reason.not_configured, fw.filter(build(.{}), at(.out, 0)).reason);
    fw = try start("");
    try expectEqual(t.Verdict.drop, fw.filter(build(.{}), at(.in, 0)).verdict);
    try expectEqual(t.Verdict.accept, fw.filter(build(.{}), at(.out, 0)).verdict);
}

test "a rule set that does not compile leaves the old one in force" {
    var fw = try start("accept in tcp to port 22");
    var report: lang.Report = .{};
    try testing.expectError(error.Invalid, fw.load("drop in\naccept in tcp to prt 22", &report, .flush, 0));
    try expectEqual(1, fw.generation);
    try expect(fw.filter(build(.{}), at(.in, 0)).accepted());
    // A table damaged between compiling and switching is refused as well.
    try lang.compile("accept in from 1.1.1.1", fw.standby(), &report);
    fw.standby().rules[0].src.len = 2000;
    try testing.expectError(error.Invalid, fw.commit(.recheck, 0));
    try expectEqual(1, fw.generation);
}

test "new rules: recheck, keep and flush existing connections" {
    const Case = struct { firewall.Existing, []const u8, t.Reason };
    for ([_]Case{
        .{ .recheck, "accept in tcp to port 22", .connection },
        .{ .recheck, "accept in tcp to port 23", .default_policy },
        .{ .keep, "accept in tcp to port 23", .connection },
        .{ .flush, "accept in tcp to port 22", .no_connection },
    }) |c| {
        var fw = try start("accept in tcp to port 22");
        try handshake(&fw, .{}, 0);
        var report: lang.Report = .{};
        try fw.load(c[1], &report, c[0], 1);
        const d = fw.filter(build(ack(.{})), at(.in, 2));
        try expectEqual(c[2], d.reason);
        try expectEqual(c[2] == .connection, d.accepted());
        if (c[2] == .default_policy) try expectEqual(0, fw.connections.len());
        try fw.connections.check();
    }
}

test "an established connection survives a recheck against a used-up limit" {
    var fw = try start("accept in tcp to port 22 limit 1/hour burst 1");
    try handshake(&fw, .{}, 0);
    var report: lang.Report = .{};
    try fw.load("accept in tcp to port 22 limit 1/hour burst 1", &report, .recheck, 0);
    try expect(fw.filter(build(.{ .sport = 1 }), at(.in, 0)).accepted());
    try expect(!fw.filter(build(.{ .sport = 2 }), at(.in, 0)).accepted());
    try expectEqual(t.Reason.connection, fw.filter(build(ack(.{})), at(.in, 0)).reason);
}

test "SYN flood: half-open connections make way, established and outbound ones do not" {
    var fw = try start("accept in tcp to port 22");
    try handshake(&fw, .{ .sport = 1 }, 0);
    try handshake(&fw, .{ .sport = 2 }, 0);
    const mine: Spec = .{ .src = .{ 10, 0, 0, 1 }, .dst = .{ 192, 0, 2, 9 }, .sport = 7, .dport = 80 };
    try expect(fw.filter(build(mine), at(.out, 0)).accepted());
    for (0..5000) |i| {
        const from: [4]u8 = .{ 198, 51, @truncate(i >> 8), @truncate(i) };
        try expect(fw.filter(build(.{ .src = from }), at(.in, i)).accepted());
        try expect(fw.connections.count[0] <= 12); // three quarters of 16
    }
    try fw.connections.check();
    try expectEqual(5002 - 12, fw.connections.evicted);
    for ([_]u16{ 1, 2 }) |port| try expectEqual(t.Reason.connection, fw.filter(build(ack(.{ .sport = port })), at(.in, 5000)).reason);
    var answer = reply(mine);
    answer.flags = 0x12;
    answer.ack = 101;
    try expectEqual(t.Reason.connection, fw.filter(build(answer), at(.in, 5000)).reason);
}

test "SYN flood: repeating a SYN does not keep its place" {
    var fw = try start("accept in tcp to port 22");
    try expect(fw.filter(build(.{ .sport = 1 }), at(.in, 0)).accepted());
    for (0..11) |i| try expect(fw.filter(build(.{ .sport = @intCast(100 + i) }), at(.in, 0)).accepted());
    try expectEqual(t.Reason.connection, fw.filter(build(.{ .sport = 1 }), at(.in, 0)).reason);
    try expect(fw.filter(build(.{ .sport = 200 }), at(.in, 0)).accepted());
    try expectEqual(t.Reason.rule, fw.filter(build(.{ .sport = 1 }), at(.in, 0)).reason); // evicted: new again
}

test "a table full of established connections refuses more, and leaves room to call out" {
    var fw = try start("accept in tcp to port 22");
    for (0..12) |i| try handshake(&fw, .{ .sport = @intCast(100 + i) }, 0);
    var tr: firewall.Trace = undefined;
    try expectEqual(t.Reason.connection_table_full, fw.explain(build(.{ .sport = 9 }), at(.in, 0), &tr).reason);
    try expectEqual(t.Reason.connection_table_full, fw.filter(build(.{ .sport = 9 }), at(.in, 0)).reason);
    for (0..4) |i| try expect(fw.filter(build(.{ .src = .{ 10, 0, 0, 1 }, .dst = .{ 9, 9, 9, 9 }, .sport = @intCast(i + 1) }), at(.out, 0)).accepted());
    // Inbound may not push those out, though nobody has answered them yet.
    try expectEqual(t.Reason.connection_table_full, fw.filter(build(.{ .sport = 10 }), at(.in, 0)).reason);
    try expectEqual([2]u32{ 12, 4 }, fw.connections.count);
    // Idle long enough, they are gone.
    const later = fw.connections.timeouts.tcp_established + 1;
    fw.tick(later, 16);
    try expectEqual(0, fw.connections.len());
    try expect(fw.filter(build(.{ .sport = 9 }), at(.in, later)).accepted());
}

test "timeouts follow the state of the connection" {
    var fw = try start("accept in tcp to port 22\naccept in udp to port 53");
    const tm = fw.connections.timeouts;
    // RFC 5382 REQ-5 and RFC 4787 REQ-5 give the minimums.
    try expect(tm.tcp_established >= (2 * 60 + 4) * 60 * s and tm.tcp_closing >= 4 * 60 * s and tm.udp_replied >= 2 * 60 * s);
    const q: Spec = .{ .proto = 17, .dport = 53 };
    try expect(fw.filter(build(q), at(.in, 0)).accepted());
    try expectEqual(t.State.new, fw.filter(build(q), at(.in, 1)).state.?);
    try expectEqual(t.State.established, fw.filter(build(reply(q)), at(.out, 1)).state.?);
    try expectEqual(t.Reason.connection, fw.filter(build(q), at(.in, tm.udp_new + 2)).reason);
    try expectEqual(t.Reason.rule, fw.filter(build(q), at(.in, tm.udp_new + 2 + tm.udp_replied)).reason);
    try handshake(&fw, .{}, 0);
    try expectEqual(t.Reason.connection, fw.filter(build(ack(.{})), at(.in, tm.tcp_established - 1)).reason);
    try expectEqual(t.Reason.no_connection, fw.filter(build(ack(.{})), at(.in, 2 * tm.tcp_established)).reason);
}

test "a packet claiming to come from the wrong side" {
    var fw = try start("accept in tcp to port 22");
    try handshake(&fw, .{}, 0);
    var forged = reply(.{});
    forged.flags = 0x10;
    forged.seq = 501;
    forged.ack = 101;
    try expectEqual(t.Reason.connection, fw.filter(build(forged), at(.out, 0)).reason);
    try expectEqual(t.Reason.wrong_direction, fw.filter(build(forged), at(.in, 0)).reason);
    try expectEqual(t.Reason.same_endpoints, fw.filter(build(.{ .src = .{ 10, 0, 0, 1 }, .sport = 22 }), at(.in, 0)).reason);
}

test "skipped interfaces are neither judged nor tracked" {
    var fw = try start("skip on eth0");
    try expectEqual(t.Reason.skipped_interface, fw.filter(build(.{}), at(.in, 0)).reason);
    try expectEqual(0, fw.connections.len());
}

test "a limit per source counts each source, and an IPv6 /64 as one" {
    var fw = try start("accept in tcp to port 22 limit 1/minute burst 2 per source");
    for (0..4) |i| {
        const ok = i < 2;
        try expectEqual(ok, fw.filter(build(.{ .sport = @intCast(i + 1) }), at(.in, 0)).accepted());
        try expectEqual(ok, fw.filter(build(.{ .sport = @intCast(i + 1), .src = .{ 192, 0, 2, 2 } }), at(.in, 0)).accepted());
    }
    try expect(fw.filter(build(.{ .sport = 10 }), at(.in, 60 * s)).accepted());
    try expect(!fw.filter(build(.{ .sport = 11 }), at(.in, 60 * s)).accepted());
    var a: t.Addr = .v6(@splat(1));
    const b = a;
    a.bytes[15] = 9;
    try expect(lim.sourceOf(a).eql(lim.sourceOf(b)));
    a.bytes[7] = 9;
    try expect(!lim.sourceOf(a).eql(lim.sourceOf(b)));
}

test "a refused source cannot age out of its bucket while it keeps trying" {
    var slots: [lim.Sources.ways]lim.Source = @splat(.{});
    const src: lim.Sources = .{ .slots = &slots };
    const l: lim.Limit = .{ .count = 1, .period = 86400 * s, .burst = 1, .per_source = true };
    const noisy: t.Addr = .v4(.{ 6, 6, 6, 6 });
    try expect(src.take(0, 0, l, noisy, 0, true));
    for (1..100) |i| {
        try expect(!src.take(0, 0, l, noisy, i, true));
        try expect(src.take(0, 0, l, .v4(.{ 1, 1, 1, @intCast(i) }), i, true));
    }
}

fn piece(fw: *firewall.Firewall, from: u16, len: usize, more: bool, now: u64) t.Reason {
    var data: [1024]u8 = @splat(0);
    const first: usize = if (from == 0) 8 else 0;
    return fw.filter(build(.{ .proto = 17, .dport = 53, .frag = .{ from, more }, .data = data[0 .. len - first] }), at(.in, now)).reason;
}

test "fragments: the first decides, and nothing passes twice" {
    var fw = try start("accept in udp to port 53");
    try expectEqual(t.Reason.fragment_without_first, piece(&fw, 64, 64, true, 0));
    try expectEqual(t.Reason.rule, piece(&fw, 0, 64, true, 0));
    try expectEqual(t.Reason.fragment_of_accepted, piece(&fw, 128, 64, true, 0));
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 0, 64, true, 0)); // again
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 128, 64, true, 0));
    try expectEqual(t.Reason.fragment_of_accepted, piece(&fw, 64, 64, true, 0)); // still welcome
    try expectEqual(t.Reason.fragment_of_accepted, piece(&fw, 192, 10, false, 0));
    try expectEqual(t.Reason.fragment_without_first, piece(&fw, 64, 64, true, 0)); // complete
}

test "fragments: a partial overlap condemns the datagram (RFC 5722)" {
    var fw = try start("accept in udp to port 53");
    try expectEqual(t.Reason.rule, piece(&fw, 0, 64, true, 0));
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 56, 64, true, 0));
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 64, 64, true, 0));
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 0, 64, true, 59 * s));
    try expectEqual(t.Reason.rule, piece(&fw, 0, 64, true, 60 * s));
    // Past the end that the last fragment gave, or a second end.
    try expectEqual(t.Reason.fragment_of_accepted, piece(&fw, 128, 8, false, 60 * s));
    try expectEqual(t.Reason.fragment_overlap, piece(&fw, 136, 8, true, 60 * s));
}

test "fragments: a header split across fragments, and more datagrams than slots" {
    var fw = try start("accept in udp to port 53\naccept in tcp");
    var small = build(.{ .proto = 6, .frag = .{ 0, true }, .data = "1234" });
    // 16 bytes of TCP header in the first fragment (RFC 1858).
    var b: [36]u8 = small[0..36].*;
    std.mem.writeInt(u16, b[2..4], 36, .big);
    b[10] = 0;
    b[11] = 0;
    std.mem.writeInt(u16, b[10..12], ~packet.sum(b[0..20], 0), .big);
    small = &b;
    try expectEqual(t.Reason.fragment_header_split, fw.filter(small, at(.in, 0)).reason);
    for (0..20) |i| {
        const d = fw.filter(build(.{ .proto = 17, .dport = 53, .id = @intCast(i + 10), .frag = .{ 0, true }, .data = "" }), at(.in, 0));
        try expectEqual(if (i == 0) t.Reason.rule else .connection, d.reason);
    }
}

test "explain tells what filter does, rule by rule, and changes nothing" {
    var fw = try start("accept in udp\ndrop in tcp to port 23\naccept in tcp from 10.0.0.0/8\naccept in tcp to port 22 limit 1/day burst 1");
    var tr: firewall.Trace = undefined;
    for (0..3) |_| {
        const d = fw.explain(build(.{}), at(.in, 0), &tr);
        try expectEqual(@as(?u16, 3), d.rule);
        try testing.expectEqualSlices(@import("table.zig").Miss, &.{ .protocol, .destination_port, .source }, tr.misses[0..tr.examined]);
    }
    try expectEqual(0, fw.connections.len());
    try expectEqual(0, fw.counters[3].packets);
    try expect(fw.filter(build(.{}), at(.in, 0)).accepted());
    try expectEqual(t.Reason.default_policy, fw.explain(build(.{ .sport = 1 }), at(.in, 0), &tr).reason);
    try expectEqual(@import("table.zig").Miss.limit, tr.misses[3]);
}

const busy_rules =
    \\accept in tcp to port { 22, 80 } limit 1000/second burst 50 per source
    \\accept in udp from 192.0.0.0/8
    \\accept in icmp type echo-request
    \\accept in icmpv6
;

fn agree(fw: *firewall.Firewall, data: []const u8, meta: firewall.Meta) !void {
    var tr: firewall.Trace = undefined;
    const dry = fw.explain(data, meta, &tr);
    try expectEqual(dry, fw.filter(data, meta));
}

/// Make the outer header true, so that random bytes get as far as what is behind it. The hosts
/// are few, so that packets also meet each other's connections.
fn repair(b: []u8, v4: bool) void {
    if (v4 and b.len >= 20) {
        b[0] = 0x45 + (b[0] & 1);
        const header: usize = @as(usize, b[0] & 15) * 4;
        if (b.len < header) return;
        std.mem.writeInt(u16, b[2..4], @intCast(b.len), .big);
        b[12..16].* = .{ 192, 0, 2, b[12] & 1 };
        b[16..20].* = .{ 192, 0, 2, b[16] & 1 };
        b[10..12].* = .{ 0, 0 };
        std.mem.writeInt(u16, b[10..12], ~packet.sum(b[0..header], 0), .big);
    } else if (b.len >= 40) {
        b[0] = 0x60;
        std.mem.writeInt(u16, b[4..6], @intCast(b.len - 40), .big);
        @memset(b[8..23], 1);
        @memset(b[24..39], 1);
    }
}

fn fuzzPackets(_: void, smith: *testing.Smith) anyerror!void {
    var fw = try start(busy_rules);
    var now: u64 = 0;
    while (!smith.eos()) {
        var buf: [256]u8 = undefined;
        const data = buf[0..smith.slice(&buf)];
        if (smith.value(bool)) repair(data, smith.value(bool));
        now +|= smith.value(u32);
        var meta = at(if (smith.value(bool)) .in else .out, now);
        meta.verify_checksum = smith.value(bool);
        try agree(&fw, data, meta);
    }
    try fw.connections.check();
}

test "fuzz: any bytes get a verdict, and explain agrees" {
    try testing.fuzz({}, fuzzPackets, .{});
}

test "mutated kernel-corpus packets get a verdict, explain agrees, the table stays whole" {
    var prng = std.Random.DefaultPrng.init(99);
    const rng = prng.random();
    var fw = try start(busy_rules);
    var now: u64 = 0;
    var accepted: usize = 0;
    var seen: usize = 0;
    for (corpora) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "pkt ")) continue;
            var words = std.mem.tokenizeScalar(u8, line[4..], ' ');
            const dir = std.meta.stringToEnum(t.Direction, words.next().?).?;
            _ = words.next();
            var buf: [8192]u8 = undefined;
            const data = try std.fmt.hexToBytes(&buf, words.next().?);
            for (0..12) |_| {
                var copy: [8192]u8 = undefined;
                @memcpy(copy[0..data.len], data);
                var n = data.len;
                for (0..rng.uintLessThan(usize, 4)) |_| copy[rng.uintLessThan(usize, @min(n, 80))] = rng.int(u8);
                if (rng.uintLessThan(u8, 6) == 0) n = rng.uintAtMost(usize, n);
                // Exactly sized, so reading one byte too many is caught.
                const exact = try testing.allocator.dupe(u8, copy[0..n]);
                defer testing.allocator.free(exact);
                now += rng.uintLessThan(u64, s);
                var meta = at(dir, now);
                meta.verify_checksum = rng.uintLessThan(u8, 4) == 0;
                try agree(&fw, exact, meta);
                seen += 1;
            }
            accepted += @intFromBool(fw.filter(data, at(dir, now)).accepted());
            try fw.connections.check();
        }
    }
    try expect(seen > 10_000 and accepted > 100);
}

// ---- the kernel's verdicts ----

const corpora = [_][]const u8{
    @embedFile("testdata/rules.vec"),
    @embedFile("testdata/tcp.vec"),
    @embedFile("testdata/talk.vec"),
    @embedFile("testdata/fragments.vec"),
    @embedFile("testdata/broken.vec"),
    @embedFile("testdata/limits.vec"),
};

var replay_mem: replay.Mem = undefined;

test "Linux nftables gives the same verdict on every recorded packet" {
    var total: replay.Tally = .{};
    for (corpora) |text| {
        var log: std.Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const tally = try replay.run(text, &replay_mem, &log.writer);
        if (tally.mismatches != 0) std.debug.print("{s}", .{log.written()});
        try expectEqual(0, tally.mismatches);
        inline for (.{ "cases", "packets", "accepts", "drops", "held", "stricter" }) |f| @field(total, f) += @field(tally, f);
    }
    // A corpus cut short must not pass for a clean one. docs/TESTING.md quotes these.
    try expectEqual(recorded, total);
}

test "Linux nftables on tools/walk.py's awkward packets: nothing refused there passes here" {
    for ([_][]const u8{ @embedFile("testdata/walk.vec"), @embedFile("testdata/walk_tcp.vec") }, walked) |text, want| {
        var log: std.Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const tally = try replay.run(text, &replay_mem, &log.writer);
        if (tally.mismatches != 0) std.debug.print("{s}", .{log.written()});
        try expectEqual(want, tally);
    }
    try expectEqual(0, replay.only_there);
}

const walked = [2]replay.Tally{
    .{ .cases = 25, .packets = 1176, .accepts = 694, .drops = 470, .held = 12, .stricter = 6 },
    .{ .cases = 30, .packets = 233, .accepts = 196, .drops = 37, .held = 0, .stricter = 20 },
};
const recorded: replay.Tally = .{ .cases = 122, .packets = 2574, .accepts = 1325, .drops = 1110, .held = 139, .stricter = 63 };
