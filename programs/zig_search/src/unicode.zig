//! Term normalisation: NFKC_Casefold(NFD(X)) (Unicode chapter 3, D147 and R5), over tables
//! generated for the same Unicode version as zig_shape's word breaking.
const std = @import("std");
const t = @import("unicode_tables.zig");

pub const version = t.version;

fn lookup(index: anytype, data: []const u16, cp: u32) u16 {
    const block = cp >> 7;
    if (block >= index.len) return 0;
    return data[(@as(usize, index[block]) << 7) | (cp & 0x7F)];
}

fn props(cp: u32) u16 {
    return lookup(&t.props_index, &t.props_data, cp);
}

pub fn combiningClass(cp: u32) u8 {
    return @intCast(props(cp) >> 1);
}

/// General category L* or N*: what makes a segment a word.
pub fn isWordChar(cp: u32) bool {
    return props(cp) & 1 != 0;
}

pub const Decoded = struct { cp: u32, len: u3 };

/// One code point; ill-formed sequences decode as U+FFFD over one byte.
pub fn decode(s: []const u8, i: usize) Decoded {
    const bad: Decoded = .{ .cp = 0xFFFD, .len = 1 };
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const n: u3 = switch (b0) {
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        else => return bad,
    };
    if (s.len - i < n) return bad;
    var cp: u32 = b0 & (@as(u32, 0x7F) >> n);
    for (s[i + 1 ..][0 .. n - 1]) |c| {
        if (c & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (c & 0x3F);
    }
    if ((n == 3 and cp < 0x800) or (n == 4 and cp < 0x10000) or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return bad;
    return .{ .cp = cp, .len = n };
}

pub fn encodedLen(cp: u32) usize {
    return if (cp < 0x80) 1 else if (cp < 0x800) 2 else if (cp < 0x10000) 3 else 4;
}

pub fn encode(cp: u32, out: []u8) usize {
    const n = encodedLen(cp);
    if (n == 1) {
        out[0] = @intCast(cp);
        return 1;
    }
    var rest = cp;
    var i = n;
    while (i > 1) {
        i -= 1;
        out[i] = @intCast(0x80 | (rest & 0x3F));
        rest >>= 6;
    }
    const lead: u32 = switch (n) {
        2 => 0xC0,
        3 => 0xE0,
        else => 0xF0,
    };
    out[0] = @intCast(lead | rest);
    return n;
}

const s_base = 0xAC00;
const l_base = 0x1100;
const v_base = 0x1161;
const t_base = 0x11A7;
const s_count = 11172;

fn stringAt(at: u16) []const u32 {
    return t.strings[at + 1 ..][0..t.strings[at]];
}

/// Code points of one term while it is normalised. `limit` is where input stops being taken;
/// the rest of the space holds what one more code point can expand to.
pub const Work = struct {
    pub const limit = 128;
    const cap = limit + t.max_expansion * 4;

    buf: [cap]u32 = undefined,
    n: usize = 0,

    fn push(w: *Work, cp: u32) void {
        // Canonical ordering: behind every mark of the same or a lower class.
        const c = combiningClass(cp);
        var i = w.n;
        if (c != 0) while (i > 0 and combiningClass(w.buf[i - 1]) > c) : (i -= 1) {
            w.buf[i] = w.buf[i - 1];
        };
        w.buf[i] = cp;
        w.n += 1;
    }

    fn decomposed(w: *Work, cp: u32) void {
        if (cp >= s_base and cp < s_base + s_count) {
            const i = cp - s_base;
            w.push(l_base + i / 588);
            w.push(v_base + i % 588 / 28);
            if (i % 28 != 0) w.push(t_base + i % 28);
            return;
        }
        const at = lookup(&t.decomp_index, &t.decomp_data, cp);
        if (at == 0) return w.push(cp);
        for (stringAt(at)) |x| w.push(x);
    }

    fn folded(w: *Work, cp: u32) void {
        if (cp >= 0xE0000 and cp <= 0xE0FFF) return;
        const at = lookup(&t.fold_index, &t.fold_data, cp);
        if (at == 0) return w.decomposed(cp);
        for (stringAt(at)) |x| w.decomposed(x);
    }

    /// Take over what `from` holds, folded. `from` must be whole: folding turns marks into
    /// letters (U+0345), so the marks have to be in order before.
    pub fn foldFrom(w: *Work, from: *const Work) void {
        for (from.buf[0..from.n]) |cp| {
            if (w.n >= limit) return;
            w.folded(cp);
        }
    }

    /// False: full, and `cp` was not taken.
    pub fn add(w: *Work, cp: u32) bool {
        if (w.n >= limit) return false;
        w.decomposed(cp);
        return true;
    }

    /// Drop the marks that accents and the like are made of. Vowel signs and viramas of other
    /// scripts are marks too, but part of the spelling, and stay.
    pub fn stripMarks(w: *Work) void {
        var n: usize = 0;
        for (w.buf[0..w.n]) |cp| switch (cp) {
            0x300...0x36F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F => {},
            else => {
                w.buf[n] = cp;
                n += 1;
            },
        };
        w.n = n;
    }

    /// Canonical composition, in place.
    pub fn compose(w: *Work) []const u32 {
        var out: usize = 0;
        var starter: ?usize = null;
        var last: u8 = 0;
        for (w.buf[0..w.n]) |cp| {
            const c = combiningClass(cp);
            if (starter) |s| {
                const blocked = if (out == s + 1) false else last == 0 or last >= c;
                if (!blocked) if (pair(w.buf[s], cp)) |x| {
                    w.buf[s] = x;
                    continue;
                };
            }
            if (c == 0) starter = out;
            last = c;
            w.buf[out] = cp;
            out += 1;
        }
        w.n = out;
        return w.buf[0..out];
    }
};

fn pair(a: u32, b: u32) ?u32 {
    if (a >= l_base and a < l_base + 19 and b >= v_base and b < v_base + 21)
        return s_base + ((a - l_base) * 21 + (b - v_base)) * 28;
    if (a >= s_base and a < s_base + s_count and (a - s_base) % 28 == 0 and b > t_base and b < t_base + 28)
        return a + (b - t_base);
    var lo: usize = 0;
    var hi: usize = t.compositions.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const p = t.compositions[mid];
        if (p[0] == a and p[1] == b) return p[2];
        if (p[0] < a or (p[0] == a and p[1] < b)) lo = mid + 1 else hi = mid;
    }
    return null;
}
