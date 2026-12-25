//! QPACK against RFC 9204 Appendix B (testdata/rfc9204_appendix_b.txt) and against field
//! sections six other implementations encoded (testdata/qifs, from github.com/qpackers/qifs).
const std = @import("std");
const quic = @import("zig_quic");
const testing = std.testing;
const qpack = quic.qpack;
const Field = qpack.Field;
const gpa = testing.allocator;

const vectors = @embedFile("rfc9204_appendix_b");

/// The bytes of one stream in one example of Appendix B.
fn vec(example: []const u8, stream: []const u8, buf: []u8) ![]u8 {
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, it.next().?, example) or !std.mem.eql(u8, it.next().?, stream)) continue;
        return std.fmt.hexToBytes(buf, it.next().?);
    }
    return error.NoSuchVector;
}

fn expectFields(want: []const [2][]const u8, got: *const qpack.Section) !void {
    try testing.expectEqual(want.len, got.fields.items.len);
    for (want, got.fields.items) |w, g| {
        try testing.expectEqualStrings(w[0], g.name);
        try testing.expectEqualStrings(w[1], g.value);
    }
}

test "RFC 9204 Appendix B: the decoder's side, instruction by instruction" {
    var d: qpack.Decoder = .init(gpa, 220, 10_000);
    defer d.deinit();
    var b: [100]u8 = undefined;
    {
        var s: qpack.Section = .{};
        defer s.deinit(gpa);
        try testing.expectEqual(.done, try d.decode(0, try vec("B.1", "0", &b), &s));
        try expectFields(&.{.{ ":path", "/index.html" }}, &s);
        try testing.expectEqual(0, d.out.items.len);
    }
    {
        var s: qpack.Section = .{};
        defer s.deinit(gpa);
        // The field section overtakes the inserts it needs.
        const section = try vec("B.2", "4", &b);
        try testing.expectEqual(.blocked, try d.decode(4, section, &s));
        var e: [100]u8 = undefined;
        // The RFC's decoder acknowledges with the section, not each insert: do not report yet.
        d.reported = 2;
        try d.onEncoderStream(try vec("B.2", "encoder", &e));
        try testing.expectEqual(106, d.table.size);
        try testing.expectEqual(.done, try d.decode(4, section, &s));
        try expectFields(&.{ .{ ":authority", "www.example.com" }, .{ ":path", "/sample/path" } }, &s);
        try testing.expectEqualSlices(u8, try vec("B.2", "decoder", &e), d.out.items);
        d.out.clearRetainingCapacity();
    }
    try d.onEncoderStream(try vec("B.3", "encoder", &b));
    try testing.expectEqual(160, d.table.size);
    try testing.expectEqualSlices(u8, try vec("B.3", "decoder", &b), d.out.items);
    d.out.clearRetainingCapacity();
    try d.onEncoderStream(try vec("B.4", "encoder", &b));
    try testing.expectEqual(217, d.table.size);
    {
        var s: qpack.Section = .{};
        defer s.deinit(gpa);
        try testing.expectEqual(.done, try d.decode(8, try vec("B.4", "8", &b), &s));
        try expectFields(&.{ .{ ":authority", "www.example.com" }, .{ ":path", "/" }, .{ "custom-key", "custom-value" } }, &s);
        d.out.clearRetainingCapacity();
        try d.cancelStream(8);
        try testing.expectEqualSlices(u8, try vec("B.4", "decoder", &b), d.out.items);
    }
    try d.onEncoderStream(try vec("B.5", "encoder", &b));
    try testing.expectEqual(215, d.table.size);
    try testing.expectEqual(5, d.table.inserted);
}

test "RFC 9204 Appendix B: the encoder's side reads the decoder stream as described" {
    var e: qpack.Encoder = .init(gpa);
    defer e.deinit();
    e.may_block = true;
    try e.setCapacity(220, 220);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expect(try e.insert(":authority", "www.example.com"));
    try testing.expect(try e.insert(":path", "/sample/path"));
    try testing.expectEqual(106, e.table.size);
    try e.encode(4, &.{ .{ .name = ":authority", .value = "www.example.com" }, .{ .name = ":path", .value = "/sample/path" } }, &out);
    // Base is after the inserts here, so the lines are plain indexed ones: relative 1 and 0.
    try testing.expectEqualSlices(u8, &.{ 0x03, 0x00, 0x81, 0x80 }, out.items);
    var b: [100]u8 = undefined;
    try e.onDecoderStream(try vec("B.2", "decoder", &b));
    try testing.expectEqual(2, e.known_received);
    try testing.expect(try e.insert("custom-key", "custom-value"));
    try testing.expectEqual(160, e.table.size);
    try e.onDecoderStream(try vec("B.3", "decoder", &b));
    try testing.expectEqual(3, e.known_received);
    try testing.expect(try e.duplicate(0));
    try testing.expectEqual(217, e.table.size);
    out.clearRetainingCapacity();
    try e.encode(8, &.{ .{ .name = ":authority", .value = "www.example.com" }, .{ .name = ":path", .value = "/" }, .{ .name = "custom-key", .value = "custom-value" } }, &out);
    // Exactly the RFC's bytes for this one.
    try testing.expectEqualSlices(u8, try vec("B.4", "8", &b), out.items);
    try testing.expectEqual(1, e.table.get(2).?.refs);
    try e.onDecoderStream(try vec("B.4", "decoder", &b));
    try testing.expectEqual(0, e.table.get(2).?.refs);
    try testing.expectEqual(3, e.known_received);
    try testing.expect(try e.insert("custom-key", "custom-value2"));
    try testing.expectEqual(215, e.table.size);
    try testing.expectEqual(null, e.table.get(0));
}

test "section 4.5.1.1's example: 100 bytes, 10 inserts, encoded 4 is 9" {
    var d: qpack.Decoder = .init(gpa, 100, 1000);
    defer d.deinit();
    try d.onEncoderStream(&.{ 0x3f, 69 }); // capacity 100
    for (0..10) |_| try d.onEncoderStream(&.{ 0x41, 'a', 0x00 });
    var s: qpack.Section = .{};
    defer s.deinit(gpa);
    try testing.expectEqual(.done, try d.decode(0, &.{ 0x04, 0x00, 0x80 }, &s));
    // Section Acknowledgment only comes with a non-zero Required Insert Count, which was 9.
    try testing.expectEqual(10, d.reported);
    // Entry 9 of 0..9 does not exist yet for a count of 9: that is post-base index 0.
    var t: qpack.Section = .{};
    defer t.deinit(gpa);
    try testing.expectError(error.QpackDecompressionFailed, d.decode(0, &.{ 0x04, 0x00, 0x10 }, &t));
}

const implementations = [_][]const u8{ "f5", "ls-qpack", "nghttp3", "proxygen", "qthingey", "quinn" };

fn qifField(lines: *std.mem.SplitIterator(u8, .scalar)) ?[2][]const u8 {
    const line = lines.next() orelse return null;
    if (line.len == 0) return null;
    const tab = std.mem.findScalar(u8, line, '\t').?;
    return .{ line[0..tab], line[tab + 1 ..] };
}

/// Decode a file of (stream u64, length u32, bytes) records; compare with the .qif text.
fn runQif(encoded: []const u8, capacity: usize) !usize {
    var d: qpack.Decoder = .init(gpa, capacity, 65536);
    defer d.deinit();
    // These files may assume a table already at its maximum, without the instruction to set it.
    d.table.capacity = capacity;
    const Waiting = struct { stream: u64, bytes: []const u8 };
    var waiting: std.ArrayList(Waiting) = .empty;
    defer waiting.deinit(gpa);
    var sections: std.AutoArrayHashMapUnmanaged(u64, qpack.Section) = .empty;
    defer {
        for (sections.values()) |*s| s.deinit(gpa);
        sections.deinit(gpa);
    }
    var at: usize = 0;
    while (at < encoded.len) {
        const stream = std.mem.readInt(u64, encoded[at..][0..8], .big);
        const len = std.mem.readInt(u32, encoded[at + 8 ..][0..4], .big);
        const bytes = encoded[at + 12 ..][0..len];
        at += 12 + len;
        if (stream == 0) {
            try d.onEncoderStream(bytes);
        } else try waiting.append(gpa, .{ .stream = stream, .bytes = bytes });
        var i: usize = 0;
        while (i < waiting.items.len) {
            var s: qpack.Section = .{};
            errdefer s.deinit(gpa);
            if (try d.decode(waiting.items[i].stream, waiting.items[i].bytes, &s) == .done) {
                try sections.put(gpa, waiting.items[i].stream, s);
                _ = waiting.orderedRemove(i);
            } else i += 1;
        }
    }
    try testing.expectEqual(0, waiting.items.len);

    var lines = std.mem.splitScalar(u8, @embedFile("qifs/netbsd-hq.qif"), '\n');
    var stream: u64 = 1;
    while (lines.peek()) |p| : (stream += 1) {
        if (p.len == 0) break;
        const s = sections.get(stream) orelse return error.MissingSection;
        var n: usize = 0;
        while (qifField(&lines)) |f| : (n += 1) {
            try testing.expectEqualStrings(f[0], s.fields.items[n].name);
            try testing.expectEqualStrings(f[1], s.fields.items[n].value);
        }
        try testing.expectEqual(n, s.fields.items.len);
    }
    try testing.expectEqual(sections.count(), stream - 1);
    return sections.count();
}

test "qifs: field sections encoded by six implementations decode to the original" {
    var total: usize = 0;
    inline for (implementations) |who| {
        inline for (.{ .{ "256.0.1", 256 }, .{ "256.100.0", 256 }, .{ "512.100.1", 512 }, .{ "4096.100.1", 4096 } }) |v| {
            errdefer std.debug.print("found {s} {s}\n", .{ who, v[0] });
            total += try runQif(@embedFile("qifs/" ++ who ++ "." ++ v[0]), v[1]);
        }
    }
    try testing.expectEqual(24 * 18, total);
}

test "qifs encoded/errors: refused, but for two that RFC 9204 made valid" {
    // Copied from https://github.com/qpackers/qifs/tree/da52cd9/encoded/errors (err1..err12),
    // without the 12-byte record header: the first ten are field sections, the last two
    // encoder stream bytes.
    const sections = [_][]const u8{
        &.{0xff},
        &.{0x00},
        &.{ 0x00, 0xff },
        &.{ 0x00, 0x81 },
        &.{ 0x00, 0x00, 0x41 },
        &.{ 0x00, 0x00, 0x27 },
        &.{ 0x00, 0x00, 0x51, 0xff },
        &.{ 0x00, 0x00, 0xbf },
        &.{ 0x00, 0x00, 0xc0 },
        &.{ 0x00, 0x00, 0xfe },
    };
    for (sections, 1..) |bytes, i| {
        errdefer std.debug.print("found err{d}\n", .{i});
        var d: qpack.Decoder = .init(gpa, 256, 1000);
        defer d.deinit();
        var s: qpack.Section = .{};
        defer s.deinit(gpa);
        if (i >= 9) {
            // Written for a draft whose static table was HPACK's, numbered 1 to 61. These use
            // entries 0 and 62, which the final table of 99 has.
            try testing.expectEqual(.done, try d.decode(1, bytes, &s));
            continue;
        }
        try testing.expectError(error.QpackDecompressionFailed, d.decode(1, bytes, &s));
    }
    for ([_][]const u8{ &.{0x01}, &.{ 0xff, 0x80, 0xff, 0xff, 0xff, 0xff, 0x01 } }) |bytes| {
        var d: qpack.Decoder = .init(gpa, 256, 1000);
        defer d.deinit();
        try testing.expectError(error.QpackEncoderStreamError, d.onEncoderStream(bytes));
    }
}

test "reject: the encoder stream's rules" {
    const cases = [_][]const u8{
        &.{ 0x3f, 0xe2, 0x01 }, // capacity 257 over the maximum of 256
        &.{ 0x3f, 0xe1, 0x01, 0x80, 0x00 }, // name of an entry that does not exist
        &.{ 0x3f, 0xe1, 0x01, 0xff, 0x24, 0x00 }, // static index 99
        &.{ 0x3f, 0x01, 0x41, 'a', 0x00 }, // entry of 33 bytes in a table of 32
        &.{ 0x3f, 0x01, 0x7f, 0xff, 0xff, 0x7f }, // a name that could never fit, long before it is all here
        &.{ 0x3f, 0xe1, 0x01, 0x61, 0xff, 0x00 }, // Huffman padding of eight ones
    };
    for (cases, 0..) |bytes, i| {
        errdefer std.debug.print("found case {d}\n", .{i});
        var d: qpack.Decoder = .init(gpa, 256, 1000);
        defer d.deinit();
        try testing.expectError(error.QpackEncoderStreamError, d.onEncoderStream(bytes));
    }
}

test "reject: the decoder stream's rules" {
    for ([_][]const u8{
        &.{0x00}, // increment of zero
        &.{0x02}, // more than was inserted
        &.{0x84}, // a stream with nothing outstanding
        &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
    }) |bytes| {
        var e: qpack.Encoder = .init(gpa);
        defer e.deinit();
        try e.setCapacity(256, 256);
        try testing.expect(try e.insert("a", "b"));
        try testing.expectError(error.QpackDecoderStreamError, e.onDecoderStream(bytes));
    }
}

test "a field section over the announced limit is refused, before its memory is spent" {
    var d: qpack.Decoder = .init(gpa, 4096, 200);
    defer d.deinit();
    try d.onEncoderStream(&.{ 0x3f, 0xe1, 0x1f });
    const value: [100]u8 = @splat('v');
    try d.onEncoderStream(&(.{ 0x41, 'n', 100 } ++ value));
    var s: qpack.Section = .{};
    defer s.deinit(gpa);
    try testing.expectEqual(.done, try d.decode(0, &.{ 0x02, 0x00, 0x80 }, &s));
    var t: qpack.Section = .{};
    defer t.deinit(gpa);
    // Two references to 133 bytes each: three bytes asking for 266.
    try testing.expectError(error.SectionTooLarge, d.decode(4, &.{ 0x02, 0x00, 0x80, 0x80 }, &t));
}

test "our encoder and decoder agree over a long, lossy conversation" {
    var prng: std.Random.DefaultPrng = .init(9204);
    const rng = prng.random();
    for ([_]bool{ false, true }) |may_block| {
        var e: qpack.Encoder = .init(gpa);
        defer e.deinit();
        var d: qpack.Decoder = .init(gpa, 400, 10_000);
        defer d.deinit();
        e.may_block = may_block;
        try e.setCapacity(400, 400);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (0..3000) |i| {
            var values: [6][8]u8 = undefined;
            var fields: [6]Field = undefined;
            for (&fields, &values) |*f, *v| {
                f.* = .{
                    .name = ([_][]const u8{ "x-a", "x-b", "cookie", ":path", "accept" })[rng.uintLessThan(usize, 5)],
                    .value = std.fmt.bufPrint(v, "{d}", .{rng.uintLessThan(u8, 20)}) catch unreachable,
                    .sensitive = rng.uintLessThan(u8, 10) == 0,
                };
            }
            out.clearRetainingCapacity();
            try e.encode(i * 4, &fields, &out);
            var s: qpack.Section = .{};
            defer s.deinit(gpa);
            if (may_block and e.out.items.len > 0) {
                // Sometimes the section comes first.
                const early = try d.decode(i * 4, out.items, &s);
                if (early == .done) {
                    s.deinit(gpa);
                    d.out.clearRetainingCapacity();
                    try d.onEncoderStream(e.out.items);
                    e.out.clearRetainingCapacity();
                    d.out.clearRetainingCapacity();
                    // Acknowledged once by hand below through the second decode.
                }
            }
            try d.onEncoderStream(e.out.items);
            e.out.clearRetainingCapacity();
            try testing.expectEqual(.done, try d.decode(i * 4, out.items, &s));
            for (fields, s.fields.items) |f, g| {
                try testing.expectEqualStrings(f.name, g.name);
                try testing.expectEqualStrings(f.value, g.value);
                if (f.sensitive) try testing.expect(g.sensitive);
            }
            if (rng.boolean()) {
                try e.onDecoderStream(d.out.items);
                d.out.clearRetainingCapacity();
            }
        }
        try testing.expect(e.table.inserted > 50);
    }
}

test "hostile: random bytes on every QPACK input" {
    var prng: std.Random.DefaultPrng = .init(77);
    const rng = prng.random();
    for (0..20_000) |_| {
        var d: qpack.Decoder = .init(gpa, 512, 2000);
        defer d.deinit();
        var e: qpack.Encoder = .init(gpa);
        defer e.deinit();
        try e.setCapacity(512, 512);
        _ = try e.insert("a", "b");
        try d.onEncoderStream(&.{ 0x3f, 0xe1, 0x03, 0x41, 'a', 0x01, 'b' });
        for (0..4) |i| {
            var buf: [60]u8 = undefined;
            const b = buf[0..rng.uintAtMost(usize, buf.len)];
            rng.bytes(b);
            if (b.len > 1 and rng.boolean()) b[0..2].* = .{ 2, 0 };
            var s: qpack.Section = .{};
            defer s.deinit(gpa);
            _ = d.decode(i, b, &s) catch {};
            d.onEncoderStream(b) catch break;
            e.onDecoderStream(b) catch break;
            try testing.expect(d.partial.items.len < 4096);
        }
    }
}
