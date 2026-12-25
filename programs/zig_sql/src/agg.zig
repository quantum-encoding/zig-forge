//! GROUP BY and the aggregate functions. Sums follow SQLite: exact integers until one
//! overflows or a real appears, then Kahan-Babuska-Neumaier summation.

const std = @import("std");
const plan = @import("plan.zig");
const value = @import("value.zig");
const codec = @import("codec.zig");
const common = @import("common.zig");
const num = @import("num.zig");
const ev = @import("eval.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const Value = value.Value;

const State = struct {
    n: i64 = 0,
    int: i64 = 0,
    sum: f64 = 0,
    err: f64 = 0,
    /// Summing reals; an integer sum overflowed on the way.
    approx: bool = false,
    overflow: bool = false,
    best: Value = .null,
    /// group_concat's text, or the bytes of `best`.
    text: std.ArrayList(u8) = .empty,

    fn addReal(s: *State, r: f64) void {
        const t = s.sum + r;
        s.err += if (@abs(s.sum) > @abs(r)) (s.sum - t) + r else (r - t) + s.sum;
        s.sum = t;
    }

    fn addBigInt(s: *State, i: i64) void {
        if (i <= -4503599627370496 or i >= 4503599627370496) {
            const small = @rem(i, 16384);
            s.addReal(@floatFromInt(i - small));
            s.addReal(@floatFromInt(small));
        } else s.addReal(@floatFromInt(i));
    }

    fn toReal(s: *State) void {
        s.approx = true;
        const i = s.int;
        if (i <= -4503599627370496 or i >= 4503599627370496) {
            const small = @rem(i, 16384);
            s.sum = @floatFromInt(i - small);
            s.err = @floatFromInt(small);
        } else {
            s.sum = @floatFromInt(i);
            s.err = 0;
        }
    }

    fn addNumber(s: *State, v: Value) void {
        s.n += 1;
        const x = v.toNumeric();
        // Text counts as an integer only when all of it is one.
        const whole = switch (v) {
            .text => |t| num.parseInt(t).whole,
            .blob => false,
            else => true,
        };
        if (x == .int and whole) {
            if (!s.approx) {
                const r = @addWithOverflow(s.int, x.int);
                if (r[1] == 0) {
                    s.int = r[0];
                    return;
                }
                s.overflow = true;
                s.toReal();
            }
            s.addBigInt(x.int);
        } else {
            if (!s.approx) s.toReal();
            s.overflow = false;
            s.addReal(x.asReal());
        }
    }

    fn real(s: *const State) f64 {
        if (!s.approx) return @floatFromInt(s.int);
        return if (std.math.isFinite(s.err)) s.sum + s.err else s.sum;
    }
};

const Group = struct {
    key: []const u8,
    states: []State,
    /// Per table, the row that columns outside aggregates are read from.
    rows: [][]const Value,
};

pub const Groups = struct {
    env: *ev.Env,
    a: Allocator,
    g: *const plan.Grouping,
    sel: *const plan.Select,
    map: std.StringHashMapUnmanaged(u32) = .empty,
    list: std.ArrayList(Group) = .empty,
    /// Values already seen by DISTINCT aggregates, prefixed by group and call.
    distinct: std.StringHashMapUnmanaged(void) = .empty,
    results: []Value = &.{},

    pub fn init(env: *ev.Env, a: Allocator, g: *const plan.Grouping, sel: *const plan.Select) Error!Groups {
        return .{ .env = env, .a = a, .g = g, .sel = sel, .results = try a.alloc(Value, g.calls.len) };
    }

    pub fn count(s: *const Groups) usize {
        return s.list.items.len;
    }

    fn newGroup(s: *Groups, key: []const u8) Error!u32 {
        const states = try s.a.alloc(State, s.g.calls.len);
        @memset(states, .{});
        const rows = try s.a.alloc([]const Value, s.sel.sources.len);
        for (rows, s.sel.sources) |*r, src| {
            const row = try s.a.alloc(Value, @as(usize, src.ncols) + 1);
            @memset(row, .null);
            r.* = row;
        }
        try s.list.append(s.a, .{ .key = key, .states = states, .rows = rows });
        return @intCast(s.list.items.len - 1);
    }

    /// Remember the current row as the group's own.
    fn keepRow(s: *Groups, n: u32, f: *const ev.Frame) Error!void {
        for (s.list.items[n].rows, f.rows, s.sel.sources) |*to, from, src| {
            const row = try s.a.alloc(Value, from.len);
            @memset(row, .null);
            for (from[0..src.needed], row[0..src.needed]) |v, *o| o.* = try v.dupe(s.a);
            row[src.ncols] = from[src.ncols];
            to.* = row;
        }
    }

    pub fn add(s: *Groups, f: *ev.Frame, tmp: Allocator) Error!void {
        const env = s.env;
        var key: std.ArrayList(u8) = .empty;
        for (s.g.keys) |x| try codec.encodeKey(&key, tmp, try ev.eval(env, x, f, tmp), x.coll);
        var fresh = false;
        const n = s.map.get(key.items) orelse blk: {
            fresh = true;
            const k = try s.a.dupe(u8, key.items);
            const n = try s.newGroup(k);
            try s.map.put(s.a, k, n);
            break :blk n;
        };
        if (fresh and s.g.bare) try s.keepRow(n, f);
        for (s.g.calls, s.list.items[n].states, 0..) |*c, *st, i| {
            if (c.filter) |x| if (!try ev.holds(env, x, f, tmp)) continue;
            const v: Value = if (c.arg) |x| try ev.eval(env, x, f, tmp) else .{ .int = 1 };
            if (v == .null) continue;
            if (c.distinct and !try s.firstSeen(n, i, v, c.coll, tmp)) continue;
            switch (c.kind) {
                .count => st.n += 1,
                .sum, .total, .avg => st.addNumber(v),
                .min, .max => {
                    const better = st.best == .null or value.order(v, st.best, c.coll) == if (c.kind == .min) std.math.Order.lt else std.math.Order.gt;
                    if (!better) continue;
                    st.best = v;
                    switch (v) {
                        inline .text, .blob => |bytes, tag| {
                            st.text.clearRetainingCapacity();
                            try st.text.appendSlice(s.a, bytes);
                            st.best = @unionInit(Value, @tagName(tag), st.text.items);
                        },
                        else => {},
                    }
                    if (s.g.row_of != null and s.g.row_of.? == i and s.g.bare and !fresh) try s.keepRow(n, f);
                },
                .group_concat => {
                    const t = (try v.asText(tmp)).?;
                    if (st.n > 0) {
                        const sep = if (c.sep) |x| (try (try ev.eval(env, x, f, tmp)).asText(tmp)) orelse "" else ",";
                        try st.text.appendSlice(s.a, sep);
                    }
                    if (st.text.items.len + t.len > env.limits.value_length) return env.diag.fail(error.TooBig, "string or blob too big", .{});
                    try st.text.appendSlice(s.a, t);
                    st.n += 1;
                },
            }
        }
    }

    fn firstSeen(s: *Groups, group: u32, call: usize, v: Value, coll: value.Collation, tmp: Allocator) Error!bool {
        var k: std.ArrayList(u8) = .empty;
        try codec.putVarint(&k, tmp, group);
        try codec.putVarint(&k, tmp, call);
        try codec.encodeKey(&k, tmp, v, coll);
        const g = try s.distinct.getOrPut(s.a, k.items);
        if (g.found_existing) return false;
        g.key_ptr.* = try s.a.dupe(u8, k.items);
        return true;
    }

    /// All rows are in. Groups come out in the order of their keys.
    pub fn finish(s: *Groups) Error!void {
        if (s.g.keys.len == 0) {
            if (s.list.items.len == 0) _ = try s.newGroup("");
            return;
        }
        std.mem.sortUnstable(Group, s.list.items, {}, struct {
            fn less(_: void, x: Group, y: Group) bool {
                return std.mem.lessThan(u8, x.key, y.key);
            }
        }.less);
    }

    /// Point the frame at group `i`.
    pub fn load(s: *Groups, i: usize, f: *ev.Frame) Error!void {
        const g = &s.list.items[i];
        for (g.rows, f.rows) |r, *o| o.* = r;
        for (s.g.calls, g.states, s.results) |c, *st, *out| out.* = switch (c.kind) {
            .count => .{ .int = st.n },
            .total => Value.fromReal(st.real()),
            .avg => if (st.n == 0) .null else Value.fromReal(st.real() / @as(f64, @floatFromInt(st.n))),
            .sum => if (st.n == 0) .null else if (!st.approx) .{ .int = st.int } else if (st.overflow)
                return s.env.diag.fail(error.Sql, "integer overflow", .{})
            else
                Value.fromReal(st.real()),
            .min, .max => st.best,
            .group_concat => if (st.n == 0) .null else .{ .text = st.text.items },
        };
        f.aggs = s.results;
    }
};
