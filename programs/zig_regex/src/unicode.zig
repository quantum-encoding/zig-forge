//! Unicode 17.0.0: the sets behind `\p{...}` and Unicode's `\d \s \w`, and simple case folding.
//! The data is unicode.bin; unicode_tables.zig says what lies where.

const std = @import("std");
const tables = @import("unicode_tables.zig");
const blob = @embedFile("unicode.bin");

pub const max_char = 0x10ffff;

/// Walks a set: LEB128 differences between where ranges begin and where they end.
pub const Ranges = struct {
    bytes: []const u8,
    at: usize = 0,
    edge: u32 = 0,

    fn step(r: *Ranges) ?u32 {
        if (r.at >= r.bytes.len) return null;
        var shift: u5 = 0;
        while (true) {
            const b = r.bytes[r.at];
            r.at += 1;
            r.edge += @as(u32, b & 0x7f) << shift;
            if (b < 0x80) return r.edge;
            shift += 7;
        }
    }

    /// The next range, both ends included.
    pub fn next(r: *Ranges) ?[2]u32 {
        const lo = r.step() orelse return null;
        const end = r.step() orelse return null;
        return .{ lo, end - 1 };
    }
};

fn lookup(table: []const tables.Named, name: []const u8) ?Ranges {
    var lo: usize = 0;
    var hi = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, name, table[mid][0])) {
            .eq => return .{ .bytes = blob[table[mid][1]..][0..table[mid][2]] },
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

const longest_name = 64;

/// Case, spaces, hyphens and underscores do not count in a name (UAX #44, LM3).
fn loose(buffer: *[longest_name]u8, name: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (name) |c| {
        if (c == ' ' or c == '-' or c == '_') continue;
        if (n == buffer.len) return null;
        buffer[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buffer[0..n];
}

/// The set that `\p{name}` means: a general category, a script or a property, or one of
/// `gc=`, `sc=` and `scx=` with a value.
pub fn property(full: []const u8) ?Ranges {
    var a: [longest_name]u8 = undefined;
    var b: [longest_name]u8 = undefined;
    if (std.mem.indexOfScalar(u8, full, '=')) |eq| {
        const key = loose(&a, full[0..eq]) orelse return null;
        const value = loose(&b, full[eq + 1 ..]) orelse return null;
        const is = struct {
            fn is(x: []const u8, short: []const u8, long: []const u8) bool {
                return std.mem.eql(u8, x, short) or std.mem.eql(u8, x, long);
            }
        }.is;
        if (is(key, "gc", "generalcategory")) return lookup(&tables.general_categories, value);
        if (is(key, "sc", "script")) return lookup(&tables.scripts, value);
        if (is(key, "scx", "scriptextensions")) return lookup(&tables.script_extensions, value);
        return null;
    }
    const name = loose(&a, full) orelse return null;
    return lookup(&tables.general_categories, name) orelse lookup(&tables.scripts, name) orelse
        lookup(&tables.properties, name);
}

/// `which` is 'd', 's' or 'w', as UTS #18 has them.
pub fn perl(which: u8) Ranges {
    return lookup(&tables.perl, &.{which}).?;
}

pub fn isWord(c: u32) bool {
    if (c < 0x80) return isWordByte(@intCast(c));
    var r = perl('w');
    while (r.next()) |x| {
        if (c < x[0]) return false;
        if (c <= x[1]) return true;
    }
    return false;
}

pub fn isWordByte(b: u8) bool {
    return switch (b) {
        '0'...'9', 'A'...'Z', 'a'...'z', '_' => true,
        else => false,
    };
}

fn foldPair(i: usize) [2]u32 {
    const p = blob[tables.fold_offset + i * 6 ..][0..6];
    return .{ std.mem.readInt(u24, p[0..3], .little), std.mem.readInt(u24, p[3..6], .little) };
}

/// Characters that equal one of a range when case is ignored, without those of the range
/// that have no other form. One may come more than once.
pub const Folds = struct {
    i: usize,
    hi: u32,

    pub fn next(f: *Folds) ?u32 {
        if (f.i >= tables.fold_count) return null;
        const p = foldPair(f.i);
        if (p[0] > f.hi) return null;
        f.i += 1;
        return p[1];
    }
};

pub fn folds(lo: u32, hi: u32) Folds {
    var a: usize = 0;
    var b: usize = tables.fold_count;
    while (a < b) {
        const mid = a + (b - a) / 2;
        if (foldPair(mid)[0] < lo) a = mid + 1 else b = mid;
    }
    return .{ .i = a, .hi = hi };
}

pub const Char = struct { c: ?u32, len: u3 };

/// The character that begins at `i`. A byte that begins none is null, and one byte long.
pub fn decode(s: []const u8, i: usize) Char {
    const bad: Char = .{ .c = null, .len = 1 };
    const b = s[i];
    if (b < 0x80) return .{ .c = b, .len = 1 };
    const n: u3 = switch (b) {
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => return bad,
    };
    if (s.len - i < n) return bad;
    var c: u32 = b & (@as(u8, 0x7f) >> n);
    for (s[i + 1 ..][0 .. n - 1]) |x| {
        if (x & 0xc0 != 0x80) return bad;
        c = c << 6 | (x & 0x3f);
    }
    const least: u32 = switch (n) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (c < least or c > max_char or (c >= 0xd800 and c <= 0xdfff)) return bad;
    return .{ .c = c, .len = n };
}

/// The character that ends right before `i`, or null.
pub fn decodeBefore(s: []const u8, i: usize) ?u32 {
    var k: usize = 1;
    while (k <= 4 and k <= i) : (k += 1) {
        if (s[i - k] & 0xc0 == 0x80) continue;
        const d = decode(s[0..i], i - k);
        return if (d.len == k) d.c else null;
    }
    return null;
}

/// Writes a character that is not a surrogate as UTF-8.
pub fn encode(c: u32, out: *[4]u8) u3 {
    if (c < 0x80) {
        out[0] = @intCast(c);
        return 1;
    }
    const n: u3 = if (c < 0x800) 2 else if (c < 0x10000) 3 else 4;
    var rest = c;
    var k: usize = n - 1;
    while (k > 0) : (k -= 1) {
        out[k] = @intCast(0x80 | (rest & 0x3f));
        rest >>= 6;
    }
    const lead: u32 = switch (n) {
        2 => 0xc0,
        3 => 0xe0,
        else => 0xf0,
    };
    out[0] = @intCast(lead | rest);
    return n;
}

test "names" {
    const first = struct {
        fn first(name: []const u8) ?u32 {
            var r = property(name) orelse return null;
            return (r.next() orelse return null)[0];
        }
    }.first;
    try std.testing.expectEqual('A', first("Lu"));
    try std.testing.expectEqual('A', first("__upper case-let ter"));
    try std.testing.expectEqual(0x370, first("Greek"));
    try std.testing.expectEqual(0xb7, first("scx=Grek"));
    try std.testing.expectEqual(null, first("Klingon"));
    try std.testing.expectEqual(null, first("a" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "UTF-8, against std" {
    var c: u32 = 0;
    while (c <= max_char) : (c += if (c < 0x3000) 1 else 97) {
        if (c >= 0xd800 and c <= 0xdfff) continue;
        var a: [4]u8 = undefined;
        var b: [4]u8 = undefined;
        const n = encode(c, &a);
        try std.testing.expectEqualSlices(u8, b[0..try std.unicode.utf8Encode(@intCast(c), &b)], a[0..n]);
        try std.testing.expectEqual(Char{ .c = c, .len = n }, decode(&a, 0));
        try std.testing.expectEqual(c, decodeBefore(a[0..n], n).?);
    }
}

test "bytes that belong to no character, read backwards" {
    // One continuation byte too many, one too few, and none that begins it.
    for ([_][]const u8{ "a\x80", "é\x80", "\xe2\x98", "\x80\x80\x80\x80\x80", "\xff" }) |s| try std.testing.expectEqual(null, decodeBefore(s, s.len));
    try std.testing.expectEqual(null, decodeBefore("a", 0));
}

test "sequences that UTF-8 does not have" {
    // The Unicode Standard, table 3-7.
    for ([_][]const u8{ "\xc0\x80", "\xc1\xbf", "\xe0\x9f\xbf", "\xed\xa0\x80", "\xf0\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xe2\x98", "\x80", "\xff", "\xe2a\x80" }) |s|
        try std.testing.expectEqual(Char{ .c = null, .len = 1 }, decode(s, 0));
}
