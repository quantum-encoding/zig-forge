const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");
const options = @import("options");

const ip = vectors.ip;
const packet = ipv6.packet;
const reassembly = ipv6.reassembly;
const t = std.testing;

const R = reassembly.Reassembler(.{});

/// A fragment packet with `data` at `offset`; the first header inside is UDP.
fn fragment(buf: []u8, id: u32, offset: u16, more: bool, data: []const u8) []const u8 {
    (packet.Header{
        .payload_len = @intCast(8 + data.len),
        .next_header = packet.proto.fragment,
        .hop_limit = 64,
        .src = ip("2001:db8::1"),
        .dst = ip("2001:db8::2"),
    }).write(buf[0..40]);
    (packet.FragmentHeader{ .next_header = 17, .offset = offset, .more = more, .id = id }).write(buf[40..48]);
    @memcpy(buf[48..][0..data.len], data);
    return buf[0 .. 48 + data.len];
}

fn feed(r: *R, now: u64, bytes: []const u8) !reassembly.Result {
    const p = try packet.Packet.parse(bytes);
    return r.add(now, p, packet.walk(p, .{}).fragment, .{}, false);
}

fn feedNew(r: *R, now: u64, id: u32, offset: u16, more: bool, data: []const u8) !reassembly.Result {
    var buf: [2048]u8 = undefined;
    return feed(r, now, fragment(&buf, id, offset, more, data));
}

const Set = struct { whole: []const u8, mtu: usize, id: u32, parts: []const []const u8 };

fn eachSet(context: anytype, comptime run: fn (@TypeOf(context), Set) anyerror!void) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: vectors.Rows = .init(@embedFile("packets.tsv"));
    var set: ?Set = null;
    var parts: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;
    while (true) {
        const r = rows.next();
        var row = r orelse undefined;
        const kind = if (r != null) row.str() else "end";
        if (std.mem.eql(u8, kind, "part")) {
            _ = row.str();
            try parts.append(a, row.hex(try a.alloc(u8, 9000)));
            continue;
        }
        if (set) |*s| {
            s.parts = parts.items;
            errdefer std.debug.print("set of {d} parts, mtu {d}\n", .{ s.parts.len, s.mtu });
            try run(context, s.*);
            count += 1;
            parts = .empty;
            set = null;
        }
        if (r == null) break;
        if (!std.mem.eql(u8, kind, "whole")) continue;
        _ = row.str();
        set = .{ .whole = row.hex(try a.alloc(u8, 9000)), .mtu = row.int(usize), .id = row.int(u32), .parts = &.{} };
    }
    try t.expectEqual(4, count);
}

test "reassembly: scapy's fragments give scapy's packet, in any order and with duplicates" {
    try eachSet({}, struct {
        fn run(_: void, s: Set) !void {
            var prng: std.Random.DefaultPrng = .init(s.id);
            const rng = prng.random();
            var r: R = .{};
            var order: [16]usize = undefined;
            for (0..50) |round| {
                const n = s.parts.len;
                for (order[0..n], 0..) |*o, i| o.* = i;
                if (round != 0) rng.shuffle(usize, order[0..n]);
                for (order[0..n], 0..) |i, k| {
                    const got = try feed(&r, round, s.parts[i]);
                    if (k + 1 == n) {
                        try t.expectEqualSlices(u8, s.whole, got.complete);
                    } else {
                        try t.expectEqual(.pending, got);
                        // The network may repeat a fragment.
                        const again = order[rng.uintAtMost(usize, k)];
                        try t.expectEqual(.pending, try feed(&r, round, s.parts[again]));
                    }
                }
            }
            try t.expectEqual(null, r.nextDeadline());
        }
    }.run);
}

test "fragmenting: the same fragments scapy cuts" {
    try eachSet({}, struct {
        fn run(_: void, s: Set) !void {
            var f = reassembly.Fragmenter.init(s.whole, s.mtu, s.id).?;
            try t.expectEqual(s.parts.len, f.count());
            var out: [1500]u8 = undefined;
            for (s.parts) |part| try t.expectEqualSlices(u8, part, f.next(out[0..s.mtu]).?);
            try t.expectEqual(null, f.next(&out));
        }
    }.run);
}

test "overlap voids the packet, fragments still to come included (RFC 5722)" {
    const zeros: [64]u8 = @splat(0);
    // Every way a 16..32 fragment can be hit by another.
    const Case = struct { offset: u16, len: usize };
    for ([_]Case{
        .{ .offset = 8, .len = 16 }, .{ .offset = 24, .len = 16 }, .{ .offset = 16, .len = 8 },
        .{ .offset = 24, .len = 8 }, .{ .offset = 8, .len = 32 },  .{ .offset = 16, .len = 24 },
    }) |c| {
        var r: R = .{};
        try t.expectEqual(.pending, try feedNew(&r, 0, 1, 16, true, zeros[0..16]));
        try t.expectEqual(reassembly.Result.Reason.overlap, (try feedNew(&r, 0, 1, c.offset, true, zeros[0..c.len])).discard);
        // The rest of the packet, without the overlap, no longer helps.
        for ([_]struct { u16, bool }{ .{ 0, true }, .{ 32, false } }) |f| {
            try t.expectEqual(reassembly.Result.Reason.overlap, (try feedNew(&r, 0, 1, f[0], f[1], zeros[0..16])).discard);
        }
        // Silently: no Time Exceeded either.
        var out: [1232]u8 = undefined;
        try t.expectEqual(null, r.expire(60_000, &out).?.first);
        try t.expectEqual(null, r.expire(60_000, &out));
        // After the timeout the identification is usable again.
        try t.expectEqual(.pending, try feedNew(&r, 60_001, 1, 0, true, zeros[0..16]));
    }
    // Same place, different octets: not a duplicate but an overlap.
    var r: R = .{};
    var other = zeros;
    other[3] = 1;
    try t.expectEqual(.pending, try feedNew(&r, 0, 1, 0, true, zeros[0..16]));
    try t.expectEqual(.pending, try feedNew(&r, 0, 1, 0, true, zeros[0..16]));
    try t.expectEqual(reassembly.Result.Reason.overlap, (try feedNew(&r, 0, 1, 0, true, other[0..16])).discard);
}

test "two ends, or data past the end, void the packet" {
    const zeros: [64]u8 = @splat(0);
    const Step = struct { u16, bool, usize };
    for ([_][2]Step{
        .{ .{ 32, false, 8 }, .{ 48, false, 8 } }, // a second last fragment
        .{ .{ 32, false, 8 }, .{ 48, true, 8 } }, // data after the last
        .{ .{ 48, true, 8 }, .{ 32, false, 8 } }, // a last before data already here
        .{ .{ 32, false, 8 }, .{ 32, true, 8 } }, // the same octets, no longer last
    }) |steps| {
        var r: R = .{};
        try t.expectEqual(.pending, try feedNew(&r, 0, 1, steps[0][0], steps[0][1], zeros[0..steps[0][2]]));
        try t.expect((try feedNew(&r, 0, 1, steps[1][0], steps[1][1], zeros[0..steps[1][2]])) == .discard);
    }
}

test "errors: length not a multiple of 8, past 65535, headers missing from the first fragment" {
    const zeros: [64]u8 = @splat(0);
    var r: R = .{};
    // Section 4.5: Code 0, pointing at the Payload Length.
    try t.expectEqual(packet.Problem{ .code = .erroneous_field, .pointer = 4 }, (try feedNew(&r, 0, 1, 0, true, zeros[0..15])).problem);
    // The last fragment may be any length.
    try t.expectEqual(.pending, try feedNew(&r, 0, 2, 8, false, zeros[0..15]));
    // Code 0, pointing at the Fragment Offset. 65528 + 7 octets is the most there can be.
    try t.expectEqual(packet.Problem{ .code = .erroneous_field, .pointer = 42 }, (try feedNew(&r, 0, 3, 65528, false, zeros[0..8])).problem);
    try t.expect((try feedNew(&r, 0, 3, 65528, false, zeros[0..7])) == .discard); // merely over max_payload
    // Code 3, pointer 0 (RFC 7112): a UDP header needs 8 octets.
    var buf: [100]u8 = undefined;
    const short = fragment(&buf, 4, 0, true, zeros[0..8]);
    buf[40] = packet.proto.tcp;
    try t.expectEqual(packet.Problem{ .code = .incomplete_first_fragment, .pointer = 0 }, (try feed(&r, 0, short)).problem);
    // A destination options header that says it goes on past the fragment.
    const cut = fragment(&buf, 5, 0, true, &.{ 17, 1, 1, 4, 0, 0, 0, 0 });
    buf[40] = packet.proto.destination_options;
    try t.expectEqual(packet.Problem{ .code = .incomplete_first_fragment, .pointer = 0 }, (try feed(&r, 0, cut)).problem);
    try t.expectEqual(reassembly.Result.Reason.empty, (try feedNew(&r, 0, 6, 8, false, "")).discard);
}

test "timeout: 60 seconds after the first arrival, reported with the first fragment only" {
    const zeros: [64]u8 = @splat(0);
    var r: R = .{};
    var out: [1232]u8 = undefined;
    var buf: [200]u8 = undefined;
    _ = try feedNew(&r, 1000, 7, 16, true, zeros[0..16]);
    const first = fragment(&buf, 7, 0, true, zeros[0..16]);
    _ = try feed(&r, 50_000, first); // later fragments do not extend the wait
    try t.expectEqual(61_000, r.nextDeadline().?);
    try t.expectEqual(null, r.expire(60_999, &out));
    try t.expectEqualSlices(u8, first, r.expire(61_000, &out).?.first.?);
    try t.expectEqual(null, r.nextDeadline());
    // Without the first fragment there is nothing to report.
    _ = try feedNew(&r, 0, 8, 16, true, zeros[0..16]);
    try t.expectEqual(null, r.expire(60_000, &out).?.first);
    // A fragment arriving after the time is up does not complete the old packet.
    _ = try feedNew(&r, 0, 9, 0, true, zeros[0..16]);
    try t.expectEqual(.pending, try feedNew(&r, 60_000, 9, 16, false, zeros[0..16]));
}

test "atomic fragments are taken alone and leave a packet under reassembly in place (RFC 6946)" {
    var r: R = .{};
    const zeros: [16]u8 = @splat(0);
    var buf: [100]u8 = undefined;
    _ = try feedNew(&r, 0, 1, 0, true, &zeros);
    const atomic = try packet.Packet.parse(fragment(&buf, 1, 0, false, "12345678"));
    const u = packet.walk(atomic, .{}).upper;
    try t.expectEqual(48, u.offset);
    try t.expect(u.fragmented);
    try t.expect((try feedNew(&r, 0, 1, 16, false, &zeros)) == .complete);
}

test "bounds: slots, fragments and size are capped, and the oldest packet gives way" {
    const zeros: [16]u8 = @splat(0);
    var r: R = .{};
    for (0..5) |i| _ = try feedNew(&r, i, @intCast(i), 0, true, zeros[0..8]);
    try t.expectEqual(1, r.evictions);
    // Packet 0 was dropped: its second half starts over. Packet 4 is still there.
    try t.expect((try feedNew(&r, 9, 4, 8, false, zeros[0..8])) == .complete);
    try t.expect((try feedNew(&r, 9, 0, 8, false, zeros[0..8])) == .pending);

    var many: R = .{};
    for (0..64) |i| try t.expectEqual(.pending, try feedNew(&many, 0, 1, @intCast(i * 16), true, zeros[0..8]));
    try t.expectEqual(reassembly.Result.Reason.too_many, (try feedNew(&many, 0, 1, 64 * 16, true, zeros[0..8])).discard);
    try t.expectEqual(reassembly.Result.Reason.too_big, (try feedNew(&many, 0, 2, 8192, true, zeros[0..8])).discard);
    try t.expectEqual(.pending, try feedNew(&many, 0, 3, 8184, true, zeros[0..8]));
}

test "nested: a Fragment header inside a reassembled packet is refused" {
    var r: R = .{};
    var buf: [100]u8 = undefined;
    const first = fragment(&buf, 1, 0, true, &.{ 17, 0, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4, 5, 6, 7, 8 });
    buf[40] = packet.proto.fragment;
    _ = try feed(&r, 0, first);
    const whole = (try feedNew(&r, 0, 1, 16, false, "abcdefgh")).complete;
    try t.expectEqual(packet.Walk.Reason.nested_fragment, packet.walkReassembled(try .parse(whole), .{}).discard);
}

test "fuzz: random fragments against a plain model of the packet" {
    // The model: a packet completes exactly when its octets have all arrived with no conflict,
    // and then it is the octets sent.
    var prng: std.Random.DefaultPrng = .init(0x5722 ^ options.fuzz_seed);
    const rng = prng.random();
    var r: R = .{};
    var content: [256]u8 = undefined;
    rng.bytes(&content);
    var completed: usize = 0;
    var voided: usize = 0;
    for (0..3_000 * @as(usize, options.fuzz)) |id| {
        const step = 8 * (1 + rng.uintLessThan(usize, 5));
        const total = step + 1 + rng.uintLessThan(usize, 200); // two fragments at least
        var have: std.StaticBitSet(256) = .empty;
        var conflict = false;
        for (0..40) |_| {
            const pieces = (total + step - 1) / step;
            const i = rng.uintLessThan(usize, pieces);
            var start = i * step;
            if (rng.uintLessThan(u8, 60) == 0) start += 8; // now and then, a misplaced one
            if (start >= total) continue;
            const end = @min(start + step, total);
            const got = try feedNew(&r, id, @intCast(id), @intCast(start), end != total, content[start..end]);
            var covered: usize = 0;
            for (start..end) |k| covered += @intFromBool(have.isSet(k));
            const duplicate = covered == end - start;
            if (covered != 0 and !duplicate) conflict = true;
            if (got == .discard) {
                // Only for a real conflict, or a duplicate cut differently.
                try t.expect(conflict or covered != 0);
                voided += 1;
                break;
            }
            try t.expect(!conflict);
            for (start..end) |k| have.set(k);
            if (got == .complete) {
                try t.expectEqual(total, have.count());
                try t.expectEqualSlices(u8, content[0..total], got.complete[40..]);
                completed += 1;
                break;
            }
            try t.expect(have.count() < total);
        }
    }
    try t.expect(completed > 1_500 and voided > 50);
}
