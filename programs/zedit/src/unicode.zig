//! Character properties, grapheme cluster boundaries (UAX #29, extended clusters) and simple
//! case folding, over the generated tables in `unicode_tables.zig`.

const std = @import("std");
const tables = @import("unicode_tables.zig");

pub const version = tables.unicode_version;

pub const Gcb = enum(u4) { other, cr, lf, control, extend, zwj, regional, prepend, spacing_mark, l, v, t, lv, lvt };
pub const InCB = enum(u2) { none, consonant, linker, extend };

pub const Props = struct {
    gcb: Gcb = .other,
    incb: InCB = .none,
    pict: bool = false,

    /// What a byte that is not UTF-8 counts as: a cluster of its own, like a control.
    pub const invalid_byte: Props = .{ .gcb = .control };
};

fn find(ranges: []const tables.Range, cp: u21) u8 {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else return r.v;
    }
    return 0;
}

pub fn props(cp: u21) Props {
    if (cp < 0x7F) {
        if (cp >= 0x20) return .{};
        return .{ .gcb = switch (cp) {
            '\r' => .cr,
            '\n' => .lf,
            else => .control,
        } };
    }
    if (cp >= 0xAC00 and cp <= 0xD7A3) return .{ .gcb = if ((cp - 0xAC00) % 28 == 0) .lv else .lvt };
    const v = find(&tables.breaks, cp);
    return .{ .gcb = @fromBackingInt(@intCast(v & 15)), .incb = @fromBackingInt(@intCast(v >> 4 & 3)), .pict = v & 64 != 0 };
}

/// What two neighbours alone say about a boundary between them.
pub const Pair = enum { joined, boundary, depends_on_earlier };

pub fn pair(a: Props, b: Props) Pair {
    const A = a.gcb;
    const B = b.gcb;
    if (A == .cr and B == .lf) return .joined; // GB3
    if (A == .cr or A == .lf or A == .control) return .boundary; // GB4
    if (B == .cr or B == .lf or B == .control) return .boundary; // GB5
    switch (A) {
        .l => if (B == .l or B == .v or B == .lv or B == .lvt) return .joined, // GB6
        .lv, .v => if (B == .v or B == .t) return .joined, // GB7
        .lvt, .t => if (B == .t) return .joined, // GB8
        else => {},
    }
    if (B == .extend or B == .zwj or B == .spacing_mark) return .joined; // GB9, GB9a
    if (A == .prepend) return .joined; // GB9b
    if (b.incb == .consonant and (a.incb == .linker or a.incb == .extend)) return .depends_on_earlier; // GB9c
    if (A == .zwj and b.pict) return .depends_on_earlier; // GB11
    if (A == .regional and B == .regional) return .depends_on_earlier; // GB12, GB13
    return .boundary; // GB999
}

/// Forward segmentation: `step` says whether a cluster boundary lies before each character.
pub const Breaker = struct {
    prev: ?Props = null,
    /// Regional indicators so far in the current run, odd or even.
    regional_odd: bool = false,
    /// GB9c: a consonant was seen, then a linker, with only extenders between.
    conjunct: enum { none, consonant, linked } = .none,
    /// GB11: a pictograph and its extenders were seen, then a joiner.
    pict: enum { none, pict, joined } = .none,

    pub fn step(self: *Breaker, p: Props) bool {
        const boundary = if (self.prev) |a| switch (pair(a, p)) {
            .joined => false,
            .boundary => true,
            .depends_on_earlier => !((p.incb == .consonant and self.conjunct == .linked) or
                (p.pict and self.pict == .joined) or
                (p.gcb == .regional and self.regional_odd)),
        } else true;
        self.regional_odd = p.gcb == .regional and !self.regional_odd;
        self.conjunct = switch (p.incb) {
            .consonant => .consonant,
            .linker => if (self.conjunct == .none) .none else .linked,
            .extend => self.conjunct,
            .none => .none,
        };
        self.pict = if (p.pict) .pict else if (self.pict != .pict) .none else switch (p.gcb) {
            .extend => .pict,
            .zwj => .joined,
            else => .none,
        };
        self.prev = p;
        return boundary;
    }
};

const Class = struct {
    const alpha = 1;
    const upper = 2;
    const lower = 4;
    const space = 8;
    const punct = 16;
};

fn class(cp: u21, bit: u8) bool {
    return find(&tables.classes, cp) & bit != 0;
}

pub fn isAlpha(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isAlphabetic(@intCast(cp)) else class(cp, Class.alpha);
}
pub fn isUpper(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isUpper(@intCast(cp)) else class(cp, Class.upper);
}
pub fn isLower(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isLower(@intCast(cp)) else class(cp, Class.lower);
}
pub fn isSpace(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isWhitespace(@intCast(cp)) else class(cp, Class.space);
}
pub fn isPunct(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isPunctuation(@intCast(cp)) else class(cp, Class.punct);
}
pub fn isDigit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}
pub fn isAlnum(cp: u21) bool {
    return isDigit(cp) or isAlpha(cp);
}
/// A word character: a letter, a digit, `_`, or (above ASCII) a mark that belongs to a letter.
pub fn isWord(cp: u21) bool {
    return cp == '_' or isAlnum(cp);
}

/// Simple case folding (CaseFolding.txt status C and S).
pub fn fold(cp: u21) u21 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    const i = lowerBound(&tables.folds, cp);
    return if (i < tables.folds.len and tables.folds[i].a == cp) tables.folds[i].b else cp;
}

/// Every other code point with the same folding as `cp`, into `out`.
pub fn caseVariants(cp: u21, out: *[8]u21) []const u21 {
    const f = fold(cp);
    var n: usize = 0;
    if (f != cp) {
        out[n] = f;
        n += 1;
    }
    if (f < 0x80 and std.ascii.isLower(@intCast(f)) and std.ascii.toUpper(@intCast(f)) != cp) {
        out[n] = std.ascii.toUpper(@intCast(f));
        n += 1;
    }
    var i = lowerBound(&tables.unfolds, f);
    while (i < tables.unfolds.len and tables.unfolds[i].a == f and n < out.len) : (i += 1) {
        if (tables.unfolds[i].b != cp) {
            out[n] = tables.unfolds[i].b;
            n += 1;
        }
    }
    return out[0..n];
}

fn lowerBound(pairs: []const tables.Pair, cp: u21) usize {
    var lo: usize = 0;
    var hi: usize = pairs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pairs[mid].a < cp) lo = mid + 1 else hi = mid;
    }
    return lo;
}
