//! Strings are sequences of UTF-16 code units, stored as Latin-1 bytes when every unit fits
//! and as ropes while being concatenated. Interned strings (atoms) are property keys.
const std = @import("std");
const churn = @import("churn.zig");
const heap = @import("heap.zig");
const unicode = @import("unicode.zig");
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("value.zig").Error;

pub const max_len = (1 << 29) - 24;

/// Borrowed flat contents.
pub const View = union(enum) {
    latin1: []const u8,
    wide: []const u16,

    pub inline fn len(v: View) usize {
        return switch (v) {
            inline else => |s| s.len,
        };
    }

    pub inline fn at(v: View, i: usize) u16 {
        return switch (v) {
            inline else => |s| s[i],
        };
    }

    /// The code point starting at `i`; a lone surrogate is returned as itself.
    pub fn codePoint(v: View, i: usize) struct { cp: u21, len: u2 } {
        const a = v.at(i);
        if (a >= 0xd800 and a < 0xdc00 and i + 1 < v.len()) {
            const b = v.at(i + 1);
            if (b >= 0xdc00 and b < 0xe000)
                return .{ .cp = 0x10000 + ((@as(u21, a) - 0xd800) << 10) + (b - 0xdc00), .len = 2 };
        }
        return .{ .cp = a, .len = 1 };
    }

    pub fn slice(v: View, a: usize, b: usize) View {
        return switch (v) {
            .latin1 => |s| .{ .latin1 = s[a..b] },
            .wide => |s| .{ .wide = s[a..b] },
        };
    }

    pub fn eql(a: View, b: View) bool {
        if (a.len() != b.len()) return false;
        if (a == .latin1 and b == .latin1) return std.mem.eql(u8, a.latin1, b.latin1);
        if (a == .wide and b == .wide) return std.mem.eql(u16, a.wide, b.wide);
        for (0..a.len()) |i| if (a.at(i) != b.at(i)) return false;
        return true;
    }

    pub fn eqlAscii(a: View, b: []const u8) bool {
        return a.eql(.{ .latin1 = b });
    }

    pub fn order(a: View, b: View) std.math.Order {
        const n = @min(a.len(), b.len());
        for (0..n) |i| {
            const x = a.at(i);
            const y = b.at(i);
            if (x != y) return std.math.order(x, y);
        }
        return std.math.order(a.len(), b.len());
    }

    pub fn hash(v: View, seed: u32) u32 {
        var h: u32 = seed;
        switch (v) {
            inline else => |s| for (s) |c| {
                h = mixed(h, c);
            },
        }
        return ended(h);
    }

    /// `hash` of the string that `bytes`, valid UTF-8, stand for.
    pub fn hashUtf8(bytes: []const u8, seed: u32) u32 {
        var h: u32 = seed;
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (it.nextCodepoint()) |c| if (c < 0x10000) {
            h = mixed(h, @intCast(c));
        } else for (surrogates(c)) |u| {
            h = mixed(h, u);
        };
        return ended(h);
    }

    /// The same as `bytes`, valid UTF-8.
    pub fn eqlUtf8(a: View, bytes: []const u8) bool {
        var i: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (it.nextCodepoint()) |c| {
            const two = if (c < 0x10000) [2]u16{ @intCast(c), 0 } else surrogates(c);
            for (two[0..if (c < 0x10000) 1 else 2]) |u| {
                if (i == a.len() or a.at(i) != u) return false;
                i += 1;
            }
        }
        return i == a.len();
    }

    fn surrogates(c: u21) [2]u16 {
        const x = c - 0x10000;
        return .{ @intCast(0xd800 + (x >> 10)), @intCast(0xdc00 + (x & 0x3ff)) };
    }

    fn mixed(was: u32, c: u16) u32 {
        const h = (was ^ c) *% 0x01000193;
        return h ^ (h >> 15);
    }

    fn ended(was: u32) u32 {
        const h = (was ^ (was >> 16)) *% 0x85ebca6b;
        return h ^ (h >> 13);
    }

    /// How many units of `b` match `a` from position `at` on. `b` must fit there.
    pub fn matching(a: View, at_: usize, b: View) usize {
        switch (a) {
            inline else => |x| switch (b) {
                inline else => |y| {
                    var j: usize = 0;
                    while (j < y.len and x[at_ + j] == y[j]) j += 1;
                    return j;
                },
            },
        }
    }

    /// An array index in canonical decimal form (0 to 2^32 - 2).
    pub fn arrayIndex(v: View) ?u32 {
        const n = v.len();
        if (n == 0 or n > 10) return null;
        const c0 = v.at(0);
        if (c0 == '0') return if (n == 1) 0 else null;
        var x: u64 = 0;
        for (0..n) |i| {
            const c = v.at(i);
            if (c < '0' or c > '9') return null;
            x = x * 10 + (c - '0');
        }
        return if (x < 0xffffffff) @intCast(x) else null;
    }
};

pub const String = struct {
    cell: heap.Cell,
    len: u32,
    hash: u32 = 0,
    atom: bool = false,
    data: Data,

    pub const Data = union(enum) {
        latin1: []u8,
        wide: []u16,
        rope: [2]*String,
    };

    /// Flat contents; flattens a rope first.
    pub fn view(s: *String, rt: *Runtime) Error!View {
        if (s.data == .rope) try flatten(s, rt);
        return s.flat();
    }

    /// The hash of a flat string, computed once.
    pub fn hashed(s: *String, seed: u32) u32 {
        if (s.hash == 0) s.hash = s.flat().hash(seed);
        return s.hash;
    }

    /// Contents of a string known to be flat (every atom is).
    pub fn flat(s: *const String) View {
        return switch (s.data) {
            .latin1 => |d| .{ .latin1 = d },
            .wide => |d| .{ .wide = d },
            .rope => unreachable,
        };
    }
};

fn isWide(rt: *Runtime, stack: *std.ArrayList(*String), s: *String) Error!bool {
    const gpa = rt.gpa;
    stack.clearRetainingCapacity();
    try stack.append(gpa, s);
    while (stack.pop()) |n| switch (n.data) {
        .latin1 => {},
        .wide => return true,
        .rope => |r| {
            try stack.append(gpa, r[0]);
            try stack.append(gpa, r[1]);
        },
    };
    return false;
}

fn flatten(s: *String, rt: *Runtime) Error!void {
    const gpa = rt.gpa;
    var stack: std.ArrayList(*String) = .empty;
    defer stack.deinit(gpa);
    if (try isWide(rt, &stack, s)) try fill(u16, s, rt, &stack) else try fill(u8, s, rt, &stack);
}

fn fill(comptime T: type, s: *String, rt: *Runtime, stack: *std.ArrayList(*String)) Error!void {
    const gpa = rt.gpa;
    const buf = try gpa.alloc(T, s.len);
    errdefer gpa.free(buf);
    var end: usize = s.len;
    stack.clearRetainingCapacity();
    try stack.append(gpa, s);
    while (stack.pop()) |n| switch (n.data) {
        .rope => |r| {
            try stack.append(gpa, r[0]);
            try stack.append(gpa, r[1]);
        },
        .latin1 => |d| {
            end -= d.len;
            for (buf[end..][0..d.len], d) |*o, c| o.* = c;
        },
        .wide => |d| {
            end -= d.len;
            for (buf[end..][0..d.len], d) |*o, c| o.* = @truncate(c);
        },
    };
    s.data = if (T == u8) .{ .latin1 = buf } else .{ .wide = buf };
}

fn make(rt: *Runtime, data: String.Data, len: usize) Error!*String {
    return rt.heap.create(String, .string, .{ .cell = undefined, .len = @intCast(len), .data = data });
}

/// A string from Latin-1 (or ASCII) bytes.
pub fn fromLatin1(rt: *Runtime, bytes: []const u8) Error!*String {
    if (bytes.len == 0) return rt.empty_string;
    if (bytes.len == 1) return rt.charString(bytes[0]);
    if (bytes.len > max_len) return rt.throwRange("Invalid string length", .{});
    rt.heap.reserve(bytes.len);
    const buf = try rt.gpa.dupe(u8, bytes);
    errdefer rt.gpa.free(buf);
    return make(rt, .{ .latin1 = buf }, buf.len);
}

/// A string from code units, narrowed to Latin-1 when they fit.
pub fn fromUnits(rt: *Runtime, units: []const u16) Error!*String {
    if (units.len > max_len) return rt.throwRange("Invalid string length", .{});
    var bits: u16 = 0;
    for (units) |u| bits |= u;
    if (bits < 256) {
        if (units.len == 0) return rt.empty_string;
        if (units.len == 1) return rt.charString(units[0]);
        rt.heap.reserve(units.len);
        const buf = try rt.gpa.alloc(u8, units.len);
        errdefer rt.gpa.free(buf);
        for (buf, units) |*o, u| o.* = @intCast(u);
        return make(rt, .{ .latin1 = buf }, buf.len);
    }
    rt.heap.reserve(units.len * 2);
    const buf = try rt.gpa.dupe(u16, units);
    errdefer rt.gpa.free(buf);
    return make(rt, .{ .wide = buf }, buf.len);
}

pub fn fromView(rt: *Runtime, v: View) Error!*String {
    return switch (v) {
        .latin1 => |s| fromLatin1(rt, s),
        .wide => |s| fromUnits(rt, s),
    };
}

/// A string from UTF-8 (WTF-8 tolerated); each invalid byte becomes U+FFFD.
pub fn fromUtf8(rt: *Runtime, bytes: []const u8) Error!*String {
    for (bytes) |b| {
        if (b >= 0x80) break;
    } else return fromLatin1(rt, bytes);
    var b: Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (n > 1 and i + n <= bytes.len) {
            const cp: ?u21 = switch (n) {
                2 => std.unicode.utf8Decode2(bytes[i..][0..2].*) catch null,
                3 => std.unicode.utf8Decode3AllowSurrogateHalf(bytes[i..][0..3].*) catch null,
                else => std.unicode.utf8Decode4(bytes[i..][0..4].*) catch null,
            };
            if (cp) |c| {
                try b.codePoint(c);
                i += n;
                continue;
            }
        }
        try b.unit(if (bytes[i] < 0x80) bytes[i] else 0xfffd);
        i += 1;
    }
    return b.finish();
}

/// UTF-8 bytes of a code point; a surrogate or out-of-range value becomes U+FFFD.
pub fn encodeUtf8(cp: u21, buf: *[4]u8) []const u8 {
    const n = std.unicode.utf8Encode(cp, buf) catch {
        buf[0..3].* = .{ 0xef, 0xbf, 0xbd };
        return buf[0..3];
    };
    return buf[0..n];
}

/// UTF-8 for the host; lone surrogates become U+FFFD. The caller frees the result.
pub fn toUtf8(gpa: std.mem.Allocator, v: View) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < v.len()) {
        const c = v.codePoint(i);
        i += c.len;
        var buf: [4]u8 = undefined;
        try out.appendSlice(gpa, encodeUtf8(c.cp, &buf));
    }
    return out.toOwnedSlice(gpa);
}

pub fn concat(rt: *Runtime, a: *String, b: *String) Error!*String {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    const n = @as(usize, a.len) + b.len;
    if (n > max_len) return rt.throwRange("Invalid string length", .{});
    if (n >= 32) {
        try rt.heap.root(&a.cell);
        try rt.heap.root(&b.cell);
        return make(rt, .{ .rope = .{ a, b } }, n);
    }
    // Short strings are never ropes.
    var buf: [32]u16 = undefined;
    const va = a.flat();
    const vb = b.flat();
    for (0..va.len()) |i| buf[i] = va.at(i);
    for (0..vb.len()) |i| buf[va.len() + i] = vb.at(i);
    return fromUnits(rt, buf[0..n]);
}

pub fn substring(rt: *Runtime, s: *String, a: usize, b: usize) Error!*String {
    if (a >= b) return rt.empty_string;
    if (a == 0 and b == s.len) return s;
    try rt.heap.root(&s.cell);
    return fromView(rt, (try s.view(rt)).slice(a, b));
}

/// The first `needle` in `hay` at or after `from`. Charges for every unit compared, as a
/// repetitive text makes that the product of both lengths.
pub fn find(rt: *Runtime, hay: View, needle: View, from: usize) Error!?usize {
    const n = needle.len();
    const m = hay.len();
    if (n > m or from > m - n) return null;
    if (n == 0) return from;
    const first = needle.at(0);
    var i = from;
    while (i <= m - n) {
        const next = switch (hay) {
            .latin1 => |h| if (first > 0xff) null else std.mem.indexOfScalarPos(u8, h[0 .. m - n + 1], i, @intCast(first)),
            .wide => |h| std.mem.indexOfScalarPos(u16, h[0 .. m - n + 1], i, first),
        } orelse {
            try rt.tick((m - i) / 16);
            return null;
        };
        const k = hay.matching(next, needle);
        try rt.tick(1 + (next - i) / 16 + k / 2);
        if (k == n) return next;
        i = next + 1;
    }
    return null;
}

pub fn eql(rt: *Runtime, a: *String, b: *String) Error!bool {
    if (a == b) return true;
    if (a.len != b.len) return false;
    if (a.atom and b.atom) return false;
    try rt.tick(a.len / 16);
    return (try a.view(rt)).eql(try b.view(rt));
}

/// Accumulates units, starting as Latin-1 and widening on the first unit above 0xff.
pub const Builder = struct {
    rt: *Runtime,
    narrow: std.ArrayList(u8) = .empty,
    wide: std.ArrayList(u16) = .empty,
    is_wide: bool = false,

    pub fn init(rt: *Runtime) Builder {
        return .{ .rt = rt };
    }

    pub fn deinit(b: *Builder) void {
        b.narrow.deinit(b.rt.gpa);
        b.wide.deinit(b.rt.gpa);
    }

    pub fn len(b: *const Builder) usize {
        return if (b.is_wide) b.wide.items.len else b.narrow.items.len;
    }

    fn widen(b: *Builder) Error!void {
        if (b.is_wide) return;
        try b.wide.ensureTotalCapacity(b.rt.gpa, b.narrow.items.len + 16);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        for (b.narrow.items) |c| b.wide.appendAssumeCapacity(c);
        b.narrow.clearAndFree(b.rt.gpa);
        b.is_wide = true;
    }

    fn room(b: *Builder, n: usize) Error!void {
        if (n > max_len or b.len() > max_len - n) return b.rt.throwRange("Invalid string length", .{});
    }

    pub fn unit(b: *Builder, u: u16) Error!void {
        try b.room(1);
        if (u > 0xff) try b.widen();
        if (b.is_wide) try b.wide.append(b.rt.gpa, u) else try b.narrow.append(b.rt.gpa, @intCast(u));
    }

    pub fn codePoint(b: *Builder, c: u21) Error!void {
        if (c < 0x10000) return b.unit(@intCast(c));
        try b.unit(@intCast(0xd800 + ((c - 0x10000) >> 10)));
        try b.unit(@intCast(0xdc00 + ((c - 0x10000) & 0x3ff)));
    }

    pub fn latin1(b: *Builder, s: []const u8) Error!void {
        try b.room(s.len);
        if (!b.is_wide) return b.narrow.appendSlice(b.rt.gpa, s);
        try b.wide.ensureUnusedCapacity(b.rt.gpa, s.len);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        for (s) |c| b.wide.appendAssumeCapacity(c);
    }

    pub fn print(b: *Builder, comptime fmt: []const u8, args: anytype) Error!void {
        var buf: [64]u8 = undefined;
        try b.latin1(std.fmt.bufPrint(&buf, fmt, args) catch return b.rt.throwInternal("formatted piece too long", .{}));
    }

    pub fn view(b: *Builder, v: View) Error!void {
        switch (v) {
            .latin1 => |s| try b.latin1(s),
            .wide => |s| {
                try b.room(s.len);
                var bits: u16 = 0;
                for (s) |u| bits |= u;
                if (bits > 0xff) try b.widen();
                if (b.is_wide) return b.wide.appendSlice(b.rt.gpa, s);
                try b.narrow.ensureUnusedCapacity(b.rt.gpa, s.len);
                // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
                for (s) |u| b.narrow.appendAssumeCapacity(@intCast(u));
            },
        }
    }

    pub fn string(b: *Builder, s: *String) Error!void {
        try b.view(try s.view(b.rt));
    }

    /// A point `restore` can cut back to.
    pub fn save(b: *const Builder) usize {
        return b.len();
    }

    pub fn restore(b: *Builder, n: usize) void {
        if (b.is_wide) b.wide.shrinkRetainingCapacity(n) else b.narrow.shrinkRetainingCapacity(n);
    }

    pub fn finish(b: *Builder) Error!*String {
        // What it took to append the units one by one.
        try b.rt.tick(b.len() / 4);
        return if (b.is_wide) fromUnits(b.rt, b.wide.items) else fromLatin1(b.rt, b.narrow.items);
    }
};

/// The intern table. Weak: a dying atom leaves it when swept.
pub const Atoms = struct {
    set: std.HashMapUnmanaged(*String, void, Ctx, 75) = .empty,
    gone: u32 = 0,
    seed: u32 = 0x811c9dc5,

    const Ctx = struct {
        pub fn hash(_: Ctx, s: *String) u64 {
            return spread(s.hash);
        }
        pub fn eql(_: Ctx, a: *String, b: *String) bool {
            return a == b;
        }
    };
    fn spread(h: u32) u64 {
        return @as(u64, h) *% 0x9e3779b97f4a7c15;
    }
    const Adapted = struct {
        h: u32,
        pub fn hash(c: Adapted, _: View) u64 {
            return spread(c.h);
        }
        pub fn eql(c: Adapted, v: View, s: *String) bool {
            return s.hash == c.h and s.len == v.len() and s.flat().eql(v);
        }
    };

    /// The atom spelled `v`, rooted in temps. `existing` is reused as the atom if none exists.
    pub fn intern(a: *Atoms, rt: *Runtime, v: View, existing: ?*String) Error!*String {
        const h = if (existing) |s| s.hashed(a.seed) else v.hash(a.seed);
        try rt.tick(v.len() / 4);
        if (a.set.getKeyAdapted(v, Adapted{ .h = h })) |s| {
            try rt.heap.root(&s.cell);
            return s;
        }
        try a.set.ensureUnusedCapacityContext(rt.gpa, 1, .{});
        const s = existing orelse try copyNew(rt, v);
        s.hash = h;
        s.atom = true;
        // `copyNew` may have collected, which only removes entries: the capacity holds.
        a.set.putAssumeCapacityNoClobberContext(s, {}, .{});
        return s;
    }

    /// Always a fresh cell, so shared strings (empty, one character) can themselves be made.
    fn copyNew(rt: *Runtime, v: View) Error!*String {
        switch (v) {
            .latin1 => |b| {
                const buf = try rt.gpa.dupe(u8, b);
                errdefer rt.gpa.free(buf);
                return make(rt, .{ .latin1 = buf }, buf.len);
            },
            .wide => |w| {
                // Slices of a wide source are often plain ASCII; code that compares atoms
                // with Latin-1 text relies on every atom being as narrow as it can be.
                var bits: u16 = 0;
                for (w) |u| bits |= u;
                if (bits < 256) {
                    const buf = try rt.gpa.alloc(u8, w.len);
                    errdefer rt.gpa.free(buf);
                    for (buf, w) |*o, u| o.* = @intCast(u);
                    return make(rt, .{ .latin1 = buf }, buf.len);
                }
                const buf = try rt.gpa.dupe(u16, w);
                errdefer rt.gpa.free(buf);
                return make(rt, .{ .wide = buf }, buf.len);
            },
        }
    }

    pub fn remove(a: *Atoms, s: *String) void {
        if (a.set.removeContext(s, .{})) churn.removed(&a.set, &a.gone, 1, Ctx{});
    }
};
