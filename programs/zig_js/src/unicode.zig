//! Unicode 17.0.0 lookups over the generated tables: identifier classes, simple and special
//! case mapping, case folding, property sets for RegExp, and the four normalization forms.
const std = @import("std");
const t = @import("unicode_tables.zig");

const blob = t.blob;

fn u32At(sec: t.Section, i: usize) u32 {
    return std.mem.readInt(u32, blob[sec.off + i * 4 ..][0..4], .little);
}

/// Walks the LEB128 inversion list of one property set.
pub const RangeIter = struct {
    bytes: []const u8,
    pos: usize = 0,
    prev: u32 = 0,

    fn next1(it: *RangeIter) ?u32 {
        if (it.pos >= it.bytes.len) return null;
        var shift: u5 = 0;
        var v: u32 = 0;
        while (true) {
            const b = it.bytes[it.pos];
            it.pos += 1;
            v |= @as(u32, b & 0x7f) << shift;
            if (b & 0x80 == 0) break;
            shift += 7;
        }
        it.prev += v;
        return it.prev;
    }

    /// The next inclusive range.
    pub fn next(it: *RangeIter) ?[2]u21 {
        const lo = it.next1() orelse return null;
        const hi = it.next1() orelse return null;
        return .{ @intCast(lo), @intCast(hi - 1) };
    }
};

fn lookupNamed(table: []const t.Named, name: []const u8) ?RangeIter {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, table[mid].name, name)) {
            .eq => return .{ .bytes = blob[table[mid].off..][0..table[mid].len] },
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// The strings of a property of strings, as `tools/gen_emoji.py` packs them.
pub const Sequences = struct {
    list: usize,
    last: usize,
    at: usize = 0,
    left: usize = 0,
    /// The one before.
    text: [longest]u21 = undefined,
    len: usize = 0,

    pub const longest = 16;
    const data = @embedFile("emoji.bin");
    const names = [_][]const u8{ "Basic_Emoji", "Emoji_Keycap_Sequence", "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Flag_Sequence", "RGI_Emoji_Tag_Sequence", "RGI_Emoji_ZWJ_Sequence" };

    /// Null for a name that ECMA-262 does not have.
    pub fn of(name: []const u8) ?Sequences {
        if (std.mem.eql(u8, name, "RGI_Emoji")) return .{ .list = 0, .last = names.len };
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return .{ .list = i, .last = i + 1 };
        return null;
    }

    /// Valid until the next call.
    pub fn next(s: *Sequences) ?[]const u21 {
        while (s.left == 0) {
            if (s.list == s.last) return null;
            var at: usize = 0;
            for (0..s.list) |_| at += 4 + @as(usize, std.mem.readInt(u16, data[at + 2 ..][0..2], .little));
            s.left = std.mem.readInt(u16, data[at..][0..2], .little);
            s.at = at + 4;
            s.len = 0;
            s.list += 1;
        }
        s.left -= 1;
        const head = data[s.at];
        s.at += 1;
        const from = head >> 4;
        const to = from + (head & 15);
        for (from..to) |i| {
            var shift: u5 = 0;
            var x: u32 = 0;
            while (true) {
                const b = data[s.at];
                s.at += 1;
                x |= @as(u32, b & 0x7f) << shift;
                if (b & 0x80 == 0) break;
                shift += 7;
            }
            const before: i32 = if (i < s.len) s.text[i] else 0;
            const d: i32 = if (x & 1 == 0) @intCast(x >> 1) else -@as(i32, @intCast((x + 1) >> 1));
            s.text[i] = @intCast(before + d);
        }
        s.len = to;
        return s.text[0..to];
    }
};

/// The set named by `\p{name}` or `\p{name=value}`, or null when ECMA-262 does not define it.
pub fn property(name: []const u8, value: ?[]const u8) ?RangeIter {
    if (value) |v| {
        if (std.mem.eql(u8, name, "General_Category") or std.mem.eql(u8, name, "gc"))
            return lookupNamed(&t.general_categories, v);
        if (std.mem.eql(u8, name, "Script") or std.mem.eql(u8, name, "sc"))
            return lookupNamed(&t.scripts, v);
        if (std.mem.eql(u8, name, "Script_Extensions") or std.mem.eql(u8, name, "scx"))
            return lookupNamed(&t.script_extensions, v);
        return null;
    }
    return lookupNamed(&t.general_categories, name) orelse lookupNamed(&t.binary_properties, name);
}

/// Whether `c` has the binary property.
pub fn inSet(comptime name: []const u8, c: u21) bool {
    return inTable(&t.binary_properties, name, c);
}

pub fn inCategory(comptime name: []const u8, c: u21) bool {
    return inTable(&t.general_categories, name, c);
}

fn inTable(comptime table: []const t.Named, comptime name: []const u8, c: u21) bool {
    const ref = comptime blk: {
        @setEvalBranchQuota(100000);
        for (table) |e| {
            if (std.mem.eql(u8, e.name, name)) break :blk e;
        }
        unreachable;
    };
    var it: RangeIter = .{ .bytes = blob[ref.off..][0..ref.len] };
    while (it.next()) |r| {
        if (c < r[0]) return false;
        if (c <= r[1]) return true;
    }
    return false;
}

pub fn isIdStart(c: u21) bool {
    if (c < 0x80) return (c | 0x20 >= 'a' and c | 0x20 <= 'z') or c == '$' or c == '_';
    return inSet("ID_Start", c);
}

pub fn isIdContinue(c: u21) bool {
    if (c < 0x80) return isIdStart(c) or (c >= '0' and c <= '9');
    if (c == 0x200c or c == 0x200d) return true;
    return inSet("ID_Continue", c);
}

/// WhiteSpace or LineTerminator.
pub fn isSpace(c: u21) bool {
    return switch (c) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

pub fn isLineTerminator(c: u21) bool {
    return c == '\n' or c == '\r' or c == 0x2028 or c == 0x2029;
}

fn mapRuns(sec: t.Section, c: u21) u21 {
    const n = sec.len / 3;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (u32At(sec, mid * 3) <= c) lo = mid + 1 else hi = mid;
    }
    // Runs with stride 2 may interleave with a neighbour, so look back a few runs.
    var k: usize = 0;
    while (lo > 0 and k < 3) : (k += 1) {
        lo -= 1;
        const start = u32At(sec, lo * 3);
        const meta = u32At(sec, lo * 3 + 1);
        const stride = meta & 0xff;
        const count = meta >> 8;
        const off = c - start;
        if (off % stride == 0 and off / stride < count)
            return @intCast(c +% u32At(sec, lo * 3 + 2));
    }
    return c;
}

pub fn toUpper(c: u21) u21 {
    if (c < 0x80) return if (c >= 'a' and c <= 'z') c - 32 else c;
    return mapRuns(t.upper_runs, c);
}

pub fn toLower(c: u21) u21 {
    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;
    return mapRuns(t.lower_runs, c);
}

/// Simple case folding (CaseFolding.txt statuses C and S).
pub fn fold(c: u21) u21 {
    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;
    return mapRuns(t.fold_runs, c);
}

fn special(sec: t.Section, c: u21, out: *[3]u21) ?usize {
    var lo: usize = 0;
    var hi: usize = sec.len / 4;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const k = u32At(sec, mid * 4);
        if (k == c) {
            var n: usize = 0;
            while (n < 3 and u32At(sec, mid * 4 + 1 + n) != 0) : (n += 1)
                out[n] = @intCast(u32At(sec, mid * 4 + 1 + n));
            return n;
        }
        if (k < c) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Full unconditional uppercase mapping; returns the number of code points written.
pub fn upperFull(c: u21, out: *[3]u21) usize {
    if (c >= 0x80) if (special(t.special_upper, c, out)) |n| return n;
    out[0] = toUpper(c);
    return 1;
}

pub fn lowerFull(c: u21, out: *[3]u21) usize {
    if (c >= 0x80) if (special(t.special_lower, c, out)) |n| return n;
    out[0] = toLower(c);
    return 1;
}

pub fn isCased(c: u21) bool {
    return inSet("Cased", c);
}

pub fn isCaseIgnorable(c: u21) bool {
    return inSet("Case_Ignorable", c);
}

/// RegExp Canonicalize: simple folding with /u, else the one-unit uppercase rule.
pub fn canonicalize(c: u21, unicode: bool) u21 {
    if (unicode) return fold(c);
    var buf: [3]u21 = undefined;
    if (upperFull(c, &buf) != 1) return c;
    const u = buf[0];
    if (u > 0xffff) return c;
    if (c >= 128 and u < 128) return c;
    return u;
}

// Normalization ---------------------------------------------------------------------------

pub const Form = enum { nfc, nfd, nfkc, nfkd };

fn ccc(c: u21) u8 {
    if (c < 0x300) return 0;
    const sec = t.ccc_runs;
    var lo: usize = 0;
    var hi: usize = sec.len / 2;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (u32At(sec, mid * 2) <= c) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return 0;
    const start = u32At(sec, (lo - 1) * 2);
    const meta = u32At(sec, (lo - 1) * 2 + 1);
    return if (c - start < meta >> 8) @truncate(meta) else 0;
}

const s_base = 0xac00;
const l_base = 0x1100;
const v_base = 0x1161;
const t_base = 0x11a7;

fn decompose(gpa: std.mem.Allocator, out: *std.ArrayList(u21), c: u21, compat: bool) error{OutOfMemory}!void {
    if (c < 0xa0) return out.append(gpa, c);
    if (c >= s_base and c < s_base + 11172) {
        const s = c - s_base;
        try out.append(gpa, l_base + s / 588);
        try out.append(gpa, v_base + (s % 588) / 28);
        if (s % 28 != 0) try out.append(gpa, t_base + s % 28);
        return;
    }
    const sec = t.decomp_index;
    var lo: usize = 0;
    var hi: usize = sec.len / 2;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const e = u32At(sec, mid * 2);
        const k = e & 0x1fffff;
        if (k == c) {
            if (e >> 31 == 1 and !compat) break;
            const ref = u32At(sec, mid * 2 + 1);
            // Decomposition chains in the UCD are at most a few levels deep.
            for (0..ref & 0xff) |i| try decompose(gpa, out, @intCast(u32At(t.decomp_pool, (ref >> 8) + i)), compat);
            return;
        }
        if (k < c) lo = mid + 1 else hi = mid;
    }
    try out.append(gpa, c);
}

fn compose(a: u21, b: u21) ?u21 {
    if (a >= l_base and a < l_base + 19 and b >= v_base and b < v_base + 21)
        return s_base + ((a - l_base) * 21 + (b - v_base)) * 28;
    if (a >= s_base and a < s_base + 11172 and (a - s_base) % 28 == 0 and b > t_base and b < t_base + 28)
        return a + (b - t_base);
    const sec = t.compositions;
    var lo: usize = 0;
    var hi: usize = sec.len / 3;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const ka = u32At(sec, mid * 3);
        const kb = u32At(sec, mid * 3 + 1);
        if (ka == a and kb == b) return @intCast(u32At(sec, mid * 3 + 2));
        if (ka < a or (ka == a and kb < b)) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Normalize code points (lone surrogates pass through). The caller owns the result.
pub fn normalize(gpa: std.mem.Allocator, input: []const u21, form: Form) error{OutOfMemory}!std.ArrayList(u21) {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(gpa);
    const compat = form == .nfkc or form == .nfkd;
    for (input) |c| try decompose(gpa, &out, c, compat);

    // Canonical ordering: a stable sort of each run of non-starters.
    const items = out.items;
    var i: usize = 0;
    while (i < items.len) {
        if (ccc(items[i]) == 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < items.len and ccc(items[j]) != 0) j += 1;
        std.sort.block(u21, items[i..j], {}, struct {
            fn lt(_: void, a: u21, b: u21) bool {
                return ccc(a) < ccc(b);
            }
        }.lt);
        i = j;
    }
    if (form == .nfd or form == .nfkd) return out;

    var starter: ?usize = null;
    var last_ccc: u8 = 0;
    var w: usize = 0;
    for (items) |c| {
        const cc = ccc(c);
        if (starter) |s| {
            const adjacent = w == s + 1;
            if (adjacent or (last_ccc != 0 and last_ccc < cc)) {
                if (compose(items[s], c)) |m| {
                    items[s] = m;
                    continue;
                }
            }
        }
        if (cc == 0) starter = w;
        last_ccc = cc;
        items[w] = c;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
    return out;
}

test "case mapping against UnicodeData and SpecialCasing rows" {
    const eq = std.testing.expectEqual;
    try eq(@as(u21, 0x178), toUpper(0xff));
    try eq(@as(u21, 0x1e9e), toUpper(0x1e9e));
    try eq(@as(u21, 0xdf), toLower(0x1e9e));
    try eq(@as(u21, 0x10428), toLower(0x10400));
    try eq(@as(u21, 0x101), toLower(0x100));
    try eq(@as(u21, 0x3c3), fold(0x3c2));
    var b: [3]u21 = undefined;
    try eq(@as(usize, 2), upperFull(0xdf, &b));
    try eq(@as(u21, 'S'), b[1]);
}
