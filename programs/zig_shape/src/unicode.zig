//! Character facts the shapers share, on top of the generated tables.
const std = @import("std");
const ucd = @import("ucd/shaping.zig");
const script_mod = @import("script.zig");

pub const Script = script_mod.Script;
pub const Gc = ucd.GeneralCategory;

pub const scriptOf = script_mod.of;

pub fn category(cp: u32) Gc {
    return ucd.general_category.get(cp);
}

pub fn isMark(c: Gc) bool {
    return c == .mn or c == .mc or c == .me;
}

pub fn isLetter(c: Gc) bool {
    return switch (c) {
        .ll, .lm, .lo, .lt, .lu => true,
        else => false,
    };
}

/// Default_Ignorable_Code_Point, less the Hangul fillers and shorthand controls: fonts give
/// those real glyphs and other shapers show them.
pub fn isDefaultIgnorable(cp: u32) bool {
    return switch (cp) {
        0x115F, 0x1160, 0x3164, 0xFFA0, 0x1BCA0...0x1BCA3 => false,
        0xAD => true,
        0...0xAC, 0xAE...0x34E => false,
        else => std.sort.binarySearch([2]u32, &ucd.default_ignorable, cp, struct {
            fn order(k: u32, r: [2]u32) std.math.Order {
                return if (k < r[0]) .lt else if (k > r[1]) .gt else .eq;
            }
        }.order) != null,
    };
}

pub fn isVariationSelector(cp: u32) bool {
    return switch (cp) {
        0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        else => false,
    };
}

/// Combining class as marks are ordered here. The fixed-position classes of Hebrew, Arabic,
/// Telugu, Thai and Tibetan are renumbered into the order fonts for those scripts expect (for
/// Hebrew, the SBL manual's; for Arabic, shadda first), which stays canonically equivalent.
pub fn modifiedClass(cp: u32) u8 {
    return switch (cp) {
        0x1A60, 0x0FC6 => 254, // SAKOT after tone marks, PADMA after vowels
        0x0F39 => 127, // TSA-PHRU before U+0F74
        else => switch (ucd.combining_class.get(cp)) {
            10 => 22,
            11 => 15,
            12 => 16,
            13 => 17,
            14 => 23,
            15 => 18,
            16 => 19,
            17 => 20,
            18 => 21,
            19 => 14,
            20 => 24,
            21 => 12,
            22 => 25,
            23 => 13,
            24 => 10,
            25 => 11,
            27 => 28,
            28 => 29,
            29 => 30,
            30 => 31,
            31 => 32,
            32 => 33,
            33 => 27,
            84 => 4,
            91 => 5,
            103 => 3,
            130 => 132,
            132 => 131,
            else => |c| c,
        },
    };
}

pub const Space = enum(u8) {
    none = 0,
    em = 1,
    em_2 = 2,
    em_3 = 3,
    em_4 = 4,
    em_5 = 5,
    em_6 = 6,
    em_16 = 16,
    em_4_18 = 17,
    space = 18,
    figure = 19,
    punctuation = 20,
    narrow = 21,
};

/// How wide to make a space the font lacks; `.none` when there is no good answer.
pub fn spaceKind(cp: u32) Space {
    return switch (cp) {
        0x0020, 0x00A0 => .space,
        0x2000, 0x2002 => .em_2,
        0x2001, 0x2003, 0x3000 => .em,
        0x2004 => .em_3,
        0x2005 => .em_4,
        0x2006 => .em_6,
        0x2007 => .figure,
        0x2008 => .punctuation,
        0x2009 => .em_5,
        0x200A => .em_16,
        0x202F => .narrow,
        0x205F => .em_4_18,
        else => .none,
    };
}

/// The vertical presentation form of a character, for fonts without `vert`.
pub fn verticalForm(cp: u32) ?u32 {
    return switch (cp) {
        0x2013 => 0xFE32,
        0x2014 => 0xFE31,
        0x2025 => 0xFE30,
        0x2026 => 0xFE19,
        0x3001 => 0xFE11,
        0x3002 => 0xFE12,
        0x3008 => 0xFE3F,
        0x3009 => 0xFE40,
        0x300A => 0xFE3D,
        0x300B => 0xFE3E,
        0x300C => 0xFE41,
        0x300D => 0xFE42,
        0x300E => 0xFE43,
        0x300F => 0xFE44,
        0x3010 => 0xFE3B,
        0x3011 => 0xFE3C,
        0x3014 => 0xFE39,
        0x3015 => 0xFE3A,
        0x3016 => 0xFE17,
        0x3017 => 0xFE18,
        0xFE4F => 0xFE34,
        0xFF01 => 0xFE15,
        0xFF08 => 0xFE35,
        0xFF09 => 0xFE36,
        0xFF0C => 0xFE10,
        0xFF1A => 0xFE13,
        0xFF1B => 0xFE14,
        0xFF1F => 0xFE16,
        0xFF3B => 0xFE47,
        0xFF3D => 0xFE48,
        0xFF3F => 0xFE33,
        0xFF5B => 0xFE37,
        0xFF5D => 0xFE38,
        else => null,
    };
}

pub const Pair = struct { a: u32, b: u32 };

const hangul = struct {
    const s = 0xAC00;
    const l = 0x1100;
    const v = 0x1161;
    const t = 0x11A7;
    const v_count = 21;
    const t_count = 28;
    const n_count = v_count * t_count;
    const s_count = 19 * n_count;
};

/// One step of canonical decomposition; `b` is 0 for a singleton.
pub fn decompose(cp: u32) ?Pair {
    if (cp >= hangul.s and cp < hangul.s + hangul.s_count) {
        const i = cp - hangul.s;
        const t = i % hangul.t_count;
        if (t != 0) return .{ .a = cp - t, .b = hangul.t + t };
        return .{ .a = hangul.l + i / hangul.n_count, .b = hangul.v + (i % hangul.n_count) / hangul.t_count };
    }
    const i = std.sort.binarySearch(ucd.Decomposition, &ucd.decompositions, cp, struct {
        fn order(k: u32, d: ucd.Decomposition) std.math.Order {
            return std.math.order(k, d.cp);
        }
    }.order) orelse return null;
    return .{ .a = ucd.decompositions[i].a, .b = ucd.decompositions[i].b };
}

/// The primary composite of two characters.
pub fn compose(a: u32, b: u32) ?u32 {
    if (a >= hangul.l and a < hangul.l + 19 and b >= hangul.v and b < hangul.v + hangul.v_count)
        return hangul.s + ((a - hangul.l) * hangul.v_count + (b - hangul.v)) * hangul.t_count;
    if (a >= hangul.s and a < hangul.s + hangul.s_count and (a - hangul.s) % hangul.t_count == 0 and
        b > hangul.t and b < hangul.t + hangul.t_count) return a + (b - hangul.t);
    const i = std.sort.binarySearch(ucd.Decomposition, &ucd.compositions, Pair{ .a = a, .b = b }, struct {
        fn order(k: Pair, d: ucd.Decomposition) std.math.Order {
            return if (k.a != d.a) std.math.order(k.a, d.a) else std.math.order(k.b, d.b);
        }
    }.order) orelse return null;
    return ucd.compositions[i].cp;
}

/// The direction a script is written in; null for those written both ways.
pub fn horizontalDirection(s: Script) ?enum { ltr, rtl } {
    return switch (s) {
        .arab, .hebr, .syrc, .thaa, .cprt, .khar, .phnx, .nkoo, .lydi, .avst, .armi, .phli, .prti, .sarb, .orkh, .samr, .mand, .merc, .mero, .mani, .mend, .nbat, .narb, .palm, .phlp, .hatr, .adlm, .rohg, .sogo, .sogd, .elym, .chrs, .yezi, .ougr, .gara, .sidt => .rtl,
        .hung, .ital, .runr, .tfng => null,
        else => .ltr,
    };
}

test "Hangul composition and decomposition agree with the Unicode chart" {
    // U+D55C HAN = U+1112 U+1161 U+11AB (The Unicode Standard §3.12).
    try std.testing.expectEqual(Pair{ .a = 0xD558, .b = 0x11AB }, decompose(0xD55C).?);
    try std.testing.expectEqual(Pair{ .a = 0x1112, .b = 0x1161 }, decompose(0xD558).?);
    try std.testing.expectEqual(0xD558, compose(0x1112, 0x1161).?);
    try std.testing.expectEqual(0xD55C, compose(0xD558, 0x11AB).?);
    try std.testing.expectEqual(null, compose(0xD55C, 0x11AB));
}
