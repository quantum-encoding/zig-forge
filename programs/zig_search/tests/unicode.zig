//! Unicode's own test file for normalization, and ICU's answers for the folding.
const std = @import("std");
const zs = @import("zig_search");
const unicode = zs.unicode;
const a = std.testing.allocator;

fn codePoints(text: []const u8, out: []u32) ![]u32 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |x| : (n += 1) out[n] = try std.fmt.parseInt(u32, x, 16);
    return out[0..n];
}

test "unicode: NormalizationTest.txt, NFC and NFD columns" {
    var lines = std.mem.splitScalar(u8, @embedFile("NormalizationTest-nfc.txt"), '\n');
    var cases: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var cols = std.mem.splitScalar(u8, line, ';');
        var buf: [3][32]u32 = undefined;
        var c: [3][]u32 = undefined;
        for (&c, &buf) |*x, *b| x.* = try codePoints(cols.next().?, b);
        for (c) |from| {
            var w: unicode.Work = .{};
            for (from) |cp| try std.testing.expect(w.add(cp));
            try std.testing.expectEqualSlices(u32, c[2], w.buf[0..w.n]);
            try std.testing.expectEqualSlices(u32, c[1], w.compose());
        }
        cases += 1;
    }
    try std.testing.expect(cases > 15_000);
}

test "unicode: folding agrees with ICU's nfkc_cf" {
    var lines = std.mem.splitScalar(u8, @embedFile("icu-fold.txt"), '\n');
    var cases: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var cols = std.mem.splitScalar(u8, line, ';');
        var from_buf: [16]u32 = undefined;
        var want_buf: [128]u32 = undefined;
        const from = try codePoints(cols.next().?, &from_buf);
        const want = try codePoints(cols.next().?, &want_buf);
        var plain: unicode.Work = .{};
        for (from) |cp| try std.testing.expect(plain.add(cp));
        var w: unicode.Work = .{};
        w.foldFrom(&plain);
        errdefer std.debug.print("{s}\n", .{line});
        try std.testing.expectEqualSlices(u32, want, w.compose());
        cases += 1;
    }
    try std.testing.expect(cases > 5_000);
}

fn expectTerms(text: []const u8, want: []const []const u8) !void {
    var z: zs.analyzer.Analyzer = .init(a, .{});
    defer z.deinit();
    z.start(text);
    for (want, 0..) |t, i| {
        const got = (try z.next()) orelse return error.TooFew;
        try std.testing.expectEqualStrings(t, got.term);
        try std.testing.expectEqual(i, got.position);
        // The span holds the word as it was written.
        var again: zs.analyzer.Analyzer = .init(a, .{});
        defer again.deinit();
        again.start(text[got.start..got.end]);
        try std.testing.expectEqualStrings(t, (try again.next()).?.term);
    }
    try std.testing.expectEqual(null, try z.next());
}

test "unicode: words" {
    // The first two are the examples of UAX #29, section 4 and table 1.
    try expectTerms("The quick (\u{201C}brown\u{201D}) fox can\u{2019}t jump 32.3 feet, right?", &.{ "the", "quick", "brown", "fox", "can\u{2019}t", "jump", "32.3", "feet", "right" });
    try expectTerms("one\r\ntwo\nthree\r\n\n", &.{ "one", "two", "three" });
    try expectTerms("日本語 テキスト ひら", &.{ "日", "本", "語", "テキスト", "ひ", "ら" });
    try expectTerms("STRASSE Straße ﬁne Ⅷ ①", &.{ "strasse", "strasse", "fine", "viii", "1" });
    try expectTerms("co\u{AD}operate a\xffb \xe2\x82 z\xef\xbf\xbdy", &.{ "cooperate", "a", "b", "z", "y" });
    try expectTerms("🙂 --- !", &.{});
}

test "unicode: any bytes" {
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    var z: zs.analyzer.Analyzer = .init(a, .{ .strip_marks = true });
    defer z.deinit();
    for (0..30_000) |_| {
        const s = try a.alloc(u8, rnd.uintLessThan(usize, 60));
        defer a.free(s);
        if (rnd.boolean()) rnd.bytes(s) else {
            var n: usize = 0;
            while (s.len - n >= 4) n += unicode.encode(rnd.uintLessThan(u32, if (rnd.boolean()) 0x3000 else 0x110000), s[n..]);
            @memset(s[n..], 'x');
        }
        z.start(s);
        var end: usize = 0;
        while (try z.next()) |t| {
            try std.testing.expect(t.term.len > 0 and t.term.len <= zs.analyzer.max_term);
            try std.testing.expect(std.unicode.utf8ValidateSlice(t.term) and std.mem.indexOfScalar(u8, t.term, 0) == null);
            try std.testing.expect(t.start >= end and t.end > t.start and t.end <= s.len);
            end = t.end;
        }
    }
}
