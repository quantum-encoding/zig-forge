//! Pages put together by hand, for what no writer at hand writes.

const std = @import("std");
const format = @import("format.zig");
const Column = @import("Column.zig");
const Source = @import("Source.zig");

const gpa = std.testing.allocator;

const Page = struct {
    n: i7,
    encoding: format.Encoding = .plain,
    levels: format.Encoding = .rle,
    body: []const u8,
    kind: enum { v1, v2, dictionary } = .v1,
    nulls: i7 = 0,
    rows: ?i7 = null,
    def: i7 = 0,
    rep: i7 = 0,
    compressed: ?bool = null,
    plain: ?i32 = null,
};

fn zigzag(v: i7) u8 {
    return (@as(u8, @as(u7, @bitCast(v))) << 1) ^ if (v < 0) @as(u8, 0xff) else 0;
}

/// All numbers but the size in memory are below 64, and take one byte.
fn append(b: *std.ArrayList(u8), p: Page) !void {
    const size: i7 = @intCast(p.body.len);
    const kind: i7 = switch (p.kind) {
        .v1 => 0,
        .dictionary => 2,
        .v2 => 3,
    };
    const encoding: i7 = @intCast(@intFromEnum(p.encoding));
    const levels: i7 = @intCast(@intFromEnum(p.levels));
    try b.appendSlice(gpa, &.{ 0x15, zigzag(kind), 0x15 });
    const plain = p.plain orelse size;
    var rest: u32 = @bitCast((plain << 1) ^ (plain >> 31));
    while (rest >= 0x80) : (rest >>= 7) try b.append(gpa, @as(u8, @truncate(rest)) | 0x80);
    try b.appendSlice(gpa, &.{ @intCast(rest), 0x15, zigzag(size) });
    switch (p.kind) {
        .v1 => try b.appendSlice(gpa, &.{ 0x2c, 0x15, zigzag(p.n), 0x15, zigzag(encoding), 0x15, zigzag(levels), 0x15, zigzag(levels) }),
        .dictionary => try b.appendSlice(gpa, &.{ 0x4c, 0x15, zigzag(p.n), 0x15, zigzag(encoding) }),
        .v2 => {
            try b.appendSlice(gpa, &.{ 0x5c, 0x15, zigzag(p.n), 0x15, zigzag(p.nulls), 0x15, zigzag(p.rows orelse p.n), 0x15, zigzag(encoding), 0x15, zigzag(p.def), 0x15, zigzag(p.rep) });
            if (p.compressed) |c| try b.append(gpa, if (c) 0x11 else 0x12);
        },
    }
    try b.appendSlice(gpa, &.{ 0, 0 });
    try b.appendSlice(gpa, p.body);
}

const Shape = struct { type: format.Type, length: u31 = 0, def: u8 = 0, rep: u8 = 0, values: u64, rows: ?u64 = null, codec: format.Codec = .uncompressed, options: Column.Options = .{ .batch = 16 }, allocator: std.mem.Allocator = gpa, jump: ?Jump = null };

/// From one page to another, and how far beside the first one that is.
const Jump = struct { from: usize, to: usize, beside: i8 = 0 };

/// All that a column of these pages gives, as text: levels, and values behind a colon.
fn read(shape: Shape, pages: []const Page) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    var starts: [8]u64 = undefined;
    for (pages, 0..) |p, i| {
        starts[i] = b.items.len;
        try append(&b, p);
    }
    const source: Source = .memory(b.items);
    var c: Column = try .init(shape.allocator, &source, .{
        .type = shape.type,
        .length = shape.length,
        .def = shape.def,
        .rep = shape.rep,
        .codec = shape.codec,
        .offset = 0,
        .end = b.items.len,
        .values = shape.values,
        .rows = shape.rows orelse shape.values,
        .jump = if (shape.jump) |j| .{ .from = @intCast(@as(i64, @intCast(starts[j.from])) + j.beside), .to = starts[j.to] } else null,
    }, shape.options);
    defer c.deinit();
    const text = struct {
        var buffer: [400]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&text.buffer);
    while (try c.next()) |batch| {
        if (batch.rep) |l| try w.print("r{any}", .{l});
        if (batch.def) |l| try w.print("d{any}", .{l});
        switch (batch.values) {
            .byte_array, .fixed_len_byte_array => |v| for (v) |s| try w.print(":{s}", .{s}),
            inline else => |v| for (v) |x| try w.print(":{any}", .{x}),
        }
        try w.writeByte(' ');
    }
    return w.buffered();
}

fn expect(want: []const u8, shape: Shape, pages: []const Page) !void {
    try std.testing.expectEqualStrings(want, try read(shape, pages));
}

fn refuse(e: anyerror, shape: Shape, pages: []const Page) !void {
    try std.testing.expectError(e, read(shape, pages));
}

test "levels in the deprecated bit-packed order" {
    // The levels 0 to 7 with three bits, as Encodings.md packs them, before one value.
    const levels = [_]u8{ 0b00000101, 0b00111001, 0b01110111 };
    try expect("d{ 0, 1, 2, 3, 4, 5, 6, 7 }:x ", .{ .type = .byte_array, .def = 7, .values = 8 }, &.{
        .{ .n = 8, .levels = .bit_packed, .body = &(levels ++ .{ 1, 0, 0, 0, 'x' }) },
    });
    try refuse(error.InvalidPage, .{ .type = .byte_array, .def = 7, .values = 8 }, &.{.{ .n = 8, .levels = .bit_packed, .body = levels[0..2] }});
    try refuse(error.UnsupportedEncoding, .{ .type = .byte_array, .def = 7, .values = 8 }, &.{.{ .n = 8, .levels = .plain, .body = &levels }});
}

test "pages of both versions, and a dictionary" {
    // RLE: four times 1, three bits of a group.
    const levels = [_]u8{ 2, 0, 0, 0, 3, 0b0000_1101 };
    try expect("d{ 1, 0, 1, 1 }:5:6:7 ", .{ .type = .int32, .def = 1, .values = 4 }, &.{
        .{ .n = 4, .body = &(levels ++ .{ 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0 }) },
    });
    try expect("d{ 1, 0, 1, 1 }:5:6:7 ", .{ .type = .int32, .def = 1, .values = 4 }, &.{
        .{ .kind = .v2, .n = 4, .nulls = 1, .def = 2, .body = &(levels[4..].* ++ .{ 5, 0, 0, 0, 6, 0, 0, 0, 7, 0, 0, 0 }) },
    });
    const dictionary: Page = .{ .kind = .dictionary, .n = 2, .body = &.{ 1, 0, 0, 0, 'a', 2, 0, 0, 0, 'b', 'c' } };
    try expect(":bc:a:a ", .{ .type = .byte_array, .values = 3 }, &.{ dictionary, .{ .n = 3, .encoding = .rle_dictionary, .body = &.{ 1, 3, 0b001 } } });
    // Compressed for the column, but not this page. And nothing, which is no Snappy data.
    try expect(":5 ", .{ .type = .int32, .values = 1, .codec = .snappy }, &.{.{ .kind = .v2, .n = 1, .compressed = false, .body = &.{ 5, 0, 0, 0 } }});
    try expect("d{ 0 } ", .{ .type = .int32, .def = 1, .values = 1, .codec = .snappy }, &.{.{ .kind = .v2, .n = 1, .nulls = 1, .def = 2, .body = &.{ 2, 0 } }});
    // Rows [1, 2], [] and [3], in two pages.
    try expect("r{ 0, 1 }d{ 1, 1 }:true:false r{ 0, 0 }d{ 0, 1 }:true ", .{ .type = .boolean, .def = 1, .rep = 1, .values = 4, .rows = 3 }, &.{
        .{ .kind = .v2, .n = 2, .rows = 1, .rep = 2, .def = 2, .body = &.{ 3, 0b10, 4, 1, 0b01 } },
        .{ .kind = .v2, .n = 2, .rows = 2, .nulls = 1, .rep = 2, .def = 2, .body = &.{ 4, 0, 3, 0b10, 0b1 } },
    });
}

test "pages that do not have what they say" {
    const int: Shape = .{ .type = .int32, .values = 2 };
    const two = [_]u8{ 1, 0, 0, 0, 2, 0, 0, 0 };
    try expect(":1:2 ", int, &.{.{ .n = 2, .body = &two }});
    try refuse(error.InvalidPage, int, &.{.{ .n = 2, .body = two[0..7] }});
    try refuse(error.InvalidPage, .{ .type = .boolean, .values = 9 }, &.{.{ .n = 9, .body = &.{1} }});
    try refuse(error.InvalidPage, int, &.{.{ .n = 2, .encoding = .byte_stream_split, .body = two[0..4] }});
    try refuse(error.InvalidPage, int, &.{.{ .n = 2, .encoding = .byte_stream_split, .body = two[0..7] }});
    const fixed: Shape = .{ .type = .fixed_len_byte_array, .length = 3, .values = 2 };
    try expect(":ace:bdf ", fixed, &.{.{ .n = 2, .encoding = .byte_stream_split, .body = "abcdef" }});
    try refuse(error.InvalidPage, fixed, &.{.{ .n = 2, .encoding = .byte_stream_split, .body = "abc" }});
    try refuse(error.InvalidPage, fixed, &.{.{ .n = 2, .body = "abcde" }});
    // Strings of another length than the type has: one prefix and one suffix, of 3 and of 2.
    const one: Shape = .{ .type = .fixed_len_byte_array, .length = 3, .values = 1 };
    try expect(":abc ", one, &.{.{ .n = 1, .encoding = .delta_byte_array, .body = .{ 0x80, 1, 4, 1, 0 } ++ .{ 0x80, 1, 4, 1, 6 } ++ "abc" }});
    try refuse(error.InvalidEncoding, one, &.{.{ .n = 1, .encoding = .delta_byte_array, .body = .{ 0x80, 1, 4, 1, 0 } ++ .{ 0x80, 1, 4, 1, 4 } ++ "ab" }});
    // Lengths of strings, and of levels.
    const strings: Shape = .{ .type = .byte_array, .values = 1 };
    try refuse(error.InvalidPage, strings, &.{.{ .n = 1, .body = &.{ 1, 0, 0 } }});
    try refuse(error.InvalidPage, strings, &.{.{ .n = 1, .body = &.{ 2, 0, 0, 0, 'a' } }});
    const nullable: Shape = .{ .type = .int32, .def = 1, .values = 1 };
    try refuse(error.InvalidPage, nullable, &.{.{ .n = 1, .body = &.{ 2, 0, 0 } }});
    try refuse(error.InvalidPage, nullable, &.{.{ .n = 1, .body = &.{ 3, 0, 0, 0, 2, 0 } }});
    for ([_]Page{
        .{ .kind = .v2, .n = 1, .nulls = -1, .def = 2, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .rows = -1, .def = 2, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .def = -1, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .rep = -1, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .def = 3, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .rep = 3, .body = &.{ 2, 0 } },
        .{ .kind = .v2, .n = 1, .def = 2, .plain = 1, .body = &.{ 2, 0 } },
        .{ .n = -1, .body = &.{} },
        .{ .n = 1, .plain = -1, .body = &.{} },
        .{ .n = 1, .plain = 7, .body = &.{ 2, 0, 0, 0, 2, 0 } },
    }) |p| try refuse(error.InvalidPage, nullable, &.{p});
}

test "columns that do not have what they say" {
    const one = [_]u8{ 1, 0, 0, 0 };
    const page: Page = .{ .n = 1, .body = &one };
    try refuse(error.CountMismatch, .{ .type = .int32, .values = 1 }, &.{.{ .n = 2, .body = &(one ++ one) }});
    try refuse(error.CountMismatch, .{ .type = .int32, .values = 1, .rows = 2 }, &.{page});
    try refuse(error.InvalidPage, .{ .type = .int32, .values = 2 }, &.{page});
    // Levels above the most there are, and a row that begins in the middle.
    try refuse(error.InvalidLevels, .{ .type = .int32, .def = 2, .values = 1 }, &.{.{ .kind = .v2, .n = 1, .def = 2, .body = &.{ 2, 3 } }});
    try refuse(error.InvalidLevels, .{ .type = .int32, .def = 1, .rep = 1, .values = 1 }, &.{.{ .kind = .v2, .n = 1, .rep = 2, .def = 2, .body = &.{ 2, 1, 2, 0 } }});
    // Dictionaries: a second one, one that comes late, none, one with too few values or
    // another encoding, and an index behind its end.
    const d: Page = .{ .kind = .dictionary, .n = 1, .body = &one };
    const use: Page = .{ .n = 1, .encoding = .rle_dictionary, .body = &.{ 1, 2, 0 } };
    const int: Shape = .{ .type = .int32, .values = 1 };
    try expect(":1 ", int, &.{ d, use });
    try refuse(error.InvalidPage, int, &.{ d, d, use });
    try refuse(error.InvalidPage, .{ .type = .int32, .values = 2 }, &.{ page, d, use });
    try refuse(error.InvalidPage, int, &.{use});
    try refuse(error.InvalidPage, int, &.{ .{ .kind = .dictionary, .n = 2, .body = &one }, use });
    try refuse(error.InvalidPage, int, &.{ .{ .kind = .dictionary, .n = -1, .body = &one }, use });
    try refuse(error.UnsupportedEncoding, int, &.{ .{ .kind = .dictionary, .n = 1, .encoding = .rle, .body = &one }, use });
    try refuse(error.InvalidEncoding, int, &.{ d, .{ .n = 1, .encoding = .rle_dictionary, .body = &.{ 1, 2, 1 } } });
    try refuse(error.InvalidEncoding, int, &.{ .{ .kind = .dictionary, .n = 0, .body = &.{} }, use });
    // Limits of the caller.
    var small = int;
    small.options.page_max = 3;
    try refuse(error.PageTooLarge, small, &.{page});
    small = int;
    small.options.header_max = 8;
    try refuse(error.InvalidPage, small, &.{page});
}

test "pages that are left out" {
    const d: Page = .{ .kind = .dictionary, .n = 1, .body = &.{ 7, 0, 0, 0 } };
    const use: Page = .{ .n = 1, .encoding = .rle_dictionary, .body = &.{ 1, 2, 0 } };
    const pages = [_]Page{ d, .{ .n = 1, .body = &.{ 1, 0, 0, 0 } }, .{ .n = 1, .body = &.{ 2, 0, 0, 0 } }, use };
    // The dictionary is read, whichever page is the first one wanted.
    try expect(":1 :2 :7 ", .{ .type = .int32, .values = 3, .jump = .{ .from = 1, .to = 1 } }, &pages);
    try expect(":2 :7 ", .{ .type = .int32, .values = 3, .rows = 2, .jump = .{ .from = 1, .to = 2 } }, &pages);
    try expect(":7 ", .{ .type = .int32, .values = 3, .rows = 1, .jump = .{ .from = 1, .to = 3 } }, &pages);
    try refuse(error.CountMismatch, .{ .type = .int32, .values = 3, .rows = 2, .jump = .{ .from = 1, .to = 3 } }, &pages);
    // Where the first page is said to be, there is none.
    for ([_]i8{ -1, 1 }) |beside| {
        try refuse(error.InvalidPage, .{ .type = .int32, .values = 3, .rows = 1, .jump = .{ .from = 1, .to = 3, .beside = beside } }, &pages);
    }
}

test "sizes that compressed data cannot have take no memory" {
    var memory: [4096]u8 = undefined;
    for ([_]format.Codec{ .snappy, .gzip, .lz4, .lz4_raw, .zstd }) |codec| {
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        // Only Zstandard can make so much of three bytes.
        const e = if (codec == .zstd) error.OutOfMemory else error.InvalidCompressedData;
        try refuse(e, .{ .type = .int32, .values = 1, .codec = codec, .allocator = fixed.allocator() }, &.{.{ .n = 1, .plain = 100 << 20, .body = "abc" }});
    }
}

test "encodings that are not for the type" {
    const E = format.Encoding;
    const all = [_]struct { format.Type, []const E }{
        .{ .boolean, &.{ .delta_binary_packed, .delta_length_byte_array, .delta_byte_array, .byte_stream_split, .alp, .bit_packed } },
        .{ .int32, &.{ .rle, .delta_length_byte_array, .delta_byte_array, .alp } },
        .{ .int96, &.{ .rle, .delta_binary_packed, .byte_stream_split, .alp } },
        .{ .float, &.{ .rle, .delta_binary_packed } },
        .{ .byte_array, &.{ .rle, .delta_binary_packed, .byte_stream_split, .alp } },
        .{ .fixed_len_byte_array, &.{ .rle, .delta_length_byte_array, .alp, @enumFromInt(11) } },
    };
    for (all) |x| for (x[1]) |e| try refuse(error.UnsupportedEncoding, .{ .type = x[0], .length = 1, .values = 1 }, &.{.{ .n = 1, .encoding = e, .body = &@as([12]u8, @splat(0)) }});
}
