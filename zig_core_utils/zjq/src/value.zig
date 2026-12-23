//! JSON values with reference counts. A value that only one place holds is changed in
//! place; others are copied first, one level at a time.

const std = @import("std");
const core = @import("core");

/// Blocks of up to 32 KiB come from free lists by size, larger ones from the system.
pub const gpa: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
} };

const classes = 12;
const pages = std.heap.page_allocator;
var lists: [classes]?*Free = @splat(null);
var chunk: []u8 = &.{};
const Free = struct { next: ?*Free };

fn class(len: usize) ?usize {
    if (len <= 16) return 0;
    const c = std.math.log2_int_ceil(usize, len) - 4;
    return if (c < classes) c else null;
}

fn alloc(_: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
    const c = class(len) orelse return pages.rawAlloc(len, al, ra);
    if (lists[c]) |f| {
        lists[c] = f.next;
        return @ptrCast(f);
    }
    const size = @as(usize, 16) << @intCast(c);
    if (chunk.len < size) {
        const p = pages.rawAlloc(1 << 20, .fromByteUnits(16), ra) orelse return null;
        chunk = p[0 .. 1 << 20];
    }
    defer chunk = chunk[size..];
    return chunk.ptr;
}

fn resize(_: *anyopaque, b: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
    const c = class(b.len) orelse return class(n) == null and pages.rawResize(b, al, n, ra);
    return class(n) == c;
}

fn remap(_: *anyopaque, b: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
    const c = class(b.len) orelse return if (class(n) == null) pages.rawRemap(b, al, n, ra) else null;
    return if (class(n) == c) b.ptr else null;
}

fn free(_: *anyopaque, b: []u8, al: std.mem.Alignment, ra: usize) void {
    const c = class(b.len) orelse return pages.rawFree(b, al, ra);
    const f: *Free = @ptrCast(@alignCast(b.ptr));
    f.next = lists[c];
    lists[c] = f;
}

pub fn create(comptime T: type) *T {
    return gpa.create(T) catch core.oom();
}

// ── Values ──────────────────────────────────────────────────────────────────

pub const Value = union(enum) {
    null,
    false,
    true,
    num: f64,
    /// A number as it was written, where that says more than the f64.
    lit: *Lit,
    str: *Str,
    arr: *Arr,
    obj: *Obj,

    pub fn from(b: bool) Value {
        return if (b) .true else .false;
    }

    pub fn number(v: Value) ?f64 {
        return switch (v) {
            .num => |n| n,
            .lit => |l| l.value,
            else => null,
        };
    }

    pub fn int(n: anytype) Value {
        return .{ .num = @floatFromInt(n) };
    }

    pub fn text(s: []const u8) Value {
        return .{ .str = Str.make(s) };
    }

    pub fn truthy(v: Value) bool {
        return v != .null and v != .false;
    }

    pub fn dup(v: Value) Value {
        switch (v) {
            .lit => |x| x.refs += 1,
            .str => |x| x.refs += 1,
            .arr => |x| x.refs += 1,
            .obj => |x| x.refs += 1,
            else => {},
        }
        return v;
    }

    pub fn drop(v: Value) void {
        switch (v) {
            .null, .false, .true, .num => {},
            .lit => |x| {
                x.refs -= 1;
                if (x.refs > 0) return;
                gpa.free(x.text);
                gpa.destroy(x);
            },
            .str => |x| x.drop(),
            .arr => |x| {
                x.refs -= 1;
                if (x.refs == 0) bury(v);
            },
            .obj => |x| {
                x.refs -= 1;
                if (x.refs == 0) bury(v);
            },
        }
    }

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .null => "null",
            .false, .true => "boolean",
            .num, .lit => "number",
            .str => "string",
            .arr => "array",
            .obj => "object",
        };
    }
};

/// Containers to be freed. Nesting can be deeper than the stack allows, so they are
/// freed one after the other.
var graves: std.ArrayListUnmanaged(Value) = .empty;
var burying = false;

fn bury(v: Value) void {
    graves.append(gpa, v) catch core.oom();
    if (burying) return;
    burying = true;
    defer burying = false;
    while (graves.pop()) |g| switch (g) {
        .arr => |a| {
            for (a.items.items) |x| x.drop();
            a.items.deinit(gpa);
            gpa.destroy(a);
        },
        .obj => |o| {
            for (o.entries.items) |e| if (e.key) |k| {
                k.drop();
                e.value.drop();
            };
            o.entries.deinit(gpa);
            gpa.free(o.index);
            gpa.destroy(o);
        },
        else => unreachable,
    };
}

pub const Lit = struct {
    refs: u32 = 1,
    value: f64,
    text: []const u8,
};

pub const Str = struct {
    refs: u32 = 1,
    /// 0 until it is needed.
    hash: u32 = 0,
    b: std.ArrayListUnmanaged(u8) = .empty,

    pub fn make(from: []const u8) *Str {
        const x = create(Str);
        x.* = .{};
        // Most strings never grow, so there is no room to spare.
        x.b.ensureTotalCapacityPrecise(gpa, from.len) catch core.oom();
        x.b.appendSliceAssumeCapacity(from);
        return x;
    }

    /// Takes over a list whose memory comes from `gpa`.
    pub fn own(list: std.ArrayListUnmanaged(u8)) *Str {
        const x = create(Str);
        x.* = .{ .b = list };
        return x;
    }

    pub fn drop(x: *Str) void {
        x.refs -= 1;
        if (x.refs > 0) return;
        x.b.deinit(gpa);
        gpa.destroy(x);
    }

    pub inline fn s(x: *const Str) []const u8 {
        return x.b.items;
    }

    fn hashed(x: *Str) u32 {
        if (x.hash == 0) x.hash = hashOf(x.b.items);
        return x.hash;
    }

    /// `x` with `t` added, in place if nobody else holds it.
    pub fn append(x: *Str, t: []const u8) *Str {
        var y = x;
        if (x.refs > 1) {
            y = create(Str);
            y.* = .{};
            y.b.ensureTotalCapacity(gpa, x.b.items.len + t.len) catch core.oom();
            y.b.appendSliceAssumeCapacity(x.b.items);
            x.refs -= 1;
        }
        y.hash = 0;
        y.b.appendSlice(gpa, t) catch core.oom();
        return y;
    }
};

fn hashOf(b: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(0, b))) | 1;
}

pub const Arr = struct {
    refs: u32 = 1,
    items: std.ArrayListUnmanaged(Value) = .empty,

    pub fn make() *Arr {
        const x = create(Arr);
        x.* = .{};
        return x;
    }

    /// Takes over `v`.
    pub fn push(x: *Arr, v: Value) void {
        x.items.append(gpa, v) catch core.oom();
    }

    /// An array only the caller holds, in exchange for the caller's reference.
    pub fn own(x: *Arr) *Arr {
        if (x.refs == 1) return x;
        x.refs -= 1;
        return x.slice(0, x.items.items.len);
    }

    pub fn slice(x: *const Arr, a: usize, b: usize) *Arr {
        const y = make();
        y.items.ensureTotalCapacityPrecise(gpa, b - a) catch core.oom();
        for (x.items.items[a..b]) |v| y.items.appendAssumeCapacity(v.dup());
        return y;
    }
};

pub const Obj = struct {
    refs: u32 = 1,
    /// Keys that are not deleted.
    live: usize = 0,
    /// In the order they were added. A deleted entry has no key.
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    /// Entry numbers plus one by hash, for objects too large to look through.
    index: []u32 = &.{},

    pub const Entry = struct { key: ?*Str, value: Value };
    const small = 8;

    pub fn make() *Obj {
        const x = create(Obj);
        x.* = .{};
        return x;
    }

    pub fn own(x: *Obj) *Obj {
        if (x.refs == 1) return x;
        x.refs -= 1;
        const y = make();
        y.entries.ensureTotalCapacityPrecise(gpa, x.live) catch core.oom();
        for (x.entries.items) |e| if (e.key) |k| {
            k.refs += 1;
            y.entries.appendAssumeCapacity(.{ .key = k, .value = e.value.dup() });
        };
        y.live = x.live;
        y.reindex();
        return y;
    }

    fn reindex(x: *Obj) void {
        gpa.free(x.index);
        x.index = &.{};
        if (x.entries.items.len <= small) return;
        x.index = gpa.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, x.entries.capacity * 2)) catch core.oom();
        @memset(x.index, 0);
        for (x.entries.items, 1..) |e, i| if (e.key) |k| x.enter(k.hashed(), @intCast(i));
    }

    fn enter(x: *Obj, h: u32, i: u32) void {
        var p: usize = h & (x.index.len - 1);
        while (x.index[p] != 0) p = (p + 1) & (x.index.len - 1);
        x.index[p] = i;
    }

    fn find(x: *const Obj, key: []const u8, hash: ?u32) ?usize {
        if (x.index.len == 0) {
            for (x.entries.items, 0..) |e, i| if (e.key) |k| {
                const s = k.s();
                if (s.len == key.len and (s.ptr == key.ptr or std.mem.eql(u8, s, key))) return i;
            };
            return null;
        }
        const h = hash orelse hashOf(key);
        var p: usize = h & (x.index.len - 1);
        while (x.index[p] != 0) : (p = (p + 1) & (x.index.len - 1)) {
            const i = x.index[p] - 1;
            // An entry that was deleted still leads on to those behind it.
            if (x.entries.items[i].key) |k| if (k.hashed() == h and std.mem.eql(u8, k.s(), key)) return i;
        }
        return null;
    }

    pub fn get(x: *const Obj, key: []const u8) ?Value {
        return x.entries.items[x.find(key, null) orelse return null].value;
    }

    pub fn getStr(x: *const Obj, key: *Str) ?Value {
        const h = if (x.index.len > 0) key.hashed() else null;
        return x.entries.items[x.find(key.s(), h) orelse return null].value;
    }

    /// Where the value of a key is, to be changed. The object must be the caller's own.
    pub fn at(x: *Obj, key: []const u8) ?*Value {
        return &x.entries.items[x.find(key, null) orelse return null].value;
    }

    /// Takes over key and value. The object must be the caller's own.
    pub fn put(x: *Obj, key: *Str, v: Value) void {
        if (x.find(key.s(), if (x.index.len > 0) key.hashed() else null)) |i| {
            key.drop();
            x.entries.items[i].value.drop();
            x.entries.items[i].value = v;
            return;
        }
        const full = x.entries.items.len == x.entries.capacity;
        x.entries.append(gpa, .{ .key = key, .value = v }) catch core.oom();
        x.live += 1;
        if (full or (x.index.len == 0 and x.entries.items.len > small)) x.reindex() else if (x.index.len > 0)
            x.enter(key.hashed(), @intCast(x.entries.items.len));
    }

    pub fn set(x: *Obj, key: []const u8, v: Value) void {
        x.put(Str.make(key), v);
    }

    pub fn remove(x: *Obj, key: []const u8) void {
        const e = &x.entries.items[x.find(key, null) orelse return];
        e.key.?.drop();
        e.value.drop();
        e.* = .{ .key = null, .value = .null };
        x.live -= 1;
        if (x.entries.items.len < 16 or x.live * 2 > x.entries.items.len) {
            // Without an index a gap costs little; at the end it costs nothing.
            while (x.index.len == 0 and x.entries.items.len > 0 and x.entries.getLast().key == null) _ = x.entries.pop();
            return;
        }
        var n: usize = 0;
        for (x.entries.items) |old| if (old.key != null) {
            x.entries.items[n] = old;
            n += 1;
        };
        x.entries.items.len = n;
        x.reindex();
    }

    /// The keys in order. They stay the object's, the list is the caller's.
    pub fn sorted(x: *const Obj) []*Str {
        const list = gpa.alloc(*Str, x.live) catch core.oom();
        var n: usize = 0;
        for (x.entries.items) |e| if (e.key) |k| {
            list[n] = k;
            n += 1;
        };
        std.mem.sort(*Str, list, {}, struct {
            fn less(_: void, a: *Str, b: *Str) bool {
                return std.mem.lessThan(u8, a.s(), b.s());
            }
        }.less);
        return list;
    }
};

// ── Order ───────────────────────────────────────────────────────────────────

/// Values nested deeper than this are taken as equal from there on.
const max_depth = 10000;

pub fn order(a: Value, b: Value) std.math.Order {
    return orderAt(a, b, 0);
}

fn rank(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .false => 1,
        .true => 2,
        .num, .lit => 3,
        .str => 4,
        .arr => 5,
        .obj => 6,
    };
}

fn orderAt(a: Value, b: Value, depth: usize) std.math.Order {
    if (rank(a) != rank(b)) return std.math.order(rank(a), rank(b));
    if (depth > max_depth) return .eq;
    switch (a) {
        .null, .false, .true => return .eq,
        .num, .lit => {
            if (a == .lit and b == .lit) return decimalOrder(a.lit.text, b.lit.text);
            const x = a.number().?;
            const y = b.number().?;
            // Not a number comes before all numbers, itself included.
            if (std.math.isNan(x)) return .lt;
            if (std.math.isNan(y)) return .gt;
            return std.math.order(x, y);
        },
        .str => |x| return if (x == b.str) .eq else std.mem.order(u8, x.s(), b.str.s()),
        .arr => |x| {
            if (x == b.arr) return .eq;
            const p = x.items.items;
            const q = b.arr.items.items;
            for (p[0..@min(p.len, q.len)], q[0..@min(p.len, q.len)]) |v, w| {
                const o = orderAt(v, w, depth + 1);
                if (o != .eq) return o;
            }
            return std.math.order(p.len, q.len);
        },
        .obj => |x| {
            const y = b.obj;
            if (x == y) return .eq;
            const p = x.sorted();
            defer gpa.free(p);
            const q = y.sorted();
            defer gpa.free(q);
            for (p[0..@min(p.len, q.len)], q[0..@min(p.len, q.len)]) |v, w| {
                const o = std.mem.order(u8, v.s(), w.s());
                if (o != .eq) return o;
            }
            if (p.len != q.len) return std.math.order(p.len, q.len);
            for (p) |k| {
                const o = orderAt(x.getStr(k).?, y.getStr(k).?, depth + 1);
                if (o != .eq) return o;
            }
            return .eq;
        },
    }
}

pub fn equal(a: Value, b: Value) bool {
    return equalAt(a, b, 0);
}

fn equalAt(a: Value, b: Value, depth: usize) bool {
    if (depth > max_depth) return true;
    switch (a) {
        .str => |x| return b == .str and (x == b.str or std.mem.eql(u8, x.s(), b.str.s())),
        .arr => |x| {
            if (b != .arr) return false;
            if (x == b.arr) return true;
            if (x.items.items.len != b.arr.items.items.len) return false;
            for (x.items.items, b.arr.items.items) |v, w| if (!equalAt(v, w, depth + 1)) return false;
            return true;
        },
        .obj => |x| {
            if (b != .obj) return false;
            if (x == b.obj) return true;
            if (x.live != b.obj.live) return false;
            for (x.entries.items) |e| if (e.key) |k| {
                if (!equalAt(e.value, b.obj.getStr(k) orelse return false, depth + 1)) return false;
            };
            return true;
        },
        else => return orderAt(a, b, depth) == .eq,
    }
}

/// The very same value, not just an equal one.
pub fn identical(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null, .false, .true => true,
        .num => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.num)),
        .lit => |x| x == b.lit,
        .str => |x| x == b.str,
        .arr => |x| x == b.arr,
        .obj => |x| x == b.obj,
    };
}

// ── Numbers ─────────────────────────────────────────────────────────────────

/// A decimal number: its digits without leading zeros, times ten to the exponent.
const Decimal = struct {
    negative: bool,
    /// May have a point in it, and leading zeros.
    digits: []const u8,
    exponent: i64,

    fn digit(d: Decimal, i: usize) u8 {
        const point = std.mem.indexOfScalar(u8, d.digits, '.') orelse d.digits.len;
        return d.digits[if (i < point) i else i + 1];
    }

    fn count(d: Decimal) usize {
        return d.digits.len - @intFromBool(std.mem.indexOfScalar(u8, d.digits, '.') != null);
    }
};

/// Read [+-]digits[.digits][e[+-]digits] with a digit before the exponent.
fn decimal(s: []const u8) ?Decimal {
    var i: usize = 0;
    const negative = s.len > 0 and s[0] == '-';
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) i = 1;
    var from = i;
    var point: ?usize = null;
    var n: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '0'...'9' => n += 1,
        '.' => {
            if (point != null) return null;
            point = i;
        },
        else => break,
    };
    if (n == 0) return null;
    const end = i;
    var e: i64 = 0;
    if (i < s.len) {
        if (s[i] != 'e' and s[i] != 'E') return null;
        i += 1;
        const down = i < s.len and s[i] == '-';
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        if (i == s.len) return null;
        while (i < s.len) : (i += 1) {
            if (s[i] < '0' or s[i] > '9') return null;
            e = @min(e * 10 + s[i] - '0', 1 << 40);
        }
        if (down) e = -e;
    }
    if (point) |p| e -= @intCast(end - p - 1);
    while (from < end and (s[from] == '0' or s[from] == '.') and n > 1) : (from += 1) {
        if (s[from] == '0') n -= 1;
    }
    return .{ .negative = negative, .digits = s[from..end], .exponent = e };
}

fn decimalOrder(a: []const u8, b: []const u8) std.math.Order {
    const x = decimal(a).?;
    const y = decimal(b).?;
    const xz = x.digit(0) == '0';
    const yz = y.digit(0) == '0';
    if (xz and yz) return .eq;
    if (xz) return if (y.negative) .gt else .lt;
    if (yz or x.negative != y.negative) return if (x.negative) .lt else .gt;
    const n = x.count();
    const m = y.count();
    var o = std.math.order(x.exponent + @as(i64, @intCast(n)), y.exponent + @as(i64, @intCast(m)));
    var i: usize = 0;
    while (o == .eq and i < @max(n, m)) : (i += 1)
        o = std.math.order(if (i < n) x.digit(i) else '0', if (i < m) y.digit(i) else '0');
    return if (x.negative) o.invert() else o;
}

/// A number as it is written in JSON or in a program, or null if it is none.
pub fn parseNumber(s: []const u8) ?Value {
    // Most numbers are short and whole.
    if (s.len > 0 and s.len <= 15) {
        var n: u64 = 0;
        for (s, 0..) |c, i| {
            if (c < '0' or c > '9') {
                if (i == 0 and c == '-' and s.len > 1 and s[1] != '0') continue;
                break;
            }
            n = n * 10 + c - '0';
        } else {
            const f: f64 = @floatFromInt(n);
            return .{ .num = if (s[0] == '-') -f else f };
        }
    }
    const d = decimal(s) orelse return null;
    const f = std.fmt.parseFloat(f64, std.mem.trimStart(u8, s, "+")) catch return null;
    const n = d.count();
    const adjusted = d.exponent + @as(i64, @intCast(n)) - 1;
    // Up to 15 digits an f64 gives back what was written, if it was in the shortest
    // form. Longer numbers are kept as text, also so that they compare digit by digit
    // with others that were written out.
    if (n <= 15 and d.exponent <= 0 and adjusted >= -4 and (d.exponent == 0 or d.digit(n - 1) != '0') and
        !(d.negative and f == 0)) return .{ .num = f };
    var b: std.ArrayListUnmanaged(u8) = .empty;
    b.ensureTotalCapacityPrecise(gpa, n + 3) catch core.oom();
    const add = struct {
        fn add(l: *std.ArrayListUnmanaged(u8), t: []const u8) void {
            l.appendSlice(gpa, t) catch core.oom();
        }
    }.add;
    if (d.negative) add(&b, "-");
    if (d.exponent <= 0 and adjusted >= -6) {
        const whole = @as(i64, @intCast(n)) + d.exponent;
        if (whole <= 0) {
            add(&b, "0.");
            for (0..@intCast(-whole)) |_| add(&b, "0");
        }
        for (0..n) |i| {
            if (i > 0 and i == whole) add(&b, ".");
            add(&b, &.{d.digit(i)});
        }
    } else {
        for (0..n) |i| {
            if (i == 1) add(&b, ".");
            add(&b, &.{d.digit(i)});
        }
        b.print(gpa, "E{c}{d}", .{ @as(u8, if (adjusted < 0) '-' else '+'), @abs(adjusted) }) catch core.oom();
    }
    const l = create(Lit);
    l.* = .{ .value = f, .text = b.toOwnedSlice(gpa) catch core.oom() };
    return .{ .lit = l };
}

/// The shortest text that reads back as the same number. What JSON cannot say is
/// written as null or as the largest number.
pub fn formatNumber(b: *[40]u8, x: f64) []const u8 {
    if (std.math.isNan(x)) return "null";
    const v = if (std.math.isInf(x)) std.math.copysign(std.math.floatMax(f64), x) else x;
    if (@abs(v) < 1e15 and @trunc(v) == v and !(v == 0 and std.math.signbit(v)))
        return std.fmt.bufPrint(b, "{d}", .{@as(i64, @trunc(v))}) catch unreachable;
    var t: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&t, "{e}", .{v}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, s, 'e').?;
    const point = 1 + (std.fmt.parseInt(i32, s[e + 1 ..], 10) catch unreachable);
    var digits: [24]u8 = undefined;
    var n: usize = 0;
    for (s[0..e]) |c| if (c >= '0' and c <= '9') {
        digits[n] = c;
        n += 1;
    };
    var w: std.Io.Writer = .fixed(b);
    if (v < 0 or std.math.signbit(v)) w.writeByte('-') catch unreachable;
    const len: i32 = @intCast(n);
    if (v == 0) {
        w.writeByte('0') catch unreachable;
    } else if (point <= -4 or point > len + 15) {
        w.writeByte(digits[0]) catch unreachable;
        if (n > 1) w.print(".{s}", .{digits[1..n]}) catch unreachable;
        w.print("e{c}{d:0>2}", .{ @as(u8, if (point < 1) '-' else '+'), @abs(point - 1) }) catch unreachable;
    } else if (point <= 0) {
        w.writeAll("0.") catch unreachable;
        w.splatByteAll('0', @intCast(-point)) catch unreachable;
        w.writeAll(digits[0..n]) catch unreachable;
    } else {
        for (0..@intCast(@max(point, len))) |i| {
            if (i == point) w.writeByte('.') catch unreachable;
            w.writeByte(if (i < n) digits[i] else '0') catch unreachable;
        }
    }
    return w.buffered();
}
