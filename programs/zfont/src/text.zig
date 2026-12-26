//! Text: UTF-8 decoding with replacement, glyph positions from advances and `kern` pairs on a
//! quarter-pixel grid, line breaking at spaces, and terminal cell widths (zig_tui's Unicode 17
//! table, imported).

const std = @import("std");
const width = @import("width");
const tt = @import("truetype.zig");
const Font = tt.Font;

pub const replacement: u21 = 0xFFFD;

/// UTF-8 code points. Each maximal subpart of an ill-formed sequence becomes one U+FFFD
/// (Unicode §3.9, "U+FFFD Substitution of Maximal Subparts").
pub const Utf8 = struct {
    bytes: []const u8,
    i: usize = 0,

    pub fn init(bytes: []const u8) Utf8 {
        return .{ .bytes = bytes };
    }

    pub fn next(self: *Utf8) ?u21 {
        const d = self.bytes;
        if (self.i >= d.len) return null;
        const b0 = d[self.i];
        if (b0 < 0x80) {
            self.i += 1;
            return b0;
        }
        // Lead byte: sequence length and the allowed range of the second byte (Table 3-7).
        const len: usize, const lo: u8, const hi: u8 = switch (b0) {
            0xC2...0xDF => .{ 2, 0x80, 0xBF },
            0xE0 => .{ 3, 0xA0, 0xBF },
            0xE1...0xEC, 0xEE...0xEF => .{ 3, 0x80, 0xBF },
            0xED => .{ 3, 0x80, 0x9F },
            0xF0 => .{ 4, 0x90, 0xBF },
            0xF1...0xF3 => .{ 4, 0x80, 0xBF },
            0xF4 => .{ 4, 0x80, 0x8F },
            else => {
                self.i += 1;
                return replacement;
            },
        };
        var cp: u21 = switch (len) {
            2 => b0 & 0x1F,
            3 => b0 & 0x0F,
            else => b0 & 0x07,
        };
        var k: usize = 1;
        while (k < len) : (k += 1) {
            const at = self.i + k;
            const ok_lo: u8 = if (k == 1) lo else 0x80;
            const ok_hi: u8 = if (k == 1) hi else 0xBF;
            if (at >= d.len or d[at] < ok_lo or d[at] > ok_hi) {
                // The bytes so far are a maximal subpart: one replacement for all of them.
                self.i = at;
                return replacement;
            }
            cp = cp << 6 | (d[at] & 0x3F);
        }
        self.i += len;
        return cp;
    }
};

/// Columns `cp` takes in a terminal: 0, 1 or 2.
pub fn cellWidth(cp: u21) u8 {
    return width.charWidth(cp);
}

/// A font at a pixel size (pixels per em).
pub const Face = struct {
    font: *const Font,
    px: f32,

    pub fn scale(f: Face) f32 {
        return f.px / @as(f32, @floatFromInt(f.font.units_per_em));
    }
    pub fn ascent(f: Face) f32 {
        return @as(f32, @floatFromInt(f.font.ascender)) * f.scale();
    }
    pub fn descent(f: Face) f32 {
        return @as(f32, @floatFromInt(-@as(i32, f.font.descender))) * f.scale();
    }
    pub fn lineHeight(f: Face) f32 {
        return @as(f32, @floatFromInt(@as(i32, f.font.ascender) - f.font.descender + f.font.line_gap)) * f.scale();
    }
};

pub const Positioned = struct {
    glyph: u16,
    cp: u21,
    /// Pen position on the quarter-pixel grid: whole pixels and quarters.
    x: i32,
    subpx: u2,
};

pub const Layout = struct { n: usize, end: f32 };

/// Glyph positions for `text` starting at pen x `x0` (pixels). Writes at most `out.len`;
/// returns how many, and the pen x after the last.
pub fn layout(face: Face, text: []const u8, x0: f32, out: []Positioned) Layout {
    const s = face.scale();
    var pen = x0;
    var n: usize = 0;
    var prev: ?u16 = null;
    var it = Utf8.init(text);
    while (it.next()) |cp| {
        if (n == out.len) break;
        const g = face.font.glyphIndex(cp);
        if (prev) |p| pen += @as(f32, @floatFromInt(face.font.kerning(p, g))) * s;
        // A font may say that its glyphs are 4096 em wide.
        const q = std.math.lossyCast(i32, @floor(pen * 4 + 0.5));
        out[n] = .{ .glyph = g, .cp = cp, .x = q >> 2, .subpx = @intCast(q & 3) };
        n += 1;
        pen += @as(f32, @floatFromInt(face.font.advance(g))) * s;
        prev = g;
    }
    return .{ .n = n, .end = pen };
}

/// Advance width of `text` in pixels, kerning included.
pub fn measure(face: Face, text: []const u8) f32 {
    var r: Run = .{};
    r.add(face, text);
    return r.width;
}

/// The width of text that comes in pieces, the same as that of all of it.
const Run = struct {
    width: f32 = 0,
    prev: ?u16 = null,

    fn add(r: *Run, face: Face, text: []const u8) void {
        const s = face.scale();
        var it = Utf8.init(text);
        while (it.next()) |cp| {
            const g = face.font.glyphIndex(cp);
            if (r.prev) |p| r.width += @as(f32, @floatFromInt(face.font.kerning(p, g))) * s;
            r.width += @as(f32, @floatFromInt(face.font.advance(g))) * s;
            r.prev = g;
        }
    }
};

pub const Line = struct { start: usize, end: usize, width: f32 };

/// Break `text` into lines no wider than `max_width`, at spaces; `\n` always breaks. A word
/// wider than the line gets a line of its own. Spaces at a break belong to no line.
pub fn wrap(face: Face, text: []const u8, max_width: f32, out: []Line) usize {
    var n: usize = 0;
    var para_start: usize = 0;
    while (para_start <= text.len and n < out.len) {
        const para_end = std.mem.indexOfScalarPos(u8, text, para_start, '\n') orelse text.len;
        const para = text[para_start..para_end];
        // Words of this paragraph, greedily packed.
        var line: ?Line = null;
        var run: Run = .{};
        var i: usize = 0;
        while (i < para.len and n < out.len) {
            while (i < para.len and para[i] == ' ') i += 1;
            if (i == para.len) break;
            const ws = i;
            while (i < para.len and para[i] != ' ') i += 1;
            const end = para_start + i;
            if (line) |*l| {
                // Only what is new: a line can be as long as the text.
                var joined = run;
                joined.add(face, text[l.end..end]);
                if (joined.width <= max_width) {
                    l.end = end;
                    l.width = joined.width;
                    run = joined;
                    continue;
                }
                out[n] = l.*;
                n += 1;
                if (n == out.len) return n;
            }
            run = .{};
            run.add(face, para[ws..i]);
            line = .{ .start = para_start + ws, .end = end, .width = run.width };
        }
        if (line) |l| {
            out[n] = l;
            n += 1;
        }
        if (para_end == text.len) break;
        para_start = para_end + 1;
    }
    return n;
}

const testing = std.testing;

fn decodeAll(bytes: []const u8, out: []u21) usize {
    var it = Utf8.init(bytes);
    var n: usize = 0;
    while (it.next()) |cp| : (n += 1) out[n] = cp;
    return n;
}

test "UTF-8: maximal subparts each become one U+FFFD (Unicode Table 3-8; CPython agrees)" {
    const F = replacement;
    const cases = .{
        .{ "\x61\xF1\x80\x80\xE1\x80\xC2\x62\x80\x63\x80\xBF\x64", &[_]u21{ 'a', F, F, F, 'b', F, 'c', F, F, 'd' } },
        .{ "\xED\xA0\x80", &[_]u21{ F, F, F } }, // a surrogate
        .{ "\xC0\xAF", &[_]u21{ F, F } }, // overlong
        .{ "\xE0\x80\xAF", &[_]u21{ F, F, F } },
        .{ "\xF4\x90\x80\x80", &[_]u21{ F, F, F, F } }, // past U+10FFFF
        .{ "\xE2\x82", &[_]u21{F} }, // truncated at the end
        .{ "\xF0\x9F\x98\x80A", &[_]u21{ 0x1F600, 'A' } },
        .{ "\xE2\x82\xAC", &[_]u21{0x20AC} },
        .{ "\xFF\xFE", &[_]u21{ F, F } },
        .{ "\xEF\xBF\xBD", &[_]u21{F} },
    };
    inline for (cases) |c| {
        var buf: [16]u21 = undefined;
        const n = decodeAll(c[0], &buf);
        try testing.expectEqualSlices(u21, c[1], buf[0..n]);
    }
}

test "UTF-8: random bytes always make progress and stay in range" {
    var prng = std.Random.DefaultPrng.init(0x7f8);
    const r = prng.random();
    var bytes: [64]u8 = undefined;
    for (0..5000) |_| {
        const n = r.uintAtMost(usize, bytes.len);
        r.bytes(bytes[0..n]);
        var it = Utf8.init(bytes[0..n]);
        var count: usize = 0;
        while (it.next()) |cp| {
            count += 1;
            try testing.expect(cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF));
        }
        try testing.expect(count <= n);
        try testing.expectEqual(n, it.i);
    }
}

test "cell widths come from zig_tui's Unicode 17 table" {
    try testing.expectEqual(@as(u8, 1), cellWidth('a'));
    try testing.expectEqual(@as(u8, 2), cellWidth(0x6F22)); // 漢
    try testing.expectEqual(@as(u8, 2), cellWidth(0x1F600));
    try testing.expectEqual(@as(u8, 0), cellWidth(0x0301)); // combining acute
    try testing.expectEqual(@as(u8, 0), cellWidth(0x07)); // a control
    try testing.expectEqual(@as(u8, 1), cellWidth(0x2500)); // box drawing
}

const testfont = @import("testfont.zig");

fn kernFont() ![]u8 {
    const sq = [_][2]i16{ .{ 0, 0 }, .{ 0, 500 }, .{ 500, 500 }, .{ 500, 0 } };
    return testfont.mini(testing.allocator, .{
        .upm = 1000,
        .glyphs = &.{ .empty, .{ .simple = &.{&sq} }, .{ .simple = &.{&sq} }, .empty },
        // .notdef 500, 'A' 600, 'V' 650, ' ' 250 (font units)
        .advances = &.{ 500, 600, 650, 250 },
        .map = &.{ .{ ' ', 3 }, .{ 'A', 1 }, .{ 'V', 2 } },
        .kern = &.{.{ 1, 2, -80 }},
    });
}

test "layout: advances, kern pairs, and the quarter-pixel grid" {
    const data = try kernFont();
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    const face = Face{ .font = &f, .px = 10 }; // 0.01 px per unit
    var out: [8]Positioned = undefined;
    const l = layout(face, "AVA", 0.4, &out);
    try testing.expectEqual(@as(usize, 3), l.n);
    // Pens round to the nearest quarter: 0.4 -> 0.5; A advances 6.0 and kerns -0.8 before V:
    // 5.6 -> 5.5; V advances 6.5: 12.1 -> 12.0.
    try testing.expectEqual(Positioned{ .glyph = 1, .cp = 'A', .x = 0, .subpx = 2 }, out[0]);
    try testing.expectEqual(Positioned{ .glyph = 2, .cp = 'V', .x = 5, .subpx = 2 }, out[1]);
    try testing.expectEqual(Positioned{ .glyph = 1, .cp = 'A', .x = 12, .subpx = 0 }, out[2]);
    // 0.4 + 6.0 - 0.8 + 6.5 + 6.0
    try testing.expectApproxEqAbs(@as(f32, 18.1), l.end, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 17.7), measure(face, "AVA"), 0.001);
    // Unmapped and invalid input take the .notdef advance.
    try testing.expectApproxEqAbs(@as(f32, 10.0), measure(face, "x\xff"), 0.001);
    // A full buffer stops the layout, never overruns it.
    try testing.expectEqual(@as(usize, 2), layout(face, "AVAVAV", 0, out[0..2]).n);
}

test "wrap: breaks at spaces, newlines always break, a long word gets its own line" {
    const data = try kernFont();
    defer testing.allocator.free(data);
    const f = try Font.init(data);
    const face = Face{ .font = &f, .px = 10 }; // A = 6 px, V = 6.5 px, space = 2.5 px
    var lines: [8]Line = undefined;
    const text = "AA AA AAAAA A\nV";
    const n = wrap(face, text, 27, &lines);
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqualStrings("AA AA", text[lines[0].start..lines[0].end]);
    try testing.expectApproxEqAbs(@as(f32, 26.5), lines[0].width, 0.001);
    try testing.expectEqualStrings("AAAAA", text[lines[1].start..lines[1].end]);
    try testing.expectEqualStrings("A", text[lines[2].start..lines[2].end]);
    try testing.expectEqualStrings("V", text[lines[3].start..lines[3].end]);
    for (lines[0..n]) |ln| try testing.expect(ln.width <= 30.0);
    try testing.expectEqual(@as(usize, 1), wrap(face, "AAA", 1000, &lines));
    try testing.expectEqual(@as(usize, 0), wrap(face, "", 1000, &lines));
}
