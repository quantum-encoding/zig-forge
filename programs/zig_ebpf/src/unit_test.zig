//! Tests of what no outside vector covers. The checker's rules are compared with the kernel's
//! verifier by tools/verify.zig.

const std = @import("std");
const ebpf = @import("root.zig");
const Insn = ebpf.Insn;
const testing = std.testing;

fn asmFails(source: []const u8, problem: @FieldType(ebpf.Report, "problem"), line: u32, column: u32) !void {
    var report: ebpf.Report = .{};
    var p = ebpf.assemble(testing.allocator, source, &report) catch |e| {
        try testing.expectEqual(error.Syntax, e);
        errdefer std.debug.print("{s}\n", .{source[0..@min(source.len, 80)]});
        try testing.expectEqual(problem, report.problem);
        try testing.expectEqual(line, report.line);
        return testing.expectEqual(column, report.column);
    };
    p.deinit(testing.allocator);
    std.debug.print("accepted: {s}\n", .{source});
    return error.TestUnexpectedResult;
}

fn assembled(source: []const u8) !ebpf.Program {
    var report: ebpf.Report = .{};
    return ebpf.assemble(testing.allocator, source, &report) catch |e| {
        std.debug.print("{d}:{d}: {s}\n", .{ report.line, report.column, report.problem.text() });
        return e;
    };
}

test "assembler errors say where and why" {
    try asmFails("r0 = 1\nr11 = 1", .no_such_register, 2, 1);
    try asmFails("r0 = 0xffffffff", .number_too_large, 1, 6);
    try asmFails("w0 = 0x100000000", .number_too_large, 1, 6);
    try asmFails("r0 = 0x10000000000000000 ll", .number_too_large, 1, 6);
    try asmFails("r0 += w1", .mixed_width, 1, 7);
    try asmFails("r0 = *(u32 *)(r1 + 32768)", .number_too_large, 1, 18);
    try asmFails("r0 = *(u32 *)(w1 + 0)", .not_64_bit, 1, 15);
    try asmFails("r0 = *(s64 *)(r1 + 0)", .expected_type, 1, 8);
    try asmFails("*(s8 *)(r1 + 0) = r0", .expected_type, 1, 2);
    try asmFails("*(u64 *)(r1 + 0) = w0", .wrong_width, 1, 20);
    try asmFails("r0 = -r1", .same_register, 1, 7);
    try asmFails("r1 = *(u8 *)skb[0]", .must_be_r0, 1, 1);
    try asmFails("r1 = cmpxchg_64(r2 + 0, r0, r3)", .must_be_r0, 1, 1);
    try asmFails("goto nowhere", .label_unknown, 1, 6);
    try asmFails("a: exit\na: exit", .label_twice, 2, 1);
    try asmFails("goto 3", .expected_target, 1, 6);
    try asmFails("goto +32768", .number_too_large, 1, 6);
    try asmFails("call bpf_nothing", .unknown_helper, 1, 6);
    try asmFails("exit exit", .expected_end, 1, 6);
    try asmFails("if r1 == 0 exit", .expected_keyword, 1, 12);
    try asmFails("if r1 0 goto +1", .expected_condition, 1, 7);
    try asmFails("lock *(u8 *)(r1 + 0) += w2", .expected_type, 1, 7);
    try asmFails("w0 = (s32)w1", .expected_type, 1, 7);
    try asmFails("hello", .expected_statement, 1, 1);
    try asmFails("r0 = 1x", .expected_number, 1, 6);
    try asmFails("*", .expected_punctuation, 1, 2);
    try asmFails(".insn 00", .expected_number, 1, 7);
    try asmFails("r0 = *(u32 *)(r1 + x)", .expected_number, 1, 20);
    try asmFails("r0 = *(u32 *)(r1 + )", .expected_number, 1, 20);
    try asmFails("*(u32 *)(r1 + 0) r2", .expected_operator, 1, 18);
    try asmFails("r0 r1", .expected_operator, 1, 4);
    try asmFails("r1 = atomic_fetch_add((u64 *)(r2 + 0), w1)", .wrong_width, 1, 40);
    try asmFails("lock *(u32 *)(r1 + 0) += r2", .wrong_width, 1, 26);
    try asmFails("w0 = 1 ll", .not_64_bit, 1, 1);
    try asmFails("r0 = -9223372036854775809 ll", .number_too_large, 1, 6);
    try asmFails("r0 = -18446744073709551615 ll", .number_too_large, 1, 6);
    try asmFails("r0 = (u32)r1", .expected_type, 1, 7);
    try asmFails("r0 = (s64)r1", .expected_type, 1, 7);
    try asmFails("r0 = (s8)w1", .mixed_width, 1, 10);
    try asmFails("w0 = *(u64 *)(r1 + 0)", .not_64_bit, 1, 1);
    try asmFails("w0 = *(s8 *)(r1 + 0)", .not_64_bit, 1, 1);
    try asmFails("r0 = *(u64 *)skb[0]", .expected_type, 1, 7);
    try asmFails("r0 = *(s8 *)skb[0]", .expected_type, 1, 7);
    try asmFails("r0 = be16 r1", .same_register, 1, 11);
    try asmFails("w0 = be16 w0", .not_64_bit, 1, 1);
    try asmFails("r0 = cmpxchg_64(r2 + 0, r1, r3)", .must_be_r0, 1, 25);
    try asmFails("w0 = cmpxchg32_32(r2 + 0, r0, w3)", .must_be_w0, 1, 27);
    try asmFails("w0 = load_acquire((u64 *)(r1 + 0))", .wrong_width, 1, 1);
    try asmFails("w0 = map_fd(3)", .not_64_bit, 1, 1);
    try asmFails("r1 = xchg_64(r2 + 0, r3)", .same_register, 1, 22);
    try asmFails("w1 = xchg_64(r2 + 0, r1)", .wrong_width, 1, 1);
}

test "a program has a largest size" {
    const gpa = testing.allocator;
    const source = try gpa.alloc(u8, (ebpf.max_insns + 1) * 5);
    defer gpa.free(source);
    for (0..ebpf.max_insns + 1) |i| @memcpy(source[i * 5 ..][0..5], "exit;");
    var p = try assembled(source[0 .. source.len - 5]);
    p.deinit(gpa);
    try asmFails(source, .too_many_insns, 1, @intCast(source.len));
    @memcpy(source[source.len - 5 ..], "     ");
    const more = try std.mem.concat(gpa, u8, &.{ source, "\n.insn 9500000000000000" });
    defer gpa.free(more);
    try asmFails(more, .too_many_insns, 2, 23);

    var b: ebpf.Builder = .init(gpa);
    defer b.deinit();
    for (0..ebpf.max_insns) |_| b.op(.exit);
    try testing.expectEqual(null, b.failure);
    b.op(.exit);
    try testing.expectEqual(error.TooManyInstructions, b.failure.?);
}

test "bytes and the halves of a 64-bit immediate" {
    var out: [2]Insn = undefined;
    try testing.expectEqual(null, ebpf.insn.fromBytes(&@as([15]u8, @splat(0)), &out));
    try testing.expectEqual(null, ebpf.insn.fromBytes(&@as([24]u8, @splat(0)), &out));
    try testing.expectEqual(2, ebpf.insn.fromBytes(&@as([16]u8, @splat(0)), &out).?.len);
    const good = [_]Insn{ .{ .code = 0x18, .imm = 1 }, .{ .code = 0, .imm = 2 } };
    _ = try ebpf.insn.decode(&good, 0);
    for ([_]Insn{ .{ .code = 0x95 }, .{ .code = 0, .dst = .r1 }, .{ .code = 0, .src = .r1 }, .{ .code = 0, .off = 1 } }) |second| {
        try testing.expectError(error.BadLd64, ebpf.insn.decode(&.{ good[0], second }, 0));
    }
    try testing.expectError(error.BadLd64, ebpf.insn.decode(good[0..1], 0));
}

test "a conditional jump that is too far is an error, gotol is not" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "gotol far\nif r1 == 0 goto far\n");
    for (0..32768) |_| try source.appendSlice(testing.allocator, "r0 = 0;");
    try source.appendSlice(testing.allocator, "far: exit");
    try asmFails(source.items, .jump_too_far, 2, 17);
    // One instruction fewer is just in reach.
    const cut = std.mem.indexOf(u8, source.items, "r0 = 0;").?;
    try source.replaceRange(testing.allocator, cut, 7, "");
    var p = try assembled(source.items);
    defer p.deinit(testing.allocator);
    try testing.expectEqual(32767, p.insns[1].off);
    try testing.expectEqual(32768, p.insns[0].imm);
}

test "labels, comments, names and what they come out as" {
    const source =
        \\start:  r6 = r1            // keep the context
        \\        r1 = map_fd(5); r2 = r10
        \\        r2 += -4           # the key
        \\again:  call bpf_map_lookup_elem
        \\        if r0 != 0 goto done
        \\        call helper
        \\        goto again
        \\done:   exit
        \\helper: r1 = map_idx_value(2) + 8
        \\        r2 = code_addr(helper)
        \\        call kfunc(1234, 1)
        \\        .insn ff00000000000000
        \\        r0 = *(u16 *)skb[r1 - 2]
        \\        exit
    ;
    var p = try assembled(source);
    defer p.deinit(testing.allocator);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try ebpf.disasm.write(&w, p.insns, .{});
    try testing.expectEqualStrings(
        \\r6 = r1
        \\r1 = map_fd(5)
        \\r2 = r10
        \\r2 += -0x4
        \\call bpf_map_lookup_elem
        \\if r0 != 0x0 goto +0x2
        \\call +0x2
        \\goto -0x4
        \\exit
        \\r1 = map_idx_value(2) + 0x8
        \\r2 = code_addr(-0x3)
        \\call kfunc(1234, 1)
        \\.insn ff00000000000000
        \\r0 = *(u16 *)skb[r1 - 0x2]
        \\exit
        \\
    , w.buffered());
    var again = try assembled(w.buffered());
    defer again.deinit(testing.allocator);
    try testing.expectEqualSlices(Insn, p.insns, again.insns);
    try testing.expectEqual(3, p.lines[4]);
}

test "every valid instruction survives being printed and read" {
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var code: [2]Insn = undefined;
    var seen: usize = 0;
    for (0..400_000) |_| {
        var b: [8]u8 = undefined;
        r.bytes(&b);
        code[0] = .fromBytes(&b);
        // Most fields of most instructions are zero.
        if (r.boolean()) code[0].off = 0;
        if (r.boolean()) code[0].src = @enumFromInt(r.uintLessThan(u4, 4));
        if (r.boolean()) code[0].imm = 0;
        code[1] = .{ .imm = if (r.boolean()) 0 else r.int(i32) };
        const d = ebpf.insn.decode(&code, 0) catch continue;
        seen += 1;
        const e = ebpf.insn.encode(d.op);
        try testing.expectEqualSlices(Insn, code[0..d.len], e.slice());
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        _ = try ebpf.disasm.writeAt(&w, &code, 0, .{});
        var p = try assembled(w.buffered());
        defer p.deinit(testing.allocator);
        try testing.expectEqualSlices(Insn, code[0..d.len], p.insns);
    }
    try testing.expect(seen > 20_000);
}

test "the builder makes what the assembler makes" {
    var b: ebpf.Builder = .init(testing.allocator);
    defer b.deinit();
    const drop = b.label();
    const sub = b.label();
    b.load(.w, .r2, .r1, 4);
    b.load(.w, .r3, .r1, 0);
    b.mov(.r4, .r3);
    b.alu(.add, .r4, 14);
    b.jump(.r4, .gt, .r2, drop);
    b.constant(.r5, 0xffffffff);
    b.constant(.r5, 0xffffffffffffffff);
    b.constant(.r5, 0x123456789);
    b.store(.dw, .r10, -8, .r5);
    b.store(.w, .r10, -8, 7);
    b.atomic(.dw, .fetch_add, .r10, -8, .r5);
    b.toBe(.r5, 16);
    b.jump32(.r5, .slt, -1, drop);
    b.map(.r1, 3);
    b.call(.map_lookup_elem);
    b.callLocal(sub);
    b.goto(drop);
    b.place(sub);
    b.ret(2);
    b.place(drop);
    b.ret(1);
    var p = try assembled(
        \\r2 = *(u32 *)(r1 + 4); r3 = *(u32 *)(r1 + 0); r4 = r3; r4 += 14
        \\if r4 > r2 goto drop
        \\w5 = 0xffffffff; r5 = -1; r5 = 0x123456789 ll
        \\*(u64 *)(r10 - 8) = r5; *(u32 *)(r10 - 8) = 7
        \\r5 = atomic_fetch_add((u64 *)(r10 - 8), r5); r5 = be16 r5
        \\if w5 s< -1 goto drop
        \\r1 = map_idx(3); call bpf_map_lookup_elem; call sub; goto drop
        \\sub: r0 = 2; exit
        \\drop: r0 = 1; exit
    );
    defer p.deinit(testing.allocator);
    try testing.expectEqualSlices(Insn, p.insns, try b.finish());
}

test "the builder keeps the first mistake" {
    var b: ebpf.Builder = .init(testing.allocator);
    defer b.deinit();
    const l = b.label();
    b.mov(.r0, 0);
    b.goto(l);
    try testing.expectError(error.LabelNotPlaced, b.finish());
    try testing.expectEqual(1, b.failed_at);

    var c: ebpf.Builder = .init(testing.allocator);
    defer c.deinit();
    const m = c.label();
    c.place(m);
    c.exit();
    c.place(m);
    c.toBe(.r0, 7);
    try testing.expectError(error.LabelPlacedTwice, c.finish());

    var d: ebpf.Builder = .init(testing.allocator);
    defer d.deinit();
    d.toBe(.r0, 7);
    try testing.expectError(error.BadInstruction, d.finish());
}

fn faults(source: []const u8, fault: ebpf.interp.Fault, at: usize) !void {
    var p = try assembled(source);
    defer p.deinit(testing.allocator);
    var memory: [16]u8 = @splat(0xAA);
    var fixed: [4]u8 = @splat(1);
    var vm: ebpf.Vm = .init(p.insns, .{ .steps = 10_000 });
    const a = vm.add(&memory, true).?;
    const b = vm.add(&fixed, false).?;
    errdefer std.debug.print("{s}\n", .{source[0..@min(source.len, 80)]});
    try testing.expectError(fault, vm.run(&.{ a, b, memory.len }));
    try testing.expectEqual(at, vm.at);
}

test "the interpreter stops at every edge" {
    try faults("r0 = *(u8 *)(r1 + 16); exit", error.OutOfBounds, 0);
    try faults("r0 = *(u8 *)(r1 - 1); exit", error.OutOfBounds, 0);
    try faults("r0 = *(u64 *)(r1 + 9); exit", error.OutOfBounds, 0);
    try faults("*(u32 *)(r2 + 0) = 0; exit", error.ReadOnly, 0);
    try faults("r0 = *(u64 *)(r2 + 0); exit", error.OutOfBounds, 0);
    try faults("r0 = *(u8 *)(r10 + 0); exit", error.OutOfBounds, 0);
    try faults("r0 = *(u64 *)(r10 - 4); exit", error.OutOfBounds, 0);
    try faults("r0 = *(u8 *)(r10 - 513); exit", error.OutOfBounds, 0);
    try faults("r1 = 0; r0 = *(u8 *)(r1 + 0); exit", error.OutOfBounds, 1);
    try faults("r1 = -1 ll; r0 = *(u8 *)(r1 + 0); exit", error.OutOfBounds, 2);
    try faults("r1 = -8; r0 = *(u64 *)(r1 + 0); exit", error.OutOfBounds, 1);
    try faults("lock *(u32 *)(r1 + 1) += w3; exit", error.Misaligned, 0);
    try faults("r10 = 0; exit", error.FramePointerWritten, 0);
    try faults("r10 = atomic_fetch_add((u64 *)(r1 + 0), r10); exit", error.FramePointerWritten, 0);
    try faults("goto -1", error.TooManySteps, 0);
    try faults("goto +1; exit", error.OutOfProgram, 0);
    try faults("goto -2", error.OutOfProgram, 0);
    try faults("r0 = 0", error.OutOfProgram, 0);
    try faults("f: call f; exit", error.TooManyFrames, 0);
    try faults("call 1; exit", error.UnknownHelper, 0);
    try faults("r1 = map_fd(3); exit", error.UnknownMap, 0);
    try faults("r0 = *(u8 *)skb[0]; exit", error.BadInstruction, 0);
    try faults(".insn 8d00000000000000", error.BadInstruction, 0);
}

test "after a helper its arguments are gone" {
    var p = try assembled("r1 = 1; r2 = 2; r3 = 3; r4 = 4; r5 = 5; r6 = 6; call 7; exit");
    defer p.deinit(testing.allocator);
    const Host = struct {
        fn helper(_: ?*anyopaque, _: *ebpf.Vm, id: i32, args: [5]u64) ebpf.interp.Fault!u64 {
            for (args, 1..) |x, n| if (x != n) return error.UnknownHelper;
            return @intCast(id);
        }
    };
    var vm: ebpf.Vm = .init(p.insns, .{ .host = .{ .helper = Host.helper } });
    try testing.expectEqual(7, try vm.run(&.{}));
    for (vm.regs[1..6], 1..) |r, n| try testing.expect(r != n);
    try testing.expectEqual(6, vm.regs[6]);
}

test "a function has its own stack and keeps the caller's registers" {
    var p = try assembled(
        \\r6 = 5; *(u64 *)(r10 - 8) = 7; r1 = r10; r1 += -8
        \\call f
        \\r0 += r6; r1 = *(u64 *)(r10 - 8); r0 += r1; exit
        \\f: r6 = 100; *(u64 *)(r10 - 8) = 1000; *(u64 *)(r1 + 0) = 20; r0 = *(u64 *)(r10 - 8); exit
    );
    defer p.deinit(testing.allocator);
    var vm: ebpf.Vm = .init(p.insns, .{});
    try testing.expectEqual(1025, try vm.run(&.{}));
    // What the function leaves below the caller's stack is out of reach.
    var q = try assembled("call f; r0 = *(u64 *)(r0 + 0); exit; f: r0 = r10; r0 += -8; exit");
    defer q.deinit(testing.allocator);
    vm = .init(q.insns, .{});
    try testing.expectError(error.OutOfBounds, vm.run(&.{}));
}

test "an address past one region is not in the next" {
    var first: [4096]u8 = @splat(0);
    var second: [4096]u8 = @splat(0);
    var vm: ebpf.Vm = .init(&.{}, .{});
    const base = vm.add(&first, true).?;
    _ = vm.add(&second, true).?;
    try testing.expectError(error.OutOfBounds, vm.slice(base + 4096, 1, false));
    try testing.expectError(error.OutOfBounds, vm.slice(base + 4096 + 100, 1, false));
}

test "regions can be used up, and forgotten" {
    var vm: ebpf.Vm = .init(&.{}, .{});
    var bytes: [8]u8 = @splat(0);
    const first = vm.add(&bytes, true).?;
    for (1..ebpf.interp.max_regions) |_| _ = vm.add(&bytes, true).?;
    try testing.expectEqual(null, vm.add(&bytes, true));
    vm.truncate(0);
    try testing.expectEqual(first, vm.add(&bytes, true).?);
    try testing.expectError(error.OutOfBounds, vm.slice(first, std.math.maxInt(u64), false));
    // Addresses have 32 bits. Nothing looks into this slice.
    const huge = @as([*]u8, &bytes)[0..std.math.maxInt(u32) - 0x10000];
    try testing.expectEqual(null, vm.add(huge, false));
}

const Want = struct { u32, ebpf.checker.Problem, bool };

fn finds(context: ebpf.checker.Context, source: []const u8, want: []const Want) !void {
    var p = try assembled(source);
    defer p.deinit(testing.allocator);
    var buf: [8]ebpf.Finding = undefined;
    const got = try ebpf.check(testing.allocator, p.insns, context, &buf);
    errdefer {
        std.debug.print("{s}\n", .{source[0..@min(source.len, 80)]});
        for (got) |f| std.debug.print("  {f}\n", .{f});
    }
    // Without room for what it finds it stops at the same places.
    for (0..want.len) |room| {
        var few: [8]ebpf.Finding = undefined;
        try testing.expectEqual(room, (try ebpf.check(testing.allocator, p.insns, context, few[0..room])).len);
    }
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqual(w, Want{ g.at, g.problem, g.certain });
}

test "the checker finds" {
    try finds(.other, "", &.{.{ 0, .empty, true }});
    try finds(.other, "r0 = 0; exit", &.{});
    try finds(.other, "exit", &.{.{ 0, .no_return_value, true }});
    try finds(.other, ".insn 8d00000000000000; exit", &.{.{ 0, .unknown_opcode, true }});
    try finds(.other, ".insn b70b000000000000; exit", &.{.{ 0, .bad_register, true }});
    try finds(.other, ".insn b700010000000000; exit", &.{.{ 0, .reserved_field, false }});
    try finds(.other, "r0 = 0; .insn 1800000000000000", &.{.{ 1, .bad_ld64, true }});
    try finds(.other, "goto +5; exit", &.{.{ 0, .jump_outside, true }});
    try finds(.other, "goto -2; exit", &.{.{ 0, .jump_outside, true }});
    try finds(.other, "goto +1; r0 = 1 ll; exit", &.{.{ 0, .jump_into_ld64, true }});
    try finds(.other, "r0 = 0; call f; exit; f: goto -2", &.{.{ 3, .jump_to_other_function, true }});
    try finds(.other, "r0 = 0", &.{.{ 0, .falls_off_end, true }});
    try finds(.other, "call f; r0 = 0; f: exit", &.{.{ 1, .falls_off_end, true }});
    try finds(.other, "r0 = 0; exit; r0 = 1; exit", &.{.{ 2, .unreachable_code, true }});
    try finds(.other, "r0 = 0; if r1 == 0 goto l; exit; l: goto l", &.{.{ 3, .never_ends, true }});
    try finds(.other, "f: call f; r0 = 0; exit", &.{.{ 0, .too_many_frames, true }});
    try finds(.other, "r10 = 0; r0 = 0; exit", &.{.{ 0, .frame_pointer_written, true }});
    try finds(.other, "r0 = r2; exit", &.{.{ 0, .uninitialised, true }});
    try finds(.other, "r6 = r1; call bpf_ktime_get_ns; r0 = r1; exit", &.{.{ 2, .clobbered_by_call, true }});
    try finds(.other, "if r1 == 0 goto l; r2 = 1; l: r0 = r2; exit", &.{.{ 2, .uninitialised, false }});
    try finds(.other, "if r1 == 0 goto l; r0 = 1; l: exit", &.{.{ 2, .no_return_value, false }});
    try finds(.other, "r0 = 1; r0 <<= 64; exit", &.{.{ 1, .shift_too_large, true }});
    try finds(.other, "w0 = 1; w0 s>>= 32; exit", &.{.{ 1, .shift_too_large, true }});
    try finds(.other, "r0 = 1; r0 /= 0; exit", &.{.{ 1, .division_by_zero, true }});
    try finds(.other, "r0 = 1; r0 s%= 0; exit", &.{.{ 1, .division_by_zero, true }});
    try finds(.other, "r0 = 0; r10 *= 2; exit", &.{ .{ 1, .pointer_arithmetic, true }, .{ 1, .frame_pointer_written, true } });
    try finds(.other, "r1 += r10; r0 = 0; exit", &.{.{ 0, .pointer_arithmetic, true }});
    try finds(.other, "r0 = 5; r0 -= r10; exit", &.{.{ 1, .pointer_arithmetic, true }});
    try finds(.other, "r1 = 5; r0 = *(u8 *)(r1 + 0); exit", &.{.{ 1, .not_a_pointer, true }});
    try finds(.other, "r0 = *(u64 *)(r10 - 520); exit", &.{.{ 0, .stack_bounds, true }});
    try finds(.other, "*(u64 *)(r10 + 0) = 1; r0 = 0; exit", &.{.{ 0, .stack_bounds, true }});
    try finds(.other, "*(u64 *)(r10 - 12) = 1; r0 = 0; exit", &.{.{ 0, .stack_alignment, true }});
    try finds(.other, "call 212; exit", &.{.{ 0, .unknown_helper, true }});
    try finds(.other, "*(u64 *)(r10 - 300) = 0; r0 = 0; exit", &.{.{ 0, .stack_alignment, true }});
    try finds(.other,
        \\*(u32 *)(r10 - 300) = 0; call f; exit
        \\f: *(u32 *)(r10 - 300) = 0; r0 = 0; exit
    , &.{.{ 1, .stack_too_large, true }});
    // Known numbers decide branches.
    try finds(.other, "r2 = 1; if r2 == 1 goto l; r0 = r3; l: r0 = 0; exit", &.{});
    try finds(.other, "r2 = 1; if r2 == 2 goto l; r0 = 0; exit; l: r0 = r3; exit", &.{});
}

test "the checker knows lookups and packets" {
    const lookup = "*(u32 *)(r10 - 4) = 0; r2 = r10; r2 += -4; r1 = map_idx(0); call bpf_map_lookup_elem;";
    try finds(.other, lookup ++ "r0 = *(u8 *)(r0 + 0); exit", &.{.{ 6, .maybe_null, true }});
    try finds(.other, lookup ++ "r0 += 1; r0 = 0; exit", &.{.{ 6, .maybe_null, true }});
    try finds(.other, lookup ++ "r6 = r0; if r0 == 0 goto l; r0 = *(u8 *)(r6 + 0); l: exit", &.{});
    try finds(.other, lookup ++ "if r0 != 0 goto l; r0 = *(u8 *)(r0 + 0); l: r0 = 0; exit", &.{.{ 7, .not_a_pointer, true }});

    const packet = "r6 = r1; r2 = *(u32 *)(r1 + 0); r3 = *(u32 *)(r1 + 4); r4 = r2; r4 += 14;";
    const end = "r0 = 1; exit; out: r0 = 1; exit";
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r5 = *(u16 *)(r2 + 12);" ++ end, &.{});
    try finds(.xdp, packet ++ "if r3 < r4 goto out; r5 = *(u16 *)(r4 - 2);" ++ end, &.{});
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r5 = *(u16 *)(r2 + 13);" ++ end, &.{.{ 6, .packet_bounds, true }});
    try finds(.xdp, packet ++ "if r4 <= r3 goto out; r5 = *(u8 *)(r2 + 0);" ++ end, &.{.{ 6, .packet_bounds, true }});
    try finds(.xdp, packet ++ "if r4 >= r3 goto out; r5 = *(u8 *)(r2 + 14);" ++ end, &.{});
    try finds(.xdp, packet ++ "if r4 >= r3 goto out; r5 = *(u8 *)(r2 + 15);" ++ end, &.{.{ 6, .packet_bounds, true }});
    try finds(.xdp, packet ++ "if r2 == 0 goto l; if r4 > r3 goto out; l: r5 = *(u8 *)(r2 + 0);" ++ end, &.{.{ 7, .packet_bounds, false }});
    try finds(.xdp, packet ++ "if r4 <= r3 goto l; goto +0; l: r5 = *(u8 *)(r2 + 0);" ++ end[0..14], &.{.{ 7, .packet_bounds, false }});
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r1 = r6; r7 = r2; r2 = 0; call bpf_xdp_adjust_head; r5 = *(u8 *)(r7 + 0);" ++ end, &.{.{ 10, .packet_moved, true }});
    try finds(.xdp, "r0 = *(u32 *)(r1 + 24); exit", &.{.{ 0, .context_bounds, true }});
    try finds(.xdp, "*(u32 *)(r1 + 0) = 0; r0 = 0; exit", &.{.{ 0, .context_write, true }});
    try finds(.xdp, packet ++ "r5 = *(u8 *)(r3 + 0);" ++ "r0 = 1; exit", &.{.{ 5, .packet_bounds, true }});
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r5 = 1; lock *(u32 *)(r2 + 0) += w5;" ++ end, &.{.{ 7, .atomic_place, true }});
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r5 = *(u64 *)(r2 + 0); r5 = *(u8 *)(r5 + 0);" ++ end, &.{.{ 7, .not_a_pointer, true }});
    // What is known survives a call to a function that leaves the packet where it is.
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r7 = r2; call f; r5 = *(u8 *)(r7 + 14);" ++ end ++ "; f: r0 = 0; exit", &.{.{ 8, .packet_bounds, true }});
    try finds(.xdp, packet ++ "if r4 > r3 goto out; r7 = r2; r1 = r6; r2 = 0; call f; r5 = *(u8 *)(r7 + 14);" ++ end ++ "; f: call bpf_xdp_adjust_head; exit", &.{});
    try finds(.other, "w1 += 1; r0 = 0; exit", &.{.{ 0, .pointer_arithmetic, true }});
    // The same numbers are other fields elsewhere.
    try finds(.other, packet ++ "r5 = *(u16 *)(r2 + 12); " ++ "r0 = 1; exit", &.{});
}

test "random bytes harm neither the checker nor the interpreter" {
    var random: std.Random.DefaultPrng = .init(testing.random_seed);
    errdefer std.debug.print("seed {d}\n", .{testing.random_seed});
    const r = random.random();
    for (0..20_000) |_| {
        var code: [24]Insn = undefined;
        const n = 1 + r.uintLessThan(usize, code.len);
        for (code[0..n]) |*i| {
            var b: [8]u8 = undefined;
            r.bytes(&b);
            i.* = .fromBytes(&b);
            i.dst = @enumFromInt(r.uintLessThan(u4, 11));
            i.src = if (r.boolean()) .r0 else @enumFromInt(r.uintLessThan(u4, 11));
            i.off = if (r.boolean()) 0 else r.intRangeAtMost(i16, -8, 8);
            i.imm = if (r.boolean()) 0 else r.intRangeAtMost(i32, -8, 8);
        }
        var buf: [4]ebpf.Finding = undefined;
        _ = try ebpf.check(testing.allocator, code[0..n], .xdp, &buf);
        var memory: [32]u8 = @splat(0);
        var vm: ebpf.Vm = .init(code[0..n], .{ .steps = 500 });
        _ = vm.run(&.{vm.add(&memory, true).?}) catch {};
    }
}
