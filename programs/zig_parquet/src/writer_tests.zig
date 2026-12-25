//! The writer: every file written anew, read by the reader. What other readers say about the
//! files is asked by tools/rewritten.py.

const std = @import("std");
const parquet = @import("parquet");
const exercise = @import("exercise");
const vectors = @import("vectors");

const gpa = std.testing.allocator;

fn expectSame(options: parquet.Writer.Options, batch: u32) !void {
    for (vectors.files) |v| if (v.failure == null) {
        errdefer std.debug.print("{s}\n", .{v.name});
        const new = try exercise.rewrite(gpa, v.bytes, options, .{ .batch = batch });
        defer gpa.free(new);
        try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(try exercise.rows(gpa, new, .{}), .lower));
        _ = try exercise.claims(gpa, new);
        if (options.index and options.page_rows < 100) try exercise.later(gpa, new, .{}, 2);
    };
}

test "written anew: dictionaries and Bloom filters" {
    try expectSame(.{ .column = .{ .codec = .uncompressed, .bloom = 50 } }, 4096);
}

test "written anew: plain, Snappy, small pages" {
    try expectSame(.{ .column = .{ .codec = .snappy, .encoding = .plain }, .page_rows = 3 }, 7);
}

test "written anew: deltas of integers, LZ4, version 2, short bounds" {
    try expectSame(.{ .column = .{ .codec = .lz4_raw, .encoding = .delta_binary_packed }, .page_version = .v2, .page_size = 100, .bound_max = 3 }, 4096);
}

test "written anew: lengths as deltas, Zstandard, small dictionaries" {
    try expectSame(.{ .column = .{ .codec = .zstd, .encoding = .delta_length_byte_array }, .page_version = .v2, .checksums = false, .dictionary_max = 100 }, 7);
}

test "written anew: prefixes, gzip, bounds of a byte" {
    try expectSame(.{ .column = .{ .codec = .gzip, .encoding = .delta_byte_array }, .page_rows = 300, .dictionary_max = 40, .bound_max = 1 }, 4096);
}

test "written anew: byte streams, no indexes" {
    try expectSame(.{ .column = .{ .codec = .uncompressed, .encoding = .byte_stream_split }, .page_version = .v2, .index = false }, 7);
}

test "written anew: booleans in runs, a page for each row" {
    try expectSame(.{ .column = .{ .codec = .snappy, .encoding = .rle, .bloom = 1 }, .page_rows = 1 }, 4096);
}

test "out of memory while writing" {
    var tested: usize = 0;
    for (vectors.files) |v| {
        if (v.bytes.len > 1500 or v.failure != null) continue;
        tested += 1;
        if (tested > 6) break;
        const options: parquet.Writer.Options = if (tested % 2 == 0)
            .{ .column = .{ .codec = .snappy, .bloom = 3 } }
        else
            .{ .column = .{ .codec = .lz4_raw, .encoding = .delta_byte_array }, .page_rows = 2, .dictionary_max = 10 };
        var n: usize = 0;
        while (true) : (n += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = n });
            const a = failing.allocator();
            if (exercise.rewrite(a, v.bytes, options, .{})) |new| {
                defer a.free(new);
                try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(try exercise.rows(gpa, new, .{}), .lower));
                // The list of bytes in memory says so in its own way.
            } else |e| if (e != error.OutOfMemory and e != error.WriteFailed) return e;
            if (!failing.has_induced_failure) break;
        }
    }
    try std.testing.expect(tested > 6);
}

/// A file of one column.
fn write(element: parquet.format.SchemaElement, options: parquet.Writer.Options, batches: []const parquet.Column.Batch) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var w: parquet.Writer = try .init(gpa, &out.writer, &.{ .{ .name = "schema", .num_children = 1 }, element }, options);
    defer w.deinit();
    for (batches) |b| try w.append(0, b);
    try w.finish(null);
    return out.toOwnedSlice();
}

fn expectBounds(logical: ?parquet.format.LogicalType, bound_max: usize, value: []const u8, low: []const u8, high: []const u8) !void {
    const new = try write(
        .{ .name = "s", .type = .byte_array, .repetition = .required, .logical_type = logical },
        .{ .bound_max = bound_max },
        &.{.{ .len = 1, .def = null, .rep = null, .values = .{ .byte_array = &.{value} } }},
    );
    defer gpa.free(new);
    const source: parquet.Source = .memory(new);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    const s = file.meta.row_groups[0].columns[0].meta_data.?.statistics.?;
    try std.testing.expectEqualStrings(low, s.min_value.?);
    try std.testing.expectEqualStrings(high, s.max_value.?);
    try std.testing.expectEqual(std.mem.eql(u8, low, value), s.is_min_value_exact.?);
    try std.testing.expectEqual(std.mem.eql(u8, high, value), s.is_max_value_exact.?);
}

test "bounds that are cut off" {
    try expectBounds(.string, 3, "abc", "abc", "abc");
    try expectBounds(.string, 3, "abcd", "abc", "abd");
    // Between characters, and the next character has to be as long.
    try expectBounds(.string, 3, "aéé", "aé", "aê");
    try expectBounds(.string, 4, "aéé", "aé", "aê");
    try expectBounds(.string, 2, "a\x7fb", "a\x7f", "b");
    try expectBounds(.string, 3, "\u{d7ff}x", "\u{d7ff}", "\u{e000}");
    try expectBounds(.string, 4, "\u{10ffff}x", "\u{10ffff}", "\u{10ffff}x");
    // Not UTF-8 at all, whatever the schema says.
    try expectBounds(.string, 7, "\x80\x80\x80\x80\x80\x80\x80a", "\x80\x80\x80\x80\x80\x80\x80", "\x80\x80\x80\x80\x80\x80\x80a");
    try expectBounds(.string, 2, "a\xffb", "a\xff", "a\xffb");
    try expectBounds(.string, 2, "\xe2\x82x", "\xe2\x82", "\xe2\x82x");
    try expectBounds(.string, 3, "\xf0\x9f\x98x", "\xf0\x9f\x98", "\xf0\x9f\x98x");
    try expectBounds(.string, 3, "\xc3\xa9\xa9x", "\xc3\xa9\xa9", "\xc3\xa9\xa9x");
    try expectBounds(.string, 3, "\xed\xa0\x80x", "\xed\xa0\x80", "\xed\xa0\x80x");
    try expectBounds(null, 2, "a\xff\xff", "a\xff", "b");
    try expectBounds(null, 1, "\xff\xff", "\xff", "\xff\xff");
    try expectBounds(null, 0, "x", "", "x");
}

test "zeros have both signs in bounds and in Bloom filters" {
    for ([_]f64{ 0.0, -0.0 }) |z| for ([_]parquet.Writer.Encoding{ .auto, .plain }) |encoding| {
        const new = try write(
            .{ .name = "x", .type = .double, .repetition = .required },
            .{ .column = .{ .encoding = encoding, .bloom = 10 } },
            &.{.{ .len = 3, .def = null, .rep = null, .values = .{ .double = &.{ z, std.math.nan(f64), z } } }},
        );
        defer gpa.free(new);
        const source: parquet.Source = .memory(new);
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        const s = file.meta.row_groups[0].columns[0].meta_data.?.statistics.?;
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&@as(f64, -0.0)), s.min_value.?);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&@as(f64, 0.0)), s.max_value.?);
        try std.testing.expectEqual(1, s.nan_count);
        var index = (try file.pages(0, 0)).?;
        defer index.deinit();
        try std.testing.expectEqual(1, index.pages[0].bounds.nans);
        const bloom = (try file.bloom(0, 0)).?;
        for ([_]f64{ 0.0, -0.0 }) |x| try std.testing.expect(try bloom.mayHold(parquet.Bloom.hash(std.mem.asBytes(&x))));
        try std.testing.expect(!try bloom.mayHold(parquet.Bloom.hash(std.mem.asBytes(&@as(f64, 1.0)))));
    };
}

test "batches that do not fit are refused" {
    const e: parquet.format.SchemaElement = .{ .name = "x", .type = .int32, .repetition = .optional };
    const three: parquet.Column.Values = .{ .int32 = &.{ 1, 2, 3 } };
    const bad = [_]parquet.Column.Batch{
        .{ .len = 3, .def = null, .rep = null, .values = three },
        .{ .len = 3, .def = &.{ 1, 1 }, .rep = null, .values = three },
        .{ .len = 3, .def = &.{ 1, 1 }, .rep = null, .values = .{ .int32 = &.{ 1, 2 } } },
        .{ .len = 3, .def = &.{ 1, 1, 1, 0 }, .rep = null, .values = three },
        .{ .len = 3, .def = &.{ 1, 1, 0 }, .rep = null, .values = three },
        .{ .len = 3, .def = &.{ 1, 1, 2 }, .rep = null, .values = .{ .int32 = &.{ 1, 2 } } },
        .{ .len = 3, .def = &.{ 1, 1, 1 }, .rep = &.{ 0, 0, 0 }, .values = three },
        .{ .len = 1, .def = &.{1}, .rep = null, .values = .{ .int64 = &.{1} } },
    };
    for (bad) |b| try std.testing.expectError(error.InvalidBatch, write(e, .{}, &.{b}));
    const fixed: parquet.format.SchemaElement = .{ .name = "x", .type = .fixed_len_byte_array, .type_length = 2, .repetition = .required };
    try std.testing.expectError(error.InvalidBatch, write(fixed, .{}, &.{.{ .len = 1, .def = null, .rep = null, .values = .{ .fixed_len_byte_array = &.{"abc"} } }}));
    const list: parquet.format.SchemaElement = .{ .name = "x", .type = .int32, .repetition = .repeated };
    // The first entry of a column begins a row, but that of a later batch may go on with one.
    const more: parquet.Column.Batch = .{ .len = 1, .def = &.{1}, .rep = &.{1}, .values = .{ .int32 = &.{5} } };
    const first: parquet.Column.Batch = .{ .len = 1, .def = &.{1}, .rep = &.{0}, .values = .{ .int32 = &.{5} } };
    try std.testing.expectError(error.InvalidBatch, write(list, .{}, &.{more}));
    gpa.free(try write(list, .{}, &.{ first, more }));
    try std.testing.expectError(error.UnsupportedEncoding, write(e, .{ .column = .{ .encoding = .rle } }, &.{}));
    try std.testing.expectError(error.UnsupportedCodec, write(e, .{ .column = .{ .codec = .brotli } }, &.{}));
}

test "columns of a group that do not agree, and levels that do not fit" {
    const elements = [_]parquet.format.SchemaElement{
        .{ .name = "schema", .num_children = 2 },
        .{ .name = "x", .type = .int32, .repetition = .required },
        .{ .name = "y", .type = .int32, .repetition = .repeated },
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const none: []const parquet.Writer.ColumnOptions = &.{.{}};
    try std.testing.expectError(error.InvalidSchema, parquet.Writer.init(gpa, &out.writer, &elements, .{ .columns = none }));
    var w: parquet.Writer = try .init(gpa, &out.writer, &elements, .{});
    defer w.deinit();
    const y: parquet.Column.Values = .{ .int32 = &.{ 5, 6 } };
    try std.testing.expectError(error.InvalidBatch, w.append(1, .{ .len = 2, .def = &.{ 1, 1 }, .rep = &.{0}, .values = y }));
    try std.testing.expectError(error.InvalidBatch, w.append(1, .{ .len = 2, .def = &.{ 1, 1 }, .rep = &.{ 0, 2 }, .values = y }));
    try w.append(0, .{ .len = 2, .def = null, .rep = null, .values = .{ .int32 = &.{ 1, 2 } } });
    // Two values, but one row.
    try w.append(1, .{ .len = 2, .def = &.{ 1, 1 }, .rep = &.{ 0, 1 }, .values = y });
    try std.testing.expectError(error.RowsDisagree, w.endGroup());

    // Rows of a file with fewer columns.
    const one = try write(.{ .name = "x", .type = .int32, .repetition = .required }, .{}, &.{});
    defer gpa.free(one);
    const source: parquet.Source = .memory(one);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    try std.testing.expectError(error.InvalidSchema, w.appendGroup(&file, 0, .{}));
}

test "pages end where they have to" {
    var values: [1000]i32 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast(i);
    const batch: parquet.Column.Batch = .{ .len = 1000, .def = null, .rep = null, .values = .{ .int32 = &values } };
    for ([_]struct { usize, u32, usize }{ .{ 400, 1000, 10 }, .{ 1 << 20, 300, 4 }, .{ 1, 1000, 1000 }, .{ 1 << 20, 1000, 1 } }) |t| {
        const new = try write(
            .{ .name = "x", .type = .int32, .repetition = .required },
            .{ .column = .{ .encoding = .plain, .codec = .uncompressed }, .page_size = t[0], .page_rows = t[1] },
            &.{batch},
        );
        defer gpa.free(new);
        const source: parquet.Source = .memory(new);
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        var index = (try file.pages(0, 0)).?;
        defer index.deinit();
        try std.testing.expectEqual(t[2], index.pages.len);
        for (index.pages) |*p| {
            const first: i32 = @intCast(p.first_row);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&first), p.bounds.min.?);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&(first + @as(i32, @intCast(p.rows)) - 1)), p.bounds.max.?);
        }
    }
}

test "a dictionary only where it makes the column smaller" {
    var values: [2000]i64 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast(i);
    var other = values;
    for (&other) |*v| v.* = @mod(v.*, 7);
    // Half of the values the same, then all different.
    var mixed = values;
    @memcpy(mixed[0..1000], other[0..1000]);
    for ([_][]const i64{ &values, &other, &mixed }, [_][]const parquet.format.Encoding{ &.{.plain}, &.{ .plain, .rle_dictionary }, &.{ .plain, .rle_dictionary } }) |v, want| {
        const new = try write(
            .{ .name = "x", .type = .int64, .repetition = .required },
            .{ .column = .{ .codec = .uncompressed }, .page_rows = 500, .dictionary_max = 1000 },
            &.{.{ .len = v.len, .def = null, .rep = null, .values = .{ .int64 = v } }},
        );
        defer gpa.free(new);
        const source: parquet.Source = .memory(new);
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        const meta = file.meta.row_groups[0].columns[0].meta_data.?;
        try std.testing.expectEqualSlices(parquet.format.Encoding, want, meta.encodings);
        var c = try file.column(0, 0, .{});
        defer c.deinit();
        var at: usize = 0;
        while (try c.next()) |b| : (at += b.len) try std.testing.expectEqualSlices(i64, v[at..][0..b.len], b.values.int64);
        try std.testing.expectEqual(v.len, at);
    }
}

test "sizes of chunks, and decimals without bytes" {
    var strings: [300][]const u8 = @splat("the same, and again");
    // Nothing at all is no number, so it is no bound either.
    strings[7] = "";
    var sizes: [2][2]i64 = undefined;
    for ([_]parquet.format.Codec{ .uncompressed, .snappy }, &sizes) |codec, *s| {
        const new = try write(
            .{ .name = "x", .type = .byte_array, .repetition = .required, .logical_type = .{ .decimal = .{ .precision = 30, .scale = 0 } } },
            .{ .column = .{ .encoding = .plain, .codec = codec }, .page_rows = 100 },
            &.{.{ .len = strings.len, .def = null, .rep = null, .values = .{ .byte_array = &strings } }},
        );
        defer gpa.free(new);
        const source: parquet.Source = .memory(new);
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        const m = file.meta.row_groups[0].columns[0].meta_data.?;
        try std.testing.expectEqualStrings(strings[0], m.statistics.?.min_value.?);
        s.* = .{ m.total_uncompressed_size, m.total_compressed_size };
    }
    try std.testing.expectEqual(sizes[0][0], sizes[0][1]);
    try std.testing.expect(sizes[1][1] < @divFloor(sizes[0][1], 2));
    // Headers with a smaller number in them are a little shorter.
    try std.testing.expect(@abs(sizes[1][0] - sizes[0][0]) < 10);
}

test "a page of nothing but NaN, and where a Bloom filter ends" {
    const nan = std.math.nan(f64);
    const batch: parquet.Column.Batch = .{ .len = 4, .def = null, .rep = null, .values = .{ .double = &.{ 1, 2, nan, nan } } };
    const element: parquet.format.SchemaElement = .{ .name = "x", .type = .double, .repetition = .required };
    for ([_]bool{ true, false }) |with_index| {
        const new = try write(element, .{ .column = .{ .bloom = 10 }, .page_rows = 2, .index = with_index }, &.{batch});
        defer gpa.free(new);
        const source: parquet.Source = .memory(new);
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        const c = &file.meta.row_groups[0].columns[0];
        // The page has values, but no bounds for them, so that there can be no index of them.
        try std.testing.expectEqual(null, c.column_index_offset);
        try std.testing.expectEqual(with_index, c.offset_index_offset != null);
        if (!with_index) {
            const footer = std.mem.readInt(u32, new[new.len - 8 ..][0..4], .little);
            const m = c.meta_data.?;
            try std.testing.expectEqual(new.len - 8 - footer, @as(u64, @intCast(m.bloom_filter_offset.? + m.bloom_filter_length.?)));
        }
    }
}
