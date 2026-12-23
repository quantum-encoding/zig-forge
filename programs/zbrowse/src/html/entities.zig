//! Named character references: longest match against the WHATWG table.

const std = @import("std");
const table = @import("entities_table.zig").table;
pub const Entity = @import("entities_table.zig").Entity;

/// The longest name in the table that `s` starts with. A name may end in `;` or, for the
/// legacy ones, without it.
pub fn longestMatch(s: []const u8) ?Entity {
    var lo: usize = 0;
    var hi: usize = table.len;
    var best: ?Entity = null;
    var i: usize = 0;
    while (i < s.len and lo < hi) : (i += 1) {
        const c = s[i];
        // Rows [lo, hi) share s[0..i]; narrow them to those whose next byte is c. A row that
        // ends here sorts first, before any longer one.
        if (table[lo].name.len == i) lo += 1;
        lo = bound(lo, hi, i, c, false);
        hi = bound(lo, hi, i, c, true);
        if (lo < hi and table[lo].name.len == i + 1) best = table[lo];
    }
    return best;
}

/// First row in [lo, hi) whose byte `i` is ≥ `c`, or > `c` when `after`.
fn bound(lo_in: usize, hi_in: usize, i: usize, c: u8, after: bool) usize {
    var lo = lo_in;
    var hi = hi_in;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const m = table[mid].name[i];
        if (m < c or (after and m == c)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// What a numeric reference to 0x80–0x9F means: the windows-1252 character, or 0 for none.
const c1 = [32]u21{
    0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
    0,      0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
};

/// The code point a numeric character reference stands for (numeric character reference end
/// state). `code` saturates above U+10FFFF.
pub fn numeric(code: u32) u21 {
    if (code == 0 or code > 0x10FFFF) return 0xFFFD;
    if (code >= 0xD800 and code <= 0xDFFF) return 0xFFFD;
    if (code >= 0x80 and code <= 0x9F) {
        const m = c1[code - 0x80];
        if (m != 0) return m;
    }
    return @intCast(code);
}

test "longest match, with and without the semicolon" {
    const t = std.testing;
    try t.expectEqualStrings("notin;", longestMatch("notin;x").?.name);
    try t.expectEqualStrings("not", longestMatch("notit;").?.name);
    try t.expectEqualStrings("amp", longestMatch("amp").?.name);
    try t.expectEqualStrings("amp;", longestMatch("amp;").?.name);
    try t.expectEqual(@as(?Entity, null), longestMatch("zzz"));
    try t.expectEqual(@as(?Entity, null), longestMatch(""));
    for (table) |e| try t.expectEqualStrings(e.name, longestMatch(e.name).?.name);
}
