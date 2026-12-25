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
