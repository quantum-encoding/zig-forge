//! Runs bytecode. A table is a list of terms that is run when it is loaded, and
//! makes the names that it holds.
//!
//! There is no recursion: blocks and operators that wait for their operands lie on
//! `frames`, whose length is limited. Every turn of the loop counts as a step, and
//! searching names and filling memory count by their size.
const std = @import("std");
const code = @import("code.zig");
const op = @import("op.zig");
const names = @import("namespace.zig");
const Table = @import("table.zig").Table;
const Value = @import("value.zig").Value;
const Memory = @import("memory.zig").Memory;
const Name = code.Name;
const Node = names.Node;

pub const Limits = struct {
    /// Bytes that may be out at one time, the copies of the tables included.
    memory: usize = 16 << 20,
    names: usize = 1 << 16,
    /// Blocks and operators inside each other.
    depth: usize = 256,
    /// For one table.
    steps: u64 = 10_000_000,
    /// Of one buffer in bytes, or one package in elements.
    size: usize = 1 << 20,
};
pub const Error = code.Error || names.Error || @import("table.zig").Error || error{
    TooDeep,
    TooLong,
    TooBig,
    /// No operator has this number, or it cannot stand here.
    BadOperator,
    /// An operand is of a kind that the operator does not take.
    WrongKind,
    DivideByZero,
    /// It would lie outside the buffer.
    OutOfRange,
    /// It gives no value, and one is wanted.
    NoValue,
    /// Known, and not made yet.
    NotSupported,
};
/// Something in a table that was left out.
pub const Problem = struct { why: Error, table: usize, at: usize };

const Arg = union(enum) { none, number: u64, name: Name, value: Value, target: ?*Node };
const Block = struct { scope: *Node, outer_end: usize, skip_else: bool = false };
const Pending = struct {
    op: op.Op,
    args: [5]Arg = @splat(.none),
    n: u8 = 0,
    outer_end: usize,
    /// It has a length of its own, so what follows it can be found.
    sized: bool = false,
    scope: *Node,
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
    fn int(p: *const Pending, i: usize) Error!u64 {
        return switch (p.args[i].value) {
            .integer => |x| x,
            else => error.WrongKind,
        };
    }
};
const Frame = union(enum) { block: Block, pending: Pending };

pub const Interpreter = struct {
    memory: *Memory,
    gpa: std.mem.Allocator,
    limits: Limits,
    space: names.Namespace,
    tables: std.ArrayList([]u8) = .empty,
    /// Numbers have 64 bits; 32, if there is a DSDT and it is of revision 1.
    wide: bool = true,

    frames: std.ArrayList(Frame) = .empty,
    r: code.Reader = .{ .code = &.{}, .end = 0 },
    steps: u64 = 0,
    problems: [16]Problem = undefined,
    /// All of them; the first are in `problems`.
    problem_count: usize = 0,

    pub fn init(child: std.mem.Allocator, limits: Limits) Error!Interpreter {
        const memory = try child.create(Memory);
        errdefer child.destroy(memory);
        memory.* = .{ .child = child, .limit = limits.memory };
        const gpa = memory.allocator();
        var i: Interpreter = .{ .memory = memory, .gpa = gpa, .limits = limits, .space = try .init(gpa, limits.names) };
        errdefer i.space.deinit();
        const root = i.space.root;
        for ([_][4]u8{ "_GPE".*, "_PR_".*, "_SB_".*, "_SI_".*, "_TZ_".* }) |n| _ = try i.space.add(root, n, .scope);
        _ = try i.space.add(root, "_REV".*, .{ .data = .{ .integer = 2 } });
        {
            const os: Value = try .bytes(gpa, .string, "Microsoft Windows NT", 20);
            errdefer os.drop(gpa);
            _ = try i.space.add(root, "_OS_".*, .{ .data = os });
        }
        _ = try i.space.add(root, "_GL_".*, .{ .mutex = 0 });
        _ = try i.space.add(root, "_OSI".*, .native);
        return i;
    }
    pub fn deinit(i: *Interpreter) void {
        i.space.deinit();
        for (i.tables.items) |t| i.gpa.free(t);
        i.tables.deinit(i.gpa);
        i.frames.deinit(i.gpa);
        i.memory.child.destroy(i.memory);
        i.* = undefined;
    }

    /// Take a table in; the DSDT comes first. The bytes are copied. An error says that
    /// it was refused, or that a limit stopped it half way: what it had made by then stays.
    /// A broken term is left out and noted in `problems`.
    pub fn load(i: *Interpreter, bytes: []const u8) Error!void {
        const t: Table = try .parse(bytes);
        try i.tables.ensureUnusedCapacity(i.gpa, 1);
        const own = try i.gpa.dupe(u8, t.code);
        if (std.mem.eql(u8, &t.signature, "DSDT")) i.wide = t.revision >= 2;
        i.tables.appendAssumeCapacity(own);
        i.steps = 0;
        i.space.looked = 0;
        i.r = .init(own);
        defer i.clear();
        try i.push(.{ .block = .{ .scope = i.space.root, .outer_end = own.len } });
        while (i.frames.items.len != 0) {
            i.steps += 1;
            if (i.steps +| i.space.looked / 16 > i.limits.steps) return error.TooLong;
            i.step() catch |e| try i.leaveOut(e);
        }
    }

    // ---- The loop ----

    fn push(i: *Interpreter, f: Frame) Error!void {
        if (i.frames.items.len >= i.limits.depth) return error.TooDeep;
        try i.frames.append(i.gpa, f);
    }
    fn forget(i: *Interpreter, p: *Pending) void {
        for (&p.args) |*a| {
            if (a.* == .value) a.value.drop(i.gpa);
            a.* = .none;
        }
    }
    fn clear(i: *Interpreter) void {
        while (i.frames.pop()) |f| {
            var x = f;
            if (x == .pending) i.forget(&x.pending);
        }
    }
    fn step(i: *Interpreter) Error!void {
        switch (i.frames.items[i.frames.items.len - 1]) {
            .block => |*b| {
                if (i.r.at < i.r.end) return i.term(b.scope);
                const was = b.*;
                _ = i.frames.pop();
                i.r.end = was.outer_end;
                if (was.skip_else) _ = try i.otherwise();
            },
            .pending => |*p| {
                if (p.filled != null) return i.element(p);
                if (p.n < p.op.args.len) return i.argument(p);
                try i.execute(p);
            },
        }
    }
    /// Begin the term that stands here.
    fn term(i: *Interpreter, scope: *Node) Error!void {
        const b = try i.r.peek();
        if (code.startsName(b)) {
            const n = (try i.space.find(scope, try i.r.name())).real();
            return switch (n.object) {
                .data => |v| i.give(v.share()),
                .method, .native, .field => error.NotSupported,
                else => error.WrongKind,
            };
        }
        i.r.at += 1;
        const o = (if (b == op.EXTENDED) op.findExtended(try i.r.int(u8)) else op.find(b)) orelse return error.BadOperator;
        try i.push(.{ .pending = .{ .op = o, .outer_end = i.r.end, .scope = scope } });
    }
    fn argument(i: *Interpreter, p: *Pending) Error!void {
        const a: Arg = switch (p.op.args[p.n]) {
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
            .target => blk: {
                const b = try i.r.peek();
                if (b == 0) {
                    i.r.at += 1;
                    break :blk .{ .target = null };
                }
                if (!code.startsName(b)) return error.NotSupported;
                break :blk .{ .target = (try i.space.find(p.scope, try i.r.name())).real() };
            },
        };
        p.args[p.n] = a;
        p.n += 1;
    }
    /// A value goes to who waits for it. In a block nobody does.
    fn give(i: *Interpreter, v: Value) Error!void {
        switch (i.frames.items[i.frames.items.len - 1]) {
            .block => v.drop(i.gpa),
            .pending => |*p| if (p.filled) |n| {
                const items = p.args[0].value.package.items;
                // More than it said: nobody can ask for them.
                if (n < items.len) items[n] = v else v.drop(i.gpa);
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
        if (i.frames.items[i.frames.items.len - 1] == .pending) return error.NoValue;
    }
    /// It is done, and what follows inside its length is run.
    fn enter(i: *Interpreter, scope: *Node, skip_else: bool) Error!void {
        const top = &i.frames.items[i.frames.items.len - 1];
        i.forget(&top.pending);
        const outer = top.pending.outer_end;
        if (i.frames.items.len > 1 and i.frames.items[i.frames.items.len - 2] == .pending) return error.NoValue;
        top.* = .{ .block = .{ .scope = scope, .outer_end = outer, .skip_else = skip_else } };
    }
    /// The Else that stands here, if one does, is passed over.
    fn otherwise(i: *Interpreter) Error!bool {
        if (i.r.at >= i.r.end or i.r.code[i.r.at] != 0xA1) return false;
        i.r.at += 1;
        i.r.at = try i.r.package();
        return true;
    }
    /// After an error: back to the innermost block, and behind the term in it that
    /// failed, if its end is known; or else behind the block.
    fn leaveOut(i: *Interpreter, why: Error) Error!void {
        if (i.problem_count < i.problems.len) i.problems[i.problem_count] = .{ .why = why, .table = i.tables.items.len - 1, .at = i.r.at };
        i.problem_count += 1;
        switch (why) {
            error.OutOfMemory, error.TooMany, error.TooDeep => return why,
            else => {},
        }
        var next = i.r.end;
        while (i.frames.items.len != 0 and i.frames.items[i.frames.items.len - 1] == .pending) {
            var p = i.frames.pop().?.pending;
            const outermost = i.frames.items.len == 0 or i.frames.items[i.frames.items.len - 1] == .block;
            const whole = p.n == p.op.args.len and p.op.args.len != 0 and p.filled == null;
            if (outermost) next = if (p.sized) i.r.end else if (whole) i.r.at else p.outer_end;
            i.forget(&p);
            i.r.end = p.outer_end;
        }
        i.r.at = next;
    }

    // ---- The operators ----

    fn cut(i: *const Interpreter, x: u64) u64 {
        return if (i.wide) x else x & 0xFFFF_FFFF;
    }
    fn execute(i: *Interpreter, p: *Pending) Error!void {
        const gpa = i.gpa;
        const T = Value;
        switch (p.op.what) {
            .zero => return i.number(0),
            .one => return i.number(1),
            .ones => return i.number(~@as(u64, 0)),
            .byte => return i.number(try i.r.int(u8)),
            .word => return i.number(try i.r.int(u16)),
            .dword => return i.number(try i.r.int(u32)),
            .qword => return i.number(try i.r.int(u64)),
            .revision => return i.number(1),
            .string => {
                const s = try i.r.string();
                return i.finish(try T.bytes(gpa, .string, s, s.len));
            },
            .buffer => {
                const says = try p.int(1);
                const from = try i.r.take(i.r.end - i.r.at);
                if (says > i.limits.size) return error.TooBig;
                i.steps += says / 64;
                return i.finish(try T.bytes(gpa, .buffer, from, @max(from.len, @as(usize, @intCast(says)))));
            },
            .package, .package_sized => {
                const says = if (p.op.what == .package) p.number(1) else try p.int(1);
                if (says > i.limits.size) return error.TooBig;
                i.steps += says / 4;
                const v = try T.emptyPackage(gpa, @intCast(says));
                i.forget(p);
                p.args[0] = .{ .value = v };
                p.filled = 0;
            },
            .name => {
                const v = p.value(1);
                _ = try i.space.put(p.scope, p.name(0), .{ .data = v });
                p.args[1] = .none;
                return i.finish(null);
            },
            .alias => {
                const to = (try i.space.find(p.scope, p.name(0))).real();
                _ = try i.space.put(p.scope, p.name(1), .{ .alias = to });
                return i.finish(null);
            },
            // It promises that another table has the name.
            .external => return i.finish(null),
            .scope => {
                const n = (try i.space.find(p.scope, p.name(1))).real();
                if (!n.object.holds()) return error.NotAScope;
                return i.enter(n, false);
            },
            .device => return i.enter(try i.space.put(p.scope, p.name(1), .device), false),
            .thermal => return i.enter(try i.space.put(p.scope, p.name(1), .thermal), false),
            .processor => return i.enter(try i.space.put(p.scope, p.name(1), .{ .processor = .{ .id = @intCast(p.number(2)), .address = @intCast(p.number(3)), .length = @intCast(p.number(4)) } }), false),
            .power => return i.enter(try i.space.put(p.scope, p.name(1), .{ .power = .{ .level = @intCast(p.number(2)), .order = @intCast(p.number(3)) } }), false),
            .method => {
                const flags = p.number(2);
                const body = try i.r.take(i.r.end - i.r.at);
                _ = try i.space.put(p.scope, p.name(1), .{ .method = .{
                    .code = body,
                    .arguments = @intCast(flags & 7),
                    .serialized = flags & 8 != 0,
                    .sync = @intCast(flags >> 4),
                    .wide = i.wide,
                } });
                return i.finish(null);
            },
            .mutex => {
                _ = try i.space.put(p.scope, p.name(0), .{ .mutex = @intCast(p.number(1) & 15) });
                return i.finish(null);
            },
            .event => {
                _ = try i.space.put(p.scope, p.name(0), .event);
                return i.finish(null);
            },
            .region => {
                _ = try i.space.put(p.scope, p.name(0), .{ .region = .{ .space = @intCast(p.number(1)), .address = try p.int(2), .length = try p.int(3) } });
                return i.finish(null);
            },
            .field, .index_field, .bank_field => {
                try i.fields(p);
                return i.finish(null);
            },
            .bits_of, .bit_of, .byte_of, .word_of, .dword_of, .qword_of => |what| {
                const last = p.op.args.len - 1;
                const from = p.value(0);
                if (from != .buffer) return error.WrongKind;
                const len: u64 = switch (what) {
                    .bits_of => try p.int(2),
                    .bit_of => 1,
                    .byte_of => 8,
                    .word_of => 16,
                    .dword_of => 32,
                    else => 64,
                };
                const all = @as(u64, from.buffer.data.len) * 8;
                const at = if (what == .bits_of or what == .bit_of) try p.int(1) else try p.int(1) *| 8;
                if (len == 0 or at > all or len > all - at) return error.OutOfRange;
                _ = try i.space.put(p.scope, p.name(last), .{ .field = .{
                    .in = .{ .buffer = from.buffer },
                    .at = at,
                    .len = len,
                    .access = .{ .width = 1, .lock = false, .update = 0 },
                } });
                p.args[0] = .none;
                return i.finish(null);
            },
            .store => {
                try i.store(p.args[1].target, p.value(0));
                const v = p.value(0);
                p.args[0] = .none;
                return i.finish(v);
            },
            .divide => {
                const a = try p.int(0);
                const b = try p.int(1);
                if (b == 0) return error.DivideByZero;
                try i.store(p.args[2].target, .{ .integer = a % b });
                try i.store(p.args[3].target, .{ .integer = a / b });
                return i.number(a / b);
            },
            .add, .subtract, .multiply, .modulo, .shift_left, .shift_right, .bit_and, .nand, .bit_or, .nor, .xor => {
                const x = i.cut(try binary(p.op.what, try p.int(0), try p.int(1)));
                try i.store(p.args[2].target, .{ .integer = x });
                return i.number(x);
            },
            .not => {
                const x = i.cut(~try p.int(0));
                try i.store(p.args[1].target, .{ .integer = x });
                return i.number(x);
            },
            .logical_and => return i.truth(try p.int(0) != 0 and try p.int(1) != 0),
            .logical_or => return i.truth(try p.int(0) != 0 or try p.int(1) != 0),
            .logical_not => return i.truth(try p.int(0) == 0),
            .equal, .greater, .less => {
                const o = try compare(p.value(0), p.value(1));
                return i.truth(o == switch (p.op.what) {
                    .equal => std.math.Order.eq,
                    .greater => .gt,
                    else => .lt,
                });
            },
            .exists => {
                // A reference to it cannot be kept yet.
                if (p.args[1].target != null) return error.NotSupported;
                const there = if (i.space.find(p.scope, p.name(0))) |_| true else |_| false;
                return i.truth(there);
            },
            .if_ => {
                if (try p.int(1) != 0) return i.enter(p.scope, true);
                i.r.at = i.r.end;
                const outer = p.outer_end;
                // Its Else takes its place.
                if (i.r.at < outer and i.r.code[i.r.at] == 0xA1) {
                    i.r.end = outer;
                    i.r.at += 1;
                    i.r.end = try i.r.package();
                    return i.enter(p.scope, false);
                }
                return i.finish(null);
            },
            .else_ => return error.BadOperator,
            .noop => return i.finish(null),
        }
    }
    fn number(i: *Interpreter, x: u64) Error!void {
        return i.finish(.{ .integer = i.cut(x) });
    }
    fn truth(i: *Interpreter, x: bool) Error!void {
        return i.number(if (x) ~@as(u64, 0) else 0);
    }
    /// One more element of the package on top, or its end.
    fn element(i: *Interpreter, p: *Pending) Error!void {
        if (i.r.at >= i.r.end) {
            const v = p.value(0);
            p.args[0] = .none;
            return i.finish(v);
        }
        const b = try i.r.peek();
        if (code.startsName(b)) return i.give(.{ .name = .{ .from = p.scope, .name = try i.r.name() } });
        if (!op.isData(b)) return error.BadOperator;
        return i.term(p.scope);
    }
    /// So far only a plain number or text that has a name.
    fn store(i: *Interpreter, target: ?*Node, v: Value) Error!void {
        const n = target orelse return;
        if (n.object != .data) return error.NotSupported;
        const old = &n.object.data;
        if (std.meta.activeTag(old.*) != std.meta.activeTag(v) or v != .integer) return error.NotSupported;
        _ = i;
        old.* = v;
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
            else => .{ .bank = .{ .region = try i.regionAt(p, 1), .bank = try i.fieldAt(p, 2), .value = try p.int(3) } },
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
                    // One that is there already does not keep the others away.
                    _ = i.space.put(p.scope, n, .{ .field = f }) catch |e| switch (e) {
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

fn binary(what: op.What, a: u64, b: u64) Error!u64 {
    return switch (what) {
        .add => a +% b,
        .subtract => a -% b,
        .multiply => a *% b,
        .modulo => if (b == 0) error.DivideByZero else a % b,
        .shift_left => if (b >= 64) 0 else a << @intCast(b),
        .shift_right => if (b >= 64) 0 else a >> @intCast(b),
        .bit_and => a & b,
        .nand => ~(a & b),
        .bit_or => a | b,
        .nor => ~(a | b),
        .xor => a ^ b,
        else => unreachable,
    };
}
fn compare(a: Value, b: Value) Error!std.math.Order {
    if (a == .integer and b == .integer) return std.math.order(a.integer, b.integer);
    if (a == .string and b == .string) return std.mem.order(u8, a.string.data, b.string.data);
    if (a == .buffer and b == .buffer) return std.mem.order(u8, a.buffer.data, b.buffer.data);
    return error.NotSupported;
}
