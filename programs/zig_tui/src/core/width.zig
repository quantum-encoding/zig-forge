//! Terminal column width of a code point.
//!
//! The data is `width_table.zig`, generated from the Unicode Character Database
//! (EastAsianWidth.txt and DerivedGeneralCategory.txt) by `tools/gen_width.py`.
//! This file adds the policy around it:
//!
//! - C0 and C1 controls and DEL are not printable: width 0, and `isControl` says so,
//!   so callers drop them instead of attaching them to a cell.
//! - Everything else is the table's answer: 0 for combining and format characters,
//!   2 for East_Asian_Width W and F, 1 otherwise (Ambiguous counts as narrow).

const std = @import("std");
const table = @import("width_table.zig");

pub const unicode_version = table.unicode_version;

/// True for C0 controls, DEL and C1 controls: bytes a terminal acts on rather than prints.
pub fn isControl(c: u21) bool {
    return c < 0x20 or (c >= 0x7F and c < 0xA0);
}

/// Columns `c` occupies: 0, 1 or 2. Controls are 0.
pub fn charWidth(c: u21) u8 {
    if (c < 0x7F) return if (c < 0x20) 0 else 1;
    if (c < 0xA0) return 0;
    if (c < 0x0300) return 1;
    return table.lookup(c);
}

/// Zero-width code points a cell drops rather than keeps as a combining mark: format
/// characters (joiners, bidi controls, BOM) and variation selectors. See `width_table.zig`.
pub fn isFormat(c: u21) bool {
    if (c < 0x0600) return false;
    return table.isFormat(c);
}

/// Sum of `charWidth` over the UTF-8 in `s`; invalid bytes count as one replacement cell each.
pub fn stringWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            w += 1;
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            w += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            w += 1;
            i += 1;
            continue;
        };
        w += charWidth(cp);
        i += n;
    }
    return w;
}

// Each case cites the UCD line it comes from (Unicode 17.0.0).
test "width: East_Asian_Width W and F are two columns" {
    // EastAsianWidth.txt: 4E00..9FFF ; W  (CJK UNIFIED IDEOGRAPH)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x4E00));
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x9FFF));
    // 3000 ; F  (IDEOGRAPHIC SPACE)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x3000));
    // FF01..FF03 ; F  (FULLWIDTH EXCLAMATION MARK..)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0xFF01));
    // AC00..D7A3 ; W  (HANGUL SYLLABLE GA..)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0xAC00));
    // 1F300..1F320 ; W  (CYCLONE..SHOOTING STAR)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x1F300));
    // 1F600..1F64F ; W  (GRINNING FACE..)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x1F600));
    // 20000..2A6DF ; W  (CJK UNIFIED IDEOGRAPH-20000..)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x20000));
    // 2A6E0..2A6FF ; W  (<reserved-2A6E0>..): unassigned but listed wide
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x2A6E0));
    // 1F3FB..1F3FF ; W  (EMOJI MODIFIER FITZPATRICK)
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x1F3FB));
}

test "width: Neutral, Narrow and Ambiguous are one column" {
    // 26A0 ; N  (WARNING SIGN): narrow unless an emoji presentation selector follows
    try std.testing.expectEqual(@as(u8, 1), charWidth(0x26A0));
    // 1F321..1F32C ; N  (THERMOMETER..WIND BLOWING FACE): inside the emoji block, yet narrow
    try std.testing.expectEqual(@as(u8, 1), charWidth(0x1F321));
    // 00A1 ; A  (INVERTED EXCLAMATION MARK)
    try std.testing.expectEqual(@as(u8, 1), charWidth(0x00A1));
    // 1F1E6..1F1FF ; N  (REGIONAL INDICATOR SYMBOL LETTER A..)
    try std.testing.expectEqual(@as(u8, 1), charWidth(0x1F1E6));
    // 0041..005A ; Na
    try std.testing.expectEqual(@as(u8, 1), charWidth('A'));
    // 00AD ; A, gc Cf (SOFT HYPHEN): the one format character that keeps a cell
    try std.testing.expectEqual(@as(u8, 1), charWidth(0x00AD));
}

test "width: combining and format characters take no column" {
    // DerivedGeneralCategory.txt: 0300..036F ; Mn  (COMBINING GRAVE ACCENT..)
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x0301));
    // 05B0..05BD ; Mn  (HEBREW POINT SHEVA..)
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x05B0));
    // 200B..200F ; Cf  (ZERO WIDTH SPACE..RIGHT-TO-LEFT MARK), ZWJ is 200D
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x200D));
    // FE00..FE0F ; Mn  (VARIATION SELECTOR-1..16)
    try std.testing.expectEqual(@as(u8, 0), charWidth(0xFE0F));
    // 302A..302D ; Mn and EastAsianWidth W: it combines, so 0 wins
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x302A));
    // 1160..11FF ; N, Lo (HANGUL JUNGSEONG FILLER..): conjoining jamo
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x1160));
    // E0100..E01EF ; Mn  (VARIATION SELECTOR-17..)
    try std.testing.expectEqual(@as(u8, 0), charWidth(0xE0100));
}

test "width: controls are not printable" {
    try std.testing.expect(isControl(0x1B));
    try std.testing.expect(isControl(0x7F));
    try std.testing.expect(isControl(0x9B));
    try std.testing.expect(!isControl(0xA0));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x07));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x85));
}

test "width: format characters are dropped, combining marks are kept" {
    // DerivedGeneralCategory.txt: 200B..200F ; Cf, 202A..202E ; Cf, FEFF ; Cf
    try std.testing.expect(isFormat(0x200D));
    try std.testing.expect(isFormat(0x202E));
    try std.testing.expect(isFormat(0xFEFF));
    // PropList.txt Variation_Selector: FE00..FE0F
    try std.testing.expect(isFormat(0xFE0F));
    // 0300..036F ; Mn: a mark, kept
    try std.testing.expect(!isFormat(0x0301));
    // 00AD ; Cf, but it keeps its cell
    try std.testing.expect(!isFormat(0x00AD));
}

test "width: stringWidth" {
    try std.testing.expectEqual(@as(usize, 5), stringWidth("Hello"));
    try std.testing.expectEqual(@as(usize, 4), stringWidth("\u{4E2D}\u{6587}"));
    try std.testing.expectEqual(@as(usize, 1), stringWidth("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 3), stringWidth("a\u{1F600}"));
    try std.testing.expectEqual(@as(usize, 2), stringWidth("a\xff"));
}

test "width: the table is sorted, disjoint and never lists width 1" {
    var prev_hi: ?u21 = null;
    for (table.ranges) |r| {
        try std.testing.expect(r.lo <= r.hi);
        try std.testing.expect(r.width != 1);
        if (prev_hi) |h| try std.testing.expect(r.lo > h);
        prev_hi = r.hi;
    }
}
