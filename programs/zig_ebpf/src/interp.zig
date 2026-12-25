//! Runs programs in user space, for tests. It does not say
//! whether the kernel would take a program. A program cannot reach anything outside what it is
//! given: addresses are
//! numbers of the interpreter's own, every access is looked up in a list of regions, and
//! `Options.steps` bounds the time.
//!
//! Addresses stay below 4 GiB, so that a context can hold them in the 32-bit fields that
//! `struct xdp_md` and `struct __sk_buff` have for `data` and `data_end`.

const std = @import("std");
const insn = @import("insn.zig");
const Insn = insn.Insn;
const Reg = insn.Reg;

pub const stack_size = 512;
pub const max_frames = 8;
pub const max_regions = 64;

pub const Region = struct {
    /// Set by `Vm.add`.
    base: u32 = 0,
    bytes: []u8,
    writable: bool = true,
};

pub const Fault = error{
    /// The instruction is not one, or the interpreter does not know it.
    BadInstruction,
    /// Execution left the program.
    OutOfProgram,
    OutOfBounds,
    ReadOnly,
    /// An atomic operation on an address that is not a multiple of its size.
    Misaligned,
    /// r10 is read only.
    FramePointerWritten,
    TooManyFrames,
    TooManySteps,
    UnknownHelper,
    /// A helper got an argument that makes no sense.
    BadArgument,
    UnknownMap,
};

/// What a program can call and load. The functions get the machine, to read and write memory
/// through `Vm.slice`.
pub const Host = struct {
    context: ?*anyopaque = null,
    helper: ?*const fn (context: ?*anyopaque, vm: *Vm, id: i32, args: [5]u64) Fault!u64 = null,
    /// What the register gets for `map_fd(id)`, `map_idx(id)` or, with an offset, their `_value`.
    map: ?*const fn (context: ?*anyopaque, vm: *Vm, kind: insn.Op.Ld64, id: u32, offset: u32) Fault!u64 = null,
};

pub const Options = struct {
    steps: u64 = 1 << 20,
    host: Host = .{},
};

pub const Vm = struct {
    code: []const Insn,
    options: Options,
    regs: [11]u64 = @splat(0),
    pc: usize = 0,
    /// The instruction that is running, or that failed.
    at: usize = 0,
    steps: u64 = 0,
    depth: usize = 0,
    frames: [max_frames - 1]Frame = undefined,
    stack: [stack_size * max_frames]u8 align(8) = @splat(0),
    regions: [max_regions]Region = undefined,
    n_regions: usize = 0,
    /// Where the next region goes.
    top: u32 = first_region,

    const Frame = struct { ret: usize, saved: [4]u64 };
    const stack_base: u32 = 0x10000;
    const first_region: u32 = 0x100000;
    /// No access from one region ends in the next.
    const gap = 0x10000;

    pub fn init(code: []const Insn, options: Options) Vm {
        return .{ .code = code, .options = options };
    }

    /// Makes memory reachable and returns its address. The slice is used in place. Null when
    /// there is no room for it.
    pub fn add(vm: *Vm, bytes: []u8, writable: bool) ?u32 {
        if (vm.n_regions == max_regions) return null;
        const base = vm.top;
        const end = @as(u64, base) + bytes.len + gap;
        if (end > std.math.maxInt(u32) - 4096) return null;
        vm.regions[vm.n_regions] = .{ .base = base, .bytes = bytes, .writable = writable };
        vm.n_regions += 1;
        vm.top = std.mem.alignForward(u32, @intCast(end), 4096);
        return base;
    }

    /// Forgets the regions from the `n`th on.
    pub fn truncate(vm: *Vm, n: usize) void {
        if (n >= vm.n_regions) return;
        vm.top = vm.regions[n].base;
        vm.n_regions = n;
    }

    /// The memory at an address of the program's.
    pub fn slice(vm: *Vm, addr: u64, len: u64, for_writing: bool) Fault![]u8 {
        if (addr >= stack_base and addr < stack_base + vm.stack.len) {
            const o: usize = @intCast(addr - stack_base);
            // The frames below the current one are not there.
            const deepest = stack_size * (max_frames - 1 - vm.depth);
            if (o < deepest or len > vm.stack.len - o) return error.OutOfBounds;
            return vm.stack[o..][0..@intCast(len)];
        }
        for (vm.regions[0..vm.n_regions]) |r| {
            if (addr < r.base or addr - r.base > r.bytes.len) continue;
            const o: usize = @intCast(addr - r.base);
            if (len > r.bytes.len - o) return error.OutOfBounds;
            if (for_writing and !r.writable) return error.ReadOnly;
            return r.bytes[o..][0..@intCast(len)];
        }
        return error.OutOfBounds;
    }

    fn read(vm: *Vm, size: insn.Size, base: Reg, off: i16) Fault!u64 {
        return load(try vm.slice(vm.address(base, off), size.bytes(), false));
    }

    fn write(vm: *Vm, size: insn.Size, base: Reg, off: i16, v: u64) Fault!void {
        store(try vm.slice(vm.address(base, off), size.bytes(), true), v);
    }

    fn address(vm: *const Vm, base: Reg, off: i16) u64 {
        return vm.get(base) +% @as(u64, @bitCast(@as(i64, off)));
    }

    pub fn get(vm: *const Vm, r: Reg) u64 {
        return vm.regs[@intFromEnum(r)];
    }

    fn set(vm: *Vm, r: Reg, v: u64) Fault!void {
        if (r == insn.fp) return error.FramePointerWritten;
        vm.regs[@intFromEnum(r)] = v;
    }

    fn value(vm: *const Vm, wide: bool, o: insn.Operand) u64 {
        const v: u64 = switch (o) {
            .reg => |r| vm.get(r),
            .imm => |i| @bitCast(@as(i64, i)),
        };
        return if (wide) v else @as(u32, @truncate(v));
    }

    /// Runs the program from its first instruction with `args` in r1 to r5, and returns r0.
    /// The stack starts out as zeros. After a fault `at` is the instruction that failed.
    pub fn run(vm: *Vm, args: []const u64) Fault!u64 {
        std.debug.assert(args.len <= 5);
        vm.regs = @splat(0);
        @memcpy(vm.regs[1..][0..args.len], args);
        vm.pc = 0;
        vm.at = 0;
        vm.steps = 0;
        vm.depth = 0;
        vm.stack = @splat(0);
        vm.regs[10] = stack_base + vm.stack.len;
        while (true) {
            if (vm.pc >= vm.code.len) return error.OutOfProgram;
            vm.at = vm.pc;
            if (vm.steps == vm.options.steps) return error.TooManySteps;
            vm.steps += 1;
            const d = insn.decode(vm.code, vm.pc) catch return error.BadInstruction;
            vm.pc += d.len;
            switch (d.op) {
                .exit => {
                    if (vm.depth == 0) return vm.regs[0];
                    vm.depth -= 1;
                    const f = vm.frames[vm.depth];
                    vm.regs[6..10].* = f.saved;
                    vm.regs[10] += stack_size;
                    vm.pc = f.ret;
                },
                else => try vm.step(d.op),
            }
        }
    }

    fn step(vm: *Vm, op: insn.Op) Fault!void {
        switch (op) {
            .alu => |a| {
                const x = vm.value(a.wide, .{ .reg = a.dst });
                const y = vm.value(a.wide, a.src);
                try vm.set(a.dst, if (a.wide) alu(u64, a.op, x, y) else alu(u32, a.op, @truncate(x), @truncate(y)));
            },
            .neg => |n| {
                const v = 0 -% vm.get(n.dst);
                try vm.set(n.dst, if (n.wide) v else @as(u32, @truncate(v)));
            },
            .movsx => |m| {
                const v = extend(vm.get(m.src), m.bits);
                try vm.set(m.dst, if (m.wide) v else @as(u32, @truncate(v)));
            },
            .swap => |s| {
                const v = vm.get(s.dst);
                const swap = switch (s.kind) {
                    .swap => true,
                    .be => native == .little,
                    .le => native != .little,
                };
                try vm.set(s.dst, switch (s.bits) {
                    16 => if (swap) @byteSwap(@as(u16, @truncate(v))) else @as(u16, @truncate(v)),
                    32 => if (swap) @byteSwap(@as(u32, @truncate(v))) else @as(u32, @truncate(v)),
                    else => if (swap) @byteSwap(v) else v,
                });
            },
            .load => |l| {
                const v = try vm.read(l.size, l.src, l.off);
                try vm.set(l.dst, if (l.signed) extend(v, l.size.bytes() * 8) else v);
            },
            .store => |s| try vm.write(s.size, s.dst, s.off, vm.value(true, s.src)),
            .load_acquire => |l| try vm.set(l.dst, try vm.read(l.size, l.src, l.off)),
            .store_release => |s| try vm.write(s.size, s.dst, s.off, vm.get(s.src)),
            .atomic => |a| try vm.atomic(a),
            .jump => |j| {
                if (compare(j.wide, j.cond, vm.value(true, .{ .reg = j.dst }), vm.value(true, j.src))) try vm.go(j.off);
            },
            .goto => |g| try vm.go(g.off),
            .call => |c| try vm.call(c.kind, c.imm),
            .exit => unreachable,
            .ld64 => |l| try vm.set(l.dst, switch (l.kind) {
                .value => l.value,
                .map_fd, .map_fd_value, .map_idx, .map_idx_value => v: {
                    const f = vm.options.host.map orelse return error.UnknownMap;
                    break :v try f(vm.options.host.context, vm, l.kind, @truncate(l.value), @truncate(l.value >> 32));
                },
                .var_addr, .code_addr => return error.BadInstruction,
            }),
            .packet => return error.BadInstruction,
        }
    }

    /// The program counter is on the next instruction already.
    fn go(vm: *Vm, off: i32) Fault!void {
        const to = @as(i64, @intCast(vm.pc)) + off;
        if (to < 0 or to >= vm.code.len) return error.OutOfProgram;
        vm.pc = @intCast(to);
    }

    fn call(vm: *Vm, kind: @FieldType(@FieldType(insn.Op, "call"), "kind"), imm: i32) Fault!void {
        switch (kind) {
            .kfunc => return error.UnknownHelper,
            .helper => {
                const f = vm.options.host.helper orelse return error.UnknownHelper;
                vm.regs[0] = try f(vm.options.host.context, vm, imm, vm.regs[1..6].*);
                // The kernel gives no promise about these. Whoever relies on them finds out.
                for (vm.regs[1..6], 1..) |*r, n| r.* = 0xdead_beef_0000_0000 + n;
            },
            .local => {
                if (vm.depth == max_frames - 1) return error.TooManyFrames;
                const ret = vm.pc;
                try vm.go(imm);
                vm.frames[vm.depth] = .{ .ret = ret, .saved = vm.regs[6..10].* };
                vm.depth += 1;
                vm.regs[10] -= stack_size;
            },
        }
    }

    fn atomic(vm: *Vm, a: @FieldType(insn.Op, "atomic")) Fault!void {
        const addr = vm.address(a.dst, a.off);
        if (addr % a.size.bytes() != 0) return error.Misaligned;
        const p = try vm.slice(addr, a.size.bytes(), true);
        const old = load(p);
        const wide = a.size == .dw;
        const y = vm.value(wide, .{ .reg = a.src });
        const new = switch (a.op) {
            .add, .fetch_add => old +% y,
            .@"or", .fetch_or => old | y,
            .@"and", .fetch_and => old & y,
            .xor, .fetch_xor => old ^ y,
            .xchg => y,
            .cmpxchg => if (old == vm.value(wide, .{ .reg = .r0 })) y else old,
        };
        switch (a.op) {
            .add, .@"or", .@"and", .xor => {},
            .cmpxchg => vm.regs[0] = old,
            else => try vm.set(a.src, old),
        }
        store(p, new);
    }
};

/// One, two, four or eight bytes, in the byte order of the machine.
fn load(p: []const u8) u64 {
    return switch (p.len) {
        1 => p[0],
        2 => std.mem.readInt(u16, p[0..2], native),
        4 => std.mem.readInt(u32, p[0..4], native),
        else => std.mem.readInt(u64, p[0..8], native),
    };
}

fn store(p: []u8, v: u64) void {
    switch (p.len) {
        1 => p[0] = @truncate(v),
        2 => std.mem.writeInt(u16, p[0..2], @truncate(v), native),
        4 => std.mem.writeInt(u32, p[0..4], @truncate(v), native),
        else => std.mem.writeInt(u64, p[0..8], v, native),
    }
}

const native = @import("builtin").cpu.arch.endian();

fn extend(v: u64, bits: u8) u64 {
    return @bitCast(switch (bits) {
        8 => @as(i64, @as(i8, @bitCast(@as(u8, @truncate(v))))),
        16 => @as(i64, @as(i16, @bitCast(@as(u16, @truncate(v))))),
        else => @as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))),
    });
}

fn alu(comptime T: type, op: insn.AluOp, x: T, y: T) T {
    const S = if (T == u64) i64 else i32;
    const a: S = @bitCast(x);
    const b: S = @bitCast(y);
    const shift: std.math.Log2Int(T) = @truncate(y);
    return switch (op) {
        .add => x +% y,
        .sub => x -% y,
        .mul => x *% y,
        .div => if (y == 0) 0 else x / y,
        // The one quotient that does not fit wraps to the dividend.
        .sdiv => if (b == 0) 0 else if (b == -1) 0 -% x else @bitCast(@divTrunc(a, b)),
        .mod => if (y == 0) x else x % y,
        .smod => if (b == 0) x else if (b == -1) 0 else @bitCast(@rem(a, b)),
        .@"or" => x | y,
        .@"and" => x & y,
        .xor => x ^ y,
        .lsh => x << shift,
        .rsh => x >> shift,
        .arsh => @bitCast(a >> shift),
        .mov => y,
    };
}

/// Whether the jump is taken.
pub fn compare(wide: bool, c: insn.Cond, x: u64, y: u64) bool {
    return if (wide) holds(i64, c, x, y) else holds(i32, c, x, y);
}

fn holds(comptime S: type, c: insn.Cond, x: u64, y: u64) bool {
    const U = if (S == i64) u64 else u32;
    const p: U = @truncate(x);
    const q: U = @truncate(y);
    const a: S = @bitCast(p);
    const b: S = @bitCast(q);
    return switch (c) {
        .eq => p == q,
        .ne => p != q,
        .gt => p > q,
        .ge => p >= q,
        .lt => p < q,
        .le => p <= q,
        .set => p & q != 0,
        .sgt => a > b,
        .sge => a >= b,
        .slt => a < b,
        .sle => a <= b,
    };
}
