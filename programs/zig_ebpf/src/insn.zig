//! The instruction set of RFC 9669, plus the load-acquire and store-release that Linux 6.15
//! and LLVM 21 added. `Insn` is what is stored: eight little-endian bytes. `Op` is what it
//! means. `decode` is strict: a field that an instruction does not use has to be zero, as
//! section 3.1 of the RFC says and the kernel demands.

const std = @import("std");

/// r10 is the frame pointer. A stored instruction can also name the registers 11 to 15, which
/// do not exist; `decode` refuses them.
pub const Reg = enum(u4) { r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, _ };
pub const fp: Reg = .r10;

/// Has the layout of the kernel's struct on little-endian machines.
pub const Insn = packed struct(u64) {
    code: u8 = 0,
    dst: Reg = .r0,
    src: Reg = .r0,
    off: i16 = 0,
    imm: i32 = 0,

    pub fn fromBytes(b: *const [8]u8) Insn {
        return .{
            .code = b[0],
            .dst = @enumFromInt(@as(u4, @truncate(b[1]))),
            .src = @enumFromInt(@as(u4, @truncate(b[1] >> 4))),
            .off = std.mem.readInt(i16, b[2..4], .little),
            .imm = std.mem.readInt(i32, b[4..8], .little),
        };
    }

    pub fn toBytes(i: Insn) [8]u8 {
        var b: [8]u8 = undefined;
        b[0] = i.code;
        b[1] = @as(u8, @intFromEnum(i.src)) << 4 | @intFromEnum(i.dst);
        std.mem.writeInt(i16, b[2..4], i.off, .little);
        std.mem.writeInt(i32, b[4..8], i.imm, .little);
        return b;
    }
};

pub const Size = enum(u2) {
    w = 0,
    h = 1,
    b = 2,
    dw = 3,

    pub fn bytes(s: Size) u8 {
        return switch (s) {
            .b => 1,
            .h => 2,
            .w => 4,
            .dw => 8,
        };
    }
};

pub const Operand = union(enum) { reg: Reg, imm: i32 };

pub const AluOp = enum { add, sub, mul, div, sdiv, @"or", @"and", lsh, rsh, mod, smod, xor, mov, arsh };

/// `set` is "any of these bits": `dst & src != 0`.
pub const Cond = enum(u4) { eq = 1, gt = 2, ge = 3, set = 4, ne = 5, sgt = 6, sge = 7, lt = 10, le = 11, slt = 12, sle = 13 };

pub const AtomicOp = enum(i32) {
    add = 0x00,
    @"or" = 0x40,
    @"and" = 0x50,
    xor = 0xa0,
    fetch_add = 0x01,
    fetch_or = 0x41,
    fetch_and = 0x51,
    fetch_xor = 0xa1,
    xchg = 0xe1,
    cmpxchg = 0xf1,
};

pub const Op = union(enum) {
    /// 32-bit operations clear the upper half of dst.
    alu: struct { wide: bool, op: AluOp, dst: Reg, src: Operand },
    neg: struct { wide: bool, dst: Reg },
    /// Sign extension from the lower `bits` of src.
    movsx: struct { wide: bool, bits: u8, dst: Reg, src: Reg },
    /// `le` and `be` convert from or to the host's byte order; `swap` always swaps. All clear
    /// the bits above `bits`.
    swap: struct { kind: enum { le, be, swap }, bits: u8, dst: Reg },
    load: struct { size: Size, signed: bool = false, dst: Reg, src: Reg, off: i16 },
    store: struct { size: Size, dst: Reg, off: i16, src: Operand },
    atomic: struct { size: Size, op: AtomicOp, dst: Reg, off: i16, src: Reg },
    load_acquire: struct { size: Size, dst: Reg, src: Reg, off: i16 },
    store_release: struct { size: Size, dst: Reg, off: i16, src: Reg },
    /// Offsets count instructions of eight bytes from the one after the jump.
    jump: struct { wide: bool, cond: Cond, dst: Reg, src: Operand, off: i16 },
    /// `long` is the form with a 32-bit offset (`gotol`).
    goto: struct { off: i32, long: bool = false },
    call: struct { kind: enum(u4) { helper = 0, local = 1, kfunc = 2 }, imm: i32, off: i16 = 0 },
    exit,
    /// Two instructions long. `value` holds both immediates, the first in the lower half.
    ld64: struct { dst: Reg, kind: Ld64, value: u64 },
    /// The historical `r0 = *(uN *)skb[...]`, which reads the packet of a socket buffer in r6.
    packet: struct { size: Size, index: ?Reg, imm: i32 },

    pub const Ld64 = enum(u4) {
        value = 0,
        map_fd = 1,
        /// The address of byte `value >> 32` in the value of the map with this file descriptor.
        map_fd_value = 2,
        /// A kernel variable, by BTF id and module.
        var_addr = 3,
        /// A function of the same program, by its distance from the next instruction.
        code_addr = 4,
        map_idx = 5,
        map_idx_value = 6,
    };
};

pub const Error = error{
    UnknownOpcode,
    BadRegister,
    /// A field is set that this instruction does not use, or has a value it cannot have.
    ReservedField,
    /// The second half of a 64-bit immediate is missing or has more than an immediate in it.
    BadLd64,
};

pub fn errorText(e: Error) []const u8 {
    return switch (e) {
        error.UnknownOpcode => "there is no instruction with this opcode",
        error.BadRegister => "it names a register above r10",
        error.ReservedField => "a field is set that this instruction does not use, or to a value it does not have",
        error.BadLd64 => "the second half of the 64-bit immediate is missing or malformed",
    };
}

pub const Decoded = struct {
    op: Op,
    /// 1, or 2 for `ld64`.
    len: u2 = 1,
};

const class = struct {
    const ld = 0;
    const ldx = 1;
    const st = 2;
    const stx = 3;
    const alu = 4;
    const jmp = 5;
    const jmp32 = 6;
    const alu64 = 7;
};
const mode = struct {
    const imm = 0;
    const abs = 1;
    const ind = 2;
    const mem = 3;
    const memsx = 4;
    const atomic = 6;
};
const ld64_code = 0x18;
const load_acquire_imm = 0x100;
const store_release_imm = 0x110;

/// The instruction at `at`, which must be inside `code`.
pub fn decode(code: []const Insn, at: usize) Error!Decoded {
    const i = code[at];
    if (i.code == ld64_code) return decodeLd64(code, at);
    const cls: u3 = @truncate(i.code);
    const op: Op = switch (cls) {
        class.alu, class.alu64 => try decodeAlu(i, cls == class.alu64),
        class.jmp, class.jmp32 => try decodeJump(i, cls == class.jmp),
        else => try decodeMemory(i, cls),
    };
    if (@intFromEnum(i.dst) > 10 or @intFromEnum(i.src) > 10) return error.BadRegister;
    return .{ .op = op };
}

fn need(ok: bool) Error!void {
    if (!ok) return error.ReservedField;
}

/// The X or K operand, with the field that the other form would use cleared.
fn operand(i: Insn) Error!Operand {
    if (i.code & 8 != 0) {
        try need(i.imm == 0);
        return .{ .reg = i.src };
    }
    try need(i.src == .r0);
    return .{ .imm = i.imm };
}

fn decodeAlu(i: Insn, wide: bool) Error!Op {
    const by_reg = i.code & 8 != 0;
    const op: AluOp = switch (i.code >> 4) {
        0x0 => .add,
        0x1 => .sub,
        0x2 => .mul,
        0x3 => switch (i.off) {
            0 => .div,
            1 => .sdiv,
            else => return error.ReservedField,
        },
        0x4 => .@"or",
        0x5 => .@"and",
        0x6 => .lsh,
        0x7 => .rsh,
        0x8 => {
            if (by_reg) return error.UnknownOpcode;
            try need(i.src == .r0 and i.off == 0 and i.imm == 0);
            return .{ .neg = .{ .wide = wide, .dst = i.dst } };
        },
        0x9 => switch (i.off) {
            0 => .mod,
            1 => .smod,
            else => return error.ReservedField,
        },
        0xa => .xor,
        0xb => op: {
            if (i.off == 0) break :op .mov;
            try need(by_reg and i.imm == 0 and (i.off == 8 or i.off == 16 or (i.off == 32 and wide)));
            return .{ .movsx = .{ .wide = wide, .bits = @intCast(i.off), .dst = i.dst, .src = i.src } };
        },
        0xc => .arsh,
        0xd => {
            if (wide and by_reg) return error.UnknownOpcode;
            try need(i.src == .r0 and i.off == 0 and (i.imm == 16 or i.imm == 32 or i.imm == 64));
            return .{ .swap = .{ .kind = if (wide) .swap else if (by_reg) .be else .le, .bits = @intCast(i.imm), .dst = i.dst } };
        },
        else => return error.UnknownOpcode,
    };
    switch (op) {
        .div, .sdiv, .mod, .smod => {},
        else => try need(i.off == 0),
    }
    return .{ .alu = .{ .wide = wide, .op = op, .dst = i.dst, .src = try operand(i) } };
}

fn decodeJump(i: Insn, wide: bool) Error!Op {
    const by_reg = i.code & 8 != 0;
    switch (i.code >> 4) {
        0x0 => {
            if (by_reg) return error.UnknownOpcode;
            try need(i.dst == .r0 and i.src == .r0 and (if (wide) i.imm == 0 else i.off == 0));
            return .{ .goto = if (wide) .{ .off = i.off } else .{ .off = i.imm, .long = true } };
        },
        0x8 => {
            if (by_reg or !wide) return error.UnknownOpcode;
            try need(i.dst == .r0 and @intFromEnum(i.src) <= 2);
            // The kernel finds the module of a kfunc through `off`.
            try need(i.off == 0 or i.src == .r2);
            return .{ .call = .{ .kind = @enumFromInt(@intFromEnum(i.src)), .imm = i.imm, .off = i.off } };
        },
        0x9 => {
            if (by_reg or !wide) return error.UnknownOpcode;
            try need(i.dst == .r0 and i.src == .r0 and i.off == 0 and i.imm == 0);
            return .exit;
        },
        0xe, 0xf => return error.UnknownOpcode,
        else => |c| return .{ .jump = .{ .wide = wide, .cond = @enumFromInt(c), .dst = i.dst, .src = try operand(i), .off = i.off } },
    }
}

fn decodeMemory(i: Insn, cls: u3) Error!Op {
    const size: Size = @enumFromInt(@as(u2, @truncate(i.code >> 3)));
    const m = i.code >> 5;
    switch (cls) {
        class.ld => {
            if ((m != mode.abs and m != mode.ind) or size == .dw) return error.UnknownOpcode;
            try need(i.dst == .r0 and i.off == 0 and (m == mode.ind or i.src == .r0));
            return .{ .packet = .{ .size = size, .index = if (m == mode.ind) i.src else null, .imm = i.imm } };
        },
        class.ldx => {
            if (m != mode.mem and !(m == mode.memsx and size != .dw)) return error.UnknownOpcode;
            try need(i.imm == 0);
            return .{ .load = .{ .size = size, .signed = m == mode.memsx, .dst = i.dst, .src = i.src, .off = i.off } };
        },
        class.st => {
            if (m != mode.mem) return error.UnknownOpcode;
            try need(i.src == .r0);
            return .{ .store = .{ .size = size, .dst = i.dst, .off = i.off, .src = .{ .imm = i.imm } } };
        },
        class.stx => {
            if (m == mode.mem) {
                try need(i.imm == 0);
                return .{ .store = .{ .size = size, .dst = i.dst, .off = i.off, .src = .{ .reg = i.src } } };
            }
            if (m != mode.atomic) return error.UnknownOpcode;
            switch (i.imm) {
                load_acquire_imm => return .{ .load_acquire = .{ .size = size, .dst = i.dst, .src = i.src, .off = i.off } },
                store_release_imm => return .{ .store_release = .{ .size = size, .dst = i.dst, .off = i.off, .src = i.src } },
                else => {},
            }
            if (size != .w and size != .dw) return error.UnknownOpcode;
            const op = std.enums.fromInt(AtomicOp, i.imm) orelse return error.ReservedField;
            return .{ .atomic = .{ .size = size, .op = op, .dst = i.dst, .off = i.off, .src = i.src } };
        },
        else => unreachable,
    }
}

fn decodeLd64(code: []const Insn, at: usize) Error!Decoded {
    const i = code[at];
    if (at + 1 >= code.len) return error.BadLd64;
    const j = code[at + 1];
    if (j.code != 0 or j.dst != .r0 or j.src != .r0 or j.off != 0) return error.BadLd64;
    if (@intFromEnum(i.dst) > 10) return error.BadRegister;
    const kind = std.enums.fromInt(Op.Ld64, @intFromEnum(i.src)) orelse return error.ReservedField;
    try need(i.off == 0);
    switch (kind) {
        .map_fd, .map_idx, .code_addr => try need(j.imm == 0),
        else => {},
    }
    const value = @as(u64, @as(u32, @bitCast(j.imm))) << 32 | @as(u32, @bitCast(i.imm));
    return .{ .op = .{ .ld64 = .{ .dst = i.dst, .kind = kind, .value = value } }, .len = 2 };
}

pub const Encoded = struct {
    insns: [2]Insn,
    len: u2 = 1,

    pub fn slice(e: *const Encoded) []const Insn {
        return e.insns[0..e.len];
    }
};

/// The inverse of `decode`. An `Op` can hold combinations that no instruction has, such as a
/// sign extension from 7 bits; `decode` refuses what comes out of those.
pub fn encode(op: Op) Encoded {
    const one: Insn = switch (op) {
        .alu => |a| alu: {
            const code: u8, const off: i16 = switch (a.op) {
                .add => .{ 0x00, 0 },
                .sub => .{ 0x10, 0 },
                .mul => .{ 0x20, 0 },
                .div => .{ 0x30, 0 },
                .sdiv => .{ 0x30, 1 },
                .@"or" => .{ 0x40, 0 },
                .@"and" => .{ 0x50, 0 },
                .lsh => .{ 0x60, 0 },
                .rsh => .{ 0x70, 0 },
                .mod => .{ 0x90, 0 },
                .smod => .{ 0x90, 1 },
                .xor => .{ 0xa0, 0 },
                .mov => .{ 0xb0, 0 },
                .arsh => .{ 0xc0, 0 },
            };
            break :alu with(a.src, .{ .code = code | aluClass(a.wide), .dst = a.dst, .off = off });
        },
        .neg => |n| .{ .code = 0x80 | aluClass(n.wide), .dst = n.dst },
        .movsx => |m| .{ .code = 0xb8 | aluClass(m.wide), .dst = m.dst, .src = m.src, .off = m.bits },
        .swap => |s| .{ .code = switch (s.kind) {
            .le => 0xd4,
            .be => 0xdc,
            .swap => 0xd7,
        }, .dst = s.dst, .imm = s.bits },
        .load => |l| .{ .code = memCode(class.ldx, if (l.signed) mode.memsx else mode.mem, l.size), .dst = l.dst, .src = l.src, .off = l.off },
        .store => |s| switch (s.src) {
            .reg => |r| .{ .code = memCode(class.stx, mode.mem, s.size), .dst = s.dst, .src = r, .off = s.off },
            .imm => |v| .{ .code = memCode(class.st, mode.mem, s.size), .dst = s.dst, .off = s.off, .imm = v },
        },
        .atomic => |a| .{ .code = memCode(class.stx, mode.atomic, a.size), .dst = a.dst, .src = a.src, .off = a.off, .imm = @intFromEnum(a.op) },
        .load_acquire => |a| .{ .code = memCode(class.stx, mode.atomic, a.size), .dst = a.dst, .src = a.src, .off = a.off, .imm = load_acquire_imm },
        .store_release => |a| .{ .code = memCode(class.stx, mode.atomic, a.size), .dst = a.dst, .src = a.src, .off = a.off, .imm = store_release_imm },
        .jump => |j| with(j.src, .{ .code = @as(u8, @intFromEnum(j.cond)) << 4 | @as(u8, if (j.wide) class.jmp else class.jmp32), .dst = j.dst, .off = j.off }),
        .goto => |g| if (g.long) .{ .code = class.jmp32, .imm = g.off } else .{ .code = class.jmp, .off = std.math.cast(i16, g.off) orelse return .{ .insns = .{ .{ .code = class.jmp32, .imm = g.off }, .{} } } },
        .call => |c| .{ .code = 0x85, .src = @enumFromInt(@intFromEnum(c.kind)), .off = c.off, .imm = c.imm },
        .exit => .{ .code = 0x95 },
        .ld64 => |l| return .{ .insns = .{
            .{ .code = ld64_code, .dst = l.dst, .src = @enumFromInt(@intFromEnum(l.kind)), .imm = @bitCast(@as(u32, @truncate(l.value))) },
            .{ .imm = @bitCast(@as(u32, @truncate(l.value >> 32))) },
        }, .len = 2 },
        .packet => |p| .{ .code = memCode(class.ld, if (p.index == null) mode.abs else mode.ind, p.size), .src = p.index orelse .r0, .imm = p.imm },
    };
    return .{ .insns = .{ one, .{} } };
}

fn aluClass(wide: bool) u8 {
    return if (wide) class.alu64 else class.alu;
}

fn memCode(cls: u8, m: u8, size: Size) u8 {
    return m << 5 | @as(u8, @intFromEnum(size)) << 3 | cls;
}

fn with(o: Operand, i: Insn) Insn {
    var r = i;
    switch (o) {
        .reg => |s| {
            r.code |= 8;
            r.src = s;
        },
        .imm => |v| r.imm = v,
    }
    return r;
}

/// The conformance groups of RFC 9669 section 2.4. `post_rfc` is not one of them: it is what
/// came after the RFC.
pub const Group = enum { base32, base64, atomic32, atomic64, divmul32, divmul64, packet, post_rfc };

pub fn group(op: Op) Group {
    return switch (op) {
        .alu => |a| switch (a.op) {
            .mul, .div, .sdiv, .mod, .smod => if (a.wide) .divmul64 else .divmul32,
            else => if (a.wide) .base64 else .base32,
        },
        .neg => |n| if (n.wide) .base64 else .base32,
        .movsx => |m| if (m.wide) .base64 else .base32,
        .swap => |s| if (s.bits == 64) .base64 else .base32,
        .load => |l| if (l.size == .dw or l.signed) .base64 else .base32,
        .store => |s| if (s.size == .dw) .base64 else .base32,
        .atomic => |a| if (a.size == .dw) .atomic64 else .atomic32,
        .load_acquire, .store_release => .post_rfc,
        .jump => |j| if (j.wide) .base64 else .base32,
        .goto, .call, .exit => .base32,
        .ld64 => .base64,
        .packet => .packet,
    };
}

/// Whole instructions from bytes; null when the length is not a multiple of eight or the
/// instructions do not fit in `out`.
pub fn fromBytes(bytes: []const u8, out: []Insn) ?[]Insn {
    if (bytes.len % 8 != 0 or bytes.len / 8 > out.len) return null;
    const n = bytes.len / 8;
    for (out[0..n], 0..) |*i, k| i.* = .fromBytes(bytes[k * 8 ..][0..8]);
    return out[0..n];
}
