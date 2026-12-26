//! Sections made by hand, for what the compilers of tests/data do not write: forms of older
//! and newer producers, and files that ask for endless work.

const std = @import("std");
const zdbg = @import("zdbg");
const testing = std.testing;
const DW = std.dwarf;
const AT = DW.AT;
const FORM = DW.FORM;
const TAG = DW.TAG;

const Bytes = struct {
    list: std.ArrayList(u8) = .empty,

    fn deinit(b: *Bytes) void {
        b.list.deinit(testing.allocator);
    }

    fn int(b: *Bytes, comptime T: type, v: T) !void {
        var x: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &x, v, .little);
        try b.list.appendSlice(testing.allocator, &x);
    }

    fn uleb(b: *Bytes, v: u64) !void {
        var x = v;
        while (x >= 0x80) : (x >>= 7) try b.int(u8, @as(u8, @truncate(x)) | 0x80);
        try b.int(u8, @intCast(x));
    }

    fn text(b: *Bytes, s: []const u8) !void {
        try b.list.appendSlice(testing.allocator, s);
        try b.int(u8, 0);
    }

    fn abbrev(b: *Bytes, code: u64, tag: u64, children: bool, attrs: []const [2]u64) !void {
        try b.uleb(code);
        try b.uleb(tag);
        try b.int(u8, @intFromBool(children));
        for (attrs) |a| {
            try b.uleb(a[0]);
            try b.uleb(a[1]);
        }
        try b.int(u16, 0);
    }

    /// The header of a unit; `finish` fills in the length.
    fn unit(b: *Bytes, version: u16) !usize {
        const at = b.list.items.len;
        try b.int(u32, 0);
        try b.int(u16, version);
        if (version >= 5) {
            try b.int(u8, DW.UT.compile);
            try b.int(u8, 8);
            try b.int(u32, 0);
        } else {
            try b.int(u32, 0);
            try b.int(u8, 8);
        }
        return at;
    }

    fn finish(b: *Bytes, at: usize) void {
        std.mem.writeInt(u32, b.list.items[at..][0..4], @intCast(b.list.items.len - at - 4), .little);
    }
};

const Set = struct {
    info: Bytes = .{},
    abbrev: Bytes = .{},
    other: Bytes = .{},
    more: Bytes = .{},

    fn deinit(s: *Set) void {
        inline for (.{ &s.info, &s.abbrev, &s.other, &s.more }) |b| b.deinit();
    }
};

/// The names of the functions at an address, innermost first, joined by "<".
fn names(d: *zdbg.Dwarf, pc: u64, out: []u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(zdbg.dwarf.Location) = .empty;
    try d.locate(pc, arena.allocator(), &list);
    var w: std.Io.Writer = .fixed(out);
    for (list.items, 0..) |l, i| try w.print("{s}{s}", .{ if (i > 0) "<" else "", if (l.function) |f| f.name else "?" });
    return w.buffered();
}

test ".debug_ranges, DWARF 4 section 2.17.3: offsets, a new base, and dropped functions" {
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{ .{ AT.low_pc, FORM.addr }, .{ AT.ranges, FORM.sec_offset } });
    try s.abbrev.abbrev(2, TAG.subprogram, false, &.{ .{ AT.name, FORM.string }, .{ AT.ranges, FORM.sec_offset } });
    try s.abbrev.abbrev(3, TAG.subprogram, false, &.{ .{ AT.name, FORM.string }, .{ AT.low_pc, FORM.addr }, .{ AT.high_pc, FORM.addr } });
    try s.abbrev.int(u8, 0);
    const u = try s.info.unit(4);
    try s.info.uleb(1);
    try s.info.int(u64, 0x10000);
    try s.info.int(u32, 96);
    try s.info.uleb(2);
    try s.info.text("split");
    try s.info.int(u32, 0);
    // high_pc as an address instead of a size.
    try s.info.uleb(3);
    try s.info.text("plain");
    try s.info.int(u64, 0x40000);
    try s.info.int(u64, 0x40010);
    // The linker dropped this one and left its size at address 0x1000.
    try s.info.uleb(3);
    try s.info.text("dropped");
    try s.info.int(u64, 0x9000);
    try s.info.int(u64, 0x50000);
    try s.info.int(u8, 0);
    s.info.finish(u);
    for ([_]u64{ 0x10, 0x20, std.math.maxInt(u64), 0x30000, 0x5, 0x6, 0x10000, 0x10010, 0x8, 0x8, 0, 0, 0, 0x50000, 0, 0 }) |x| try s.other.int(u64, x);

    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items, .ranges = s.other.list.items }, 0x10000);
    defer d.deinit();
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("", try names(&d, 0x1000f, &b));
    try testing.expectEqualStrings("split", try names(&d, 0x10010, &b));
    try testing.expectEqualStrings("split", try names(&d, 0x1001f, &b));
    try testing.expectEqualStrings("", try names(&d, 0x10020, &b));
    try testing.expectEqualStrings("split", try names(&d, 0x30005, &b));
    try testing.expectEqualStrings("", try names(&d, 0x30006, &b));
    try testing.expectEqualStrings("plain", try names(&d, 0x40008, &b));
}

test "strx3 and addrx3, a function inside a function, and what an inlined call says" {
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{ .{ AT.str_offsets_base, FORM.sec_offset }, .{ AT.addr_base, FORM.sec_offset }, .{ AT.low_pc, FORM.addrx3 }, .{ AT.high_pc, FORM.data4 } });
    try s.abbrev.abbrev(2, TAG.subprogram, true, &.{ .{ AT.name, FORM.strx3 }, .{ AT.low_pc, FORM.addrx3 }, .{ AT.high_pc, FORM.data4 } });
    // DW_AT_GNU_discriminator
    try s.abbrev.abbrev(3, TAG.inlined_subroutine, false, &.{ .{ AT.abstract_origin, FORM.ref4 }, .{ AT.low_pc, FORM.addrx3 }, .{ AT.high_pc, FORM.data4 }, .{ AT.call_line, FORM.data1 }, .{ 0x2136, FORM.data1 } });
    try s.abbrev.abbrev(4, TAG.subprogram, false, &.{.{ AT.name, FORM.indirect }});
    // A block that does not say what it covers.
    try s.abbrev.abbrev(5, TAG.lexical_block, true, &.{});
    // Not numbered in order.
    try s.abbrev.abbrev(1000, TAG.subprogram, false, &.{.{ AT.abstract_origin, FORM.ref4 }});
    try s.abbrev.int(u8, 0);
    const u = try s.info.unit(5);
    try s.info.uleb(1);
    try s.info.int(u32, 8);
    try s.info.int(u32, 8);
    try s.info.int(u24, 0);
    try s.info.int(u32, 0x100);
    const inlined = s.info.list.items.len;
    try s.info.uleb(4);
    try s.info.uleb(FORM.string);
    try s.info.text("tiny");
    try s.info.uleb(2); // outer, 0x5000 to 0x5100
    try s.info.int(u24, 0);
    try s.info.int(u24, 0);
    try s.info.int(u32, 0x100);
    {
        try s.info.uleb(2); // nested, 0x5040 to 0x5060
        try s.info.int(u24, 1);
        try s.info.int(u24, 1);
        try s.info.int(u32, 0x20);
        try s.info.int(u8, 0);
        try s.info.uleb(5);
        try s.info.uleb(3); // 0x5040 to 0x5080, in outer
        try s.info.int(u32, @intCast(inlined));
        try s.info.int(u24, 1);
        try s.info.int(u32, 0x40);
        try s.info.int(u8, 77);
        try s.info.int(u8, 9);
        try s.info.int(u8, 0);
    }
    try s.info.int(u8, 0);
    const loop = s.info.list.items.len;
    try s.info.uleb(1000); // its origin is itself
    try s.info.int(u32, @intCast(loop));
    try s.info.int(u8, 0);
    s.info.finish(u);
    try s.other.int(u64, 0); // header of .debug_str_offsets and of .debug_addr
    try s.other.int(u32, 0);
    try s.other.int(u32, 6);
    try s.more.int(u64, 0);
    try s.more.int(u64, 0x5000);
    try s.more.int(u64, 0x5040);

    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items, .str_offsets = s.other.list.items, .addr = s.more.list.items, .str = "outer\x00nested\x00" }, 0);
    defer d.deinit();
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("outer", try names(&d, 0x5000, &b));
    try testing.expectEqualStrings("nested", try names(&d, 0x5040, &b));
    try testing.expectEqualStrings("tiny<outer", try names(&d, 0x5060, &b));
    try testing.expectEqualStrings("outer", try names(&d, 0x5080, &b));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(zdbg.dwarf.Location) = .empty;
    try d.locate(0x5060, arena.allocator(), &list);
    try testing.expectEqual(77, list.items[1].line);
    try testing.expectEqual(9, list.items[1].discriminator);
    try testing.expectEqualStrings("", (try d.nameOf(loop)).name);
}

test "a reference to another unit has the size of an address in DWARF 2" {
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{ .{ AT.low_pc, FORM.addr }, .{ AT.high_pc, FORM.addr } });
    try s.abbrev.abbrev(2, TAG.subprogram, false, &.{.{ AT.name, FORM.string }});
    try s.abbrev.abbrev(3, TAG.subprogram, false, &.{ .{ AT.specification, FORM.ref_addr }, .{ AT.low_pc, FORM.addr }, .{ AT.high_pc, FORM.addr } });
    try s.abbrev.int(u8, 0);
    var u = try s.info.unit(2);
    try s.info.uleb(1);
    try s.info.int(u64, 0x100);
    try s.info.int(u64, 0x200);
    const at = s.info.list.items.len;
    try s.info.uleb(2);
    try s.info.text("elsewhere");
    try s.info.int(u8, 0);
    s.info.finish(u);
    u = try s.info.unit(2);
    try s.info.uleb(1);
    try s.info.int(u64, 0x200);
    try s.info.int(u64, 0x300);
    try s.info.uleb(3);
    try s.info.int(u64, at);
    try s.info.int(u64, 0x200);
    try s.info.int(u64, 0x300);
    try s.info.int(u8, 0);
    s.info.finish(u);
    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items }, 0);
    defer d.deinit();
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("elsewhere", try names(&d, 0x2ff, &b));
}

test "tables that are read again and again are given up" {
    // Each of many functions refers to the same long list.
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{ .{ AT.low_pc, FORM.addr }, .{ AT.high_pc, FORM.data4 } });
    try s.abbrev.abbrev(2, TAG.subprogram, false, &.{ .{ AT.name, FORM.string }, .{ AT.ranges, FORM.sec_offset } });
    try s.abbrev.int(u8, 0);
    const u = try s.info.unit(4);
    try s.info.uleb(1);
    try s.info.int(u64, 0);
    try s.info.int(u32, 0x10000);
    const count = 3000;
    for (0..count) |_| {
        try s.info.uleb(2);
        try s.info.text("f");
        try s.info.int(u32, 0);
    }
    try s.info.int(u8, 0);
    s.info.finish(u);
    for (0..count) |i| {
        try s.other.int(u64, i + 1);
        try s.other.int(u64, i + 2);
    }
    try s.other.int(u128, 0);
    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items, .ranges = s.other.list.items }, 0);
    defer d.deinit();
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("", try names(&d, 5, &b));
    try testing.expect(d.work < s.other.list.items.len);
}

test "entries whose attributes take no bytes" {
    var s: Set = .{};
    defer s.deinit();
    for ([_]usize{ 200, 300 }) |n| {
        s.info.list.clearRetainingCapacity();
        s.abbrev.list.clearRetainingCapacity();
        try s.abbrev.uleb(1);
        try s.abbrev.uleb(TAG.compile_unit);
        try s.abbrev.int(u8, 0);
        try s.abbrev.uleb(AT.low_pc);
        try s.abbrev.uleb(FORM.addr);
        for (0..n) |_| {
            try s.abbrev.uleb(AT.external);
            try s.abbrev.uleb(FORM.flag_present);
        }
        try s.abbrev.int(u24, 0);
        const u = try s.info.unit(4);
        try s.info.uleb(1);
        try s.info.int(u64, 0x100);
        s.info.finish(u);
        var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items }, 0);
        defer d.deinit();
        const r = d.prepare(&d.units[0]);
        if (n == 200) try r else try testing.expectError(error.Malformed, r);
    }
}

test "compressed sections that lie about their size" {
    // CPython: zlib.compress(b"hello", 0)
    const stream = "\x78\x01\x01\x05\x00\xfa\xffhello\x06\x2c\x02\x15";
    const S = struct {
        fn unpack(comptime size: u8, max: usize) ![]const u8 {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const elf = "\x01\x00\x00\x00\x00\x00\x00\x00" ++ [_]u8{size} ++ "\x00\x00\x00\x00\x00\x00\x00" ++ "\x01\x00\x00\x00\x00\x00\x00\x00" ++ stream;
            const out = try zdbg.image.contents(arena.allocator(), &.{ .name = "", .addr = 0, .size = elf.len, .data = elf, .compression = .elf, .code = false }, max);
            try testing.expectEqualStrings("hello", out);
            return "";
        }
    };
    _ = try S.unpack(5, 5);
    try testing.expectError(error.TooLarge, S.unpack(5, 4));
    try testing.expectError(error.Malformed, S.unpack(6, 100));
    try testing.expectError(error.Malformed, S.unpack(4, 100));
}

test "line table headers that promise too much" {
    const Case = struct { opcode_base: u8 = 13, formats: u8 = 1, count: u64 = 1, want: ?zdbg.line.Error = null };
    for ([_]Case{
        .{},
        .{ .opcode_base = 0, .want = error.Malformed },
        .{ .formats = 0, .count = 1 << 40, .want = error.Malformed },
        .{ .formats = 0, .count = 0 },
        .{ .count = 1 << 40, .want = error.Truncated },
    }) |case| {
        var b: Bytes = .{};
        defer b.deinit();
        try b.int(u32, 0);
        try b.int(u16, 5);
        try b.int(u16, 8); // address size, no segments
        const length_at = b.list.items.len;
        try b.int(u32, 0);
        for ([_]u8{ 1, 1, 1, 0xfb, 14, case.opcode_base, 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 }) |x| try b.int(u8, x);
        for (0..2) |_| {
            try b.int(u8, case.formats);
            if (case.formats == 1) {
                try b.uleb(1); // DW_LNCT_path
                try b.uleb(FORM.string);
            }
            try b.uleb(case.count);
            if (case.count == 1) try b.text("a.c");
        }
        std.mem.writeInt(u32, b.list.items[length_at..][0..4], @intCast(b.list.items.len - length_at - 4), .little);
        for ([_]u8{ 0, 9, 2 }) |x| try b.int(u8, x);
        try b.int(u64, 0x7000);
        for ([_]u8{ 1, 2, 16, 0, 1, 1 }) |x| try b.int(u8, x);
        b.finish(0);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const r = zdbg.line.parse(arena.allocator(), testing.allocator, b.list.items, 0, 8, .{ .str = "", .line_str = "" }, 0);
        if (case.want) |e| {
            try testing.expectError(e, r);
            continue;
        }
        const t = try r;
        try testing.expectEqual(1, t.find(0x700f).?.line);
        try testing.expectEqual(null, t.find(0x7010));
        try testing.expectEqual(null, t.find(0x6fff));
        // Of a program whose code starts later, this was dropped.
        const later = try zdbg.line.parse(arena.allocator(), testing.allocator, b.list.items, 0, 8, .{ .str = "", .line_str = "" }, 0x8000);
        try testing.expectEqual(null, later.find(0x7008));
    }
}

const CFA = DW.CFA;

/// .debug_frame with one function from 0x1000 to 0x2000.
fn frameRow(b: *Bytes, first: []const u8, code: []const u8, pc: u64, arena: std.mem.Allocator) !?zdbg.cfi.Row {
    b.list.clearRetainingCapacity();
    var at = b.list.items.len;
    try b.int(u32, 0);
    try b.int(u32, 0xffffffff);
    for ([_]u8{ 4, 0, 8, 0, 1, 0x78, 16 }) |x| try b.int(u8, x); // version 4, factors 1 and -8, rip
    try b.list.appendSlice(testing.allocator, first);
    b.finish(at);
    at = b.list.items.len;
    try b.int(u32, 0);
    try b.int(u32, 0);
    try b.int(u64, 0x1000);
    try b.int(u64, 0x1000);
    try b.list.appendSlice(testing.allocator, code);
    b.finish(at);
    const t: zdbg.cfi.Table = try .init(arena, testing.allocator, b.list.items, 0, false);
    return t.rowAt(pc);
}

test "call frame instructions that compilers seldom write" {
    var b: Bytes = .{};
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = [_]u8{ CFA.def_cfa, 7, 8, CFA.offset | 16, 1, CFA.offset | 3, 5 };
    // rbx moves, and goes back to where the CIE had it.
    const move = [_]u8{ CFA.offset | 3, 9, CFA.advance_loc | 4, CFA.restore | 3 };
    try testing.expectEqual(-72, (try frameRow(&b, &start, &move, 0x1003, arena)).?.rules[3].n);
    try testing.expectEqual(-40, (try frameRow(&b, &start, &move, 0x1004, arena)).?.rules[3].n);
    try testing.expectEqual(null, try frameRow(&b, &start, &move, 0x2000, arena));
    try testing.expectEqual(null, try frameRow(&b, &start, &move, 0xfff, arena));
    const more = [_]u8{ CFA.register, 6, 12, CFA.val_offset, 7, 2, CFA.offset_extended_sf, 13, 0x7e, CFA.same_value, 14, CFA.undefined, 15, CFA.def_cfa_sf, 6, 0x7c, CFA.offset | 40, 1 };
    const row = (try frameRow(&b, &start, &more, 0x1000, arena)).?;
    var text: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    try row.describe(&w, zdbg.machine.registerNames(.x86_64));
    try testing.expectEqualStrings("cfa=rbp32 rbx=[-40] rbp=register rsp=-16 r13=[16] r14=same r15=undefined rip=[-8]", w.buffered());
    const deep = [_]u8{ CFA.remember_state, CFA.remember_state, CFA.remember_state, CFA.remember_state, CFA.remember_state, CFA.remember_state, CFA.remember_state, CFA.remember_state };
    _ = (try frameRow(&b, &start, &deep, 0x1000, arena)).?;
    try testing.expectError(error.Unsupported, frameRow(&b, &start, &(deep ++ .{CFA.remember_state}), 0x1000, arena));
    try testing.expectError(error.Malformed, frameRow(&b, &start, &.{CFA.restore_state}, 0x1000, arena));

    // The column of the return address has to be one that there is.
    _ = try frameRow(&b, &start, &.{}, 0x1000, arena);
    for ([_]u8{ 34, 35 }) |column| {
        try testing.expectEqual(if (column == 34) @as(u8, 16) else 34, b.list.items[14]);
        b.list.items[14] = column;
        const t: zdbg.cfi.Table = try .init(arena, testing.allocator, b.list.items, 0, false);
        const found = try t.rowAt(0x1000);
        if (column == 34) try testing.expectEqual(34, found.?.return_column) else try testing.expectEqual(null, found);
    }
}

test "a compact unwind table: both kinds of page, and the entry that ends it" {
    var b: Bytes = .{};
    defer b.deinit();
    for ([_]u32{ 1, 28, 1, 32, 0, 32, 3 }) |x| try b.int(u32, x);
    try b.int(u32, 0x04000001); // the shared encoding
    for ([_]u32{ 0x100, 68, 0, 0x300, 92, 0, 0x500, 68, 0 }) |x| try b.int(u32, x);
    // Regular: entries at 8, two of them.
    for ([_]u32{ 2, 8 | 2 << 16, 0x100, 0x02001000, 0x200, 0x02002000 }) |x| try b.int(u32, x);
    // Compressed: entries at 12, three; encodings at 24, one.
    for ([_]u32{ 3, 12 | 3 << 16, 24 | 1 << 16, 0, 0x01000080, 0x02000100, 0x02003000 }) |x| try b.int(u32, x);
    const T = zdbg.compact;
    const d = b.list.items;
    try testing.expectEqual(null, try T.find(d, 0xff));
    try testing.expectEqual(T.Entry{ .encoding = 0x02001000, .start = 0x100 }, (try T.find(d, 0x1ff)).?);
    try testing.expectEqual(T.Entry{ .encoding = 0x02002000, .start = 0x200 }, (try T.find(d, 0x2ff)).?);
    try testing.expectEqual(T.Entry{ .encoding = 0x04000001, .start = 0x300 }, (try T.find(d, 0x37f)).?);
    try testing.expectEqual(T.Entry{ .encoding = 0x02003000, .start = 0x380 }, (try T.find(d, 0x3ff)).?);
    try testing.expectError(error.Malformed, T.find(d, 0x400));
    try testing.expectEqual(null, try T.find(d, 0x500));
}

/// Memory at address 0x1000.
const Memory = struct {
    b: []const u8,

    fn memory(m: *const Memory) zdbg.machine.Memory {
        return .{ .ctx = @constCast(m), .readFn = struct {
            fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
                const x: *const Memory = @ptrCast(@alignCast(ctx));
                if (addr < 0x1000 or addr - 0x1000 > x.b.len or out.len > x.b.len - (addr - 0x1000)) return false;
                @memcpy(out, x.b[@intCast(addr - 0x1000)..][0..out.len]);
                return true;
            }
        }.read };
    }
};

test "a function without unwind information that has pushed nothing" {
    // What stands before the address on top of the stack, and whether it is a call. The
    // encodings are llvm-mc's.
    for ([_]struct { []const u8, bool }{
        .{ "\xe8\x00\x01\x00\x00", true },
        .{ "\xff\xd0", true }, // *%rax
        .{ "\x41\xff\xd3", true }, // *%r11
        .{ "\xff\x10", true }, // *(%rax)
        .{ "\xff\x14\x24", true }, // *(%rsp)
        .{ "\xff\x53\x08", true }, // *8(%rbx)
        .{ "\xff\x54\x24\x08", true }, // *8(%rsp)
        .{ "\xff\x15\x00\x01\x00\x00", true }, // *256(%rip)
        .{ "\xff\x93\x00\x01\x00\x00", true }, // *256(%rbx)
        .{ "\xff\x94\x24\x00\x01\x00\x00", true }, // *256(%rsp)
        .{ "\xff\x14\xc5\x00\x01\x00\x00", true }, // *256(,%rax,8)
        .{ "\xff\xe0", false }, // jmpq *%rax
        .{ "\xff\xd0\x90", false },
        .{ "\xff\x14", false },
        .{ "\x90", false },
    }) |x| {
        // The stack is at 0x1100; the frame pointer 0x1200 leads to 0x1002.
        var b: [0x300]u8 = @splat(0);
        @memset(b[0..0x40], 0x90);
        @memcpy(b[0x10 - x[0].len ..][0..x[0].len], x[0]);
        std.mem.writeInt(u64, b[0x100..][0..8], 0x1010, .little);
        std.mem.writeInt(u64, b[0x208..][0..8], 0x1002, .little);
        const m: Memory = .{ .b = &b };
        const segments = [_]zdbg.image.Segment{.{ .addr = 0x1000, .mem_size = 0x40, .offset = 0, .data = "", .read = true, .write = false, .exec = true }};
        const im: zdbg.image.Image = .{ .format = .elf, .arch = .x86_64, .kind = .executable, .file = "", .segments = &segments };
        const modules = [_]zdbg.unwind.Module{.{ .image = &im, .slide = 0 }};
        var r: zdbg.machine.Registers = .{ .arch = .x86_64 };
        r.set(16, 0x1020);
        r.set(7, 0x1100);
        r.set(6, 0x1200);
        var w: zdbg.unwind.Walker = .init(&modules, m.memory(), r);
        const f = w.next() orelse return error.NoCaller;
        errdefer std.debug.print("{x}\n", .{x[0]});
        try testing.expectEqual(if (x[1]) @as(?u64, 0x1010) else 0x1002, f.registers.pc());
        try testing.expectEqual(if (x[1]) @as(?u64, 0x1108) else 0x1210, f.registers.sp());
    }
}

test ".debug_loc, DWARF 4 section 2.6.2, and how arrays are written" {
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{.{ AT.low_pc, FORM.addr }});
    try s.abbrev.abbrev(2, TAG.subprogram, true, &.{ .{ AT.low_pc, FORM.addr }, .{ AT.high_pc, FORM.data4 } });
    try s.abbrev.abbrev(3, TAG.variable, false, &.{ .{ AT.name, FORM.string }, .{ AT.type, FORM.ref4 }, .{ AT.location, FORM.sec_offset } });
    try s.abbrev.abbrev(4, TAG.variable, false, &.{ .{ AT.name, FORM.string }, .{ AT.type, FORM.ref4 }, .{ AT.location, FORM.exprloc } });
    try s.abbrev.abbrev(5, TAG.base_type, false, &.{ .{ AT.encoding, FORM.data1 }, .{ AT.byte_size, FORM.data1 } });
    try s.abbrev.abbrev(6, TAG.array_type, true, &.{.{ AT.type, FORM.ref4 }});
    try s.abbrev.abbrev(7, TAG.subrange_type, false, &.{.{ AT.count, FORM.data4 }});
    try s.abbrev.int(u8, 0);
    const u = try s.info.unit(4);
    const at = struct {
        fn at(x: *Set) u32 {
            return @intCast(x.info.list.items.len);
        }
    }.at;
    try s.info.uleb(1);
    try s.info.int(u64, 0x10000);
    const byte = at(&s);
    try s.info.uleb(5);
    try s.info.int(u8, 7); // DW_ATE_unsigned
    try s.info.int(u8, 1);
    const char = at(&s);
    try s.info.uleb(5);
    try s.info.int(u8, 6); // DW_ATE_signed_char
    try s.info.int(u8, 1);
    var arrays: [4]u32 = undefined;
    for (&arrays, [_][]const u32{ &.{ byte, 1 << 20 }, &.{ byte, 10 }, &.{ byte, 9 }, &.{ char, 2, 3 } }) |*a, x| {
        a.* = at(&s);
        try s.info.uleb(6);
        try s.info.int(u32, x[0]);
        for (x[1..]) |n| {
            try s.info.uleb(7);
            try s.info.int(u32, n);
        }
        try s.info.int(u8, 0);
    }
    try s.info.uleb(2);
    try s.info.int(u64, 0x10000);
    try s.info.int(u32, 0x100);
    try s.info.uleb(3);
    try s.info.text("moves");
    try s.info.int(u32, byte);
    try s.info.int(u32, 0);
    const addr = DW.OP.addr;
    for ([_][]const u8{ "huge", "ten", "nine", "words" }, arrays, [_][]const u8{
        &.{ DW.OP.lit0, DW.OP.stack_value },
        &.{ addr, 0, 0x10, 0, 0, 0, 0, 0, 0 },
        &.{ addr, 0, 0x10, 0, 0, 0, 0, 0, 0 },
        &.{ addr, 10, 0x10, 0, 0, 0, 0, 0, 0 },
    }) |name, t, code| {
        try s.info.uleb(4);
        try s.info.text(name);
        try s.info.int(u32, t);
        try s.info.uleb(code.len);
        try s.info.list.appendSlice(testing.allocator, code);
    }
    try s.info.int(u8, 0);
    try s.info.int(u8, 0);
    s.info.finish(u);
    // From the beginning of the unit, whose offset is 0, then from a new base. The end is
    // the first address that does not belong to it.
    for ([_]struct { u64, u64, ?u8 }{ .{ 0, 0x10, 5 }, .{ 0x10, 0x20, 6 }, .{ std.math.maxInt(u64), 0x10080, null }, .{ 0, 0x10, 7 }, .{ 0, 0, null } }) |x| {
        try s.other.int(u64, x[0]);
        try s.other.int(u64, x[1]);
        if (x[2]) |n| {
            try s.other.int(u16, 2);
            try s.other.int(u8, DW.OP.lit0 + n);
            try s.other.int(u8, DW.OP.stack_value);
        }
    }

    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = s.info.list.items, .abbrev = s.abbrev.list.items, .loc = s.other.list.items }, 0x10000);
    defer d.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m: Memory = .{ .b = "\x03\x03\x03\x03\x03\x03\x03\x03\x03\x03ab\x00cd\x00" };
    const r: zdbg.machine.Registers = .{ .arch = .x86_64 };
    const variables = zdbg.variables;
    for ([_]struct { u64, []const u8, []const u8 }{
        .{ 0x10000, "moves", "5" },
        .{ 0x1000f, "moves", "5" },
        .{ 0x10010, "moves", "6" },
        .{ 0x10020, "moves", "<optimized out>" },
        .{ 0x10080, "moves", "7" },
        .{ 0x10090, "moves", "<optimized out>" },
        .{ 0x10000, "huge", "<too large>" },
        .{ 0x10000, "ten", "{3 <repeats 10 times>}" },
        .{ 0x10000, "nine", "{3, 3, 3, 3, 3, 3, 3, 3, 3}" },
        .{ 0x10000, "words", "{\"ab\", \"cd\"}" },
    }) |x| {
        errdefer std.debug.print("{s} at 0x{x}\n", .{ x[1], x[0] });
        const f: variables.Frame = .{ .d = &d, .slide = 0, .pc = x[0], .registers = &r, .memory = m.memory() };
        var list: std.ArrayList(variables.Variable) = .empty;
        try variables.list(&f, 0, arena, &list);
        const v = for (list.items) |v| {
            if (std.mem.eql(u8, v.name, x[1])) break v;
        } else return error.NotThere;
        var out: std.Io.Writer.Allocating = .init(arena);
        var p: variables.Printer = .{ .f = &f, .w = &out.writer, .arena = arena };
        if (v.value) |y| try p.value(y) else |e| try out.writer.writeAll(variables.explain(e));
        try testing.expectEqualStrings(x[2], out.written());
    }
}

test "types that contain themselves" {
    var s: Set = .{};
    defer s.deinit();
    try s.abbrev.abbrev(1, TAG.compile_unit, true, &.{.{ AT.low_pc, FORM.addr }});
    try s.abbrev.abbrev(2, TAG.subroutine_type, true, &.{.{ AT.type, FORM.ref4 }});
    try s.abbrev.abbrev(3, TAG.formal_parameter, false, &.{.{ AT.type, FORM.ref4 }});
    try s.abbrev.abbrev(4, TAG.structure_type, true, &.{.{ AT.byte_size, FORM.data1 }});
    try s.abbrev.abbrev(5, TAG.member, false, &.{ .{ AT.type, FORM.ref4 }, .{ AT.data_member_location, FORM.data1 } });
    try s.abbrev.abbrev(6, TAG.array_type, true, &.{.{ AT.type, FORM.ref4 }});
    try s.abbrev.abbrev(7, TAG.subrange_type, false, &.{.{ AT.count, FORM.data4 }});
    try s.abbrev.abbrev(8, TAG.base_type, false, &.{ .{ AT.encoding, FORM.data1 }, .{ AT.byte_size, FORM.data1 } });
    try s.abbrev.abbrev(9, TAG.subrange_type, false, &.{.{ AT.count, FORM.ref4 }});
    try s.abbrev.abbrev(10, TAG.variable, false, &.{ .{ AT.type, FORM.ref4 }, .{ AT.location, FORM.exprloc } });
    try s.abbrev.abbrev(11, TAG.base_type, false, &.{ .{ AT.encoding, FORM.data1 }, .{ AT.byte_size, FORM.data8 } });
    try s.abbrev.int(u8, 0);
    const u = try s.info.unit(4);
    const list = &s.info.list;
    try s.info.uleb(1);
    try s.info.int(u64, 0x10000);

    const function: u32 = @intCast(list.items.len);
    try s.info.uleb(2);
    try s.info.int(u32, function);
    for (0..20) |_| {
        try s.info.uleb(3);
        try s.info.int(u32, function);
    }
    try s.info.int(u8, 0);

    const structure: u32 = @intCast(list.items.len);
    try s.info.uleb(4);
    try s.info.int(u8, 8);
    for (0..40) |_| {
        try s.info.uleb(5);
        try s.info.int(u32, structure);
        try s.info.int(u8, 0);
    }
    try s.info.int(u8, 0);

    const byte: u32 = @intCast(list.items.len);
    try s.info.uleb(8);
    try s.info.int(u8, 7);
    try s.info.int(u8, 1);
    // A whole number larger than memory.
    const giant: u32 = @intCast(list.items.len);
    try s.info.uleb(11);
    try s.info.int(u8, 5);
    try s.info.int(u64, 1 << 62);
    // Four thousand million rows without elements.
    const rows: u32 = @intCast(list.items.len);
    try s.info.uleb(6);
    try s.info.int(u32, byte);
    for ([_]u32{ 0xffffffff, 0 }) |n| {
        try s.info.uleb(7);
        try s.info.int(u32, n);
    }
    try s.info.int(u8, 0);
    // Its length is a variable, which is this array.
    const array: u32 = @intCast(list.items.len);
    try s.info.uleb(6);
    try s.info.int(u32, byte);
    try s.info.uleb(9);
    const length = list.items.len;
    try s.info.int(u32, 0);
    try s.info.int(u8, 0);
    std.mem.writeInt(u32, list.items[length..][0..4], @intCast(list.items.len), .little);
    try s.info.uleb(10);
    try s.info.int(u32, array);
    try s.info.uleb(2);
    try s.info.int(u8, DW.OP.lit0);
    try s.info.int(u8, DW.OP.stack_value);
    try s.info.int(u8, 0);
    s.info.finish(u);

    var d: zdbg.Dwarf = try .init(testing.allocator, .{ .info = list.items, .abbrev = s.abbrev.list.items }, 0x10000);
    defer d.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const variables = zdbg.variables;
    const m: Memory = .{ .b = &@as([64]u8, @splat(3)) };
    const r: zdbg.machine.Registers = .{ .arch = .x86_64 };
    const f: variables.Frame = .{ .d = &d, .slide = 0, .pc = 0x10000, .registers = &r, .memory = m.memory() };

    var out: std.Io.Writer.Allocating = .init(arena);
    try variables.typeName(&d, function, &out.writer);
    try testing.expect(out.written().len < 4096);

    const v: variables.Value = .{ .type = structure, .place = .{ .memory = 0x1000 } };
    try testing.expectError(error.TooMuchWork, variables.field(&f, v, "absent"));
    try testing.expectEqual(0x0303030303030303, try variables.integer(&f, .{ .type = giant, .place = .{ .memory = 0x1000 } }));

    for ([_]u32{ rows, array }) |t| {
        out.clearRetainingCapacity();
        var p: variables.Printer = .{ .f = &f, .w = &out.writer, .arena = arena };
        try p.value(.{ .type = t, .place = .{ .memory = 0x1000 } });
        try testing.expect(out.written().len < 1 << 16);
    }
}
