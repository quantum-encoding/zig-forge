//! The part of the interpreter that runs hot code: program counter, stack pointer and budget
//! stay in registers, and an instruction is handled only when it cannot allocate, throw, call
//! out or run native code. For anything else `run` returns with the frame pointing at that
//! instruction, which `vm.loop` then executes.
//!
//! Every instruction costs one work unit, as in `vm.loop`. The bytecode verifier bounds the
//! operand stack, and slices keep the bounds checks of safe builds.
//!
//! A result is computed into a constant before its slot is written: a union literal assigned to
//! a slot sets the tag first, and an operand still to be read from that slot would be lost.
const std = @import("std");
const vm = @import("vm.zig");
const number = @import("number.zig");
const convert = @import("convert.zig");
const bytecode = @import("bytecode.zig");
const typed = @import("builtins/typed_array.zig");
const Runtime = @import("runtime.zig").Runtime;
const Realm = @import("realm.zig").Realm;
const Object = @import("object.zig").Object;
const Code = bytecode.Code;
const Op = bytecode.Op;
const Value = @import("value.zig").Value;

pub fn run(rt: *Runtime) void {
    var fuel = rt.fuel;
    if (fuel == 0) return;
    const stack = rt.stack;
    var f = &rt.frames[rt.nframes - 1];
    var code = f.code;
    var ops = code.ops;
    var pc = f.pc;
    var sp = rt.sp;
    var args: usize = f.base + 2;
    var locals: usize = f.base + f.locals;
    defer {
        f.pc = pc;
        rt.sp = sp;
        rt.fuel = fuel;
    }

    go: switch (@as(Op, @enumFromInt(ops[pc]))) {
        .constant => {
            put(&stack[sp], code.consts[code.readU32(pc + 1)]);
            sp += 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .int => {
            put(&stack[sp], .{ .number = @floatFromInt(@as(i32, @bitCast(code.readU32(pc + 1)))) });
            sp += 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .undef, .null, .true, .false, .empty => |op| {
            put(&stack[sp], switch (op) {
                .undef => .undefined,
                .null => .null,
                .true => .{ .bool = true },
                .false => .{ .bool = false },
                else => .empty,
            });
            sp += 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .pop => {
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .dup => {
            put(&stack[sp], stack[sp - 1]);
            sp += 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .swap => {
            std.mem.swap(Value, &stack[sp - 1], &stack[sp - 2]);
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .pick => {
            put(&stack[sp], stack[sp - 1 - ops[pc + 1]]);
            sp += 1;
            pc += 2;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .get_arg, .get_loc => |op| {
            put(&stack[sp], stack[(if (op == .get_arg) args else locals) + code.readU16(pc + 1)]);
            sp += 1;
            pc += 3;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .get_loc_check => {
            const x = stack[locals + code.readU16(pc + 1)];
            if (x == .empty) return;
            put(&stack[sp], x);
            sp += 1;
            pc += 3;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .put_arg, .put_loc => |op| {
            sp -= 1;
            put(&stack[(if (op == .put_arg) args else locals) + code.readU16(pc + 1)], stack[sp]);
            pc += 3;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .put_loc_check => {
            const p = &stack[locals + code.readU16(pc + 1)];
            if (p.* == .empty) return;
            sp -= 1;
            put(p, stack[sp]);
            pc += 3;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .get_env, .get_env_check => |op| {
            const depth = code.readU16(pc + 1);
            if (depth >= vm.far) return;
            const x = vm.envAt(f, depth).slots[code.readU16(pc + 3)];
            if (op == .get_env_check and x == .empty) return;
            put(&stack[sp], x);
            sp += 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .put_env, .put_env_check => |op| {
            const depth = code.readU16(pc + 1);
            if (depth >= vm.far) return;
            const p = &vm.envAt(f, depth).slots[code.readU16(pc + 3)];
            if (op == .put_env_check and p.* == .empty) return;
            sp -= 1;
            put(p, stack[sp]);
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .get_global => {
            const p = code.caches[code.readU32(pc + 1)].global(rt, false) orelse return;
            put(&stack[sp], p.*);
            sp += 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .put_global => {
            const p = code.caches[code.readU32(pc + 1)].global(rt, true) orelse return;
            sp -= 1;
            put(p, stack[sp]);
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .get_field => {
            const x = stack[sp - 1];
            const r = field(rt, code, code.readU32(pc + 1), x) orelse return;
            put(&stack[sp - 1], r);
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .get_method => {
            const x = stack[sp - 1];
            const r = field(rt, code, code.readU32(pc + 1), x) orelse return;
            put(&stack[sp - 1], r);
            put(&stack[sp], x);
            sp += 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .set_field => {
            const o = stack[sp - 2];
            const x = stack[sp - 1];
            if (o != .object or !code.caches[code.readU32(pc + 1)].set(o.object, x)) return;
            sp -= 1;
            put(&stack[sp - 1], x);
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .def_field => {
            if (!code.caches[code.readU32(pc + 1)].define(stack[sp - 2].object, stack[sp - 1])) return;
            sp -= 1;
            pc += 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .get_elem => {
            const o = stack[sp - 2];
            const k = stack[sp - 1];
            const r = element(o, k) orelse return;
            put(&stack[sp - 2], r);
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .set_elem => {
            const x = stack[sp - 1];
            if (!vm.setDense(stack[sp - 3], stack[sp - 2], x) and !setTyped(stack[sp - 3], stack[sp - 2], x)) return;
            sp -= 2;
            put(&stack[sp - 1], x);
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        // Numbers and strings convert the same way every time.
        .to_key, .to_propkey => {
            if (stack[sp - 1] != .number and stack[sp - 1] != .string) return;
            if (ops[pc] == @intFromEnum(Op.to_key) and stack[sp - 2].isNullish()) return;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .add, .sub, .mul, .div, .bit_and, .bit_or, .bit_xor, .shl, .sar, .shr => |op| {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (a != .number or b != .number) return;
            const r = if (op == .add) a.number + b.number else vm.arith(op, a.number, b.number);
            put(&stack[sp - 2], .{ .number = r });
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .mod => {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (a != .number or b != .number) return;
            const r = remainder(a.number, b.number);
            put(&stack[sp - 2], .{ .number = r });
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .lt, .le, .gt, .ge => |op| {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            if (a != .number or b != .number) return;
            const r = switch (op) {
                .lt => a.number < b.number,
                .le => a.number <= b.number,
                .gt => a.number > b.number,
                else => a.number >= b.number,
            };
            const next = ops[pc + 1];
            if ((next == @intFromEnum(Op.jf) or next == @intFromEnum(Op.jt)) and fuel > 2) {
                // Both instructions at once: the result never reaches the stack.
                sp -= 2;
                pc = if (r == (next == @intFromEnum(Op.jt))) code.readU32(pc + 2) else pc + 6;
                fuel -= 2;
                continue :go @enumFromInt(ops[pc]);
            }
            put(&stack[sp - 2], .{ .bool = r });
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .eq, .ne, .seq, .sne => |op| {
            const a = stack[sp - 2];
            const b = stack[sp - 1];
            const same = identical(a, b) orelse return;
            const r = same == (op == .eq or op == .seq);
            const next = ops[pc + 1];
            if ((next == @intFromEnum(Op.jf) or next == @intFromEnum(Op.jt)) and fuel > 2) {
                sp -= 2;
                pc = if (r == (next == @intFromEnum(Op.jt))) code.readU32(pc + 2) else pc + 6;
                fuel -= 2;
                continue :go @enumFromInt(ops[pc]);
            }
            put(&stack[sp - 2], .{ .bool = r });
            sp -= 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .neg, .plus, .inc, .dec, .bit_not, .to_numeric => |op| {
            const x = stack[sp - 1];
            if (x != .number) return;
            const n = x.number;
            const r = switch (op) {
                .neg => -n,
                .inc => n + 1,
                .dec => n - 1,
                .bit_not => @as(f64, @floatFromInt(~number.toInt32(n))),
                else => n,
            };
            put(&stack[sp - 1], .{ .number = r });
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .not => {
            const t = truth(stack[sp - 1]) orelse return;
            put(&stack[sp - 1], .{ .bool = !t });
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .typeof => {
            const s = convert.typeOf(rt, stack[sp - 1]);
            put(&stack[sp - 1], .{ .string = s });
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .jmp => {
            pc = code.readU32(pc + 1);
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .jt, .jf => |op| {
            const t = truth(stack[sp - 1]) orelse return;
            sp -= 1;
            pc = if (t == (op == .jt)) code.readU32(pc + 1) else pc + 5;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        inline .or_jmp, .and_jmp, .coalesce_jmp, .default_jmp => |op| {
            const x = stack[sp - 1];
            const jump = switch (op) {
                .or_jmp => truth(x) orelse return,
                .and_jmp => !(truth(x) orelse return),
                .coalesce_jmp => !x.isNullish(),
                else => x != .undefined,
            };
            if (jump) {
                pc = code.readU32(pc + 1);
            } else {
                sp -= 1;
                pc += 5;
            }
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        .push_this => {
            const x = stack[f.base + 1];
            if (!code.kind.strict and x != .object) return;
            put(&stack[sp], x);
            sp += 1;
            pc += 1;
            fuel -= 1;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        // As vm.pushFrame, for a callee and a stack that cannot make it fail.
        .call => {
            const argc: usize = code.readU16(pc + 1);
            const callee = stack[sp - argc - 2];
            if (callee != .object or callee.object.data != .closure) return;
            const c = &callee.object.data.closure;
            const to = c.code;
            if (to.kind.class_constructor) return;
            const pad = @as(usize, to.nparams) -| argc;
            const more = pad + to.nlocals;
            if (rt.nframes == rt.frames.len or stack.len - sp < more + to.max_stack + 8) return;
            const units = 1 + more / 8;
            if (fuel <= units) return;
            fuel -= units;
            f.pc = pc + 3;
            const base = sp - argc - 2;
            @memset(stack[sp..][0..more], .undefined);
            sp += more;
            f = &rt.frames[rt.nframes];
            f.* = .{
                .code = to,
                .func = callee.object,
                .env = c.env,
                .base = @intCast(base),
                .argc = @intCast(argc),
                .locals = @intCast(2 + argc + pad),
                .entry = false,
                .prev_realm = rt.realm,
            };
            rt.nframes += 1;
            rt.realm = to.realm;
            code = to;
            ops = to.ops;
            args = base + 2;
            locals = base + 2 + argc + pad;
            pc = 0;
            continue :go @enumFromInt(ops[pc]);
        },
        .ret_value => {
            const x = stack[sp - 1];
            if (f.entry or f.co != null or (f.new_target != null and x != .object)) return;
            fuel -= 1;
            sp = f.base;
            rt.realm = f.prev_realm;
            put(&stack[sp], x);
            sp += 1;
            rt.nframes -= 1;
            f = &rt.frames[rt.nframes - 1];
            code = f.code;
            ops = code.ops;
            pc = f.pc;
            args = f.base + 2;
            locals = f.base + f.locals;
            if (fuel == 0) return;
            continue :go @enumFromInt(ops[pc]);
        },
        else => return,
    }
}

/// Store all of a value at once. Written as payload and tag, it would be read back whole before
/// the two writes have left the store buffer, and the processor would wait for them.
inline fn put(p: *Value, x: Value) void {
    const Whole = @Vector(2, u64);
    comptime std.debug.assert(@sizeOf(Value) == @sizeOf(Whole));
    var y = x;
    @as(*align(@alignOf(Value)) Whole, @ptrCast(p)).* = @as(*align(@alignOf(Value)) Whole, @ptrCast(&y)).*;
}

inline fn field(rt: *const Runtime, code: *const Code, i: u32, x: Value) ?Value {
    switch (x) {
        .object => |o| {
            const c = &code.caches[i];
            if (c.get(o)) |r| return r;
            if (o.data == .array and code.keys[i].isString(rt.atom(.length))) return .{ .number = @floatFromInt(o.array_len) };
            // A site that sees several shapes: looking up a data property has no side effects.
            return c.refill(rt, o, code.keys[i]);
        },
        .string => |s| {
            if (code.keys[i].isString(rt.atom(.length))) return .{ .number = @floatFromInt(s.len) };
            return inherited(rt, code, i, .string_prototype);
        },
        .number => return inherited(rt, code, i, .number_prototype),
        else => return null,
    }
}

/// A property a primitive takes from its prototype.
inline fn inherited(rt: *const Runtime, code: *const Code, i: u32, slot: Realm.Slot) ?Value {
    const p = rt.realm.get(slot);
    const c = &code.caches[i];
    return c.get(p) orelse c.refill(rt, p, code.keys[i]);
}

/// ToBoolean where it needs no more than the value.
inline fn truth(x: Value) ?bool {
    return switch (x) {
        .bool => |b| b,
        .number => |n| n == n and n != 0,
        .undefined, .null => false,
        .string => |s| s.len != 0,
        .object => |o| if (o.flags.html_dda) null else true,
        else => null,
    };
}

/// Equality, loose and strict alike, for operands of one kind that need no reading.
inline fn identical(a: Value, b: Value) ?bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return null;
    return switch (a) {
        .number => |n| n == b.number,
        .bool => |x| x == b.bool,
        .undefined, .null => true,
        .object => |o| o == b.object,
        .string => |s| if (s == b.string) true else if (s.len != b.string.len) false else null,
        else => null,
    };
}

/// The remainder of small integers without a division of doubles.
inline fn remainder(a: f64, b: f64) f64 {
    if (a >= 0 and a <= 0x7fffffff and b >= 1 and b <= 0x7fffffff) {
        const i: u32 = @intFromFloat(a);
        const j: u32 = @intFromFloat(b);
        if (@as(f64, @floatFromInt(i)) == a and @as(f64, @floatFromInt(j)) == b and !(i == 0 and std.math.signbit(a)))
            return @floatFromInt(i % j);
    }
    return vm.remainder(a, b);
}

/// `k` as an index below `len`.
inline fn index(k: Value, len: usize) ?usize {
    if (k != .number or !(k.number >= 0 and k.number < @as(f64, @floatFromInt(len)))) return null;
    const i: usize = @intFromFloat(k.number);
    return if (@as(f64, @floatFromInt(i)) == k.number and !(i == 0 and std.math.signbit(k.number))) i else null;
}

inline fn element(o: Value, k: Value) ?Value {
    if (o != .object) return null;
    switch (o.object.data) {
        .proxy, .mapped_arguments => return null,
        .typed_array => |t| {
            const i = index(k, typed.length(t) orelse return null) orelse return null;
            const size = t.kind.size();
            const bytes = t.buffer.data.array_buffer.slice()[t.offset + i * size ..][0..size];
            return typed.loadNumber(t.kind, bytes);
        },
        else => {
            const e = o.object.elements.items;
            const x = e[index(k, e.len) orelse return null];
            return if (x == .empty) null else x;
        },
    }
}

inline fn setTyped(o: Value, k: Value, x: Value) bool {
    if (o != .object or o.object.data != .typed_array or x != .number) return false;
    const t = o.object.data.typed_array;
    const i = index(k, typed.length(t) orelse return false) orelse return false;
    const raw = typed.numberToRaw(t.kind, x.number) orelse return false;
    typed.store(t.kind, t.buffer.data.array_buffer.slice()[t.offset + i * t.kind.size() ..], raw, .little);
    return true;
}
