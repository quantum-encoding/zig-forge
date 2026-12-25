//! DWARF expressions: where a variable is, or how a register is recovered.

const std = @import("std");
const bytes = @import("bytes.zig");
const machine = @import("machine.zig");
const OP = std.dwarf.OP;
const Cursor = bytes.Cursor;

pub const Error = bytes.Error || error{
    Unsupported,
    /// A register or variable whose value this frame does not have.
    Unavailable,
    /// The expression reads memory that cannot be read.
    BadAddress,
    TooMuchWork,
};

/// What a value on the stack is. An expression without types has `generic` ones: as wide as
/// an address, of no particular sign.
pub const Type = struct {
    kind: enum { generic, signed, unsigned, float } = .generic,
    size: u8 = 8,
};

pub const Value = struct {
    bits: u64,
    type: Type = .{},

    fn signed(v: Value) i64 {
        const shift: u6 = @intCast(64 - 8 * @as(u32, v.type.size));
        return @as(i64, @bitCast(v.bits << shift)) >> shift;
    }

    fn float(v: Value) f64 {
        return if (v.type.size == 4) @as(f32, @bitCast(@as(u32, @truncate(v.bits)))) else @bitCast(v.bits);
    }

    fn of(t: Type, bits: u64) Value {
        return .{ .type = t, .bits = if (t.size >= 8) bits else bits & (@as(u64, 1) << @intCast(8 * t.size)) - 1 };
    }

    fn ofFloat(t: Type, x: f64) Value {
        return .{ .type = t, .bits = if (t.size == 4) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(x) };
    }
};

/// Part of an object, or all of it.
pub const Piece = struct {
    at: At,
    /// In bits; 0 when it is the whole object.
    size: u64 = 0,
    /// Into the register or the value, in bits.
    offset: u64 = 0,

    pub const At = union(enum) {
        address: u64,
        register: u64,
        value: u64,
        bytes: []const u8,
        /// Points to something that no longer exists in memory.
        implicit_pointer: struct { entry: u64, offset: i64 },
        optimized_out,
    };
};

pub const Context = struct {
    registers: *const machine.Registers,
    memory: machine.Memory,
    /// The base of the function's variables, of the expression in DW_AT_frame_base.
    frame_base: ?u64 = null,
    cfa: ?u64 = null,
    /// Pushed before the expression starts.
    initial: ?u64 = null,
    object: ?u64 = null,
    /// Added to the addresses in the file.
    slide: u64 = 0,
    address_size: u8 = 8,
    wide: bool = false,
    version: u16 = 5,
    /// The questions that need .debug_info, or the process. Null when nobody can answer.
    ctx: ?*anyopaque = null,
    vtable: *const VTable = &.{},

    pub const VTable = struct {
        /// .debug_addr, before the slide.
        address: ?*const fn (*anyopaque, index: u64) ?u64 = null,
        /// A base type of the unit.
        baseType: ?*const fn (*anyopaque, entry: u64) ?Type = null,
        /// The value a register or address had when the function was called.
        entryValue: ?*const fn (*anyopaque, expression: []const u8) ?u64 = null,
        threadLocal: ?*const fn (*anyopaque, offset: u64) ?u64 = null,
    };

    fn ask(c: *const Context, comptime name: []const u8, x: anytype) Error!@typeInfo(@typeInfo(@typeInfo(@typeInfo(@FieldType(VTable, name)).optional.child).pointer.child).@"fn".return_type.?).optional.child {
        const f = @field(c.vtable, name) orelse return error.Unsupported;
        return f(c.ctx orelse return error.Unsupported, x) orelse error.Unavailable;
    }

    fn baseType(c: *const Context, entry: u64) Error!Type {
        const t = try c.ask("baseType", entry);
        const fits = if (t.kind == .float) t.size == 4 or t.size == 8 else t.size >= 1 and t.size <= 8;
        return if (fits) t else error.Unsupported;
    }
};

const depth_max = 64;
const steps_max = 20_000;

const Machine = struct {
    stack: [depth_max]Value = undefined,
    n: usize = 0,

    fn push(m: *Machine, v: Value) Error!void {
        if (m.n == depth_max) return error.Malformed;
        m.stack[m.n] = v;
        m.n += 1;
    }

    fn generic(m: *Machine, x: u64) Error!void {
        try m.push(.{ .bits = x });
    }

    fn pop(m: *Machine) Error!Value {
        if (m.n == 0) return error.Malformed;
        m.n -= 1;
        return m.stack[m.n];
    }
};

/// The value an expression computes, for those that cannot name a register or piece.
pub fn value(code: []const u8, c: *const Context) Error!u64 {
    var one: [1]Piece = undefined;
    const p = try run(code, c, &one);
    if (p.len != 1 or p[0].size != 0) return error.Malformed;
    return switch (p[0].at) {
        .address, .value => |x| x,
        .register => |r| c.registers.get(r) orelse error.Unavailable,
        else => error.Unsupported,
    };
}

/// Where an object is. An empty expression means that the optimizer removed it.
pub fn run(code: []const u8, c: *const Context, out: []Piece) Error![]Piece {
    var m: Machine = .{};
    var pieces: usize = 0;
    // The piece that is being described; an address on the stack if it stays null.
    var at: ?Piece.At = null;
    if (c.initial) |x| try m.generic(x);
    if (code.len == 0) {
        if (out.len == 0) return error.Unsupported;
        out[0] = .{ .at = .optimized_out };
        return out[0..1];
    }
    var r: Cursor = .{ .b = code };
    var steps: u32 = 0;
    while (r.left() > 0) {
        steps += 1;
        if (steps > steps_max) return error.TooMuchWork;
        const op = try r.int(u8);
        switch (op) {
            OP.addr => try m.generic(try r.sized(c.address_size) +% c.slide),
            OP.addrx, 0xfb => try m.generic(try c.ask("address", try r.uleb()) +% c.slide), // DW_OP_GNU_addr_index
            OP.constx, 0xfc => try m.generic(try c.ask("address", try r.uleb())), // DW_OP_GNU_const_index
            OP.const1u => try m.generic(try r.int(u8)),
            OP.const2u => try m.generic(try r.int(u16)),
            OP.const4u => try m.generic(try r.int(u32)),
            OP.const8u, OP.const8s => try m.generic(try r.int(u64)),
            OP.const1s => try m.generic(@bitCast(@as(i64, try r.int(i8)))),
            OP.const2s => try m.generic(@bitCast(@as(i64, try r.int(i16)))),
            OP.const4s => try m.generic(@bitCast(@as(i64, try r.int(i32)))),
            OP.constu => try m.generic(try r.uleb()),
            OP.consts => try m.generic(@bitCast(try r.sleb())),
            OP.lit0...OP.lit31 => try m.generic(op - OP.lit0),
            OP.dup => {
                if (m.n == 0) return error.Malformed;
                try m.push(m.stack[m.n - 1]);
            },
            OP.drop => _ = try m.pop(),
            OP.over, OP.pick => {
                const i: usize = if (op == OP.over) 1 else try r.int(u8);
                if (i >= m.n) return error.Malformed;
                try m.push(m.stack[m.n - 1 - i]);
            },
            OP.swap => {
                if (m.n < 2) return error.Malformed;
                std.mem.swap(Value, &m.stack[m.n - 1], &m.stack[m.n - 2]);
            },
            OP.rot => {
                if (m.n < 3) return error.Malformed;
                const s = m.stack[m.n - 3 ..][0..3];
                const top = s[2];
                s[2] = s[1];
                s[1] = s[0];
                s[0] = top;
            },
            OP.breg0...OP.breg31, OP.bregx => {
                const i = if (op == OP.bregx) try r.uleb() else op - OP.breg0;
                const off = try r.sleb();
                try m.generic((c.registers.get(i) orelse return error.Unavailable) +% @as(u64, @bitCast(off)));
            },
            OP.fbreg => {
                const off = try r.sleb();
                try m.generic((c.frame_base orelse return error.Unavailable) +% @as(u64, @bitCast(off)));
            },
            OP.call_frame_cfa => try m.generic(c.cfa orelse return error.Unavailable),
            OP.push_object_address => try m.generic(c.object orelse return error.Unavailable),
            OP.form_tls_address, OP.GNU_push_tls_address => try m.generic(try c.ask("threadLocal", (try m.pop()).bits)),
            OP.deref, OP.deref_size, OP.deref_type, OP.GNU_deref_type => {
                const size = if (op == OP.deref) c.address_size else try r.int(u8);
                const t: Type = if (op == OP.deref_type or op == OP.GNU_deref_type) try c.baseType(try r.uleb()) else .{};
                if (size > 8) return error.Unsupported;
                try m.push(.of(t, c.memory.int((try m.pop()).bits, size) orelse return error.BadAddress));
            },
            OP.plus_uconst => {
                const add = try r.uleb();
                const a = try m.pop();
                try m.push(.of(a.type, a.bits +% add));
            },
            OP.abs, OP.neg, OP.not => {
                const a = try m.pop();
                if (a.type.kind == .float) {
                    try m.push(.ofFloat(a.type, switch (op) {
                        OP.abs => @abs(a.float()),
                        OP.neg => -a.float(),
                        else => return error.Malformed,
                    }));
                } else try m.push(.of(a.type, switch (op) {
                    OP.abs => @abs(a.signed()),
                    OP.neg => 0 -% a.bits,
                    else => ~a.bits,
                }));
            },
            OP.@"and", OP.div, OP.minus, OP.mod, OP.mul, OP.@"or", OP.plus, OP.shl, OP.shr, OP.shra, OP.xor => {
                const b = try m.pop();
                const a = try m.pop();
                try m.push(try binary(op, a, b));
            },
            OP.eq, OP.ge, OP.gt, OP.le, OP.lt, OP.ne => {
                const b = try m.pop();
                const a = try m.pop();
                const o = if (a.type.kind == .float)
                    // NaN is unequal to everything.
                    (if (std.math.isNan(a.float()) or std.math.isNan(b.float())) null else std.math.order(a.float(), b.float()))
                else if (a.type.kind == .unsigned) std.math.order(a.bits, b.bits) else std.math.order(a.signed(), b.signed());
                const yes = if (o) |x| x.compare(switch (op) {
                    OP.eq => .eq,
                    OP.ge => .gte,
                    OP.gt => .gt,
                    OP.le => .lte,
                    OP.lt => .lt,
                    else => .neq,
                }) else op == OP.ne;
                try m.generic(@intFromBool(yes));
            },
            OP.skip, OP.bra => {
                const by = try r.int(i16);
                if (op == OP.bra and (try m.pop()).bits == 0) continue;
                const to = @as(i64, @intCast(r.at)) + by;
                if (to < 0 or to > code.len) return error.Malformed;
                r.at = @intCast(to);
            },
            OP.nop => {},
            // With one address space there is nothing to choose.
            OP.convert, OP.reinterpret, OP.GNU_convert, OP.GNU_reinterpret => {
                const entry = try r.uleb();
                const t: Type = if (entry == 0) .{} else try c.baseType(entry);
                const a = try m.pop();
                try m.push(if (op == OP.convert or op == OP.GNU_convert) try convert(a, t) else .of(t, a.bits));
            },
            OP.regval_type, OP.GNU_regval_type => {
                const i = try r.uleb();
                const t = try c.baseType(try r.uleb());
                try m.push(.of(t, c.registers.get(i) orelse return error.Unavailable));
            },
            OP.const_type, OP.GNU_const_type => {
                const t = try c.baseType(try r.uleb());
                const n = try r.int(u8);
                try m.push(.of(t, try r.sized(n)));
            },
            OP.entry_value, OP.GNU_entry_value => try m.generic(try c.ask("entryValue", try r.take(try r.uleb()))),

            // From here on: where the object is.
            OP.reg0...OP.reg31 => at = .{ .register = op - OP.reg0 },
            OP.regx => at = .{ .register = try r.uleb() },
            OP.implicit_value => at = .{ .bytes = try r.take(try r.uleb()) },
            OP.stack_value => at = .{ .value = (try m.pop()).bits },
            OP.implicit_pointer, OP.GNU_implicit_pointer => {
                // In version 2 a reference had the size of an address.
                const entry = if (c.version == 2) try r.sized(c.address_size) else try r.offset(c.wide);
                at = .{ .implicit_pointer = .{ .entry = entry, .offset = try r.sleb() } };
            },
            OP.piece, OP.bit_piece => {
                var p: Piece = .{ .at = undefined };
                p.size = if (op == OP.piece) std.math.mul(u64, try r.uleb(), 8) catch return error.Malformed else try r.uleb();
                if (op == OP.bit_piece) p.offset = try r.uleb();
                p.at = at orelse if (m.n > 0) .{ .address = (try m.pop()).bits } else .optimized_out;
                if (p.size == 0) return error.Malformed;
                if (pieces == out.len) return error.Unsupported;
                out[pieces] = p;
                pieces += 1;
                at = null;
            },
            else => return error.Unsupported,
        }
        // Only a piece can follow the place of an object.
        if (at != null and r.left() > 0 and code[r.at] != OP.piece and code[r.at] != OP.bit_piece) return error.Malformed;
    }
    if (pieces > 0) {
        if (at != null) return error.Malformed;
        return out[0..pieces];
    }
    if (out.len == 0) return error.Unsupported;
    out[0] = .{ .at = at orelse .{ .address = (try m.pop()).bits } };
    return out[0..1];
}

fn binary(op: u8, a: Value, b: Value) Error!Value {
    const t = a.type;
    if (t.kind == .float) {
        if (b.type.kind != .float) return error.Malformed;
        return .ofFloat(t, switch (op) {
            OP.plus => a.float() + b.float(),
            OP.minus => a.float() - b.float(),
            OP.mul => a.float() * b.float(),
            OP.div => a.float() / b.float(),
            else => return error.Malformed,
        });
    }
    const width: u64 = 8 * @as(u64, t.size);
    return .of(t, switch (op) {
        OP.@"and" => a.bits & b.bits,
        OP.@"or" => a.bits | b.bits,
        OP.xor => a.bits ^ b.bits,
        OP.plus => a.bits +% b.bits,
        OP.minus => a.bits -% b.bits,
        OP.mul => a.bits *% b.bits,
        OP.shl => if (b.bits >= width) 0 else a.bits << @intCast(b.bits),
        OP.shr => if (b.bits >= width) 0 else a.bits >> @intCast(b.bits),
        OP.shra => @bitCast(a.signed() >> @intCast(@min(b.bits, 63))),
        OP.div => d: {
            if (b.bits == 0) return error.Malformed;
            if (t.kind == .unsigned) break :d a.bits / b.bits;
            // The lowest number divided by -1 wraps around to itself.
            if (b.signed() == -1) break :d 0 -% a.bits;
            break :d @bitCast(@divTrunc(a.signed(), b.signed()));
        },
        OP.mod => d: {
            if (b.bits == 0) return error.Malformed;
            if (t.kind != .signed) break :d a.bits % b.bits;
            if (b.signed() == -1) break :d 0;
            break :d @bitCast(@rem(a.signed(), b.signed()));
        },
        else => unreachable,
    });
}

fn convert(a: Value, t: Type) Error!Value {
    if (a.type.kind == .float) {
        const x = a.float();
        return switch (t.kind) {
            .float => .ofFloat(t, x),
            .signed => .of(t, @bitCast(std.math.lossyCast(i64, x))),
            else => .of(t, std.math.lossyCast(u64, x)),
        };
    }
    if (t.kind == .float) return .ofFloat(t, if (a.type.kind == .signed) @floatFromInt(a.signed()) else @floatFromInt(a.bits));
    return .of(t, if (a.type.kind == .signed) @bitCast(a.signed()) else a.bits);
}

const nothing: machine.Memory = .{ .ctx = undefined, .readFn = struct {
    fn none(_: *anyopaque, _: u64, _: []u8) bool {
        return false;
    }
}.none };

test "the stack operations of DWARF 5, D.1.2" {
    // The table's stack is 17, 29, 1000 with 17 on top; here the bottom comes first.
    const regs: machine.Registers = .{ .arch = .x86_64 };
    const c: Context = .{ .registers = &regs, .memory = nothing };
    const start = [_]u8{ OP.const2u, 0xe8, 3, OP.lit0 + 29, OP.lit0 + 17 };
    const T = struct { []const u8, u64 };
    for ([_]T{
        .{ &.{OP.dup}, 17 },
        .{ &.{OP.drop}, 29 },
        .{ &.{ OP.pick, 2 }, 1000 },
        .{ &.{OP.over}, 29 },
        .{ &.{OP.swap}, 29 },
        .{ &.{OP.rot}, 29 },
        .{ &.{ OP.rot, OP.drop }, 1000 },
        .{ &.{ OP.rot, OP.drop, OP.drop }, 17 },
    }) |t| {
        var b: [16]u8 = undefined;
        const code = try std.fmt.bufPrint(&b, "{s}{s}", .{ &start, t[0] });
        try std.testing.expectEqual(t[1], try value(code, &c));
    }
}

test "the examples of DWARF 5, D.1.3 and 2.6.1.1" {
    var regs: machine.Registers = .{ .arch = .x86_64 };
    regs.set(3, 0x1000);
    const c: Context = .{ .registers = &regs, .memory = nothing, .frame_base = 0x7000 };
    var out: [4]Piece = undefined;
    // DW_OP_reg3
    try std.testing.expectEqual(3, (try run(&.{OP.reg3}, &c, &out))[0].at.register);
    // DW_OP_regx 54
    try std.testing.expectEqual(54, (try run(&.{ OP.regx, 54 }, &c, &out))[0].at.register);
    // DW_OP_breg11 44, here with register 3
    try std.testing.expectEqual(0x1000 + 44, (try run(&.{ OP.breg3, 44 }, &c, &out))[0].at.address);
    // DW_OP_fbreg -50
    try std.testing.expectEqual(0x7000 - 50, (try run(&.{ OP.fbreg, 0x4e }, &c, &out))[0].at.address);
    // DW_OP_reg3 DW_OP_piece 4 DW_OP_reg10 DW_OP_piece 2
    const p = try run(&.{ OP.reg3, OP.piece, 4, OP.reg10, OP.piece, 2 }, &c, &out);
    try std.testing.expectEqual(2, p.len);
    try std.testing.expectEqual(32, p[0].size);
    try std.testing.expectEqual(10, p[1].at.register);
    // DW_OP_lit1 DW_OP_stack_value DW_OP_piece 4 DW_OP_breg3 0 DW_OP_breg4 0 ... with one register
    const q = try run(&.{ OP.lit1, OP.stack_value, OP.piece, 4, OP.breg3, 0, OP.stack_value, OP.piece, 4 }, &c, &out);
    try std.testing.expectEqual(1, q[0].at.value);
    try std.testing.expectEqual(0x1000, q[1].at.value);
    // Nothing at all: optimized out.
    try std.testing.expectEqual(.optimized_out, std.meta.activeTag((try run("", &c, &out))[0].at));
}

test "expressions that never end, divide by zero or use what is not there" {
    var regs: machine.Registers = .{ .arch = .x86_64 };
    const c: Context = .{ .registers = &regs, .memory = nothing };
    try std.testing.expectError(error.TooMuchWork, value(&.{ OP.skip, 0xfd, 0xff }, &c));
    try std.testing.expectError(error.Malformed, value(&.{ OP.lit0, OP.lit0, OP.div }, &c));
    try std.testing.expectError(error.Malformed, value(&.{ OP.lit0, OP.lit0, OP.mod }, &c));
    try std.testing.expectError(error.Malformed, value(&.{OP.plus}, &c));
    try std.testing.expectError(error.Malformed, value(&.{ OP.lit0, OP.dup, OP.skip, 0xfc, 0xff }, &c));
    try std.testing.expectError(error.Unavailable, value(&.{ OP.breg0, 0 }, &c));
    try std.testing.expectError(error.BadAddress, value(&.{ OP.lit0, OP.deref }, &c));
    try std.testing.expectError(error.Malformed, value(&.{ OP.skip, 0, 0x80 }, &c));
    // The lowest number divided by -1.
    try std.testing.expectEqual(1 << 63, try value(&.{ OP.lit1, OP.const1u, 63, OP.shl, OP.const1s, 0xff, OP.div }, &c));
}
