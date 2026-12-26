//! Tests of the client core. Where the expected values come from is said per test and in
//! ANCHORS.md.

const std = @import("std");
const zntp = @import("zntp");
const time = zntp.time;
const packet = zntp.packet;
const Timestamp = time.Timestamp;
const sim = @import("sim.zig");
const testing = std.testing;

test {
    _ = @import("nts_tests.zig");
}

const s_ns = time.ns_per_s;
const minute = 60 * s_ns;
const hour = 60 * minute;

// ---- eras ----

test "RFC 5905 figure 4: eras of historic dates" {
    // MJD, era, era offset. Three rows of the figure are left out because they contradict
    // its other rows (and arithmetic): 1 Jan -1, 1 Jan 0 and 1 Jan 1.
    const rows = [_][3]i64{
        .{ -2_400_001, -49, 1_795_583_104 },
        .{ -100_851, -3, 2_873_647_488 },
        .{ -100_840, -3, 2_874_597_888 },
        .{ 15_019, -1, 4_294_880_896 },
        .{ 15_020, 0, 0 },
        .{ 40_587, 0, 2_208_988_800 },
        .{ 41_317, 0, 2_272_060_800 },
        .{ 51_543, 0, 3_155_587_200 },
        .{ 64_731, 1, 63_104 },
    };
    for (rows) |r| {
        const unix = (r[0] - 40_587) * 86_400;
        const e = Timestamp.eraOf(unix);
        try testing.expectEqual(r[1], e.era);
        try testing.expectEqual(r[2], e.offset);
    }
}

test "timestamps after 7 February 2036 resolve into era 1, whatever the local clock says" {
    const floor = time.default_floor;
    // RFC 5905 figure 4: 8 Feb 2036 is era 1, offset 63,104; MJD 64,731.
    const feb8 = (64_731 - 40_587) * 86_400;
    try testing.expectEqual(@as(?i64, feb8 * s_ns), (Timestamp{ .raw = 63_104 << 32 }).toUnix(floor));
    // The last second of era 0 and the first of era 1 are one second apart.
    const last = (Timestamp{ .raw = 0xFFFF_FFFF << 32 }).toUnix(floor).?;
    const first = (Timestamp{ .raw = 1 }).toUnix(floor).?;
    try testing.expectEqual(@as(i64, s_ns), first - last);
    // Half a second is half a second.
    try testing.expectEqual(@as(i64, 500_000_000), (Timestamp{ .raw = 0x8000_0000 }).toUnix(floor).? - first);
}

test "a time before the floor is refused, not read as 136 years later" {
    const floor = time.default_floor;
    try testing.expect(Timestamp.fromUnix((floor - 1) * s_ns).toUnix(floor) == null);
    try testing.expectEqual(@as(?i64, floor * s_ns), Timestamp.fromUnix(floor * s_ns).toUnix(floor));
    const last = floor + time.window_seconds - 1;
    try testing.expectEqual(@as(?i64, last * s_ns), Timestamp.fromUnix(last * s_ns).toUnix(floor));
    try testing.expect(Timestamp.fromUnix((last + 1) * s_ns).toUnix(floor) == null);
}

// ---- chrony's packets and answers ----

const chrony = @embedFile("chrony.txt");

test "an answer from chronyd: header, origin check and offset" {
    var lines = std.mem.tokenizeScalar(u8, chrony, '\n');
    const line = while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "packet ")) break l;
    } else return error.NoVector;
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    _ = words.next();
    var request: [48]u8 = undefined;
    var answer: [48]u8 = undefined;
    _ = try std.fmt.hexToBytes(&request, words.next().?);
    _ = try std.fmt.hexToBytes(&answer, words.next().?);
    const t1 = try std.fmt.parseInt(i64, words.next().?, 10);
    const t4 = try std.fmt.parseInt(i64, words.next().?, 10);

    // What chronyd answered is byte for byte what zntp sends for this nonce.
    var ours: [48]u8 = undefined;
    packet.Header.request(0x0123456789abcdef).encode(&ours);
    try testing.expectEqualSlices(u8, &request, &ours);

    const h = packet.Header.decode(&answer);
    try testing.expectEqual(packet.Mode.server, h.mode);
    try testing.expectEqual(@as(u3, 4), h.version);
    try testing.expectEqual(@as(u8, 5), h.stratum); // "local stratum 5" in its configuration
    try testing.expectEqualSlices(u8, &.{ 127, 127, 1, 1 }, &h.reference_id);
    try testing.expectEqual(@as(u64, 0x0123456789abcdef), h.origin.raw);
    var again: [48]u8 = undefined;
    h.encode(&again);
    try testing.expectEqualSlices(u8, &answer, &again);

    // Server and client shared one clock, so the offset must be inside the round trip.
    var c = try zntp.Client.init(.{ .floor = 1_700_000_000 });
    _ = try c.add(0, false);
    var prng = std.Random.DefaultPrng.init(1);
    _ = c.next(0, prng.random()).?;
    c.sources[0].nonce = 0x0123456789abcdef;
    c.sent(0, t1);
    try testing.expectEqual(zntp.client.Outcome.sample, c.receive(0, &answer, t4, false));
    const e = c.sources[0].filter.evaluate(t4, 0, 0, 1e-9).?;
    try testing.expect(@abs(e.server_minus_raw) <= @divFloor(t4 - t1, 2) + 1);
    try testing.expect(e.delay <= time.toSeconds(t4 - t1));
}

test "selection agrees with chronyd on who has the majority and what the time is" {
    var lines = std.mem.tokenizeScalar(u8, chrony, '\n');
    var seen: usize = 0;
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next().?, "select")) continue;
        const name = words.next().?;
        const need = try std.fmt.parseInt(usize, words.next().?, 10);
        var list: [16]zntp.select.Candidate = undefined;
        var n: usize = 0;
        var clocks = std.mem.tokenizeScalar(u8, words.next().?, ',');
        while (clocks.next()) |clock| : (n += 1) {
            var parts = std.mem.splitScalar(u8, clock, ':');
            list[n] = .{
                .id = n,
                .offset = try std.fmt.parseFloat(f64, parts.next().?),
                .distance = try std.fmt.parseFloat(f64, parts.next().?),
                .jitter = 1e-6,
                .stratum = 1,
            };
        }
        const expected = words.next().?;
        errdefer std.debug.print("scenario {s}\n", .{name});
        const got = zntp.select.select(list[0..n], need);
        if (std.mem.eql(u8, expected, "none")) {
            try testing.expect(got == null);
        } else {
            // Both average the majority, with different weights: they agree within the
            // majority's spread.
            try testing.expectApproxEqAbs(try std.fmt.parseFloat(f64, expected), got.?.offset, 0.01);
        }
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 9), seen);
}

test "RFC 5905 section 11.2.1: the interval contains the midpoint of every truechimer" {
    // All three overlap in [0.8, 1.2], but two of the midpoints lie outside it. Assuming one
    // falseticker, any two overlap in [-0.2, 2.2], which holds all three midpoints.
    var list: [3]zntp.select.Candidate = undefined;
    for (&list, 0..) |*c, i| c.* = .{ .id = i, .offset = @floatFromInt(i), .distance = 1.2, .jitter = 1e-6, .stratum = 1 };
    const r = zntp.select.intersect(&list).?;
    try testing.expectApproxEqAbs(@as(f64, -0.2), r[0], 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 2.2), r[1], 1e-12);
    try testing.expectEqual(@as(u16, 7), zntp.select.select(&list, 3).?.truechimers);
}

// ---- the clock filter, against the statements in RFC 5905 §10 ----

test "RFC 5905 section 10: dispersion of an empty, filling and full filter" {
    var f: zntp.filter.Filter = .{};
    var last: f64 = 16;
    for (0..8) |i| {
        f.push(.{ .at = 0, .server_minus_raw = 0, .delay = 0.01, .dispersion = 0.001 });
        const e = f.evaluate(0, 0, 0, 1e-6).?;
        // "each time a valid tuple is shifted into the register, the dispersion drops by a
        // little less than half"
        if (i < 4) try testing.expect(e.dispersion < 0.52 * last and e.dispersion > 0.47 * last);
        // "after the fourth valid packet the dispersion is usually a little less than 1 s"
        if (i == 3) try testing.expect(e.dispersion < 1 and e.dispersion > 0.9);
        last = e.dispersion;
    }
}

test "the filter takes the sample with the shortest round trip, and jitter around it" {
    var f: zntp.filter.Filter = .{};
    f.push(.{ .at = 0, .server_minus_raw = 9_000_000, .delay = 0.05, .dispersion = 0 });
    f.push(.{ .at = 1, .server_minus_raw = 1_000_000, .delay = 0.01, .dispersion = 0 });
    f.push(.{ .at = 2, .server_minus_raw = 5_000_000, .delay = 0.03, .dispersion = 0 });
    const e = f.evaluate(2, 0, 0, 1e-6).?;
    try testing.expectEqual(@as(i64, 1_000_000), e.server_minus_raw);
    // sqrt(((9-1)^2 + (5-1)^2) / (3-1)) ms, RFC 5905 §10's formula by hand.
    try testing.expectApproxEqAbs(@sqrt(@as(f64, 40)) * 1e-3, e.jitter, 1e-9);
}

test "error bounds of an old sample grow by 15 ppm" {
    var f: zntp.filter.Filter = .{};
    for (0..8) |_| f.push(.{ .at = 0, .server_minus_raw = 0, .delay = 0.01, .dispersion = 0 });
    const now = f.evaluate(0, 0, 0, 1e-6).?.dispersion;
    const later = f.evaluate(1000 * s_ns, 0, 0, 1e-6).?.dispersion;
    try testing.expectApproxEqRel(@as(f64, 0.015 * 255.0 / 256.0), later - now, 1e-6);
}

// ---- on-wire checks ----

const Wire = struct {
    client: zntp.Client,
    nonce: u64,
    prng: std.Random.DefaultPrng,

    const truth: i64 = (time.default_floor + 1000) * s_ns;

    fn init() !Wire {
        var w: Wire = .{ .client = try .init(.{}), .nonce = 0, .prng = .init(7) };
        _ = try w.client.add(0, false);
        w.send(0);
        return w;
    }
    fn send(w: *Wire, at: i64) void {
        const r = w.client.next(at, w.prng.random()).?;
        w.nonce = packet.Header.decode(&r.header).transmit.raw;
    }
    fn answer(w: *const Wire) packet.Header {
        return .{
            .leap = 0,
            .version = 4,
            .mode = .server,
            .stratum = 2,
            .poll = 6,
            .precision = -20,
            .root_delay = 0,
            .root_dispersion = 0,
            .reference_id = .{ 1, 2, 3, 4 },
            .reference = .fromUnix(truth - s_ns),
            .origin = .{ .raw = w.nonce },
            .receive = .fromUnix(truth),
            .transmit = .fromUnix(truth + 1000),
        };
    }
    fn give(w: *Wire, h: packet.Header, at: i64) zntp.client.Outcome {
        var b: [48]u8 = undefined;
        h.encode(&b);
        return w.client.receive(0, &b, at, false);
    }
};

const ms = std.time.ns_per_ms;

test "a good answer is taken once" {
    var w = try Wire.init();
    try testing.expectEqual(.sample, w.give(w.answer(), 10 * ms));
    try testing.expectEqual(.ignored_no_request, w.give(w.answer(), 11 * ms));
}

test "an answer with the wrong origin is ignored and the real one still counts" {
    var w = try Wire.init();
    var h = w.answer();
    h.origin.raw ^= 1;
    try testing.expectEqual(.ignored_wrong_origin, w.give(h, 5 * ms));
    h.origin.raw = 0;
    try testing.expectEqual(.ignored_wrong_origin, w.give(h, 5 * ms));
    try testing.expectEqual(.sample, w.give(w.answer(), 10 * ms));
}

test "a server that loses its own source, or gets another address, starts from nothing" {
    var w = try Wire.init();
    try testing.expectEqual(.sample, w.give(w.answer(), 10 * ms));
    w.send(3 * s_ns);
    try testing.expectEqual(.sample, w.give(w.answer(), 3 * s_ns + 10 * ms));
    const now = 3 * s_ns + 20 * ms;
    var moved = w.client;
    moved.sources[0].authenticated = true;
    moved.restart(0, now);
    try testing.expect(moved.sources[0].filter.newest() == null);
    try testing.expectEqual(0, moved.sources[0].reach);
    try testing.expect(moved.sources[0].authenticated);

    w.send(6 * s_ns);
    var h = w.answer();
    h.leap = 3;
    try testing.expectEqual(.rejected_unsynchronized, w.give(h, 6 * s_ns + 10 * ms));
    try testing.expectEqual(3, w.client.sources[0].leap);
}

test "a server cannot excuse a wrong hold time with a coarse clock" {
    var w = try Wire.init();
    var h = w.answer();
    h.precision = 20;
    h.transmit = .fromUnix(Wire.truth + 100 * s_ns);
    try testing.expectEqual(.rejected_timestamps, w.give(h, 10 * ms));
}

test "a forged kiss-o'-death with the wrong origin does nothing" {
    var w = try Wire.init();
    var h = w.answer();
    h.stratum = 0;
    h.reference_id = "DENY".*;
    h.origin.raw +%= 1;
    try testing.expectEqual(.ignored_wrong_origin, w.give(h, 5 * ms));
    try testing.expectEqual(.active, w.client.sources[0].state);
}

test "packets that are not version 4 server answers are ignored" {
    var w = try Wire.init();
    var h = w.answer();
    h.mode = .broadcast;
    try testing.expectEqual(.ignored_malformed, w.give(h, 5 * ms));
    h = w.answer();
    h.version = 3;
    try testing.expectEqual(.ignored_malformed, w.give(h, 5 * ms));
    try testing.expectEqual(.ignored_malformed, w.client.receive(0, &([_]u8{0x24} ++ @as([46]u8, @splat(0))), 5 * ms, false));
}

test "answers no time may be taken from" {
    const Case = struct { want: zntp.client.Outcome, edit: *const fn (*packet.Header) void };
    const cases = [_]Case{
        .{ .want = .rejected_unsynchronized, .edit = struct {
            fn f(h: *packet.Header) void {
                h.leap = 3;
            }
        }.f },
        .{ .want = .rejected_unsynchronized, .edit = struct {
            fn f(h: *packet.Header) void {
                h.stratum = 16;
            }
        }.f },
        .{ .want = .rejected_timestamps, .edit = struct {
            fn f(h: *packet.Header) void {
                h.transmit.raw = 0;
            }
        }.f },
        .{ .want = .rejected_timestamps, .edit = struct {
            fn f(h: *packet.Header) void {
                h.receive.raw = 0;
                h.transmit.raw = 0;
                h.reference.raw = 0;
            }
        }.f },
        .{ .want = .rejected_timestamps, .edit = struct {
            fn f(h: *packet.Header) void {
                h.receive = .fromUnix(Wire.truth + s_ns);
            }
        }.f },
        .{ .want = .rejected_timestamps, .edit = struct {
            fn f(h: *packet.Header) void {
                h.transmit = .fromUnix(Wire.truth + 11 * ms);
            }
        }.f },
        .{ .want = .rejected_timestamps, .edit = struct {
            fn f(h: *packet.Header) void {
                h.reference = .fromUnix(Wire.truth + s_ns);
            }
        }.f },
        .{ .want = .rejected_distance, .edit = struct {
            fn f(h: *packet.Header) void {
                h.root_dispersion = 16 << 16;
            }
        }.f },
        .{ .want = .rejected_before_floor, .edit = struct {
            fn f(h: *packet.Header) void {
                h.receive = .fromUnix(0);
                h.transmit = .fromUnix(1000);
            }
        }.f },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var w = try Wire.init();
        var h = w.answer();
        case.edit(&h);
        try testing.expectEqual(case.want, w.give(h, 10 * ms));
        try testing.expectEqual(@as(u64, 0), w.client.sources[0].samples);
    }
}

test "requests carry nothing but a fresh random nonce" {
    var w = try Wire.init();
    var seen: [8]u64 = undefined;
    seen[0] = w.nonce;
    for (seen[1..], 1..) |*n, i| {
        w.send(@as(i64, @intCast(i)) * 1100 * s_ns);
        n.* = w.nonce;
        for (seen[0..i]) |old| try testing.expect(old != n.*);
    }
    const r = w.client.next(100_000 * s_ns, w.prng.random()).?;
    try testing.expectEqual(@as(u8, 0x23), r.header[0]);
    for (r.header[1..40]) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "RATE lengthens the interval every time and stops the burst; DENY and RSTR end it" {
    var w = try Wire.init();
    var poll = w.client.sources[0].poll;
    var at: i64 = 0;
    for (0..3) |_| {
        var h = w.answer();
        h.stratum = 0;
        h.reference_id = "RATE".*;
        try testing.expectEqual(.kiss_rate, w.give(h, at + 10 * ms));
        const s = w.client.sources[0];
        try testing.expect(s.poll > poll);
        try testing.expect(s.next_at - s.sent_at >= (@as(i64, 1) << s.poll) * s_ns);
        poll = s.poll;
        at = s.next_at;
        w.send(at);
    }
    try testing.expectEqual(.sample, w.give(w.answer(), at + 10 * ms));
    try testing.expectEqual(poll, w.client.sources[0].poll);
    w.client.setPoll(6);
    try testing.expectEqual(poll, w.client.sources[0].poll);

    for ([_]*const [4]u8{ "DENY", "RSTR" }) |code| {
        var d = try Wire.init();
        var h = d.answer();
        h.stratum = 0;
        h.reference_id = code.*;
        try testing.expectEqual(.kiss_denied, d.give(h, 10 * ms));
        try testing.expectEqual(@as(?i64, null), d.client.nextWake());
        try testing.expect(d.client.next(1 << 60, d.prng.random()) == null);
    }
}

test "what a server said before it refused us does not count" {
    var servers: [1]sim.Server = @splat(.{});
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 1);
    s.run(minute);
    try testing.expect(s.client.estimate(s.raw) != null);
    servers[0].behaviour = .{ .kiss = "DENY" };
    s.run(10 * minute);
    try testing.expect(s.client.estimate(s.raw) == null);
    try testing.expect(s.client.correction(s.raw, 0) == null);
}

// ---- whole system, simulated ----

const truth0: i64 = (time.default_floor + 40 * 86_400) * s_ns;

fn within(x: i64, limit: i64) !void {
    if (@abs(x) > limit) {
        std.debug.print("error {d} ns, limit {d} ns\n", .{ x, limit });
        return error.ClockWrong;
    }
}

test "boot with a clock at 1970: one step, then the right time" {
    for (0..20) |seed| {
        var servers: [4]sim.Server = @splat(.{});
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, seed);
        s.run(30 * s_ns);
        try testing.expectEqual(@as(u32, 1), s.steps);
        try within(s.wallError(), 2 * ms);
    }
}

test "a raw clock that loses ticks still gets the year right" {
    // Measured in an emulated Zigix: over a third of the time lost while busy booting, 1.2 %
    // afterwards.
    for ([_]f64{ 0.012, 0.1, 0.5, -0.3 }) |later| for ([_]u8{ 0, 20 }) |loss| for ([_]bool{ true, false }) |step_only| {
        var servers: [5]sim.Server = @splat(.{ .loss = loss });
        servers[4].behaviour = .silent;
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{ .step_only = step_only }, 5);
        s.drift = 0.6;
        // A sixth, whose name has no address yet.
        _ = try s.client.add(zntp.client.never, false);
        s.run(20 * s_ns);
        errdefer std.debug.print("later {d} loss {d}: {d} steps, off by {d} s\n", .{ later, loss, s.steps, time.toSeconds(s.wallError()) });
        try testing.expect(s.steps > 0);
        try within(s.wallError(), 20 * s_ns);
        s.setDrift(later);
        s.run(30 * minute);
        try within(s.wallError(), hour);
    };
}

test "a rough estimate needs a majority, the end of the burst and an error far beyond its bound" {
    // Two liars of four, a year apart from the truth.
    var servers: [4]sim.Server = .{ .{}, .{}, .{ .behaviour = .{ .liar = 365 * 24 * hour } }, .{ .behaviour = .{ .liar = 365 * 24 * hour } } };
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 6);
    s.drift = 0.6;
    s.run(30 * minute);
    try testing.expectEqual(@as(u32, 0), s.steps);

    var honest: [4]sim.Server = @splat(.{});
    // Almost right when the burst ends, 6.3 seconds in.
    s = try sim.Sim.init(&honest, truth0, truth0 + 3780 * ms, .{}, .{}, 7);
    s.drift = 0.6;
    s.run(8 * s_ns);
    try testing.expectEqual(@as(u32, 0), s.steps);

    s = try sim.Sim.init(&honest, truth0, 0, .{}, .{}, 8);
    s.drift = 0.6;
    s.run(1 * s_ns);
    try testing.expectEqual(@as(u32, 0), s.steps);
}

test "after a rough step the first good estimate still steps" {
    var servers: [4]sim.Server = @splat(.{});
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 9);
    s.drift = 0.6;
    s.run(7 * s_ns);
    try testing.expectEqual(@as(u32, 1), s.steps);
    s.run(10 * s_ns);
    s.setDrift(0);
    try testing.expect(@abs(s.wallError()) > s_ns);
    s.run(20 * minute);
    try testing.expectEqual(@as(u32, 2), s.steps);
    try within(s.wallError(), 5 * ms);
}

test "one lying server of four, by a second or by twenty years, moves nothing" {
    for ([_]i64{ s_ns, -s_ns, 20 * 365 * 86_400 * s_ns, 300 * ms }) |lie| for (0..4) |who| {
        var servers: [4]sim.Server = @splat(.{});
        servers[who].behaviour = .{ .liar = lie };
        servers[who].out = 1 * ms; // the liar is also the closest
        servers[who].back = 1 * ms;
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, who);
        s.run(2 * hour);
        try testing.expectEqual(@as(u32, 1), s.steps);
        try within(s.wallError(), 3 * ms);
    };
}

test "two colluding liars of four: no majority, the clock is left alone" {
    var servers: [4]sim.Server = @splat(.{});
    servers[0].behaviour = .{ .liar = 100 * s_ns };
    servers[2].behaviour = .{ .liar = 100 * s_ns };
    var s = try sim.Sim.init(&servers, truth0, 12345 * s_ns, .{}, .{}, 3);
    s.run(2 * hour);
    try testing.expectEqual(@as(u32, 0), s.steps);
    try testing.expectEqual(@as(i64, 12345 * s_ns), s.wall_offset);
}

test "silencing the honest servers does not hand the clock to two liars" {
    var servers: [4]sim.Server = @splat(.{});
    servers[0].behaviour = .{ .liar = 100 * s_ns };
    servers[1].behaviour = .{ .liar = 100 * s_ns };
    servers[2].behaviour = .silent;
    servers[3].behaviour = .{ .kiss = "DENY" };
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 4);
    s.run(2 * hour);
    try testing.expectEqual(@as(u32, 0), s.steps);
    try testing.expect(servers[3].requests == 1);
}

test "after boot a majority that turns absurd is refused" {
    var servers: [4]sim.Server = @splat(.{});
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 5);
    s.run(10 * minute);
    try testing.expectEqual(@as(u32, 1), s.steps);
    for (servers[0..3]) |*v| v.behaviour = .{ .liar = 86_400 * s_ns };
    s.run(6 * hour);
    try testing.expectEqual(@as(u32, 1), s.steps);
    try testing.expect(s.refusals > 0);
    try within(s.wallError(), 100 * ms);
}

test "a 50 ppm oscillator is learnt, and the clock is slewed, never stepped again" {
    for ([_]f64{ 50e-6, -50e-6 }) |drift| {
        var servers: [4]sim.Server = @splat(.{});
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 6);
        s.drift = drift;
        s.run(12 * hour);
        try testing.expectEqual(@as(u32, 1), s.steps);
        try testing.expectApproxEqAbs(drift, s.wall_frequency, 1e-6);
        try within(s.wallError(), 2 * ms);
        try testing.expect(s.client.poll > 6);
    }
}

test "before the oscillator's error is known the clock follows fresh samples" {
    // So much noise that the error is not known for hours, and one quick answer now and then.
    for (0..20) |seed| {
        var servers: [3]sim.Server = @splat(.{ .out = 20 * ms, .back = 20 * ms, .noise = 40 * ms });
        var s = try sim.Sim.init(&servers, truth0, truth0, .{}, .{}, seed);
        s.drift = 100e-6;
        for (1..60) |k| {
            s.run(@as(i64, @intCast(k)) * 5 * minute);
            errdefer std.debug.print("seed {d} after {d} min, frequency {d}\n", .{ seed, k * 5, s.client.frequency });
            try within(s.wallError(), 250 * ms);
        }
    }
}

test "an old honest answer does not vouch for a liar" {
    for (0..40) |seed| {
        var servers: [3]sim.Server = @splat(.{ .noise = 3 * ms, .loss = 40 });
        servers[seed % 3].behaviour = .{ .liar = 5 * s_ns };
        var s = try sim.Sim.init(&servers, truth0, truth0, .{}, .{ .step_only = true }, seed);
        s.drift = 65e-6;
        for (1..25) |k| {
            s.run(@as(i64, @intCast(k)) * 10 * minute);
            errdefer std.debug.print("seed {d} after {d} min\n", .{ seed, k * 10 });
            try within(s.wallError(), 500 * ms);
        }
    }
}

test "a server whose drift hides the oscillator's error does not make it known" {
    // Four of nine are wrong; the fourth drifts as the oscillator does.
    for (0..20) |seed| {
        var servers: [9]sim.Server = @splat(.{ .noise = 1 * ms, .loss = 10 });
        for (servers[0..3]) |*v| v.behaviour = .silent;
        servers[3].behaviour = .{ .ramp = -116e-6 };
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, seed);
        s.drift = 116.2e-6;
        for (1..25) |k| {
            s.run(@as(i64, @intCast(k)) * 10 * minute);
            errdefer std.debug.print("seed {d} after {d} min\n", .{ seed, k * 10 });
            try within(s.wallError(), 250 * ms);
        }
    }
}

test "where the clock can only be stepped it stays within the step threshold" {
    var servers: [4]sim.Server = @splat(.{});
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{ .step_only = true }, 6);
    s.drift = 50e-6;
    s.run(12 * hour);
    // 50 ppm for 12 h is 2.16 s, corrected 128 ms at a time.
    try testing.expect(s.steps >= 10);
    try within(s.wallError(), 200 * ms);
}

test "a third of the packets lost still synchronizes" {
    for (0..10) |seed| {
        var servers: [4]sim.Server = @splat(.{ .loss = 33 });
        var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 100 + seed);
        s.run(1 * hour);
        try testing.expectEqual(@as(u32, 1), s.steps);
        try within(s.wallError(), 5 * ms);
    }
}

test "booting across the 2036 era change" {
    // 40 s before 7 Feb 2036 06:28:16 UTC, when NTP seconds wrap.
    const wrap = (1 << 32) - time.unix_epoch_in_ntp;
    var servers: [4]sim.Server = @splat(.{});
    var s = try sim.Sim.init(&servers, (wrap - 40) * s_ns, 0, .{}, .{}, 8);
    s.run(30 * s_ns);
    try within(s.wallError(), 2 * ms);
    s.run(1 * hour);
    try testing.expectEqual(@as(u32, 1), s.steps);
    try within(s.wallError(), 3 * ms);
}

test "polling is polite" {
    var servers: [5]sim.Server = @splat(.{});
    servers[0].behaviour = .silent;
    servers[1].behaviour = .{ .kiss = "RATE" };
    servers[2].behaviour = .{ .kiss = "DENY" };
    servers[3].behaviour = .unsynchronized;
    var s = try sim.Sim.init(&servers, truth0, 0, .{}, .{}, 9);
    s.run(24 * hour);
    try testing.expect(servers[0].requests < 100);
    try testing.expect(servers[1].requests <= 11);
    try testing.expectEqual(@as(u32, 1), servers[2].requests);
    // 24 h at 64 s and the first burst.
    for (servers) |v| try testing.expect(v.requests <= 86_400 / 64 + 8);
    for (servers) |v| try testing.expect(v.first_gap >= 2 * s_ns);
}

// ---- discipline and guard ----

test "RFC 5905 section 11.2.2: the outlier goes, and a lower stratum leads" {
    var list: [4]zntp.select.Candidate = undefined;
    // All agree within their distances; the last is further from the others than they are among themselves.
    for (&list, [_]f64{ 0, 0.001, 0.002, 0.04 }, 0..) |*c, offset, i| c.* = .{ .id = i, .offset = offset, .distance = 0.1, .jitter = 1e-6, .stratum = 2 };
    const r = zntp.select.select(&list, 1).?;
    try testing.expectEqual(@as(u16, 0b1111), r.truechimers);
    try testing.expectEqual(@as(u16, 0b0111), r.survivors);

    list[0].stratum = 3;
    list[0].distance = 0.05;
    list[1].distance = 0.09;
    try testing.expectEqual(0.09, zntp.select.select(list[0..2], 1).?.distance);
}

test "a frequency is reported only when the line fits" {
    var clean: zntp.frequency.Track = .{};
    var noisy: zntp.frequency.Track = .{};
    for (0..16) |i| {
        const at = @as(i64, @intCast(i)) * 64 * s_ns;
        const v = @divExact(at, 50_000); // 20 ppm
        clean.add(at, v);
        noisy.add(at, v + (if (i % 2 == 0) @as(i64, 50) else -50) * ms);
    }
    try testing.expectApproxEqAbs(@as(f64, 20e-6), clean.fit().?.slope, 1e-9);
    try testing.expect(noisy.fit() == null);
}

test "after the first update an offset over the threshold is slewed, not stepped" {
    var d: zntp.Discipline = .init(.{});
    try testing.expectEqual(.step, d.update(500 * ms, 1e-3));
    try testing.expectEqual(.slew, d.update(500 * ms, 1e-3));
    try testing.expectEqual(.slew, d.update(-999 * s_ns, 1e-3));
    try testing.expectEqual(.refuse, d.update(1001 * s_ns, 1e-3));
    var small: zntp.Discipline = .init(.{});
    try testing.expectEqual(.slew, small.update(-100 * ms, 1e-3));
}

test "the guard: one free step, then only bounded ones, never outside the window" {
    var g: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    try testing.expect(!g.allowStep(0, 0, 0));
    try testing.expect(!g.allowStep(0, 0, (time.default_floor - 1) * s_ns));
    try testing.expect(!g.allowStep(0, 0, std.math.maxInt(i64)));
    try testing.expect(g.allowStep(0, 0, truth0));
    try testing.expect(!g.allowStep(0, truth0, truth0 + 1001 * s_ns));
    try testing.expect(g.allowStep(0, truth0, truth0 - 999 * s_ns));
    try testing.expect(!g.allowSlew(1001 * s_ns));
    try testing.expect(!g.allowSlew(std.math.minInt(i64)));
    try testing.expect(!zntp.Guard.allowFrequency(500_001));
}

test "the guard: many steps move the clock no further than one may, per hour" {
    var g: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    try testing.expect(g.allowStep(0, 0, truth0));
    var wall = truth0;
    for (0..10_000) |i| {
        const raw = @as(i64, @intCast(i)) * 100 * ms;
        if (g.allowStep(raw, wall, wall + 900 * s_ns)) wall += 900 * s_ns;
    }
    // 1000 s pass: the bound, and 1000/3600 of it again.
    try testing.expectEqual(truth0 + 900 * s_ns, wall);
    try testing.expect(!g.allowStep(1000 * s_ns, wall, wall - 900 * s_ns)); // back counts as well
    try testing.expect(g.allowStep(1000 * s_ns, wall, wall + 370 * s_ns));
    try testing.expect(!g.allowStep(1000 * s_ns, wall, wall + 10 * s_ns));
    // An hour later there is room for one more, but no more than one saved up.
    try testing.expect(g.allowStep(100 * hour, wall, wall + 1000 * s_ns));
    try testing.expect(!g.allowStep(100 * hour, wall, wall + s_ns));
    // A raw clock that goes back gives nothing.
    try testing.expect(!g.allowStep(0, wall, wall + s_ns));
}

test "the guard: a clock that was right enough to slew has no free step left" {
    var g: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    try testing.expect(!g.allowSlew(1001 * s_ns));
    try testing.expect(!g.stepped);
    try testing.expect(g.allowSlew(5 * ms));
    try testing.expect(!g.allowStep(0, truth0, truth0 + 86_400 * s_ns));
    try testing.expect(g.allowStep(0, truth0, truth0 + 5 * s_ns));
}

test "a perfect line over a few minutes is no measure of the frequency" {
    var t: zntp.frequency.Track = .{};
    for (0..16) |k| t.add(@as(i64, @intCast(k)) * 31 * s_ns, @as(i64, @intCast(k)) * 31 * 50_000);
    try testing.expect(t.fit() == null);
}

test "one server with a perfect line does not set the frequency" {
    var c = try zntp.Client.init(.{});
    for (0..3) |i| {
        _ = try c.add(0, false);
        for (0..16) |k| {
            const at = @as(i64, @intCast(k)) * 64 * s_ns;
            // Two honest ones at 20 ppm with half a millisecond of noise; one at 400 ppm without.
            const noise: i64 = if (k * (i + 3) % 5 < 2) 500_000 else 0;
            c.sources[i].track.add(at, if (i == 1) @divExact(at, 2500) else @divExact(at, 50_000) + noise);
        }
    }
    try testing.expect(c.learnFrequency(0b111));
    try testing.expectApproxEqAbs(@as(f64, 20e-6), c.frequency, 2e-6);
    try testing.expect(!c.learnFrequency(0));
    // Alone it says nothing, though the others are not known well enough yet.
    c.frequency = 0;
    try testing.expect(!c.learnFrequency(0b010));

    // Two of five, with only one honest slope known: no further than that one.
    for (0..2) |_| _ = try c.add(0, false);
    c.sources[2].track = c.sources[1].track;
    try testing.expect(c.learnFrequency(0b111));
    try testing.expectApproxEqAbs(@as(f64, 20e-6), c.frequency, 2e-6);
}

test "drift files" {
    // chrony's drift file: frequency and skew in ppm.
    try testing.expectEqual(@as(?i64, -12_345), zntp.discipline.parseDrift("           -12.345000             0.012345\n"));
    try testing.expectEqual(@as(?i64, 7), zntp.discipline.parseDrift("0.007"));
    for ([_][]const u8{ "", "x", "nan", "inf", "500.1", "-1e300" }) |bad|
        try testing.expectEqual(@as(?i64, null), zntp.discipline.parseDrift(bad));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("-0.007\n", try zntp.discipline.formatDrift(&buf, -7));
    try testing.expectEqualStrings("12.345\n", try zntp.discipline.formatDrift(&buf, 12_345));
}

// ---- the privileged process ----

const FakeClock = struct {
    wall_ns: i64 = 0,
    raw_ns: i64 = 5 * s_ns,
    slewed: i64 = 0,
    ppb: i64 = 0,
    saved: ?i64 = null,
    writes: usize = 0,

    /// Every call from number `held_from` on, `held_calls` of them, starts this much late.
    held_ns: i64 = 0,
    held_from: usize = 0,
    held_calls: usize = 0,
    calls: usize = 0,
    synchronized: usize = 0,

    fn call(c: *FakeClock) void {
        if (c.calls >= c.held_from and c.calls - c.held_from < c.held_calls) {
            c.raw_ns += c.held_ns;
            c.wall_ns += c.held_ns;
        }
        c.calls += 1;
    }
    pub fn raw(c: *FakeClock) i64 {
        c.call();
        return c.raw_ns;
    }
    pub fn wall(c: *FakeClock) i64 {
        c.call();
        return c.wall_ns;
    }
    pub fn set(c: *FakeClock, unix_ns: i64) zntp.keeper.ClockError!void {
        c.call();
        c.wall_ns = unix_ns;
        c.writes += 1;
    }
    pub fn markSynchronized(c: *FakeClock) void {
        c.synchronized += 1;
    }
    pub fn slew(c: *FakeClock, delta: i64) zntp.keeper.ClockError!void {
        c.slewed = delta;
        c.writes += 1;
    }
    pub fn setFrequency(c: *FakeClock, ppb: i64) zntp.keeper.ClockError!void {
        c.ppb = ppb;
        c.writes += 1;
    }
    pub fn saveDrift(c: *FakeClock, ppb: i64) zntp.keeper.ClockError!void {
        c.saved = ppb;
        c.writes += 1;
    }
};

test "the clock process does what it is asked within its bounds and nothing else" {
    var guard: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    var clock: FakeClock = .{};
    const ask = struct {
        fn f(g: *zntp.Guard, c: *FakeClock, op: zntp.keeper.Op, value: i64) zntp.keeper.Status {
            return zntp.keeper.handle(g, c, .{ .op = @intFromEnum(op), .value = value });
        }
    }.f;
    try testing.expectEqual(.refused, ask(&guard, &clock, .step, 0));
    try testing.expectEqual(.done, ask(&guard, &clock, .step, truth0));
    try testing.expectEqual(truth0 + 5 * s_ns, clock.wall_ns);
    try testing.expectEqual(.refused, ask(&guard, &clock, .step, truth0 + 86_400 * s_ns));
    try testing.expectEqual(.done, ask(&guard, &clock, .slew, -3 * ms));
    try testing.expectEqual(@as(i64, -3 * ms), clock.slewed);
    try testing.expectEqual(.done, ask(&guard, &clock, .frequency, -12_345));
    try testing.expectEqual(.done, ask(&guard, &clock, .save_drift, 77));
    try testing.expectEqual(@as(?i64, 77), clock.saved);

    const before = clock;
    try testing.expectEqual(@as(usize, 2), clock.synchronized);
    try testing.expectEqual(.refused, ask(&guard, &clock, .slew, std.math.minInt(i64)));
    try testing.expectEqual(.refused, ask(&guard, &clock, .frequency, 500_001));
    try testing.expectEqual(.refused, ask(&guard, &clock, .save_drift, std.math.minInt(i64)));
    var prng = std.Random.DefaultPrng.init(3);
    for (0..1000) |_| {
        const op = prng.random().int(u64);
        if (op >= 1 and op <= 4) continue;
        const r: zntp.keeper.Request = .{ .op = op, .value = prng.random().int(i64) };
        try testing.expectEqual(.refused, zntp.keeper.handle(&guard, &clock, r));
    }
    try testing.expectEqual(before, clock);
}

// ---- a program that is held up ----

fn stepRequest(unix_minus_raw: i64) zntp.keeper.Request {
    return .{ .op = @intFromEnum(zntp.keeper.Op.step), .value = unix_minus_raw };
}

test "held up between any two calls, a right clock is not called wrong" {
    for ([_]i64{ 1, 3 * ms, 1570 * ms, 60 * s_ns }) |pause| for (1..4) |calls| for (0..12) |from| {
        var c: FakeClock = .{ .wall_ns = truth0 + 5 * s_ns, .held_ns = pause, .held_from = from, .held_calls = calls };
        // Once in peace is enough; a pause that ends the attempts must give no reading.
        const r = zntp.clock.compare(&c) orelse {
            try testing.expect(pause > zntp.clock.enough);
            continue;
        };
        try testing.expect(@abs(r.wall_minus_raw - truth0) <= r.within);
        try testing.expect(r.within <= zntp.clock.enough);
    };
}

test "held up between any two calls, a step ends at the right time" {
    for ([_]i64{ 3 * ms, 40 * ms, 700 * ms, 1570 * ms }) |pause| for (1..4) |calls| for (0..16) |from| {
        var guard: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
        var c: FakeClock = .{ .wall_ns = truth0, .held_ns = pause, .held_from = from, .held_calls = calls };
        // 2 s slow, as at boot.
        const status = zntp.keeper.handle(&guard, &c, stepRequest(truth0 - 3 * s_ns));
        const wrong = @abs(c.wall_ns - c.raw_ns - (truth0 - 3 * s_ns));
        switch (status) {
            .done => try testing.expect(wrong <= 2 * zntp.clock.close),
            // Never touched, and the guard's free step is still there.
            .held_up => {
                try testing.expectEqual(@as(usize, 0), c.writes);
                try testing.expect(!guard.stepped);
            },
            else => return error.TestUnexpectedResult,
        }
    };
}

test "held up in every call, the clock is left alone" {
    var guard: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    var c: FakeClock = .{ .wall_ns = truth0, .held_ns = 1570 * ms, .held_calls = std.math.maxInt(usize) };
    try testing.expect(zntp.clock.compare(&c) == null);
    try testing.expectEqual(.held_up, zntp.keeper.handle(&guard, &c, stepRequest(truth0)));
    try testing.expectEqual(@as(usize, 0), c.writes + c.synchronized);
}

test "held up from the moment the clock is set on: not done, and not marked right" {
    var guard: zntp.Guard = .{ .floor = time.default_floor, .sanity_bound = 1000 * s_ns };
    var c: FakeClock = .{ .wall_ns = truth0, .held_ns = 1570 * ms, .held_from = 5, .held_calls = std.math.maxInt(usize) };
    try testing.expectEqual(.held_up, zntp.keeper.handle(&guard, &c, stepRequest(truth0)));
    try testing.expect(c.writes > 0);
    try testing.expectEqual(@as(usize, 0), c.synchronized);
}

test "clocks that move in ticks of 10 ms can be read and set" {
    const Ticks = struct {
        ns: i64 = 0,
        offset: i64 = 0,
        const tick = 10 * ms;
        fn now(c: *@This()) i64 {
            c.ns += 300_000;
            return c.ns;
        }
        pub fn raw(c: *@This()) i64 {
            return @divFloor(c.now(), tick) * tick;
        }
        // Half a tick apart from the raw one.
        pub fn wall(c: *@This()) i64 {
            return @divFloor(c.now() + tick / 2, tick) * tick + c.offset;
        }
        pub fn set(c: *@This(), unix_ns: i64) error{}!void {
            c.offset = unix_ns - @divFloor(c.now() + tick / 2, tick) * tick;
        }
    };
    var c: Ticks = .{};
    try testing.expect(zntp.clock.compare(&c) != null);
    try zntp.clock.set(&c, truth0);
    try testing.expect(@abs(c.offset - truth0) <= 2 * Ticks.tick);
}

test "no second step before something was measured after the first" {
    var d: zntp.Discipline = .init(.{ .step_only = true });
    var e: zntp.client.Estimate = .{ .unix_minus_raw = 0, .jitter = 1e-3, .distance = 0.01, .truechimers = 7, .survivors = 3, .newest = 9 * s_ns };
    try testing.expectEqual(.step, d.act(10 * s_ns, 2 * s_ns, e));
    try testing.expectEqual(.wait, d.act(11 * s_ns, 1570 * ms, e));
    e.newest = 12 * s_ns;
    try testing.expectEqual(.step, d.act(12 * s_ns, 1570 * ms, e));
    // A first step that was not carried out is asked for again, however small.
    var first: zntp.Discipline = .init(.{});
    try testing.expectEqual(.step, first.act(10 * s_ns, 500 * ms, e));
    first.notDone();
    e.newest = 13 * s_ns;
    try testing.expectEqual(.step, first.act(13 * s_ns, 500 * ms, e));
}

// ---- configuration ----

test "configuration files" {
    var problem: zntp.config.Problem = .{};
    const c = try zntp.config.parse(
        \\# comment
        \\server time.example port 1234   # trailing comment
        \\server 2001:db8::1 nts
        \\minpoll 5
        \\maxpoll 9
        \\minsources 2
        \\maxchange 60
        \\driftfile none
        \\userid 123
        \\
    , &problem);
    try testing.expectEqual(@as(usize, 2), c.list().len);
    try testing.expectEqualStrings("time.example", c.list()[0].host);
    try testing.expectEqual(@as(u16, 1234), c.list()[0].port);
    try testing.expect(c.list()[1].nts and !c.list()[0].nts);
    try testing.expectEqual(@as(u5, 5), c.min_poll);
    try testing.expectEqual(@as(?usize, 2), c.min_agree);
    try testing.expectEqual(@as(u32, 60), c.sanity_bound);
    try testing.expectEqual(@as(?[]const u8, null), c.drift_file);
    try testing.expectEqual(@as(u32, 123), c.user_id);
    try testing.expect((try zntp.config.parse("", &problem)).list().len >= 4);
    // The example file says it holds the defaults.
    const example = try zntp.config.parse(@embedFile("zntp.conf.example"), &problem);
    const plain: zntp.config.Config = .{};
    try testing.expectEqual(plain.min_poll, example.min_poll);
    try testing.expectEqual(plain.max_poll, example.max_poll);
    try testing.expectEqual(plain.sanity_bound, example.sanity_bound);
    try testing.expectEqual(plain.user_id, example.user_id);
    try testing.expectEqualStrings(plain.drift_file.?, example.drift_file.?);

    for ([_][]const u8{
        "server",             "server a;b",             "server -x",
        "server a port 0",    "server a port 70000",    "server a prot 1",
        "minpoll 3",          "maxpoll 18",             "minpoll 9\nmaxpoll 8",
        "minsources 0",       "server a\nminsources 2", "maxchange 0",
        "driftfile relative", "userid 0",               "unknown 1",
        "minpoll 6 7",        "minpoll -6",             "server a\x00b",
    }) |bad| {
        errdefer std.debug.print("accepted: {s}\n", .{bad});
        try testing.expectError(error.BadConfig, zntp.config.parse(bad, &problem));
        try testing.expect(problem.text.len > 0 and problem.line > 0);
    }
    var many: [17 * 9]u8 = undefined;
    for (0..17) |i| @memcpy(many[i * 9 ..][0..9], "server a\n");
    try testing.expectError(error.BadConfig, zntp.config.parse(&many, &problem));
}

test "servers on the command line" {
    const parse = zntp.config.parseServer;
    try testing.expectEqual(@as(u16, 123), parse("a.example").?.port);
    try testing.expectEqual(@as(u16, 99), parse("10.0.0.1:99").?.port);
    try testing.expectEqualStrings("::1", parse("::1").?.host);
    try testing.expectEqual(@as(u16, 99), parse("[::1]:99").?.port);
    for ([_][]const u8{ "", ":1", "a:", "a:0", "a:x", "[::1", "[::1]9", "a b", "[]:1" }) |bad|
        try testing.expect(parse(bad) == null);
}

// ---- hostile input ----

fn feed(bytes: []const u8) !void {
    var w = try Wire.init();
    var b: [packet.max_datagram]u8 = undefined;
    const n = @min(bytes.len, b.len);
    @memcpy(b[0..n], bytes[0..n]);
    // Past the origin check, so that the rest of the packet is reached.
    if (n >= 32) std.mem.writeInt(u64, b[24..32], w.nonce, .big);
    _ = w.client.receive(0, b[0..n], 10 * ms, false);
    _ = w.client.estimate(10 * ms);
    _ = w.client.estimate(std.math.maxInt(i64));
    var it: packet.Fields = .{ .bytes = b[0..n], .pos = @min(n, 48) };
    var fields: usize = 0;
    while (it.next() catch null) |_| fields += 1;
    try testing.expect(fields <= packet.max_datagram / 16);
}

test "random and mutated answers never crash the client" {
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    var w = try Wire.init();
    var good: [48]u8 = undefined;
    w.answer().encode(&good);
    for (0..50_000) |i| {
        var b: [160]u8 = undefined;
        random.bytes(&b);
        if (i % 2 == 0) {
            @memcpy(b[0..48], &good);
            for (0..random.uintLessThan(usize, 6)) |_| b[random.uintLessThan(usize, 48)] = random.int(u8);
        }
        try feed(b[0..random.uintAtMost(usize, b.len)]);
    }
}

test "fuzz: answers" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const n = smith.slice(&buf);
            try feed(buf[0..n]);
            // The same bytes as changes to a good answer, which get past the first checks.
            const w = try Wire.init();
            var good: [96]u8 = @splat(0);
            w.answer().encode(good[0..48]);
            var i: usize = 0;
            while (i + 1 < n) : (i += 2) good[buf[i] % good.len] ^= buf[i + 1];
            try feed(&good);
        }
    }.one, .{});
}

test "extension fields: lengths are checked" {
    const Case = struct { bytes: []const u8, ok: bool };
    const zeros: [12]u8 = @splat(0);
    const cases = [_]Case{
        .{ .bytes = &([_]u8{ 1, 4, 0, 16 } ++ zeros), .ok = true },
        .{ .bytes = &([_]u8{ 1, 4, 0, 20 } ++ zeros), .ok = false }, // past the end
        .{ .bytes = &([_]u8{ 1, 4, 0, 15 } ++ zeros), .ok = false }, // not a multiple of 4
        .{ .bytes = &([_]u8{ 1, 4, 0, 17 } ++ zeros ++ zeros), .ok = false },
        .{ .bytes = &([_]u8{ 1, 4, 0, 12 } ++ zeros), .ok = false }, // RFC 7822: at least 16
        .{ .bytes = &([_]u8{ 1, 4, 0, 0 } ++ zeros), .ok = false },
        .{ .bytes = &.{ 1, 4 }, .ok = false },
    };
    for (cases) |case| {
        var it: packet.Fields = .{ .bytes = case.bytes, .pos = 0 };
        if (case.ok) {
            try testing.expectEqual(@as(u16, 0x0104), (try it.next()).?.type);
            try testing.expectEqual(@as(?packet.Field, null), try it.next());
        } else try testing.expectError(error.BadExtension, it.next());
    }
}
