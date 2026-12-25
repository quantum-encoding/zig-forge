//! Tests whose inputs and answers come from outside: vectors/README.md.

const std = @import("std");
const vectors = @import("vectors");
const ebpf = @import("root.zig");
const insn = ebpf.insn;
const Insn = ebpf.Insn;
const testing = std.testing;

fn hexBytes(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const b = try gpa.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(b, text);
}

fn toInsns(gpa: std.mem.Allocator, text: []const u8) ![]Insn {
    const b = try hexBytes(gpa, text);
    return insn.fromBytes(b, try gpa.alloc(Insn, b.len / 8)).?;
}

const Field = union(enum) {
    any,
    is: i32,

    fn parse(s: []const u8) !Field {
        return if (std.mem.eql(u8, s, "any")) .any else .{ .is = try std.fmt.parseInt(i32, s, 0) };
    }

    fn has(f: Field, v: i32) bool {
        return f == .any or f.is == v;
    }
};

const Row = struct { code: u8, src: Field, off: Field, imm: Field, group: insn.Group };

fn rfcRows(gpa: std.mem.Allocator) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    var lines = std.mem.tokenizeScalar(u8, vectors.rfc9669, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        try rows.append(gpa, .{
            .code = try std.fmt.parseInt(u8, f.next().?, 0),
            .src = try .parse(f.next().?),
            .off = try .parse(f.next().?),
            .imm = try .parse(f.next().?),
            .group = std.meta.stringToEnum(insn.Group, f.next().?).?,
        });
    }
    return rows.items;
}

/// What came after the table of the RFC, or is in its text only.
fn beyondTable(i: Insn) bool {
    return switch (i.code) {
        // Section 5.2: sign-extending loads.
        0x81, 0x89, 0x91 => i.imm == 0,
        // Load-acquire and store-release.
        0xc3, 0xcb, 0xd3, 0xdb => i.imm == 0x100 or i.imm == 0x110,
        // The kernel's use of the offset of a kfunc call.
        0x85 => i.src == .r2 and i.off != 0,
        else => false,
    };
}

test "decode takes exactly the rows of the RFC's table, for every opcode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try rfcRows(arena.allocator());
    try testing.expectEqual(168, rows.len);
    const offs = [_]i16{ 0, 1, 2, 7, 8, 16, 32, 64, -1, 32767, -32768 };
    const imms = [_]i32{ 0, 1, 2, 8, 0x10, 0x20, 0x40, 0x41, 0x50, 0x51, 0xa0, 0xa1, 0xe0, 0xe1, 0xf0, 0xf1, 0x100, 0x110, 0x7fffffff, -1 };
    var accepted: usize = 0;
    for (1..256) |code| for (0..12) |src| for (offs) |off| for (imms) |imm| {
        const i: Insn = .{ .code = @intCast(code), .src = @enumFromInt(src), .off = off, .imm = imm };
        const pair = [2]Insn{ i, .{} };
        const got: ?insn.Group = if (insn.decode(&pair, 0)) |d| insn.group(d.op) else |_| null;
        const want: ?insn.Group = if (src > 10) null else if (beyondTable(i)) got orelse return error.TestUnexpectedResult else for (rows) |r| {
            if (r.code == code and r.src.has(@intCast(src)) and r.off.has(off) and r.imm.has(imm)) break r.group;
        } else null;
        if (got != want) {
            std.debug.print("code {x} src {d} off {d} imm {x}: {any}, want {any}\n", .{ code, src, off, imm, got, want });
            return error.TestUnexpectedResult;
        }
        if (got != null) accepted += 1;
    };
    try testing.expect(accepted > 10_000);
}

fn unwind(_: ?*anyopaque, _: *ebpf.Vm, id: i32, args: [5]u64) ebpf.interp.Fault!u64 {
    // The suite's function 5 returns its argument.
    if (id != 5) return error.UnknownHelper;
    return args[0];
}

test "the programs of bpf_conformance give its answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, vectors.conformance, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next().?;
        const mem = f.next().?;
        const code = try toInsns(gpa, f.next().?);
        const want = try std.fmt.parseInt(u64, f.next().?, 16);
        const memory: []u8 = if (std.mem.eql(u8, mem, "-")) &.{} else try hexBytes(gpa, mem);
        var vm: ebpf.Vm = .init(code, .{ .host = .{ .helper = unwind } });
        const base: u64 = if (memory.len == 0) 0 else vm.add(memory, true).?;
        n += 1;
        const got = vm.run(&.{ base, memory.len }) catch |e| {
            // A call through a register, which neither the RFC nor the kernel has.
            if (std.mem.eql(u8, name, "callx") and e == error.BadInstruction) continue;
            std.debug.print("{s}: {t} at {d}\n", .{ name, e, vm.at });
            return e;
        };
        if (got != want) {
            std.debug.print("{s}: {x}, want {x}\n", .{ name, got, want });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(313, n);
}

test "text is as llvm-objdump writes it, and gives the same bytes back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, vectors.llvm, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        const code = try toInsns(gpa, line[0..tab]);
        const text = line[tab + 1 ..];
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        _ = try ebpf.disasm.writeAt(&w, code, 0, .{ .helper_names = false, .pseudo = false });
        testing.expectEqualStrings(text, w.buffered()[0 .. w.end - 1]) catch |e| {
            std.debug.print("{s}\n", .{line});
            return e;
        };
        n += 1;
        // LLVM writes all three kinds of call alike. Here a sign makes it a local one.
        if (code[0].code == 0x85 and (code[0].src != .r0 or code[0].imm < 0)) continue;
        var report: ebpf.Report = .{};
        const p = ebpf.assemble(gpa, text, &report) catch |e| {
            std.debug.print("{s}: column {d}: {s}\n", .{ text, report.column, report.problem.text() });
            return e;
        };
        try testing.expectEqualSlices(Insn, code, p.insns);
    }
    try testing.expect(n > 700);
}

test "the kernel header and the standard library name the helpers alike" {
    for (1..ebpf.helpers.count + 1) |id| {
        const name = ebpf.helpers.get(@intCast(id)).?.name;
        try testing.expectEqualStrings(name, ebpf.disasm.helperName(@intCast(id)).?);
    }
    try testing.expectEqual(null, ebpf.helpers.get(ebpf.helpers.count + 1));
}

test "the system call's structs are laid out as in the kernel's header" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var lines = std.mem.tokenizeScalar(u8, vectors.attr, '\n');
    var n: usize = 0;
    next: while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next().?;
        const field = f.next().?;
        const offset = try std.fmt.parseInt(usize, f.next().?, 10);
        const size = try std.fmt.parseInt(usize, f.next().?, 10);
        inline for (.{ "MapCreate", "MapElem", "ProgLoad", "TestRun", "LinkCreate", "LinkUpdate", "ProgAttach", "RawTracepoint", "BtfLoad" }) |ours| {
            const T = @field(ebpf.linux.attr, ours);
            if (std.mem.eql(u8, ours, name)) {
                const zero: T = .{};
                inline for (comptime fieldNames(T)) |x| if (std.mem.eql(u8, x, field)) {
                    try testing.expectEqual(offset, @offsetOf(T, x));
                    try testing.expectEqual(size, @sizeOf(@TypeOf(@field(zero, x))));
                    n += 1;
                    continue :next;
                };
            }
        }
        std.debug.print("{s}\n", .{line});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(74, n);
}

/// 0.16 has `fields` here, 0.17 `field_names`.
fn fieldNames(comptime T: type) []const []const u8 {
    const info = @typeInfo(T).@"struct";
    if (@hasField(@TypeOf(info), "field_names")) return info.field_names;
    var names: []const []const u8 = &.{};
    for (info.fields) |f| names = names ++ .{f.name};
    return names;
}

test "sections mean what they mean to libbpf" {
    var lines = std.mem.tokenizeScalar(u8, vectors.sections, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next().?;
        errdefer std.debug.print("{s}\n", .{name});
        const s = ebpf.section.parse(name).?;
        try testing.expectEqual(try std.fmt.parseInt(u32, f.next().?, 10), @intFromEnum(s.type));
        const at = try std.fmt.parseInt(u32, f.next().?, 10);
        try testing.expectEqual(at, if (s.attach) |a| @intFromEnum(a) else 0);
    }
    // All but the two for tcx, which libbpf 1.1 does not have.
    try testing.expectEqual(ebpf.section.names().len - 2 + 6, n);
    for ([_][]const u8{ "", "?", "kprobe", "kprobe/", "uprobe/a", "xdp/b", ".text" }) |bad| try testing.expectEqual(null, ebpf.section.parse(bad));
    const r = ebpf.section.parse("?kretprobe/do_exit").?;
    try testing.expect(r.ret);
    try testing.expectEqualStrings("do_exit", r.target);
}
