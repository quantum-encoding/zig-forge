//! Instructions as text, in the syntax of LLVM's BPF backend. `Assembler` reads all of it back.

const std = @import("std");
const insn = @import("insn.zig");
const Insn = insn.Insn;
const Reg = insn.Reg;
const Writer = std.Io.Writer;

pub const Helper = std.os.linux.BPF.Helper;

pub const Options = struct {
    /// "call bpf_map_lookup_elem" where LLVM has "call 0x1".
    helper_names: bool = true,
    /// Say what an immediate stands for, as in "map_fd(5)", and mark local calls and kfuncs,
    /// where LLVM prints the bare number.
    pseudo: bool = true,
};

pub fn helperName(id: i32) ?[]const u8 {
    const h = std.enums.fromInt(Helper, id) orelse return null;
    return std.enums.tagName(Helper, h);
}

/// Signed hexadecimal, as LLVM prints it.
fn hex(w: *Writer, v: i64) Writer.Error!void {
    try w.print("{s}0x{x}", .{ if (v < 0) "-" else "", @abs(v) });
}

fn reg(w: *Writer, wide: bool, r: Reg) Writer.Error!void {
    try w.print("{c}{d}", .{ @as(u8, if (wide) 'r' else 'w'), @intFromEnum(r) });
}

fn operand(w: *Writer, wide: bool, o: insn.Operand) Writer.Error!void {
    switch (o) {
        .reg => |r| try reg(w, wide, r),
        .imm => |v| try hex(w, v),
    }
}

/// "r1 + 0x8", without parentheses.
fn place(w: *Writer, base: Reg, off: i16) Writer.Error!void {
    try reg(w, true, base);
    try w.print(" {c} 0x{x}", .{ @as(u8, if (off < 0) '-' else '+'), @abs(off) });
}

fn memory(w: *Writer, signed: bool, size: insn.Size, base: Reg, off: i16) Writer.Error!void {
    try w.print("*({c}{d} *)(", .{ @as(u8, if (signed) 's' else 'u'), @as(u8, size.bytes()) * 8 });
    try place(w, base, off);
    try w.writeByte(')');
}

/// Always with a sign.
fn distance(w: *Writer, off: i64) Writer.Error!void {
    try w.print("{c}0x{x}", .{ @as(u8, if (off < 0) '-' else '+'), @abs(off) });
}

pub fn aluText(op: insn.AluOp) []const u8 {
    return switch (op) {
        .add => "+=",
        .sub => "-=",
        .mul => "*=",
        .div => "/=",
        .sdiv => "s/=",
        .@"or" => "|=",
        .@"and" => "&=",
        .lsh => "<<=",
        .rsh => ">>=",
        .mod => "%=",
        .smod => "s%=",
        .xor => "^=",
        .mov => "=",
        .arsh => "s>>=",
    };
}

pub fn condText(c: insn.Cond) []const u8 {
    return switch (c) {
        .eq => "==",
        .gt => ">",
        .ge => ">=",
        .set => "&",
        .ne => "!=",
        .sgt => "s>",
        .sge => "s>=",
        .lt => "<",
        .le => "<=",
        .slt => "s<",
        .sle => "s<=",
    };
}

pub fn writeOp(w: *Writer, op: insn.Op, options: Options) Writer.Error!void {
    switch (op) {
        .alu => |a| {
            try reg(w, a.wide, a.dst);
            try w.print(" {s} ", .{aluText(a.op)});
            try operand(w, a.wide, a.src);
        },
        .neg => |n| {
            try reg(w, n.wide, n.dst);
            try w.writeAll(" = -");
            try reg(w, n.wide, n.dst);
        },
        .movsx => |m| {
            try reg(w, m.wide, m.dst);
            try w.print(" = (s{d})", .{m.bits});
            try reg(w, m.wide, m.src);
        },
        .swap => |s| {
            const name = switch (s.kind) {
                .le => "le",
                .be => "be",
                .swap => "bswap",
            };
            try reg(w, true, s.dst);
            try w.print(" = {s}{d} ", .{ name, s.bits });
            try reg(w, true, s.dst);
        },
        .load => |l| {
            // All but the 64-bit load clear the upper half; the sign-extending ones fill it.
            try reg(w, l.size == .dw or l.signed, l.dst);
            try w.writeAll(" = ");
            try memory(w, l.signed, l.size, l.src, l.off);
        },
        .store => |s| {
            try memory(w, false, s.size, s.dst, s.off);
            try w.writeAll(" = ");
            try operand(w, s.size == .dw, s.src);
        },
        .atomic => |a| try atomic(w, a),
        .load_acquire => |a| {
            try reg(w, a.size == .dw, a.dst);
            try w.print(" = load_acquire((u{d} *)(", .{@as(u8, a.size.bytes()) * 8});
            try place(w, a.src, a.off);
            try w.writeAll("))");
        },
        .store_release => |a| {
            try w.print("store_release((u{d} *)(", .{@as(u8, a.size.bytes()) * 8});
            try place(w, a.dst, a.off);
            try w.writeAll("), ");
            try reg(w, a.size == .dw, a.src);
            try w.writeByte(')');
        },
        .jump => |j| {
            try w.writeAll("if ");
            try reg(w, j.wide, j.dst);
            try w.print(" {s} ", .{condText(j.cond)});
            try operand(w, j.wide, j.src);
            try w.writeAll(" goto ");
            try distance(w, j.off);
        },
        .goto => |g| {
            try w.writeAll(if (g.long) "gotol " else "goto ");
            try distance(w, g.off);
        },
        .call => |c| {
            try w.writeAll("call ");
            if (!options.pseudo) return hex(w, c.imm);
            switch (c.kind) {
                .helper => if (options.helper_names and helperName(c.imm) != null)
                    try w.print("bpf_{s}", .{helperName(c.imm).?})
                else if (c.imm < 0)
                    // With a sign alone it is a distance.
                    try w.print("helper({d})", .{c.imm})
                else
                    try hex(w, c.imm),
                .local => try distance(w, c.imm),
                .kfunc => {
                    try w.print("kfunc({d}", .{c.imm});
                    if (c.off != 0) try w.print(", {d}", .{c.off});
                    try w.writeByte(')');
                },
            }
        },
        .exit => try w.writeAll("exit"),
        .ld64 => |l| {
            try reg(w, true, l.dst);
            try w.writeAll(" = ");
            const lo: u32 = @truncate(l.value);
            const hi: u32 = @truncate(l.value >> 32);
            if (l.kind == .value or !options.pseudo) {
                try hex(w, @bitCast(l.value));
                return w.writeAll(" ll");
            }
            try w.print("{s}(", .{@tagName(l.kind)});
            switch (l.kind) {
                .value => unreachable,
                .code_addr => try distance(w, @as(i32, @bitCast(lo))),
                else => try w.print("{d}", .{lo}),
            }
            switch (l.kind) {
                .map_fd_value, .map_idx_value => try w.print(") + 0x{x}", .{hi}),
                .var_addr => if (hi != 0) try w.print(", {d})", .{hi}) else try w.writeByte(')'),
                else => try w.writeByte(')'),
            }
        },
        .packet => |p| {
            try w.print("r0 = *(u{d} *)skb[", .{@as(u8, p.size.bytes()) * 8});
            // LLVM has no form with both; this one is the kernel's.
            if (p.index) |r| {
                try reg(w, true, r);
                if (p.imm != 0) try w.print(" {c} 0x{x}", .{ @as(u8, if (p.imm < 0) '-' else '+'), @abs(p.imm) });
            } else try hex(w, p.imm);
            try w.writeByte(']');
        },
    }
}

fn atomic(w: *Writer, a: @FieldType(insn.Op, "atomic")) Writer.Error!void {
    const wide = a.size == .dw;
    const bits = @as(u8, a.size.bytes()) * 8;
    switch (a.op) {
        .add, .@"or", .@"and", .xor => {
            try w.writeAll("lock ");
            try memory(w, false, a.size, a.dst, a.off);
            try w.print(" {s} ", .{switch (a.op) {
                .add => "+=",
                .@"or" => "|=",
                .@"and" => "&=",
                else => "^=",
            }});
            try reg(w, wide, a.src);
        },
        .fetch_add, .fetch_or, .fetch_and, .fetch_xor => {
            try reg(w, wide, a.src);
            try w.print(" = atomic_{s}((u{d} *)(", .{ @tagName(a.op), bits });
            try place(w, a.dst, a.off);
            try w.writeAll("), ");
            try reg(w, wide, a.src);
            try w.writeByte(')');
        },
        .xchg, .cmpxchg => {
            const swap = a.op == .cmpxchg;
            try reg(w, wide, if (swap) .r0 else a.src);
            try w.print(" = {s}{s}(", .{ @tagName(a.op), if (wide) "_64" else "32_32" });
            try place(w, a.dst, a.off);
            if (swap) {
                try w.writeAll(", ");
                try reg(w, wide, .r0);
            }
            try w.writeAll(", ");
            try reg(w, wide, a.src);
            try w.writeByte(')');
        },
    }
}

/// One instruction per line. What is no instruction is printed as ".insn" with its bytes, so
/// that everything can be read back.
pub fn write(w: *Writer, code: []const Insn, options: Options) Writer.Error!void {
    var at: usize = 0;
    while (at < code.len) at += try writeAt(w, code, at, options);
}

/// The line of the instruction at `at`; returns how many it takes, 1 or 2.
pub fn writeAt(w: *Writer, code: []const Insn, at: usize, options: Options) Writer.Error!usize {
    if (insn.decode(code, at)) |d| {
        try writeOp(w, d.op, options);
        try w.writeByte('\n');
        return d.len;
    } else |_| {
        try w.print(".insn {x}\n", .{&code[at].toBytes()});
        return 1;
    }
}
