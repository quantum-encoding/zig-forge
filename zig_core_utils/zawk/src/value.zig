//! Values, strings and arrays of a running awk program.

const std = @import("std");
const core = @import("core");

// ── Strings ─────────────────────────────────────────────────────────────────

/// Text shared by reference count. Freed memory is kept by size for the next use.
pub const Str = struct {
    refs: u32,
    /// Size class of the block, or `large`.
    class: u32,
    len: usize,
    /// How long the text may become where it is.
    room: usize,

    const large = 99;
    const least = 5;

    pub fn bytes(s: *Str) []u8 {
        return @as([*]u8, @ptrCast(s))[@sizeOf(Str)..][0..s.len];
    }
    pub fn ref(s: *Str) *Str {
        s.refs += 1;
        return s;
    }
    pub fn drop(s: *Str) void {
        s.refs -= 1;
        if (s.refs > 0) return;
        const p: [*]align(16) u8 = @ptrCast(@alignCast(s));
        if (s.class == large) {
            std.heap.page_allocator.free(p[0 .. @sizeOf(Str) + s.room]);
        } else {
            const f: *Free = @ptrCast(@alignCast(s));
            const k = s.class;
            f.next = free[k];
            free[k] = f;
        }
    }

    const Free = struct { next: ?*Free };
    var free: [17]?*Free = @splat(null);

    /// Text of this length, to be filled in.
    pub fn alloc(len: usize) *Str {
        return withRoom(len, len);
    }

    /// The same, with room to grow to at least `room`.
    pub fn withRoom(len: usize, room: usize) *Str {
        const need = std.math.add(usize, @sizeOf(Str), room) catch core.oom();
        var p: *Str = undefined;
        const k: u32 = @max(least, std.math.log2_int_ceil(usize, need));
        if (k < free.len) {
            if (free[k]) |f| {
                free[k] = f.next;
                p = @ptrCast(@alignCast(f));
            } else p = @ptrCast(@alignCast(core.arena.alignedAlloc(u8, .@"16", @as(usize, 1) << @intCast(k)) catch core.oom()));
            p.class = k;
            p.room = (@as(usize, 1) << @intCast(k)) - @sizeOf(Str);
        } else {
            p = @ptrCast(@alignCast(std.heap.page_allocator.alignedAlloc(u8, .@"16", need) catch core.oom()));
            p.class = large;
            p.room = room;
        }
        p.refs = 1;
        p.len = len;
        return p;
    }

    pub fn of(s: []const u8) *Str {
        const r = alloc(s.len);
        @memcpy(r.bytes(), s);
        return r;
    }
};

// ── Values ──────────────────────────────────────────────────────────────────

pub const Value = struct {
    kind: Kind = .none,
    n: f64 = 0,
    s: ?*Str = null,

    pub const Kind = enum {
        /// Never assigned: empty and zero.
        none,
        number,
        string,
        /// Input, which counts as a number if it looks like one. Not looked at yet.
        input,
        /// Input that does.
        numeric,
    };

    pub fn num(n: f64) Value {
        return .{ .kind = .number, .n = n };
    }
    pub fn boolean(b: bool) Value {
        return num(@floatFromInt(@intFromBool(b)));
    }
    /// Takes over the reference.
    pub fn str(s: *Str) Value {
        return .{ .kind = .string, .s = s };
    }
    pub fn text(s: []const u8) Value {
        return str(.of(s));
    }
    pub fn input(s: []const u8) Value {
        return .{ .kind = .input, .s = .of(s) };
    }
    pub fn copy(v: Value) Value {
        if (v.s) |s| s.refs += 1;
        return v;
    }
    pub fn drop(v: Value) void {
        if (v.s) |s| s.drop();
    }

    pub fn number(v: Value) f64 {
        return switch (v.kind) {
            .none => 0,
            .number, .numeric => v.n,
            .string, .input => toNumber(v.s.?.bytes()),
        };
    }

    /// Settle what input is.
    pub fn settle(v: *Value) void {
        if (v.kind != .input) return;
        if (looksNumeric(v.s.?.bytes())) |n| {
            v.kind = .numeric;
            v.n = n;
        } else v.kind = .string;
    }

    pub fn truth(v0: Value) bool {
        var v = v0;
        v.settle();
        return switch (v.kind) {
            .none => false,
            .number, .numeric => v.n != 0,
            else => v.s.?.len > 0,
        };
    }
};

const blanks = " \t\n\r\x0b\x0c";

/// Length of the number at the start of `s`, which has no blanks in front.
fn numberLength(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const first = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i - first;
    if (i < s.len and s[i] == '.') {
        const dot = i;
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        digits += i - dot - 1;
    }
    if (digits == 0) {
        // "+inf" and "-nan" count, with a sign only.
        if (first == 1 and s.len >= 4) for ([_][]const u8{ "inf", "nan" }) |w| {
            if (std.ascii.startsWithIgnoreCase(s[1..], w) and (s.len == 4 or !std.ascii.isAlphanumeric(s[4]))) return 4;
        };
        return 0;
    }
    if (i < s.len and s[i] | 0x20 == 'e') {
        var k = i + 1;
        if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
        if (k < s.len and std.ascii.isDigit(s[k])) {
            while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
            return k;
        }
    }
    return i;
}

fn convert(s: []const u8) f64 {
    // Small whole numbers are most of what there is.
    if (s.len < 16) whole: {
        const neg = s[0] == '-';
        var v: i64 = 0;
        for (s[@intFromBool(neg or s[0] == '+')..]) |c| {
            if (!std.ascii.isDigit(c)) break :whole;
            v = v * 10 + (c - '0');
        }
        if (neg) return if (v == 0) -0.0 else @floatFromInt(-v);
        return @floatFromInt(v);
    }
    const n = std.fmt.parseFloat(f64, s) catch return 0;
    return n;
}

pub fn toNumber(s: []const u8) f64 {
    const t = std.mem.trimStart(u8, s, blanks);
    const n = numberLength(t);
    return if (n == 0) 0 else convert(t[0..n]);
}

pub fn looksNumeric(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, blanks);
    if (t.len == 0) return null;
    const c = t[0];
    if (!std.ascii.isDigit(c) and c != '.' and c != '-' and c != '+') return null;
    return if (numberLength(t) == t.len) convert(t) else null;
}

/// The whole number that `n` is, or null.
pub fn whole(n: f64) ?i64 {
    if (!(n > -9e15 and n < 9e15)) return null;
    const i: i64 = @intFromFloat(n);
    return if (@as(f64, @floatFromInt(i)) == n) i else null;
}

/// Any number as an integer, cut and kept within bounds.
pub fn toInt(n: f64) i64 {
    if (std.math.isNan(n)) return 0;
    return std.math.lossyCast(i64, n);
}

// ── Arrays ──────────────────────────────────────────────────────────────────

/// A hash table that remembers the order in which its elements came.
pub const Array = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    buckets: []u32 = &.{},
    count: usize = 0,

    pub const Entry = struct {
        /// Null once deleted.
        key: ?*Str,
        value: Value,
        hash: u32,
        next: u32,
    };
    const nil = std.math.maxInt(u32);

    fn hashOf(k: []const u8) u32 {
        return @truncate(std.hash.Wyhash.hash(0, k));
    }

    pub fn find(a: *Array, k: []const u8) ?*Value {
        if (a.count == 0) return null;
        const h = hashOf(k);
        var i = a.buckets[h & (a.buckets.len - 1)];
        while (i != nil) {
            const e = &a.entries.items[i];
            if (e.hash == h and std.mem.eql(u8, e.key.?.bytes(), k)) return &e.value;
            i = e.next;
        }
        return null;
    }

    /// The element, made if it is not there. Valid until the next change.
    pub fn get(a: *Array, k: []const u8) *Value {
        if (a.find(k)) |v| return v;
        if (a.entries.items.len >= a.buckets.len) a.rebuild();
        const h = hashOf(k);
        const b = &a.buckets[h & (a.buckets.len - 1)];
        a.entries.append(gpa, .{ .key = .of(k), .value = .{}, .hash = h, .next = b.* }) catch core.oom();
        b.* = @intCast(a.entries.items.len - 1);
        a.count += 1;
        return &a.entries.items[a.entries.items.len - 1].value;
    }

    /// Drop deleted entries, and make room for more when that is not enough.
    fn rebuild(a: *Array) void {
        var n: usize = 0;
        for (a.entries.items) |e| if (e.key != null) {
            a.entries.items[n] = e;
            n += 1;
        };
        a.entries.items.len = n;
        const size = std.math.ceilPowerOfTwo(usize, @max(8, n * 2)) catch core.oom();
        if (size != a.buckets.len) {
            gpa.free(a.buckets);
            a.buckets = gpa.alloc(u32, size) catch core.oom();
        }
        @memset(a.buckets, nil);
        for (a.entries.items, 0..) |*e, i| {
            const b = &a.buckets[e.hash & (size - 1)];
            e.next = b.*;
            b.* = @intCast(i);
        }
    }

    pub fn delete(a: *Array, k: []const u8) void {
        if (a.count == 0) return;
        const h = hashOf(k);
        var at = &a.buckets[h & (a.buckets.len - 1)];
        while (at.* != nil) {
            const e = &a.entries.items[at.*];
            if (e.hash == h and std.mem.eql(u8, e.key.?.bytes(), k)) {
                at.* = e.next;
                e.key.?.drop();
                e.key = null;
                e.value.drop();
                e.value = .{};
                a.count -= 1;
                return;
            }
            at = &e.next;
        }
    }

    pub fn clear(a: *Array) void {
        for (a.entries.items) |e| if (e.key) |k| {
            k.drop();
            e.value.drop();
        };
        a.entries.clearRetainingCapacity();
        @memset(a.buckets, nil);
        a.count = 0;
    }

    pub fn deinit(a: *Array) void {
        a.clear();
        a.entries.deinit(gpa);
        gpa.free(a.buckets);
        a.* = .{};
    }

    /// The keys now, each with a reference of its own.
    pub fn keys(a: *Array) []*Str {
        const l = gpa.alloc(*Str, a.count) catch core.oom();
        var n: usize = 0;
        for (a.entries.items) |e| if (e.key) |k| {
            l[n] = k.ref();
            n += 1;
        };
        return l;
    }
};

/// For tables that grow and go: memory that is given back.
pub const gpa: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = poolAlloc, .resize = noResize, .remap = noRemap, .free = poolFree } };

/// Blocks of powers of two, kept by size; large ones come from the system.
var pools: [20]?*Block = @splat(null);
const Block = struct { next: ?*Block };

fn classOf(len: usize) u6 {
    return @intCast(@max(4, std.math.log2_int_ceil(usize, @max(len, 1))));
}
fn poolAlloc(_: *anyopaque, len: usize, _: std.mem.Alignment, ra: usize) ?[*]u8 {
    const k = classOf(len);
    if (k >= pools.len) return std.heap.page_allocator.rawAlloc(len, .@"16", ra);
    if (pools[k]) |b| {
        pools[k] = b.next;
        return @ptrCast(b);
    }
    return core.arena.rawAlloc(@as(usize, 1) << k, .@"16", ra);
}
fn noResize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}
fn noRemap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}
fn poolFree(_: *anyopaque, m: []u8, _: std.mem.Alignment, ra: usize) void {
    const k = classOf(m.len);
    if (k >= pools.len) return std.heap.page_allocator.rawFree(m, .@"16", ra);
    const b: *Block = @ptrCast(@alignCast(m.ptr));
    b.next = pools[k];
    pools[k] = b;
}
