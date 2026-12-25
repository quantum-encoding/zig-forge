//! UTF-8 as an editor needs it: every byte sequence decodes, nothing is lost.
//!
//! A `Unit` is one well-formed code point (Unicode table 3-7: no overlong forms, no
//! surrogates, nothing above U+10FFFF) or one byte that is not part of any. Well-formed
//! sequences cannot overlap, so reading backwards finds the same units as reading forwards.

const std = @import("std");

pub const Unit = struct {
    /// The code point, or the byte's value when `valid` is false.
    cp: u21,
    len: u3,
    valid: bool,

    pub fn invalid(byte: u8) Unit {
        return .{ .cp = byte, .len = 1, .valid = false };
    }

    pub fn is(u: Unit, cp: u21) bool {
        return u.valid and u.cp == cp;
    }
};

/// The unit at the start of `s`, which must not be empty.
pub fn decode(s: []const u8) Unit {
    const b0 = s[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .valid = true };
    if (b0 < 0xC2 or b0 > 0xF4) return .invalid(b0);
    if (s.len < 2) return .invalid(b0);
    const b1 = s[1];
    if (b0 < 0xE0) {
        if (!isCont(b1)) return .invalid(b0);
        return .{ .cp = @as(u21, b0 & 0x1F) << 6 | (b1 & 0x3F), .len = 2, .valid = true };
    }
    // The second byte's range depends on the first: this is what excludes overlong forms,
    // surrogates and values above U+10FFFF.
    const lo: u8 = switch (b0) {
        0xE0 => 0xA0,
        0xF0 => 0x90,
        else => 0x80,
    };
    const hi: u8 = switch (b0) {
        0xED => 0x9F,
        0xF4 => 0x8F,
        else => 0xBF,
    };
    if (b1 < lo or b1 > hi) return .invalid(b0);
    if (s.len < 3 or !isCont(s[2])) return .invalid(b0);
    if (b0 < 0xF0) {
        return .{ .cp = @as(u21, b0 & 0x0F) << 12 | @as(u21, b1 & 0x3F) << 6 | (s[2] & 0x3F), .len = 3, .valid = true };
    }
    if (s.len < 4 or !isCont(s[3])) return .invalid(b0);
    return .{
        .cp = @as(u21, b0 & 0x07) << 18 | @as(u21, b1 & 0x3F) << 12 | @as(u21, s[2] & 0x3F) << 6 | (s[3] & 0x3F),
        .len = 4,
        .valid = true,
    };
}

/// The unit that ends at the end of `s`, which must not be empty.
pub fn decodeLast(s: []const u8) Unit {
    var back: usize = 1;
    while (back <= 4 and back <= s.len) : (back += 1) {
        const at = s.len - back;
        if (isCont(s[at])) continue;
        const u = decode(s[at..]);
        if (u.valid and u.len == back) return u;
        break;
    }
    return .invalid(s[s.len - 1]);
}

pub fn isCont(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// Encode a scalar value; returns the bytes used of `out`.
pub fn encode(cp: u21, out: *[4]u8) []const u8 {
    const n = std.unicode.utf8Encode(cp, out) catch {
        out[0..3].* = "\u{FFFD}".*;
        return out[0..3];
    };
    return out[0..n];
}

/// Bytes that are not part of a well-formed sequence.
pub fn countInvalid(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const u = decode(s[i..]);
        n += @intFromBool(!u.valid);
        i += u.len;
    }
    return n;
}
