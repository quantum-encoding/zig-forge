//! Announces and answers. The examples are those of BEP 7, 12 and 23; tools/interop.py asks
//! opentracker.

const std = @import("std");
const bt = @import("zig_bittorrent");
const tracker = bt.tracker;
const Trackers = tracker.Trackers;
const testing = std.testing;

const request: tracker.Request = .{
    .hash = "\x12\x34\x56\x78\x9a\xbc\xde\xf1\x23\x45\x67\x89\xab\xcd\xef\x12\x34\x56\x78\x9a".*,
    .peer_id = @splat('a'),
    .port = 6881,
    .uploaded = 0,
    .downloaded = 100,
    .left = 0,
    .event = .none,
    .key = 0xab,
};

fn url(buffer: []u8, base: []const u8, r: tracker.Request) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    try tracker.writeUrl(&w, base, &r);
    return w.buffered();
}

test "the question" {
    var buffer: [1000]u8 = undefined;
    // The hash is the example of the BitTorrent specification wiki, escaped as there.
    try testing.expectEqualStrings("http://t/announce?info_hash=%124Vx%9A%BC%DE%F1%23Eg%89%AB%CD%EF%124Vx%9A" ++
        "&peer_id=aaaaaaaaaaaaaaaaaaaa&port=6881&uploaded=0&downloaded=100&left=0&compact=1&numwant=100&key=000000AB", try url(&buffer, "http://t/announce", request));
    var r = request;
    r.event = .started;
    r.port = 0;
    r.tracker_id = "x&y";
    const s = try url(&buffer, "http://t/a?pass=1", r);
    try testing.expect(std.mem.startsWith(u8, s, "http://t/a?pass=1&info_hash="));
    try testing.expect(std.mem.endsWith(u8, s, "&event=started&trackerid=x%26y"));
    try testing.expect(std.mem.indexOf(u8, s, "&port=1&") != null);
}

test "which trackers are asked" {
    for ([_][]const u8{ "http://t/announce", "HTTPS://t.example:8443/x", "http://10.0.0.1/", "http://127.0.0.1:80/announce", "http://[::1]/announce.php" }) |x| try testing.expect(tracker.usable(x));
    for ([_][]const u8{
        "", "udp://t:80/announce", "wss://t/", "http:///announce", "http://t/a#b", "http://u:p@t/a", "file:///etc", "t/announce",
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x});
        try testing.expect(!tracker.usable(x));
    }
}

test "the answer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // BEP 7's example.
    const r = try tracker.parse(a, "d8:intervali1800e5:peers6:iiiipp6:peers618:iiiiiiiiiiiiiiiippe");
    try testing.expectEqual(1800, r.interval);
    try testing.expectEqual(2, r.peers.len);
    try testing.expect(bt.address.eql(r.peers[0], .{ .ip4 = .{ .bytes = "iiii".*, .port = 28784 } }));
    try testing.expect(bt.address.eql(r.peers[1], bt.address.parse("[6969:6969:6969:6969:6969:6969:6969:6969]:28784").?));
    // BEP 3's form; a name is passed over.
    const l = try tracker.parse(a, "d8:intervali5e5:peersld2:ip9:10.1.2.3 4:porti80eed2:ip8:10.1.2.34:porti80eed2:ip3:::14:porti9eed2:ip6:a.test4:porti80eeee");
    try testing.expectEqual(2, l.peers.len);
    try testing.expect(bt.address.eql(l.peers[0], bt.address.parse("10.1.2.3:80").?));
    // An IPv4 address as an IPv6 one.
    const mapped = try tracker.parse(a, "d8:intervali5e6:peers618:" ++ @as([10]u8, @splat(0)) ++ "\xff\xff\x0a\x01\x02\x03\x00\x50" ++ "e");
    try testing.expect(bt.address.eql(mapped.peers[0], bt.address.parse("10.1.2.3:80").?));
    // Nobody, port 0, everybody.
    const none = try tracker.parse(a, "d8:intervali5e5:peers18:" ++ "\x00\x00\x00\x00\x00\x50" ++ "\x0a\x00\x00\x01\x00\x00" ++ "\xff\xff\xff\xff\x00\x50" ++ "e");
    try testing.expectEqual(0, none.peers.len);

    try testing.expectError(error.Refused, tracker.parse(a, "d14:failure reason4:gonee"));
    try testing.expectEqualStrings("gone", tracker.reason(a, "d14:failure reason4:gonee"));
    try testing.expectEqualStrings("(no readable reason)", tracker.reason(a, "d14:failure reason4:\x1b[2Je"));
    for ([_][]const u8{
        "",                                  "<html>",                      "le",                                "de",
        "d5:peers0:e",                       "d8:intervali-1e5:peers0:e",   "d8:intervali5e5:peers5:aaaaae",     "d8:intervali5e6:peers617:aaaaaaaaaaaaaaaaae",
        "d8:intervali5e5:peersi1ee",         "d8:intervali5e5:peersli1eee", "d8:intervali5e5:peersld2:ip1:aeee", "d8:intervali5e5:peersld2:ip1:a4:porti70000eeee",
        "d8:intervali5e5:peers0:e trailing",
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x});
        try testing.expectError(error.InvalidResponse, tracker.parse(a, x));
    }
    const many = try a.alloc(u8, 6000);
    @memset(many, 1);
    const long = try std.fmt.allocPrint(a, "d8:intervali99999999999e5:peers6000:{s}e", .{many});
    const m = try tracker.parse(a, long);
    try testing.expectEqual(tracker.max_peers, m.peers.len);
    try testing.expectEqual(std.math.maxInt(u32), m.interval);
}

test "damaged answers" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const good = "d8:completei1e10:incompletei2e8:intervali1800e5:peersld2:ip8:10.1.2.37:peer id2:xx4:porti80eee6:peers618:iiiiiiiiiiiiiiiipp10:tracker id3:abce";
    var taken: usize = 0;
    for (0..20_000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var bytes = good.*;
        for (0..1 + r.uintLessThan(usize, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = if (r.boolean()) r.int(u8) else "0123456789:ilde"[r.uintLessThan(usize, 15)];
        const x = tracker.parse(arena.allocator(), bytes[0 .. bytes.len - r.uintLessThan(usize, 2)]) catch continue;
        for (x.peers) |p| try testing.expect(bt.address.plausible(p));
        taken += 1;
    }
    try testing.expect(taken > 1000);
}

const fine: tracker.Response = .{ .interval = 1800, .peers = &.{} };

fn urlAt(t: *const Trackers, now: u64) []const u8 {
    return t.due(now) orelse "";
}

test "BEP 12: within a tier the one that answers comes first; the next tier is for when all fail" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    var t = (try Trackers.init(arena.allocator(), &.{ &.{ "http://1/", "http://2/", "http://3/" }, &.{ "udp://x/", "http://4/" }, &.{"udp://y/"} }, prng.random())).?;
    try testing.expectEqual(2, t.tiers.len);
    // The order after shuffling, by number.
    const x, const y, const z = t.tiers[0][0..3].*;
    try testing.expectEqualStrings(x, urlAt(&t, 0));
    t.failed(0);
    try testing.expectEqualStrings(y, urlAt(&t, 0));
    try testing.expect(!t.answered(&fine, .started, 0));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ y, x, z }), t.tiers[0]);
    try testing.expectEqual(null, t.due(1_799_999));
    try testing.expectEqualStrings(y, urlAt(&t, 1_800_000));
    t.failed(0);
    try testing.expectEqualStrings(x, urlAt(&t, 1_800_000));
    t.failed(0);
    try testing.expectEqualStrings(z, urlAt(&t, 1_800_000));
    try testing.expect(t.answered(&fine, .none, 1_800_000));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ z, y, x }), t.tiers[0]);
    // All of the first, then the second, then a pause that grows.
    var now: u64 = 3_600_000;
    for ([_]u64{ 15_000, 30_000, 60_000 }) |pause| {
        for ([_][]const u8{ z, y, x, "http://4/" }) |want| {
            try testing.expectEqualStrings(want, urlAt(&t, now));
            t.failed(now);
        }
        try testing.expectEqual(null, t.due(now + pause - 1));
        now += pause;
    }
    try testing.expectEqual(null, try Trackers.init(arena.allocator(), &.{&.{"udp://x/"}}, prng.random()));
}

test "events, intervals and the name a tracker gives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    var t = (try Trackers.init(arena.allocator(), &.{ &.{"http://1/"}, &.{"http://2/"} }, prng.random())).?;
    try testing.expectEqual(tracker.Event.started, t.pending);
    // Complete before anyone was told of the start.
    t.tell(.completed, 0);
    try testing.expectEqual(tracker.Event.started, t.pending);
    _ = t.answered(&.{ .interval = 0, .peers = &.{}, .tracker_id = "me" }, .started, 0);
    try testing.expectEqual(tracker.Event.none, t.pending);
    // A tracker cannot make us call it all the time, or never.
    try testing.expectEqual(null, t.due(29_999));
    try testing.expect(t.due(30_000) != null);
    _ = t.answered(&.{ .interval = 4_000_000_000, .peers = &.{} }, .none, 0);
    try testing.expect(t.due(7_200_000) != null);
    try testing.expectEqualStrings("me", t.idFor("http://1/"));
    try testing.expectEqualStrings("", t.idFor("http://2/"));
    // Said while another announce is on its way: told next.
    t.tell(.completed, 5000);
    try testing.expect(t.due(5000) != null);
    _ = t.answered(&fine, .none, 6000);
    try testing.expectEqual(tracker.Event.completed, t.pending);
    try testing.expect(t.due(6000) != null);
    // Another tracker does not get the first one's name.
    t.failed(6000);
    try testing.expect(t.answered(&fine, .completed, 6000));
    try testing.expectEqualStrings("", t.idFor("http://2/"));
}

test "nobody there: asked again sooner, but not at once and not for ever" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    var t = (try Trackers.init(arena.allocator(), &.{&.{"http://1/"}}, prng.random())).?;
    var now: u64 = 0;
    for ([_]u64{ 30, 60, 120, 240 }) |seconds| {
        _ = t.answered(&fine, t.pending, now);
        t.lonely(now + seconds * 1000 - 1);
        try testing.expectEqual(null, t.due(now + seconds * 1000 - 1));
        now += seconds * 1000;
        t.lonely(now);
        try testing.expect(t.due(now) != null);
    }
    const r = try tracker.parse(arena.allocator(), "d8:intervali1800e12:min intervali900e5:peers0:e");
    _ = t.answered(&r, .none, now);
    t.lonely(now + 899_999);
    try testing.expectEqual(null, t.due(now + 899_999));
    t.lonely(now + 900_000);
    try testing.expect(t.due(now + 900_000) != null);
}
