//! What jq programs can call: operations on values, formats, dates, and functions
//! written in jq itself.
//!
//! Functions here take over their input and only look at their arguments.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const val = @import("value.zig");
const json = @import("json.zig");
const rx = @import("rx.zig");
const parse = @import("parse.zig");
const Value = val.Value;
const Arr = val.Arr;
const Obj = val.Obj;
const Str = val.Str;
const gpa = val.gpa;
const List = std.ArrayListUnmanaged(u8);

pub const Fail = error{Raise};
/// The value of the last error.
pub var raised: Value = .null;
/// Set together with `raised` when the program is to end.
pub var halt: ?u8 = null;

pub fn raise(v: Value) Fail {
    raised.drop();
    raised = v;
    return error.Raise;
}

pub fn fail(comptime fmt: []const u8, args: anytype) Fail {
    var b: List = .empty;
    b.print(gpa, fmt, args) catch core.oom();
    return raise(.{ .str = Str.own(b) });
}

/// "string (\"abc\")", for messages.
fn typed(v: Value) []const u8 {
    return std.fmt.allocPrint(core.arena, "{s} ({s})", .{ v.typeName(), json.brief(v, 15) }) catch core.oom();
}

fn put(b: *List, s: []const u8) void {
    b.appendSlice(gpa, s) catch core.oom();
}

// ── Operators ───────────────────────────────────────────────────────────────

const max_string = 1 << 29;

pub fn operate(op: parse.Op, l: Value, r: Value) Fail!Value {
    switch (op) {
        .add => return add(l, r),
        .sub => {
            defer l.drop();
            defer r.drop();
            if (l.number()) |a| if (r.number()) |b| return .{ .num = a - b };
            if (l == .arr and r == .arr) {
                const a = Arr.make();
                for (l.arr.items.items) |x| {
                    for (r.arr.items.items) |y| {
                        if (val.equal(x, y)) break;
                    } else a.push(x.dup());
                }
                return .{ .arr = a };
            }
            return fail("{s} and {s} cannot be subtracted", .{ typed(l), typed(r) });
        },
        .mul => {
            if (l == .obj and r == .obj) return .{ .obj = merge(l.obj, r.obj, 0) };
            defer l.drop();
            defer r.drop();
            if (l.number()) |a| if (r.number()) |b| return .{ .num = a * b };
            const s, const n = if (l == .str and r.number() != null) .{ l.str, r.number().? } else if (r == .str and l.number() != null) .{ r.str, l.number().? } else return fail("{s} and {s} cannot be multiplied", .{ typed(l), typed(r) });
            if (!(n >= 0)) return .null;
            const len = s.s().len;
            const times: usize = @trunc(@max(0, @min(n, 1e12)));
            if (len *| times > max_string) return fail("Repeat string result too long", .{});
            var b: List = .empty;
            b.ensureTotalCapacityPrecise(gpa, len * times) catch core.oom();
            for (0..times) |_| b.appendSliceAssumeCapacity(s.s());
            return .{ .str = Str.own(b) };
        },
        .div => {
            defer l.drop();
            defer r.drop();
            if (l.number()) |a| if (r.number()) |b| {
                if (b == 0) return fail("{s} and {s} cannot be divided because the divisor is zero", .{ typed(l), typed(r) });
                return .{ .num = a / b };
            };
            if (l == .str and r == .str) return split(l.str.s(), r.str.s());
            return fail("{s} and {s} cannot be divided", .{ typed(l), typed(r) });
        },
        .mod => {
            defer l.drop();
            defer r.drop();
            const a = l.number() orelse return fail("{s} and {s} cannot be divided", .{ typed(l), typed(r) });
            const b = r.number() orelse return fail("{s} and {s} cannot be divided", .{ typed(l), typed(r) });
            if (std.math.isNan(a) or std.math.isNan(b)) return .{ .num = std.math.nan(f64) };
            const by = @abs(whole(b));
            if (by == 0) return fail("{s} and {s} cannot be divided (remainder) because the divisor is zero", .{ typed(l), typed(r) });
            const n = whole(a);
            const x: f64 = @floatFromInt(@abs(n) % by);
            return .{ .num = if (n < 0 and x != 0) -x else x };
        },
        .eq, .ne, .lt, .le, .gt, .ge => {
            defer l.drop();
            defer r.drop();
            if (op == .eq) return .from(val.equal(l, r));
            if (op == .ne) return .from(!val.equal(l, r));
            const o = val.order(l, r);
            return .from(switch (op) {
                .lt => o == .lt,
                .le => o != .gt,
                .gt => o == .gt,
                else => o != .lt,
            });
        },
        .alt => {
            if (l.truthy()) {
                r.drop();
                return l;
            }
            l.drop();
            return r;
        },
    }
}

fn whole(x: f64) i64 {
    return std.math.lossyCast(i64, x);
}

pub fn add(l: Value, r: Value) Fail!Value {
    if (l == .null) return r;
    if (r == .null) return l;
    if (l.number()) |a| if (r.number()) |b| {
        l.drop();
        r.drop();
        return .{ .num = a + b };
    };
    if (l == .str and r == .str) {
        defer r.drop();
        if (l.str.s().len + r.str.s().len > max_string) {
            l.drop();
            return fail("String too long", .{});
        }
        return .{ .str = l.str.append(r.str.s()) };
    }
    if (l == .arr and r == .arr) {
        defer r.drop();
        // The same array on both sides grows while it is read.
        const n = r.arr.items.items.len;
        const a = l.arr.own();
        for (0..n) |i| a.push(r.arr.items.items[i].dup());
        return .{ .arr = a };
    }
    if (l == .obj and r == .obj) {
        defer r.drop();
        const o = l.obj.own();
        for (r.obj.entries.items) |e| if (e.key) |k| {
            k.refs += 1;
            o.put(k, e.value.dup());
        };
        return .{ .obj = o };
    }
    defer l.drop();
    defer r.drop();
    return fail("{s} and {s} cannot be added", .{ typed(l), typed(r) });
}

fn merge(l: *Obj, r: *Obj, depth: usize) *Obj {
    const o = l.own();
    for (r.entries.items) |e| if (e.key) |k| {
        if (e.value == .obj and depth < 10000) if (o.at(k.s())) |p| if (p.* == .obj) {
            const old = p.obj;
            p.* = .null;
            const new = merge(old, e.value.dup().obj, depth + 1);
            p.* = .{ .obj = new };
            continue;
        };
        k.refs += 1;
        o.put(k, e.value.dup());
    };
    (Value{ .obj = r }).drop();
    return o;
}

pub fn negate(v: Value) Fail!Value {
    defer v.drop();
    return .{ .num = -(v.number() orelse return fail("{s} cannot be negated", .{typed(v)})) };
}

// ── Places ──────────────────────────────────────────────────────────────────

/// Byte offset of a character, or the end.
fn byteOf(s: []const u8, n: usize) usize {
    var i: usize = 0;
    for (0..n) |_| {
        if (i >= s.len) break;
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return @min(i, s.len);
}

fn chars(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

const Span = struct { from: usize, to: usize };

fn span(o: *Obj, len: usize) Fail!Span {
    const f = o.get("start") orelse .null;
    const t = o.get("end") orelse .null;
    if ((f != .null and f.number() == null) or (t != .null and t.number() == null))
        return fail("Start and end indices of an array slice must be numbers", .{});
    const n: f64 = @floatFromInt(len);
    var a = f.number() orelse 0;
    var b = t.number() orelse n;
    if (std.math.isNan(a)) a = 0;
    if (std.math.isNan(b)) b = n;
    if (a < 0) a += n;
    if (b < 0) b += n;
    a = @floor(std.math.clamp(a, 0, n));
    b = @ceil(std.math.clamp(b, 0, n));
    const from: usize = @trunc(a);
    return .{ .from = from, .to = @max(from, @as(usize, @trunc(b))) };
}

fn cannotIndex(v: Value, key: Value) Fail {
    if (key == .str) return fail("Cannot index {s} with string \"{s}\"", .{ v.typeName(), key.str.s() });
    return fail("Cannot index {s} with {s}", .{ v.typeName(), key.typeName() });
}

/// v[key]. Takes over `v`.
pub fn index(v: Value, key: Value) Fail!Value {
    defer v.drop();
    switch (v) {
        .obj => |o| if (key == .str) return if (o.getStr(key.str)) |x| x.dup() else .null,
        .arr => |a| {
            if (key.number()) |n| {
                const i = place(a, n) orelse return .null;
                return a.items.items[i].dup();
            }
            if (key == .obj) {
                const s = try span(key.obj, a.items.items.len);
                return .{ .arr = a.slice(s.from, s.to) };
            }
            if (key == .arr) return indices(v.dup(), &.{key});
        },
        .str => |t| if (key == .obj) {
            const s = try span(key.obj, chars(t.s()));
            const from = byteOf(t.s(), s.from);
            return .text(t.s()[from..][0..byteOf(t.s()[from..], s.to - s.from)]);
        },
        .null => if (key == .str or key.number() != null) return .null else if (key == .obj) {
            _ = try span(key.obj, 0);
            return .null;
        },
        else => {},
    }
    return cannotIndex(v, key);
}

/// The element a number stands for, if there is one.
fn place(a: *const Arr, n: f64) ?usize {
    const len = a.items.items.len;
    var x = @floor(n);
    if (x < 0) x += @floatFromInt(len);
    if (!(x >= 0) or x >= @as(f64, @floatFromInt(len))) return null;
    return @trunc(x);
}

/// Follow a path. Nothing is under null.
pub fn getPath(v: Value, path: []const Value) Fail!Value {
    var x = v;
    for (path) |k| {
        if (x == .null) break;
        x = try index(x, k);
    }
    return x;
}

const max_index = 536870911;

/// Put `new` at a path. Takes over `v` and `new`.
pub fn setPath(v: Value, path: []const Value, new: Value) Fail!Value {
    if (path.len > 10000) {
        v.drop();
        new.drop();
        return fail("Path too deep", .{});
    }
    if (path.len == 0) {
        v.drop();
        return new;
    }
    const k = path[0];
    // Until it has been handed on.
    var mine = true;
    errdefer if (mine) new.drop();
    if (k == .str and (v == .obj or v == .null)) {
        const o = if (v == .null) Obj.make() else v.obj.own();
        // The child is taken out, so that it can be changed in place.
        const at = o.at(k.str.s());
        const child: Value = if (at) |p| blk: {
            defer p.* = .null;
            break :blk p.*;
        } else .null;
        mine = false;
        const x = setPath(child, path[1..], new) catch |e| {
            (Value{ .obj = o }).drop();
            return e;
        };
        if (at) |p| p.* = x else {
            k.str.refs += 1;
            o.put(k.str, x);
        }
        return .{ .obj = o };
    }
    if (k.number() != null and (v == .arr or v == .null)) {
        const n = k.number().?;
        if (std.math.isNan(n)) {
            v.drop();
            return fail("Cannot set array element at NaN index", .{});
        }
        const a = if (v == .null) Arr.make() else v.arr.own();
        errdefer (Value{ .arr = a }).drop();
        const len = a.items.items.len;
        var x = @floor(n);
        if (x < 0) x += @floatFromInt(len);
        if (x < 0) return fail("Out of bounds negative array index", .{});
        if (x > max_index) return fail("Array index too large", .{});
        const i: usize = @trunc(x);
        while (a.items.items.len <= i) a.push(.null);
        const child = a.items.items[i];
        a.items.items[i] = .null;
        mine = false;
        a.items.items[i] = try setPath(child, path[1..], new);
        return .{ .arr = a };
    }
    if (k == .obj and (v == .arr or v == .null)) {
        const a = if (v == .null) Arr.make() else v.arr.own();
        errdefer (Value{ .arr = a }).drop();
        const s = try span(k.obj, a.items.items.len);
        const old: Value = if (v == .null) .null else .{ .arr = a.slice(s.from, s.to) };
        mine = false;
        const x = try setPath(old, path[1..], new);
        if (x != .arr) {
            x.drop();
            return fail("A slice of an array can only be assigned another array", .{});
        }
        for (a.items.items[s.from..s.to]) |y| y.drop();
        a.items.replaceRange(gpa, s.from, s.to - s.from, x.arr.items.items) catch core.oom();
        for (x.arr.items.items) |y| _ = y.dup();
        x.drop();
        return .{ .arr = a };
    }
    defer v.drop();
    if (k == .obj and v == .str) return fail("Cannot update string slices", .{});
    if (k == .obj and v == .obj) return fail("Cannot update field at object index of object", .{});
    if (k == .arr and v == .arr) return fail("Cannot update field at array index of array", .{});
    return cannotIndex(v, k);
}

/// Take the value at a path out for a while, to be put back changed.
pub fn takePath(v: *Value, path: []const Value) Fail!Value {
    var p = v;
    for (path, 0..) |k, i| {
        if (p.* == .obj and k == .str) {
            p.* = .{ .obj = p.obj.own() };
            p = p.obj.at(k.str.s()) orelse return .null;
        } else if (p.* == .arr and k.number() != null) {
            p.* = .{ .arr = p.arr.own() };
            p = &p.arr.items.items[place(p.arr, k.number().?) orelse return .null];
        } else return getPath(p.dup(), path[i..]);
    }
    defer p.* = .null;
    return p.*;
}

/// Delete all of the paths, which refer to the value as it is now.
pub fn deletePaths(v: Value, paths: []const Value) Fail!Value {
    for (paths) |p| if (p != .arr) {
        v.drop();
        return fail("Path must be specified as an array", .{});
    };
    const list = gpa.dupe(Value, paths) catch core.oom();
    defer gpa.free(list);
    std.mem.sort(Value, list, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            return val.order(a, b) == .lt;
        }
    }.less);
    return deleteAt(v, list, 0);
}

fn deleteAt(v: Value, paths: []const Value, depth: usize) Fail!Value {
    if (paths.len == 0) return v;
    // The shortest comes first and takes everything below with it.
    if (paths[0].arr.items.items.len == depth) {
        v.drop();
        return .null;
    }
    if (v == .null) return v;
    if (depth > 10000) return v;
    var x = v;
    errdefer x.drop();
    var gone: std.DynamicBitSetUnmanaged = .{};
    defer gone.deinit(gpa);
    if (x == .arr) {
        x = .{ .arr = x.arr.own() };
        gone = std.DynamicBitSetUnmanaged.initEmpty(gpa, x.arr.items.items.len) catch core.oom();
    } else if (x == .obj) x = .{ .obj = x.obj.own() };
    var i: usize = 0;
    while (i < paths.len) {
        const k = paths[i].arr.items.items[depth];
        var j = i + 1;
        while (j < paths.len and val.equal(paths[j].arr.items.items[depth], k)) j += 1;
        const group = paths[i..j];
        i = j;
        const here = group[0].arr.items.items.len == depth + 1;
        if (x == .obj and k == .str) {
            if (here) x.obj.remove(k.str.s()) else if (x.obj.at(k.str.s())) |p| {
                const child = p.*;
                p.* = .null;
                p.* = try deleteAt(child, group, depth + 1);
            }
        } else if (x == .arr and k.number() != null) {
            const n = place(x.arr, k.number().?) orelse continue;
            if (here) gone.set(n) else {
                const child = x.arr.items.items[n];
                x.arr.items.items[n] = .null;
                x.arr.items.items[n] = try deleteAt(child, group, depth + 1);
            }
        } else if (x == .arr and k == .obj) {
            const s = try span(k.obj, x.arr.items.items.len);
            if (here) gone.setRangeValue(.{ .start = s.from, .end = s.to }, true) else {
                const part = try deleteAt(.{ .arr = x.arr.slice(s.from, s.to) }, group, depth + 1);
                x = try setPath(x, &.{k}, part);
            }
        } else if (!here) {
            return if (x == .obj or x == .arr) cannotIndex(x, k) else fail("Cannot delete fields from {s}", .{x.typeName()});
        } else if (x == .obj or x == .arr) {
            return fail("Cannot delete field at {s} index of {s}", .{ if (k == .str) "object" else if (k.number() != null) "array" else k.typeName(), x.typeName() });
        } else return fail("Cannot delete fields from {s}", .{x.typeName()});
    }
    if (x == .arr and gone.capacity() == x.arr.items.items.len) {
        var n: usize = 0;
        for (x.arr.items.items, 0..) |y, j| {
            if (gone.isSet(j)) y.drop() else {
                x.arr.items.items[n] = y;
                n += 1;
            }
        }
        x.arr.items.items.len = n;
    }
    return x;
}

// ── Formats ─────────────────────────────────────────────────────────────────

pub const Format = enum { text, json, csv, tsv, html, uri, urid, sh, base64, base64d, base32, base32d };

pub fn format(name: []const u8) ?Format {
    return std.meta.stringToEnum(Format, name);
}

/// Text as it is, everything else as JSON.
pub fn toString(v: Value) Value {
    if (v == .str) return v;
    defer v.drop();
    return .{ .str = Str.own(json.toText(v, .{})) };
}

const base32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/// Takes over `v`.
pub fn encode(f: Format, v: Value) Fail!Value {
    switch (f) {
        .text => return toString(v),
        .json => {
            defer v.drop();
            return .{ .str = Str.own(json.toText(v, .{})) };
        },
        .csv, .tsv => {
            defer v.drop();
            if (v != .arr) return fail("{s} cannot be {t}-formatted, only array", .{ typed(v), f });
            var b: List = .empty;
            errdefer b.deinit(gpa);
            for (v.arr.items.items, 0..) |x, i| {
                if (i > 0) b.append(gpa, if (f == .csv) ',' else '\t') catch core.oom();
                switch (x) {
                    .null => {},
                    .true, .false => put(&b, @tagName(x)),
                    .num, .lit => {
                        const n = x.number().?;
                        // Empty for what is not a number.
                        if (std.math.isNan(n)) continue;
                        var t = json.toText(x, .{});
                        defer t.deinit(gpa);
                        put(&b, t.items);
                    },
                    .str => |s| if (f == .csv) {
                        put(&b, "\"");
                        for (s.s()) |c| {
                            if (c == '"') put(&b, "\"");
                            b.append(gpa, c) catch core.oom();
                        }
                        put(&b, "\"");
                    } else for (s.s()) |c| switch (c) {
                        '\t' => put(&b, "\\t"),
                        '\n' => put(&b, "\\n"),
                        '\r' => put(&b, "\\r"),
                        '\\' => put(&b, "\\\\"),
                        else => b.append(gpa, c) catch core.oom(),
                    },
                    else => return fail("{s} is not valid in a csv row", .{typed(x)}),
                }
            }
            return .{ .str = Str.own(b) };
        },
        .html => {
            const s = toString(v);
            defer s.drop();
            var b: List = .empty;
            for (s.str.s()) |c| switch (c) {
                '<' => put(&b, "&lt;"),
                '>' => put(&b, "&gt;"),
                '&' => put(&b, "&amp;"),
                '\'' => put(&b, "&apos;"),
                '"' => put(&b, "&quot;"),
                else => b.append(gpa, c) catch core.oom(),
            };
            return .{ .str = Str.own(b) };
        },
        .uri => {
            const s = toString(v);
            defer s.drop();
            var b: List = .empty;
            for (s.str.s()) |c| {
                if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) {
                    b.append(gpa, c) catch core.oom();
                } else b.print(gpa, "%{X:0>2}", .{c}) catch core.oom();
            }
            return .{ .str = Str.own(b) };
        },
        .urid => {
            const s = toString(v);
            defer s.drop();
            var b: List = .empty;
            errdefer b.deinit(gpa);
            var i: usize = 0;
            while (i < s.str.s().len) : (i += 1) {
                const c = s.str.s()[i];
                if (c != '%') {
                    b.append(gpa, c) catch core.oom();
                    continue;
                }
                const t = s.str.s()[@min(i + 1, s.str.s().len)..];
                const x = if (t.len >= 2) std.fmt.parseInt(u8, t[0..2], 16) catch null else null;
                b.append(gpa, x orelse return fail("{s} is not a valid uri encoding", .{typed(s)})) catch core.oom();
                i += 2;
            }
            json.repair(&b);
            return .{ .str = Str.own(b) };
        },
        .sh => {
            defer v.drop();
            const list: []const Value = if (v == .arr) v.arr.items.items else &.{v};
            var b: List = .empty;
            errdefer b.deinit(gpa);
            for (list, 0..) |x, i| {
                if (i > 0) put(&b, " ");
                switch (x) {
                    .arr, .obj => return fail("{s} can not be escaped for shell", .{typed(x)}),
                    .str => |s| {
                        put(&b, "'");
                        for (s.s()) |c| if (c == '\'') put(&b, "'\\''") else b.append(gpa, c) catch core.oom();
                        put(&b, "'");
                    },
                    else => {
                        var t = json.toText(x, .{});
                        defer t.deinit(gpa);
                        put(&b, t.items);
                    },
                }
            }
            return .{ .str = Str.own(b) };
        },
        .base64 => {
            const s = toString(v);
            defer s.drop();
            const e = std.base64.standard.Encoder;
            var b: List = .empty;
            const room = b.addManyAsSlice(gpa, e.calcSize(s.str.s().len)) catch core.oom();
            _ = e.encode(room, s.str.s());
            return .{ .str = Str.own(b) };
        },
        .base32 => {
            const s = toString(v);
            defer s.drop();
            var b: List = .empty;
            var it = std.mem.window(u8, s.str.s(), 5, 5);
            while (it.next()) |w| {
                if (w.len == 0) break;
                var n: u40 = 0;
                for (0..5) |i| n = n << 8 | if (i < w.len) w[i] else 0;
                const used = (w.len * 8 + 4) / 5;
                for (0..8) |i| b.append(gpa, if (i < used) base32[@as(u5, @truncate(n >> @intCast(35 - 5 * i)))] else '=') catch core.oom();
            }
            return .{ .str = Str.own(b) };
        },
        .base64d, .base32d => {
            const s = toString(v);
            defer s.drop();
            const bits: u4 = if (f == .base64d) 6 else 5;
            var b: List = .empty;
            errdefer b.deinit(gpa);
            var n: u32 = 0;
            var have: u5 = 0;
            var digits: usize = 0;
            const text = std.mem.trimEnd(u8, s.str.s(), "=");
            for (text) |c| {
                const d: u32 = for (if (bits == 6) @as([]const u8, &std.base64.standard_alphabet_chars) else base32, 0..) |x, i| {
                    if (x == c) break @intCast(i);
                } else return fail("{s} is not valid {s} data", .{ typed(s), if (bits == 6) "base64" else "base32" });
                n = n << bits | d;
                have += bits;
                digits += 1;
                if (have >= 8) {
                    have -= 8;
                    b.append(gpa, @truncate(n >> have)) catch core.oom();
                }
            }
            // One digit alone says nothing.
            if (digits > 0 and b.items.len == 0) return fail("{s} is not valid {s} data", .{ typed(s), if (bits == 6) "base64" else "base32" });
            json.repair(&b);
            return .{ .str = Str.own(b) };
        },
    }
}

// ── Functions ───────────────────────────────────────────────────────────────

pub const Native = *const fn (Value, []const Value) Fail!Value;

pub var input_name: Value = .null;
pub var input_line: *const fn () usize = undefined;

fn math(comptime f: fn (f64) f64) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            return .{ .num = f(v.number() orelse return fail("{s} number required", .{typed(v)})) };
        }
    }.call;
}

fn math2(comptime f: fn (f64, f64) f64) Native {
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            defer v.drop();
            const x = a[0].number() orelse return fail("{s} number required", .{typed(a[0])});
            const y = a[1].number() orelse return fail("{s} number required", .{typed(a[1])});
            return .{ .num = f(x, y) };
        }
    }.call;
}

const m = struct {
    fn floor(x: f64) f64 {
        return @floor(x);
    }
    fn ceil(x: f64) f64 {
        return @ceil(x);
    }
    fn trunc(x: f64) f64 {
        return @trunc(x);
    }
    fn round(x: f64) f64 {
        return @round(x);
    }
    fn even(x: f64) f64 {
        const r = @round(x);
        return if (@abs(x - @trunc(x)) == 0.5) 2 * @round(x / 2) else r;
    }
    fn fabs(x: f64) f64 {
        return @abs(x);
    }
    fn sqrt(x: f64) f64 {
        return @sqrt(x);
    }
    fn exp(x: f64) f64 {
        return @exp(x);
    }
    fn exp2(x: f64) f64 {
        return @exp2(x);
    }
    fn exp10(x: f64) f64 {
        return std.math.pow(f64, 10, x);
    }
    fn log(x: f64) f64 {
        return @log(x);
    }
    fn log2(x: f64) f64 {
        return @log2(x);
    }
    fn log10(x: f64) f64 {
        return @log10(x);
    }
    fn sin(x: f64) f64 {
        return @sin(x);
    }
    fn cos(x: f64) f64 {
        return @cos(x);
    }
    fn tan(x: f64) f64 {
        return @tan(x);
    }
    fn lgamma(x: f64) f64 {
        return std.math.lgamma(f64, x);
    }
    fn tgamma(x: f64) f64 {
        return std.math.gamma(f64, x);
    }
    fn significand(x: f64) f64 {
        if (x == 0 or !std.math.isFinite(x)) return x;
        return std.math.frexp(x).significand * 2;
    }
    fn logb(x: f64) f64 {
        if (x == 0) return -std.math.inf(f64);
        if (std.math.isInf(x)) return std.math.inf(f64);
        if (std.math.isNan(x)) return x;
        return @floatFromInt(std.math.frexp(x).exponent - 1);
    }
    fn wrap(comptime f: anytype) fn (f64) f64 {
        return struct {
            fn call(x: f64) f64 {
                return f(x);
            }
        }.call;
    }
    fn pow(x: f64, y: f64) f64 {
        return std.math.pow(f64, x, y);
    }
    fn atan2(x: f64, y: f64) f64 {
        return std.math.atan2(x, y);
    }
    fn fmod(x: f64, y: f64) f64 {
        return if (y == 0) std.math.nan(f64) else @rem(x, y);
    }
    fn hypot(x: f64, y: f64) f64 {
        return std.math.hypot(x, y);
    }
    fn copysign(x: f64, y: f64) f64 {
        return std.math.copysign(x, y);
    }
    fn fmin(x: f64, y: f64) f64 {
        return @min(x, y);
    }
    fn fmax(x: f64, y: f64) f64 {
        return @max(x, y);
    }
    fn fdim(x: f64, y: f64) f64 {
        return if (x > y) x - y else if (x <= y) 0 else std.math.nan(f64);
    }
    fn ldexp(x: f64, y: f64) f64 {
        return std.math.ldexp(x, std.math.lossyCast(i32, y));
    }
    fn nextafter(x: f64, y: f64) f64 {
        return std.math.nextAfter(f64, x, y);
    }
    fn remainder(x: f64, y: f64) f64 {
        if (y == 0 or !std.math.isFinite(x)) return std.math.nan(f64);
        if (std.math.isInf(y)) return x;
        const b = @abs(y);
        // Exact: twice b may not fit, so halves are compared.
        var r = @rem(x, b);
        const half = b / 2;
        const q_odd = @rem(@trunc(@rem(x, 2 * b) / b), 2) != 0;
        if (@abs(r) > half or (@abs(r) == half and q_odd)) r -= std.math.copysign(b, x);
        return if (r == 0) std.math.copysign(@as(f64, 0), x) else r;
    }
};

fn typeError(v: Value, comptime what: []const u8) Fail {
    return fail("{s} " ++ what, .{typed(v)});
}

fn length(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    return switch (v) {
        .null => .int(0),
        .true, .false => typeError(v, "has no length"),
        .num, .lit => .{ .num = @abs(v.number().?) },
        .str => |s| .int(chars(s.s())),
        .arr => |a| .int(a.items.items.len),
        .obj => |o| .int(o.live),
    };
}

fn byteLength(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str) return typeError(v, "only strings have UTF-8 byte length");
    return .int(v.str.s().len);
}

fn not(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    return .from(!v.truthy());
}

fn keysOf(comptime sorted: bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            const a = Arr.make();
            switch (v) {
                .arr => |x| for (0..x.items.items.len) |i| a.push(.int(i)),
                .obj => |o| if (sorted) {
                    const keys = o.sorted();
                    defer gpa.free(keys);
                    for (keys) |k| a.push((Value{ .str = k }).dup());
                } else for (o.entries.items) |e| if (e.key) |k| a.push((Value{ .str = k }).dup()),
                else => {
                    (Value{ .arr = a }).drop();
                    return typeError(v, "has no keys");
                },
            }
            return .{ .arr = a };
        }
    }.call;
}

fn has(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v == .obj and a[0] == .str) return .from(v.obj.getStr(a[0].str) != null);
    if (v == .arr) if (a[0].number()) |n| return .from(n >= 0 and n < @as(f64, @floatFromInt(v.arr.items.items.len)));
    return fail("Cannot check whether {s} has a {s} key", .{ v.typeName(), a[0].typeName() });
}

fn contains(a: Value, b: Value, depth: usize) Fail!bool {
    if (depth > 10000) return true;
    if (a == .obj and b == .obj) {
        for (b.obj.entries.items) |e| if (e.key) |k| {
            if (!try contains(a.obj.getStr(k) orelse return false, e.value, depth + 1)) return false;
        };
        return true;
    }
    if (a == .arr and b == .arr) {
        for (b.arr.items.items) |y| {
            for (a.arr.items.items) |x| {
                if (std.mem.eql(u8, x.typeName(), y.typeName()) and try contains(x, y, depth + 1)) break;
            } else return false;
        }
        return true;
    }
    if (a == .str and b == .str) return std.mem.indexOf(u8, a.str.s(), b.str.s()) != null;
    if (std.mem.eql(u8, a.typeName(), b.typeName())) return val.equal(a, b);
    return fail("{s} and {s} cannot have their containment checked", .{ typed(a), typed(b) });
}

fn containsF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    return .from(try contains(v, a[0], 0));
}

fn insideF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    return .from(try contains(a[0], v, 0));
}

fn addAll(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    var sum: Value = .null;
    switch (v) {
        .arr => |a| for (a.items.items) |x| {
            sum = try add(sum, x.dup());
        },
        .obj => |o| for (o.entries.items) |e| if (e.key != null) {
            sum = try add(sum, e.value.dup());
        },
        else => return fail("Cannot iterate over {s}", .{typed(v)}),
    }
    return sum;
}

fn anyAll(comptime want: bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            switch (v) {
                .arr => |a| for (a.items.items) |x| if (x.truthy() == want) return .from(want),
                .obj => |o| for (o.entries.items) |e| if (e.key != null and e.value.truthy() == want) return .from(want),
                else => return fail("Cannot iterate over {s}", .{typed(v)}),
            }
            return .from(!want);
        }
    }.call;
}

fn flatten(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    const n = if (a.len > 0) a[0].number() orelse return typeError(a[0], "cannot be a flatten depth") else 1e9;
    if (n < 0) return fail("flatten depth must not be negative", .{});
    if (v != .arr and v != .obj) return fail("Cannot iterate over {s}", .{typed(v)});
    const out = Arr.make();
    flattenInto(out, v, n, 0);
    return .{ .arr = out };
}

fn flattenInto(out: *Arr, v: Value, n: f64, depth: usize) void {
    const each = struct {
        fn f(o: *Arr, x: Value, k: f64, d: usize) void {
            if (x == .arr and k > 0 and d < 10000) flattenInto(o, x, k - 1, d + 1) else o.push(x.dup());
        }
    }.f;
    switch (v) {
        .arr => |a| for (a.items.items) |x| each(out, x, n, depth),
        .obj => |o| for (o.entries.items) |e| if (e.key != null) each(out, e.value, n, depth),
        else => {},
    }
}

/// Element numbers in the order of their keys; equal ones stay in order.
fn ranking(keys: []const Value) []u32 {
    const list = gpa.alloc(u32, keys.len) catch core.oom();
    for (list, 0..) |*x, i| x.* = @intCast(i);
    std.mem.sort(u32, list, keys, struct {
        fn less(k: []const Value, a: u32, b: u32) bool {
            return val.order(k[a], k[b]) == .lt;
        }
    }.less);
    return list;
}

fn wantArray(v: Value, comptime what: []const u8) Fail!void {
    if (v != .arr) return typeError(v, what);
}

fn sortBy(comptime how: enum { sort, group, unique }) Native {
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            defer v.drop();
            try wantArray(v, if (how == .group) "cannot be grouped, as it is not an array" else "cannot be sorted, as it is not an array");
            const items = v.arr.items.items;
            const keys = if (a.len > 0) a[0].arr.items.items else items;
            const list = ranking(keys);
            defer gpa.free(list);
            const out = Arr.make();
            for (list, 0..) |n, i| {
                const same = i > 0 and val.equal(keys[list[i - 1]], keys[n]);
                switch (how) {
                    .sort => out.push(items[n].dup()),
                    .unique => if (!same) out.push(items[n].dup()),
                    .group => {
                        if (!same) out.push(.{ .arr = Arr.make() });
                        out.items.items[out.items.items.len - 1].arr.push(items[n].dup());
                    },
                }
            }
            return .{ .arr = out };
        }
    }.call;
}

fn extreme(comptime largest: bool) Native {
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            defer v.drop();
            if (v != .arr) return fail("Cannot index {s} with number", .{v.typeName()});
            const items = v.arr.items.items;
            const keys = if (a.len > 0) a[0].arr.items.items else items;
            if (items.len == 0) return .null;
            var best: usize = 0;
            for (keys[1..], 1..) |k, i| {
                const o = val.order(k, keys[best]);
                // Of equal ones the last is the largest and the first the smallest.
                if (if (largest) o != .lt else o == .lt) best = i;
            }
            return items[best].dup();
        }
    }.call;
}

fn reverse(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    switch (v) {
        .null => return .{ .arr = Arr.make() },
        .arr => |a| {
            const out = a.slice(0, a.items.items.len);
            std.mem.reverse(Value, out.items.items);
            return .{ .arr = out };
        },
        .str => |s| {
            var b: List = .empty;
            var i = s.s().len;
            var end = i;
            while (i > 0) {
                i -= 1;
                if (s.s()[i] & 0xc0 == 0x80) continue;
                put(&b, s.s()[i..end]);
                end = i;
            }
            return .{ .str = Str.own(b) };
        },
        else => return typeError(v, "cannot be reversed, as it is not an array"),
    }
}

fn entriesOf(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    const out = Arr.make();
    const each = struct {
        fn f(o: *Arr, k: Value, x: Value) void {
            const e = Obj.make();
            e.set("key", k.dup());
            e.set("value", x.dup());
            o.push(.{ .obj = e });
        }
    }.f;
    switch (v) {
        .obj => |o| for (o.entries.items) |e| if (e.key) |k| each(out, .{ .str = k }, e.value),
        .arr => |a| for (a.items.items, 0..) |x, i| each(out, .int(i), x),
        else => {
            (Value{ .arr = out }).drop();
            return typeError(v, "has no keys");
        },
    }
    return .{ .arr = out };
}

fn fromEntries(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .arr and v != .obj) return fail("Cannot iterate over {s}", .{typed(v)});
    const out = Obj.make();
    errdefer (Value{ .obj = out }).drop();
    const n = if (v == .arr) v.arr.items.items.len else v.obj.entries.items.len;
    for (0..n) |i| {
        if (v == .obj and v.obj.entries.items[i].key == null) continue;
        const x = if (v == .arr) v.arr.items.items[i] else v.obj.entries.items[i].value;
        if (x != .obj and x != .null) return cannotIndex(x, .text("key"));
        const find = struct {
            fn f(o: Value, names: []const []const u8) ?Value {
                if (o != .obj) return null;
                for (names) |k| if (o.obj.get(k)) |y| if (y != .null) return y;
                return null;
            }
        }.f;
        var key = find(x, &.{ "key", "k", "name", "Name", "K", "Key" }) orelse return fail("Cannot use null (null) as object key", .{});
        if (key == .arr or key == .obj) return fail("Cannot use {s} as object key", .{typed(key)});
        key = toString(key.dup());
        const value = find(x, &.{ "value", "v", "Value", "V" }) orelse .null;
        out.put(key.str, value.dup());
    }
    return .{ .obj = out };
}

fn indices(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v == .null) return .null;
    const x = a[0];
    const out = Arr.make();
    if (v == .str and x == .str) {
        const s = v.str.s();
        const t = x.str.s();
        if (t.len == 0) return .{ .arr = out };
        var at: usize = 0;
        var n: usize = 0;
        var from: usize = 0;
        // Places are counted in characters, which are counted on from the last one.
        while (std.mem.indexOfPos(u8, s, from, t)) |i| {
            n += chars(s[at..i]);
            at = i;
            out.push(.int(n));
            from = i + 1;
        }
        return .{ .arr = out };
    }
    if (v == .arr) {
        const items = v.arr.items.items;
        if (x == .arr) {
            const t = x.arr.items.items;
            if (t.len == 0 or t.len > items.len) return .{ .arr = out };
            for (0..items.len - t.len + 1) |i| {
                for (t, items[i..][0..t.len]) |p, q| {
                    if (!val.equal(p, q)) break;
                } else out.push(.int(i));
            }
        } else for (items, 0..) |p, i| if (val.equal(p, x)) out.push(.int(i));
        return .{ .arr = out };
    }
    (Value{ .arr = out }).drop();
    return cannotIndex(v, x);
}

fn oneIndex(comptime last: bool) Native {
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            const all = try indices(v, a);
            defer all.drop();
            if (all != .arr or all.arr.items.items.len == 0) return .null;
            const list = all.arr.items.items;
            return list[if (last) list.len - 1 else 0].dup();
        }
    }.call;
}

fn joinF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v != .arr and v != .obj) return fail("Cannot iterate over {s}", .{typed(v)});
    var out: ?*Str = null;
    errdefer if (out) |o| o.drop();
    const n = if (v == .arr) v.arr.items.items.len else v.obj.entries.items.len;
    for (0..n) |i| {
        if (v == .obj and v.obj.entries.items[i].key == null) continue;
        const x = if (v == .arr) v.arr.items.items[i] else v.obj.entries.items[i].value;
        if (out != null) {
            if (a[0] != .str and a[0] != .null) return fail("{s} and {s} cannot be added", .{ typed(.{ .str = out.? }), typed(a[0]) });
            if (a[0] == .str) out = out.?.append(a[0].str.s());
        } else out = Str.make("");
        switch (x) {
            .null => {},
            .str => |s| out = out.?.append(s.s()),
            .arr, .obj => return fail("{s} and {s} cannot be added", .{ typed(.{ .str = out.? }), typed(x) }),
            else => {
                var t = json.toText(x, .{});
                defer t.deinit(gpa);
                out = out.?.append(t.items);
            },
        }
        if (out.?.s().len > max_string) return fail("String too long", .{});
    }
    return .{ .str = out orelse Str.make("") };
}

fn split(s: []const u8, by: []const u8) Value {
    const out = Arr.make();
    if (s.len == 0) return .{ .arr = out };
    if (by.len == 0) {
        var i: usize = 0;
        while (i < s.len) {
            const n = if (core.text.decode(s[i..])) |c| c.len else 1;
            out.push(.text(s[i..][0..n]));
            i += n;
        }
        return .{ .arr = out };
    }
    var it = std.mem.splitSequence(u8, s, by);
    while (it.next()) |x| out.push(.text(x));
    return .{ .arr = out };
}

fn splitF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str or a[0] != .str) return fail("split input and separator must be strings", .{});
    return split(v.str.s(), a[0].str.s());
}

fn caseOf(comptime up: bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            if (v != .str) return fail("explode input must be a string", .{});
            const x = Value.text(v.str.s());
            for (x.str.b.items) |*c| c.* = if (up) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
            return x;
        }
    }.call;
}

fn affix(comptime at_end: bool, comptime cut: bool) Native {
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            const x = a[0];
            if (v != .str or x != .str) {
                if (cut) return v;
                v.drop();
                return fail("{s}() requires string inputs", .{if (at_end) "endswith" else "startswith"});
            }
            const s = v.str.s();
            const hit = if (at_end) std.mem.endsWith(u8, s, x.str.s()) else std.mem.startsWith(u8, s, x.str.s());
            if (cut and !hit) return v;
            defer v.drop();
            if (!cut) return .from(hit);
            const n = x.str.s().len;
            return .text(if (at_end) s[0 .. s.len - n] else s[n..]);
        }
    }.call;
}

/// Bytes of the white space at `i`, if that is what is there.
fn blank(s: []const u8, i: usize) ?usize {
    const c = core.text.decode(s[i..]) orelse return null;
    return switch (c.cp) {
        9...13, ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => c.len,
        else => null,
    };
}

fn toBoolean(v: Value, _: []const Value) Fail!Value {
    if (v == .true or v == .false) return v;
    defer v.drop();
    if (v == .str) {
        if (std.mem.eql(u8, v.str.s(), "true")) return .true;
        if (std.mem.eql(u8, v.str.s(), "false")) return .false;
    }
    return typeError(v, "cannot be parsed as a boolean");
}

fn trimF(comptime left: bool, comptime right: bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            if (v != .str) return fail("trim input must be a string", .{});
            var s: []const u8 = v.str.s();
            if (left) while (s.len > 0) {
                s = s[blank(s, 0) orelse break ..];
            };
            if (right) while (s.len > 0) {
                var i = s.len - 1;
                while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
                if (blank(s, i) == null) break;
                s = s[0..i];
            };
            return .text(s);
        }
    }.call;
}

fn explode(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str) return typeError(v, "cannot be exploded");
    const out = Arr.make();
    var i: usize = 0;
    while (i < v.str.s().len) {
        const c = core.text.decode(v.str.s()[i..]) orelse core.text.Char{ .cp = 0xfffd, .len = 1 };
        out.push(.int(c.cp));
        i += c.len;
    }
    return .{ .arr = out };
}

fn implode(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .arr) return fail("implode input must be an array", .{});
    var b: List = .empty;
    errdefer b.deinit(gpa);
    for (v.arr.items.items) |x| {
        if (x == .num and std.math.isNan(x.num)) return typeError(x, "can't be imploded, unicode codepoint needs to be numeric");
        const n = x.number() orelse return typeError(x, "can't be imploded, unicode codepoint needs to be numeric");
        json.addChar(&b, if (n >= 0 and n <= 0x10ffff) @trunc(n) else 0xfffd);
    }
    return .{ .str = Str.own(b) };
}

fn toNumber(v: Value, _: []const Value) Fail!Value {
    if (v.number() != null) return v;
    defer v.drop();
    if (v != .str) return typeError(v, "cannot be parsed as a number");
    if (val.parseNumber(v.str.s())) |x| return x;
    const x = try fromText(v.str.s());
    if (x.number() != null) return x;
    x.drop();
    return typeError(v, "cannot be parsed as a number");
}

fn fromText(s: []const u8) Fail!Value {
    var why: []const u8 = "";
    return json.parse(s, &why) catch fail("{s} (while parsing '{s}')", .{ why, s });
}

fn fromJson(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str) return typeError(v, "only strings can be parsed");
    return fromText(v.str.s());
}

fn formatF(v: Value, a: []const Value) Fail!Value {
    if (a[0] == .str) if (format(a[0].str.s())) |f| return encode(f, v);
    v.drop();
    if (a[0] != .str) return typeError(a[0], "is not a valid format");
    return fail("{s} is not a valid format", .{a[0].str.s()});
}

fn formatter(comptime f: Format) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            return encode(f, v);
        }
    }.call;
}

fn typeF(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    return .text(v.typeName());
}

fn numberTest(comptime f: fn (f64) bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            return .from(f(v.number() orelse return typeError(v, "number required")));
        }
    }.call;
}

const tests = struct {
    fn inf(x: f64) bool {
        return std.math.isInf(x);
    }
    fn nan(x: f64) bool {
        return std.math.isNan(x);
    }
    fn normal(x: f64) bool {
        return std.math.isNormal(x);
    }
};

fn constantOf(comptime x: f64) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            v.drop();
            return .{ .num = x };
        }
    }.call;
}

fn setPathF(v: Value, a: []const Value) Fail!Value {
    if (a[0] != .arr) {
        v.drop();
        return fail("Path must be specified as an array", .{});
    }
    return setPath(v, a[0].arr.items.items, a[1].dup());
}

fn deletePathsF(v: Value, a: []const Value) Fail!Value {
    if (a[0] != .arr) {
        v.drop();
        return fail("Paths must be specified as an array", .{});
    }
    return deletePaths(v, a[0].arr.items.items);
}

fn absF(v: Value, _: []const Value) Fail!Value {
    const n = v.number() orelse return v;
    if (!(n < 0)) return v;
    v.drop();
    return .{ .num = -n };
}

fn toArray(v: Value, _: []const Value) Fail!Value {
    if (v == .arr) return v;
    const a = Arr.make();
    a.push(v);
    return .{ .arr = a };
}

fn transpose(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .arr) return fail("Cannot iterate over {s}", .{typed(v)});
    const rows = v.arr.items.items;
    var n: usize = 0;
    for (rows) |r| {
        if (r != .arr) return cannotIndex(r, .int(0));
        n = @max(n, r.arr.items.items.len);
    }
    const out = Arr.make();
    for (0..n) |i| {
        const c = Arr.make();
        for (rows) |r| c.push(if (i < r.arr.items.items.len) r.arr.items.items[i].dup() else .null);
        out.push(.{ .arr = c });
    }
    return .{ .arr = out };
}

fn bsearch(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v != .arr) return typeError(v, "cannot be searched from");
    const items = v.arr.items.items;
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (val.order(items[mid], a[0])) {
            .eq => return .int(mid),
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return .{ .num = -1 - @as(f64, @floatFromInt(lo)) };
}

fn frexp(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    const n = v.number() orelse return typeError(v, "number required");
    const r = std.math.frexp(n);
    const a = Arr.make();
    a.push(.{ .num = if (std.math.isFinite(n)) r.significand else n });
    a.push(.int(if (std.math.isFinite(n)) r.exponent else 0));
    return .{ .arr = a };
}

fn modf(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    const n = v.number() orelse return typeError(v, "number required");
    const a = Arr.make();
    a.push(.{ .num = if (std.math.isInf(n)) std.math.copysign(@as(f64, 0), n) else n - @trunc(n) });
    a.push(.{ .num = @trunc(n) });
    return .{ .arr = a };
}

fn lgammaR(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    const n = v.number() orelse return typeError(v, "number required");
    const a = Arr.make();
    a.push(.{ .num = m.lgamma(n) });
    a.push(.int(@as(i32, if (n < 0 and @rem(@floor(n), 2) != 0) -1 else 1)));
    return .{ .arr = a };
}

fn fma(v: Value, a: []const Value) Fail!Value {
    v.drop();
    const n = struct {
        fn f(x: Value) Fail!f64 {
            return x.number() orelse typeError(x, "number required");
        }
    }.f;
    return .{ .num = @mulAdd(f64, try n(a[0]), try n(a[1]), try n(a[2])) };
}

// ── The world outside ───────────────────────────────────────────────────────

var environ: ?Value = null;

pub fn environment() Value {
    if (environ == null) {
        const o = Obj.make();
        for (core.environ) |e| {
            const s = std.mem.span(e.?);
            const i = std.mem.indexOfScalar(u8, s, '=') orelse continue;
            var k: List = .empty;
            put(&k, s[0..i]);
            json.repair(&k);
            var x: List = .empty;
            put(&x, s[i + 1 ..]);
            json.repair(&x);
            o.put(Str.own(k), .{ .str = Str.own(x) });
        }
        environ = .{ .obj = o };
    }
    return environ.?.dup();
}

fn env(v: Value, _: []const Value) Fail!Value {
    v.drop();
    return environment();
}

fn say(b: *List) void {
    defer b.deinit(gpa);
    core.out.flush();
    core.errOut().write(b.items);
    core.errOut().flush();
}

fn debug(v: Value, _: []const Value) Fail!Value {
    var b: List = .empty;
    put(&b, "[\"DEBUG:\",");
    var t = json.toText(v, .{});
    defer t.deinit(gpa);
    put(&b, t.items);
    put(&b, "]\n");
    say(&b);
    return v;
}

fn stderrF(v: Value, _: []const Value) Fail!Value {
    var t = json.toText(v, .{});
    say(&t);
    return v;
}

fn haltF(v: Value, _: []const Value) Fail!Value {
    v.drop();
    halt = 0;
    return raise(.null);
}

fn haltError(v: Value, a: []const Value) Fail!Value {
    const n = if (a.len > 0) a[0].number() orelse {
        v.drop();
        return fail("halt_error/1: number required", .{});
    } else 5;
    if (v == .str) {
        var b: List = .empty;
        put(&b, v.str.s());
        say(&b);
    } else if (v != .null) {
        var t = json.toText(v, .{});
        put(&t, "\n");
        say(&t);
    }
    v.drop();
    halt = @truncate(@as(u64, @bitCast(whole(n))));
    return raise(.null);
}

fn inputName(v: Value, _: []const Value) Fail!Value {
    v.drop();
    return input_name.dup();
}

fn inputLine(v: Value, _: []const Value) Fail!Value {
    v.drop();
    return .int(input_line());
}

fn moduleMeta(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str) return fail("modulemeta input module name must be a string", .{});
    return parse.describe(v.str.s()) orelse fail("module not found: {s}", .{v.str.s()});
}

fn searchList(v: Value, _: []const Value) Fail!Value {
    v.drop();
    const a = Arr.make();
    for (parse.libraries.items) |l| a.push(.text(l));
    return .{ .arr = a };
}

// ── Dates ───────────────────────────────────────────────────────────────────

const time = core.time;

fn now(v: Value, _: []const Value) Fail!Value {
    v.drop();
    const t = sys.now(.real);
    return .{ .num = @as(f64, @floatFromInt(t.sec)) + @as(f64, @floatFromInt(t.nsec)) / 1e9 };
}

/// Year, month from 0, day, hour, minute, second, day of the week, day of the year.
fn broken(comptime local: bool) Native {
    return &struct {
        fn call(v: Value, _: []const Value) Fail!Value {
            defer v.drop();
            const n = v.number() orelse return fail("{s}() requires a number", .{if (local) "localtime" else "gmtime"});
            if (!(@abs(n) < 1e14)) return fail("error converting number of seconds since epoch to datetime", .{});
            const t = zoneOf(local).tm(.{ .sec = @floor(n), .nsec = 0 });
            const a = Arr.make();
            for ([_]i64{ t.year, t.month - 1, t.day, t.hour, t.min }) |x| a.push(.int(x));
            // What the reference computes, digit for digit.
            a.push(.{ .num = @as(f64, @floatFromInt(t.sec)) + (n - @floor(n)) });
            a.push(.int(t.wday));
            a.push(.int(t.yday));
            return .{ .arr = a };
        }
    }.call;
}

fn zoneOf(local: bool) time.Zone {
    return if (local) .local() else .utc;
}

/// Seconds since 1970 of a broken-down time as if it were UTC.
fn seconds(v: Value, comptime who: []const u8) Fail!i64 {
    if (v != .arr) return fail(who ++ " requires array inputs", .{});
    const items = v.arr.items.items;
    if (items.len < 6) return fail(who ++ " requires parsed datetime inputs", .{});
    var n: [6]i64 = undefined;
    for (&n, items[0..6]) |*x, y| {
        const z = y.number() orelse return fail(who ++ " requires parsed datetime inputs", .{});
        x.* = std.math.clamp(whole(z), -1_000_000_000_000, 1_000_000_000_000);
    }
    const months = n[0] * 12 + n[1];
    const days = time.daysFromCivil(@divFloor(months, 12), @intCast(@mod(months, 12) + 1), 1) + n[2] - 1;
    return days *| 86400 +| n[3] *| 3600 +| n[4] *| 60 +| n[5];
}

fn mktime(v: Value, _: []const Value) Fail!Value {
    defer v.drop();
    return .int(try seconds(v, "mktime"));
}

fn stringTime(comptime local: bool) Native {
    const who = if (local) "strflocaltime/1" else "strftime/1";
    return &struct {
        fn call(v: Value, a: []const Value) Fail!Value {
            defer v.drop();
            if (v.number() == null and v != .arr) return fail(who ++ " requires parsed datetime inputs", .{});
            if (a[0] != .str) return fail(who ++ " requires a string format", .{});
            var t: time.Tm = undefined;
            if (v.number()) |n| {
                if (!(@abs(n) < 1e14)) return fail("error converting number of seconds since epoch to datetime", .{});
                t = zoneOf(local).tm(.{ .sec = @floor(n), .nsec = 0 });
            } else {
                const s = try seconds(v, who);
                const z = zoneOf(local);
                t = z.tm(.{ .sec = if (local) z.toUnix(s) orelse s else s, .nsec = 0 });
                // Fields are written as they are given, not brought into range.
                const items = v.arr.items.items;
                t.year = whole(items[0].number().?);
                t.month = @intCast(std.math.clamp(whole(items[1].number().?), 0, 11) + 1);
                t.day = @intCast(std.math.clamp(whole(items[2].number().?), 0, 31));
                if (items.len > 6) if (items[6].number()) |d| {
                    t.wday = @intCast(@mod(whole(d), 7));
                };
                if (items.len > 7) if (items[7].number()) |d| {
                    t.yday = @intCast(std.math.clamp(whole(d), 0, 365));
                };
            }
            var o: Sink = .{};
            time.strftime(&o, a[0].str.s(), t);
            return .{ .str = Str.own(o.b) };
        }
    }.call;
}

const Sink = struct {
    b: List = .empty,
    pub fn byte(o: *Sink, c: u8) void {
        o.b.append(gpa, c) catch core.oom();
    }
    pub fn write(o: *Sink, s: []const u8) void {
        put(&o.b, s);
    }
    pub fn splat(o: *Sink, c: u8, n: usize) void {
        o.b.appendNTimes(gpa, c, n) catch core.oom();
    }
    pub fn print(o: *Sink, comptime fmt: []const u8, args: anytype) void {
        o.b.print(gpa, fmt, args) catch core.oom();
    }
};

const Reading = struct {
    s: []const u8,
    i: usize = 0,
    year: i64 = 1900,
    month: i64 = 0,
    day: i64 = 0,
    hour: i64 = 0,
    min: i64 = 0,
    sec: i64 = 0,
    pm: ?bool = null,
    yday: ?i64 = null,
    unix: ?i64 = null,
    dated: bool = false,

    fn number(r: *Reading, most: usize, lo: i64, hi: i64) ?i64 {
        while (r.i < r.s.len and std.ascii.isWhitespace(r.s[r.i])) r.i += 1;
        var n: i64 = 0;
        const from = r.i;
        while (r.i < r.s.len and r.i - from < most and std.ascii.isDigit(r.s[r.i])) : (r.i += 1) n = n * 10 + r.s[r.i] - '0';
        return if (r.i == from or n < lo or n > hi) null else n;
    }

    /// One of the names, in full or by its first three letters.
    fn name(r: *Reading, names: []const []const u8) ?i64 {
        for (names, 0..) |x, k| for ([_][]const u8{ x, x[0..3] }) |y| if (std.ascii.startsWithIgnoreCase(r.s[r.i..], y)) {
            r.i += y.len;
            return @intCast(k);
        };
        return null;
    }

    fn read(r: *Reading, fmt: []const u8) bool {
        var k: usize = 0;
        while (k < fmt.len) : (k += 1) {
            const c = fmt[k];
            if (std.ascii.isWhitespace(c)) {
                while (r.i < r.s.len and std.ascii.isWhitespace(r.s[r.i])) r.i += 1;
                continue;
            }
            if (c != '%' or k + 1 == fmt.len) {
                if (r.i == r.s.len or r.s[r.i] != c) return false;
                r.i += 1;
                continue;
            }
            k += 1;
            while (k + 1 < fmt.len and std.mem.indexOfScalar(u8, "-_0^#EO", fmt[k]) != null) k += 1;
            switch (fmt[k]) {
                '%' => if (!r.read("%")) return false,
                'n', 't' => while (r.i < r.s.len and std.ascii.isWhitespace(r.s[r.i])) {
                    r.i += 1;
                },
                'Y' => r.year = r.number(4, 0, 9999) orelse return false,
                'y' => {
                    const y = r.number(2, 0, 99) orelse return false;
                    r.year = if (y < 69) 2000 + y else 1900 + y;
                },
                'C' => r.year = 100 * (r.number(2, 0, 99) orelse return false) + @mod(r.year, 100),
                'm' => r.month = (r.number(2, 1, 12) orelse return false) - 1,
                'd', 'e' => r.day = r.number(2, 1, 31) orelse return false,
                'H', 'k' => r.hour = r.number(2, 0, 23) orelse return false,
                'I', 'l' => r.hour = @mod(r.number(2, 1, 12) orelse return false, 12),
                'M' => r.min = r.number(2, 0, 59) orelse return false,
                'S' => r.sec = r.number(2, 0, 61) orelse return false,
                'j' => r.yday = (r.number(3, 1, 366) orelse return false) - 1,
                'u' => _ = r.number(1, 1, 7) orelse return false,
                'w' => _ = r.number(1, 0, 6) orelse return false,
                'U', 'W', 'V' => _ = r.number(2, 0, 53) orelse return false,
                's' => r.unix = r.number(18, 0, std.math.maxInt(i64)) orelse return false,
                'p', 'P' => {
                    const t = r.s[r.i..];
                    if (t.len < 2 or std.ascii.toLower(t[1]) != 'm' or (std.ascii.toLower(t[0]) != 'a' and std.ascii.toLower(t[0]) != 'p')) return false;
                    r.pm = std.ascii.toLower(t[0]) == 'p';
                    r.i += 2;
                },
                'a', 'A' => _ = r.name(&.{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }) orelse return false,
                'b', 'B', 'h' => r.month = r.name(&.{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" }) orelse return false,
                'T' => if (!r.read("%H:%M:%S")) return false,
                'R' => if (!r.read("%H:%M")) return false,
                'r' => if (!r.read("%I:%M:%S %p")) return false,
                'D', 'x' => if (!r.read("%m/%d/%y")) return false,
                'F' => if (!r.read("%Y-%m-%d")) return false,
                'X' => if (!r.read("%H:%M:%S")) return false,
                'c' => if (!r.read("%a %b %e %H:%M:%S %Y")) return false,
                'z' => {
                    const t = r.s[r.i..];
                    if (t.len > 0 and t[0] == 'Z') {
                        r.i += 1;
                        continue;
                    }
                    if (t.len == 0 or (t[0] != '+' and t[0] != '-')) return false;
                    r.i += 1;
                    _ = r.number(2, 0, 24) orelse return false;
                    if (r.i < r.s.len and r.s[r.i] == ':') r.i += 1;
                    if (r.i < r.s.len and std.ascii.isDigit(r.s[r.i])) _ = r.number(2, 0, 59) orelse return false;
                },
                'Z' => {
                    const from = r.i;
                    while (r.i < r.s.len and std.ascii.isAlphabetic(r.s[r.i])) r.i += 1;
                    if (r.i == from) return false;
                },
                else => return false,
            }
        }
        return true;
    }
};

fn strptime(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    if (v != .str) return typeError(v, "cannot be parsed as a date, as it is not a string");
    if (a[0] != .str) return fail("strptime/1 requires a string format", .{});
    var r: Reading = .{ .s = v.str.s() };
    if (!r.read(a[0].str.s()) or r.i < r.s.len)
        return fail("date \"{s}\" does not match format \"{s}\"", .{ v.str.s(), a[0].str.s() });
    if (r.pm) |pm| if (pm) {
        r.hour += 12;
    };
    if (r.unix) |u| return broken(false)(.int(u), &.{});
    if (r.yday) |y| if (r.month == 0 and r.day == 0) {
        const d = time.civilFromDays(time.daysFromCivil(r.year, 1, 1) + y);
        r.month = d.month - 1;
        r.day = d.day;
    };
    const days = time.daysFromCivil(r.year, @intCast(r.month + 1), 1) + r.day - 1;
    const out = Arr.make();
    for ([_]i64{ r.year, r.month, r.day, r.hour, r.min, r.sec, @mod(days + 4, 7), days - time.daysFromCivil(r.year, 1, 1) }) |x| out.push(.int(x));
    return .{ .arr = out };
}

// ── Regular expressions ─────────────────────────────────────────────────────

/// Compiled patterns by flags and text; programs use few, but often.
var patterns: std.StringHashMapUnmanaged(*rx.Regex) = .empty;

const Search = struct {
    text: []const u8,
    r: *rx.Regex,
    all: bool = false,
    no_empty: bool = false,
    from: usize = 0,
    done: bool = false,
    caps: []usize = &.{},

    fn init(v: Value, re: Value, flags: Value) Fail!Search {
        if (v != .str) return typeError(v, "cannot be matched, as it is not a string");
        if (re != .str) return typeError(re, "cannot be matched, as it is not a string");
        if (flags != .null and flags != .str) return typeError(flags, "is not a string");
        var s: Search = .{ .text = v.str.s(), .r = undefined };
        var f: rx.Flags = .{};
        const letters = if (flags == .str) flags.str.s() else "";
        for (letters) |c| switch (c) {
            'g' => s.all = true,
            'i' => f.icase = true,
            'x' => f.extended = true,
            's' => f.single = true,
            'n' => s.no_empty = true,
            'p' => f.dot_all = true,
            'l' => {},
            else => return fail("{s} is not a valid modifier string", .{letters}),
        };
        const key = std.fmt.allocPrint(gpa, "{d}{d}{d}{d}{s}", .{ @intFromBool(f.icase), @intFromBool(f.extended), @intFromBool(f.dot_all), @intFromBool(f.single), re.str.s() }) catch core.oom();
        const e = patterns.getOrPut(gpa, key) catch core.oom();
        if (e.found_existing) gpa.free(key) else {
            e.value_ptr.* = rx.Regex.compile(re.str.s(), f) catch {
                patterns.removeByPtr(e.key_ptr);
                gpa.free(key);
                return fail("Regex failure: {s}", .{rx.Regex.why});
            };
        }
        s.r = e.value_ptr.*;
        return s;
    }

    /// The next match, whose places are in `caps`.
    fn next(s: *Search) Fail!bool {
        while (!s.done) {
            gpa.free(s.caps);
            s.caps = &.{};
            if (s.from > s.text.len) break;
            if (!(s.r.search(s.text, s.from, &s.caps) catch return fail("Regex failure: match-stack limit over", .{}))) break;
            const empty = s.caps[0] == s.caps[1];
            s.from = s.caps[1];
            if (empty) s.from += if (s.from < s.text.len) (if (core.text.decode(s.text[s.from..])) |c| c.len else 1) else 1;
            if (empty and s.no_empty) continue;
            if (!s.all) s.done = true;
            return true;
        }
        s.done = true;
        return false;
    }

    fn deinit(s: *Search) void {
        gpa.free(s.caps);
        s.caps = &.{};
    }
};

fn testF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    var s = try Search.init(v, a[0], a[1]);
    defer s.deinit();
    s.all = false;
    return .from(try s.next());
}

fn matchF(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    var s = try Search.init(v, a[0], a[1]);
    defer s.deinit();
    const out = Arr.make();
    errdefer (Value{ .arr = out }).drop();
    // Characters before a byte, counted on from the last match.
    var at: usize = 0;
    var n: usize = 0;
    while (try s.next()) {
        n += chars(s.text[at..s.caps[0]]);
        at = s.caps[0];
        const o = Obj.make();
        o.set("offset", .int(n));
        o.set("length", .int(chars(s.text[s.caps[0]..s.caps[1]])));
        o.set("string", .text(s.text[s.caps[0]..s.caps[1]]));
        const list = Arr.make();
        for (s.r.names.items, 1..) |name, g| {
            const c = Obj.make();
            const from = s.caps[2 * g];
            const to = s.caps[2 * g + 1];
            const none = from == rx.none or to == rx.none;
            if (none) {
                c.set("offset", .int(-1));
                c.set("string", .null);
                c.set("length", .int(0));
            } else {
                const off: i64 = if (from >= at) @intCast(n + chars(s.text[at..from])) else @intCast(chars(s.text[0..from]));
                c.set("offset", .int(off));
                c.set("length", .int(chars(s.text[from..to])));
                c.set("string", .text(s.text[from..to]));
            }
            c.set("name", if (name) |x| .text(x) else .null);
            list.push(.{ .obj = c });
        }
        o.set("captures", .{ .arr = list });
        out.push(.{ .obj = o });
    }
    return .{ .arr = out };
}

/// The text around the matches, and between each two pieces the named captures.
fn pieces(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    var s = try Search.init(v, a[0], a[1]);
    defer s.deinit();
    const out = Arr.make();
    errdefer (Value{ .arr = out }).drop();
    var at: usize = 0;
    while (try s.next()) {
        out.push(.text(s.text[at..s.caps[0]]));
        const o = Obj.make();
        for (s.r.names.items, 1..) |name, g| if (name) |x| {
            const none = s.caps[2 * g] == rx.none or s.caps[2 * g + 1] == rx.none;
            // Of several groups with one name, one that matched counts.
            if (none and o.get(x) != null) continue;
            o.set(x, if (none) .null else .text(s.text[s.caps[2 * g]..s.caps[2 * g + 1]]));
        };
        out.push(.{ .obj = o });
        at = s.caps[1];
    }
    out.push(.text(s.text[at..]));
    return .{ .arr = out };
}

fn splitRegex(v: Value, a: []const Value) Fail!Value {
    defer v.drop();
    var s = try Search.init(v, a[0], a[1]);
    defer s.deinit();
    s.all = true;
    const out = Arr.make();
    errdefer (Value{ .arr = out }).drop();
    var at: usize = 0;
    while (try s.next()) {
        out.push(.text(s.text[at..s.caps[0]]));
        at = s.caps[1];
    }
    out.push(.text(s.text[at..]));
    return .{ .arr = out };
}

fn builtins(v: Value, _: []const Value) Fail!Value {
    v.drop();
    const out = Arr.make();
    for (natives.keys()) |k| if (k[0] != '_') out.push(.text(k));
    for (definitions.keys()) |k| out.push(.text(k));
    for ([_][]const u8{ "empty/0", "error/0", "error/1", "path/1", "getpath/1", "input/0", "inputs/0", "range/1", "range/2", "range/3" }) |k| out.push(.text(k));
    return .{ .arr = out };
}

// ── The tables ──────────────────────────────────────────────────────────────

pub const natives: std.StaticStringMap(Native) = .initComptime(.{
    .{ "length/0", &length },
    .{ "utf8bytelength/0", &byteLength },
    .{ "not/0", &not },
    .{ "keys/0", keysOf(true) },
    .{ "keys_unsorted/0", keysOf(false) },
    .{ "has/1", &has },
    .{ "contains/1", &containsF },
    .{ "inside/1", &insideF },
    .{ "add/0", &addAll },
    .{ "any/0", anyAll(true) },
    .{ "all/0", anyAll(false) },
    .{ "flatten/0", &flatten },
    .{ "flatten/1", &flatten },
    .{ "sort/0", sortBy(.sort) },
    .{ "_sort_by/1", sortBy(.sort) },
    .{ "unique/0", sortBy(.unique) },
    .{ "_unique_by/1", sortBy(.unique) },
    .{ "_group_by/1", sortBy(.group) },
    .{ "min/0", extreme(false) },
    .{ "max/0", extreme(true) },
    .{ "_min_by/1", extreme(false) },
    .{ "_max_by/1", extreme(true) },
    .{ "reverse/0", &reverse },
    .{ "to_entries/0", &entriesOf },
    .{ "from_entries/0", &fromEntries },
    .{ "indices/1", &indices },
    .{ "index/1", oneIndex(false) },
    .{ "rindex/1", oneIndex(true) },
    .{ "join/1", &joinF },
    .{ "split/1", &splitF },
    .{ "split/2", &splitRegex },
    .{ "ascii_downcase/0", caseOf(false) },
    .{ "ascii_upcase/0", caseOf(true) },
    .{ "startswith/1", affix(false, false) },
    .{ "endswith/1", affix(true, false) },
    .{ "ltrimstr/1", affix(false, true) },
    .{ "rtrimstr/1", affix(true, true) },
    .{ "trim/0", trimF(true, true) },
    .{ "ltrim/0", trimF(true, false) },
    .{ "rtrim/0", trimF(false, true) },
    .{ "explode/0", &explode },
    .{ "implode/0", &implode },
    .{ "tonumber/0", &toNumber },
    .{ "toboolean/0", &toBoolean },
    .{ "tostring/0", formatter(.text) },
    .{ "tojson/0", formatter(.json) },
    .{ "fromjson/0", &fromJson },
    .{ "format/1", &formatF },
    .{ "type/0", &typeF },
    .{ "infinite/0", constantOf(std.math.inf(f64)) },
    .{ "nan/0", constantOf(std.math.nan(f64)) },
    .{ "isinfinite/0", numberTest(tests.inf) },
    .{ "isnan/0", numberTest(tests.nan) },
    .{ "isnormal/0", numberTest(tests.normal) },
    .{ "setpath/2", &setPathF },
    .{ "delpaths/1", &deletePathsF },
    .{ "abs/0", &absF },
    .{ "toarray/0", &toArray },
    .{ "transpose/0", &transpose },
    .{ "bsearch/1", &bsearch },
    .{ "frexp/0", &frexp },
    .{ "modf/0", &modf },
    .{ "lgamma_r/0", &lgammaR },
    .{ "fma/3", &fma },
    .{ "env/0", &env },
    .{ "debug/0", &debug },
    .{ "stderr/0", &stderrF },
    .{ "halt/0", &haltF },
    .{ "halt_error/0", &haltError },
    .{ "halt_error/1", &haltError },
    .{ "input_filename/0", &inputName },
    .{ "input_line_number/0", &inputLine },
    .{ "get_search_list/0", &searchList },
    .{ "modulemeta/0", &moduleMeta },
    .{ "now/0", &now },
    .{ "gmtime/0", broken(false) },
    .{ "localtime/0", broken(true) },
    .{ "mktime/0", &mktime },
    .{ "strftime/1", stringTime(false) },
    .{ "strflocaltime/1", stringTime(true) },
    .{ "strptime/1", &strptime },
    .{ "_test/2", &testF },
    .{ "_match/2", &matchF },
    .{ "_pieces/2", &pieces },
    .{ "builtins/0", &builtins },
    .{ "floor/0", math(m.floor) },
    .{ "ceil/0", math(m.ceil) },
    .{ "trunc/0", math(m.trunc) },
    .{ "round/0", math(m.round) },
    .{ "rint/0", math(m.even) },
    .{ "nearbyint/0", math(m.even) },
    .{ "fabs/0", math(m.fabs) },
    .{ "sqrt/0", math(m.sqrt) },
    .{ "cbrt/0", math(m.wrap(std.math.cbrt)) },
    .{ "exp/0", math(m.exp) },
    .{ "exp2/0", math(m.exp2) },
    .{ "exp10/0", math(m.exp10) },
    .{ "pow10/0", math(m.exp10) },
    .{ "expm1/0", math(m.wrap(std.math.expm1)) },
    .{ "log/0", math(m.log) },
    .{ "log2/0", math(m.log2) },
    .{ "log10/0", math(m.log10) },
    .{ "log1p/0", math(m.wrap(std.math.log1p)) },
    .{ "logb/0", math(m.logb) },
    .{ "significand/0", math(m.significand) },
    .{ "gamma/0", math(m.lgamma) },
    .{ "lgamma/0", math(m.lgamma) },
    .{ "tgamma/0", math(m.tgamma) },
    .{ "sin/0", math(m.sin) },
    .{ "cos/0", math(m.cos) },
    .{ "tan/0", math(m.tan) },
    .{ "asin/0", math(m.wrap(std.math.asin)) },
    .{ "acos/0", math(m.wrap(std.math.acos)) },
    .{ "atan/0", math(m.wrap(std.math.atan)) },
    .{ "sinh/0", math(m.wrap(std.math.sinh)) },
    .{ "cosh/0", math(m.wrap(std.math.cosh)) },
    .{ "tanh/0", math(m.wrap(std.math.tanh)) },
    .{ "asinh/0", math(m.wrap(std.math.asinh)) },
    .{ "acosh/0", math(m.wrap(std.math.acosh)) },
    .{ "atanh/0", math(m.wrap(std.math.atanh)) },
    .{ "pow/2", math2(m.pow) },
    .{ "atan2/2", math2(m.atan2) },
    .{ "fmod/2", math2(m.fmod) },
    .{ "hypot/2", math2(m.hypot) },
    .{ "copysign/2", math2(m.copysign) },
    .{ "fmin/2", math2(m.fmin) },
    .{ "fmax/2", math2(m.fmax) },
    .{ "fdim/2", math2(m.fdim) },
    .{ "ldexp/2", math2(m.ldexp) },
    .{ "scalb/2", math2(m.ldexp) },
    .{ "scalbln/2", math2(m.ldexp) },
    .{ "nextafter/2", math2(m.nextafter) },
    .{ "nexttoward/2", math2(m.nextafter) },
    .{ "drem/2", math2(m.remainder) },
    .{ "remainder/2", math2(m.remainder) },
});

/// Functions in terms of others. Each is read when it is first used.
pub const definitions: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "map/1", "def map(f): [.[] | f];" },
    .{ "map_values/1", "def map_values(f): .[] |= f;" },
    .{ "select/1", "def select(f): if f then . else empty end;" },
    .{ "recurse/0", "def recurse: def r: ., (.[]? | r); r;" },
    .{ "recurse/1", "def recurse(f): def r: ., (f | r); r;" },
    .{ "recurse/2", "def recurse(f; cond): def r: ., (f | select(cond) | r); r;" },
    .{ "values/0", "def values: select(. != null);" },
    .{ "nulls/0", "def nulls: select(. == null);" },
    .{ "booleans/0", "def booleans: select(type == \"boolean\");" },
    .{ "numbers/0", "def numbers: select(type == \"number\");" },
    .{ "strings/0", "def strings: select(type == \"string\");" },
    .{ "arrays/0", "def arrays: select(type == \"array\");" },
    .{ "objects/0", "def objects: select(type == \"object\");" },
    .{ "iterables/0", "def iterables: select(type == \"array\" or type == \"object\");" },
    .{ "scalars/0", "def scalars: select(type != \"array\" and type != \"object\");" },
    .{ "finites/0", "def finites: select(isinfinite or isnan | not);" },
    .{ "normals/0", "def normals: select(isnormal);" },
    .{ "sort_by/1", "def sort_by(f): _sort_by(map([f]));" },
    .{ "group_by/1", "def group_by(f): _group_by(map([f]));" },
    .{ "unique_by/1", "def unique_by(f): _unique_by(map([f]));" },
    .{ "min_by/1", "def min_by(f): _min_by(map([f]));" },
    .{ "max_by/1", "def max_by(f): _max_by(map([f]));" },
    .{ "add/1", "def add(f): reduce f as $x (null; . + $x);" },
    .{ "any/1", "def any(f): any(.[]; f);" },
    .{ "all/1", "def all(f): all(.[]; f);" },
    .{ "any/2", "def any(g; f): label $out | (g | if f then true, break $out else empty end), false;" },
    .{ "all/2", "def all(g; f): label $out | (g | if f then empty else false, break $out end), true;" },
    .{ "isempty/1", "def isempty(g): label $out | (g | false, break $out), true;" },
    .{ "in/1", "def in(x): . as $k | x | has($k);" },
    .{ "with_entries/1", "def with_entries(f): to_entries | map(f) | from_entries;" },
    .{ "del/1", "def del(f): delpaths([path(f)]);" },
    .{ "paths/0", "def paths: path(..) | select(length > 0);" },
    .{ "paths/1", "def paths(f): path(.. | select(f)) | select(length > 0);" },
    .{ "leaf_paths/0", "def leaf_paths: paths(scalars);" },
    .{ "pick/1", "def pick(f): . as $top | reduce path(f) as $p (null; setpath($p; $top | getpath($p)));" },
    .{ "first/0", "def first: .[0];" },
    .{ "last/0", "def last: .[-1];" },
    .{ "nth/1", "def nth($n): .[$n];" },
    .{ "first/1", "def first(f): label $out | f | ., break $out;" },
    .{ "last/1", "def last(f): reduce f as $x (null; $x);" },
    .{ "nth/2", "def nth($n; f): if $n < 0 then error(\"nth doesn't support negative indices\") else label $out | foreach f as $x ($n + 1; . - 1; if . <= 0 then $x, break $out else empty end) end;" },
    .{ "limit/2", "def limit($n; f): if $n > 0 then label $out | foreach f as $x ($n; . - 1; $x, if . <= 0 then break $out else empty end) elif $n == 0 then empty else f end;" },
    .{ "skip/2", "def skip($n; f): if $n > 0 then foreach f as $x ($n; . - 1; if . < 0 then $x else empty end) elif $n == 0 then f else error(\"skip doesn't support negative count\") end;" },
    .{ "until/2", "def until(cond; f): def r: if cond then . else f | r end; r;" },
    .{ "while/2", "def while(cond; f): def r: if cond then ., (f | r) else empty end; r;" },
    .{ "repeat/1", "def repeat(f): def r: f, r; r;" },
    .{ "tostream/0", "def tostream: path(def r: (.[]? | r), .; r) as $p | getpath($p) | reduce path(.[]?) as $q ([$p, .]; [$p + $q]);" },
    .{ "fromstream/1", "def fromstream(f): {x: null, e: false} as $init | foreach f as $i ($init; if .e then $init else . end | if $i | length == 2 then setpath([\"e\"]; $i[0] | length == 0) | setpath([\"x\"] + $i[0]; $i[1]) else setpath([\"e\"]; $i[0] | length == 1) end; if .e then .x else empty end);" },
    .{ "truncate_stream/1", "def truncate_stream(stream): . as $n | null | stream | . as $input | if (.[0] | length) > $n then setpath([0]; .[0][$n:]) else empty end;" },
    .{ "walk/1", "def walk(f): def w: if type == \"object\" then map_values(w) elif type == \"array\" then map(w) else . end | f; w;" },
    .{ "combinations/0", "def combinations: if length == 0 then [] else .[0][] as $x | (.[1:] | combinations) as $w | [$x] + $w end;" },
    .{ "combinations/1", "def combinations(n): . as $dot | [range(n)] | map($dot) | combinations;" },
    .{ "ascii/0", "def ascii: [.] | implode;" },
    .{ "todate/0", "def todate: strftime(\"%Y-%m-%dT%H:%M:%SZ\");" },
    .{ "fromdate/0", "def fromdate: fromdateiso8601;" },
    .{ "date/0", "def date: todate;" },
    .{ "todateiso8601/0", "def todateiso8601: strftime(\"%Y-%m-%dT%H:%M:%SZ\");" },
    .{ "fromdateiso8601/0", "def fromdateiso8601: strptime(\"%Y-%m-%dT%H:%M:%SZ\") | mktime;" },
    .{ "dateadd/2", "def dateadd(u; n): . + n;" },
    .{ "datesub/2", "def datesub(u; n): . - n;" },
    .{ "debug/1", "def debug(msg): (msg | debug | empty), .;" },
    .{ "scan/1", "def scan($re): scan($re; null);" },
    .{ "scan/2", "def scan($re; $flags): match($re; \"g\" + $flags) | if (.captures | length) > 0 then [.captures[].string] else .string end;" },
    .{ "match/2", "def match($re; $flags): _match($re; $flags) | .[];" },
    .{ "match/1", "def match($v): if $v | type == \"array\" then match($v[0]; $v[1]) else match($v; null) end;" },
    .{ "test/2", "def test($re; $flags): _test($re; $flags);" },
    .{ "test/1", "def test($v): if $v | type == \"array\" then _test($v[0]; $v[1]) elif $v | type == \"string\" then _test($v; null) else error($v | type + \" not a string or array\") end;" },
    .{ "capture/2", "def capture($re; $flags): match($re; $flags) | [.captures[] | select(.name != null) | {key: .name, value: .string}] | from_entries;" },
    .{ "capture/1", "def capture($v): if $v | type == \"array\" then capture($v[0]; $v[1]) else capture($v; null) end;" },
    .{ "splits/1", "def splits($re): split($re; null) | .[];" },
    .{ "splits/2", "def splits($re; $flags): split($re; $flags) | .[];" },
    .{ "sub/2", "def sub($re; str): sub($re; str; \"\");" },
    .{ "sub/3", "def sub($re; str; $flags): . as $in | _pieces($re; $flags) as $p | if ($p | length) == 1 then $in else" ++
        " [range(1; $p | length; 2) as $i | [$p[$i] | str]] as $s | ($s | map(length) | max) as $n | if $n == 0 then $in else range($n) as $k |" ++
        " reduce range($s | length) as $i ($p[0]; . + $s[$i][$k] + $p[2 * $i + 2]) end end;" },
    .{ "gsub/2", "def gsub($re; str): sub($re; str; \"g\");" },
    .{ "gsub/3", "def gsub($re; str; $flags): sub($re; str; $flags + \"g\");" },
    .{ "trimstr/1", "def trimstr($x): ltrimstr($x) | rtrimstr($x);" },
    .{ "INDEX/2", "def INDEX(stream; f): reduce stream as $row ({}; .[$row | f | tostring] |= $row);" },
    .{ "INDEX/1", "def INDEX(f): INDEX(.[]; f);" },
    .{ "IN/1", "def IN(s): any(s == .; .);" },
    .{ "IN/2", "def IN(src; s): any(src == s; .);" },
    .{ "JOIN/2", "def JOIN($idx; f): [.[] | [., $idx[f]]];" },
    .{ "JOIN/3", "def JOIN($idx; stream; f): stream | [., $idx[f]];" },
    .{ "JOIN/4", "def JOIN($idx; stream; f; join): stream | [., $idx[f]] | join;" },
    .{ "have_literal_numbers/0", "def have_literal_numbers: true;" },
    .{ "have_decnum/0", "def have_decnum: true;" },
    .{ "isfinite/0", "def isfinite: type == \"number\" and (isinfinite | not);" },
});
