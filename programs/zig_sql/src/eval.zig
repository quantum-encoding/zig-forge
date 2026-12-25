//! Evaluation of bound expressions against the current rows.

const std = @import("std");
const ast = @import("ast.zig");
const plan = @import("plan.zig");
const value = @import("value.zig");
const func = @import("func.zig");
const common = @import("common.zig");
const codec = @import("codec.zig");
const exec = @import("exec.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");
const num = @import("num.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const Value = value.Value;
const X = plan.X;

/// The rows an expression reads: one per table of its SELECT, and the enclosing frame.
pub const Frame = struct {
    parent: ?*Frame,
    /// Per table: its columns, then the rowid.
    rows: [][]const Value,
    aggs: []const Value = &.{},
};

/// Counters the SQL functions report, owned by the connection.
pub const Counters = struct { changes: i64 = 0, total: i64 = 0, last_rowid: i64 = 0 };

/// Everything one run of a statement shares.
pub const Env = struct {
    /// Lives until the statement is reset.
    a: Allocator,
    /// Budgeted allocator behind `a`, for buffers that are freed one by one.
    gpa: Allocator,
    tx: *store.Tx,
    sch: *const schema.Schema,
    limits: *const common.Limits,
    diag: *common.Diag,
    params: []const Value,
    counters: *Counters,
    random: std.Random,
    interrupt: ?*const std.atomic.Value(bool),
    /// Running state of each query and select of the plan, by id.
    queries: []?*exec.QueryRun,
    selects: []?*exec.SelectRun,
    steps: u32 = 0,

    /// Called for every row looked at, so that a long query can be stopped.
    pub fn tick(env: *Env) Error!void {
        env.steps +%= 1;
        if (env.steps & 0x3ff != 0) return;
        if (env.interrupt) |i| if (i.load(.monotonic)) return env.diag.fail(error.Interrupted, "interrupted", .{});
    }

    fn host(env: *Env, a: Allocator) func.Host {
        return .{
            .a = a,
            .limits = env.limits,
            .diag = env.diag,
            .random = env.random,
            .changes = env.counters.changes,
            .total_changes = env.counters.total,
            .last_rowid = env.counters.last_rowid,
        };
    }
};

/// The value of `x`. Bytes in it live in `tmp`, in the frame's rows or in the plan.
pub fn eval(env: *Env, x: *const X, f: *Frame, tmp: Allocator) Error!Value {
    switch (x.op) {
        .lit => |v| return v,
        .param => |i| return if (i < env.params.len) env.params[i] else .null,
        .col => |c| {
            var at = f;
            for (0..c.depth) |_| at = at.parent.?;
            return at.rows[c.src][c.col];
        },
        .agg => |g| return f.aggs[g.n],
        .unary => |u| return unary(u.op, try eval(env, u.e, f, tmp)),
        .binary => |b| return binary(env, b.op, try eval(env, b.l, f, tmp), try eval(env, b.r, f, tmp), tmp),
        .cmp => |*c| {
            const l = try eval(env, c.l, f, tmp);
            const r = try eval(env, c.r, f, tmp);
            return compare(c, l, r, tmp);
        },
        .and_ => |p| {
            const l = (try eval(env, p[0], f, tmp)).truth();
            if (l == false) return .{ .int = 0 };
            const r = (try eval(env, p[1], f, tmp)).truth();
            if (r == false) return .{ .int = 0 };
            return if (l == null or r == null) .null else .{ .int = 1 };
        },
        .or_ => |p| {
            const l = (try eval(env, p[0], f, tmp)).truth();
            if (l == true) return .{ .int = 1 };
            const r = (try eval(env, p[1], f, tmp)).truth();
            if (r == true) return .{ .int = 1 };
            return if (l == null or r == null) .null else .{ .int = 0 };
        },
        .is_null => |n| return Value.fromBool((try eval(env, n.e, f, tmp) == .null) != n.not),
        .is_bool => |n| return Value.fromBool(((try eval(env, n.e, f, tmp)).truth() == n.want) != n.not),
        .between => |*n| {
            const v = try eval(env, n.e, f, tmp);
            const lo = try eval(env, n.lo, f, tmp);
            const hi = try eval(env, n.hi, f, tmp);
            const above = try value.compare(v, lo, n.lo_aff, n.lo_coll, tmp);
            const below = try value.compare(v, hi, n.hi_aff, n.hi_coll, tmp);
            const ge: ?bool = if (above) |o| o != .lt else null;
            const le: ?bool = if (below) |o| o != .gt else null;
            if (ge == false or le == false) return Value.fromBool(n.not);
            if (ge == null or le == null) return .null;
            return Value.fromBool(!n.not);
        },
        .in_list => |*n| {
            // SQLite: nothing is IN (), not even NULL.
            if (n.list.len == 0) return Value.fromBool(n.not);
            const v = try eval(env, n.e, f, tmp);
            if (v == .null) return .null;
            var unknown = false;
            for (n.list) |i| {
                const o = (try value.compare(v, try eval(env, i, f, tmp), n.aff, n.coll, tmp)) orelse {
                    unknown = true;
                    continue;
                };
                if (o == .eq) return Value.fromBool(!n.not);
            }
            return if (unknown) .null else Value.fromBool(n.not);
        },
        .in_query => |*n| {
            const v = try eval(env, n.e, f, tmp);
            const run = try exec.queryRun(env, n.q);
            const found: ?bool = try run.contains(v, n.aff, n.coll, f, tmp);
            return if (found) |y| Value.fromBool(y != n.not) else .null;
        },
        .like => |n| {
            const s = try eval(env, n.e, f, tmp);
            const p = try eval(env, n.pattern, f, tmp);
            const h = env.host(tmp);
            var esc: ?u21 = null;
            if (n.escape) |e| esc = (try func.escapeChar(&h, try eval(env, e, f, tmp))) orelse return .null;
            const st = (try s.asText(tmp)) orelse return .null;
            const pt = (try p.asText(tmp)) orelse return .null;
            return Value.fromBool((try func.matches(&h, n.glob, pt, st, esc)) != n.not);
        },
        .case => |c| {
            const base: ?Value = if (c.base) |b| try eval(env, b, f, tmp) else null;
            for (c.whens) |w| {
                const v = try eval(env, w.when, f, tmp);
                const hit = if (base) |b| (try value.compare(b, v, w.aff, w.coll, tmp)) == .eq else v.truth() == true;
                if (hit) return eval(env, w.then, f, tmp);
            }
            return if (c.else_) |e| eval(env, e, f, tmp) else .null;
        },
        .cast => |c| return value.cast(try eval(env, c.e, f, tmp), c.to, tmp),
        .call => |*c| return call(env, c.id, c.args, c.coll, f, tmp),
        .exists => |q| {
            const run = try exec.queryRun(env, q);
            return Value.fromBool(try run.any(f));
        },
        .scalar => |q| {
            const run = try exec.queryRun(env, q);
            return run.scalar(f, tmp);
        },
    }
}

/// Whether a condition holds: neither false nor unknown.
pub fn holds(env: *Env, x: *const X, f: *Frame, tmp: Allocator) Error!bool {
    return (try eval(env, x, f, tmp)).truth() == true;
}

fn compare(c: *const plan.Cmp, l: Value, r: Value, tmp: Allocator) Error!Value {
    if (c.op == .is or c.op == .is_not) {
        const same = if (l == .null or r == .null) l == .null and r == .null else (try value.compare(l, r, c.aff, c.coll, tmp)).? == .eq;
        return Value.fromBool(same == (c.op == .is));
    }
    const o = (try value.compare(l, r, c.aff, c.coll, tmp)) orelse return .null;
    return Value.fromBool(switch (c.op) {
        .eq => o == .eq,
        .ne => o != .eq,
        .lt => o == .lt,
        .le => o != .gt,
        .gt => o == .gt,
        .ge => o != .lt,
        .is, .is_not => unreachable,
    });
}

fn call(env: *Env, id: func.Id, args: []*X, coll: value.Collation, f: *Frame, tmp: Allocator) Error!Value {
    switch (id) {
        .coalesce => {
            for (args) |a| {
                const v = try eval(env, a, f, tmp);
                if (v != .null) return v;
            }
            return .null;
        },
        .iif => {
            var i: usize = 0;
            while (i + 1 < args.len) : (i += 2)
                if ((try eval(env, args[i], f, tmp)).truth() == true) return eval(env, args[i + 1], f, tmp);
            return if (i < args.len) eval(env, args[i], f, tmp) else .null;
        },
        else => {
            const vals = try tmp.alloc(Value, args.len);
            for (args, vals) |a, *v| v.* = try eval(env, a, f, tmp);
            const h = env.host(tmp);
            return func.call(&h, id, vals, coll);
        },
    }
}

fn unary(op: ast.UnaryOp, v: Value) Value {
    switch (op) {
        .pos => return v,
        .not => return if (v.truth()) |t| Value.fromBool(!t) else .null,
        .bit_not => return if (v == .null) .null else .{ .int = ~v.asInt() },
        .neg => return switch (v.toNumeric()) {
            .int => |i| if (i == std.math.minInt(i64)) .{ .real = 9223372036854775808.0 } else .{ .int = -i },
            .real => |r| .{ .real = 0 - r },
            else => .null,
        },
    }
}

fn binary(env: *Env, op: ast.BinaryOp, l: Value, r: Value, tmp: Allocator) Error!Value {
    if (l == .null or r == .null) return .null;
    switch (op) {
        .concat => {
            const x = (try l.asText(tmp)).?;
            const y = (try r.asText(tmp)).?;
            if (x.len + y.len > env.limits.value_length) return env.diag.fail(error.TooBig, "string or blob too big", .{});
            return .{ .text = try std.mem.concat(tmp, u8, &.{ x, y }) };
        },
        .bit_and => return .{ .int = l.asInt() & r.asInt() },
        .bit_or => return .{ .int = l.asInt() | r.asInt() },
        .shl => return .{ .int = shift(l.asInt(), r.asInt()) },
        .shr => return .{ .int = shift(l.asInt(), 0 -| r.asInt()) },
        .add, .sub, .mul, .div, .rem => {
            const x = l.toNumeric();
            const y = r.toNumeric();
            if (x == .int and y == .int) if (intMath(op, x.int, y.int)) |v| return v;
            if (op == .rem) {
                // From the operands themselves: '1e3x' is 1 here, though it adds as 1000.0.
                const d = r.asInt();
                if (d == 0) return .null;
                return .{ .real = @floatFromInt(if (d == -1) 0 else @rem(l.asInt(), d)) };
            }
            const p = x.asReal();
            const q = y.asReal();
            if (op == .div and q == 0) return .null;
            return Value.fromReal(switch (op) {
                .add => p + q,
                .sub => p - q,
                .mul => p * q,
                else => p / q,
            });
        },
    }
}

/// Null when the result does not fit and the operation is done on reals instead.
fn intMath(op: ast.BinaryOp, x: i64, y: i64) ?Value {
    const r = switch (op) {
        .add => @addWithOverflow(x, y),
        .sub => @subWithOverflow(x, y),
        .mul => @mulWithOverflow(x, y),
        .div => {
            if (y == 0) return .null;
            if (y == -1 and x == std.math.minInt(i64)) return null;
            return .{ .int = @divTrunc(x, y) };
        },
        else => {
            if (y == 0) return .null;
            return .{ .int = if (y == -1) 0 else @rem(x, y) };
        },
    };
    return if (r[1] == 0) .{ .int = r[0] } else null;
}

/// Left by `n`, or right by -n; shifting everything out is defined.
fn shift(v: i64, n: i64) i64 {
    if (n >= 64) return 0;
    if (n <= -64) return if (v < 0) -1 else 0;
    if (n >= 0) return @bitCast(@as(u64, @bitCast(v)) << @intCast(n));
    return v >> @intCast(-n);
}

/// The form of `v` in a set of values compared under `aff`: equal values become equal keys.
pub fn comparable(v: Value, aff: value.Affinity, tmp: Allocator) Error!Value {
    // Converting against a text makes a comparison's one-sided rule apply to `v` alone.
    return (try value.convertPair(v, .{ .text = "" }, aff, tmp))[0];
}

/// The rowid that equals `v`, if any can.
pub fn asRowid(v: Value) ?i64 {
    const n = value.Affinity.numeric.apply(v, undefinedAllocator()) catch unreachable; // numeric conversion never allocates
    return if (n == .int) n.int else null;
}

fn undefinedAllocator() Allocator {
    return Allocator.failing;
}
