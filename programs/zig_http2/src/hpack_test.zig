//! HPACK tests. The vectors are RFC 7541's (extracted by tools/gen_rfc7541.py) and
//! http2jp/hpack-test-case's; the rest are hostile inputs.

const std = @import("std");
const http2 = @import("http2");
const huffman = @import("huffman");
const story = @import("hpack_story.zig");
const hpack = http2.hpack;
const testing = std.testing;
const gpa = testing.allocator;

// ---- RFC 7541 Appendix C ----

const Vector = struct {
    section: []const u8,
    title: []const u8,
    wire: []const u8,
    headers: []const [2][]const u8,
    table: []const [2][]const u8,
    table_size: usize,
};
const Vectors = struct { source: []const u8, sha256: []const u8, vectors: []const Vector };

fn loadVectors() !std.json.Parsed(Vectors) {
    return std.json.parseFromSlice(Vectors, gpa, @embedFile("testdata/rfc7541_c.json"), .{});
}

fn hex(buf: []u8, text: []const u8) ![]u8 {
    return std.fmt.hexToBytes(buf, text);
}

/// C.3 to C.6 are three blocks each over one context; C.2's four stand alone.
fn startsContext(section: []const u8) bool {
    return std.mem.startsWith(u8, section, "C.2.") or std.mem.endsWith(u8, section, ".1");
}

/// C.5 and C.6 set the table to 256 octets.
fn tableSize(section: []const u8) u32 {
    return if (section[2] >= '5') 256 else 4096;
}

fn expectTable(v: Vector, t: *const hpack.DynamicTable) !void {
    try testing.expectEqual(v.table_size, t.size);
    try testing.expectEqual(v.table.len, t.count);
    for (v.table, 0..) |e, i| {
        try testing.expectEqualStrings(e[0], t.get(i).?.name);
        try testing.expectEqualStrings(e[1], t.get(i).?.value);
    }
}

test "RFC 7541 C.1: integers" {
    const cases = [_]struct { prefix: u4, value: u32, wire: []const u8 }{
        .{ .prefix = 5, .value = 10, .wire = &.{0b01010} },
        .{ .prefix = 5, .value = 1337, .wire = &.{ 0b11111, 0b10011010, 0b00001010 } },
        .{ .prefix = 8, .value = 42, .wire = &.{0b00101010} },
    };
    for (cases) |c| {
        var pos: usize = 0;
        try testing.expectEqual(c.value, try hpack.readInt(c.wire, &pos, c.prefix));
        try testing.expectEqual(c.wire.len, pos);
        var out: [8]u8 = undefined;
        try testing.expectEqualSlices(u8, c.wire, out[0..hpack.writeInt(&out, 0, c.prefix, c.value)]);
    }
}

test "RFC 7541 C.2-C.6: every block decodes to its header list and leaves its table" {
    const parsed = try loadVectors();
    defer parsed.deinit();
    var decoder: ?hpack.Decoder = null;
    defer if (decoder) |*d| d.deinit(gpa);
    var list = try hpack.FieldList.init(gpa, 4096);
    defer list.deinit(gpa);
    try testing.expectEqual(@as(usize, 16), parsed.value.vectors.len);
    for (parsed.value.vectors) |v| {
        if (startsContext(v.section)) {
            if (decoder) |*d| d.deinit(gpa);
            decoder = try hpack.Decoder.init(gpa, tableSize(v.section));
        }
        var buf: [256]u8 = undefined;
        try decoder.?.decode(try hex(&buf, v.wire), &list);
        try testing.expectEqual(v.headers.len, list.count);
        for (v.headers, list.fields()) |want, got| {
            try testing.expectEqualStrings(want[0], got.name);
            try testing.expectEqualStrings(want[1], got.value);
        }
        try expectTable(v, &decoder.?.table);
        if (std.mem.eql(u8, v.section, "C.2.3")) try testing.expectEqual(hpack.Indexing.never, list.fields()[0].indexing);
    }
}

test "RFC 7541 C.2-C.6: the encoder writes the RFC's own octets" {
    const parsed = try loadVectors();
    defer parsed.deinit();
    var encoder: ?hpack.Encoder = null;
    defer if (encoder) |*e| e.deinit(gpa);
    for (parsed.value.vectors) |v| {
        if (startsContext(v.section)) {
            if (encoder) |*e| e.deinit(gpa);
            encoder = try hpack.Encoder.init(gpa, tableSize(v.section));
            // The RFC's examples take the 256-octet table as already agreed.
            encoder.?.pending_min = null;
            encoder.?.use_huffman = v.section[2] == '4' or v.section[2] == '6';
        }
        var fields: [8]hpack.Field = undefined;
        for (v.headers, fields[0..v.headers.len]) |h, *f| f.* = .{ .name = h[0], .value = h[1] };
        if (std.mem.eql(u8, v.section, "C.2.3")) fields[0].indexing = .never;
        var want: [256]u8 = undefined;
        var out: [1024]u8 = undefined;
        try testing.expectEqualSlices(u8, try hex(&want, v.wire), try encoder.?.encode(fields[0..v.headers.len], &out));
        try expectTable(v, &encoder.?.table);
    }
}

// ---- http2jp/hpack-test-case ----

const stories = [_][]const u8{
    "go-hpack-story_00",                  "go-hpack-story_03",
    "haskell-http2-linear-story_00",      "haskell-http2-linear-huffman-story_00",
    "haskell-http2-naive-story_00",       "haskell-http2-naive-huffman-story_00",
    "haskell-http2-static-story_00",      "haskell-http2-static-huffman-story_00",
    "nghttp2-story_00",                   "nghttp2-16384-4096-story_00",
    "nghttp2-change-table-size-story_00", "nghttp2-change-table-size-story_03",
    "node-http2-hpack-story_00",          "python-hpack-story_00",
    "swift-nio-hpack-huffman-story_00",   "swift-nio-hpack-plain-text-story_00",
};

test "hpack-test-case: vendored stories from 14 encoders (tools/hpack_suite.zig runs them all)" {
    var total: story.Stats = .{};
    inline for (stories) |name| {
        const s = try story.check(gpa, @embedFile("testdata/hpack-test-case/" ++ name ++ ".json"));
        total.cases += s.cases;
        total.fields += s.fields;
    }
    try testing.expect(total.cases > 50 and total.fields > 300);
}

// ---- Huffman errors, RFC 7541 §5.2 ----

test "Huffman: EOS, long padding and padding that is not ones are errors" {
    var out: [16]u8 = undefined;
    // 'a' is 00011. The rest of the octet must be ones.
    try testing.expectEqualStrings("a", try huffman.decode(&.{0b00011_111}, &out));
    try testing.expectError(error.PaddingNotOnes, huffman.decode(&.{0b00011_110}, &out));
    try testing.expectError(error.PaddingNotOnes, huffman.decode(&.{0b00011_011}, &out));
    // A whole octet of ones after the symbol is 11 bits of padding.
    try testing.expectError(error.PaddingTooLong, huffman.decode(&.{ 0b00011_111, 0xff }, &out));
    try testing.expectError(error.PaddingTooLong, huffman.decode(&.{0xff}, &out));
    // Seven bits of padding are allowed: '0' is 00000, and five of them are 25 bits.
    try testing.expectEqualStrings("00000", try huffman.decode(&.{ 0, 0, 0, 0x7f }, &out));
    // EOS is 30 ones.
    try testing.expectError(error.EosInData, huffman.decode(&.{ 0xff, 0xff, 0xff, 0xff }, &out));
    try testing.expectError(error.EosInData, huffman.decode(&.{ 0b00011_111, 0xff, 0xff, 0xff, 0xff }, &out));
    try testing.expectEqualStrings("", try huffman.decode(&.{}, &out));
}

test "Huffman: output is bounded, and maxDecodedLen is enough and tight" {
    var enc: [64]u8 = undefined;
    var out: [64]u8 = undefined;
    for (0..40) |n| {
        const zeros: [40]u8 = @splat('0');
        const text = zeros[0..n]; // 5-bit code: the most output per input
        const e = try huffman.encode(text, &enc);
        try testing.expectEqual(huffman.encodedLen(text), e.len);
        try testing.expect(huffman.maxDecodedLen(e.len) >= n);
        try testing.expectEqualStrings(text, try huffman.decode(e, out[0..n]));
        if (n > 0) {
            try testing.expectError(error.NoSpaceLeft, huffman.decode(e, out[0 .. n - 1]));
            try testing.expectError(error.NoSpaceLeft, huffman.encode(text, enc[0 .. e.len - 1]));
        }
    }
    try testing.expectEqual(@as(usize, 8), huffman.maxDecodedLen(5));
}

// ---- hostile blocks ----

const Bench = struct {
    d: hpack.Decoder,
    l: hpack.FieldList,

    fn init(list_max: u32) !Bench {
        var d = try hpack.Decoder.init(gpa, 4096);
        errdefer d.deinit(gpa);
        return .{ .d = d, .l = try hpack.FieldList.init(gpa, list_max) };
    }
    fn deinit(b: *Bench) void {
        b.d.deinit(gpa);
        b.l.deinit(gpa);
    }
    fn expectErr(want: hpack.DecodeError, block: []const u8) !void {
        var b = try Bench.init(4096);
        defer b.deinit();
        try testing.expectError(want, b.d.decode(block, &b.l));
    }
};

test "decoder: integers without end, or past 32 bits, are refused" {
    try Bench.expectErr(error.IntegerTooLarge, &(.{0xff} ++ @as([9]u8, @splat(0x80)) ++ .{0x01}));
    try Bench.expectErr(error.IntegerTooLarge, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f });
    try Bench.expectErr(error.IntegerTooLarge, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f });
    // Six continuation octets that add nothing: small, and still refused.
    try Bench.expectErr(error.IntegerTooLarge, &.{ 0xff, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try Bench.expectErr(error.Truncated, &.{ 0xff, 0x80 });
    try Bench.expectErr(error.Truncated, &.{0xff});
}

test "decoder: bad indices, truncated strings, bad Huffman data" {
    try Bench.expectErr(error.InvalidIndex, &.{0x80}); // index 0
    try Bench.expectErr(error.InvalidIndex, &.{0x80 | 62}); // empty dynamic table
    try Bench.expectErr(error.InvalidIndex, &.{ 0x40 | 62, 0x01, 'a' });
    try Bench.expectErr(error.Truncated, &.{0x40});
    try Bench.expectErr(error.Truncated, &.{ 0x40, 0x01 });
    try Bench.expectErr(error.Truncated, &.{ 0x40, 0x01, 'a' });
    try Bench.expectErr(error.Truncated, &.{ 0x40, 0x01, 'a', 0x02, 'b' });
    try Bench.expectErr(error.Truncated, &.{ 0x40, 0x7f, 0xff, 0xff, 0xff, 0xff, 0x0e, 'a' }); // 4 GiB name
    try Bench.expectErr(error.InvalidHuffman, &.{ 0x40, 0x81, 0x00, 0x01, 'b' });
}

test "decoder: size updates only at the start of a block, never above our limit, and when owed" {
    try Bench.expectErr(error.InvalidSizeUpdate, &.{ 0x82, 0x20 });
    try Bench.expectErr(error.InvalidSizeUpdate, &.{ 0x3f, 0xe2, 0x1f }); // 4097
    var b = try Bench.init(4096);
    defer b.deinit();
    try b.d.decode(&.{ 0x3f, 0xe1, 0x1f, 0x82 }, &b.l); // 4096
    try b.d.decode(&.{ 0x20, 0x3f, 0xe1, 0x1f, 0x82 }, &b.l); // 0, then 4096
    b.d.setLimit(100);
    try testing.expectError(error.MissingSizeUpdate, b.d.decode(&.{0x82}, &b.l));
    try b.d.decode(&.{ 0x3f, 0x45, 0x82 }, &b.l); // 100
    try b.d.decode(&.{0x82}, &b.l);
    try testing.expectError(error.InvalidSizeUpdate, b.d.decode(&.{ 0x3f, 0x46 }, &b.l)); // 101
}

test "decoder: many small fields count 32 octets each against the list limit" {
    var b = try Bench.init(4096);
    defer b.deinit();
    const block: [1000]u8 = @splat(0x82); // ":method: GET", 42 octets
    try b.d.decode(&block, &b.l);
    try testing.expect(b.l.too_large);
    try testing.expectEqual(4096 / 42, b.l.count);
}

test "HPACK bomb: one-byte references to a big entry stop at the list limit; the table stays right" {
    var b = try Bench.init(16384);
    defer b.deinit();
    var enc = try hpack.Encoder.init(gpa, 4096);
    defer enc.deinit(gpa);
    const big: [2900]u8 = @splat('v');
    var buf: [8192]u8 = undefined;
    const first = try enc.encode(&.{.{ .name = "x-bomb", .value = &big }}, &buf);
    try b.d.decode(first, &b.l);
    try testing.expectEqual(@as(usize, 1), b.d.table.count);

    // 16 KiB of references would be 47 MiB of headers.
    var bomb: [16384]u8 = @splat(0x80 | 62);
    // A literal after the limit is passed must still enter the table.
    const tail = [_]u8{ 0x40, 0x01, 'k', 0x01, 'v' };
    @memcpy(bomb[bomb.len - tail.len ..], &tail);
    try b.d.decode(&bomb, &b.l);
    try testing.expect(b.l.too_large);
    try testing.expect(b.l.size <= 16384 and b.l.count == 5);
    try b.d.decode(&.{0x80 | 62}, &b.l);
    try testing.expect(!b.l.too_large);
    try testing.expectEqualStrings("k", b.l.fields()[0].name);
}

test "dynamic table: an entry too large empties it, also when the list is full" {
    var b = try Bench.init(64);
    defer b.deinit();
    try b.d.decode(&.{ 0x40, 0x01, 'k', 0x01, 'v' }, &b.l);
    try testing.expectEqual(@as(usize, 1), b.d.table.count);
    // 40 01 'n', then a 5000-octet value.
    var block: [3 + 6 + 5000]u8 = @splat('x');
    block[0..3].* = .{ 0x40, 0x01, 'n' };
    const n = 3 + hpack.writeInt(block[3..], 0, 7, 5000);
    try b.d.decode(block[0 .. n + 5000], &b.l);
    try testing.expect(b.l.too_large);
    try testing.expectEqual(@as(usize, 0), b.d.table.count);
}

test "dynamic table: a name taken from the entry its own insertion evicts (RFC 7541 §4.4)" {
    var d = try hpack.Decoder.init(gpa, 4096);
    defer d.deinit(gpa);
    var l = try hpack.FieldList.init(gpa, 4096);
    defer l.deinit(gpa);
    // Table of 40: holds one entry of 8 octets.
    try d.decode(&.{ 0x3f, 0x09, 0x40, 0x04, 'n', 'a', 'm', 'e', 0x01, '1' }, &l);
    for (0..100) |i| {
        const v: u8 = 'a' + @as(u8, @intCast(i % 26));
        try d.decode(&.{ 0x40 | 62, 0x02, v, v }, &l);
        try testing.expectEqual(@as(usize, 1), d.table.count);
        try testing.expectEqualStrings("name", d.table.get(0).?.name);
        try testing.expectEqualStrings(&.{ v, v }, d.table.get(0).?.value);
    }
}

test "encoder: credentials are never indexed, and size changes are announced" {
    var e = try hpack.Encoder.init(gpa, 4096);
    defer e.deinit(gpa);
    var out: [512]u8 = undefined;
    const block = try e.encode(&.{
        .{ .name = "authorization", .value = "Bearer x" },
        .{ .name = "cookie", .value = "s=1" },
        .{ .name = "x-key", .value = "k", .indexing = .never },
    }, &out);
    try testing.expectEqual(@as(usize, 0), e.table.count);
    var b = try Bench.init(4096);
    defer b.deinit();
    try b.d.decode(block, &b.l);
    for (b.l.fields()) |f| try testing.expectEqual(hpack.Indexing.never, f.indexing);

    e.setLimit(0);
    e.setLimit(200);
    // §4.2: the lowest value, then the last: 001 00000, then 200 = 31 + 169 -> 3f a9 01.
    try testing.expectEqualSlices(u8, &.{ 0x20, 0x3f, 0xa9, 0x01, 0x82 }, try e.encode(&.{.{ .name = ":method", .value = "GET" }}, &out));
    try testing.expectError(error.NoSpaceLeft, e.encode(&.{.{ .name = "a", .value = "b" }}, out[0..8]));
}

// ---- random input ----

fn invariants(t: *const hpack.DynamicTable) !void {
    try testing.expect(t.size <= t.max_size and t.max_size <= t.capacity);
    var size: usize = 0;
    for (0..t.count) |i| {
        const e = t.get(i).?;
        size += e.name.len + e.value.len + hpack.entry_overhead;
    }
    try testing.expectEqual(size, t.size);
}

fn decodeAny(b: *Bench, bytes: []const u8) !void {
    b.d.decode(bytes, &b.l) catch {};
    try testing.expect(b.l.size <= b.l.max_size);
    try invariants(&b.d.table);
    var out: [2048]u8 = undefined;
    _ = huffman.decode(bytes, &out) catch {};
}

test "property: random and mutated blocks never crash and keep the table's bounds (200000 blocks)" {
    var prng = std.Random.DefaultPrng.init(0x7541);
    const r = prng.random();
    const parsed = try loadVectors();
    defer parsed.deinit();
    var b = try Bench.init(1024);
    defer b.deinit();
    var buf: [256]u8 = undefined;
    for (0..200_000) |_| {
        const v = parsed.value.vectors[r.uintLessThan(usize, parsed.value.vectors.len)];
        var block = try hex(&buf, v.wire);
        switch (r.uintLessThan(u8, 4)) {
            0 => {
                block = buf[0..r.uintLessThan(usize, 64)];
                r.bytes(block);
            },
            1 => block = block[0..r.uintLessThan(usize, block.len + 1)],
            else => for (0..1 + r.uintLessThan(usize, 4)) |_| {
                block[r.uintLessThan(usize, block.len)] = r.int(u8);
            },
        }
        try decodeAny(&b, block);
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const n = smith.slice(&buf);
    var b = try Bench.init(1024);
    defer b.deinit();
    try decodeAny(&b, buf[0..n]);
}

test "fuzz: header blocks" {
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{ &.{ 0x82, 0x86, 0x84, 0x41, 0x8c }, &.{ 0x3f, 0xe1, 0x1f, 0x40, 0x01, 'a', 0x01, 'b' } } });
}
