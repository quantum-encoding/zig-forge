//! Every line of the Unicode 18.0.0 conformance files (testdata/unicode, xz-compressed; sources
//! and SHA-256 in testdata/SOURCES.md), and the properties no file covers.
const std = @import("std");
const shape = @import("zig_shape");
const testing = std.testing;
const vectors = @import("unicode_vectors");

fn unpack(compressed: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(compressed);
    const buffer = try testing.allocator.alloc(u8, 1 << 16);
    var xz = try std.compress.xz.Decompress.init(&in, testing.allocator, buffer);
    defer xz.deinit();
    return xz.reader.allocRemaining(testing.allocator, .limited(16 << 20));
}

/// The pinned digest of the uncompressed file, so a repacked archive cannot change the test.
fn expectSha256(data: []const u8, hex: *const [64]u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    try testing.expectEqualStrings(hex, &std.fmt.bytesToHex(digest, .lower));
}

fn boundaries(
    compressed: []const u8,
    sha: *const [64]u8,
    expected_lines: usize,
    comptime check: fn (cps: []const u32, breaks: []const bool) bool,
) !void {
    const data = try unpack(compressed);
    defer testing.allocator.free(data);
    try expectSha256(data, sha);
    var lines = std.mem.splitScalar(u8, data, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var cps: [2048]u32 = undefined;
        // breaks[i]: a boundary before character i; the last entry is the end of the text.
        var breaks: [2049]bool = undefined;
        var n: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        while (tokens.next()) |t| {
            if (std.mem.eql(u8, t, "÷")) {
                breaks[n] = true;
            } else if (std.mem.eql(u8, t, "×")) {
                breaks[n] = false;
            } else {
                cps[n] = try std.fmt.parseInt(u32, t, 16);
                n += 1;
            }
        }
        total += 1;
        if (!check(cps[0..n], breaks[0 .. n + 1])) {
            failed += 1;
            if (failed <= 10) std.debug.print("line {d}: {s}\n", .{ total, raw });
        }
    }
    try testing.expectEqual(expected_lines, total);
    try testing.expectEqual(@as(usize, 0), failed);
}

fn checkIterator(comptime Iterator: type) fn ([]const u32, []const bool) bool {
    return struct {
        fn check(cps: []const u32, breaks: []const bool) bool {
            var it: Iterator = .{ .text = cps };
            var at: usize = 1;
            while (it.next()) |b| {
                const pos = if (@TypeOf(b) == usize) b else b.pos;
                while (at < pos) : (at += 1) if (breaks[at]) return false;
                if (!breaks[pos]) return false;
                at = pos + 1;
            }
            return at == cps.len + 1;
        }
    }.check;
}

test "GraphemeBreakTest.txt, every line" {
    try boundaries(vectors.grapheme, "b0cf047ee94485bbdc846de2b902f5f8a815f6b674f9d04223cddadd91c9df31", vectors.grapheme_lines, checkIterator(shape.segment.Graphemes));
}

test "WordBreakTest.txt, every line" {
    try boundaries(vectors.word, "3dd70c071781276067c680d87303f60434adce7b067bd063194af374edad86a5", vectors.word_lines, checkIterator(shape.segment.Words));
}

test "LineBreakTest.txt, every line" {
    try boundaries(vectors.line, "fd9ff9eca411080085b41471bba79ae19d9db2e16924f9770b8509f1affd3f95", vectors.line_lines, checkIterator(shape.segment.Lines));
}

/// Compare levels ("x" where X9 removes) and the visual order against the file's fields.
fn bidiMatches(classes: []const shape.bidi.Class, levels: []const u8, want_levels: []const u8, want_order: []const u8) !bool {
    var it = std.mem.tokenizeAny(u8, want_levels, " \t");
    // L2 over the characters X9 kept, as the files number them.
    var kept: [1024]u32 = undefined;
    var kept_levels: [1024]u8 = undefined;
    var n: usize = 0;
    for (levels, 0..) |l, i| {
        const t = it.next() orelse return false;
        const removed = shape.bidi.isRemoved(classes[i]);
        if (std.mem.eql(u8, t, "x") != removed) return false;
        if (removed) continue;
        if (try std.fmt.parseInt(u8, t, 10) != l) return false;
        kept[n] = @intCast(i);
        kept_levels[n] = l;
        n += 1;
    }
    if (it.next() != null) return false;
    var order: [1024]u32 = undefined;
    shape.bidi.visualOrder(kept_levels[0..n], order[0..n]);
    // The run form must say the same thing.
    const runs = try shape.bidi.visualRuns(testing.allocator, kept_levels[0..n]);
    defer testing.allocator.free(runs);
    var v: usize = 0;
    for (runs) |r| for (r.start..r.end) |k| {
        if (order[v] != if (r.rtl()) r.end - 1 - (k - r.start) else k) return false;
        v += 1;
    };
    if (v != n) return false;
    var want = std.mem.tokenizeAny(u8, want_order, " \t");
    for (order[0..n]) |o| {
        const t = want.next() orelse return false;
        if (try std.fmt.parseInt(u32, t, 10) != kept[o]) return false;
    }
    return want.next() == null;
}

fn className(name: []const u8) !shape.bidi.Class {
    var lower: [8]u8 = undefined;
    return std.meta.stringToEnum(shape.bidi.Class, std.ascii.lowerString(&lower, name)) orelse error.UnknownClass;
}

test "BidiTest.txt, every line in every paragraph direction" {
    const data = try unpack(vectors.bidi);
    defer testing.allocator.free(data);
    try expectSha256(data, "9af2f882a4ab50912e388f069a673b94eacd82fa6d07d20a3ff7f3c759e905aa");
    var lines = std.mem.splitScalar(u8, data, '\n');
    var want_levels: []const u8 = "";
    var want_order: []const u8 = "";
    var total: usize = 0;
    var cases: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "@Levels:")) {
            want_levels = line["@Levels:".len..];
            continue;
        }
        if (std.mem.startsWith(u8, line, "@Reorder:")) {
            want_order = line["@Reorder:".len..];
            continue;
        }
        total += 1;
        const semi = std.mem.indexOfScalar(u8, line, ';').?;
        var classes: [1024]shape.bidi.Class = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, line[0..semi], " \t");
        while (it.next()) |t| : (n += 1) classes[n] = try className(t);
        const bits = try std.fmt.parseInt(u8, std.mem.trim(u8, line[semi + 1 ..], " \t\r"), 16);
        for ([_]shape.bidi.Direction{ .auto_ltr, .ltr, .rtl }, 0..) |dir, bit| {
            if (bits >> @intCast(bit) & 1 == 0) continue;
            cases += 1;
            var levels: [1024]u8 = undefined;
            _ = try shape.bidi.resolveClasses(testing.allocator, classes[0..n], null, dir, levels[0..n]);
            if (try bidiMatches(classes[0..n], levels[0..n], want_levels, want_order)) continue;
            failed += 1;
            if (failed <= 10) std.debug.print("{t}: {s} -> {any}, want{s}\n", .{ dir, line, levels[0..n], want_levels });
        }
    }
    try testing.expectEqual(@as(usize, 490846), total);
    try testing.expectEqual(vectors.bidi_cases, cases);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "BidiCharacterTest.txt, every line" {
    const data = try unpack(vectors.bidi_character);
    defer testing.allocator.free(data);
    try expectSha256(data, "045b24d2c8ab066951bd32fe8c6b4de34647f72b5b1c7df0265f24ab53573e01");
    var lines = std.mem.splitScalar(u8, data, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        total += 1;
        var fields = std.mem.splitScalar(u8, line, ';');
        var cps: [1024]u32 = undefined;
        var classes: [1024]shape.bidi.Class = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, fields.next().?, ' ');
        while (it.next()) |t| : (n += 1) {
            cps[n] = try std.fmt.parseInt(u32, t, 16);
            classes[n] = shape.bidi.classOf(cps[n]);
        }
        const dir: shape.bidi.Direction = switch (fields.next().?[0]) {
            '0' => .ltr,
            '1' => .rtl,
            else => .auto_ltr,
        };
        const para = try std.fmt.parseInt(u8, fields.next().?, 10);
        var levels: [1024]u8 = undefined;
        const got = try shape.bidi.resolve(testing.allocator, cps[0..n], dir, levels[0..n]);
        if (got == para and try bidiMatches(classes[0..n], levels[0..n], fields.next().?, fields.next().?)) continue;
        failed += 1;
        if (failed <= 10) std.debug.print("{s}\n  -> {d}: {any}\n", .{ line, got, levels[0..n] });
    }
    try testing.expectEqual(vectors.bidi_character_lines, total);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "script runs agree with Pango on text without Script_Extensions" {
    var lines = std.mem.splitScalar(u8, vectors.script_pango, '\n');
    var total: usize = 0;
    var failed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        total += 1;
        const semi = std.mem.indexOfScalar(u8, line, ';').?;
        var cps: [256]u32 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, line[0..semi], ' ');
        while (it.next()) |t| : (n += 1) cps[n] = try std.fmt.parseInt(u32, t, 16);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        var runs: shape.script.Runs = .{ .text = cps[0..n] };
        while (runs.next()) |r| try got.print(testing.allocator, " {d}-{d}:{s}", .{ r.start, r.end, &r.script.tag() });
        if (std.mem.eql(u8, got.items, std.mem.trimEnd(u8, line[semi + 1 ..], "\r"))) continue;
        failed += 1;
        if (failed <= 10) std.debug.print("{s}\n  ->{s}\n", .{ line, got.items });
    }
    try testing.expectEqual(@as(usize, 600), total);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "script extensions: a danda joins Devanagari or Bengali, a mark never starts a run" {
    // U+0964 is Common with Script_Extensions listing Beng, Deva and others, not Latn.
    const deva = [_]u32{ 0x915, 0x964, 0x20, 0x915 };
    var runs: shape.script.Runs = .{ .text = &deva };
    try testing.expectEqual(shape.script.Run{ .start = 0, .end = 4, .script = .deva }, runs.next().?);
    try testing.expectEqual(null, runs.next());
    const mixed = [_]u32{ 0x61, 0x964, 0x995 };
    runs = .{ .text = &mixed };
    try testing.expectEqual(shape.script.Run{ .start = 0, .end = 1, .script = .latn }, runs.next().?);
    try testing.expectEqual(shape.script.Run{ .start = 1, .end = 3, .script = .beng }, runs.next().?);
    // U+0483 COMBINING CYRILLIC TITLO: Script Cyrl, on a Greek letter.
    const mark = [_]u32{ 0x3B1, 0x483, 0x3B2 };
    runs = .{ .text = &mark };
    try testing.expectEqual(shape.script.Run{ .start = 0, .end = 3, .script = .grek }, runs.next().?);
}

/// Everything in milestone one over arbitrary code points, checking what must always hold.
fn exercise(gpa: std.mem.Allocator, cps: []const u32) !void {
    inline for (.{ shape.segment.Graphemes, shape.segment.Words, shape.segment.Lines, shape.script.Runs }) |Iterator| {
        var it: Iterator = .{ .text = cps };
        var last: usize = 0;
        while (it.next()) |b| {
            const pos = if (@TypeOf(b) == usize) b else if (@hasField(@TypeOf(b), "pos")) b.pos else b.end;
            try testing.expect(pos > last);
            last = pos;
        }
        try testing.expectEqual(cps.len, last);
    }
    const levels = try gpa.alloc(u8, cps.len);
    defer gpa.free(levels);
    for ([_]shape.bidi.Direction{ .ltr, .rtl, .auto_ltr, .auto_rtl }) |dir| {
        const para = try shape.bidi.resolve(gpa, cps, dir, levels);
        try testing.expect(para <= 1);
        for (levels) |l| try testing.expect(l >= para and l <= shape.bidi.max_depth + 1);
        const order = try gpa.alloc(u32, cps.len);
        defer gpa.free(order);
        shape.bidi.visualOrder(levels, order);
        const seen = try gpa.alloc(bool, cps.len);
        defer gpa.free(seen);
        @memset(seen, false);
        for (order) |o| {
            try testing.expect(!seen[o]);
            seen[o] = true;
        }
    }
}

/// Characters that drive the rules, then noise: any u32 at all, surrogates and beyond included.
const spicy = [_]u32{ 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069, 0x28, 0x29, 0x5B, 0x5D, 0x2329, 0x3009, 0x5D0, 0x627, 0x31, 0x661, 0x2C, 0x2B, 0x24, 0x300, 0x200D, 0x200B, 0x0A, 0x0D, 0x20, 0x41, 0x22, 0xAB, 0xBB, 0x1F1E6, 0x1F468, 0x1F3FB, 0x915, 0x94D, 0x964, 0x1100, 0x1161, 0x11A8, 0xAC00, 0x1B05, 0x25CC, 0xFFFFFFFF, 0xD800, 0x110000, 0x10FFFF };

test "fuzz seeds: hostile strings never crash and always make progress" {
    var prng = std.Random.DefaultPrng.init(0x5AFE);
    const r = prng.random();
    var cps: [300]u32 = undefined;
    for (0..6000) |_| {
        const n = r.uintLessThan(usize, cps.len);
        for (cps[0..n]) |*c| c.* = switch (r.uintLessThan(u8, 10)) {
            0 => r.int(u32),
            1 => r.uintLessThan(u32, 0x110000),
            else => spicy[r.uintLessThan(usize, spicy.len)],
        };
        try exercise(testing.allocator, cps[0..n]);
    }
}

test "fuzz: boundaries, levels and script runs" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var bytes: [512]u8 = undefined;
            const n = smith.slice(&bytes);
            var cps: [512]u32 = undefined;
            for (cps[0..n], bytes[0..n]) |*c, x| c.* = if (x < 0x80) x else if (x - 0x80 < spicy.len) spicy[x - 0x80] else @as(u32, x) << 8;
            try exercise(testing.allocator, cps[0..n]);
        }
    }.one, .{});
}

test "nesting without end stays linear" {
    const n = 400_000;
    const cps = try testing.allocator.alloc(u32, n);
    defer testing.allocator.free(cps);
    const levels = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(levels);
    // A quadratic scan of these would need 10^11 steps and never finish.
    for ([_][2]u32{ .{ 0x2068, 0x2068 }, .{ 0x2068, 0x2069 }, .{ 0x28, 0x28 }, .{ 0x28, 0x29 }, .{ 0x202B, 0x202C }, .{ 0x2B, 0x300 }, .{ 0x61, 0x300 }, .{ 0x22, 0x300 } }) |p| {
        @memset(cps[0 .. n / 2], p[0]);
        @memset(cps[n / 2 ..], p[1]);
        _ = try shape.bidi.resolve(testing.allocator, cps, .auto_ltr, levels);
        inline for (.{ shape.segment.Graphemes, shape.segment.Words, shape.segment.Lines, shape.script.Runs }) |Iterator| {
            var it: Iterator = .{ .text = cps };
            while (it.next()) |_| {}
        }
    }
}
