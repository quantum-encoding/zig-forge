//! RFC 4861 appendix C, row by row, then the timing and table rules around it.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const rig = @import("rig.zig");
const ip = @import("vectors.zig").ip;

const neighbor = ipv6.neighbor;
const State = neighbor.State;
const t = std.testing;

const Cache = neighbor.Cache(4);
const addr = ip("fe80::77");
const mac_a: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0xa };
const mac_b: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0xb };

/// A cache whose entry for `addr` is in `state`, with link-layer address A, at time 0.
fn cacheIn(state: State) Cache {
    var c: Cache = .{};
    if (state == .incomplete) {
        _ = c.use(0, addr);
        return c;
    }
    _ = c.learn(0, addr, mac_a);
    switch (state) {
        .incomplete => unreachable,
        .stale => {},
        .reachable => c.confirm(0, addr),
        .delay => _ = c.use(0, addr),
        .probe => {
            _ = c.use(0, addr);
            _ = c.poll(neighbor.delay_first_probe_ms);
        },
    }
    return c;
}

fn na(solicited: bool, override: bool, mac: ?ipv6.Mac) ipv6.nd.Advertisement {
    return .{ .target = addr, .router = false, .solicited = solicited, .override = override, .target_lladdr = mac };
}

const known = [_]State{ .reachable, .stale, .delay, .probe };

test "appendix C: a packet to send" {
    var c: Cache = .{};
    try t.expectEqual(null, c.use(0, addr));
    try t.expectEqual(.incomplete, c.find(addr).?.state);
    // "Send multicast NS": due at once.
    try t.expectEqual(null, c.poll(0).?.solicit.mac);
    try t.expectEqual(null, c.poll(0));
    // STALE goes to DELAY; the others stay. All of them send.
    for (known) |state| {
        var k = cacheIn(state);
        try t.expectEqual(mac_a, k.use(0, addr).?);
        try t.expectEqual(if (state == .stale) .delay else state, k.find(addr).?.state);
    }
}

test "appendix C: INCOMPLETE and advertisements" {
    for ([_]bool{ false, true }) |override| {
        var c = cacheIn(.incomplete);
        try t.expect(c.advertised(0, na(false, override, mac_a)).resolved);
        try t.expectEqual(.stale, c.find(addr).?.state);
        try t.expectEqual(mac_a, c.find(addr).?.mac);
        c = cacheIn(.incomplete);
        try t.expect(c.advertised(0, na(true, override, mac_a)).resolved);
        try t.expectEqual(.reachable, c.find(addr).?.state);
        // No link-layer address: only IsRouter.
        c = cacheIn(.incomplete);
        var from_router = na(true, override, null);
        from_router.router = true;
        try t.expect(!c.advertised(0, from_router).resolved);
        try t.expectEqual(.incomplete, c.find(addr).?.state);
        try t.expect(c.find(addr).?.is_router);
    }
}

test "appendix C: known neighbors and advertisements" {
    const Row = struct { solicited: bool, override: bool, mac: ?ipv6.Mac, state: ?State, mac_after: ipv6.Mac };
    for (known) |state| for ([_]Row{
        .{ .solicited = true, .override = false, .mac = mac_a, .state = .reachable, .mac_after = mac_a },
        // Section 7.2.5 and Linux: REACHABLE falls to STALE, whether solicited or not. The
        // table has a row that says "unchanged" for unsolicited ones; the text is normative.
        .{ .solicited = true, .override = false, .mac = mac_b, .state = if (state == .reachable) .stale else null, .mac_after = mac_a },
        .{ .solicited = false, .override = false, .mac = mac_b, .state = if (state == .reachable) .stale else null, .mac_after = mac_a },
        .{ .solicited = true, .override = true, .mac = mac_a, .state = .reachable, .mac_after = mac_a },
        .{ .solicited = true, .override = true, .mac = mac_b, .state = .reachable, .mac_after = mac_b },
        .{ .solicited = false, .override = false, .mac = mac_a, .state = null, .mac_after = mac_a },
        .{ .solicited = false, .override = true, .mac = mac_a, .state = null, .mac_after = mac_a },
        .{ .solicited = false, .override = true, .mac = mac_b, .state = .stale, .mac_after = mac_b },
        // No option: a solicited one confirms (section 7.2.5 II), an unsolicited one does not.
        .{ .solicited = true, .override = false, .mac = null, .state = .reachable, .mac_after = mac_a },
        .{ .solicited = false, .override = true, .mac = null, .state = null, .mac_after = mac_a },
    }, 0..) |row, i| {
        errdefer std.debug.print("{t}, row {d}\n", .{ state, i });
        var c = cacheIn(state);
        try t.expect(!c.advertised(0, na(row.solicited, row.override, row.mac)).resolved);
        try t.expectEqual(row.state orelse state, c.find(addr).?.state);
        try t.expectEqual(row.mac_after, c.find(addr).?.mac);
    };
    // For someone not in the cache: nothing (section 7.2.5).
    var c: Cache = .{};
    _ = c.advertised(0, na(true, true, mac_a));
    try t.expectEqual(null, c.find(addr));
}

test "appendix C: solicitations, advertisements of routers, redirects" {
    var c: Cache = .{};
    try t.expect(!c.learn(0, addr, mac_a));
    try t.expectEqual(.stale, c.find(addr).?.state);
    try t.expect(!c.find(addr).?.is_router);
    c = cacheIn(.incomplete);
    try t.expect(c.learn(0, addr, mac_a));
    try t.expectEqual(.stale, c.find(addr).?.state);
    for (known) |state| {
        c = cacheIn(state);
        _ = c.learn(0, addr, mac_a);
        try t.expectEqual(state, c.find(addr).?.state);
        _ = c.learn(0, addr, mac_b);
        try t.expectEqual(.stale, c.find(addr).?.state);
        try t.expectEqual(mac_b, c.find(addr).?.mac);
    }
}

test "appendix C: upper-layer confirmation" {
    for (known) |state| {
        var c = cacheIn(state);
        c.confirm(0, addr);
        try t.expectEqual(.reachable, c.find(addr).?.state);
    }
    var c = cacheIn(.incomplete);
    c.confirm(0, addr);
    try t.expectEqual(.incomplete, c.find(addr).?.state);
}

test "appendix C: timeouts" {
    // INCOMPLETE: three multicast solicitations, RetransTimer apart, then failure.
    var c = cacheIn(.incomplete);
    for ([_]u64{ 0, 1000, 2000 }) |at| {
        if (at != 0) try t.expectEqual(null, c.poll(at - 1));
        try t.expectEqual(null, c.poll(at).?.solicit.mac);
        try t.expectEqual(at + 1000, c.nextDeadline().?);
    }
    try t.expectEqual(null, c.poll(2999));
    try t.expect(c.poll(3000).?.failed.eql(addr));
    try t.expectEqual(null, c.find(addr));

    // REACHABLE to STALE after ReachableTime, seen when a packet is sent.
    c = cacheIn(.reachable);
    _ = c.use(c.reachable_ms - 1, addr);
    try t.expectEqual(.reachable, c.find(addr).?.state);
    _ = c.use(c.reachable_ms, addr);
    try t.expectEqual(.delay, c.find(addr).?.state);

    // DELAY for 5 seconds, then three unicast probes, then gone.
    c = cacheIn(.delay);
    try t.expectEqual(null, c.poll(4999));
    for ([_]u64{ 5000, 6000, 7000 }) |at| {
        try t.expectEqual(mac_a, c.poll(at).?.solicit.mac.?);
        try t.expectEqual(null, c.poll(at + 999));
        try t.expectEqual(.probe, c.find(addr).?.state);
    }
    try t.expect(c.poll(8000).?.failed.eql(addr));
    // STALE waits for ever without traffic.
    c = cacheIn(.stale);
    try t.expectEqual(null, c.nextDeadline());
    try t.expectEqual(null, c.poll(1 << 40));
}

test "a full table drops hosts before routers and unconfirmed before confirmed" {
    var c: Cache = .{};
    const names = [_]ipv6.Address{ ip("fe80::1"), ip("fe80::2"), ip("fe80::3"), ip("fe80::4") };
    for (names, 0..) |a, i| _ = c.learn(i, a, mac_a);
    c.find(names[0]).?.is_router = true;
    c.confirm(5, names[1]);
    // An attacker fills the link with new neighbors.
    for (0..100) |i| _ = c.learn(10 + i, ip("fe80::bad").withInterfaceId(@splat(@intCast(i + 100))), mac_b);
    try t.expect(c.find(names[0]) != null and c.find(names[1]) != null);
    try t.expect(c.find(names[2]) == null and c.find(names[3]) == null);
}
