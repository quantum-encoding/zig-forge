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
