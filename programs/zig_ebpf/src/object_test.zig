//! Objects that clang made, against what libbpf makes of the same files.

const std = @import("std");
const vectors = @import("vectors");
const ebpf = @import("root.zig");
const Insn = ebpf.Insn;
const testing = std.testing;

fn open(bytes: []const u8) !ebpf.Object {
    var report: ebpf.object.Report = .{};
    return ebpf.Object.open(testing.allocator, bytes, &report) catch |e| {
        std.debug.print("{s}: {s}\n", .{ report.name, report.problem.text() });
        return e;
    };
}

/// The types of an object file that has nothing else.
fn typesOf(gpa: std.mem.Allocator, bytes: []const u8) !ebpf.Btf {
    const e = try ebpf.elf.Elf.parse(bytes);
    for (1..e.sectionCount()) |i| {
        const s = try e.section(i);
        if (std.mem.eql(u8, s.name, ".BTF")) return ebpf.Btf.parse(gpa, s.data);
    }
    return error.NoTypes;
}

fn compare(o: *const ebpf.Object, want: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    var program: ?*ebpf.object.Program = null;
    var at: usize = 0;
    var programs: usize = 0;
    var wrong: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next().?;
        at = try std.fmt.parseInt(usize, f.next().?, 10);
        if (at == 0) {
            if (program) |p| try testing.expectEqual(p.code.len, programs);
            program = o.program(name) orelse return error.TestUnexpectedResult;
            programs = 0;
        }
        programs += 1;
        var b: [8]u8 = undefined;
        _ = try std.fmt.hexToBytes(&b, f.next().?);
        const map = f.next().?;
        try testing.expect(at < program.?.code.len);
        var got = program.?.code[at];
        if (got.code == 0x18 and (got.src == .r5 or got.src == .r6)) {
            try testing.expectEqualStrings(map, o.maps[@intCast(got.imm)].name);
            got.src = if (got.src == .r5) .r1 else .r2;
            got.imm = 0;
        } else try testing.expectEqualStrings("-", map);
        const wanted: Insn = .fromBytes(&b);
        if (!std.meta.eql(wanted, got)) {
            std.debug.print("{s} {d}: {x}, libbpf has {x}\n", .{ name, at, &got.toBytes(), &b });
            wrong += 1;
        }
    }
    try testing.expectEqual(program.?.code.len, programs);
    try testing.expectEqual(0, wrong);
}

test "programs are put together as libbpf does it" {
    var o = try open(vectors.demo_object);
    defer o.close(testing.allocator);
    try testing.expectEqualStrings("GPL", o.license);
    try testing.expectEqual(2, o.programs.len);
    try compare(&o, vectors.demo_libbpf);

    const hash = o.map("pairs").?;
    try testing.expectEqual(1, hash.type);
    try testing.expectEqual(8, hash.key_size);
    try testing.expectEqual(4, hash.value_size);
    try testing.expectEqual(1024, hash.max_entries);
    try testing.expectEqual(1, hash.flags);
    const array = o.map("per_protocol").?;
    try testing.expectEqual(16, array.value_size);
    try testing.expectEqualStrings("stat", o.btf.?.get(array.value_type).name);
    try testing.expectEqualSlices(u8, &.{ 64, 0, 0, 0 }, o.map(".rodata").?.data.?);
    try testing.expect(o.map(".rodata").?.read_only);
    try testing.expectEqual(null, o.map(".bss").?.data);
}

test "CO-RE relocations give what libbpf gives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var o = try open(vectors.core_object);
    defer o.close(testing.allocator);
    const target = try typesOf(arena.allocator(), vectors.target_object);
    var report: ebpf.object.Report = .{};
    o.relocate(testing.allocator, &target, &report) catch |e| {
        std.debug.print("{s}: {s}\n", .{ report.name, report.problem.text() });
        return e;
    };
    try testing.expect(!o.needsRelocation());
    try o.relocate(testing.allocator, &target, &report);
    try compare(&o, vectors.core_libbpf);
}

/// Memory with an unreadable page behind it, so that reading too far is noticed even where the
/// compiler does not check.
const Guarded = struct {
    pages: []align(std.heap.page_size_min) u8,
    room: usize,

    fn init(room: usize) !Guarded {
        const page = std.heap.pageSize();
        const whole = std.mem.alignForward(usize, room, page);
        const m = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), whole + page);
        if (@import("builtin").os.tag == .linux) {
            const r = std.os.linux.mprotect(m.ptr + whole, page, .{});
            if (r != 0) return error.NoGuard;
        }
        return .{ .pages = m, .room = whole };
    }

    fn copy(g: Guarded, bytes: []const u8) []u8 {
        const to = g.pages[g.room - bytes.len .. g.room];
        @memcpy(to, bytes);
        return to;
    }
};

fn damage(r: std.Random, bytes: []u8) []u8 {
    var b = bytes;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        const at = r.uintLessThan(usize, b.len);
        const word = [_]u32{ 0, 1, 0xff, 0xffff, 0x7fffffff, 0x80000000, 0xffffffff, r.int(u32), r.uintLessThan(u32, 256), @intCast(b.len) };
        switch (r.uintLessThan(u8, 8)) {
            0 => b[at] = r.int(u8),
            1 => b[at] ^= @as(u8, 1) << r.int(u3),
            // Keeps the end at the guard page.
            2 => if (r.uintLessThan(u8, 8) == 0) {
                b = b[@min(at, b.len - 1)..];
            },
            3 => {
                const from = r.uintLessThan(usize, b.len);
                const n = @min(r.uintLessThan(usize, 64), b.len - @max(at, from));
                std.mem.copyBackwards(u8, b[at..][0..n], b[from..][0..n]);
            },
            else => {
                const w = at & ~@as(usize, 3);
                if (w + 4 <= b.len) std.mem.writeInt(u32, b[w..][0..4], word[r.uintLessThan(usize, word.len)], .little);
            },
        }
    }
    return b;
}

/// Open, relocate, check and print; nothing may go wrong but by an error.
fn use(gpa: std.mem.Allocator, bytes: []const u8, target: *const ebpf.Btf) !bool {
    var report: ebpf.object.Report = .{};
    var o = ebpf.Object.open(gpa, bytes, &report) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        std.mem.doNotOptimizeAway(report.name.len + report.problem.text().len);
        return false;
    };
    defer o.close(gpa);
    o.relocate(gpa, target, &report) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    for (o.programs) |p| {
        var findings: [16]ebpf.Finding = undefined;
        _ = try ebpf.check(gpa, p.code, .other, &findings);
    }
    return true;
}

test "an object can be cut off anywhere" {
    const gpa = testing.allocator;
    const g = try Guarded.init(1 << 16);
    var good = try typesOf(gpa, vectors.target_object);
    defer good.deinit(gpa);
    var n: usize = 0;
    while (n < vectors.demo_object.len) : (n += 7) _ = try use(gpa, g.copy(vectors.demo_object[0..n]), &good);
    n = 0;
    while (n < good.bytes.len) : (n += 1) try testing.expectError(error.BadBtf, ebpf.Btf.parse(gpa, g.copy(good.bytes[0..n])));
}

/// BTF from words, with the strings given.
fn make(gpa: std.mem.Allocator, words: []const u32, strings: []const u8) ![]u8 {
    const b = try gpa.alloc(u8, 24 + words.len * 4 + strings.len);
    for ([_]u32{ 0x0001eb9f, 24, 0, @intCast(words.len * 4), @intCast(words.len * 4), @intCast(strings.len) }, 0..) |w, i| std.mem.writeInt(u32, b[i * 4 ..][0..4], w, .little);
    for (words, 0..) |w, i| std.mem.writeInt(u32, b[24 + i * 4 ..][0..4], w, .little);
    @memcpy(b[24 + words.len * 4 ..], strings);
    return b;
}

test "types that are made to be trouble" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const S = 4 << 24;
    // A section whose variable comes later and has a name outside of the strings.
    try testing.expectError(error.BadBtf, ebpf.Btf.parse(gpa, try make(gpa, &.{ 0, 15 << 24 | 1, 4, 2, 0, 4, 999, 14 << 24, 1, 0 }, "\x00")));
    // A name that is too long.
    const long = try gpa.alloc(u8, 5000);
    @memset(long, 'a');
    long[0] = 0;
    long[long.len - 1] = 0;
    try testing.expectError(error.BadBtf, ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, S, 0 }, long)));
    // Too many of them; void is one.
    const many = try testing.allocator.alloc(u32, ebpf.btf.max_types * 3);
    defer testing.allocator.free(many);
    for (0..ebpf.btf.max_types) |i| many[i * 3 ..][0..3].* = .{ 0, 7 << 24, 0 };
    const crowd = try make(testing.allocator, many, "\x00");
    defer testing.allocator.free(crowd);
    try testing.expectError(error.BadBtf, ebpf.Btf.parse(testing.allocator, crowd));
    // A typedef of itself.
    const circle = try ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, 8 << 24, 1 }, "\x00a\x00"));
    try testing.expectEqual(null, circle.resolve(1));
    try testing.expectEqual(null, circle.size(1));

    // Each struct has the next one twice, without a name: 2^30 ways to the last.
    var words: std.ArrayList(u32) = .empty;
    for (0..30) |i| try words.appendSlice(gpa, &.{ if (i == 0) 1 else 0, S | 2, 8, 0, @intCast(i + 2), 0, 0, @intCast(i + 2), 0 });
    try words.appendSlice(gpa, &.{ 0, S, 8 });
    const wide = try ebpf.Btf.parse(gpa, try make(gpa, words.items, "\x00a\x00"));
    const local = try ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, S | 1, 4, 3, 2, 0, 5, 1 << 24, 4, 32 }, "\x00a\x00x\x00int\x00"));
    var code = [_]Insn{.{ .code = 0xb7, .imm = 1 }};
    var relocator = try ebpf.core_relo.Relocator.init(gpa, &local, &wide);
    relocator.work = 100_000;
    try testing.expectError(error.TooComplex, relocator.apply(&code, .{ .at = 0, .type = 1, .access = "0:0", .kind = .field_exists }));

    // An offset far beyond any type.
    const big = try ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, S, 0xffffffff }, "\x00a\x00"));
    var r2 = try ebpf.core_relo.Relocator.init(gpa, &big, &big);
    try testing.expectError(error.BadRelocation, r2.apply(&code, .{ .at = 0, .type = 1, .access = "4294967295", .kind = .field_byte_offset }));
}

test "an object cannot name a descriptor of its loader" {
    const gpa = testing.allocator;
    const bytes = try gpa.dupe(u8, vectors.demo_object);
    defer gpa.free(bytes);
    const e = try ebpf.elf.Elf.parse(bytes);
    // Without its relocations, and with a map descriptor in the first instruction that had one.
    var done = false;
    for (1..e.sectionCount()) |i| {
        const s = try e.section(i);
        if (!std.mem.eql(u8, s.name, ".relxdp")) continue;
        const target = try e.section(s.info);
        const at = @intFromPtr(target.data.ptr) - @intFromPtr(bytes.ptr);
        for (0..ebpf.elf.Elf.relCount(s)) |k| {
            const x = ebpf.elf.Elf.relocation(s, k);
            if (bytes[at + @as(usize, @intCast(x.offset))] == 0x18 and !done) {
                bytes[at + @as(usize, @intCast(x.offset)) + 1] |= 0x10;
                done = true;
            }
        }
        // SHT_NULL: the section is not there.
        std.mem.writeInt(u32, bytes[@intCast(std.mem.readInt(u64, bytes[40..48], .little) + i * 64 + 4)..][0..4], 0, .little);
    }
    try testing.expect(done);
    var report: ebpf.object.Report = .{};
    try testing.expectError(error.BadObject, ebpf.Object.open(gpa, bytes, &report));
    try testing.expectEqual(ebpf.object.Problem.bad_relocation, report.problem);
}

fn badBtf(gpa: std.mem.Allocator, words: []const u32, strings: []const u8) !void {
    errdefer std.debug.print("accepted {any}\n", .{words});
    try testing.expectError(error.BadBtf, ebpf.Btf.parse(gpa, try make(gpa, words, strings)));
}

test "types that refer to what is not there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const s = "\x00a\x00";
    const int = [_]u32{ 1, 1 << 24, 4, 32 };
    _ = try ebpf.Btf.parse(gpa, try make(gpa, &int, s));
    // An int of 17 bytes; kinds 0, 20 and 31; types cut short.
    try badBtf(gpa, &.{ 1, 1 << 24, 17, 32 }, s);
    for ([_]u32{ 0, 20, 31 }) |kind| try badBtf(gpa, &.{ 1, kind << 24, 4, 32 }, s);
    for (1..4) |n| try badBtf(gpa, int[0..n], s);
    // Every kind that has another type, with one that is the first too many, and with a good one.
    const two = [_]u32{ 1, 1 << 24, 4, 32 };
    for ([_]u32{ 2, 8, 9, 10, 11, 12, 13, 18 }) |kind| {
        _ = try ebpf.Btf.parse(gpa, try make(gpa, &(two ++ [_]u32{ 0, kind << 24, 2 }), s));
        try badBtf(gpa, &(two ++ [_]u32{ 0, kind << 24, 3 }), s);
    }
    for ([_]u32{ 14, 17 }) |kind| try badBtf(gpa, &(two ++ [_]u32{ 0, kind << 24, 3, 0 }), s);
    // Arrays, members, parameters, variables of sections; then names.
    try badBtf(gpa, &.{ 0, 3 << 24, 0, 2, 1, 1 }, s);
    try badBtf(gpa, &.{ 0, 3 << 24, 0, 1, 2, 1 }, s);
    for ([_]u32{ 4, 5 }) |kind| {
        try badBtf(gpa, &.{ 0, kind << 24 | 1, 0, 1, 2, 0 }, s);
        try badBtf(gpa, &.{ 0, kind << 24 | 1, 0, 3, 1, 0 }, s);
    }
    try badBtf(gpa, &.{ 0, 13 << 24 | 1, 0, 1, 2 }, s);
    try badBtf(gpa, &.{ 0, 13 << 24 | 1, 0, 3, 1 }, s);
    try badBtf(gpa, &.{ 0, 6 << 24 | 1, 4, 3, 1 }, s);
    try badBtf(gpa, &.{ 0, 19 << 24 | 1, 8, 3, 1, 0 }, s);
    try badBtf(gpa, &.{ 0, 15 << 24 | 1, 0, 1, 0, 0 }, s);
    try badBtf(gpa, &.{ 0, 15 << 24 | 1, 0, 2, 0, 0 }, s);
    try badBtf(gpa, &.{ 3, 4 << 24, 0 }, s);
    // Strings: none, no empty one at the start, no end.
    for ([_][]const u8{ "", "a\x00", "\x00a" }) |bad| try badBtf(gpa, &.{}, bad);

    const good = try make(gpa, &int, s);
    for ([_]struct { usize, u32 }{
        .{ 0, 0x0001eb9e },  .{ 0, 0x0002eb9f }, .{ 4, 23 },    .{ 4, @intCast(good.len + 1) },
        .{ 8, 1000 },        .{ 12, 1000 },      .{ 16, 1000 }, .{ 20, 1000 },
        .{ 20, 0xffffffff },
    }) |c| {
        const b = try gpa.dupe(u8, good);
        std.mem.writeInt(u32, b[c[0]..][0..4], c[1], .little);
        errdefer std.debug.print("accepted {any}\n", .{c});
        try testing.expectError(error.BadBtf, ebpf.Btf.parse(gpa, b));
    }
    const b = try ebpf.Btf.parse(gpa, good);
    try testing.expectEqual(null, b.string(3));
    try testing.expectEqualStrings("a", b.string(1).?);
}

test "file headers that are not those of a BPF object" {
    const gpa = testing.allocator;
    const b = try gpa.dupe(u8, vectors.demo_object);
    defer gpa.free(b);
    const n = std.mem.readInt(u16, b[60..62], .little);
    // Magic, class, byte order, type, machine, size of a section header, section of the names.
    for ([_]usize{ 0, 4, 5, 16, 18, 58 }) |at| {
        b[at] ^= 3;
        try testing.expectError(error.BadElf, ebpf.elf.Elf.parse(b));
        b[at] ^= 3;
    }
    std.mem.writeInt(u16, b[62..64], n, .little);
    try testing.expectError(error.BadElf, ebpf.elf.Elf.parse(b));
    @memcpy(b, vectors.demo_object);
    const e = try ebpf.elf.Elf.parse(b);
    try testing.expectError(error.BadElf, e.section(n));
    try testing.expectError(error.BadElf, e.symbol(e.symbolCount()));

    const headers: usize = @intCast(std.mem.readInt(u64, b[40..48], .little));
    for (1..n) |i| if ((try e.section(i)).type == 2) {
        // The symbol table: its strings in no section, a part of a symbol; and a second one.
        const h = b[headers + i * 64 ..][0..64];
        const saved = h.*;
        std.mem.writeInt(u32, h[40..44], n, .little);
        try testing.expectError(error.BadElf, ebpf.elf.Elf.parse(b));
        h.* = saved;
        h[32] -= 1;
        try testing.expectError(error.BadElf, ebpf.elf.Elf.parse(b));
        h.* = saved;
        const other = if (i == 1) 2 else i - 1;
        b[headers + other * 64 ..][0..64].* = saved;
        try testing.expectError(error.BadElf, ebpf.elf.Elf.parse(b));
        break;
    };
}

test "ways to a field that the types do not have" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const S = 4 << 24;
    // struct a { int x[2][1]; }; struct b { int x[1]; }; struct c { struct c x; };
    const types = try ebpf.Btf.parse(gpa, try make(gpa, &.{
        1, S | 1,   8, 3,  2, 0,
        0, 3 << 24, 0, 3,  4, 2,
        0, 3 << 24, 0, 4,  4, 1,
        5, 1 << 24, 4, 32, 9, S | 1,
        4, 3,       3, 0,  11, S | 1,
        4, 3,       6, 0,
    }, "\x00a\x00x\x00int\x00b\x00c\x00"));
    var deep: [141]u8 = undefined;
    for (&deep, 0..) |*c, i| c.* = if (i % 2 == 0) '0' else ':';
    for ([_]struct { u32, []const u8, bool }{
        .{ 1, "0", true },
        .{ 1, "0:0:1:0", true },
        // Past the first dimension, which is longer than 1, and past the second, which is not
        // the end of the struct.
        .{ 1, "0:0:2:0", false },
        .{ 1, "0:0:1:1", false },
        .{ 1, "0:1", false },
        .{ 1, "0:0:0:0:0", false },
        .{ 1, "", false },
        .{ 1, "0:", false },
        .{ 1, "0:-1", false },
        // The last member may be longer than it says.
        .{ 5, "0:0:5", true },
        .{ 6, "0:0:0:0", true },
        .{ 6, &deep, false },
    }) |c| {
        errdefer std.debug.print("{d} {s}\n", .{ c[0], c[1] });
        var code = [_]Insn{.{ .code = 0xb7, .imm = 1 }};
        var relocator = try ebpf.core_relo.Relocator.init(gpa, &types, &types);
        const got = relocator.apply(&code, .{ .at = 0, .type = c[0], .access = c[1], .kind = .field_exists });
        if (c[2]) try testing.expectEqual(ebpf.core_relo.Outcome{ .value = 1 }, try got) else try testing.expectError(error.BadRelocation, got);
    }
}

test "relocations that make no sense" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // enum e { x = 1 }; int; and a kernel that has neither
    const local = try ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, 6 << 24 | 1, 4, 3, 1, 5, 1 << 24, 4, 32 }, "\x00e\x00x\x00int\x00"));
    const kernel = try ebpf.Btf.parse(gpa, try make(gpa, &.{}, "\x00"));
    var r = try ebpf.core_relo.Relocator.init(gpa, &local, &kernel);
    const E = ebpf.core_relo.Error;
    for ([_]struct { usize, u32, []const u8, ebpf.core_relo.Kind, E }{
        .{ 0, 1, "0", .type_matches, error.Unsupported },
        .{ 0, 1, "1", .type_exists, error.BadRelocation },
        .{ 0, 1, "0:0", .type_exists, error.BadRelocation },
        .{ 0, 1, "1", .enumval_exists, error.BadRelocation },
        .{ 0, 2, "0", .enumval_exists, error.BadRelocation },
        .{ 0, 1, "x", .enumval_exists, error.BadRelocation },
        .{ 1, 1, "0", .type_exists, error.BadRelocation },
        .{ 0, 3, "0", .type_exists, error.BadRelocation },
        .{ 0, 1, "0", .type_id_local, error.WrongInstruction },
    }) |c| {
        errdefer std.debug.print("{t} {s}\n", .{ c[3], c[2] });
        var code = [_]Insn{.{ .code = 0xb7, .imm = 5 }};
        try testing.expectError(c[4], r.apply(&code, .{ .at = c[0], .type = c[1], .access = c[2], .kind = c[3] }));
    }
    // An enumerator that is not there takes both halves of a 64-bit immediate, if there are two.
    const relo: ebpf.core_relo.Relocation = .{ .at = 0, .type = 1, .access = "0", .kind = .enumval_value };
    var wide = [_]Insn{ .{ .code = 0x18, .imm = 1 }, .{ .code = 0 } };
    try testing.expectEqual(.poisoned, try r.apply(&wide, relo));
    try testing.expectEqual(0x85, wide[1].code);
    var half = [_]Insn{.{ .code = 0x18, .imm = 1 }};
    try testing.expectError(error.BadRelocation, r.apply(&half, relo));
}

/// An object to be damaged in one place.
const Patient = struct {
    bytes: []u8,

    fn header(p: Patient, name: []const u8) !*[64]u8 {
        const e = try ebpf.elf.Elf.parse(p.bytes);
        for (1..e.sectionCount()) |i| if (std.mem.eql(u8, (try e.section(i)).name, name)) {
            return p.bytes[@intCast(std.mem.readInt(u64, p.bytes[40..48], .little) + i * 64)..][0..64];
        };
        return error.NoSection;
    }

    fn section(p: Patient, name: []const u8) ![]u8 {
        const h = try p.header(name);
        return p.bytes[@intCast(std.mem.readInt(u64, h[24..32], .little))..][0..@intCast(std.mem.readInt(u64, h[32..40], .little))];
    }

    /// The entry of a symbol in the symbol table.
    fn symbol(p: Patient, name: []const u8) ![]u8 {
        const e = try ebpf.elf.Elf.parse(p.bytes);
        for (0..e.symbolCount()) |i| if (std.mem.eql(u8, (try e.symbol(i)).name, name)) return (try p.section(".symtab"))[i * 24 ..][0..24];
        return error.NoSymbol;
    }

    fn symbolNumber(p: Patient, name: []const u8) !u32 {
        return @intCast((@intFromPtr((try p.symbol(name)).ptr) - @intFromPtr((try p.section(".symtab")).ptr)) / 24);
    }

    /// The first relocation of the section "xdp" that is for this symbol.
    fn relocation(p: Patient, name: []const u8) ![]u8 {
        const all = try p.section(".relxdp");
        const n = try p.symbolNumber(name);
        var at: usize = 0;
        while (at < all.len) : (at += 16) if (std.mem.readInt(u32, all[at + 12 ..][0..4], .little) == n) return all[at..][0..16];
        return error.NoRelocation;
    }

    /// The instruction that a relocation is for.
    fn target(p: Patient, name: []const u8) ![]u8 {
        return (try p.section("xdp"))[@intCast(std.mem.readInt(u64, (try p.relocation(name))[0..8], .little))..][0..16];
    }

    /// One of the three tables of .BTF.ext: 8 functions, 16 lines, 24 CO-RE.
    fn info(p: Patient, which: usize) ![]u8 {
        const d = try p.section(".BTF.ext");
        return d[std.mem.readInt(u32, d[4..8], .little) + std.mem.readInt(u32, d[which..][0..4], .little) ..];
    }

    /// A name in the strings of .BTF becomes another.
    fn rename(p: Patient, name: []const u8) !void {
        const d = try p.section(".BTF");
        var buf: [32]u8 = undefined;
        const at = std.mem.indexOf(u8, d, try std.fmt.bufPrint(&buf, "\x00{s}\x00", .{name})) orelse return error.NoName;
        d[at + 1] ^= 1;
    }

    /// The type with this number of the .maps member `name`, as bytes.
    fn mapMember(p: Patient, name: []const u8) ![]u8 {
        const d = try p.section(".BTF");
        var b = try ebpf.Btf.parse(testing.allocator, d);
        defer b.deinit(testing.allocator);
        for (1..b.offsets.len) |i| {
            const t = b.get(@intCast(i));
            if (t.kind == .@"struct" and t.name.len == 0) for (0..t.len) |k| {
                if (std.mem.eql(u8, b.member(t, k).name, name)) return d[24 + b.offsets[b.member(t, k).type] ..];
            };
        }
        return error.NoMember;
    }
};

fn put(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}

fn get(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

const Damage = enum {
    old_maps,
    text_cut,
    btf_twice,
    no_btf,
    ext_magic,
    ext_head_small,
    ext_head_large,
    ext_offset,
    ext_length,
    ext_tail,
    ext_record_small,
    ext_record_odd,
    ext_count,
    ext_name,
    ext_section,
    ext_instruction,
    map_unknown_member,
    map_not_a_symbol,
    map_no_type,
    map_not_a_pointer,
    map_not_an_array,
    map_two_sizes,
    rel_section,
    rela,
    rel_offset_odd,
    rel_offset_far,
    rel_twice,
    rel_type,
    rel_call_for_data,
    rel_external,
    rel_no_data,
    rel_past_data,
    rel_inside_map,
    rel_call_nowhere,
    function_section,
    function_odd,
    function_empty,
    function_long,
    function_inside,
    call_nowhere,
    core_access,
    core_kind,

    fn do(d: Damage, p: Patient) !ebpf.object.Problem {
        switch (d) {
            .old_maps => {
                const h = try p.header(".maps");
                put(h, 0, get(h, 0) + 1);
                return .old_maps;
            },
            .text_cut => {
                (try p.header(".text"))[32] -= 4;
                return .bad_function;
            },
            .btf_twice => {
                put(try p.header(".BTF.ext"), 0, get(try p.header(".BTF"), 0));
                return .bad_btf;
            },
            .no_btf => {
                for ([_][]const u8{ ".BTF.ext", ".BTF" }) |n| {
                    const h = try p.header(n);
                    put(h, 0, get(h, 0) + 1);
                }
                return .no_btf_for_maps;
            },
            .ext_magic => (try p.section(".BTF.ext"))[0] ^= 1,
            .ext_head_small => put(try p.section(".BTF.ext"), 4, 23),
            .ext_head_large => put(try p.section(".BTF.ext"), 4, 1 << 20),
            .ext_offset => put(try p.section(".BTF.ext"), 8, 1 << 20),
            .ext_length => put(try p.section(".BTF.ext"), 12, 3),
            .ext_tail => put(try p.section(".BTF.ext"), 12, get(try p.section(".BTF.ext"), 12) + 4),
            .ext_record_small => put(try p.info(16), 0, 12),
            .ext_record_odd => put(try p.info(8), 0, 9),
            .ext_count => put(try p.info(8), 8, 0xffffffff),
            .ext_name => put(try p.info(8), 4, 0xffffffff),
            .ext_section => put(try p.info(8), 4, 0),
            .ext_instruction => put(try p.info(8), 12, 4),
            .map_unknown_member => {
                try p.rename("map_flags");
                return .bad_map;
            },
            .map_not_a_symbol => {
                try p.rename("pairs");
                return .bad_map;
            },
            .map_no_type => {
                // The length of the array that "type" points to is the type.
                const t = try p.mapMember("map_flags");
                const m = try p.mapMember("type");
                put(m, 8, get(t, 8));
                const d2 = try p.section(".BTF");
                var b = try ebpf.Btf.parse(testing.allocator, d2);
                defer b.deinit(testing.allocator);
                put(d2, 24 + b.offsets[get(t, 8)] + 20, 0);
                return .bad_map;
            },
            .map_not_a_pointer => {
                // An int in the place of a pointer needs four bytes more, a "const" none.
                (try p.mapMember("map_flags"))[7] = 10;
                return .bad_map;
            },
            .map_not_an_array => {
                const m = try p.mapMember("max_entries");
                put(m, 8, get(try p.mapMember("key"), 8));
                return .bad_map;
            },
            .map_two_sizes => {
                try renameTo(p, "max_entries", "value_size");
                return .bad_map;
            },
            .rel_section => {
                put(try p.header(".relxdp"), 44, 1000);
                return .not_an_object;
            },
            .rela => {
                put(try p.header(".relxdp"), 4, 4);
                return .rela;
            },
            .rel_offset_odd => (try p.relocation("pairs"))[0] += 4,
            .rel_offset_far => put(try p.relocation("pairs"), 0, 1 << 20),
            .rel_twice => put(try p.relocation("pairs"), 0, get(try p.relocation("per_protocol"), 0)),
            .rel_type => put(try p.relocation("pairs"), 8, 3),
            .rel_call_for_data => put(try p.relocation("pairs"), 8, 10),
            .rel_external => {
                put(try p.relocation("pairs"), 12, 0);
                return .external;
            },
            .rel_no_data => put(try p.relocation("pairs"), 12, try p.symbolNumber("LICENSE")),
            .rel_past_data => put(try p.target("seen"), 4, 1 << 20),
            .rel_inside_map => put(try p.target("pairs"), 4, 8),
            .rel_call_nowhere => {
                // `sum` calls `fold`.
                const all = try p.section(".relxdp");
                var at: usize = 0;
                while (get(all, at + 8) != 10) at += 16;
                put((try p.section("xdp"))[get(all, at)..], 4, 5000);
                return .call_outside;
            },
            .function_section => {
                std.mem.writeInt(u16, (try p.symbol("twice"))[6..8], 0xfff1, .little);
                return .bad_function;
            },
            .function_odd => {
                (try p.symbol("step"))[8] += 4;
                return .bad_function;
            },
            .function_empty => {
                put(try p.symbol("twice"), 16, 0);
                return .bad_function;
            },
            .function_long => {
                put(try p.symbol("fold"), 16, 1 << 20);
                return .bad_function;
            },
            .function_inside => {
                (try p.symbol("step"))[8] -= 8;
                return .bad_function;
            },
            .call_nowhere => {
                put(try p.section(".text"), 12, 1);
                return .call_outside;
            },
            .core_access => {
                put(try p.info(24), 20, 0xffffffff);
                return .bad_core;
            },
            .core_kind => {
                put(try p.info(24), 24, 13);
                return .bad_core;
            },
        }
        return if (std.mem.startsWith(u8, @tagName(d), "ext")) .bad_btf_ext else .bad_relocation;
    }

    /// The first name moves to where the second is.
    fn renameTo(p: Patient, from: []const u8, to: []const u8) !void {
        const d = try p.section(".BTF");
        const strings = 24 + get(d, 16);
        const a = std.mem.indexOf(u8, d, from).? - strings;
        const b = std.mem.indexOf(u8, d, to).? - strings;
        var at: usize = 24;
        while (at < strings) : (at += 4) if (get(d, at) == a) put(d, at, @intCast(b));
    }
};

test "each kind of damage has its own answer" {
    const gpa = testing.allocator;
    for (std.enums.values(Damage)) |d| {
        errdefer std.debug.print("damage: {t}\n", .{d});
        const from: []const u8 = if (d == .core_access or d == .core_kind) vectors.core_object else vectors.demo_object;
        const p: Patient = .{ .bytes = try gpa.dupe(u8, from) };
        defer gpa.free(p.bytes);
        const want = try d.do(p);
        var report: ebpf.object.Report = .{};
        if (ebpf.Object.open(gpa, p.bytes, &report)) |o| {
            var object = o;
            object.close(gpa);
            return error.Accepted;
        } else |e| try testing.expectEqual(error.BadObject, e);
        try testing.expectEqual(want, report.problem);
    }
}

const Part = struct { name: []const u8, type: u32 = 1, flags: u32 = 0, info: u32 = 0, bytes: []const u8 };
const Function = struct { name: []const u8 = "f", section: u32 = 3, start: u32, len: u32, kind: u8 = 2 };

/// An object with these sections, from number 3 on, and global functions.
fn objectOf(gpa: std.mem.Allocator, parts: []const Part, functions: []const Function) ![]u8 {
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, 0);
    var symbols: std.ArrayList(u8) = .empty;
    defer symbols.deinit(gpa);
    try symbols.appendNTimes(gpa, 0, 24);
    for (functions) |f| {
        var s: [24]u8 = @splat(0);
        put(&s, 0, @intCast(names.items.len));
        try names.appendSlice(gpa, f.name);
        try names.append(gpa, 0);
        s[4] = 0x10 | f.kind;
        std.mem.writeInt(u16, s[6..8], @intCast(f.section), .little);
        put(&s, 8, f.start * 8);
        put(&s, 16, f.len * 8);
        try symbols.appendSlice(gpa, &s);
    }
    var headers: std.ArrayList(u8) = .empty;
    defer headers.deinit(gpa);
    try headers.appendNTimes(gpa, 0, 3 * 64);
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    try b.appendNTimes(gpa, 0, 64);
    // One part twice in a row is in the file once, with two headers.
    var last: usize = 0;
    for (parts, 0..) |x, i| {
        var h: [64]u8 = @splat(0);
        put(&h, 0, @intCast(names.items.len));
        try names.appendSlice(gpa, x.name);
        try names.append(gpa, 0);
        put(&h, 4, x.type);
        put(&h, 8, x.flags);
        put(&h, 44, x.info);
        const again = i != 0 and x.bytes.ptr == parts[i - 1].bytes.ptr;
        if (!again) last = b.items.len;
        put(&h, 24, @intCast(last));
        put(&h, 32, @intCast(x.bytes.len));
        try headers.appendSlice(gpa, &h);
        if (!again) try b.appendSlice(gpa, x.bytes);
    }
    for ([_][]const u8{ names.items, symbols.items }, [_]u32{ 3, 2 }, 1..) |bytes, kind, i| {
        const h = headers.items[i * 64 ..][0..64];
        put(h, 4, kind);
        put(h, 24, @intCast(b.items.len));
        put(h, 32, @intCast(bytes.len));
        put(h, 40, 1);
        try b.appendSlice(gpa, bytes);
    }
    put(b.items, 40, @intCast(b.items.len));
    try b.appendSlice(gpa, headers.items);
    b.items[0..20].* = "\x7fELF".* ++ .{ 2, 1, 1 } ++ @as([9]u8, @splat(0)) ++ .{ 1, 0, 247, 0 };
    b.items[58] = 64;
    std.mem.writeInt(u16, b.items[60..62], @intCast(parts.len + 3), .little);
    b.items[62] = 1;
    return b.toOwnedSlice(gpa);
}

fn opens(gpa: std.mem.Allocator, bytes: []const u8, want: ?ebpf.object.Problem) !void {
    var report: ebpf.object.Report = .{};
    var o = ebpf.Object.open(gpa, bytes, &report) catch |e| {
        try testing.expectEqual(error.BadObject, e);
        return testing.expectEqual(want, report.problem);
    };
    o.close(gpa);
    try testing.expectEqual(want, null);
}

test "an object can have 64 maps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const parts: [ebpf.object.max_maps + 1]Part = @splat(.{ .name = ".data.x", .bytes = "four" });
    try opens(gpa, try objectOf(gpa, parts[1..], &.{}), null);
    try opens(gpa, try objectOf(gpa, &parts, &.{}), .too_many_maps);

    // struct { int (*type)[2]; } a, and so on: every variable is the same one.
    const int = [_]u32{ 0, 1 << 24, 4, 32 };
    const start = int ++ [_]u32{ 0, 3 << 24, 0, 1, 1, 2, 0, 2 << 24, 2, 0, 4 << 24 | 1, 8, 3, 3, 0, 1, 14 << 24, 4, 1 };
    for ([_]u32{ ebpf.object.max_maps, ebpf.object.max_maps + 1 }) |n| {
        var words: std.ArrayList(u32) = .empty;
        try words.appendSlice(gpa, &start);
        try words.appendSlice(gpa, &.{ 8, 15 << 24 | n, 8 });
        for (0..n) |_| try words.appendSlice(gpa, &.{ 5, 0, 8 });
        const types = try make(gpa, words.items, "\x00a\x00type\x00.maps\x00");
        const all = [_]Part{ .{ .name = ".maps", .bytes = "eight..." }, .{ .name = ".BTF", .bytes = types } };
        try opens(gpa, try objectOf(gpa, &all, &.{.{ .name = "a", .start = 0, .len = 1, .kind = 1 }}), if (n > ebpf.object.max_maps) .too_many_maps else null);
    }
}

test "objects have a largest size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const most = ebpf.max_insns;
    const programs = ebpf.object.max_programs;
    const exit: Insn = .{ .code = 0x95 };
    const many = try gpa.alloc(Insn, most + 1);
    @memset(many, exit);
    const small = try gpa.alloc(Function, programs + 1);
    for (small, 0..) |*f, i| f.* = .{ .start = @intCast(i), .len = 1 };
    // Each program calls a function of 9000 instructions.
    const callers = try gpa.alloc(Insn, 2 * programs + 9000);
    @memset(callers, exit);
    const calling = try gpa.alloc(Function, programs + 1);
    for (0..programs) |i| {
        callers[i * 2] = .{ .code = 0x85, .src = .r1, .imm = @intCast(2 * programs - i * 2 - 1) };
        calling[i] = .{ .start = @intCast(i * 2), .len = 2 };
    }
    calling[programs] = .{ .start = 2 * programs, .len = 9000 };
    for ([_]struct { []const Insn, []const Function, ?ebpf.object.Problem }{
        .{ many[0..programs], small[0..programs], null },
        .{ many[0 .. programs + 1], small, .too_many_programs },
        .{ many[0..most], &.{.{ .start = 0, .len = most }}, null },
        .{ many, &.{.{ .start = 0, .len = most }}, .bad_function },
        .{ callers, calling, .too_many_insns },
    }) |c| {
        const part: Part = .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(c[0]) };
        try opens(gpa, try objectOf(gpa, &.{part}, c[1]), c[2]);
    }
}

fn outcome(gpa: std.mem.Allocator, local: []const u32, kernel: []const u32, access: []const u8, kind: ebpf.core_relo.Kind) !ebpf.core_relo.Outcome {
    const names = "\x00a\x00x\x00int\x00a___old\x00";
    const here = try ebpf.Btf.parse(gpa, try make(gpa, local, names));
    const there = try ebpf.Btf.parse(gpa, try make(gpa, kernel, names));
    var r = try ebpf.core_relo.Relocator.init(gpa, &here, &there);
    // 0 is what the compiler has for an offset, 1 for a question.
    var code = [_]Insn{.{ .code = 0xb7, .imm = if (kind == .field_byte_offset) 0 else 1 }};
    return r.apply(&code, .{ .at = 0, .type = 1, .access = access, .kind = kind });
}

test "types that are not quite those of the kernel" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const S = 4 << 24;
    const int = [_]u32{ 5, 1 << 24, 4, 32 };
    const one = [_]u32{ 1, S | 1, 8, 3, 2, 0 } ++ int;
    // Two of the name with the field at the same place, then at two places.
    const same = one ++ [_]u32{ 1, S | 1, 16, 3, 2, 0 };
    const other = one ++ [_]u32{ 1, S | 1, 16, 3, 2, 64 };
    try testing.expectEqual(0, (try outcome(gpa, &one, &same, "0:0", .field_byte_offset)).value);
    try testing.expectError(error.Ambiguous, outcome(gpa, &one, &other, "0:0", .field_byte_offset));
    try testing.expectError(error.Ambiguous, outcome(gpa, &one, &other, "0:0", .field_exists));
    // What is after "___" does not count, on either side.
    const flavour = [_]u32{ 9, S | 1, 8, 3, 2, 0 } ++ int;
    try testing.expectEqual(1, (try outcome(gpa, &flavour, &one, "0:0", .field_exists)).value);

    // An array of 4 here and of 2 or 3 there; then no array at all.
    const four = [_]u32{ 1, S | 2, 24, 3, 3, 0, 5, 2, 128 } ++ int ++ [_]u32{ 0, 3 << 24, 0, 2, 2, 4 };
    const two = [_]u32{ 1, S | 2, 24, 3, 3, 0, 5, 2, 128 } ++ int ++ [_]u32{ 0, 3 << 24, 0, 2, 2, 2 };
    const single = [_]u32{ 1, S | 2, 24, 3, 2, 0, 5, 2, 128 } ++ int;
    try testing.expectEqual(1, (try outcome(gpa, &four, &two, "0:0:1", .field_exists)).value);
    try testing.expectEqual(0, (try outcome(gpa, &four, &two, "0:0:2", .field_exists)).value);
    try testing.expectEqual(0, (try outcome(gpa, &four, &single, "0:0:0", .field_exists)).value);

    // A member without a name is searched when it is a struct, not when it is an enum with an x.
    const inner = [_]u32{ 1, S | 1, 8, 0, 3, 0 } ++ int;
    try testing.expectEqual(1, (try outcome(gpa, &one, &(inner ++ [_]u32{ 0, S | 1, 4, 3, 2, 0 }), "0:0", .field_exists)).value);
    try testing.expectEqual(0, (try outcome(gpa, &one, &(inner ++ [_]u32{ 0, 6 << 24 | 2, 4, 3, 2, 0, 0 }), "0:0", .field_exists)).value);

    // enum a { x = -1 }, signed and not, in 64 bits.
    for ([_]u32{ 1 << 31, 0 }, [_]i32{ -1, 0 }) |signed, high| {
        const e = try ebpf.Btf.parse(gpa, try make(gpa, &.{ 1, signed | 6 << 24 | 1, 4, 3, 0xffffffff }, "\x00a\x00x\x00"));
        var r = try ebpf.core_relo.Relocator.init(gpa, &e, &e);
        var code = [_]Insn{ .{ .code = 0x18, .imm = -1 }, .{ .code = 0, .imm = high } };
        _ = try r.apply(&code, .{ .at = 0, .type = 1, .access = "0", .kind = .enumval_value });
        try testing.expectEqual(high, code[1].imm);
    }

    // typedef int a[4], and a struct of that name.
    const list = [_]u32{ 1, 8 << 24, 2, 0, 3 << 24, 0, 3, 3, 4 } ++ int;
    const no_list = [_]u32{ 1, 8 << 24, 2, 0, S | 1, 12, 3, 3, 64 } ++ int;
    try testing.expectEqual(1, (try outcome(gpa, &list, &list, "0:1", .field_exists)).value);
    try testing.expectEqual(0, (try outcome(gpa, &list, &no_list, "0:1", .field_exists)).value);

    // typedef a: a pointer to a function that takes such a pointer.
    const itself = [_]u32{ 1, 8 << 24, 2, 0, 2 << 24, 3, 0, 13 << 24 | 1, 0, 0, 2 };
    try testing.expectEqual(0, (try outcome(gpa, &itself, &itself, "0", .type_exists)).value);
}

test "instructions that do not fit their relocation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const S = 4 << 24;
    const E64 = 19 << 24;
    const Kind = ebpf.core_relo.Kind;
    const word = [_]u32{ 1, S | 1, 8, 3, 2, 0, 5, 1 << 24, 4, 32 };
    const long = [_]u32{ 1, S | 1, 8, 3, 2, 32, 5, 1 << 24, 8, 64 };
    const far = [_]u32{ 1, S | 1, 1 << 20, 3, 2, 1 << 20, 5, 1 << 24, 4, 32 };
    const bits = 1 << 31;
    const wrong = error.WrongInstruction;
    for ([_]struct { []const u32, []const u32, []const u8, Kind, Insn, anyerror!i16 }{
        // A register where the number should be; another number; no number at all.
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0xbf }, wrong },
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0xb7, .imm = 4 }, wrong },
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0x95 }, wrong },
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0x61, .off = 4 }, wrong },
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0x61, .off = -1 }, wrong },
        // A load of 1 byte for a field of 4 that has 8 there, and one of 4.
        .{ &word, &long, "0:0", .field_byte_offset, .{ .code = 0x71 }, wrong },
        .{ &word, &long, "0:0", .field_byte_offset, .{ .code = 0x61 }, 4 },
        // Half of a 64-bit immediate.
        .{ &word, &word, "0:0", .field_byte_offset, .{ .code = 0x18 }, wrong },
        // Offsets of 128 KiB do not fit.
        .{ &word, &far, "0:0", .field_byte_offset, .{ .code = 0x61 }, wrong },
        // An enumerator of 41 bits in 32.
        .{ &.{ 1, E64 | 1, 8, 3, 0, 256 }, &.{ 1, E64 | 1, 8, 3, 0, 256 }, "0", .enumval_value, .{ .code = 0xb7 }, wrong },
        // Bit fields in a type of 3 bytes and in one of none; and 70 bits of 64.
        .{ &.{ 1, bits | S | 1, 8, 3, 2, 3 << 24, 5, 1 << 24, 3, 24 }, &word, "0:0", .field_byte_offset, .{ .code = 0xb7 }, error.BadRelocation },
        .{ &.{ 1, bits | S | 1, 8, 3, 2, 3 << 24, 5, 1 << 24, 0, 0 }, &word, "0:0", .field_byte_offset, .{ .code = 0xb7 }, error.BadRelocation },
        .{ &.{ 1, bits | S | 1, 8, 3, 2, 70 << 24, 5, 1 << 24, 8, 64 }, &word, "0:0", .field_byte_offset, .{ .code = 0xb7 }, error.BadRelocation },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const names = "\x00a\x00x\x00int\x00";
        const here = try ebpf.Btf.parse(gpa, try make(gpa, c[0], names));
        const there = try ebpf.Btf.parse(gpa, try make(gpa, c[1], names));
        var r = try ebpf.core_relo.Relocator.init(gpa, &here, &there);
        var code = [_]Insn{c[4]};
        const got = r.apply(&code, .{ .at = 0, .type = 1, .access = c[2], .kind = c[3] });
        if (c[5]) |off| {
            _ = try got;
            try testing.expectEqual(off, code[0].off);
            try testing.expectEqual(0x79, code[0].code);
        } else |e| try testing.expectError(e, got);
    }
    // 64-bit immediates that name a map, have an offset, or have no second half.
    for ([_][2]Insn{
        .{ .{ .code = 0x18, .src = .r1, .imm = 1 }, .{ .code = 0 } },
        .{ .{ .code = 0x18, .off = 1, .imm = 1 }, .{ .code = 0 } },
        // Not the number that a question has, in either half.
        .{ .{ .code = 0x18, .imm = 2 }, .{ .code = 0 } },
        .{ .{ .code = 0x18, .imm = 1 }, .{ .code = 0, .imm = 1 } },
        .{ .{ .code = 0x18, .imm = 1 }, .{ .code = 0x95 } },
    }) |pair| {
        const types = try ebpf.Btf.parse(gpa, try make(gpa, &word, "\x00a\x00x\x00int\x00"));
        var r = try ebpf.core_relo.Relocator.init(gpa, &types, &types);
        var code = pair;
        try testing.expectError(wrong, r.apply(&code, .{ .at = 0, .type = 1, .access = "0:0", .kind = .field_exists }));
    }
    // A function that takes an int is not one that takes a pointer.
    const takes_int = [_]u32{ 1, 8 << 24, 2, 0, 2 << 24, 3, 0, 13 << 24 | 1, 0, 0, 4, 5, 1 << 24, 4, 32 };
    const takes_pointer = [_]u32{ 1, 8 << 24, 2, 0, 2 << 24, 3, 0, 13 << 24 | 1, 0, 0, 2, 5, 1 << 24, 4, 32 };
    try testing.expectEqual(1, (try outcome(gpa, &takes_int, &takes_int, "0", .type_exists)).value);
    try testing.expectEqual(0, (try outcome(gpa, &takes_int, &takes_pointer, "0", .type_exists)).value);
}

test "an object has its types once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const types: Part = .{ .name = ".BTF", .bytes = try make(gpa, &.{ 1, 1 << 24, 4, 32 }, "\x00int\x00") };
    try opens(gpa, try objectOf(gpa, &.{types}, &.{}), null);
    try opens(gpa, try objectOf(gpa, &.{ types, types }, &.{}), .bad_btf);
}

test "constants are for reading" {
    const gpa = testing.allocator;
    const bytes = try objectOf(gpa, &.{ .{ .name = ".rodata", .bytes = "abcd" }, .{ .name = ".data", .bytes = "efg" } }, &.{});
    defer gpa.free(bytes);
    var report: ebpf.object.Report = .{};
    var o = try ebpf.Object.open(gpa, bytes, &report);
    defer o.close(gpa);
    // linux/bpf.h: BPF_F_MMAPABLE is 1 << 10, BPF_F_RDONLY_PROG 1 << 7.
    try testing.expectEqual(1 << 10 | 1 << 7, o.map(".rodata").?.flags);
    try testing.expect(o.map(".rodata").?.read_only);
    try testing.expectEqualStrings("abcd", o.map(".rodata").?.data.?);
    try testing.expectEqual(1 << 10, o.map(".data").?.flags);
    try testing.expect(!o.map(".data").?.read_only);
}

test "maps that contradict themselves" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const names = "\x00a\x00type\x00.maps\x00key\x00key_size\x00values\x00value\x00value_size\x00max_entries\x00int\x00";
    const Member = struct { []const u8, u32 };
    // 1 is an int, 3 a pointer to int[2], 5 a pointer to int[4], 6 one to int, 7 one to int[0].
    const start = [_]u32{
        0, 1 << 24, 4, 32,
        0, 3 << 24, 0, 1, 1, 2,
        0, 2 << 24, 2,
        0, 3 << 24, 0, 1, 1, 4,
        0, 2 << 24, 4,
        0, 2 << 24, 1,
        0, 2 << 24, 8,
        0, 3 << 24, 0, 1, 1, 0,
    };
    for ([_]struct { []const Member, ?ebpf.object.Problem }{
        .{ &.{ .{ "type", 3 }, .{ "key", 6 }, .{ "key_size", 5 }, .{ "value", 6 }, .{ "value_size", 5 } }, null },
        // The second of these is a union.
        .{ &.{.{ "type", 3 }}, null },
        .{ &.{.{ "type", 3 }}, .bad_map },
        .{ &.{ .{ "type", 3 }, .{ "key", 6 }, .{ "key_size", 3 } }, .bad_map },
        .{ &.{ .{ "type", 3 }, .{ "key_size", 3 }, .{ "key", 6 } }, .bad_map },
        .{ &.{ .{ "type", 3 }, .{ "value_size", 3 }, .{ "value", 6 } }, .bad_map },
        // An int, whose size is the number of a type.
        .{ &.{ .{ "type", 3 }, .{ "key", 1 } }, .bad_map },
        .{ &.{ .{ "type", 3 }, .{ "max_entries", 6 } }, .bad_map },
        .{ &.{ .{ "type", 3 }, .{ "values", 3 } }, .inner_map },
        .{ &.{ .{ "type", 3 }, .{ "int", 3 } }, .bad_map },
        .{ &.{.{ "type", 7 }}, .bad_map },
        .{ &.{.{ "max_entries", 3 }}, .bad_map },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var words: std.ArrayList(u32) = .empty;
        try words.appendSlice(gpa, &start);
        try words.appendSlice(gpa, &.{ 0, @as(u32, if (i == 2) 5 else 4) << 24 | @as(u32, @intCast(c[0].len)), @intCast(c[0].len * 8) });
        for (c[0], 0..) |m, k| try words.appendSlice(gpa, &.{ nameAt(names, m[0]), m[1], @intCast(k * 64) });
        try words.appendSlice(gpa, &.{ nameAt(names, "a"), 14 << 24, 9, 1, nameAt(names, ".maps"), 15 << 24 | 1, 8, 10, 0, 8 });
        const all = [_]Part{ .{ .name = ".maps", .bytes = "eight..." }, .{ .name = ".BTF", .bytes = try make(gpa, words.items, names) } };
        try opens(gpa, try objectOf(gpa, &all, &.{.{ .name = "a", .start = 0, .len = 1, .kind = 1 }}), c[1]);
    }
}

fn nameAt(names: []const u8, name: []const u8) u32 {
    var at: usize = 0;
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| : (at += n.len + 1) if (std.mem.eql(u8, n, name)) return @intCast(at);
    unreachable;
}

test "every relocation is used once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const code = [_]Insn{ .{ .code = 0x18, .dst = .r1 }, .{ .code = 0 }, .{ .code = 0x18, .dst = .r2 }, .{ .code = 0 }, .{ .code = 0x95 } };
    const xdp: Part = .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(&code) };
    const data: Part = .{ .name = ".data.x", .bytes = "eight..." };
    const symbols = [_]Function{ .{ .start = 0, .len = code.len }, .{ .name = "x", .section = 4, .start = 0, .len = 1, .kind = 1 } };
    const table = struct {
        fn of(a: std.mem.Allocator, places: []const u32) !Part {
            const b = try a.alloc(u8, places.len * 16);
            // R_BPF_64_64 for the symbol "x".
            for (places, 0..) |at, i| for ([_]u32{ at * 8, 0, 1, 2 }, 0..) |w, k| put(b, i * 16 + k * 4, w);
            return .{ .name = ".relxdp", .type = 9, .info = 3, .bytes = b };
        }
    }.of;
    const at0 = try table(gpa, &.{0});
    const at2 = try table(gpa, &.{2});
    for ([_]struct { []const Part, ?ebpf.object.Problem }{
        .{ &.{ xdp, data, at0 }, null },
        .{ &.{ xdp, data, try table(gpa, &.{ 2, 0 }) }, null },
        .{ &.{ xdp, data, try table(gpa, &.{ 0, 0 }) }, .bad_relocation },
        .{ &.{ xdp, data, try table(gpa, &.{ 0, 1 }) }, .bad_relocation },
        .{ &.{ xdp, data, at0, at2 }, .bad_relocation },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try opens(gpa, try objectOf(gpa, c[0], &symbols), c[1]);
    }
    // The address of the program itself, and of the middle of an instruction.
    for ([_]i32{ 0, 4, 8 }, [_]?ebpf.object.Problem{ null, .call_outside, .call_outside }) |addend, want| {
        var own = code;
        own[0].imm = addend;
        const ref = try table(gpa, &.{0});
        put(@constCast(ref.bytes), 12, 1);
        const part: Part = .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(&own) };
        try opens(gpa, try objectOf(gpa, &.{ part, data, ref }, &symbols), want);
    }
}

test "sections that share their bytes do not multiply them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const code = try gpa.alloc(Insn, 1 << 13);
    @memset(code, .{ .code = 0x95 });
    // 64 KiB, 100 times.
    for ([_]Part{
        .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(code) },
        .{ .name = "license", .bytes = std.mem.sliceAsBytes(code) },
        .{ .name = ".relxdp", .type = 9, .bytes = std.mem.sliceAsBytes(code) },
    }) |part| {
        var parts: [100]Part = @splat(part);
        const bytes = try objectOf(gpa, &parts, &.{});
        var room: std.heap.FixedBufferAllocator = .init(try gpa.alloc(u8, 1 << 20));
        try opens(room.allocator(), bytes, .not_an_object);
        try opens(gpa, try objectOf(gpa, parts[0..1], &.{}), null);
    }
}

/// .BTF.ext with lines and CO-RE relocations, each: section name, how many, then the records.
fn extOf(gpa: std.mem.Allocator, functions: []const u32, lines: []const u32, relocations: []const u32) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    const f: u32 = @intCast(functions.len * 4);
    const l: u32 = @intCast(lines.len * 4);
    const r: u32 = @intCast(relocations.len * 4);
    const head = [_]u32{ 0x0001eb9f, 32, 0, f, f, l, f + l, r };
    for ([_][]const u32{ &head, functions, lines, relocations }) |words| {
        const to = try b.addManyAsSlice(gpa, words.len * 4);
        for (words, 0..) |w, i| put(to, i * 4, w);
    }
    return b.items;
}

test "what programs share is counted for each" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const programs = 1000;
    // Each program calls the function at the end, which has all the records.
    var code: [2 * programs + 2]Insn = @splat(.{ .code = 0x95 });
    var functions: [programs + 1]Function = undefined;
    for (functions[0..programs], 0..) |*f, i| {
        code[i * 2] = .{ .code = 0x85, .src = .r1, .imm = @intCast(2 * programs - i * 2 - 1) };
        f.* = .{ .start = @intCast(i * 2), .len = 2 };
    }
    functions[programs] = .{ .start = 2 * programs, .len = 2 };
    const at = 2 * programs * 8;
    const xdp: Part = .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(&code) };
    const types: Part = .{ .name = ".BTF", .bytes = try make(gpa, &.{ 1, 1 << 24, 4, 32 }, "\x00int\x00xdp\x00000\x00") };
    const enough = ebpf.object.max_records / programs + 1;
    for ([_]u32{ 10, enough }) |n| {
        var records: std.ArrayList(u32) = .empty;
        try records.appendSlice(gpa, &.{ 16, 5, n });
        for (0..n) |_| try records.appendSlice(gpa, &.{ at, 1, 9, 8 });
        for ([_][]u8{ try extOf(gpa, &.{}, records.items, &.{}), try extOf(gpa, &.{}, &.{}, records.items) }) |ext| {
            const bytes = try objectOf(gpa, &.{ xdp, types, .{ .name = ".BTF.ext", .bytes = ext } }, &functions);
            try opens(gpa, bytes, if (n == 10) null else .too_many_records);
        }
    }
}

test "records go with their function" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    // The program at 2 calls the one at 0; there is a third at 4, and code in another section.
    const code = [_]Insn{ .{ .code = 0xb7 }, .{ .code = 0x95 }, .{ .code = 0x85, .src = .r1, .imm = -3 }, .{ .code = 0x95 }, .{ .code = 0xb7 }, .{ .code = 0x95 } };
    const functions = [_]Function{ .{ .start = 0, .len = 2 }, .{ .name = "g", .start = 2, .len = 2 }, .{ .name = "h", .start = 4, .len = 2 }, .{ .name = "i", .section = 4, .start = 0, .len = 6 } };
    const types = try make(gpa, &.{ 1, 1 << 24, 4, 32 }, "\x00int\x00xdp\x00tc\x00");
    const ext = try extOf(gpa, &.{ 8, 9, 1, 0, 90, 5, 4, 32, 14, 16, 12, 0, 10, 8, 99 }, &.{ 16, 9, 2, 8, 0, 0, 91, 0, 0, 0, 90, 5, 4, 40, 0, 0, 5, 24, 0, 0, 3, 8, 0, 0, 1, 16, 0, 0, 2 }, &.{});
    const bytes = try objectOf(gpa, &.{ .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(&code) }, .{ .name = "tc", .flags = 4, .bytes = try gpa.dupe(u8, std.mem.sliceAsBytes(&code)) }, .{ .name = ".BTF", .bytes = types }, .{ .name = ".BTF.ext", .bytes = ext } }, &functions);
    var report: ebpf.object.Report = .{};
    var o = try ebpf.Object.open(gpa, bytes, &report);
    defer o.close(gpa);
    const g = o.program("g").?;
    try testing.expectEqualSlices([4]u32, &.{ .{ 0, 0, 0, 2 }, .{ 1, 0, 0, 3 }, .{ 3, 0, 0, 1 } }, g.line_info);
    try testing.expectEqualSlices([2]u32, &.{ .{ 0, 12 }, .{ 2, 10 } }, g.func_info);
    const h = o.program("h").?;
    try testing.expectEqualSlices([4]u32, &.{.{ 1, 0, 0, 5 }}, h.line_info);
    try testing.expectEqualSlices([2]u32, &.{.{ 0, 14 }}, h.func_info);
    const i = o.program("i").?;
    try testing.expectEqualSlices([4]u32, &.{ .{ 0, 0, 0, 90 }, .{ 1, 0, 0, 91 } }, i.line_info);
}

test "names and ways have a longest length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const code = [_]Insn{ .{ .code = 0xb7 }, .{ .code = 0x95 } };
    for ([_]usize{ ebpf.btf.max_name, ebpf.btf.max_name + 1 }) |n| {
        const strings = try std.mem.concat(gpa, u8, &.{ "\x00int\x00xdp\x00", try gpa.alloc(u8, n), "\x00" });
        @memset(strings[9..][0..n], '0');
        const types: Part = .{ .name = ".BTF", .bytes = try make(gpa, &.{ 1, 1 << 24, 4, 32 }, strings) };
        const xdp: Part = .{ .name = "xdp", .flags = 4, .bytes = std.mem.sliceAsBytes(&code) };
        const long: Part = .{ .name = strings[9..][0..n], .bytes = "" };
        const f = [_]Function{.{ .start = 0, .len = 2 }};
        const way: Part = .{ .name = ".BTF.ext", .bytes = try extOf(gpa, &.{}, &.{}, &.{ 16, 5, 1, 0, 1, 9, 8 }) };
        const name: Part = .{ .name = ".BTF.ext", .bytes = try extOf(gpa, &.{}, &.{ 16, 9, 0 }, &.{}) };
        const good = n == ebpf.btf.max_name;
        try opens(gpa, try objectOf(gpa, &.{ xdp, types, way }, &f), if (good) null else .bad_core);
        try opens(gpa, try objectOf(gpa, &.{ xdp, types, long, name }, &f), if (good) null else .bad_btf_ext);
    }
}

test "relocating counts what it reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const Kind = ebpf.core_relo.Kind;
    var s: [504]u8 = @splat('n');
    s[0] = 0;
    s[501..].* = "\x00x\x00".*;
    const zeros: [400]u8 = @splat('0');
    const S = 4 << 24;
    // A type with a long name, one with such a member before x, and an enum with such a name.
    for ([_]struct { []const u32, []const u8, Kind, usize }{
        .{ &.{ 1, 1 << 24, 4, 32 }, "0", .type_exists, 500 },
        .{ &.{ 502, S | 2, 8, 1, 2, 0, 502, 2, 32, 0, 1 << 24, 4, 32 }, "0:1", .field_exists, 500 },
        .{ &.{ 502, 6 << 24 | 2, 4, 1, 0, 502, 1 }, "1", .enumval_exists, 500 },
        .{ &.{ 502, 1 << 24, 4, 32 }, &zeros, .field_exists, 400 },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const types = try ebpf.Btf.parse(gpa, try make(gpa, c[0], &s));
        var r = try ebpf.core_relo.Relocator.init(gpa, &types, &types);
        const relo: ebpf.core_relo.Relocation = .{ .at = 0, .type = 1, .access = c[1], .kind = c[2] };
        const before = r.work;
        var code = [_]Insn{.{ .code = 0xb7, .imm = 1 }};
        _ = try r.apply(&code, relo);
        try testing.expect(before - r.work >= c[3]);
        r.work = c[3] - 1;
        code[0].imm = 1;
        try testing.expectError(error.TooComplex, r.apply(&code, relo));
    }
    // The largest number there is, for an array of one and for the thing itself.
    const array = [_]u32{ 1, 1 << 24, 1, 8, 0, 3 << 24, 0, 1, 1, 1, 502, 8 << 24, 2 };
    const types = try ebpf.Btf.parse(gpa, try make(gpa, &array, &s));
    var r = try ebpf.core_relo.Relocator.init(gpa, &types, &types);
    for ([_]u32{ 2, 3 }) |id| for ([_][]const u8{ "4294967295:1", "4294967295:4294967295", "0:4294967295" }) |way| {
        var code = [_]Insn{.{ .code = 0xb7, .imm = 1 }};
        try testing.expectError(error.BadRelocation, r.apply(&code, .{ .at = 0, .type = id, .access = way, .kind = .field_exists }));
    };
}

// Last, as it is the slowest.
test "damaged objects and types end in an error at worst" {
    const gpa = testing.allocator;
    const seconds_worth = 6000;
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    errdefer std.debug.print("seed {d}\n", .{testing.random_seed});
    const r = prng.random();
    const g = try Guarded.init(1 << 16);
    const g2 = try Guarded.init(1 << 16);
    var good = try typesOf(gpa, vectors.target_object);
    defer good.deinit(gpa);
    var opened: usize = 0;
    var parsed: usize = 0;
    for (0..seconds_worth) |i| {
        const from: []const u8 = if (i % 2 == 0) vectors.demo_object else vectors.core_object;
        // Every fourth time the object is whole and the kernel's types are damaged.
        if (i % 4 == 3) {
            var t = ebpf.Btf.parse(gpa, damage(r, g2.copy(good.bytes))) catch continue;
            defer t.deinit(gpa);
            parsed += 1;
            _ = try use(gpa, g.copy(from), &t);
        } else opened += @intFromBool(try use(gpa, damage(r, g.copy(from)), &good));
    }
    // Damage that is always refused at once would test little.
    try testing.expect(opened > seconds_worth / 20 and parsed > seconds_worth / 40);
}
