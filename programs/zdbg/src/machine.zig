//! What unwinding and expressions need of a processor and its memory.

const std = @import("std");
const image = @import("image.zig");

pub const Arch = image.Arch;

/// By DWARF number. x86_64: the 16 general registers and the instruction pointer as 16.
/// AArch64: x0 to x30, the stack pointer as 31 and the program counter as 32.
pub const register_count = 33;

pub const Registers = struct {
    arch: Arch,
    r: [register_count]u64 = @splat(0),
    /// The registers whose values are known in this frame.
    known: u64 = 0,

    pub fn get(s: *const Registers, i: u64) ?u64 {
        if (i >= register_count or s.known >> @intCast(i) & 1 == 0) return null;
        return s.r[@intCast(i)];
    }

    pub fn set(s: *Registers, i: u8, v: u64) void {
        s.r[i] = v;
        s.known |= @as(u64, 1) << @intCast(i);
    }

    pub fn forget(s: *Registers, i: u8) void {
        s.known &= ~(@as(u64, 1) << @intCast(i));
    }

    pub fn pc(s: *const Registers) u64 {
        return s.r[pcNumber(s.arch)];
    }

    pub fn sp(s: *const Registers) u64 {
        return s.r[spNumber(s.arch)];
    }
};

/// From `user_regs_struct` or `user_pt_regs`, as ptrace and the notes of a core file have
/// them. Null when the size is that of something else.
pub fn fromLinux(a: Arch, b: []const u8) ?Registers {
    var s: Registers = .{ .arch = a };
    switch (a) {
        .x86_64 => {
            if (b.len != 27 * 8) return null;
            // r15 to r12, rbp, rbx, r11 to r8, rax, rcx, rdx, rsi, rdi; then rip and rsp.
            const order = [_]u8{ 15, 14, 13, 12, 6, 3, 11, 10, 9, 8, 0, 2, 1, 4, 5 };
            for (order, 0..) |n, i| s.set(n, std.mem.readInt(u64, b[i * 8 ..][0..8], .little));
            s.set(16, std.mem.readInt(u64, b[16 * 8 ..][0..8], .little));
            s.set(7, std.mem.readInt(u64, b[19 * 8 ..][0..8], .little));
        },
        .aarch64 => {
            if (b.len != 34 * 8) return null;
            for (0..33) |i| s.set(@intCast(i), std.mem.readInt(u64, b[i * 8 ..][0..8], .little));
        },
        .other => return null,
    }
    return s;
}

/// From `user_fpregs_struct` or `user_fpsimd_state`.
pub fn vectorsFromLinux(a: Arch, b: []const u8) ?[32][16]u8 {
    var v: [32][16]u8 = @splat(@splat(0));
    const at: usize, const n: usize = switch (a) {
        .x86_64 => .{ 160, 16 },
        .aarch64 => .{ 0, 32 },
        .other => return null,
    };
    if (b.len < at + n * 16) return null;
    for (v[0..n], 0..) |*x, i| x.* = b[at + i * 16 ..][0..16].*;
    return v;
}

pub fn pcNumber(a: Arch) u8 {
    return if (a == .aarch64) 32 else 16;
}

pub fn spNumber(a: Arch) u8 {
    return if (a == .aarch64) 31 else 7;
}

pub fn fpNumber(a: Arch) u8 {
    return if (a == .aarch64) 29 else 6;
}

const x86_names = [_][]const u8{ "rax", "rdx", "rcx", "rbx", "rsi", "rdi", "rbp", "rsp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "rip" };
const arm_names = [_][]const u8{ "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28", "x29", "x30", "sp", "pc" };

pub fn registerNames(a: Arch) []const []const u8 {
    return if (a == .aarch64) &arm_names else &x86_names;
}

/// Whether a function has to give the register back as it was, by the platform's calling
/// convention.
pub fn preserved(a: Arch, i: u8) bool {
    return switch (a) {
        .aarch64 => i >= 19 and i <= 29,
        else => switch (i) {
            3, 6, 12...15 => true,
            else => false,
        },
    };
}

/// The memory of a process, a core file or whatever else is looked at.
pub const Memory = struct {
    ctx: *anyopaque,
    /// Fills all of `out`, or returns false.
    readFn: *const fn (ctx: *anyopaque, addr: u64, out: []u8) bool,

    pub fn read(m: Memory, addr: u64, out: []u8) bool {
        if (out.len == 0) return true;
        _ = std.math.add(u64, addr, out.len - 1) catch return false;
        return m.readFn(m.ctx, addr, out);
    }

    /// A little-endian integer of up to 8 bytes.
    pub fn int(m: Memory, addr: u64, size: u8) ?u64 {
        if (size == 0 or size > 8) return null;
        var b: [8]u8 = @splat(0);
        if (!m.read(addr, b[0..size])) return null;
        return std.mem.readInt(u64, &b, .little);
    }
};

/// AArch64: where a sequence that begins with an exclusive load at `pc` is left. The store at
/// its end fails after an exception, so that such a loop never ends in single steps. Null when
/// there is none at `pc`, or when it cannot be told.
pub fn exclusiveEnds(memory: Memory, pc: u64, out: *[4]u64) ?[]const u64 {
    const instructions_max = 16;
    const first: u32 = @intCast(memory.int(pc, 4) orelse return null);
    if (!exclusive(first, true)) return null;
    var n: usize = 0;
    for (1..instructions_max) |i| {
        const at = pc +% i * 4;
        const x: u32 = @intCast(memory.int(at, 4) orelse return null);
        if (exclusive(x, false)) {
            // Exits to a place inside do not leave it.
            var kept: usize = 0;
            for (out[0..n]) |e| if (e -% pc > i * 4) {
                out[kept] = e;
                kept += 1;
            };
            out[kept] = at +% 4;
            return out[0 .. kept + 1];
        }
        const offset: i64 = if (x & 0xff000000 == 0x54000000 or x & 0x7e000000 == 0x34000000)
            @as(i19, @bitCast(@as(u19, @truncate(x >> 5))))
        else if (x & 0x7e000000 == 0x36000000)
            @as(i14, @bitCast(@as(u14, @truncate(x >> 5))))
        else if (x & 0x7c000000 == 0x14000000 or x & 0xfe000000 == 0xd6000000 or x & 0xff000000 == 0xd4000000)
            return null
        else
            continue;
        if (n == out.len - 1) return null;
        out[n] = at +% @as(u64, @bitCast(offset * 4));
        n += 1;
    }
    return null;
}

/// LDXR, LDAXR, LDXP and the like, or the stores.
fn exclusive(x: u32, load: bool) bool {
    // CASP has the same bits, but for the size.
    if (x & 0x80200000 == 0x00200000) return false;
    return x & 0x3fc00000 == if (load) @as(u32, 0x08400000) else 0x08000000;
}

test "the ends of exclusive sequences, as Clang and LLVM 21 encode them" {
    const Code = struct {
        fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
            const code: *const []const u32 = @ptrCast(@alignCast(ctx));
            const b = std.mem.sliceAsBytes(code.*);
            if (addr < 0x1000 or addr - 0x1000 > b.len or out.len > b.len - (addr - 0x1000)) return false;
            @memcpy(out, b[@intCast(addr - 0x1000)..][0..out.len]);
            return true;
        }
    };
    const ldaxr = 0x885ffd69;
    const cmp = 0x6b08013f;
    const b_ne = 0x54000061; // three further
    const stlxr = 0x880afd6c;
    const cbnz = 0x35ffff8a;
    const E = []const u64;
    for ([_]struct { []const u32, ?E }{
        .{ &.{ ldaxr, cmp, b_ne, stlxr, cbnz }, &.{ 0x1014, 0x1010 } },
        .{ &.{ ldaxr, 0x0b09010c, stlxr, cbnz }, &.{0x100c} },
        // ldaxp and stlxp.
        .{ &.{ 0xc87f8801, 0xc8238801 }, &.{0x1008} },
        // tbz w1, #3, #16
        .{ &.{ ldaxr, 0x36180081, stlxr }, &.{ 0x1014, 0x100c } },
        // A branch over one instruction, still inside.
        .{ &.{ ldaxr, 0x54000041, cmp, cmp, stlxr }, &.{0x1014} },
        // caspa and ldar are no such loads.
        .{ &.{ 0x48607c82, stlxr }, null },
        .{ &.{ 0x88dffc01, stlxr }, null },
        .{ &.{ cmp, stlxr }, null },
        // ret, b, and no store at all.
        .{ &.{ ldaxr, 0xd65f03c0, stlxr }, null },
        .{ &.{ ldaxr, 0x14000002, stlxr }, null },
        .{ &(.{ldaxr} ++ @as([15]u32, @splat(cmp)) ++ .{stlxr}), null },
        .{ &.{ ldaxr, b_ne, b_ne, b_ne, b_ne, stlxr }, null },
        .{ &.{ldaxr}, null },
    }) |x| {
        const m: Memory = .{ .ctx = @ptrCast(@constCast(&x[0])), .readFn = Code.read };
        var b: [4]u64 = undefined;
        const got = exclusiveEnds(m, 0x1000, &b);
        if (x[1]) |want| try std.testing.expectEqualSlices(u64, want, got orelse return error.NotFound) else try std.testing.expect(got == null);
    }
}
