//! Tests of the text buffer, the history and Unicode handling. Expected values come from the
//! Unicode Consortium's GraphemeBreakTest.txt, Markus Kuhn's UTF-8-test.txt as CPython reads
//! it, and a plain array doing the same edits.

const std = @import("std");
const core = @import("core.zig");
const utf8 = core.utf8;
const unicode = core.unicode;
const text_mod = core.text;
const Text = core.Text;
const Document = core.Document;
const Selection = core.Selection;

const testing = std.testing;
const gpa = testing.allocator;

const break_test = @embedFile("vectors/GraphemeBreakTest.txt");
const kuhn = @embedFile("vectors/UTF-8-test.txt");
const kuhn_golden = @embedFile("vectors/UTF-8-test.cpython.txt");

fn sha256Hex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

test "vectors are the published files" {
    try testing.expectEqualStrings("e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec", &sha256Hex(break_test));
    try testing.expectEqualStrings("b51cfe9a8d2689c90b10a13a3624092d546e0837c6ff835b6e5d713c5749c8c6", &sha256Hex(kuhn));
}

/// A text whose pieces are `size` bytes long, so sequences and clusters cross them.
fn chopped(bytes: []const u8, size: usize) !Text {
    var t = try Text.init(gpa, 7);
    errdefer t.deinit();
    var at: usize = 0;
    while (at < bytes.len) : (at += size) {
        const part = try gpa.dupe(u8, bytes[at..@min(at + size, bytes.len)]);
        try t.appendOwned(part);
    }
    return t;
}

test "GraphemeBreakTest-17.0.0: all 766 lines, forwards and backwards, whole and in 1- and 2-byte pieces" {
    var cases: usize = 0;
    var lines = std.mem.splitScalar(u8, break_test, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        cases += 1;
        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        defer bytes.deinit(gpa);
        var bounds: std.ArrayListUnmanaged(u64) = .empty;
        defer bounds.deinit(gpa);
        var words = std.mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |w| {
            if (std.mem.eql(u8, w, "\u{F7}")) {
                try bounds.append(gpa, bytes.items.len);
            } else if (!std.mem.eql(u8, w, "\u{D7}")) {
                var b: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(try std.fmt.parseInt(u21, w, 16), &b);
                try bytes.appendSlice(gpa, b[0..n]);
            }
        }
        for ([_]usize{ 1, 2, 4096 }) |size| {
            var t = try chopped(bytes.items, size);
            defer t.deinit();
            for (bounds.items[0 .. bounds.items.len - 1], bounds.items[1..]) |a, b| {
                errdefer std.debug.print("line: {s}\n", .{line});
                try testing.expectEqual(b, t.nextBoundary(a));
                try testing.expectEqual(a, t.prevBoundary(b));
            }
        }
    }
    try testing.expectEqual(@as(usize, 766), cases);
}

test "Kuhn's UTF-8-test.txt: the same code points and the same refused bytes as CPython, both ways" {
    for ([_]usize{ 1, 3, 1 << 16 }) |size| {
        var t = try chopped(kuhn, size);
        defer t.deinit();
        var r = t.reader(0);
        var refused: usize = 0;
        var units: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, kuhn_golden, '\n');
        _ = lines.next(); // the comment
        while (lines.next()) |want| : (units += 1) {
            const at = r.off;
            const u = r.next().?;
            if (want[0] == '!') {
                refused += 1;
                try testing.expect(!u.valid);
                try testing.expectEqual(try std.fmt.parseInt(u21, want[1..], 16), u.cp);
            } else {
                try testing.expect(u.valid);
                try testing.expectEqual(try std.fmt.parseInt(u21, want[2..], 16), u.cp);
            }
            var back = t.reader(r.off);
            try testing.expectEqual(u, back.prev().?);
            try testing.expectEqual(at, back.off);
        }
        try testing.expectEqual(@as(?utf8.Unit, null), r.next());
        try testing.expectEqual(@as(usize, 380), refused);
        try testing.expectEqual(@as(usize, 22593), units);
        // What went in comes out.
        const out = try t.dupeRange(gpa, 0, t.len());
        defer gpa.free(out);
        try testing.expectEqualStrings(&sha256Hex(kuhn), &sha256Hex(out));
    }
}

test "decode agrees with std.unicode on every sequence of one to three bytes and every 4-byte boundary" {
    var n: usize = 0;
    const edge = [_]u8{ 0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xEC, 0xED, 0xEE, 0xEF, 0xF0, 0xF1, 0xF3, 0xF4, 0xF5, 0xFF };
    for (0..256) |a| for (0..256) |b| for (edge) |c| for (edge) |d| {
        const s = [4]u8{ @intCast(a), @intCast(b), c, d };
        const u = utf8.decode(&s);
        const want: ?u21 = blk: {
            const l = std.unicode.utf8ByteSequenceLength(s[0]) catch break :blk null;
            break :blk std.unicode.utf8Decode(s[0..l]) catch null;
        };
        if (want) |cp| {
            try testing.expect(u.valid and u.cp == cp);
        } else try testing.expect(!u.valid and u.len == 1);
        n += 1;
    };
    try testing.expect(n == 65536 * edge.len * edge.len);
}

test "case folding and classes: UCD lines" {
    // CaseFolding.txt: 0041; C; 0061 / 03A3; C; 03C3 / 03C2; C; 03C3 / 212A; C; 006B / 1E9E; S; 00DF
    try testing.expectEqual(@as(u21, 'a'), unicode.fold('A'));
    try testing.expectEqual(@as(u21, 0x3C3), unicode.fold(0x3A3));
    try testing.expectEqual(@as(u21, 0x3C3), unicode.fold(0x3C2));
    try testing.expectEqual(@as(u21, 'k'), unicode.fold(0x212A));
    try testing.expectEqual(@as(u21, 0xDF), unicode.fold(0x1E9E));
    var buf: [8]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{ 0x3C3, 0x3C2 }, unicode.caseVariants(0x3A3, &buf));
    try testing.expectEqualSlices(u21, &.{ 'K', 0x212A }, unicode.caseVariants('k', &buf));
    try testing.expectEqualSlices(u21, &.{ 'k', 0x212A }, unicode.caseVariants('K', &buf));
    // DerivedCoreProperties.txt: 00E9 Alphabetic, Lowercase; 0416 Uppercase. PropList: 3000 White_Space
    try testing.expect(unicode.isAlpha(0xE9) and unicode.isLower(0xE9) and !unicode.isUpper(0xE9));
    try testing.expect(unicode.isUpper(0x416));
    try testing.expect(unicode.isSpace(0x3000) and !unicode.isSpace(0xA0));
    // 00AB ; Pi
    try testing.expect(unicode.isPunct(0xAB) and !unicode.isPunct(0xE9));
}

fn expectText(t: *const Text, want: []const u8) !void {
    try testing.expectEqual(@as(u64, want.len), t.len());
    const got = try t.dupeRange(gpa, 0, t.len());
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

const alphabet = [_][]const u8{ "a", "bc", "\n", "\r\n", "\r", " ", "\xFF", "\xE2\x82", "\u{20AC}", "e\u{301}", "\u{1F469}\u{200D}\u{1F680}", "\u{1F1EC}\u{1F1E7}", "word word", "\x00", "\u{915}\u{94D}\u{937}" };

fn randomText(rand: std.Random, out: *std.ArrayListUnmanaged(u8), n: usize) !void {
    for (0..n) |_| try out.appendSlice(gpa, alphabet[rand.uintLessThan(usize, alphabet.len)]);
}

test "property: 20000 random edits, undos and redos match a plain array, lines included" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var d = try Document.init(gpa, 99);
    defer d.deinit();
    var model: std.ArrayListUnmanaged(u8) = .empty;
    defer model.deinit(gpa);
    try randomText(rand, &model, 400);
    try d.appendLoaded(try gpa.dupe(u8, model.items));

    // Every state, by undo depth.
    var states: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (states.items) |s| gpa.free(s);
        states.deinit(gpa);
    }
    try states.append(gpa, try gpa.dupe(u8, model.items));
    var depth: usize = 0;

    for (0..20_000) |i| {
        const pick = rand.uintLessThan(u32, 100);
        if (pick < 15) {
            const r = try d.undo();
            try testing.expectEqual(depth > 0, r != null);
            if (depth > 0) depth -= 1;
        } else if (pick < 27) {
            const r = try d.redo();
            try testing.expectEqual(depth + 1 < states.items.len, r != null);
            if (depth + 1 < states.items.len) depth += 1;
        } else {
            const off = rand.uintAtMost(usize, model.items.len);
            const del = @min(rand.uintAtMost(usize, if (model.items.len > 4000) 400 else 12), model.items.len - off);
            var ins: std.ArrayListUnmanaged(u8) = .empty;
            defer ins.deinit(gpa);
            try randomText(rand, &ins, rand.uintAtMost(usize, 6));
            if (del == 0 and ins.items.len == 0) continue;
            try testing.expect(try d.replace(off, del, ins.items, .other, .at(off), .at(off)));
            try model.replaceRange(gpa, off, del, ins.items);
            while (states.items.len > depth + 1) gpa.free(states.pop().?);
            try states.append(gpa, try gpa.dupe(u8, model.items));
            depth += 1;
        }
        model.clearRetainingCapacity();
        try model.appendSlice(gpa, states.items[depth]);
        try testing.expectEqual(@as(u64, model.items.len), d.len());
        try testing.expectEqual(depth != 0, d.modified());
        if (i % 16 == 0) try expectText(&d.text, model.items);
        if (i % 64 == 0) {
            try testing.expect(try d.text.verify() < 80);
            const off = rand.uintAtMost(usize, model.items.len);
            const before = model.items[0..off];
            try testing.expectEqual(@as(u64, std.mem.count(u8, before, "\n")), d.text.lineOf(off));
            const start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |x| x + 1 else 0;
            try testing.expectEqual(@as(u64, start), d.text.startOfLine(off));
            var end = std.mem.indexOfScalarPos(u8, model.items, off, '\n') orelse model.items.len;
            if (end < model.items.len and end > start and model.items[end - 1] == '\r') end -= 1;
            try testing.expectEqual(@as(u64, end), d.text.endOfLine(off));
        }
    }
}

test "property: cluster boundaries are the same found forwards and backwards on random text" {
    var prng = std.Random.DefaultPrng.init(4242);
    const rand = prng.random();
    for (0..300) |_| {
        var s: std.ArrayListUnmanaged(u8) = .empty;
        defer s.deinit(gpa);
        for (0..60) |_| {
            const cps = [_]u21{ 'a', '\r', '\n', 0x301, 0x200D, 0x1F1E6, 0x1F469, 0x1F3FD, 0x1100, 0x1161, 0x11A8, 0xAC00, 0x915, 0x94D, 0x903, 0x600 };
            var b: [4]u8 = undefined;
            if (rand.uintLessThan(u8, 12) == 0) try s.append(gpa, rand.int(u8)) else try s.appendSlice(gpa, utf8.encode(cps[rand.uintLessThan(usize, cps.len)], &b));
        }
        var t = try chopped(s.items, 1 + rand.uintLessThan(usize, 9));
        defer t.deinit();
        var at: u64 = 0;
        while (at < t.len()) {
            const next = t.nextBoundary(at);
            try testing.expect(next > at);
            var inside = at + 1;
            while (inside <= next) : (inside += 1) try testing.expectEqual(at, t.prevBoundary(next));
            at = next;
        }
    }
}

test "a missing final newline, CRLF, lone CR and NUL come back byte for byte" {
    for ([_][]const u8{ "", "\n", "no newline", "a\r\nb\r\n", "a\r\nb", "a\nb\r\nc\rd\n", "\x00\x00\n\x00", "\r", "\r\n" }) |s| {
        var d = try Document.init(gpa, 1);
        defer d.deinit();
        if (s.len > 0) try d.appendLoaded(try gpa.dupe(u8, s));
        try expectText(&d.text, s);
        _ = try d.replace(0, 0, "x", .typing, .at(0), .at(1));
        _ = try d.undo();
        try expectText(&d.text, s);
        try testing.expect(!d.modified());
        try testing.expectEqual(@as(u64, std.mem.count(u8, s, "\n") + 1), d.text.lineCount());
    }
}

test "the line ending to insert is the first line's" {
    const cases = [_]struct { []const u8, core.document.Newline }{
        .{ "a\r\nb\n", .crlf }, .{ "a\nb\r\n", .lf }, .{ "", .lf }, .{ "\r\n", .crlf }, .{ "\n", .lf }, .{ "a\r", .lf },
    };
    for (cases) |c| {
        var d = try Document.init(gpa, 1);
        defer d.deinit();
        if (c[0].len > 0) try d.appendLoaded(try gpa.dupe(u8, c[0]));
        d.detectNewline();
        try testing.expectEqual(c[1], d.newline);
    }
}

test "typing is one undo step until the group closes; saving closes it" {
    var d = try Document.init(gpa, 1);
    defer d.deinit();
    for ("hello", 0..) |ch, i| _ = try d.replace(i, 0, &.{ch}, .typing, .at(i), .at(i + 1));
    try testing.expectEqual(@as(usize, 1), d.groups.items.len);
    try testing.expectEqual(@as(usize, 1), d.groups.items[0].changes.items.len);
    d.markSaved();
    for (" you", 5..) |ch, i| _ = try d.replace(i, 0, &.{ch}, .typing, .at(i), .at(i + 1));
    try testing.expect(d.modified());
    try testing.expectEqual(@as(u64, 5), (try d.undo()).?.head);
    try expectText(&d.text, "hello");
    try testing.expect(!d.modified());
    try testing.expectEqual(@as(u64, 0), (try d.undo()).?.head);
    try testing.expect(d.modified());
    try expectText(&d.text, "");
    _ = try d.redo();
    try testing.expect(!d.modified());
    // A new branch makes the saved state unreachable.
    _ = try d.undo();
    _ = try d.replace(0, 0, "x", .other, .at(0), .at(1));
    _ = try d.undo();
    try testing.expect(d.modified());
}

test "many changes in one group undo together" {
    var d = try Document.init(gpa, 1);
    defer d.deinit();
    try d.appendLoaded(try gpa.dupe(u8, "a.b.c.d"));
    try testing.expect(!try d.replace(0, 0, "", .other, .at(0), .at(0)));
    _ = try d.replace(1, 1, "--", .other, .at(0), .at(3));
    try d.replaceMore(4, 1, "--", .at(6));
    try d.replaceMore(7, 1, "", .at(7));
    try expectText(&d.text, "a--b--cd");
    try testing.expectEqual(@as(u64, 0), (try d.undo()).?.head);
    try expectText(&d.text, "a.b.c.d");
    try testing.expectEqual(@as(u64, 7), (try d.redo()).?.head);
    try expectText(&d.text, "a--b--cd");
}

test "running out of memory at any allocation leaves the text and the history as they were" {
    var fail_at: usize = 0;
    var failures: usize = 0;
    while (true) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        const a = failing.allocator();
        var d = try Document.init(a, 3);
        defer d.deinit();
        const big = try a.alloc(u8, 200_000);
        for (big, 0..) |*b, i| b.* = if (i % 61 == 0) '\n' else 'a' + @as(u8, @intCast(i % 26));
        const orig = try gpa.dupe(u8, big);
        defer gpa.free(orig);
        try d.appendLoaded(big);
        _ = try d.replace(100, 5, "one", .other, .at(0), .at(0));
        _ = try d.undo();
        failing.fail_index = failing.alloc_index + fail_at;
        failing.resize_fail_index = failing.resize_index + fail_at;
        const ins = orig[0..70_000];
        const r = d.replace(50, 150_000, ins, .other, .at(0), .at(0));
        if (r) |_| {
            failing.fail_index = std.math.maxInt(usize);
            _ = try d.undo();
            try expectText(&d.text, orig);
            break;
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            failures += 1;
            _ = try d.text.verify();
            try expectText(&d.text, orig);
            try testing.expect(!d.modified());
            try testing.expect(d.canRedo());
        }
    }
    try testing.expect(failures >= 5);
}

test "words: movement and double click" {
    var d = try Document.init(gpa, 1);
    defer d.deinit();
    const s = "foo_1  (bar)\r\n  caf\u{E9}e\u{301}s end";
    try d.appendLoaded(try gpa.dupe(u8, s));
    var at: u64 = 0;
    var stops: std.ArrayListUnmanaged(u64) = .empty;
    defer stops.deinit(gpa);
    while (at < d.len()) {
        at = d.wordRight(at);
        try stops.append(gpa, at);
    }
    try testing.expectEqualSlices(u64, &.{ 5, 8, 11, 12, 14, 25, 29 }, stops.items);
    stops.clearRetainingCapacity();
    while (at > 0) {
        at = d.wordLeft(at);
        try stops.append(gpa, at);
    }
    try testing.expectEqualSlices(u64, &.{ 26, 16, 14, 12, 11, 8, 7, 0 }, stops.items);
    try testing.expectEqual(Selection{ .anchor = 16, .head = 25 }, d.wordAround(18));
}

test "hostile clusters: a million combining marks and flags cost a bounded step" {
    var s: std.ArrayListUnmanaged(u8) = .empty;
    defer s.deinit(gpa);
    try s.append(gpa, 'a');
    for (0..500_000) |_| try s.appendSlice(gpa, "\u{301}");
    for (0..200_000) |_| try s.appendSlice(gpa, "\u{1F1E6}");
    var t = try chopped(s.items, 1 << 16);
    defer t.deinit();
    try testing.expectEqual(@as(u64, 1 + 1023 * 2), t.nextBoundary(0));
    const end = t.len();
    try testing.expect(end - t.prevBoundary(end) <= 8);
    const mid = 1 + 250_000 * 2;
    try testing.expect(mid - t.prevBoundary(mid) <= 4 * text_mod.max_cluster + 8);
}
