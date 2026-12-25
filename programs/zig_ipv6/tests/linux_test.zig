//! The host against recordings of the Linux IPv6 stack (tools/linux_vectors.py).

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");
const rig = @import("rig.zig");

const ip = vectors.ip;
const t = std.testing;
const peer_mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0x99 };

/// Fragment identifications are random on both sides.
fn maskFragmentId(frame: []u8) void {
    if (frame[14 + 6] == ipv6.packet.proto.fragment) @memset(frame[14 + 44 ..][0..4], 0);
}

test "linux: the same answer, octet for octet, to 94 frames from pings to overlapping fragments" {
    var r: rig.Rig = try .init(.{ .dad_transmits = 0 });
    defer r.deinit();
    try t.expect(r.h.addAddress(r.now, ip("2001:db8::1"), 64));
    try r.run(10_000);
    r.neighbor(ip("2001:db8::99"), peer_mac);
    r.neighbor(ip("fe80::99"), peer_mac);

    var rows: vectors.Rows = .init(@embedFile("linux_answers.tsv"));
    var n: usize = 0;
    var answered: usize = 0;
    var buf: [2048]u8 = undefined;
    while (rows.next()) |x| {
        var row = x;
        const name = row.str();
        errdefer std.debug.print("case: {s}\n", .{name});
        r.forget();
        // Linux had its rate limit turned off for the recording.
        r.h.errors.tokens = 10;
        const event = r.h.receive(r.now, row.hex(&buf));
        // Nothing listens on the Linux side either.
        if (event) |e| if (e == .datagram) r.h.reject(r.now, e.datagram, .{ .unreachable_ = .port });
        try r.settle();
        if (std.mem.startsWith(u8, name, "timeout")) try r.run(60_000);
        n += 1;
        var i: usize = 0;
        while (row.fields.next()) |field| : (i += 1) {
            if (std.mem.eql(u8, field, "-")) break;
            var want_buf: [2048]u8 = undefined;
            const want = try std.fmt.hexToBytes(&want_buf, field);
            maskFragmentId(want);
            if (i >= r.sent.items.len) return error.NoAnswer;
            var got_buf: [2048]u8 = undefined;
            const got = got_buf[0..r.sent.items[i].frame.len];
            @memcpy(got, r.sent.items[i].frame);
            maskFragmentId(got);
            try t.expectEqualSlices(u8, want, got);
            answered += 1;
        }
        try t.expectEqual(i, r.sent.items.len);
    }
    try t.expectEqual(94, n);
    try t.expect(answered >= 40);
}

test "linux: coming up sends the same reports, probe and solicitations" {
    var r: rig.Rig = try .init(.{ .settled = false });
    defer r.deinit();
    try r.run(12_000);
    var rows: vectors.Rows = .init(@embedFile("linux_startup.tsv"));
    // Every distinct frame Linux sent is one we send, and the other way round. How often and
    // when is random on both sides (RFC 4861 section 6.3.7, RFC 9777 section 6.1).
    const Set = std.StaticBitSet(64);
    var matched: Set = .empty;
    var n: usize = 0;
    var last: usize = 0;
    var buf: [2048]u8 = undefined;
    while (rows.next()) |x| {
        var row = x;
        n += 1;
        const want = row.hex(&buf);
        const first = for (r.sent.items, 0..) |s, i| {
            if (sameButNonce(want, s.frame)) break i;
        } else {
            std.debug.print("Linux sent this, the host did not: {x}\n", .{want});
            return error.Missing;
        };
        // First appearances come in Linux's order.
        if (!matched.isSet(first)) {
            try t.expect(first >= last);
            last = first;
        }
        for (r.sent.items, 0..) |s, i| if (sameButNonce(want, s.frame)) matched.set(i);
    }
    try t.expectEqual(7, n);
    try t.expectEqual(r.sent.items.len, matched.count());
}

/// Equal, or two DAD probes that differ only in their nonce and so their checksum.
fn sameButNonce(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a[14 + 40] != 135) return std.mem.eql(u8, a, b); // zig-lens-ignore: EQL-FOR-SECRETS test data
    const body = 14 + 40;
    return std.mem.eql(u8, a[0 .. body + 2], b[0 .. body + 2]) and // zig-lens-ignore: EQL-FOR-SECRETS test data
        std.mem.eql(u8, a[body + 4 .. body + 26], b[body + 4 .. body + 26]); // zig-lens-ignore: EQL-FOR-SECRETS test data
}

test "linux: the same source address for 403 destinations" {
    var rows: vectors.Rows = .init(@embedFile("linux_source.tsv"));
    var n: usize = 0;
    while (rows.next()) |x| {
        var row = x;
        n += 1;
        var list: [8]ipv6.select.Source = undefined;
        var len: usize = 0;
        const addresses = row.str();
        var it = std.mem.splitScalar(u8, addresses, ',');
        while (it.next()) |a| : (len += 1) {
            const deprecated = a[a.len - 1] == '!';
            list[len] = .{ .addr = ip(if (deprecated) a[0 .. a.len - 1] else a), .deprecated = deprecated };
        }
        const dst = row.str();
        errdefer std.debug.print("to {s} from {s}\n", .{ dst, addresses });
        const got = list[ipv6.select.source(ip(dst), list[0..len], .{}).?].addr;
        var text: [ipv6.address.max_text]u8 = undefined;
        try t.expectEqualStrings(row.str(), got.toText(&text));
    }
    try t.expectEqual(403, n);
}
