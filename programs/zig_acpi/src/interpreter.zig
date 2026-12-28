//! Runs bytecode. A table is a list of terms that is run when it is loaded, and
//! makes the names that it holds; a method is run when it is evaluated.
//!
//! There is no recursion: blocks, calls and operators that wait for their operands lie
//! on `frames`, whose length is limited. Every turn of the loop counts as a step, and
//! searching names, copying and filling memory count by their size.
//!
//! Nothing here waits. When the bytecode sleeps, `run` returns the time at which it
//! wants to be called again.
const std = @import("std");
const code = @import("code.zig");
const op = @import("op.zig");
const names = @import("namespace.zig");
const heap = @import("heap.zig");
const convert = @import("convert.zig");
const field = @import("field.zig");
const host = @import("host.zig");
const Table = @import("table.zig").Table;
const HEADER = @import("table.zig").HEADER;
const Memory = @import("memory.zig").Memory;
const Value = heap.Value;
const Ref = heap.Ref;
const Name = code.Name;
const Node = names.Node;

pub const Limits = struct {
    /// Bytes that may be out at one time, the copies of the tables included.
    memory: usize = 16 << 20,
    names: usize = 1 << 16,
    /// Blocks, calls and operators inside each other.
    depth: usize = 1024,
    /// For one table, or one evaluation.
    steps: u64 = 10_000_000,
    /// Of one buffer in bytes, or one package in elements.
    size: usize = 1 << 20,
    /// What one evaluation may sleep in all.
    wait_ns: u64 = 60 * std.time.ns_per_s,
};
pub const Error = code.Error || names.Error || convert.Error || field.Error || @import("table.zig").Error || error{
    TooDeep,
    TooBig,
    /// No operator has this number, or it cannot stand here.
    BadOperator,
    DivideByZero,
    OutsidePackage,
    /// A number that the operator does not take.
    BadValue,
    /// It gives no value, and one is wanted.
    NoValue,
    /// Read before anything was put there.
    Uninitialized,
    /// References that lead back to each other.
    Circular,
    /// A mutex taken or given back out of order.
    BadLock,
    /// Given back, and not taken before.
    NotHeld,
    /// It would wait for something that cannot come.
    WaitsForever,
    /// It wants to sleep, where nobody can call again.
    Waits,
    NoClock,
    /// The bytecode's own Fatal.
    Fatal,
};
/// Something in a table that was left out.
pub const Named = struct { number: u64, name: []const u8 };
pub const Problem = struct { why: Error, table: usize, at: usize };
pub const Outcome = union(enum) {
    /// The value is the caller's: `Interpreter.drop`.
    done: Value,
    /// Call `run` again at this time, by the host's clock.
    again: u64,
};

const Arg = union(enum) { none, number: u64, name: Name, value: Value, nowhere, debug };
const Block = struct {
    kind: enum { plain, taken, loop } = .plain,
    scope: *Node,
    /// Of a loop: where its operator stands.
    start: usize = 0,
    end: usize,
    outer_end: usize,
};
const Pending = struct {
    op: op.Op,
    args: [7]Arg = @splat(.none),
    n: u8 = 0,
    start: usize,
    outer_end: usize,
    /// It has a length of its own, so what follows it can be found.
    sized: bool = false,
    /// Of DerefOf: the place is wanted, not what lies there.
    as_place: bool = false,
    scope: *Node,
    callee: ?*Node = null,
    /// Of a package: how many elements are there.
    filled: ?usize = null,

    fn value(p: *const Pending, i: usize) Value {
        return p.args[i].value;
    }
    fn number(p: *const Pending, i: usize) u64 {
        return p.args[i].number;
    }
    fn name(p: *const Pending, i: usize) Name {
        return p.args[i].name;
    }
};
const Call = struct {
    node: *Node,
    locals: *heap.Locals,
    back: code.Reader,
    /// The names that it has made; they go when it ends.
    made: ?*Node = null,
    outer: ?usize,
    /// Of a serialized one. What another has taken stays taken when it ends.
    sync_before: ?u4,
};
const Frame = union(enum) { block: Block, pending: Pending, call: Call };
const Store = enum {
    /// Made into the kind of what is there.
    store,
    /// Takes the place of what is of another kind.
    fixed,
    /// Takes the place of any data.
    direct,
    /// CopyObject: of a method, too.
    copy,
};

pub const Interpreter = struct {
    memory: *Memory,
    heap: *heap.Heap,
    gpa: std.mem.Allocator,
    limits: Limits,
    host: host.Host,
    space: names.Namespace,
    tables: std.ArrayList([]u8) = .empty,
    /// Numbers have 64 bits; 32, if there is a DSDT and it is of revision 1.
    wide: bool = true,

    frames: std.ArrayList(Frame) = .empty,
    r: code.Reader = .{ .code = &.{}, .end = 0 },
    /// The innermost call's frame.
    current: ?usize = null,
    loading: bool = false,
    /// A statement failed: the frame it began with. What is left of it is read and not run.
    passing: ?usize = null,
    /// What failed, for `on_error`.
    why: Error = error.Fatal,
    /// As ACPICA's acpiexec does it: an error does not end the evaluation, but calls the
    /// table's method \_ERR with this number and name. For running ACPICA's tests.
    on_error: ?*const fn (*const Interpreter, Error) Named = null,
    touch: host.Touch = .nothing,
    result: Value = .none,
    steps: u64 = 0,
    until: ?u64 = null,
    waited: u64 = 0,
    sync: u4 = 0,
    held: std.ArrayList(*Node) = .empty,
    /// Where the last evaluation failed: the method, and how far into its code.
    failed: At = .{},
    problems: [16]Problem = undefined,
    /// All of them; the first are in `problems`.
    problem_count: usize = 0,

    pub fn init(child: std.mem.Allocator, limits: Limits, with: host.Host) Error!Interpreter {
        const memory = try child.create(Memory);
        errdefer child.destroy(memory);
        memory.* = .{ .child = child, .limit = limits.memory };
        const gpa = memory.allocator();
        const all = try gpa.create(heap.Heap);
        all.* = .{ .gpa = gpa };
        errdefer {
            all.deinit();
            gpa.destroy(all);
        }
        var i: Interpreter = .{ .memory = memory, .heap = all, .gpa = gpa, .limits = limits, .host = with, .space = try .init(all, limits.names) };
        const root = i.space.root;
        for ([_][4]u8{ "_GPE".*, "_PR_".*, "_SB_".*, "_SI_".*, "_TZ_".* }) |n| _ = try i.space.add(root, n, .scope);
        _ = try i.space.add(root, "_REV".*, .{ .data = .{ .integer = 2 } });
        _ = try i.space.add(root, "_OS_".*, .{ .data = .{ .string = try all.copyBytes("Microsoft Windows NT") } });
        _ = try i.space.add(root, "_GL_".*, .{ .mutex = .{ .level = 0 } });
        _ = try i.space.add(root, "_OSI".*, .native);
        return i;
    }
    pub fn deinit(i: *Interpreter) void {
        // Every value lies on the heap's list, so nothing has to be taken apart first.
        i.heap.deinit();
        i.gpa.destroy(i.heap);
        for (i.tables.items) |t| i.gpa.free(t);
        i.tables.deinit(i.gpa);
        i.frames.deinit(i.gpa);
        i.held.deinit(i.gpa);
        i.memory.child.destroy(i.memory);
        i.* = undefined;
    }
    pub fn drop(i: *Interpreter, v: Value) void {
        i.heap.drop(v);
    }

    // ---- From outside ----

    /// Take a table in; the DSDT comes first. The bytes are copied. An error says that
    /// it was refused, or that a limit stopped it half way: what it had made by then stays.
    /// A broken term is left out and noted in `problems`.
    pub fn load(i: *Interpreter, bytes: []const u8, touch: host.Touch) Error!void {
        if (i.frames.items.len != 0) return error.Busy;
        const t: Table = try .parse(bytes);
        try i.tables.ensureUnusedCapacity(i.gpa, 1);
        const own = try i.gpa.dupe(u8, t.bytes);
        if (std.mem.eql(u8, &t.signature, "DSDT")) i.wide = t.revision >= 2;
        i.tables.appendAssumeCapacity(own);
        i.start(touch);
        i.loading = true;
        i.r = .init(own[HEADER..]);
        try i.push(.{ .block = .{ .scope = i.space.root, .end = i.r.end, .outer_end = i.r.end } });
        switch (try i.run()) {
            .done => |v| i.drop(v),
            .again => {
                i.stop();
                return error.Waits;
            },
        }
    }
    /// Begin to evaluate a name; `run` goes on with it. The arguments stay the caller's.
    pub fn begin(i: *Interpreter, node: *Node, arguments: []const Value, touch: host.Touch) Error!void {
        if (i.frames.items.len != 0) return error.Busy;
        i.start(touch);
        const n = node.real();
        if (n.object != .method) {
            i.result = try i.valueOf(n);
            return;
        }
        if (arguments.len != n.object.method.arguments) return error.WrongKind;
        errdefer i.stop();
        const own = try i.heap.locals();
        for (arguments, 8..) |a, k| own.items[k] = a.share();
        i.r = .init(&.{});
        try i.call(n, own);
    }
    /// Go on with what was begun, until it ends, fails or sleeps.
    pub fn run(i: *Interpreter) Error!Outcome {
        errdefer i.stop();
        while (i.frames.items.len != 0) {
            if (i.until) |t| {
                if ((try i.now()) < t) return .{ .again = t };
                i.until = null;
            }
            i.steps += 1;
            if (i.steps +| i.space.looked / 16 > i.limits.steps) {
                i.failed = i.here();
                return error.TooLong;
            }
            i.step() catch |e| {
                i.failed = i.here();
                if (i.loading) try i.leaveOut(e) else if (i.handler() != null) try i.recover(e) else return e;
            };
        }
        const v = i.result;
        i.result = .none;
        i.stop();
        return .{ .done = v };
    }
    const At = struct { method: [4]u8 = "____".*, at: usize = 0 };
    fn here(i: *const Interpreter) At {
        return .{ .method = if (i.current) |c| i.frames.items[c].call.node.name else "____".*, .at = i.r.at };
    }
    /// All at once, for what does not sleep.
    pub fn evaluate(i: *Interpreter, node: *Node, arguments: []const Value, touch: host.Touch) Error!Value {
        try i.begin(node, arguments, touch);
        switch (try i.run()) {
            .done => |v| return v,
            .again => {
                i.stop();
                return error.Waits;
            },
        }
    }
    /// Give up what was begun.
    pub fn stop(i: *Interpreter) void {
        while (i.frames.pop()) |f| {
            var x = f;
            switch (x) {
                .pending => |*p| i.forget(p),
                .call => |*c| i.leave(c),
                .block => {},
            }
        }
        while (i.held.pop()) |n| {
            if (n.object == .mutex) n.object.mutex.held = 0;
            i.heap.release(&n.head);
        }
        i.sync = 0;
        i.until = null;
        i.passing = null;
        i.loading = false;
        i.drop(i.result);
        i.result = .none;
    }
    fn start(i: *Interpreter, touch: host.Touch) void {
        i.steps = 0;
        i.space.looked = 0;
        i.waited = 0;
        i.touch = touch;
        i.current = null;
    }
    fn now(i: *Interpreter) Error!u64 {
        return (i.host.now orelse return error.NoClock)(i.host.ctx);
    }

    // ---- The loop ----

    fn top(i: *Interpreter) *Frame {
        return &i.frames.items[i.frames.items.len - 1];
    }
    fn push(i: *Interpreter, f: Frame) Error!void {
        if (i.frames.items.len >= i.limits.depth) return error.TooDeep;
        try i.frames.append(i.gpa, f);
    }
    fn forget(i: *Interpreter, p: *Pending) void {
        for (&p.args) |*a| {
            if (a.* == .value) i.drop(a.value);
            a.* = .none;
        }
        if (p.callee) |n| i.heap.release(&n.head);
        p.callee = null;
    }
    fn step(i: *Interpreter) Error!void {
        switch (i.top().*) {
            .block => |*b| {
                if (i.r.at < i.r.end) return i.term(b.scope);
                const was = b.*;
                _ = i.frames.pop();
                i.r.end = was.outer_end;
                switch (was.kind) {
                    .plain => {},
                    .taken => try i.passElse(),
                    .loop => i.r.at = was.start,
                }
            },
            .pending => |*p| {
                if (p.filled != null) return if (i.passing != null) i.passOver() else i.element(p);
                if (p.n < p.op.args.len) return i.argument(p);
                if (i.passing != null) return i.passOver();
                try i.execute(p);
            },
            // Its end was reached without a Return.
            .call => return i.endCall(null),
        }
    }
    /// Begin the term that stands here.
    fn term(i: *Interpreter, scope: *Node) Error!void {
        const from = i.r.at;
        const b = try i.r.peek();
        if (code.startsName(b)) {
            const name = try i.r.name();
            const n = (i.space.find(scope, name) catch |e| return if (i.passing != null) i.give(.none) else e).real();
            const o = switch (n.object) {
                .method => |m| op.call(m.arguments),
                .native => op.OSI,
                else => return i.give(if (i.passing != null) .none else try i.valueOf(n)),
            };
            try i.push(.{ .pending = .{ .op = o, .start = from, .outer_end = i.r.end, .scope = scope, .callee = n } });
            n.head.users += 1;
            return;
        }
        i.r.at += 1;
        const o = (if (b == op.EXTENDED) op.findExtended(try i.r.int(u8)) else op.find(b)) orelse return error.BadOperator;
        try i.push(.{ .pending = .{ .op = o, .start = from, .outer_end = i.r.end, .scope = scope } });
    }
    fn argument(i: *Interpreter, p: *Pending) Error!void {
        p.args[p.n] = switch (p.op.args[p.n]) {
            .package => {
                i.r.end = try i.r.package();
                p.sized = true;
                p.n += 1;
                return;
            },
            .name => .{ .name = try i.r.name() },
            .byte => .{ .number = try i.r.int(u8) },
            .word => .{ .number = try i.r.int(u16) },
            .dword => .{ .number = try i.r.int(u32) },
            .term => return i.term(p.scope),
            .super, .target => |kind| try i.place(p, kind == .target) orelse return,
        };
        p.n += 1;
    }
    /// What is meant by the term that stands here; null, if that must be worked out first.
    fn place(i: *Interpreter, p: *Pending, may_be_nowhere: bool) Error!?Arg {
        const b = try i.r.peek();
        if (code.startsName(b)) {
            const name = try i.r.name();
            const n = i.space.find(p.scope, name) catch |e| {
                if (i.passing != null or (p.op.what == .exists and e == error.NotFound)) return .nowhere;
                return e;
            };
            return .{ .value = (Value{ .ref = .{ .node = n.real() } }).share() };
        }
        switch (b) {
            // Storing to a constant does nothing.
            0x00, 0x01, 0xFF => {
                if (!may_be_nowhere and i.passing == null) return error.WrongKind;
                i.r.at += 1;
                return .nowhere;
            },
            0x60...0x6E => {
                i.r.at += 1;
                const own = try i.locals();
                return .{ .value = (Value{ .ref = .{ .local = .{ .in = own, .at = b - 0x60 } } }).share() };
            },
            op.EXTENDED => {
                i.r.at += 1;
                if (try i.r.int(u8) != 0x31) return error.WrongKind;
                return .debug;
            },
            0x71, 0x83, 0x88 => {
                try i.term(p.scope);
                i.top().pending.as_place = true;
                return null;
            },
            else => return error.WrongKind,
        }
    }
    fn locals(i: *Interpreter) Error!*heap.Locals {
        return i.frames.items[i.current orelse return error.BadOperator].call.locals;
    }
    /// A value goes to who waits for it. In a block nobody does.
    fn give(i: *Interpreter, v: Value) Error!void {
        switch (i.top().*) {
            .block => i.drop(v),
            .call => unreachable,
            .pending => |*p| if (p.filled) |n| {
                const items = p.args[0].value.package.items;
                // More than it said: nobody can ask for them.
                if (n < items.len) items[n] = v else i.drop(v);
                p.filled = n + 1;
            } else {
                p.args[p.n] = .{ .value = v };
                p.n += 1;
            },
        }
    }
    /// The operator on top is done.
    fn finish(i: *Interpreter, v: ?Value) Error!void {
        var p = i.frames.pop().?.pending;
        i.forget(&p);
        i.r.end = p.outer_end;
        if (v) |x| return i.give(x);
        if (i.top().* == .pending) return error.NoValue;
    }
    /// It is done, and what follows inside its length is run.
    fn enter(i: *Interpreter, scope: *Node, kind: @FieldType(Block, "kind")) Error!void {
        const p = &i.top().pending;
        if (i.frames.items.len > 1 and i.frames.items[i.frames.items.len - 2] == .pending) return error.NoValue;
        const b: Block = .{ .kind = kind, .scope = scope, .start = p.start, .end = i.r.end, .outer_end = p.outer_end };
        i.forget(p);
        i.top().* = .{ .block = b };
    }
    /// The Else that stands here, if one does.
    fn passElse(i: *Interpreter) Error!void {
        if (i.r.at >= i.r.end or i.r.code[i.r.at] != 0xA1) return;
        i.r.at += 1;
        i.r.at = try i.r.package();
    }
    fn handler(i: *Interpreter) ?*Node {
        if (i.on_error == null) return null;
        const n = i.space.find(i.space.root, .{ .from_root = true, .segments = "_ERR" }) catch return null;
        if (n.object != .method or n.object.method.arguments != 3) return null;
        // Its own errors are errors.
        for (i.frames.items) |f| if (f == .call and f.call.node == n) return null;
        return n;
    }
    /// After an error in a table: the statement that failed is left out, and the methods
    /// that it called end.
    fn leaveOut(i: *Interpreter, why: Error) Error!void {
        if (i.problem_count < i.problems.len) i.problems[i.problem_count] = .{ .why = why, .table = i.tables.items.len - 1, .at = i.r.at };
        i.problem_count += 1;
        if (i.handler() == null) while (i.current != null) {
            var f = i.frames.pop().?;
            switch (f) {
                .pending => |*p| i.forget(p),
                .call => |*c| i.leave(c),
                .block => {},
            }
            // The call itself gives nothing.
            if (i.current == null) return i.afterFailure(why, false);
        };
        return i.recover(why);
    }
    fn recover(i: *Interpreter, why: Error) Error!void {
        switch (why) {
            error.OutOfMemory, error.TooMany, error.TooDeep, error.TooLong => return why,
            else => {},
        }
        return i.afterFailure(why, switch (why) {
            error.Truncated, error.BadLength, error.BadName, error.BadOperator => true,
            else => false,
        });
    }
    /// Go on behind the statement that failed. If the code itself is `broken`, that is
    /// behind the innermost thing around it whose length is known.
    fn afterFailure(i: *Interpreter, why: Error, broken: bool) Error!void {
        i.why = why;
        i.passing = null;
        // The frame that the statement began with.
        var first = i.frames.items.len;
        while (first > 0 and i.frames.items[first - 1] == .pending) first -= 1;
        if (broken) {
            var next = i.r.end;
            while (i.frames.items.len > first) {
                var p = i.frames.pop().?.pending;
                next = if (p.sized) i.r.end else p.outer_end;
                i.forget(&p);
                i.r.end = p.outer_end;
            }
            i.r.at = next;
            return i.passed();
        }
        if (first == i.frames.items.len) return i.passed();
        i.passing = first;
        const p = &i.top().pending;
        if (p.filled == null and p.n < p.op.args.len) return i.give(.none);
    }
    /// The operator on top is read to its end, and gives nothing.
    fn passOver(i: *Interpreter) Error!void {
        var p = i.frames.pop().?.pending;
        i.forget(&p);
        if (p.sized) i.r.at = i.r.end else switch (p.op.what) {
            .byte => _ = try i.r.int(u8),
            .word => _ = try i.r.int(u16),
            .dword => _ = try i.r.int(u32),
            .qword => _ = try i.r.int(u64),
            .string => _ = try i.r.string(),
            else => {},
        }
        i.r.end = p.outer_end;
        if (i.frames.items.len > i.passing.?) {
            const up = &i.top().pending;
            if (up.filled == null) return i.give(.none);
            return;
        }
        i.passing = null;
        if (p.op.what == .if_) try i.passElse();
        return i.passed();
    }
    fn passed(i: *Interpreter) Error!void {
        const n = i.handler() orelse return;
        const own = try i.heap.locals();
        const e = i.on_error.?(i, i.why);
        own.items[8] = .{ .integer = e.number };
        own.items[9] = .{ .string = i.heap.copyBytes(e.name) catch |x| {
            i.heap.release(&own.head);
            return x;
        } };
        own.items[10] = .{ .integer = 1 };
        return i.call(n, own);
    }

    // ---- Methods ----

    /// Takes the locals over.
    fn call(i: *Interpreter, n: *Node, with: *heap.Locals) Error!void {
        const m = n.object.method;
        const before = i.sync;
        {
            errdefer i.heap.release(&with.head);
            if (m.serialized and m.sync < i.sync) return error.BadLock;
            try i.push(.{ .call = .{ .node = n, .locals = with, .back = i.r, .outer = i.current, .sync_before = if (m.serialized) before else null } });
        }
        n.head.users += 1;
        i.current = i.frames.items.len - 1;
        if (m.serialized) i.sync = m.sync;
        i.r = .init(m.code);
        try i.push(.{ .block = .{ .scope = n, .end = m.code.len, .outer_end = m.code.len } });
    }
    fn leave(i: *Interpreter, c: *Call) void {
        i.r = c.back;
        i.current = c.outer;
        if (c.sync_before) |x| i.sync = x;
        while (c.made) |n| {
            c.made = n.made;
            n.made = null;
            if (!n.gone) i.space.remove(n);
            i.heap.release(&n.head);
        }
        i.heap.release(&c.locals.head);
        i.heap.release(&c.node.head);
    }
    /// The innermost call ends; the value is given on.
    fn endCall(i: *Interpreter, v: ?Value) Error!void {
        while (true) {
            var f = i.frames.pop().?;
            switch (f) {
                .pending => |*p| i.forget(p),
                .block => {},
                .call => |*c| {
                    i.leave(c);
                    break;
                },
            }
        }
        if (i.frames.items.len == 0) {
            i.result = v orelse .none;
            return;
        }
        if (v) |x| return i.give(x);
        if (i.top().* == .pending) return error.NoValue;
    }

    // ---- Values ----

    fn put(i: *Interpreter, p: *const Pending, k: usize, object: names.Object) Error!*Node {
        const n = i.space.put(p.scope, p.name(k), object.share()) catch |e| {
            i.heap.dropObject(object);
            return e;
        };
        if (i.current) |c| {
            const at = &i.frames.items[c].call.made;
            n.head.users += 1;
            n.made = at.*;
            at.* = n;
        }
        return n;
    }
    fn int(i: *Interpreter, p: *const Pending, k: usize) Error!u64 {
        return convert.toInteger(p.value(k), i.wide, false);
    }
    fn cut(i: *const Interpreter, x: u64) u64 {
        return convert.cut(x, i.wide);
    }
    fn copyOf(i: *Interpreter, v: Value) Error!Value {
        return i.heap.copy(v, &i.steps, i.limits.steps);
    }
    fn access(i: *Interpreter) field.Access {
        return .{ .host = &i.host, .touch = i.touch, .steps = &i.steps, .most = i.limits.steps };
    }
    /// It is read as a buffer, not as a number.
    fn isWide(i: *const Interpreter, f: *const names.Field) bool {
        return f.as_buffer or (f.len + 7) / 8 > convert.width(i.wide);
    }
    fn readField(i: *Interpreter, f: *const names.Field) Error!Value {
        const n = (f.len + 7) / 8;
        if (n > i.limits.size) return error.TooBig;
        if (i.isWide(f)) {
            const b = try i.heap.bytes(@intCast(n));
            errdefer i.heap.release(&b.head);
            try i.access().move(.read, f, b.data);
            return .{ .buffer = b };
        }
        var raw: [8]u8 = @splat(0);
        try i.access().move(.read, f, raw[0..@intCast(n)]);
        return .{ .integer = std.mem.readInt(u64, &raw, .little) };
    }
    fn writeField(i: *Interpreter, f: *const names.Field, v: Value) Error!void {
        var raw: [8]u8 = undefined;
        switch (v) {
            .integer => |x| {
                std.mem.writeInt(u64, &raw, x, .little);
                try i.access().move(.write, f, &raw);
            },
            .string, .buffer => |b| if (f.in == .buffer and f.in.buffer == b) {
                const own = try i.gpa.dupe(u8, b.data);
                defer i.gpa.free(own);
                try i.access().move(.write, f, own);
            } else try i.access().move(.write, f, b.data),
            else => return error.WrongKind,
        }
    }
    /// What a name stands for, as an operand; the caller's.
    fn valueOf(i: *Interpreter, n: *Node) Error!Value {
        return switch (n.object) {
            .data => |v| if (v == .none) error.Uninitialized else v.share(),
            .field => |*f| i.readField(f),
            else => (Value{ .ref = .{ .node = n } }).share(),
        };
    }
    /// An element of a package: a name in it is looked up when it is asked for.
    pub fn elementOf(i: *Interpreter, v: Value) Error!Value {
        return switch (v) {
            .none => error.Uninitialized,
            .name => |x| i.valueOf((try i.space.find(x.from, x.name)).real()),
            else => v.share(),
        };
    }
    fn behind(i: *Interpreter, r: Ref) Error!Value {
        return switch (r) {
            .node => |n| i.valueOf(n),
            .item => |x| i.elementOf(x.in.items[x.at]),
            .byte => |x| .{ .integer = x.in.data[x.at] },
            .local => |x| if (x.in.items[x.at] == .none) error.Uninitialized else x.in.items[x.at].share(),
        };
    }
    const Base = union(enum) {
        value: Value,
        node: *Node,
        byte,
        /// In a package: what would be read from it is meant.
        element: *const names.Field,
    };
    /// Past all references to what is there in the end, without reading a field. Borrowed.
    fn base(i: *Interpreter, from: Ref) Error!Base {
        var r = from;
        for (0..32) |_| {
            const v = switch (r) {
                .byte => return .byte,
                .node => |n| if (n.object == .data) n.object.data else return .{ .node = n },
                .item => |x| x.in.items[x.at],
                .local => |x| x.in.items[x.at],
            };
            r = switch (v) {
                .ref => |next| next,
                .name => |x| blk: {
                    const n = (try i.space.find(x.from, x.name)).real();
                    if (n.object == .field) return .{ .element = &n.object.field };
                    break :blk .{ .node = n };
                },
                else => return .{ .value = v },
            };
        }
        return error.Circular;
    }
    fn nodeOf(i: *Interpreter, p: *const Pending, k: usize) Error!*Node {
        const v = switch (p.args[k]) {
            .value => |v| v,
            else => return error.WrongKind,
        };
        if (v != .ref) return error.WrongKind;
        return switch (try i.base(v.ref)) {
            .node => |n| n,
            else => error.WrongKind,
        };
    }
    fn storeAt(i: *Interpreter, p: *const Pending, k: usize, v: Value, how: Store) Error!void {
        switch (p.args[k]) {
            .nowhere => {},
            .debug => if (i.host.debug) |f| f(i.host.ctx, v),
            .value => |to| {
                if (to != .ref) return error.WrongKind;
                try i.store(to.ref, v, how);
            },
            else => unreachable,
        }
    }
    /// The value stays the caller's.
    fn store(i: *Interpreter, to: Ref, v: Value, how: Store) Error!void {
        switch (to) {
            .local => |x| {
                const slot = &x.in.items[x.at];
                // An argument that is a reference: what it refers to is meant.
                if (to.isArgument() and !x.referred and slot.* == .ref) switch (slot.ref) {
                    .node => |n| switch (n.object) {
                        .data, .field, .method => return i.storeNode(n, v, if (how == .copy) .copy else .direct),
                        // A device or an event was handed over itself: only the argument is written.
                        else => {},
                    },
                    .local => |y| return i.replace(&y.in.items[y.at], v),
                    else => {},
                };
                return i.replace(slot, v);
            },
            .item => |x| return i.replace(&x.in.items[x.at], v),
            .byte => |x| x.in.data[x.at] = switch (v) {
                .integer => |n| @truncate(n),
                .string => |s| if (s.data.len == 0) 0 else s.data[0],
                .buffer => |b| if (b.data.len == 0) return error.OutOfRange else b.data[0],
                else => return error.WrongKind,
            },
            .node => |n| return i.storeNode(n, v, how),
        }
    }
    fn replace(i: *Interpreter, slot: *Value, v: Value) Error!void {
        const new = try i.copyOf(v);
        const old = slot.*;
        slot.* = new;
        i.drop(old);
    }
    fn storeNode(i: *Interpreter, n: *Node, v: Value, how: Store) Error!void {
        switch (n.object) {
            .field => |*f| return i.writeField(f, v),
            .data => {},
            // CopyObject onto a region, a mutex or a device is refused: others hold on to them.
            .method => {
                if (how != .copy) return error.WrongKind;
                n.object = .{ .data = try i.copyOf(v) };
                return;
            },
            else => return error.WrongKind,
        }
        const slot = &n.object.data;
        if (how == .copy or slot.* == .none or slot.* == .ref) return i.replace(slot, v);
        if (slot.* == .package) return if (v == .package) i.replace(slot, v) else error.WrongKind;
        if (how == .direct or (how == .fixed and std.meta.activeTag(slot.*) != std.meta.activeTag(v))) return i.replace(slot, v);
        const new = switch (slot.*) {
            .integer => if (convert.toInteger(v, i.wide, false)) |x| Value{ .integer = x } else |e| e,
            .string => convert.toString(i.heap, v, i.wide, .implicit),
            else => convert.toBuffer(i.heap, v, i.wide),
        } catch |e| switch (e) {
            // What cannot be made into it takes its place.
            error.WrongKind => return i.replace(slot, v),
            else => return e,
        };
        if (slot.* == .buffer and slot.buffer.data.len != 0) {
            // A buffer keeps its length, and those who refer to it.
            const to = slot.buffer.data;
            const len = @min(to.len, new.buffer.data.len);
            @memcpy(to[0..len], new.buffer.data[0..len]);
            @memset(to[len..], 0);
            i.drop(new);
            return;
        }
        i.drop(slot.*);
        slot.* = new;
    }

    // ---- The operators ----

    /// Store it, and give it on. Takes the value over.
    fn answer(i: *Interpreter, p: *Pending, k: usize, v: Value, how: Store) Error!void {
        i.storeAt(p, k, v, how) catch |e| {
            i.drop(v);
            return e;
        };
        return i.finish(v);
    }
    fn number(i: *Interpreter, x: u64) Error!void {
        return i.finish(.{ .integer = i.cut(x) });
    }
    fn truth(i: *Interpreter, x: bool) Error!void {
        return i.number(if (x) ~@as(u64, 0) else 0);
    }
    fn sleep(i: *Interpreter, ns: u64) Error!void {
        i.waited +|= ns;
        if (i.waited > i.limits.wait_ns) return error.TooLong;
        i.until = (try i.now()) +| ns;
    }
    /// An operand that refers to an element of a package stands for the element, where a value is
    /// calculated with. Tables rely on it; the specification asks for DerefOf.
    fn operands(i: *Interpreter, p: *Pending) Error!void {
        switch (p.op.what) {
            .store, .copy, .return_, .call, .name, .deref_of => return,
            else => {},
        }
        for (p.op.args, p.args[0..p.op.args.len]) |kind, *a| {
            if (kind != .term or a.* != .value or a.value != .ref or a.value.ref != .item) continue;
            const x = a.value.ref.item;
            const v = try i.elementOf(x.in.items[x.at]);
            i.drop(a.value);
            a.* = .{ .value = v };
        }
    }
    fn execute(i: *Interpreter, p: *Pending) Error!void {
        try i.operands(p);
        switch (p.op.what) {
            .zero => return i.number(0),
            .one => return i.number(1),
            .ones => return i.number(~@as(u64, 0)),
            .byte => return i.number(try i.r.int(u8)),
            .word => return i.number(try i.r.int(u16)),
            .dword => return i.number(try i.r.int(u32)),
            .qword => return i.number(try i.r.int(u64)),
            .revision => return i.number(i.host.version),
            .string => {
                const s = try i.r.string();
                i.steps += s.len / 64;
                return i.finish(.{ .string = try i.heap.copyBytes(s) });
            },
            .buffer => {
                const says = try i.int(p, 1);
                const from = try i.r.take(i.r.end - i.r.at);
                if (says > i.limits.size) return error.TooBig;
                const len = @max(from.len, @as(usize, @intCast(says)));
                i.steps += len / 64;
                const b = try i.heap.bytes(len);
                @memcpy(b.data[0..from.len], from);
                return i.finish(.{ .buffer = b });
            },
            .package, .package_sized => {
                const says = if (p.op.what == .package) p.number(1) else try i.int(p, 1);
                if (says > i.limits.size) return error.TooBig;
                i.steps += says / 4;
                const v: Value = .{ .package = try i.heap.package(@intCast(says)) };
                i.forget(p);
                p.args[0] = .{ .value = v };
                p.filled = 0;
            },
            .name => {
                // A name has its value for itself.
                const own = try i.copyOf(p.value(1));
                defer i.drop(own);
                _ = try i.put(p, 0, .{ .data = own });
                return i.finish(null);
            },
            .alias => {
                _ = try i.put(p, 1, .{ .alias = (try i.space.find(p.scope, p.name(0))).real() });
                return i.finish(null);
            },
            // It promises that another table has the name.
            .external => return i.finish(null),
            .scope => {
                const n = (try i.space.find(p.scope, p.name(1))).real();
                if (!n.object.holds()) return error.NotAScope;
                return i.enter(n, .plain);
            },
            .device => return i.enter(try i.put(p, 1, .device), .plain),
            .thermal => return i.enter(try i.put(p, 1, .thermal), .plain),
            .processor => return i.enter(try i.put(p, 1, .{ .processor = .{ .id = @intCast(p.number(2)), .address = @intCast(p.number(3)), .length = @intCast(p.number(4)) } }), .plain),
            .power => return i.enter(try i.put(p, 1, .{ .power = .{ .level = @intCast(p.number(2)), .order = @intCast(p.number(3)) } }), .plain),
            .method => {
                const flags = p.number(2);
                const body = try i.r.take(i.r.end - i.r.at);
                _ = try i.put(p, 1, .{ .method = .{
                    .code = body,
                    .arguments = @intCast(flags & 7),
                    .serialized = flags & 8 != 0,
                    .sync = @intCast(flags >> 4),
                } });
                return i.finish(null);
            },
            .mutex => {
                _ = try i.put(p, 0, .{ .mutex = .{ .level = @intCast(p.number(1) & 15) } });
                return i.finish(null);
            },
            .event => {
                _ = try i.put(p, 0, .{ .event = 0 });
                return i.finish(null);
            },
            .region => {
                _ = try i.put(p, 0, .{ .region = .{ .space = @intCast(p.number(1)), .address = try i.int(p, 2), .length = try i.int(p, 3) } });
                return i.finish(null);
            },
            .table_region => {
                var id: [3][]const u8 = undefined;
                for (&id, 1..) |*s, k| s.* = switch (p.value(k)) {
                    .string => |b| b.data,
                    else => return error.WrongKind,
                };
                const t = try i.tableOf(id[0], id[1], id[2]);
                _ = try i.put(p, 0, .{ .region = .{ .space = 0, .address = 0, .length = t.len, .table = t } });
                return i.finish(null);
            },
            .field, .index_field, .bank_field => {
                try i.fields(p);
                return i.finish(null);
            },
            .bits_of, .bit_of, .byte_of, .word_of, .dword_of, .qword_of => |what| {
                const from = p.value(0);
                if (from != .buffer) return error.WrongKind;
                const len: u64 = switch (what) {
                    .bits_of => try i.int(p, 2),
                    .bit_of => 1,
                    .byte_of => 8,
                    .word_of => 16,
                    .dword_of => 32,
                    else => 64,
                };
                const all = @as(u64, from.buffer.data.len) * 8;
                const at = if (what == .bits_of or what == .bit_of) try i.int(p, 1) else try i.int(p, 1) *| 8;
                if (len == 0 or at > all or len > all - at) return error.OutOfRange;
                _ = try i.put(p, p.op.args.len - 1, .{ .field = .{
                    .in = .{ .buffer = from.buffer },
                    .at = at,
                    .len = len,
                    .access = .{ .width = 1, .lock = false, .update = 0 },
                    .as_buffer = what == .bits_of,
                } });
                return i.finish(null);
            },
            .store => return i.answer(p, 1, p.value(0).share(), .store),
            .copy => return i.answer(p, 1, p.value(0).share(), .copy),
            .divide => {
                const a = try i.int(p, 0);
                const b = try i.int(p, 1);
                if (b == 0) return error.DivideByZero;
                try i.storeAt(p, 2, .{ .integer = a % b }, .store);
                return i.answer(p, 3, .{ .integer = a / b }, .store);
            },
            .add, .subtract, .multiply, .modulo, .shift_left, .shift_right, .bit_and, .nand, .bit_or, .nor, .xor => |what| {
                const x = i.cut(try binary(what, try i.int(p, 0), try i.int(p, 1), i.wide));
                return i.answer(p, 2, .{ .integer = x }, .store);
            },
            .not => return i.answer(p, 1, .{ .integer = i.cut(~try i.int(p, 0)) }, .store),
            .increment, .decrement => |what| {
                const to = p.args[0];
                if (to != .value or to.value != .ref) return error.WrongKind;
                const old = try i.behind(to.value.ref);
                defer i.drop(old);
                const x = try convert.toInteger(old, i.wide, false);
                return i.answer(p, 0, .{ .integer = i.cut(if (what == .increment) x +% 1 else x -% 1) }, .store);
            },
            .first_left => {
                const x = try i.int(p, 0);
                return i.answer(p, 1, .{ .integer = 64 - @clz(x) }, .store);
            },
            .first_right => {
                const x = try i.int(p, 0);
                return i.answer(p, 1, .{ .integer = if (x == 0) 0 else @ctz(x) + 1 }, .store);
            },
            .from_bcd => return i.answer(p, 1, .{ .integer = i.cut(try convert.fromBcd(try i.int(p, 0))) }, .fixed),
            .to_bcd => return i.answer(p, 1, .{ .integer = try convert.toBcd(try i.int(p, 0), i.wide) }, .fixed),
            .logical_and => return i.truth(try i.int(p, 0) != 0 and try i.int(p, 1) != 0),
            .logical_or => return i.truth(try i.int(p, 0) != 0 or try i.int(p, 1) != 0),
            .logical_not => return i.truth(try i.int(p, 0) == 0),
            .equal, .greater, .less => |what| {
                const o = try i.compare(p.value(0), p.value(1));
                return i.truth(o == switch (what) {
                    .equal => std.math.Order.eq,
                    .greater => .gt,
                    else => .lt,
                });
            },
            .match => return i.match(p),
            .exists => {
                if (p.args[0] == .nowhere) return i.truth(false);
                if (p.args[0] != .value) return error.WrongKind;
                try i.storeAt(p, 1, p.value(0), .store);
                return i.truth(true);
            },
            .ref_of => {
                if (p.args[0] != .value or p.value(0) != .ref) return error.WrongKind;
                var v = p.value(0);
                if (v.ref == .local) v.ref.local.referred = true;
                return i.finish(v.share());
            },
            .deref_of => {
                const v = p.value(0);
                const r: Ref = switch (v) {
                    .ref => |r| r,
                    .string => |s| .{ .node = try i.named(p.scope, s.data) },
                    else => return error.WrongKind,
                };
                if (p.as_place) {
                    // A reference that lies there is what is meant.
                    const there: Value = switch (r) {
                        .node => |n| if (n.object == .data) n.object.data else .none,
                        .item => |x| x.in.items[x.at],
                        .local => |x| x.in.items[x.at],
                        .byte => .none,
                    };
                    return i.finish(if (there == .ref) there.share() else (Value{ .ref = r }).share());
                }
                return i.finish(try i.behind(r));
            },
            .index => {
                const at = try i.int(p, 1);
                const r: Ref = switch (p.value(0)) {
                    .package => |x| blk: {
                        if (at >= x.items.len) return error.OutsidePackage;
                        break :blk .{ .item = .{ .in = x, .at = @intCast(at) } };
                    },
                    .string, .buffer => |x| blk: {
                        if (at >= x.data.len) return error.OutOfRange;
                        break :blk .{ .byte = .{ .in = x, .at = @intCast(at) } };
                    },
                    else => return error.WrongKind,
                };
                return i.answer(p, 2, (Value{ .ref = r }).share(), .store);
            },
            .size_of => {
                if (p.args[0] != .value or p.value(0) != .ref) return error.WrongKind;
                const b = switch (try i.base(p.value(0).ref)) {
                    .value => |v| v,
                    .element => |f| return i.number(if (i.isWide(f)) (f.len + 7) / 8 else convert.width(i.wide)),
                    else => return error.WrongKind,
                };
                return i.number(switch (b) {
                    .string, .buffer => |x| x.data.len,
                    .package => |x| x.items.len,
                    .integer => convert.width(i.wide),
                    else => return error.WrongKind,
                });
            },
            .type_of => {
                if (p.args[0] == .debug) return i.number(16);
                if (p.args[0] != .value or p.value(0) != .ref) return error.WrongKind;
                return i.number(i.typeOf(try i.base(p.value(0).ref)));
            },
            .join => {
                const a = try i.speakable(p.value(0));
                defer i.drop(a);
                const other = try i.speakable(p.value(1));
                defer i.drop(other);
                const b = try convert.like(i.heap, a, other, i.wide);
                defer i.drop(b);
                try i.room((if (a.bytes()) |x| x.len else 8) + (if (b.bytes()) |x| x.len else 8));
                return i.answer(p, 2, try convert.join(i.heap, a, b, i.wide), .store);
            },
            .join_resources => {
                const a = try convert.toBuffer(i.heap, p.value(0), i.wide);
                defer i.drop(a);
                const b = try convert.toBuffer(i.heap, p.value(1), i.wide);
                defer i.drop(b);
                try i.room(a.buffer.data.len + b.buffer.data.len);
                return i.answer(p, 2, try convert.joinResources(i.heap, a.buffer.data, b.buffer.data), .store);
            },
            .middle => {
                const v = p.value(0);
                const from = if (v == .string) v.share() else try convert.toBuffer(i.heap, v, i.wide);
                defer i.drop(from);
                const data = from.bytes().?;
                const first: usize = @intCast(@min(try i.int(p, 1), data.len));
                const len: usize = @intCast(@min(try i.int(p, 2), data.len - first));
                try i.room(len);
                const b = try i.heap.copyBytes(data[first..][0..len]);
                return i.answer(p, 3, if (v == .string) .{ .string = b } else .{ .buffer = b }, .store);
            },
            .to_buffer => {
                try i.roomFor(p.value(0));
                return i.answer(p, 1, try convert.toBuffer(i.heap, p.value(0), i.wide), .fixed);
            },
            .to_decimal, .to_hex => |what| {
                try i.roomFor(p.value(0));
                return i.answer(p, 1, try convert.toString(i.heap, p.value(0), i.wide, if (what == .to_hex) .hex else .decimal), .fixed);
            },
            .to_integer => return i.answer(p, 1, .{ .integer = i.cut(try convert.toInteger(p.value(0), i.wide, true)) }, .fixed),
            .to_string => {
                const b = try convert.toBuffer(i.heap, p.value(0), i.wide);
                defer i.drop(b);
                const most: usize = @intCast(@min(try i.int(p, 1), b.buffer.data.len));
                const text = b.buffer.data[0..most];
                try i.room(most);
                const s = try i.heap.copyBytes(text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse most]);
                return i.answer(p, 2, .{ .string = s }, .fixed);
            },
            .if_ => {
                if (try i.int(p, 1) != 0) return i.enter(p.scope, .taken);
                i.r.at = i.r.end;
                const outer = p.outer_end;
                // Its Else takes its place.
                if (i.r.at < outer and i.r.code[i.r.at] == 0xA1) {
                    i.r.end = outer;
                    i.r.at += 1;
                    i.r.end = try i.r.package();
                    return i.enter(p.scope, .plain);
                }
                return i.finish(null);
            },
            .else_ => return error.BadOperator,
            .while_ => {
                if (try i.int(p, 1) != 0) return i.enter(p.scope, .loop);
                i.r.at = i.r.end;
                return i.finish(null);
            },
            .break_, .continue_ => |what| {
                const last = i.frames.items.len - 1;
                var k = last;
                while (k > 0) {
                    k -= 1;
                    if (i.frames.items[k] != .block) return error.BadOperator;
                    if (i.frames.items[k].block.kind == .loop) break;
                } else return error.BadOperator;
                const b = i.frames.items[k].block;
                i.forget(p);
                i.frames.shrinkRetainingCapacity(k);
                i.r.end = b.outer_end;
                i.r.at = if (what == .break_) b.end else b.start;
            },
            .noop => return i.finish(null),
            .return_ => {
                if (i.current == null) return error.BadOperator;
                return i.endCall(p.value(0).share());
            },
            .call => {
                const n = p.callee.?;
                if (n.object != .method) return error.WrongKind;
                const with = try i.heap.locals();
                for (p.args[0..p.n], 8..) |*a, k| {
                    with.items[k] = a.value;
                    a.* = .none;
                }
                // The node lives on: it is in the tree, or the frames below hold it.
                n.head.users += 1;
                defer i.heap.release(&n.head);
                i.forget(p);
                i.r.end = p.outer_end;
                _ = i.frames.pop();
                return i.call(n, with);
            },
            .osi => {
                const v = p.value(0);
                if (v != .string) return error.WrongKind;
                for (i.host.systems) |s| if (std.mem.eql(u8, s, v.string.data)) return i.truth(true);
                return i.truth(false);
            },
            .local, .argument => {
                const all = try i.locals();
                const v = all.items[i.r.code[p.start] - 0x60];
                if (v == .none) return error.Uninitialized;
                return i.finish(v.share());
            },
            // It has no value.
            .debug => return error.NoValue,
            .sleep => {
                try i.sleep(try i.int(p, 0) *| std.time.ns_per_ms);
                return i.finish(null);
            },
            .stall => {
                const us = try i.int(p, 0);
                if (us > 255) return error.BadValue;
                try i.sleep(us * std.time.ns_per_us);
                return i.finish(null);
            },
            .timer => return i.number(try i.now() / 100),
            .acquire => {
                const n = try i.nodeOf(p, 0);
                if (n.object != .mutex) return error.WrongKind;
                const m = &n.object.mutex;
                // Nothing runs beside this, so it is free or already its own.
                if (m.held == 0) {
                    if (m.level < i.sync) return error.BadLock;
                    try i.held.append(i.gpa, n);
                    n.head.users += 1;
                    m.before = i.sync;
                    i.sync = m.level;
                }
                m.held +|= 1;
                return i.truth(false);
            },
            .release => {
                const n = try i.nodeOf(p, 0);
                if (n.object != .mutex) return error.WrongKind;
                const m = &n.object.mutex;
                if (m.held == 0) return error.NotHeld;
                if (m.level != i.sync) return error.BadLock;
                m.held -= 1;
                if (m.held == 0) {
                    const at = std.mem.indexOfScalar(*Node, i.held.items, n).?;
                    // Of several at one level, the first to come may go first.
                    const last = at + 1 == i.held.items.len;
                    if (last) i.sync = m.before else if (i.held.items[at + 1].object == .mutex) i.held.items[at + 1].object.mutex.before = m.before;
                    _ = i.held.orderedRemove(at);
                    i.heap.release(&n.head);
                }
                return i.finish(null);
            },
            .signal, .reset => |what| {
                const n = try i.nodeOf(p, 0);
                if (n.object != .event) return error.WrongKind;
                if (what == .signal) n.object.event +|= 1 else n.object.event = 0;
                return i.finish(null);
            },
            .wait => {
                const n = try i.nodeOf(p, 0);
                if (n.object != .event) return error.WrongKind;
                const ms: u16 = @truncate(try i.int(p, 1));
                if (n.object.event != 0) {
                    n.object.event -= 1;
                    return i.truth(false);
                }
                // Nobody else runs who could signal it.
                if (ms == 0xFFFF) return error.WaitsForever;
                if (ms != 0) try i.sleep(@as(u64, ms) * std.time.ns_per_ms);
                return i.truth(true);
            },
            .notify => {
                const n = try i.nodeOf(p, 0);
                switch (n.object) {
                    .device, .processor, .thermal, .scope => {},
                    else => return error.WrongKind,
                }
                const x = try i.int(p, 1);
                if (i.host.notify) |f| f(i.host.ctx, n, x);
                return i.finish(null);
            },
            .fatal => return error.Fatal,
            .load, .load_table, .unload => return error.NotSupported,
        }
    }
    /// The loaded table with these marks; an empty one fits any.
    fn tableOf(i: *Interpreter, signature: []const u8, maker: []const u8, model: []const u8) Error![]const u8 {
        for (i.tables.items) |t| if (marked(t[0..4], signature) and marked(t[10..16], maker) and marked(t[16..24], model)) return t;
        return error.NotFound;
    }
    fn marked(there: []const u8, asked: []const u8) bool {
        if (asked.len == 0) return true;
        if (asked.len > there.len) return false;
        const rest = std.mem.trimEnd(u8, there[asked.len..], " \x00");
        return std.mem.startsWith(u8, there, asked) and rest.len == 0;
    }
    /// A result of this size may be made, and is paid for.
    fn room(i: *Interpreter, len: usize) Error!void {
        if (len > i.limits.size) return error.TooBig;
        i.steps += len / 64;
    }
    /// The same for a string or buffer made of the value.
    fn roomFor(i: *Interpreter, v: Value) Error!void {
        if (v.bytes()) |b| try i.room(b.len *| 5);
    }
    fn compare(i: *Interpreter, a: Value, b: Value) Error!std.math.Order {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) try i.roomFor(b);
        if (a.bytes()) |x| i.steps += x.len / 64;
        const c = try convert.like(i.heap, a, b, i.wide);
        defer i.drop(c);
        return convert.order(a, c);
    }
    /// For joining: what has no text of its own is named by its kind.
    fn speakable(i: *Interpreter, v: Value) Error!Value {
        const text = switch (v) {
            .integer, .string, .buffer => return v.share(),
            .package => "[Package Object]",
            .ref => |r| switch (r) {
                .node => |n| switch (n.object) {
                    .device => "[Device Object]",
                    .event => "[Event Object]",
                    .method, .native => "[Control Method Object]",
                    .mutex => "[Mutex Object]",
                    .region => "[Region Object]",
                    .power => "[Power Resource Object]",
                    .processor => "[Processor Object]",
                    .thermal => "[Thermal Zone Object]",
                    else => "[Reference Object]",
                },
                else => "[Reference Object]",
            },
            else => return error.WrongKind,
        };
        return .{ .string = try i.heap.copyBytes(text) };
    }
    fn typeOf(i: *const Interpreter, b: Base) u64 {
        return switch (b) {
            .element => |f| if (i.isWide(f)) 3 else 1,
            .byte => 14,
            .value => |v| switch (v) {
                .integer => 1,
                .string => 2,
                .buffer => 3,
                .package => 4,
                else => 0,
            },
            .node => |n| switch (n.object) {
                .field => |f| if (f.in == .buffer) 14 else 5,
                .device => 6,
                .event => 7,
                .method, .native => 8,
                .mutex => 9,
                .region => 10,
                .power => 11,
                .processor => 12,
                .thermal => 13,
                else => 0,
            },
        };
    }
    fn match(i: *Interpreter, p: *const Pending) Error!void {
        if (p.value(0) != .package) return error.WrongKind;
        const items = p.value(0).package.items;
        if (p.number(1) > 5 or p.number(3) > 5) return error.WrongKind;
        const first = try i.int(p, 5);
        if (first >= items.len) return error.OutsidePackage;
        for (items[@intCast(first)..], @intCast(first)..) |item, k| {
            i.steps += 1;
            if (i.steps > i.limits.steps) return error.TooLong;
            const v = i.elementOf(item) catch |e| switch (e) {
                error.Uninitialized, error.NotFound => continue,
                else => return e,
            };
            defer i.drop(v);
            if (try i.fits(p.number(1), v, p.value(2)) and try i.fits(p.number(3), v, p.value(4))) return i.number(k);
        }
        return i.truth(true);
    }
    fn fits(i: *Interpreter, how: u64, v: Value, with: Value) Error!bool {
        if (how == 0) return true;
        const o = i.compare(with, v) catch |e| switch (e) {
            error.WrongKind, error.OutOfRange => return false,
            else => return e,
        };
        return switch (how) {
            1 => o == .eq,
            2 => o != .lt,
            3 => o == .gt,
            4 => o != .gt,
            else => o == .lt,
        };
    }
    /// A name written as text: "\_SB.PCI0".
    pub fn named(i: *Interpreter, from: *Node, text: []const u8) Error!*Node {
        var raw: [256]u8 = undefined;
        var n: Name = .{};
        var rest = text;
        if (rest.len != 0 and rest[0] == '\\') {
            n.from_root = true;
            rest = rest[1..];
        } else while (rest.len != 0 and rest[0] == '^') {
            if (n.up == 255) return error.BadName;
            n.up += 1;
            rest = rest[1..];
        }
        var len: usize = 0;
        if (rest.len != 0) {
            var parts = std.mem.splitScalar(u8, rest, '.');
            while (parts.next()) |part| {
                if (part.len == 0 or part.len > 4 or len == raw.len) return error.BadName;
                raw[len..][0..4].* = "____".*;
                for (part, 0..) |c, k| raw[len + k] = std.ascii.toUpper(c);
                len += 4;
            }
        }
        n.segments = raw[0..len];
        return (try i.space.find(from, n)).real();
    }
    /// One more element of the package on top, or its end.
    fn element(i: *Interpreter, p: *Pending) Error!void {
        if (i.r.at >= i.r.end) {
            const v = p.value(0);
            p.args[0] = .none;
            return i.finish(v);
        }
        const b = try i.r.peek();
        if (code.startsName(b)) {
            const name = try i.r.name();
            return i.give((Value{ .name = .{ .from = p.scope, .name = name } }).share());
        }
        if (!op.isData(b)) return error.BadOperator;
        return i.term(p.scope);
    }
    fn regionAt(i: *Interpreter, p: *const Pending, k: usize) Error!*Node {
        const n = (try i.space.find(p.scope, p.name(k))).real();
        return if (n.object == .region) n else error.WrongKind;
    }
    fn fieldAt(i: *Interpreter, p: *const Pending, k: usize) Error!*Node {
        const n = (try i.space.find(p.scope, p.name(k))).real();
        return if (n.object == .field) n else error.WrongKind;
    }
    fn fields(i: *Interpreter, p: *Pending) Error!void {
        var f: names.Field = .{ .at = 0, .len = 0, .access = undefined, .in = switch (p.op.what) {
            .field => .{ .region = try i.regionAt(p, 1) },
            .index_field => .{ .index = .{ .index = try i.fieldAt(p, 1), .data = try i.fieldAt(p, 2) } },
            else => .{ .bank = .{ .region = try i.regionAt(p, 1), .bank = try i.fieldAt(p, 2), .value = try i.int(p, 3) } },
        } };
        const flags = p.number(p.op.args.len - 1);
        if (flags & 15 > 5 or flags >> 5 & 3 == 3) return error.WrongKind;
        f.access = .{ .width = @intCast(flags & 15), .lock = flags & 16 != 0, .update = @intCast(flags >> 5 & 3) };
        var problem: ?Error = null;
        while (i.r.at < i.r.end) {
            i.steps += 1;
            switch (try i.r.peek()) {
                // Bits without a name.
                0x00 => {
                    i.r.at += 1;
                    f.at += try i.r.length();
                },
                0x01, 0x03 => |b| {
                    i.r.at += 1;
                    const kind = try i.r.int(u8);
                    if (kind & 15 > 5) return error.WrongKind;
                    f.access.width = @intCast(kind & 15);
                    f.access.attribute = try i.r.int(u8);
                    f.access.length = if (b == 3) try i.r.int(u8) else 0;
                },
                // The connection of a serial bus: a name, or a buffer's bytes.
                0x02 => {
                    i.r.at += 1;
                    if (code.startsName(try i.r.peek())) {
                        _ = try i.r.name();
                    } else {
                        if (try i.r.int(u8) != 0x11) return error.BadOperator;
                        i.r.at = try i.r.package();
                    }
                },
                else => {
                    const n = try i.r.name();
                    if (!n.isSimple()) return error.BadName;
                    f.len = try i.r.length();
                    p.args[6] = .{ .name = n };
                    // One that is there already does not keep the others away.
                    _ = i.put(p, 6, .{ .field = f }) catch |e| switch (e) {
                        error.Exists => problem = e,
                        else => return e,
                    };
                    f.at += f.len;
                },
            }
        }
        if (problem) |e| return e;
    }
};

fn binary(what: op.What, a: u64, b: u64, wide: bool) Error!u64 {
    const bits: u64 = if (wide) 64 else 32;
    return switch (what) {
        .add => a +% b,
        .subtract => a -% b,
        .multiply => a *% b,
        .modulo => if (b == 0) error.DivideByZero else a % b,
        .shift_left => if (b >= bits) 0 else a << @intCast(b),
        .shift_right => if (b >= bits) 0 else a >> @intCast(b),
        .bit_and => a & b,
        .nand => ~(a & b),
        .bit_or => a | b,
        .nor => ~(a | b),
        .xor => a ^ b,
        else => unreachable,
    };
}
