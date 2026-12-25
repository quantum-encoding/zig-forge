//! verify SECONDS SEED: random programs, judged by the kernel (Linux, root).
//!
//! Each program is loaded and run by the kernel and by the interpreter; both have to leave the
//! same registers, stack and packet. Then one thing in it is changed at random, and the kernel
//! and the checker both say what they think. The kernel may refuse what the checker takes, but
//! the checker must never be certain about what the kernel accepts, unless the verifier's own
//! trace shows that it never came to that instruction. With a third argument, print what the
//! kernel says about the programs that only it refuses.

const std = @import("std");
const ebpf = @import("zig_ebpf");
const Insn = ebpf.Insn;
const Op = ebpf.Op;
const Reg = ebpf.Reg;
const linux = ebpf.linux;

const packet_size = 256;
/// The packet's last part gets the registers and the stack at the end.
const scratch = 64;
const stack_used = 96;
const dump = 10 * 8 + stack_used;

const Gen = struct {
    r: std.Random,
    b: *ebpf.Builder,

    /// r6 is the packet; the others are numbers.
    fn number(g: Gen) Reg {
        const all = [_]Reg{ .r0, .r1, .r2, .r3, .r4, .r5, .r7, .r8, .r9 };
        return all[g.r.uintLessThan(usize, all.len)];
    }

    fn imm(g: Gen) i32 {
        return switch (g.r.uintLessThan(u8, 6)) {
            0 => g.r.intRangeAtMost(i32, -4, 4),
            1 => g.r.int(i32),
            2 => std.math.minInt(i32),
            3 => std.math.maxInt(i32),
            4 => @as(i32, 1) << g.r.int(u5),
            else => g.r.intRangeAtMost(i32, -300, 300),
        };
    }

    fn operand(g: Gen) ebpf.insn.Operand {
        return if (g.r.boolean()) .{ .reg = g.number() } else .{ .imm = g.imm() };
    }

    const Place = struct { base: Reg, off: i16 };

    fn place(g: Gen, bytes: i16) Place {
        if (g.r.boolean()) return .{ .base = .r6, .off = g.r.intRangeAtMost(i16, 0, @divExact(scratch, bytes) - 1) * bytes };
        return .{ .base = .r10, .off = -stack_used + g.r.intRangeAtMost(i16, 0, @divExact(stack_used, bytes) - 1) * bytes };
    }

    fn one(g: Gen) void {
        const r = g.r;
        const wide = r.boolean();
        const size = r.enumValue(ebpf.Size);
        const p = g.place(size.bytes());
        switch (r.uintLessThan(u8, 12)) {
            0...3 => {
                const o = r.enumValue(ebpf.insn.AluOp);
                var src = g.operand();
                if (src == .imm) switch (o) {
                    .lsh, .rsh, .arsh => src.imm = r.uintLessThan(u5, 31) + @as(i32, if (wide) r.uintLessThan(u8, 33) else 0),
                    .div, .sdiv, .mod, .smod => if (src.imm == 0) {
                        src.imm = -1;
                    },
                    else => {},
                };
                g.b.op(.{ .alu = .{ .wide = wide, .op = o, .dst = g.number(), .src = src } });
            },
            4 => g.b.op(.{ .neg = .{ .wide = wide, .dst = g.number() } }),
            5 => {
                const bits: u8 = if (wide) ([_]u8{ 8, 16, 32 })[r.uintLessThan(usize, 3)] else ([_]u8{ 8, 16 })[r.uintLessThan(usize, 2)];
                g.b.op(.{ .movsx = .{ .wide = wide, .bits = bits, .dst = g.number(), .src = g.number() } });
            },
            6 => g.b.op(.{ .swap = .{ .kind = r.enumValue(@FieldType(@FieldType(Op, "swap"), "kind")), .bits = ([_]u8{ 16, 32, 64 })[r.uintLessThan(usize, 3)], .dst = g.number() } }),
            7 => g.b.op(.{ .load = .{ .size = size, .signed = size != .dw and r.boolean(), .dst = g.number(), .src = p.base, .off = p.off } }),
            8, 9 => g.b.op(.{ .store = .{ .size = size, .dst = p.base, .off = p.off, .src = g.operand() } }),
            10 => {
                // Atomics on a packet are refused.
                const s: ebpf.Size = if (wide) .dw else .w;
                const n: i16 = s.bytes();
                const off = -stack_used + r.intRangeAtMost(i16, 0, @divExact(stack_used, n) - 1) * n;
                g.b.op(.{ .atomic = .{ .size = s, .op = r.enumValue(ebpf.insn.AtomicOp), .dst = .r10, .off = off, .src = g.number() } });
            },
            else => g.b.op(.{ .ld64 = .{ .dst = g.number(), .kind = .value, .value = r.int(u64) } }),
        }
    }

    fn body(g: Gen, n: usize, ahead: []const ebpf.Label) void {
        for (0..n) |_| g.one();
        const to = ahead[g.r.uintLessThan(usize, ahead.len)];
        const o: Op = .{ .jump = .{ .wide = g.r.boolean(), .cond = g.r.enumValue(ebpf.insn.Cond), .dst = g.number(), .src = g.operand(), .off = 0 } };
        const j = o.jump;
        switch (j.src) {
            .reg => |s| if (j.wide) g.b.jump(j.dst, j.cond, s, to) else g.b.jump32(j.dst, j.cond, s, to),
            .imm => |v| if (j.wide) g.b.jump(j.dst, j.cond, v, to) else g.b.jump32(j.dst, j.cond, v, to),
        }
    }

    fn program(g: Gen) void {
        const b = g.b;
        const out = b.label();
        b.load(.w, .r6, .r1, 0);
        b.load(.w, .r2, .r1, 4);
        b.mov(.r3, .r6);
        b.alu(.add, .r3, packet_size);
        b.jump(.r3, .gt, .r2, out);
        for (0..stack_used / 8) |i| b.store(.dw, .r10, -@as(i16, @intCast(8 * (i + 1))), g.imm());
        for ([_]Reg{ .r0, .r1, .r2, .r3, .r4, .r5, .r7, .r8, .r9 }) |x| {
            if (g.r.boolean()) b.load(.dw, x, .r6, g.r.uintLessThan(u8, scratch / 8) * 8) else b.mov(x, g.imm());
        }
        var ahead: [5]ebpf.Label = undefined;
        for (&ahead) |*l| l.* = b.label();
        for (0..ahead.len) |i| {
            g.body(g.r.uintLessThan(usize, 8), ahead[i..]);
            b.place(ahead[i]);
        }
        const with_call = g.r.boolean();
        const f = b.label();
        if (with_call) {
            b.callLocal(f);
            // Lost in the call.
            for ([_]Reg{ .r1, .r2, .r3, .r4, .r5 }) |x| b.mov(x, 0);
        }
        const all = [_]Reg{ .r0, .r1, .r2, .r3, .r4, .r5, .r7, .r8, .r9 };
        for (all, 0..) |x, i| b.store(.dw, .r6, scratch + @as(i16, @intCast(i)) * 8, x);
        for (0..stack_used / 8) |i| {
            b.load(.dw, .r1, .r10, -@as(i16, @intCast(8 * (i + 1))));
            b.store(.dw, .r6, scratch + 80 + @as(i16, @intCast(i)) * 8, .r1);
        }
        b.place(out);
        b.ret(2);
        if (with_call) {
            b.place(f);
            for ([_]Reg{ .r0, .r6, .r7, .r8, .r9 }) |x| b.mov(x, .r1);
            b.op(.{ .alu = .{ .wide = g.r.boolean(), .op = .mul, .dst = .r0, .src = .{ .reg = .r5 } } });
            b.exit();
        }
    }
};

fn mutate(r: std.Random, code: []Insn) void {
    const i = &code[r.uintLessThan(usize, code.len)];
    switch (r.uintLessThan(u8, 9)) {
        0 => i.code = r.int(u8),
        1 => i.dst = @enumFromInt(r.uintLessThan(u4, 11)),
        2 => i.src = @enumFromInt(r.uintLessThan(u4, 11)),
        3 => i.off = r.intRangeAtMost(i16, -20, 20),
        4 => i.off +%= r.intRangeAtMost(i16, -600, 600),
        5 => i.imm = r.intRangeAtMost(i32, -70, 270),
        6 => i.* = .{ .code = 0x95 },
        7 => i.* = .{ .code = 0x85, .imm = r.uintLessThan(u8, 215) },
        else => i.* = code[r.uintLessThan(usize, code.len)],
    }
}

/// Seconds on the monotonic clock.
fn now() i64 {
    var t: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &t);
    return t.sec;
}

var log_buf: [1 << 20]u8 = undefined;

/// Whether the verifier went through this instruction on any path. It follows only those that
/// the values allow.
fn visited(gpa: std.mem.Allocator, code: []const Insn, at: u32) !bool {
    var log: linux.Log = .{ .buf = &log_buf, .level = 2, .always = true };
    const p = try linux.Prog.load(gpa, code, &.{}, .{ .type = .xdp, .license = "GPL" }, &log);
    p.close();
    var buf: [16]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "\n{d}: (", .{at});
    return std.mem.indexOf(u8, log.text(), line) != null;
}

fn show(code: []const Insn, comptime why: []const u8, args: anytype) void {
    std.debug.print("\n" ++ why ++ "\n", args);
    var buf: [128]u8 = undefined;
    var at: usize = 0;
    while (at < code.len) {
        var w: std.Io.Writer = .fixed(&buf);
        const n = ebpf.disasm.writeAt(&w, code, at, .{}) catch return;
        std.debug.print("{d:>4}: {s}", .{ at, w.buffered() });
        at += n;
    }
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(i64, args[1], 10);
    var random: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const r = random.random();
    var n: struct { programs: usize = 0, refused: usize = 0, ran: usize = 0, mutants: usize = 0, both: usize = 0, kernel_only: usize = 0, maybe_wrong: usize = 0, clean: usize = 0, never_run: usize = 0 } = .{};
    var bad: usize = 0;
    const start = now();
    while (now() - start < seconds and bad < 5) {
        var b: ebpf.Builder = .init(gpa);
        defer b.deinit();
        const g: Gen = .{ .r = r, .b = &b };
        g.program();
        const code = try b.finish();
        n.programs += 1;
        var found: [8]ebpf.Finding = undefined;
        const spec: linux.ProgSpec = .{ .type = .xdp, .license = "GPL" };
        var log: linux.Log = .{ .buf = &log_buf };
        const f = try ebpf.check(gpa, code, .xdp, &found);
        if (linux.Prog.load(gpa, code, &.{}, spec, &log)) |p| {
            defer p.close();
            for (f) |x| if (x.certain and try visited(gpa, code, x.at)) {
                show(code, "BUG: the kernel accepts, the checker is certain: {f}", .{x});
                bad += 1;
            };
            var data: [packet_size]u8 = undefined;
            r.bytes(&data);
            var ours = data;
            var theirs: [packet_size]u8 = undefined;
            const got = try p.run(.{ .data = &data, .out = &theirs });
            var vm: ebpf.Vm = .init(code, .{});
            const base = vm.add(&ours, true).?;
            var context = [6]u32{ base, base + packet_size, base, 0, 0, 0 };
            const ctx = vm.add(std.mem.asBytes(&context), false).?;
            const r0 = try vm.run(&.{ctx});
            n.ran += 1;
            if (@as(u32, @truncate(r0)) != got.result or !std.mem.eql(u8, &ours, got.out)) {
                show(code, "BUG: the interpreter differs from the kernel", .{});
                std.debug.print("before {x}\nkernel {x}\nhere   {x}\n", .{ &data, got.out, &ours });
                bad += 1;
            }
        } else |e| {
            if (e != error.Refused) return e;
            n.refused += 1;
            if (n.refused < 3) show(code, "refused: {s}", .{log.text()[log.text().len -| 300..]});
        }
        const copy = try gpa.dupe(Insn, code);
        defer gpa.free(copy);
        for (0..6) |_| {
            @memcpy(copy, code);
            mutate(r, copy);
            n.mutants += 1;
            const m = try ebpf.check(gpa, copy, .xdp, &found);
            if (linux.Prog.load(gpa, copy, &.{}, spec, null)) |p| {
                p.close();
                var certain = false;
                for (m) |x| if (x.certain) {
                    if (!try visited(gpa, copy, x.at)) {
                        n.never_run += 1;
                        continue;
                    }
                    certain = true;
                    show(copy, "BUG: the kernel accepts, the checker is certain: {f}", .{x});
                };
                if (certain) bad += 1 else if (m.len != 0) n.maybe_wrong += 1 else n.clean += 1;
            } else |_| if (m.len != 0) {
                n.both += 1;
            } else {
                n.kernel_only += 1;
                if (args.len > 3) {
                    _ = linux.Prog.load(gpa, copy, &.{}, spec, &log) catch {};
                    // The last line but the statistics.
                    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, log.text(), "\n"), '\n');
                    var last = lines.next().?;
                    while (std.mem.startsWith(u8, last, "processed ") or last.len == 0) last = lines.next() orelse break;
                    std.debug.print("missed: {s}\n", .{last});
                }
            }
        }
    }
    std.debug.print(
        \\{d} programs: {d} run by both with the same result, {d} refused by the kernel
        \\{d} changed ones: {d} refused by both, {d} accepted by both,
        \\  {d} refused by the kernel only, {d} accepted with a finding that is not certain
        \\  {d} certain findings where the kernel knows from the values that nothing gets there
        \\{d} bugs
        \\
    , .{ n.programs, n.ran, n.refused, n.mutants, n.both, n.clean, n.kernel_only, n.maybe_wrong, n.never_run, bad });
    return if (bad == 0) 0 else 1;
}
