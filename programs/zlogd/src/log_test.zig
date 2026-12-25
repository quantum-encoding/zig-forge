const std = @import("std");
const zlog = @import("zlog");
const sim = @import("sim_disk.zig");
const support = @import("test_support.zig");
const entry = zlog.entry;
const format = zlog.format;
const SimDisk = sim.SimDisk;
const testing = std.testing;
const boot = support.boot;
const small = support.small;
const makeEntry = support.makeEntry;
const readBack = support.readBack;
const Counts = support.Counts;
const verify = support.verify;

const Small = struct {
    arena: std.heap.ArenaAllocator,
    disk: SimDisk,
    log: *zlog.Log,

    fn init(s: *Small, options: zlog.log.Options) !void {
        s.arena = std.heap.ArenaAllocator.init(testing.allocator);
        s.disk = .{ .arena = s.arena.allocator() };
        s.log = try s.arena.allocator().create(zlog.Log);
        try s.log.open(s.disk.storage(), options, boot, 1);
    }
    fn append(s: *Small, n: u64, len: usize) !void {
        var buf: [entry.max_len]u8 = undefined;
        _ = try s.log.append(makeEntry(&buf, n, len), 1);
    }
    fn file(s: *Small, id: u64) []u8 {
        return s.disk.files.getPtr(id).?.items;
    }
};

test "a frame hidden in a message is never read as an entry, whatever is damaged around it" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    // The sender knows the format and builds a perfect frame of a perfect entry.
    var forged_entry: [entry.max_len]u8 = undefined;
    var fb = entry.Builder.init(&forged_entry, .{ .realtime = 0, .monotonic = 0, .boot = boot, .severity = .emerg, .facility = .auth, .source = .kernel });
    fb.addMessage("FORGED");
    const inner = fb.finish();
    var frame: [1024]u8 = undefined;
    const flen = format.frameLen(inner.len);
    @memcpy(frame[format.frame_head_len..][0..inner.len], inner);
    format.sealFrame(frame[0..flen], inner.len, 1 << 40, &format.zero_chain);

    var out: [entry.max_len]u8 = undefined;
    for (0..8) |shift| {
        var b = entry.Builder.init(&out, .{ .realtime = 1, .monotonic = 1, .boot = boot, .severity = .info, .facility = .user, .source = .syslog });
        var o = b.open(.message, "").?;
        _ = o.push("padding!"[0..shift]);
        for (0..200) |_| _ = o.push(frame[0..flen]);
        o.close();
        _ = try s.log.append(b.finish(), 1);
    }
    try s.log.sync();
    var prng = std.Random.DefaultPrng.init(5);
    const rng = prng.random();
    var buf: [format.block_len]u8 = undefined;
    for (0..3000) |_| {
        var d = s.disk.copy(testing.allocator);
        defer {
            for (d.files.values()) |*f| f.deinit(testing.allocator);
            d.files.deinit(testing.allocator);
        }
        const ids = d.files.keys();
        for (ids) |id| {
            const f = d.files.getPtr(id).?;
            for (0..rng.intRangeAtMost(usize, 1, 6)) |_| f.items[rng.uintLessThan(usize, f.items.len)] = rng.int(u8);
            // Aim at the frame heads too: a random byte rarely hits one.
            const head = format.header_len + rng.uintLessThan(usize, format.frame_head_len);
            if (f.items.len > head) f.items[head] ^= rng.int(u8);
            if (rng.boolean()) f.shrinkRetainingCapacity(rng.uintLessThan(usize, f.items.len));
        }
        for (ids) |id| {
            var r = try zlog.SegmentReader.open(d.storage(), id, &buf);
            while (true) switch (try r.next()) {
                .entry => |e| {
                    const v = try entry.View.decode(e.payload);
                    try testing.expectEqual(entry.Source.syslog, v.head.source);
                },
                .damage => {},
                .end => break,
            };
        }
    }
}

test "damage in the middle costs the rest of its block and is reported" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..101) |n| try s.append(n, 1200);
    const f = s.file(1);
    try testing.expect(f.len > format.block_len);
    f[format.block_len / 2] ^= 1;
    var c: Counts = .{};
    const rep = try verify(&s.disk, &c, null);
    try testing.expectEqual(1, c.damage);
    try testing.expectEqual(1, c.missing);
    try testing.expectEqual(0, c.other);
    try testing.expect(rep.entries > 70);
    try testing.expectEqual(100, rep.head.seq);
}

test "an older frame after a newer one is damage, not an entry" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..4) |n| try s.append(n, 64);
    // Put a copy of the first frame, valid in itself, over the third.
    const f = s.file(1);
    const len = (f.len - format.header_len) / 3;
    const first = f[format.header_len..][0..len];
    @memcpy(f[format.header_len + 2 * len ..], first);
    var buf: [format.block_len]u8 = undefined;
    var r = try zlog.SegmentReader.open(s.disk.storage(), 1, &buf);
    try testing.expectEqual(1, (try r.next()).entry.seq);
    try testing.expectEqual(2, (try r.next()).entry.seq);
    try testing.expectEqual(len, (try r.next()).end.unfinished);
}

test "recovery keeps whole entries that lie behind a damaged one in the last block" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..11) |n| try s.append(n, 100);
    const f = s.file(1);
    const len = f.len;
    f[format.header_len + format.frame_head_len + 50] ^= 1;
    const before = try s.arena.allocator().dupe(u8, f);
    try s.log.open(s.disk.storage(), small, boot, 2);
    try testing.expect(s.log.recovery.damaged);
    try testing.expectEqual(0, s.log.recovery.cut);
    try testing.expectEqualSlices(u8, before, s.file(1));
    try testing.expectEqual(len, s.file(1).len);
    try testing.expectEqual(2, s.disk.files.count());
}

test "a full disk: the entry is refused, nothing of it stays, and the log goes on when there is room" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    try s.append(1, 100);
    const len = s.file(1).len;
    s.disk.capacity = len + 30;
    try testing.expectError(error.NoSpace, s.append(2, 100));
    try testing.expectEqual(len, s.file(1).len);
    s.disk.capacity = std.math.maxInt(u64);
    try s.append(2, 100);
    var c: Counts = .{};
    try testing.expectEqual(2, (try verify(&s.disk, &c, null)).entries);
    try testing.expectEqual(Counts{}, c);

    // And when the part that was written cannot be cut off, the segment is left alone.
    s.disk.capacity = s.file(1).len + 30;
    s.disk.fail_truncate = true;
    try testing.expectError(error.NoSpace, s.append(3, 100));
    s.disk.capacity = std.math.maxInt(u64);
    s.disk.fail_truncate = false;
    try s.append(3, 100);
    try testing.expectEqual(2, s.disk.files.count());
    const seen = try readBack(&s.disk, &.{ 100, 100, 100 });
    try testing.expectEqual(3, seen.last);
    try testing.expectEqual(0, seen.gaps);
}

test "a full disk during rotation leaves no half-made segment" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    var n: u64 = 1;
    while (s.log.end + 32_000 < small.segment_max) : (n += 1) try s.append(n, 30_000);
    s.disk.capacity = s.file(1).len + 60;
    try testing.expectError(error.NoSpace, s.append(n, 31_000));
    try testing.expectEqual(1, s.disk.files.count());
    s.disk.capacity = std.math.maxInt(u64);
    try s.append(n, 31_000);
    try testing.expectEqual(2, s.disk.files.count());
}

test "after a failed sync the segment is not trusted again" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    try s.append(1, 10);
    s.disk.fail_sync = true;
    try testing.expectError(error.Failed, s.log.sync());
    s.disk.fail_sync = false;
    try testing.expectEqual(1, s.log.sync_failures);
    try s.append(2, 10);
    try testing.expectEqual(2, s.disk.files.count());
}

test "size limits: the total stays under the maximum and the oldest go first" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..400) |n| {
        try s.append(n, 3000);
        var total: u64 = 0;
        for (s.disk.files.values()) |f| {
            try testing.expect(f.items.len <= small.segment_max);
            total += f.items.len;
        }
        try testing.expect(total <= small.total_max);
        try testing.expect(s.disk.files.count() <= small.segments_max);
    }
    try testing.expect(s.log.removed_segments > 3);
    var c: Counts = .{};
    const rep = try verify(&s.disk, &c, null);
    try testing.expectEqual(Counts{}, c);
    try testing.expectEqual(399, rep.head.seq);
    try testing.expect(rep.first_seq > 1);
}

test "the segment count limit holds" {
    var o = small;
    o.total_max = 1 << 40;
    var s: Small = undefined;
    try s.init(o);
    defer s.arena.deinit();
    for (1..30) |n| {
        s.log.closed = true;
        try s.append(n, 10);
        try testing.expect(s.disk.files.count() <= o.segments_max);
    }
}

test "chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..21) |n| try s.append(n, 80);
    try s.log.sync();
    var c: Counts = .{};
    const honest = try verify(&s.disk, &c, null);
    try testing.expectEqual(Counts{}, c);

    // Change entry 1's message and repair its CRC.
    const f = s.file(1);
    const first = f[format.header_len..];
    const plen = std.mem.readInt(u32, first[4..8], .little);
    const flen = format.frameLen(plen);
    first[format.frame_head_len + plen - 1] ^= 0xff;
    var stored: format.Chain = first[16..48].*;
    format.sealFrame(first[0..flen], plen, 1, &stored);
    c = .{};
    _ = try verify(&s.disk, &c, null);
    try testing.expectEqual(1, c.other);

    // Now recompute every later chain value, as someone who can write the file could.
    var chain = format.chainHeader(f[0..format.header_len]);
    var at: usize = format.header_len;
    var seq: u64 = 1;
    while (at < f.len) : (seq += 1) {
        const n = std.mem.readInt(u32, f[at + 4 ..][0..4], .little);
        chain = format.chainEntry(&chain, seq, f[at + format.frame_head_len ..][0..n]);
        format.sealFrame(f[at..][0..format.frameLen(n)], n, seq, &chain);
        at += format.frameLen(n);
    }
    c = .{};
    _ = try verify(&s.disk, &c, null);
    try testing.expectEqual(Counts{}, c); // undetectable from the files alone
    const rep = try verify(&s.disk, &c, honest.head);
    try testing.expectEqual(.failed, rep.expectation);
}

test "chain: removed entries and segments are found" {
    var s: Small = undefined;
    try s.init(.{ .segment_max = 2 * format.block_len, .total_max = 1 << 30 });
    defer s.arena.deinit();
    for (1..200) |n| try s.append(n, 3000);
    const ids = s.disk.files.keys();
    try testing.expect(ids.len >= 3);
    _ = s.disk.files.orderedRemove(ids[1]);
    var c: Counts = .{};
    _ = try verify(&s.disk, &c, null);
    try testing.expectEqual(1, c.missing);
}

test "verify: a segment under another's number, or that does not continue the one before, is reported" {
    var s: Small = undefined;
    try s.init(.{ .segment_max = 2 * format.block_len, .total_max = 1 << 30 });
    defer s.arena.deinit();
    for (1..100) |n| try s.append(n, 3000);
    const a = s.arena.allocator();
    try testing.expect(s.disk.files.count() >= 2);

    var renamed = s.disk.copy(a);
    const last = renamed.files.keys()[renamed.files.count() - 1];
    const moved = renamed.files.fetchOrderedRemove(last).?;
    try renamed.files.put(a, last + 5, moved.value);
    var c: Counts = .{};
    _ = try verify(&renamed, &c, null);
    try testing.expectEqual(Counts{ .damage = 1 }, c);

    // The second header with another previous value, and everything in it recomputed.
    var relinked = s.disk.copy(a);
    const f = relinked.files.getPtr(2).?.items;
    var h = try format.decodeHeader(f[0..format.header_len]);
    h.prev_chain[0] ^= 1;
    f[0..format.header_len].* = format.encodeHeader(h);
    var chain = format.chainHeader(f[0..format.header_len]);
    var at: usize = format.header_len;
    var seq = h.first_seq;
    while (at < f.len) switch (format.parseFrame(f[at..@min(f.len, std.mem.alignForward(usize, at + 1, format.block_len))])) {
        .frame => |fr| {
            chain = format.chainEntry(&chain, seq, fr.payload);
            format.sealFrame(f[at..][0..fr.len], fr.payload.len, seq, &chain);
            at += fr.len;
            seq += 1;
        },
        else => at = std.mem.alignForward(usize, at + 1, format.block_len),
    };
    c = .{};
    _ = try verify(&relinked, &c, null);
    // The link itself, and the third segment, which continued the old second one.
    try testing.expectEqual(0, c.damage + c.missing);
    try testing.expect(c.other >= 1 and c.other <= 2);
}

test "verify: a frame that is right around contents that are not an entry" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    _ = try s.log.append("not an entry", 1);
    var c: Counts = .{};
    _ = try verify(&s.disk, &c, null);
    try testing.expectEqual(Counts{ .other = 1 }, c);
}

test "a segment header is taken only as README.md describes it" {
    const good = format.encodeHeader(.{ .segment = 1, .first_seq = 1, .created = 1, .boot = boot, .prev_chain = format.zero_chain });
    _ = try format.decodeHeader(&good);
    const Case = struct { at: usize, value: u8, want: format.HeaderError };
    for ([_]Case{
        .{ .at = 0, .value = 'z', .want = error.BadHeader },
        .{ .at = 8, .value = 2, .want = error.UnsupportedVersion },
        .{ .at = 12, .value = 129, .want = error.BadHeader },
        .{ .at = 100, .value = 1, .want = error.BadHeader },
    }) |case| {
        var b = good;
        b[case.at] = case.value;
        try testing.expectError(error.BadHeader, format.decodeHeader(&b)); // the checksum
        std.mem.writeInt(u32, b[124..128], std.hash.crc.@"CRC-32/ISCSI".hash(b[0..124]), .little);
        try testing.expectError(case.want, format.decodeHeader(&b));
    }
    // A frame's reserved word and padding are zero.
    var frame: [64]u8 = @splat(0);
    format.sealFrame(&frame, 1, 1, &format.zero_chain);
    try testing.expect(format.parseFrame(&frame) == .frame);
    frame[63] = 1;
    try testing.expect(format.parseFrame(&frame) == .invalid);
}

test "the first sync after opening makes the entries found there durable" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    // Appended, never synced, and then only the program ends.
    try s.append(1, 100);
    try s.log.open(s.disk.storage(), small, boot, 1);
    const before = s.disk.ops.items.len;
    try s.log.sync();
    try testing.expectEqualDeep(&[_]sim.Op{.{ .sync = 1 }}, s.disk.ops.items[before..]);
}

test "a log whose numbers are used up refuses entries" {
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    const f = s.disk.files.getPtr(1).?.items;
    f[0..format.header_len].* = format.encodeHeader(.{ .segment = 1, .first_seq = std.math.maxInt(u64), .created = 1, .boot = boot, .prev_chain = format.zero_chain });
    try s.log.open(s.disk.storage(), small, boot, 1);
    try testing.expectEqual(std.math.maxInt(u64), try s.log.append("last", 1));
    try testing.expectError(error.Failed, s.log.append("one more", 1));
    try testing.expectError(error.Failed, s.log.append(&@as([format.max_payload]u8, @splat(0)), 1));
}

test "options that cannot hold are refused" {
    for ([_]zlog.log.Options{
        .{ .segment_max = format.block_len },
        .{ .segment_max = 1 << 20, .total_max = (2 << 20) - 1 },
        .{ .segments_max = 1 },
        .{ .segments_max = zlog.log.segments_cap },
        .{ .segment_max = (1 << 40) + 1, .total_max = 1 << 50 },
    }) |o| try testing.expect(!o.valid());
    try testing.expect((zlog.log.Options{ .segment_max = 1 << 20, .total_max = 2 << 20 }).valid());
}

test "an entry is taken only as README.md describes it" {
    var buf: [entry.max_len]u8 = undefined;
    var b = entry.Builder.init(&buf, .{ .realtime = 1, .monotonic = 1, .boot = boot, .severity = .info, .facility = .user, .source = .syslog });
    b.addInt(.pid, 7);
    b.add(.tag, "", "abcdefgh");
    b.add(.structured, "a b", "v");
    const good = b.finish();
    _ = try entry.View.decode(good);
    const tag = entry.head_len + 6 + 8;
    const sd = tag + 6 + 8;
    for ([_][2]usize{
        .{ 32, 8 }, .{ 33, 24 }, .{ 34, 0 }, .{ 34, 6 }, .{ 35, 0x10 }, .{ 38, 1 }, // severity, facility, source, flags, reserved
        .{ 36, 2 }, .{ 36, 4 }, // fewer and more fields than there are
        .{ tag, 17 }, // a second pid
        .{ entry.head_len, 32 }, // a second tag
        .{ tag + 1, 1 }, // a name where none belongs
        .{ sd + 1, 0 }, // none where one does
        .{ sd + 6, '\n' }, // not printable
        .{ sd + 2, 2 }, // past the end
    }) |change| {
        var bad: [200]u8 = undefined;
        @memcpy(bad[0..good.len], good);
        bad[change[0]] = @intCast(change[1]);
        errdefer std.debug.print("accepted: byte {d} = {d}\n", .{ change[0], change[1] });
        try testing.expectError(error.InvalidEntry, entry.View.decode(bad[0..good.len]));
    }
    // An integer of another size, everything else adding up.
    var short: [entry.head_len + 6 + 4]u8 = @splat(0);
    @memcpy(short[0..entry.head_len], good[0..entry.head_len]);
    short[36] = 1;
    short[entry.head_len] = 17;
    short[entry.head_len + 2] = 4;
    try testing.expectError(error.InvalidEntry, entry.View.decode(&short));
}

test "CRC-32C and SHA-256 are the published functions" {
    // RFC 3720 appendix B.4: 32 bytes of zeros give aa 36 91 8a, on the wire least significant
    // byte first; "123456789" is the usual check value.
    const Crc = std.hash.crc.@"CRC-32/ISCSI";
    const zeros: [32]u8 = @splat(0);
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, Crc.hash(&zeros), .little);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0x36, 0x91, 0x8a }, &b);
    try testing.expectEqual(0xe3069283, Crc.hash("123456789"));
}

test "fuzz: any bytes as a segment are read without a crash and without an endless loop" {
    var prng = std.Random.DefaultPrng.init(3);
    const rng = prng.random();
    var s: Small = undefined;
    try s.init(small);
    defer s.arena.deinit();
    for (1..40) |n| try s.append(n, 2500);
    var buf: [format.block_len]u8 = undefined;
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    for (0..2000) |round| {
        var a = std.heap.ArenaAllocator.init(testing.allocator);
        defer a.deinit();
        var d = s.disk.copy(a.allocator());
        for (d.files.keys(), d.files.values()) |id, *f| {
            if (round % 4 == 0) rng.bytes(f.items[0..@min(f.items.len, 4096)]);
            for (0..rng.uintLessThan(usize, 20)) |_| f.items[rng.uintLessThan(usize, f.items.len)] = rng.int(u8);
            f.shrinkRetainingCapacity(rng.uintAtMost(usize, f.items.len));
            var r = try zlog.SegmentReader.open(d.storage(), id, &buf);
            var steps: usize = 0;
            while (try r.next() != .end) {
                steps += 1;
                try testing.expect(steps < 100_000);
            }
        }
        var c: Counts = .{};
        _ = try verify(&d, &c, null);
        try l.open(d.storage(), small, boot, 3);
        var eb: [entry.max_len]u8 = undefined;
        _ = try l.append(makeEntry(&eb, 1, 10), 3);
    }
}

fn fuzzEntry(_: void, smith: *testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const n = smith.slice(&buf);
    const v = entry.View.decode(buf[0..n]) catch return;
    var it = v.iterate();
    var fields: usize = 0;
    while (it.next()) |_| fields += 1;
    try testing.expect(fields <= entry.max_fields);
}
test "fuzz: entry decoder" {
    var b: [entry.max_len]u8 = undefined;
    try testing.fuzz({}, fuzzEntry, .{ .corpus = &.{ "", makeEntry(&b, 3, 100) } });
    var prng = std.Random.DefaultPrng.init(8);
    const rng = prng.random();
    const good = makeEntry(&b, 3, 100);
    var m: [entry.max_len]u8 = undefined;
    for (0..200_000) |_| {
        @memcpy(m[0..good.len], good);
        for (0..rng.intRangeAtMost(usize, 1, 5)) |_| m[rng.uintLessThan(usize, good.len)] = rng.int(u8);
        const v = entry.View.decode(m[0..rng.uintAtMost(usize, good.len)]) catch continue;
        var it = v.iterate();
        while (it.next()) |f| std.mem.doNotOptimizeAway(f);
    }
}

test "growth: exactly what appending adds, with padding and new segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var disk: SimDisk = .{ .arena = arena.allocator(), .record = false };
    const l = try arena.allocator().create(zlog.Log);
    try l.open(disk.storage(), .{ .segment_max = 5 * format.block_len, .total_max = 1 << 40, .segments_max = 4000 }, support.boot, 1);
    var prng = std.Random.DefaultPrng.init(8);
    const rng = prng.random();
    var buf: [entry.max_len]u8 = undefined;
    var before = fileBytes(l);
    for (1..600) |n| {
        const payload = support.makeEntry(&buf, n, if (rng.boolean()) rng.uintLessThan(usize, 300) else rng.uintLessThan(usize, 32_000));
        const want = l.growth(payload.len);
        _ = try l.append(payload, 1);
        try testing.expectEqual(want, fileBytes(l) - before);
        before = fileBytes(l);
    }
    try testing.expect(l.count > 10);
}

fn fileBytes(l: *const zlog.Log) u64 {
    var n: u64 = 0;
    for (l.segments[0..l.count]) |s| n += s.size;
    return n;
}
