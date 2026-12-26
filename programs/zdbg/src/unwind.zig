//! Walking a stack: from the registers of a function to those of its caller.

const std = @import("std");
const machine = @import("machine.zig");
const image = @import("image.zig");
const cfi = @import("cfi.zig");
const compact = @import("compact.zig");
const expression = @import("expression.zig");
const Registers = machine.Registers;
const Memory = machine.Memory;
const Allocator = std.mem.Allocator;

/// A program or library as it lies in memory, with what it says about unwinding.
pub const Module = struct {
    image: *const image.Image,
    /// Added to the addresses in the file.
    slide: u64,
    eh_frame: ?cfi.Table = null,
    debug_frame: ?cfi.Table = null,
    compact: []const u8 = "",

    /// `debug` is where .debug_frame is: the program or its separate debug file.
    pub fn init(arena: Allocator, scratch: Allocator, im: *const image.Image, debug: *const image.Image, slide: u64) image.ContentsError!Module {
        var m: Module = .{ .image = im, .slide = slide };
        const eh = im.section(".eh_frame") orelse im.section("__eh_frame");
        if (eh) |s| m.eh_frame = try .init(arena, scratch, s.data, s.addr, true);
        const plain = debug.section(".debug_frame") orelse debug.section("__debug_frame");
        if (plain) |s| m.debug_frame = try .init(arena, scratch, try image.contents(arena, s, 1 << 30), s.addr, false);
        if (im.section("__unwind_info")) |s| m.compact = s.data;
        return m;
    }

    pub fn holds(m: *const Module, addr: u64) bool {
        const a = addr -% m.slide;
        for (m.image.segments) |s| if (a >= s.addr and a - s.addr < s.mem_size) return true;
        return false;
    }

    /// The rules for an address in memory. Damaged information counts as none.
    pub fn rowAt(m: *const Module, addr: u64) ?cfi.Row {
        const a = addr -% m.slide;
        if (m.eh_frame) |*t| if (t.rowAt(a) catch null) |r| return r;
        if (m.debug_frame) |*t| if (t.rowAt(a) catch null) |r| return r;
        if (m.linkageRow(a)) |r| return r;
        if (m.compact.len == 0) return null;
        const base = m.image.base();
        const offset = std.math.cast(u32, std.math.sub(u64, a, base) catch return null) orelse return null;
        const e = (compact.find(m.compact, offset) catch null) orelse return null;
        // 4 KiB hold every prologue; near the end of the segment there are fewer.
        const code = for (m.image.segments) |s| {
            const at = base +% e.start;
            if (at >= s.addr and at - s.addr < s.data.len) {
                const rest = s.data[@intCast(at - s.addr)..];
                break rest[0..@min(rest.len, 4096)];
            }
        } else "";
        return switch (compact.decode(m.image.arch, e, code) catch return null) {
            .row => |r| r,
            .dwarf => null, // The table of __eh_frame did not have it.
        };
    }

    /// Linkers for AArch64 describe the procedure linkage table nowhere. Its entries leave
    /// the stack and x30 alone, but for the first, which pushes x16 and x30.
    fn linkageRow(m: *const Module, a: u64) ?cfi.Row {
        if (m.image.arch != .aarch64) return null;
        const s = m.image.section(".plt") orelse return null;
        if (a < s.addr or a - s.addr >= s.data.len) return null;
        const at: usize = @intCast(a - s.addr);
        var r: cfi.Row = .{ .return_column = 30, .cfa_register = 31, .cfa = .{ .kind = .offset, .n = 0 } };
        if (at < 32) {
            const push = "\xf0\x7b\xbf\xa9"; // stp x16, x30, [sp, #-16]!
            if (std.mem.find(u8, s.data[0..at], push) != null) {
                r.cfa.n = 16;
                r.rules[30] = .{ .kind = .offset, .n = -8 };
            }
        }
        return r;
    }
};

pub const How = enum {
    /// The registers that the walk began with.
    start,
    /// By the tables of the module.
    tables,
    /// By the chain of frame pointers, without tables. It can miss a caller.
    frame_pointer,
    /// By the link register or the top of the stack, at a place without tables.
    guess,
};

pub const Frame = struct {
    registers: Registers,
    /// Of this frame, once the walk has gone on to its caller.
    cfa: ?u64 = null,
    how: How,
    /// The program counter is where execution stands, and not behind a call. True for the
    /// first frame and for one that a signal interrupted.
    exact: bool,

    /// An address inside the instruction that the frame is at: what to look up.
    pub fn lookupAddress(f: *const Frame) u64 {
        const p = f.registers.pc();
        return if (f.exact) p else p -% 1;
    }
};

pub const Walker = struct {
    modules: []const Module,
    memory: Memory,
    frame: Frame,
    /// Bits of an address that hold a pointer authentication code instead.
    code_mask: u64 = 0,
    count: u32 = 0,
    ended: ?End = null,

    pub const End = enum {
        /// The tables say that nobody called this function.
        outermost,
        /// There is no way to the caller, or it cannot be true.
        lost,
        limit,
    };

    pub const frames_max = 100_000;

    pub fn init(modules: []const Module, memory: Memory, registers: Registers) Walker {
        return .{ .modules = modules, .memory = memory, .frame = .{ .registers = registers, .how = .start, .exact = true } };
    }

    pub fn module(w: *const Walker, addr: u64) ?*const Module {
        for (w.modules) |*m| if (m.holds(addr)) return m;
        return null;
    }

    /// Goes to the caller. Before that, `frame.cfa` of the current frame is not known: use
    /// `cfa`. Null at the end, for the reason in `ended`.
    pub fn next(w: *Walker) ?*const Frame {
        if (w.ended != null) return null;
        w.count += 1;
        if (w.count >= frames_max) return w.end(.limit);
        const old = w.frame;
        const pc = old.registers.pc();
        const found = w.module(old.lookupAddress());
        const row = if (found) |m| m.rowAt(old.lookupAddress()) else null;
        if (row) |r| {
            if (r.rules[r.return_column].kind == .undefined) return w.end(.outermost);
            const after = apply(&r, &old.registers, w.memory, found.?.slide, w.code_mask) catch return w.end(.lost);
            w.frame = .{ .registers = after.registers, .how = .tables, .exact = r.signal };
            const sp = after.registers.sp();
            if (after.registers.pc() == 0) return w.end(.outermost);
            // Stacks grow downwards. Only a signal can have moved to another one, and only the
            // first function can have no frame of its own.
            if (!r.signal and (sp < old.registers.sp() or (sp == old.registers.sp() and (after.registers.pc() == pc or !old.exact)))) return w.end(.lost);
            return &w.frame;
        }
        return w.withoutTables(old);
    }

    fn end(w: *Walker, e: End) ?*const Frame {
        w.ended = e;
        return null;
    }

    /// Where the frame of the current function begins, by the tables.
    pub fn cfa(w: *const Walker) ?u64 {
        const m = w.module(w.frame.lookupAddress()) orelse return null;
        const row = m.rowAt(w.frame.lookupAddress()) orelse return null;
        return frameAddress(&row, &w.frame.registers, w.memory, m.slide) catch null;
    }

    /// Whether an x86 call ends at an address.
    fn behindCall(w: *const Walker, a: u64) bool {
        var b: [7]u8 = undefined;
        if (!w.memory.read(a -% b.len, &b)) return false;
        if (b[2] == 0xe8) return true;
        // FF /2: the byte behind it says how long the operand is.
        for ([_]usize{ 2, 3, 4, 6, 7 }) |n| {
            const code = b[b.len - n ..];
            if (code[0] != 0xff or code[1] >> 3 & 7 != 2) continue;
            const scaled = code[1] & 7 == 4 and code[1] >> 6 != 3;
            if (scaled and n == 2) continue;
            const length: usize = 2 + @as(usize, @intFromBool(scaled)) + @as(usize, switch (code[1] >> 6) {
                0 => if (code[1] & 7 == 5 or scaled and code[2] & 7 == 5) 4 else 0,
                1 => 1,
                2 => 4,
                else => 0,
            });
            if (length == n) return true;
        }
        return false;
    }

    fn withoutTables(w: *Walker, old: Frame) ?*const Frame {
        const r = old.registers;
        const arch = r.arch;
        if (arch == .other) return w.end(.lost);
        var n: Registers = .{ .arch = arch };
        // The first function may have no frame yet, or none at all: a call through a null
        // pointer looks like that. Its return address is where the call put it.
        if (old.exact and w.module(r.pc()) == null) {
            if (arch == .aarch64) {
                n = r;
                n.set(32, r.get(30) orelse return w.end(.lost));
                n.forget(30);
            } else {
                n = r;
                n.set(16, w.memory.int(r.sp(), 8) orelse return w.end(.lost));
                n.set(7, r.sp() +% 8);
            }
            n.r[machine.pcNumber(arch)] &= ~w.code_mask;
            if (w.module(n.pc()) != null) {
                w.frame = .{ .registers = n, .how = .guess, .exact = false };
                return &w.frame;
            }
            n = .{ .arch = arch };
        }
        // A function in assembler that has pushed nothing. Its frame pointer is still the
        // caller's and would lead past it.
        if (old.exact and arch == .x86_64) if (w.memory.int(r.sp(), 8)) |a| if (w.module(a) != null and w.behindCall(a)) {
            n = r;
            n.set(16, a);
            n.set(7, r.sp() +% 8);
            w.frame = .{ .registers = n, .how = .guess, .exact = false };
            return &w.frame;
        };
        const fp = r.get(machine.fpNumber(arch)) orelse return w.end(.lost);
        // The chain only leads upwards.
        if (fp == 0) return w.end(.outermost);
        if (fp < r.sp() or fp % 8 != 0) return w.end(.lost);
        const next_fp = w.memory.int(fp, 8) orelse return w.end(.lost);
        const pc = (w.memory.int(fp +% 8, 8) orelse return w.end(.lost)) & ~w.code_mask;
        if (pc == 0) return w.end(.outermost);
        if (w.module(pc) == null) return w.end(.lost);
        n.set(machine.fpNumber(arch), next_fp);
        n.set(machine.pcNumber(arch), pc);
        n.set(machine.spNumber(arch), fp +% 16);
        w.frame = .{ .registers = n, .how = .frame_pointer, .exact = false };
        return &w.frame;
    }
};

pub const Error = expression.Error;

pub fn frameAddress(row: *const cfi.Row, r: *const Registers, memory: Memory, slide: u64) Error!u64 {
    return switch (row.cfa.kind) {
        .offset => (r.get(row.cfa_register) orelse return error.Unavailable) +% @as(u64, @bitCast(row.cfa.n)),
        .expression => expression.value(row.cfa.code, &.{ .registers = r, .memory = memory, .slide = slide }),
        else => error.Malformed,
    };
}

pub const Applied = struct { registers: Registers, cfa: u64 };

/// The caller's registers.
pub fn apply(row: *const cfi.Row, r: *const Registers, memory: Memory, slide: u64, code_mask: u64) Error!Applied {
    const cfa = try frameAddress(row, r, memory, slide);
    var n: Registers = .{ .arch = r.arch };
    const pc = machine.pcNumber(r.arch);
    const sp = machine.spNumber(r.arch);
    n.set(sp, cfa);
    var return_address: ?u64 = null;
    for (0..machine.register_count) |x| {
        const i: u8 = @intCast(x);
        const rule = row.rules[i];
        const address = cfa +% @as(u64, @bitCast(rule.n));
        const v: ?u64 = switch (rule.kind) {
            .undefined => null,
            .unspecified => if (i == sp) cfa else if (machine.preserved(r.arch, i) or row.signal or i == row.return_column) r.get(i) else null,
            .same => r.get(i),
            // What cannot be read is unknown; the frame may still be good.
            .offset => memory.int(address, 8),
            .val_offset => address,
            .register => r.get(@intCast(rule.n)),
            .expression, .val_expression => e: {
                const at = expression.value(rule.code, &.{ .registers = r, .memory = memory, .slide = slide, .initial = cfa, .cfa = cfa }) catch break :e null;
                break :e if (rule.kind == .expression) memory.int(at, 8) else at;
            },
        };
        if (i == row.return_column) return_address = v;
        if (i == pc) continue;
        if (v) |y| n.set(i, y) else n.forget(i);
    }
    var to = return_address orelse return error.Unavailable;
    // The code is in the bits that no address uses. Without the kernel's word for which
    // those are, 48 bits of address are assumed.
    if (r.arch == .aarch64 and (cfi.returnSigned(row) or code_mask != 0)) {
        to &= if (code_mask != 0) ~code_mask else 0x0000ffffffffffff;
    }
    n.set(pc, to);
    if (r.arch == .aarch64 and !row.signal and row.return_column == 30) n.forget(30);
    return .{ .registers = n, .cfa = cfa };
}
