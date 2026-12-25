//! Programs written in Zig.
//!
//!     var b: Builder = .init(gpa);
//!     defer b.deinit();
//!     const drop = b.label();
//!     b.load(.w, .r2, .r1, 4);
//!     b.jump(.r2, .eq, 0, drop);
//!     b.ret(2);
//!     b.place(drop);
//!     b.ret(1);
//!     const code = try b.finish();
//!
//! No call but `finish` returns an error: the first mistake is kept and reported there, with
//! the instruction it was made at in `failed_at`.

const std = @import("std");
const insn = @import("insn.zig");
const asm_ = @import("asm.zig");
const Insn = insn.Insn;
const Op = insn.Op;
const Reg = insn.Reg;
const Allocator = std.mem.Allocator;

pub const Label = enum(u32) { _ };

pub const Error = error{
    OutOfMemory,
    /// A label was used and never placed.
    LabelNotPlaced,
    LabelPlacedTwice,
    /// A conditional jump reaches 32767 instructions.
    JumpTooFar,
    /// `encode` made something of an `Op` that is no instruction.
    BadInstruction,
    TooManyInstructions,
};

const unplaced = std.math.maxInt(u32);

pub const Builder = struct {
    gpa: Allocator,
    insns: std.ArrayList(Insn) = .empty,
    /// Where each label is, or `unplaced`.
    labels: std.ArrayList(u32) = .empty,
    uses: std.ArrayList(Use) = .empty,
    failure: ?Error = null,
    failed_at: usize = 0,

    const Use = struct { at: u32, label: Label, field: enum { off, imm } };

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.insns.deinit(b.gpa);
        b.labels.deinit(b.gpa);
        b.uses.deinit(b.gpa);
        b.* = undefined;
    }

    fn fail(b: *Builder, e: Error) void {
        if (b.failure != null) return;
        b.failure = e;
        b.failed_at = b.insns.items.len;
    }

    /// Resolves the jumps. The code belongs to the builder and is valid until its next change.
    pub fn finish(b: *Builder) Error![]const Insn {
        for (b.uses.items) |u| {
            if (b.failure != null) break;
            b.resolve(u) catch |e| {
                b.failure = e;
                b.failed_at = u.at;
            };
        }
        b.uses.clearRetainingCapacity();
        if (b.failure) |e| return e;
        return b.insns.items;
    }

    fn resolve(b: *Builder, u: Use) Error!void {
        const to = b.labels.items[@intFromEnum(u.label)];
        if (to == unplaced) return error.LabelNotPlaced;
        const distance = @as(i32, @intCast(to)) - @as(i32, @intCast(u.at)) - 1;
        const i = &b.insns.items[u.at];
        switch (u.field) {
            .off => i.off = std.math.cast(i16, distance) orelse return error.JumpTooFar,
            .imm => i.imm = distance,
        }
    }

    pub fn op(b: *Builder, o: Op) void {
        if (b.failure != null) return;
        const e = insn.encode(o);
        _ = insn.decode(e.slice(), 0) catch return b.fail(error.BadInstruction);
        if (b.insns.items.len + e.len > asm_.max_insns) return b.fail(error.TooManyInstructions);
        b.insns.appendSlice(b.gpa, e.slice()) catch return b.fail(error.OutOfMemory);
    }

    pub fn label(b: *Builder) Label {
        const n = b.labels.items.len;
        if (n >= unplaced) b.fail(error.TooManyInstructions) else b.labels.append(b.gpa, unplaced) catch b.fail(error.OutOfMemory);
        // After a failure nothing looks at labels.
        return @enumFromInt(@as(u32, @truncate(n)));
    }

    /// The label is the next instruction.
    pub fn place(b: *Builder, l: Label) void {
        if (b.failure != null) return;
        const slot = &b.labels.items[@intFromEnum(l)];
        if (slot.* != unplaced) return b.fail(error.LabelPlacedTwice);
        slot.* = @intCast(b.insns.items.len);
    }

    fn use(b: *Builder, l: Label, field: @FieldType(Use, "field"), o: Op) void {
        if (b.failure != null) return;
        b.uses.append(b.gpa, .{ .at = @intCast(b.insns.items.len), .label = l, .field = field }) catch return b.fail(error.OutOfMemory);
        b.op(o);
    }

    /// `src` is a register or a number, as in `b.alu(.add, .r1, 8)` and `b.alu(.add, .r1, .r2)`.
    pub fn alu(b: *Builder, o: insn.AluOp, dst: Reg, src: anytype) void {
        b.op(.{ .alu = .{ .wide = true, .op = o, .dst = dst, .src = operand(src) } });
    }

    /// 32 bits; clears the upper half of dst.
    pub fn alu32(b: *Builder, o: insn.AluOp, dst: Reg, src: anytype) void {
        b.op(.{ .alu = .{ .wide = false, .op = o, .dst = dst, .src = operand(src) } });
    }

    pub fn mov(b: *Builder, dst: Reg, src: anytype) void {
        b.alu(.mov, dst, src);
    }

    pub fn mov32(b: *Builder, dst: Reg, src: anytype) void {
        b.alu32(.mov, dst, src);
    }

    /// Any 64-bit constant, in the shortest instruction that loads it.
    pub fn constant(b: *Builder, dst: Reg, value: u64) void {
        if (value <= std.math.maxInt(u32)) return b.mov32(dst, @as(i32, @bitCast(@as(u32, @intCast(value)))));
        if (std.math.cast(i32, @as(i64, @bitCast(value)))) |v| return b.mov(dst, v);
        b.op(.{ .ld64 = .{ .dst = dst, .kind = .value, .value = value } });
    }

    pub fn toBe(b: *Builder, dst: Reg, bits: u8) void {
        b.op(.{ .swap = .{ .kind = .be, .bits = bits, .dst = dst } });
    }

    pub fn load(b: *Builder, size: insn.Size, dst: Reg, base: Reg, off: i16) void {
        b.op(.{ .load = .{ .size = size, .dst = dst, .src = base, .off = off } });
    }

    pub fn store(b: *Builder, size: insn.Size, base: Reg, off: i16, src: anytype) void {
        b.op(.{ .store = .{ .size = size, .dst = base, .off = off, .src = operand(src) } });
    }

    pub fn atomic(b: *Builder, size: insn.Size, o: insn.AtomicOp, base: Reg, off: i16, src: Reg) void {
        b.op(.{ .atomic = .{ .size = size, .op = o, .dst = base, .off = off, .src = src } });
    }

    pub fn jump(b: *Builder, dst: Reg, cond: insn.Cond, src: anytype, to: Label) void {
        b.use(to, .off, .{ .jump = .{ .wide = true, .cond = cond, .dst = dst, .src = operand(src), .off = 0 } });
    }

    pub fn jump32(b: *Builder, dst: Reg, cond: insn.Cond, src: anytype, to: Label) void {
        b.use(to, .off, .{ .jump = .{ .wide = false, .cond = cond, .dst = dst, .src = operand(src), .off = 0 } });
    }

    pub fn goto(b: *Builder, to: Label) void {
        b.use(to, .off, .{ .goto = .{ .off = 0 } });
    }

    /// Reaches everywhere, but needs Linux 6.6.
    pub fn gotoLong(b: *Builder, to: Label) void {
        b.use(to, .imm, .{ .goto = .{ .off = 0, .long = true } });
    }

    /// Another function of this program.
    pub fn callLocal(b: *Builder, to: Label) void {
        b.use(to, .imm, .{ .call = .{ .kind = .local, .imm = 0 } });
    }

    pub fn call(b: *Builder, helper: std.os.linux.BPF.Helper) void {
        b.op(.{ .call = .{ .kind = .helper, .imm = @intFromEnum(helper) } });
    }

    /// The map at `index` of the list that is given when the program is loaded or run.
    pub fn map(b: *Builder, dst: Reg, index: u32) void {
        b.op(.{ .ld64 = .{ .dst = dst, .kind = .map_idx, .value = index } });
    }

    pub fn exit(b: *Builder) void {
        b.op(.exit);
    }

    pub fn ret(b: *Builder, value: i32) void {
        b.mov(.r0, value);
        b.exit();
    }
};

fn operand(v: anytype) insn.Operand {
    return switch (@typeInfo(@TypeOf(v))) {
        .int, .comptime_int => .{ .imm = v },
        else => .{ .reg = v },
    };
}
