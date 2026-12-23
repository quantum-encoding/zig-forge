//! The little of Unicode that layout needs: simple case mapping for the common alphabets and
//! the places a line may break besides spaces.

const std = @import("std");

pub fn toUpper(cp: u21) u21 {
    return switch (cp) {
        'a'...'z' => cp - 32,
        0xB5 => 0x39C,
        0xE0...0xF6, 0xF8...0xFE => cp - 32,
        0xFF => 0x178,
        0x101...0x12F, 0x133...0x137, 0x14B...0x177 => if (cp % 2 == 1) cp - 1 else cp,
        0x131 => 'I',
        0x13A...0x148, 0x17A...0x17E => if (cp % 2 == 0) cp - 1 else cp,
        0x3AC => 0x386,
        0x3AD...0x3AF => cp - 37,
        0x3B1...0x3C1, 0x3C3...0x3CB => cp - 32,
        0x3C2 => 0x3A3,
        0x3CC => 0x38C,
        0x3CD, 0x3CE => cp - 63,
        0x430...0x44F => cp - 32,
        0x450...0x45F => cp - 80,
        0x461...0x481, 0x48B...0x4BF, 0x4D1...0x52F => if (cp % 2 == 1) cp - 1 else cp,
        0x561...0x586 => cp - 48,
        0x1E01...0x1E95, 0x1EA1...0x1EFF => if (cp % 2 == 1) cp - 1 else cp,
        else => cp,
    };
}

pub fn toLower(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x178 => 0xFF,
        0x130 => 'i',
        0x100...0x12E, 0x132...0x136, 0x14A...0x176 => if (cp % 2 == 0) cp + 1 else cp,
        0x139...0x147, 0x179...0x17D => if (cp % 2 == 1) cp + 1 else cp,
        0x386 => 0x3AC,
        0x388...0x38A => cp + 37,
        0x38C => 0x3CC,
        0x38E, 0x38F => cp + 63,
        0x391...0x3A1, 0x3A3...0x3AB => cp + 32,
        0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        0x460...0x480, 0x48A...0x4BE, 0x4D0...0x52E => if (cp % 2 == 0) cp + 1 else cp,
        0x531...0x556 => cp + 48,
        0x1E00...0x1E94, 0x1EA0...0x1EFE => if (cp % 2 == 0) cp + 1 else cp,
        else => cp,
    };
}

pub fn isLetter(cp: u21) bool {
    return switch (cp) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        0xAA, 0xB5, 0xBA, 0xC0...0xD6, 0xD8...0xF6 => true,
        0xF8...0x2C1, 0x370...0x1FFF, 0x2C00...0x2DFF, 0x3040...0xFFDC => true,
        else => cp >= 0x10000,
    };
}

pub fn isMark(cp: u21) bool {
    return switch (cp) {
        0x300...0x36F, 0x483...0x489, 0x591...0x5BD, 0x610...0x61A, 0x64B...0x65F => true,
        0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE00...0xFE0F, 0xFE20...0xFE2F, 0x200D => true,
        else => false,
    };
}

/// Ideographs, kana and Hangul syllables, between which any line may end.
fn isIdeographic(cp: u21) bool {
    return switch (cp) {
        0x2E80...0x2FFF, 0x3041...0x3096, 0x30A1...0x30FA, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0x20000...0x3FFFF => true,
        else => false,
    };
}

/// Closing and trailing punctuation, which may not start a line.
fn noStart(cp: u21) bool {
    return switch (cp) {
        '!', ')', ',', '.', ':', ';', '?', ']', '}', 0xBB, 0x2019, 0x201D, 0x2026 => true,
        0x3001, 0x3002, 0x3005, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x301C => true,
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30FB, 0x30FC => true,
        0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D, 0xFF5D => true,
        else => false,
    };
}

/// Opening punctuation, which may not end a line.
fn noEnd(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', 0xAB, 0x2018, 0x201C, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0xFF08, 0xFF3B, 0xFF5B => true,
        else => false,
    };
}

/// Whether a line may end after `cp` whatever follows.
pub fn breakAfter(cp: u21) bool {
    return switch (cp) {
        0x200B, 0xAD, 0x2010, 0x2012, 0x2013, 0x2014 => true,
        else => isIdeographic(cp),
    };
}

/// Whether a line may break between two characters neither of which is a space.
pub fn breakBetween(a: u21, b: u21) bool {
    if (noStart(b) or noEnd(a) or isMark(b) or b == 0x2060 or a == 0x2060 or b == 0xA0 or a == 0xA0) return false;
    if (breakAfter(a) or isIdeographic(b)) return true;
    // After a hyphen inside a word, but not in `-1` or `--option`.
    return a == '-' and b != '-' and !(b >= '0' and b <= '9');
}

test "line breaks inside words" {
    const t = std.testing;
    try t.expect(breakBetween('-', 'k'));
    try t.expect(!breakBetween('-', '1'));
    try t.expect(!breakBetween('a', 'b'));
    try t.expect(breakBetween(0x4E00, 0x4E8C));
    try t.expect(!breakBetween(0x4E00, 0x3002));
    try t.expect(!breakBetween(0x300C, 0x4E00));
    try t.expect(breakBetween(0x2014, 'x'));
}

test "case mapping round trips where it should" {
    const t = std.testing;
    try t.expectEqual(@as(u21, 0x416), toUpper(0x436));
    try t.expectEqual(@as(u21, 0x3A9), toUpper(0x3C9));
    try t.expectEqual(@as(u21, 0x161), toLower(0x160));
    try t.expectEqual(@as(u21, 0x17E), toLower(0x17D));
    try t.expectEqual(@as(u21, 0xE9), toLower(0xC9));
}
