//! Runs a program tree. Results come one at a time: what remains to be done with a
//! value is a chain of continuations, and every place where another value may come
//! from is a choice on a stack, taken up again when the next result is wanted. Both
//! live on the heap, so recursion in a program is limited only by memory, and a call
//! that comes last takes no room.

const std = @import("std");
const core = @import("core");
const val = @import("value.zig");
const lib = @import("lib.zig");
const json = @import("json.zig");
const parse = @import("parse.zig");
const Value = val.Value;
const Node = parse.Node;
const gpa = val.gpa;
const Fail = lib.Fail;

const Closure = struct { node: *const Node, env: ?*Env };

/// One step of the environment: a variable, a label, or the parameters of a call.
const Env = struct {
    refs: u32 = 1,
    up: ?*Env,
    v: Value = .null,
    label: u64 = 0,
    closures: []Closure = &.{},

    fn dup(e: ?*Env) ?*Env {
        if (e) |x| x.refs += 1;
        return e;
    }

    fn drop(first: ?*Env) void {
        var e = first;
        while (e) |x| {
            x.refs -= 1;
            if (x.refs > 0) return;
            x.v.drop();
            for (x.closures) |c| if (c.env) |y| {
                // Mostly someone else holds it too; if not, it waits for its turn.
                y.refs -= 1;
                if (y.refs == 0) {
                    y.refs = 1;
                    waiting.append(gpa, y) catch core.oom();
                }
            };
            gpa.free(x.closures);
            e = x.up;
            gpa.destroy(x);
            if (e == null or e.?.refs > 1) {
                if (e) |y| y.refs -= 1;
                e = waiting.pop();
            }
        }
    }
    var waiting: std.ArrayListUnmanaged(*Env) = .empty;

    fn at(e: ?*Env, n: u32) *Env {
        var x = e.?;
        for (0..n) |_| x = x.up.?;
        return x;
    }
};

/// The way to a value from the start of a path expression.
const Track = struct {
    refs: u32 = 1,
    up: ?*Track,
    key: Value,
    /// The value there. Only this very value may be followed further.
    at: Value,

    fn dup(t: ?*Track) ?*Track {
        if (t) |x| x.refs += 1;
        return t;
    }

    fn drop(first: ?*Track) void {
        var t = first;
        while (t) |x| {
            x.refs -= 1;
            if (x.refs > 0) return;
            x.key.drop();
            x.at.drop();
            t = x.up;
            gpa.destroy(x);
        }
    }

    fn make(up: ?*Track, key: Value, at: Value) *Track {
        const x = val.create(Track);
        x.* = .{ .up = up, .key = key, .at = at };
        return x;
    }

    fn path(t: *Track) *val.Arr {
        const a = val.Arr.make();
        var x: ?*Track = t;
        while (x) |y| : (x = y.up) if (y.up != null) a.push(y.key.dup());
        std.mem.reverse(Value, a.items.items);
        return a;
    }
};

/// A place that several steps of one expression share.
const Slot = struct {
    refs: u32 = 1,
    v: Value,
    w: Value = .null,
    seen: bool = false,

    fn dup(s: ?*Slot) ?*Slot {
        if (s) |x| x.refs += 1;
        return s;
    }

    fn drop(s: ?*Slot) void {
        const x = s orelse return;
        x.refs -= 1;
        if (x.refs > 0) return;
        x.v.drop();
        x.w.drop();
        gpa.destroy(x);
    }

    fn make(v: Value) *Slot {
        const x = val.create(Slot);
        x.* = .{ .v = v };
        return x;
    }

    fn take(s: *Slot) Value {
        defer s.v = .null;
        return s.v;
    }
};

/// What to do with a value.
const Kind = enum {
    top,
    pipe,
    /// `v` is the key.
    field,
    /// The key has come; evaluate the term.
    keyed,
    index,
    span_to,
    span_from,
    iterate,
    negate,
    right,
    left,
    both,
    both_end,
    either,
    alternative,
    condition,
    attempt,
    bind,
    reduce_start,
    reduce_item,
    reduce_store,
    foreach_start,
    foreach_item,
    foreach_out,
    foreach_store,
    collect,
    object_key,
    object_value,
    text,
    argument,
    path,
    get_path,
    assign_value,
    update_path,
    update_store,
    fail,
    range,
};

const Cont = struct {
    refs: u32 = 1,
    kind: Kind,
    next: ?*Cont,
    node: *const Node = undefined,
    env: ?*Env = null,
    v: Value = .null,
    w: Value = .null,
    track: ?*Track = null,
    slot: ?*Slot = null,
    n: usize = 0,

    fn dup(c: ?*Cont) ?*Cont {
        if (c) |x| x.refs += 1;
        return c;
    }

    fn drop(first: ?*Cont) void {
        var c = first;
        while (c) |x| {
            x.refs -= 1;
            if (x.refs > 0) return;
            c = x.next;
            x.release();
            gpa.destroy(x);
        }
    }

    /// Give up all but the next one.
    fn release(x: *Cont) void {
        Env.drop(x.env);
        x.v.drop();
        x.w.drop();
        Track.drop(x.track);
        Slot.drop(x.slot);
    }

    /// Its parts, for the caller. They are not copied if nobody else needs them.
    fn open(c: *Cont) Cont {
        const x = c.*;
        if (c.refs == 1) {
            gpa.destroy(c);
            return x;
        }
        c.refs -= 1;
        _ = Cont.dup(x.next);
        _ = Env.dup(x.env);
        _ = x.v.dup();
        _ = x.w.dup();
        _ = Track.dup(x.track);
        _ = Slot.dup(x.slot);
        return x;
    }
};

const Choice = struct {
    kind: enum {
        /// Evaluate `node` with `v`.
        eval,
        elements,
        range,
        inputs,
        /// The end of all results that went into the slot.
        collected,
        reduced,
        updated,
        /// Nothing came for the path in `v`.
        unset,
        attempt,
        alternative,
        otherwise,
        /// The body of the attempt at `n` may give more.
        reenter,
        label,
    },
    k: ?*Cont,
    node: *const Node = undefined,
    env: ?*Env = null,
    v: Value = .null,
    track: ?*Track = null,
    slot: ?*Slot = null,
    n: usize = 0,
    /// For an attempt: errors are its own, not those of what uses its results.
    active: bool = true,
    label: u64 = 0,
    from: f64 = 0,
    to: f64 = 0,
    by: f64 = 0,

    fn drop(c: Choice) void {
        Cont.drop(c.k);
        Env.drop(c.env);
        c.v.drop();
        Track.drop(c.track);
        Slot.drop(c.slot);
    }
};

pub const Machine = struct {
    choices: std.ArrayListUnmanaged(Choice) = .empty,
    /// Gives the next input, or null after the last.
    next_input: *const fn () Fail!?Value,
    labels: u64 = 0,
    /// The label that a break is looking for.
    breaking: ?u64 = null,
    // What is being evaluated.
    node: *const Node = undefined,
    env: ?*Env = null,
    in: Value = .null,
    track: ?*Track = null,
    k: ?*Cont = null,

    /// Begin with a new input. Takes over `v`.
    pub fn start(m: *Machine, program: *const Node, v: Value) void {
        const top = val.create(Cont);
        top.* = .{ .kind = .top, .next = null };
        m.choices.append(gpa, .{ .kind = .eval, .k = top, .node = program, .v = v }) catch core.oom();
    }

    /// The next result, or null when there are no more. After an error, `lib.raised`
    /// has its value and there are no more results either.
    pub fn next(m: *Machine) Fail!?Value {
        var found = m.backtrack() catch |e| try m.recover(e);
        while (true) {
            if (!found) return null;
            found = m.run() catch |e| {
                if (e == error.Done) {
                    defer m.in = .null;
                    return m.in;
                }
                found = try m.recover(error.Raise);
                continue;
            };
        }
    }

    fn push(m: *Machine, c: Choice) void {
        m.choices.append(gpa, c) catch core.oom();
    }

    fn cont(m: *Machine, c: Cont) void {
        const x = val.create(Cont);
        x.* = c;
        x.next = m.k;
        m.k = x;
    }

    /// Drop what is being evaluated.
    fn clear(m: *Machine) void {
        m.in.drop();
        m.in = .null;
        Env.drop(m.env);
        m.env = null;
        Track.drop(m.track);
        m.track = null;
        Cont.drop(m.k);
        m.k = null;
    }

    /// Unwind to what handles the error. True if evaluation goes on from there.
    fn recover(m: *Machine, _: anyerror) Fail!bool {
        m.clear();
        if (lib.halt != null) {
            while (m.choices.pop()) |c| c.drop();
            return error.Raise;
        }
        while (m.choices.pop()) |c| {
            if (m.breaking) |label| {
                if (c.kind != .label or c.label != label) {
                    c.drop();
                    continue;
                }
                m.breaking = null;
                c.drop();
                return m.backtrack() catch |e| m.recover(e);
            }
            const ours = switch (c.kind) {
                .attempt, .alternative, .otherwise => c.active,
                else => false,
            };
            if (!ours) {
                c.drop();
                continue;
            }
            switch (c.kind) {
                .attempt => {
                    const handler = c.node.attempt.handler orelse {
                        c.drop();
                        return m.backtrack() catch |e| m.recover(e);
                    };
                    c.v.drop();
                    m.node = handler;
                    m.in = lib.raised;
                    lib.raised = .null;
                    m.k = c.k;
                    m.env = c.env;
                    // An error is no place in the input.
                    m.track = c.track;
                },
                .alternative => {
                    if (c.slot.?.seen) {
                        c.drop();
                        return m.backtrack() catch |e| m.recover(e);
                    }
                    m.take(c, c.node.alternative[1]);
                },
                .otherwise => m.take(c, c.node.otherwise[1]),
                else => unreachable,
            }
            return true;
        }
        m.breaking = null;
        return error.Raise;
    }

    /// Evaluate `node` with what a choice has kept.
    fn take(m: *Machine, c: Choice, node: *const Node) void {
        m.node = node;
        m.in = c.v;
        m.env = c.env;
        m.track = c.track;
        m.k = c.k;
        Slot.drop(c.slot);
    }

    /// Go back to the last choice. False when there is none.
    fn backtrack(m: *Machine) Fail!bool {
        while (m.choices.items.len > 0) {
            const top = &m.choices.items[m.choices.items.len - 1];
            switch (top.kind) {
                .eval => {
                    const c = m.choices.pop().?;
                    m.take(c, c.node);
                    return true;
                },
                .elements => {
                    var key: Value = undefined;
                    var v: Value = undefined;
                    if (top.v == .arr) {
                        const items = top.v.arr.items.items;
                        if (top.n == items.len) {
                            m.choices.pop().?.drop();
                            continue;
                        }
                        key = .int(top.n);
                        v = items[top.n].dup();
                        top.n += 1;
                    } else {
                        const list = top.v.obj.entries.items;
                        while (top.n < list.len and list[top.n].key == null) top.n += 1;
                        if (top.n == list.len) {
                            m.choices.pop().?.drop();
                            continue;
                        }
                        key = (Value{ .str = list[top.n].key.? }).dup();
                        v = list[top.n].value.dup();
                        top.n += 1;
                    }
                    m.in = v;
                    m.k = Cont.dup(top.k);
                    m.track = if (top.track) |t| Track.make(Track.dup(t), key, v.dup()) else blk: {
                        key.drop();
                        break :blk null;
                    };
                    m.node = &returning;
                    return true;
                },
                .range => {
                    const x = top.from;
                    if (if (top.by > 0) !(x < top.to) else if (top.by < 0) !(x > top.to) else true) {
                        m.choices.pop().?.drop();
                        continue;
                    }
                    top.from += top.by;
                    m.in = .{ .num = x };
                    m.k = Cont.dup(top.k);
                    m.track = Track.dup(top.track);
                    m.node = &returning;
                    return true;
                },
                .inputs => {
                    const v = (try m.next_input()) orelse {
                        m.choices.pop().?.drop();
                        continue;
                    };
                    m.in = v;
                    m.k = Cont.dup(top.k);
                    m.track = Track.dup(top.track);
                    m.node = &returning;
                    return true;
                },
                .collected, .reduced => {
                    const c = m.choices.pop().?;
                    m.in = c.slot.?.take();
                    m.k = c.k;
                    m.track = c.track;
                    m.node = &returning;
                    Slot.drop(c.slot);
                    return true;
                },
                .updated => {
                    const c = m.choices.pop().?;
                    defer Slot.drop(c.slot);
                    m.k = c.k;
                    m.track = c.track;
                    m.node = &returning;
                    const v = c.slot.?.take();
                    m.in = if (c.slot.?.w == .arr) try lib.deletePaths(v, c.slot.?.w.arr.items.items) else v;
                    return true;
                },
                .unset => {
                    const c = m.choices.pop().?;
                    const s = c.slot.?;
                    if (s.w == .null) s.w = .{ .arr = val.Arr.make() };
                    s.w.arr.push(c.v.dup());
                    c.drop();
                },
                .attempt, .otherwise, .label => m.choices.pop().?.drop(),
                .alternative => {
                    const c = m.choices.pop().?;
                    if (c.slot.?.seen) {
                        c.drop();
                        continue;
                    }
                    m.take(c, c.node.alternative[1]);
                    return true;
                },
                .reenter => {
                    m.choices.items[top.n].active = true;
                    _ = m.choices.pop();
                },
            }
        }
        return false;
    }

    /// Stands for a value that is there already.
    const returning: Node = .identity;

    /// Evaluate until a value reaches the top, which gives error.Done, or there is
    /// nothing more to be had, which gives false.
    fn run(m: *Machine) (Fail || error{Done})!bool {
        while (true) {
            const in = m.in;
            switch (m.node.*) {
                .identity => if (!try m.give()) return false,
                .constant => |v| {
                    _ = v.dup();
                    in.drop();
                    m.in = v;
                    if (!try m.give()) return false;
                },
                .variable => |n| {
                    const v = Env.at(m.env, n).v.dup();
                    in.drop();
                    m.in = v;
                    if (!try m.give()) return false;
                },
                .field => |*x| {
                    if (x.of.* == .identity) {
                        if (!try m.quietly(m.step(x.key), x.quiet)) return false;
                        continue;
                    }
                    m.cont(.{ .kind = .field, .next = null, .v = x.key.dup(), .n = @intFromBool(x.quiet) });
                    m.node = x.of;
                },
                .index => |*x| {
                    m.cont(.{ .kind = .keyed, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .track = m.track });
                    m.track = null;
                    m.node = x.key;
                },
                .span => |*x| {
                    const o = val.Obj.make();
                    o.set("start", .null);
                    o.set("end", .null);
                    m.cont(.{ .kind = .span_from, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .w = .{ .obj = o } });
                    if (x.to) |to| m.node = to else {
                        in.drop();
                        m.in = .null;
                        m.node = &returning;
                    }
                },
                .iterate => |x| {
                    if (x.of.* == .identity) {
                        m.elements() catch |e| if (x.quiet) m.clear() else return e;
                        if (!try m.backtrack()) return false;
                        continue;
                    }
                    m.cont(.{ .kind = .iterate, .next = null, .n = @intFromBool(x.quiet) });
                    m.node = x.of;
                },
                .pipe => |x| {
                    m.cont(.{ .kind = .pipe, .next = null, .node = x[1], .env = Env.dup(m.env) });
                    m.node = x[0];
                },
                .comma => |x| {
                    m.push(.{ .kind = .eval, .k = Cont.dup(m.k), .node = x[1], .env = Env.dup(m.env), .v = in.dup(), .track = Track.dup(m.track) });
                    m.node = x[0];
                },
                .negate => |x| {
                    m.value(.{ .kind = .negate, .next = null });
                    m.node = x;
                },
                .binary => |*x| {
                    // The most common operands need no detour.
                    if (simple(m.env, x.r, in)) |r| {
                        if (simple(m.env, x.l, in)) |l| {
                            in.drop();
                            m.in = .null;
                            m.in = try lib.operate(x.op, l, r);
                            if (!try m.give()) return false;
                            continue;
                        }
                        m.value(.{ .kind = .right, .next = null, .node = m.node, .v = r });
                        m.node = x.l;
                        continue;
                    }
                    m.value(.{ .kind = .left, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup() });
                    m.node = x.r;
                },
                .both, .either => |x| {
                    m.value(.{ .kind = if (m.node.* == .both) .both else .either, .next = null, .node = x[1], .env = Env.dup(m.env), .v = in.dup() });
                    m.node = x[0];
                },
                .alternative => |x| {
                    const s = Slot.make(.null);
                    m.push(.{ .kind = .alternative, .k = Cont.dup(m.k), .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .track = Track.dup(m.track), .slot = s });
                    m.cont(.{ .kind = .alternative, .next = null, .slot = Slot.dup(s), .n = m.choices.items.len - 1 });
                    m.node = x[0];
                },
                .condition => |*x| {
                    m.cont(.{ .kind = .condition, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .track = m.track });
                    m.track = null;
                    m.node = x.if_;
                },
                .attempt => |*x| {
                    m.push(.{ .kind = .attempt, .k = Cont.dup(m.k), .node = m.node, .env = Env.dup(m.env), .track = Track.dup(m.track) });
                    m.cont(.{ .kind = .attempt, .next = null, .n = m.choices.items.len - 1 });
                    m.node = x.body;
                },
                .otherwise => |x| {
                    m.push(.{ .kind = .otherwise, .k = Cont.dup(m.k), .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .track = Track.dup(m.track) });
                    m.cont(.{ .kind = .attempt, .next = null, .n = m.choices.items.len - 1 });
                    m.node = x[0];
                },
                .bind => |*x| {
                    m.cont(.{ .kind = .bind, .next = null, .node = x.body, .env = Env.dup(m.env), .v = in.dup(), .track = m.track });
                    m.track = null;
                    m.node = x.source;
                },
                .reduce, .foreach => {
                    const init = if (m.node.* == .reduce) m.node.reduce.init else m.node.foreach.init;
                    m.value(.{ .kind = if (m.node.* == .reduce) .reduce_start else .foreach_start, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup() });
                    m.node = init;
                },
                .step => |*x| {
                    // The body of a foreach, whose continuation leads to its state.
                    const out = m.k.?;
                    std.debug.assert(out.kind == .foreach_out);
                    const s = Slot.dup(out.slot);
                    const track = Track.dup(out.track);
                    m.k = Cont.dup(out.next);
                    Cont.drop(out);
                    m.cont(.{ .kind = .foreach_store, .next = null, .node = x.extract, .env = Env.dup(m.env), .slot = s, .track = track });
                    m.node = x.update;
                },
                .label => |x| {
                    m.labels += 1;
                    const e = val.create(Env);
                    e.* = .{ .up = m.env, .label = m.labels };
                    m.env = e;
                    m.push(.{ .kind = .label, .k = null, .label = m.labels });
                    m.node = x;
                },
                .leave => |n| {
                    m.breaking = Env.at(m.env, n).label;
                    return lib.raise(.null);
                },
                .collect => |x| {
                    const s = Slot.make(.{ .arr = val.Arr.make() });
                    const track = m.track;
                    m.track = null;
                    m.push(.{ .kind = .collected, .k = m.k, .slot = s, .track = track });
                    m.k = null;
                    if (x) |y| {
                        m.cont(.{ .kind = .collect, .next = null, .slot = Slot.dup(s) });
                        m.node = y;
                    } else {
                        m.clear();
                        if (!try m.backtrack()) return false;
                    }
                },
                .object => |pairs| {
                    if (pairs.len == 0) {
                        in.drop();
                        m.in = .{ .obj = val.Obj.make() };
                        if (!try m.give()) return false;
                        continue;
                    }
                    try m.pair(m.node, 0, .{ .obj = val.Obj.make() }, in);
                },
                .text => |*x| {
                    m.in = .null;
                    try m.textPart(m.node, x.parts.len, .text(""), in);
                },
                .format => |f| {
                    m.in = .null;
                    m.in = try lib.encode(f, in);
                    if (!try m.give()) return false;
                },
                .call => |*x| {
                    const f = x.f;
                    var base: ?*Env = null;
                    if (x.up) |up| {
                        base = m.env;
                        for (0..up) |_| base = base.?.up;
                    }
                    var env = Env.dup(base);
                    if (x.args.len > 0) {
                        const list = gpa.alloc(Closure, x.args.len) catch core.oom();
                        for (x.args, list) |a, *c| {
                            // Pass on what a parameter stands for, or a loop would
                            // build a chain of them.
                            if (a.* == .parameter) {
                                const p = Env.at(m.env, a.parameter.up).closures[a.parameter.n];
                                c.* = .{ .node = p.node, .env = Env.dup(p.env) };
                            } else c.* = .{ .node = a, .env = if (a.* == .constant) null else Env.dup(m.env) };
                        }
                        const e = val.create(Env);
                        e.* = .{ .up = env, .closures = list };
                        env = e;
                    }
                    Env.drop(m.env);
                    m.env = env;
                    m.node = f.body;
                },
                .parameter => |p| {
                    const c = Env.at(m.env, p.up).closures[p.n];
                    const env = Env.dup(c.env);
                    Env.drop(m.env);
                    m.env = env;
                    m.node = c.node;
                },
                .native => |*x| {
                    if (x.args.len == 0) {
                        m.in = .null;
                        m.in = try x.f(in, &.{});
                        if (!try m.give()) return false;
                        continue;
                    }
                    try m.argument(m.node, x.args.len, .{ .arr = val.Arr.make() }, in);
                },
                .path => |x| {
                    m.cont(.{ .kind = .path, .next = null, .track = m.track });
                    m.track = Track.make(null, .null, in.dup());
                    m.node = x;
                },
                .get_path => |x| {
                    m.cont(.{ .kind = .get_path, .next = null, .v = in.dup(), .track = m.track });
                    m.track = null;
                    m.node = x;
                },
                .assign, .adjust => {
                    const e = if (m.node.* == .assign) m.node.assign[1] else m.node.adjust.value;
                    m.value(.{ .kind = .assign_value, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup() });
                    m.node = e;
                },
                .update => |x| m.update(m.node, .null, x[0]),
                .range => |x| {
                    m.value(.{ .kind = .range, .next = null, .node = m.node, .env = Env.dup(m.env), .v = in.dup(), .w = .{ .arr = val.Arr.make() } });
                    m.node = x[0];
                },
                .empty => {
                    m.clear();
                    if (!try m.backtrack()) return false;
                },
                .fail => |x| {
                    m.cont(.{ .kind = .fail, .next = null });
                    m.node = x;
                },
                .input => {
                    const v = (try m.next_input()) orelse return lib.fail("break", .{});
                    in.drop();
                    m.in = v;
                    if (!try m.give()) return false;
                },
                .inputs => {
                    m.push(.{ .kind = .inputs, .k = Cont.dup(m.k), .track = Track.dup(m.track) });
                    m.clear();
                    if (!try m.backtrack()) return false;
                },
            }
        }
    }

    /// The value of an operand that is a constant, a variable, or a field of one or
    /// of the input.
    fn simple(env: ?*Env, n: *const Node, in: Value) ?Value {
        switch (n.*) {
            .constant => |v| return v.dup(),
            .variable => |k| return Env.at(env, k).v.dup(),
            .identity => return in.dup(),
            .field => |*f| {
                const of = switch (f.of.*) {
                    .identity => in,
                    .variable => |k| Env.at(env, k).v,
                    else => return null,
                };
                if (of != .obj or f.key != .str) return null;
                return if (of.obj.getStr(f.key.str)) |v| v.dup() else .null;
            },
            else => return null,
        }
    }

    /// A continuation for the value of an operand, which is no path. What it gives
    /// is none either, unless it happens to be the same value.
    fn value(m: *Machine, c: Cont) void {
        var x = c;
        x.track = m.track;
        m.track = null;
        m.cont(x);
    }

    /// input[key], on the path if there is one. Leaves the result in `in`.
    fn step(m: *Machine, key: Value) Fail!void {
        const v = m.in;
        if (m.track) |t| {
            if (!val.identical(v, t.at)) return lib.fail("Invalid path expression near attempt to access element {s} of {s}", .{ json.brief(key, 30), json.brief(v, 30) });
            m.in = .null;
            const r = try lib.index(v, key);
            m.in = r;
            m.track = Track.make(t, key.dup(), r.dup());
            return;
        }
        m.in = .null;
        m.in = try lib.index(v, key);
    }

    /// Go on after a step, or if it failed and that is no error, with something else.
    fn stepped(m: *Machine, r: Fail!void, quiet: bool) Fail!bool {
        r catch |e| {
            if (!quiet) return e;
            m.clear();
            return m.backtrack();
        };
        m.node = &returning;
        return true;
    }

    fn quietly(m: *Machine, r: Fail!void, quiet: bool) (Fail || error{Done})!bool {
        r catch |e| {
            if (!quiet) return e;
            m.clear();
            return m.backtrack();
        };
        return m.give();
    }

    /// Make each element of the input a choice.
    fn elements(m: *Machine) Fail!void {
        const v = m.in;
        if (m.track) |t| if (!val.identical(v, t.at))
            return lib.fail("Invalid path expression near attempt to iterate through {s}", .{json.brief(v, 30)});
        if (v != .arr and v != .obj)
            return lib.fail("Cannot iterate over {s} ({s})", .{ v.typeName(), json.brief(v, 15) });
        m.push(.{ .kind = .elements, .k = m.k, .v = v, .track = m.track });
        m.k = null;
        m.in = .null;
        m.track = null;
        m.clear();
    }

    /// The key of pair `i` of an object is next. `o` is what there is of it.
    fn pair(m: *Machine, n: *const Node, i: usize, o: Value, in: Value) Fail!void {
        m.value(.{ .kind = .object_key, .next = null, .node = n, .env = Env.dup(m.env), .v = in.dup(), .w = o, .n = i });
        m.in = in;
        m.node = n.object[i][0];
    }

    /// The parts of a string before `i` are still to come, the last one first.
    fn textPart(m: *Machine, n: *const Node, from: usize, tail_: Value, in: Value) Fail!void {
        var tail = tail_;
        var i = from;
        while (i > 0) {
            i -= 1;
            switch (n.text.parts[i]) {
                .text => |t| tail = try lib.add(.text(t), tail),
                .node => |x| {
                    m.value(.{ .kind = .text, .next = null, .node = n, .env = Env.dup(m.env), .v = in.dup(), .w = tail, .n = i });
                    m.in = in;
                    m.node = x;
                    return;
                },
            }
        }
        in.drop();
        m.in = tail;
        m.node = &returning;
    }

    /// The arguments before `i` are still to come, the last one first.
    fn argument(m: *Machine, n: *const Node, i: usize, list: Value, in: Value) Fail!void {
        if (i == 0) {
            defer list.drop();
            std.mem.reverse(Value, list.arr.items.items);
            m.in = .null;
            m.in = try n.native.f(in, list.arr.items.items);
            m.node = &returning;
            return;
        }
        m.value(.{ .kind = .argument, .next = null, .node = n, .env = Env.dup(m.env), .v = in.dup(), .w = list, .n = i - 1 });
        m.in = in;
        m.node = n.native.args[i - 1];
    }

    /// Change what is at each of the paths. `x` is the value of an op=.
    fn update(m: *Machine, n: *const Node, x: Value, path: *const Node) void {
        const s = Slot.make(m.in.dup());
        const track = m.track;
        m.track = Track.make(null, .null, m.in.dup());
        m.push(.{ .kind = .updated, .k = m.k, .slot = s, .track = track });
        m.k = null;
        m.cont(.{ .kind = .update_path, .next = null, .node = n, .env = Env.dup(m.env), .slot = Slot.dup(s), .v = x });
        m.node = path;
    }

    /// Results of the attempt at `n` go on; an error there is not its business.
    fn leaveAttempt(m: *Machine, n: usize) void {
        m.choices.items[n].active = false;
        // Nothing to come back for if the body has no choices left.
        if (m.choices.items.len == n + 1) {
            m.choices.pop().?.drop();
            return;
        }
        m.push(.{ .kind = .reenter, .k = null, .n = n });
    }

    /// Hand `in` to the next continuation. True if there is something to evaluate.
    fn give(m: *Machine) (Fail || error{Done})!bool {
        // The environment of what gave the value is of no more use.
        Env.drop(m.env);
        m.env = null;
        const c = m.k.?.open();
        m.k = c.next;
        const r = m.in;
        switch (c.kind) {
            .top => return error.Done,
            .pipe => {
                m.node = c.node;
                m.env = c.env;
            },
            .field => {
                defer c.v.drop();
                return m.stepped(m.step(c.v), c.n != 0);
            },
            .keyed => {
                m.in = c.v;
                m.env = c.env;
                m.track = c.track;
                const of = c.node.index.of;
                if (of.* == .identity) {
                    defer r.drop();
                    return m.stepped(m.step(r), c.node.index.quiet);
                }
                m.cont(.{ .kind = .index, .next = null, .v = r, .n = @intFromBool(c.node.index.quiet) });
                m.node = of;
            },
            .index => {
                defer c.v.drop();
                return m.stepped(m.step(c.v), c.n != 0);
            },
            .span_from => {
                const o = c.w.obj.own();
                o.set("end", r);
                if (c.node.span.from) |from| {
                    m.cont(.{ .kind = .span_to, .next = null, .w = .{ .obj = o } });
                    m.in = c.v;
                    m.env = c.env;
                    m.node = from;
                    return true;
                }
                o.set("start", .null);
                c.v.drop();
                Env.drop(c.env);
                m.in = .{ .obj = o };
                m.node = &returning;
            },
            .span_to => {
                const o = c.w.obj.own();
                o.set("start", r);
                m.in = .{ .obj = o };
                m.node = &returning;
            },
            .iterate => {
                m.elements() catch |e| if (c.n != 0) m.clear() else return e;
                return m.backtrack();
            },
            .negate => {
                m.in = .null;
                m.track = c.track;
                m.in = try lib.negate(r);
                m.node = &returning;
            },
            .left => {
                m.cont(.{ .kind = .right, .next = null, .node = c.node, .v = r, .track = c.track });
                m.in = c.v;
                m.env = c.env;
                m.node = c.node.binary.l;
            },
            .right => {
                m.in = .null;
                m.track = c.track;
                m.in = try lib.operate(c.node.binary.op, r, c.v);
                m.node = &returning;
            },
            .both, .either => {
                defer r.drop();
                m.in = .null;
                if (r.truthy() == (c.kind == .either)) {
                    c.v.drop();
                    Env.drop(c.env);
                    m.track = c.track;
                    m.in = .from(c.kind == .either);
                    m.node = &returning;
                    return true;
                }
                m.cont(.{ .kind = .both_end, .next = null, .track = c.track });
                m.in = c.v;
                m.env = c.env;
                m.node = c.node;
            },
            .both_end => {
                m.in = .from(r.truthy());
                r.drop();
                m.track = c.track;
                m.node = &returning;
            },
            .alternative => {
                defer Slot.drop(c.slot);
                if (!r.truthy()) {
                    m.clear();
                    return m.backtrack();
                }
                c.slot.?.seen = true;
                m.leaveAttempt(c.n);
                m.node = &returning;
            },
            .condition => {
                m.node = if (r.truthy()) c.node.condition.then else c.node.condition.else_;
                r.drop();
                m.in = c.v;
                m.env = c.env;
                m.track = c.track;
            },
            .attempt => {
                m.leaveAttempt(c.n);
                m.node = &returning;
            },
            .bind => {
                const e = val.create(Env);
                e.* = .{ .up = c.env, .v = r };
                m.env = e;
                m.in = c.v;
                m.track = c.track;
                m.node = c.node;
            },
            .reduce_start, .foreach_start => {
                // The result is a value, whatever the state began as.
                const s = Slot.make(r);
                const reducing = c.kind == .reduce_start;
                if (reducing) {
                    m.push(.{ .kind = .reduced, .k = m.k, .slot = s, .track = c.track });
                    m.k = null;
                } else m.track = c.track;
                m.cont(.{ .kind = if (reducing) .reduce_item else .foreach_item, .next = null, .node = c.node, .env = Env.dup(c.env), .slot = if (reducing) Slot.dup(s) else s });
                m.in = c.v;
                m.env = c.env;
                m.node = if (reducing) c.node.reduce.source else c.node.foreach.source;
            },
            .reduce_item, .foreach_item => {
                const e = val.create(Env);
                e.* = .{ .up = c.env, .v = r };
                m.env = e;
                m.in = c.slot.?.take();
                // The way to the item, which is that of the loop's result if this is
                // the item, as in limit.
                const track = m.track;
                m.track = null;
                if (c.kind == .reduce_item) {
                    Track.drop(track);
                    m.cont(.{ .kind = .reduce_store, .next = null, .slot = c.slot });
                    m.node = c.node.reduce.body;
                } else {
                    m.cont(.{ .kind = .foreach_out, .next = null, .slot = c.slot, .track = track });
                    m.node = c.node.foreach.body;
                }
            },
            .reduce_store => {
                c.slot.?.v.drop();
                c.slot.?.v = r;
                Slot.drop(c.slot);
                m.in = .null;
                m.clear();
                return m.backtrack();
            },
            // A step takes this away before it gives anything.
            .foreach_out => unreachable,
            .foreach_store => {
                c.slot.?.v.drop();
                c.slot.?.v = r.dup();
                Slot.drop(c.slot);
                m.env = c.env;
                m.track = c.track;
                m.node = c.node;
            },
            .collect => {
                c.slot.?.v.arr.push(r);
                Slot.drop(c.slot);
                m.in = .null;
                m.clear();
                return m.backtrack();
            },
            .object_key => {
                if (r != .str) {
                    c.v.drop();
                    c.w.drop();
                    Env.drop(c.env);
                    Track.drop(c.track);
                    return lib.fail("Object keys must be strings", .{});
                }
                // Keep the key next to the object until its value comes.
                m.cont(.{ .kind = .object_value, .next = null, .node = c.node, .env = Env.dup(c.env), .v = c.v.dup(), .w = c.w, .n = c.n, .track = c.track, .slot = Slot.make(r) });
                m.in = c.v;
                m.env = c.env;
                m.node = c.node.object[c.n][1];
            },
            .object_value => {
                const o = c.w.obj.own();
                o.put(c.slot.?.v.dup().str, r);
                Slot.drop(c.slot);
                m.track = c.track;
                if (c.n + 1 == c.node.object.len) {
                    c.v.drop();
                    Env.drop(c.env);
                    m.in = .{ .obj = o };
                    m.node = &returning;
                    return true;
                }
                m.env = c.env;
                m.in = .null;
                try m.pair(c.node, c.n + 1, .{ .obj = o }, c.v);
            },
            .text => {
                m.in = .null;
                m.track = c.track;
                m.env = c.env;
                const s = lib.encode(c.node.text.format, r) catch |e| {
                    c.v.drop();
                    c.w.drop();
                    return e;
                };
                try m.textPart(c.node, c.n, try lib.add(s, c.w), c.v);
            },
            .argument => {
                const list = c.w.arr.own();
                list.push(r);
                m.in = .null;
                m.track = c.track;
                m.env = c.env;
                try m.argument(c.node, c.n, .{ .arr = list }, c.v);
            },
            .path => {
                const t = m.track.?;
                if (!val.identical(r, t.at)) {
                    Track.drop(c.track);
                    return lib.fail("Invalid path expression with result {s}", .{json.brief(r, 30)});
                }
                m.in = .{ .arr = t.path() };
                r.drop();
                Track.drop(t);
                m.track = c.track;
                m.node = &returning;
            },
            .get_path => {
                defer r.drop();
                m.in = c.v;
                m.track = c.track;
                if (r != .arr) return lib.fail("Path must be specified as an array", .{});
                if (m.track) |t| if (!val.identical(m.in, t.at))
                    return lib.fail("Invalid path expression with result {s}", .{json.brief(m.in, 30)});
                if (m.track == null) {
                    m.in = .null;
                    m.in = try lib.getPath(c.v, r.arr.items.items);
                } else for (r.arr.items.items) |k| {
                    const v = m.in;
                    m.in = .null;
                    const x: Value = if (v == .null) .null else try lib.index(v, k);
                    m.in = x;
                    m.track = Track.make(m.track, k.dup(), x.dup());
                }
                m.node = &returning;
            },
            .assign_value => {
                m.in = c.v;
                m.env = c.env;
                m.track = c.track;
                m.update(c.node, r, if (c.node.* == .assign) c.node.assign[0] else c.node.adjust.path);
            },
            .update_path => {
                const s = c.slot.?;
                const t = m.track.?;
                if (!val.identical(r, t.at)) {
                    c.v.drop();
                    Env.drop(c.env);
                    Slot.drop(s);
                    return lib.fail("Invalid path expression with result {s}", .{json.brief(r, 30)});
                }
                const p: Value = .{ .arr = t.path() };
                r.drop();
                m.in = .null;
                Track.drop(t);
                m.track = null;
                const path = p.arr.items.items;
                switch (c.node.*) {
                    .assign, .adjust => {
                        defer Slot.drop(s);
                        defer p.drop();
                        Env.drop(c.env);
                        var x = c.v;
                        if (c.node.* == .adjust) {
                            errdefer c.v.drop();
                            const old = try lib.takePath(&s.v, path);
                            x = try lib.operate(c.node.adjust.op, old, c.v.dup());
                            c.v.drop();
                        }
                        s.v = try lib.setPath(s.take(), path, x);
                        m.clear();
                        return m.backtrack();
                    },
                    else => {
                        errdefer {
                            Env.drop(c.env);
                            Slot.drop(s);
                            p.drop();
                        }
                        const old = try lib.takePath(&s.v, path);
                        m.push(.{ .kind = .unset, .k = null, .v = p, .slot = Slot.dup(s) });
                        m.cont(.{ .kind = .update_store, .next = null, .slot = s, .v = p.dup(), .n = m.choices.items.len - 1 });
                        m.in = old;
                        m.env = c.env;
                        m.node = c.node.update[1];
                    },
                }
            },
            .update_store => {
                // Only the first result counts.
                while (m.choices.items.len > c.n) m.choices.pop().?.drop();
                const s = c.slot.?;
                defer Slot.drop(s);
                defer c.v.drop();
                m.in = .null;
                s.v = try lib.setPath(s.take(), c.v.arr.items.items, r);
                m.clear();
                return m.backtrack();
            },
            .fail => {
                m.in = .null;
                return lib.raise(r);
            },
            .range => {
                const list = c.w.arr.own();
                list.push(r);
                m.in = c.v;
                const i = list.items.items.len;
                if (i < 3) {
                    m.cont(.{ .kind = .range, .next = null, .node = c.node, .env = Env.dup(c.env), .v = c.v.dup(), .w = .{ .arr = list }, .track = c.track });
                    m.env = c.env;
                    m.node = c.node.range[i];
                    return true;
                }
                defer (Value{ .arr = list }).drop();
                Env.drop(c.env);
                m.track = c.track;
                var x: [3]f64 = undefined;
                for (list.items.items, &x) |v, *y| y.* = v.number() orelse return lib.fail("Range bounds must be numeric", .{});
                m.push(.{ .kind = .range, .k = m.k, .track = m.track, .from = x[0], .to = x[1], .by = x[2] });
                m.k = null;
                m.track = null;
                m.clear();
                return m.backtrack();
            },
        }
        return true;
    }
};
