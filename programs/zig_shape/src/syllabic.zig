//! What the syllable-based shapers share: cutting the text into syllables with a generated
//! automaton, dotted circles for broken ones, and the check for vowel signs that imitate
//! another vowel.
const std = @import("std");
const buf = @import("buffer.zig");
const Buffer = buf.Buffer;
const GlyphInfo = buf.GlyphInfo;
const Font = @import("face.zig").Font;
const plan_mod = @import("plan.zig");
const Plan = plan_mod.Plan;
const unicode = @import("unicode.zig");
const ucd = @import("ucd/syllables.zig");

/// A longer syllable is worked on in pieces, so that no step is quadratic in the text.
const max_syllable = 64;

/// Set `syllable` to a serial number (1-15, so that neighbours differ) and a kind. Characters
/// `included` rejects are invisible to the grammar and join the syllable before them.
pub fn find(
    b: *Buffer,
    comptime grammar: type,
    comptime included: fn (*const Buffer, usize) bool,
) void {
    const m = grammar.machine;
    const info = b.text();
    const broken = @backingInt(grammar.Kind.broken_cluster);
    var serial: u8 = 1;
    var start: usize = 0;
    while (start < info.len and !included(b, start)) start += 1;
    while (start < info.len) {
        // Longest match; every category alone is a syllable, so there always is one.
        var state: usize = 1;
        var kind: u8 = 255;
        var end = start;
        var i = start;
        while (true) {
            state = m.next[state * m.width + m.class[info[i].category & 63]];
            if (state == 0) break;
            i += 1;
            while (i < info.len and !included(b, i)) i += 1;
            if (m.accept[state] != 255) {
                kind = m.accept[state];
                end = i;
            }
            if (i >= info.len) break;
        }
        if (end == start) {
            end = start + 1;
            while (end < info.len and !included(b, end)) end += 1;
            kind = @backingInt(grammar.other);
        }
        for (info[start..end]) |*g| g.syllable = serial << 4 | kind;
        if (kind == broken) b.scratch.has_broken_syllable = true;
        serial = if (serial == 15) 1 else serial + 1;
        start = end;
    }
}

pub fn includeAll(_: *const Buffer, _: usize) bool {
    return true;
}

/// End of the syllable (or piece of one) starting at `start`.
pub fn next(b: *const Buffer, start: usize) usize {
    const limit = @min(b.len, start + max_syllable);
    var i = start + 1;
    while (i < limit and b.info[i].syllable == b.info[start].syllable) i += 1;
    return i;
}

/// If [start, end) is a piece of a longer syllable, give every piece its own serial so that
/// later passes, after substitutions, see the same pieces; and one cluster, since the text must
/// not be broken between them.
pub fn recordCut(b: *Buffer, start_: usize, end_: usize) void {
    if (end_ - start_ < max_syllable) return;
    const info = b.info;
    const syllable = info[start_].syllable;
    if (end_ == b.len or info[end_].syllable != syllable) return;
    var whole = end_;
    while (whole < b.len and info[whole].syllable == syllable) whole += 1;
    b.mergeClusters(start_, whole);
    const before: u8 = if (start_ > 0) info[start_ - 1].syllable >> 4 else 0;
    const last = syllable >> 4;
    var serials: [2]u8 = undefined;
    var serial: u8 = 1;
    for (&serials) |*s| {
        while (serial == before or serial == last) serial += 1;
        s.* = serial;
        serial += 1;
    }
    var start = start_;
    var j: usize = 0;
    while (whole - start > max_syllable) : (j ^= 1) {
        for (info[start .. start + max_syllable]) |*g| g.syllable = serials[j] << 4 | (syllable & 0x0F);
        start += max_syllable;
    }
}

/// After `find`: fix the pieces and mark syllables as unsafe to break.
pub fn settle(b: *Buffer) void {
    var start: usize = 0;
    while (start < b.len) {
        const end = next(b, start);
        recordCut(b, start, end);
        b.unsafeToBreak(start, end);
        start = end;
    }
}

pub const Circle = struct {
    /// Kind of syllable that lacks a base.
    broken: u8,
    category: u8,
    /// The circle goes after glyphs of this category.
    repha: ?u8 = null,
    position: ?u8 = null,
};

pub fn insertDottedCircles(font: *const Font, b: *Buffer, c: Circle) void {
    if (b.options.do_not_insert_dotted_circle or !b.scratch.has_broken_syllable) return;
    const glyph = font.glyph(0x25CC) orelse return;
    b.clearOutput();
    var last: u8 = 0;
    while (b.idx < b.len and b.ok) {
        const g = b.cur().*;
        if (last == g.syllable or g.syllable & 0x0F != c.broken) {
            b.nextGlyph();
            continue;
        }
        last = g.syllable;
        if (c.repha) |r| {
            while (b.idx < b.len and b.ok and b.cur().syllable == last and b.cur().category == r) b.nextGlyph();
        }
        b.outputInfo(.{
            .glyph = glyph,
            .cluster = g.cluster,
            .mask = g.mask,
            .syllable = g.syllable,
            .category = c.category,
            .aux = c.position orelse 0,
        });
    }
    b.sync();
}

/// Put a dotted circle into vowel sequences that look like another vowel letter. Default
/// ignorables between the characters do not hide the sequence.
pub fn vowelConstraints(_: *const Plan, _: *const Font, b: *Buffer) void {
    if (b.options.do_not_insert_dotted_circle) return;
    const has = switch (b.script) {
        .deva, .beng, .guru, .gujr, .orya, .taml, .telu, .knda, .mlym, .sinh, .brah, .khoj, .sind, .tirh, .modi, .takr => true,
        else => false,
    };
    if (!has) return;
    b.clearOutput();
    while (b.idx + 1 < b.len and b.ok) {
        const start = b.out_len;
        const rest = matches(b);
        for (0..rest) |_| passGlyph(b);
        if (rest > 0) {
            b.outputGlyph(0x25CC);
            if (!b.ok) break;
            b.setUnicodeProps(b.prev());
            b.prev().clearContinuation();
            passGlyph(b);
            b.unsafeToBreakInOut(start, b.out_len);
        } else passGlyph(b);
    }
    b.sync();
}

/// Characters before the circle, if a listed sequence starts at the cursor; else 0.
fn matches(b: *Buffer) usize {
    const first = b.cur().glyph;
    if (unicode.scriptOf(first) != b.script) return 0;
    const list = &ucd.vowel_constraints;
    var lo: usize = 0;
    var hi: usize = list.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (list[mid].a < first) lo = mid + 1 else hi = mid;
    }
    if (lo == list.len or list[lo].a != first) return 0;
    const i = after(b, b.idx) orelse return 0;
    const second = b.info[i].glyph;
    while (lo < list.len and list[lo].a == first) : (lo += 1) {
        if (list[lo].b != second) continue;
        if (list[lo].c == 0) return 1;
        if (after(b, i)) |k| if (b.info[k].glyph == list[lo].c) return 2;
    }
    return 0;
}

/// The next character that is not default ignorable.
fn after(b: *Buffer, from: usize) ?usize {
    var i = from + 1;
    while (i < b.len and b.info[i].isIgnorable()) i += 1;
    b.charge((i - from) / 32);
    return if (i < b.len) i else null;
}

fn passGlyph(b: *Buffer) void {
    b.nextGlyph();
    while (b.ok and b.idx < b.len and b.cur().isIgnorable()) b.nextGlyph();
}
