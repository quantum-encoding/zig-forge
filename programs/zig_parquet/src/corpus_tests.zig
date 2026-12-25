//! Whole files. Where they come from, and who says what is in them: vectors/README.md.

const std = @import("std");
const parquet = @import("parquet");
const exercise = @import("exercise");
const guard = @import("guard");
const vectors = @import("vectors");

const gpa = std.testing.allocator;

fn expectRows(v: vectors.File, a: std.mem.Allocator, options: exercise.Options) !void {
    errdefer std.debug.print("{s}, {any}\n", .{ v.name, options });
    const got = exercise.rows(a, v.bytes, options);
    if (v.failure) |e| return std.testing.expectError(e, got);
    try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(try got, .lower));
}

test "rows of every file" {
    for (vectors.files) |v| try expectRows(v, gpa, .{});
}

test "the same rows whatever the sizes of batches and reads" {
    for (vectors.files) |v| for ([_]u32{ 1, 7, 100 }) |batch| {
        // The writers put sizes of pages and strings at will, so these end anywhere.
        try expectRows(v, gpa, .{ .reader = batch != 7, .column = .{ .batch = batch, .strings = batch - 1, .read_ahead = batch * 10 } });
    };
}

test "guarded: nothing outside of a buffer is touched" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ guard.Place.end, guard.Place.start }) |place| {
        const a = place.allocator();
        for (vectors.files) |v| {
            const b = try a.dupe(u8, v.bytes);
            defer a.free(b);
            var w = v;
            w.bytes = b;
            try expectRows(w, a, .{ .column = .{ .batch = 100, .read_ahead = 4096 } });
        }
    }
}

test "guarded: damaged files" {
    if (!guard.supported) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..6) |round| for (vectors.files) |v| {
        const a = if (round % 2 == 0) guard.Place.end.allocator() else guard.Place.start.allocator();
        const all = try a.dupe(u8, v.bytes);
        defer a.free(all);
        const b = exercise.damage(r, all);
        const o: exercise.Options = .{ .most = 200, .column = .{ .batch = 64, .page_max = 1 << 20, .checksums = false, .strings = 100 } };
        _ = exercise.rows(a, b, o) catch {};
        _ = exercise.columns(a, b, o) catch {};
    };
}

test "files that end early" {
    for (vectors.files) |v| {
        var n: usize = 0;
        while (n < v.bytes.len) : (n += 1 + v.bytes.len / 50) {
            if (exercise.rows(gpa, v.bytes[0..n], .{ .most = 10 })) |_| return error.TestUnexpectedResult else |_| {}
        }
    }
}

test "out of memory at any time" {
    for (vectors.files) |v| {
        if (v.bytes.len > 1500 or v.failure != null) continue;
        var n: usize = 0;
        while (true) : (n += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = n });
            const got = exercise.rows(failing.allocator(), v.bytes, .{});
            if (got) |rows| {
                try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(rows, .lower));
            } else |e| if (e != error.OutOfMemory) return e;
            if (!failing.has_induced_failure) break;
        }
    }
}

test "out of memory on the way to a row" {
    var tested: usize = 0;
    for (vectors.files) |v| {
        if (v.bytes.len > 20_000 or v.failure != null or std.mem.find(u8, v.name, "indexed") == null) continue;
        var n: usize = 0;
        while (true) : (n += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = n });
            if (from(failing.allocator(), v.bytes)) {
                // Nothing goes on without what it could not get.
                try std.testing.expect(!failing.has_induced_failure);
                break;
            } else |e| if (e != error.OutOfMemory) return e;
        }
        tested += 1;
    }
    try std.testing.expect(tested > 0);
}

fn from(a: std.mem.Allocator, bytes: []const u8) !void {
    const source: parquet.Source = .memory(bytes);
    var file: parquet.File = try .open(a, &source, .{});
    defer file.deinit();
    var r: parquet.Rows = try .initFrom(a, &file, 0, null, @intCast(@divTrunc(file.meta.row_groups[0].num_rows, 2)), .{});
    r.deinit();
}

test "a footer larger than allowed" {
    const v = vectors.files[0];
    const source: parquet.Source = .memory(v.bytes);
    const len = std.mem.readInt(u32, v.bytes[v.bytes.len - 8 ..][0..4], .little);
    var file: parquet.File = try .open(gpa, &source, .{ .footer_max = len });
    file.deinit();
    try std.testing.expectError(error.FooterTooLarge, parquet.File.open(gpa, &source, .{ .footer_max = len - 1 }));
}

test "a vector of another length than the schema says" {
    const name = "data/finite_vector_v1.parquet";
    const v = for (vectors.files) |v| {
        if (std.mem.eql(u8, v.name, name)) break v;
    } else unreachable;
    const b = try gpa.dupe(u8, v.bytes);
    defer gpa.free(b);
    // The number of elements in FINITE_VECTOR(5), field 20 of the union.
    const at = std.mem.indexOf(u8, b, &.{ 0x0c, 40, 0x15, 10, 0, 0 }).?;
    b[at + 3] = 8;
    try std.testing.expectError(error.ColumnsDisagree, exercise.rows(gpa, b, .{}));
}

test "rows from the middle on" {
    for (vectors.files) |v| if (v.failure == null) {
        errdefer std.debug.print("{s}\n", .{v.name});
        for ([_]u32{ 3, 1000 }) |batch| try exercise.later(gpa, v.bytes, .{ .column = .{ .batch = batch } }, 30);
    };
}

test "what files say about their values is so" {
    var sum: exercise.Claims = .{};
    for (vectors.files) |v| if (v.failure == null and !std.mem.startsWith(u8, v.name, "damaged/")) {
        errdefer std.debug.print("{s}\n", .{v.name});
        const n = try exercise.claims(gpa, v.bytes);
        inline for (.{ "chunks", "pages", "nulls", "blooms" }) |f| @field(sum, f) += @field(n, f);
    };
    // That there is something to compare. More files may make it more.
    try std.testing.expect(sum.chunks >= 1048 and sum.pages >= 241 and sum.nulls >= 1245 and sum.blooms >= 11);
}

test "the page index of int32_with_null_pages.md" {
    const v = for (vectors.files) |v| {
        if (std.mem.eql(u8, v.name, "data/int32_with_null_pages.parquet")) break v;
    } else unreachable;
    const source: parquet.Source = .memory(v.bytes);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var p = (try file.pages(0, 0)).?;
    defer p.deinit();
    const want = [_]struct { u64, u32, u64, i32, i32 }{
        .{ 4, 415, 8, -2135807632, 2144701119 },    .{ 419, 220, 55, -2104090659, 1745329571 },
        .{ 639, 31, 100, 0, 0 },                    .{ 670, 228, 52, -2116849709, 2077105757 },
        .{ 898, 382, 16, -2048691758, 2143189382 }, .{ 1280, 402, 12, -2017923401, 2087827129 },
        .{ 1682, 422, 5, -2136906554, 2125689411 }, .{ 2104, 411, 7, -2113313110, 2145722375 },
        .{ 2515, 417, 8, -2046900272, 2087168549 }, .{ 2932, 400, 12, -1941944785, 2078586537 },
    };
    try std.testing.expectEqual(want.len, p.pages.len);
    for (want, p.pages, 0..) |w, x, i| {
        try std.testing.expectEqual(w[0], x.offset);
        try std.testing.expectEqual(w[1], x.size);
        try std.testing.expectEqual(100 * i, x.first_row);
        try std.testing.expectEqual(w[2], x.bounds.nulls.?);
        try std.testing.expectEqual(i == 2, x.empty);
        if (x.empty) continue;
        try std.testing.expectEqual(w[3], std.mem.readInt(i32, x.bounds.min.?[0..4], .little));
        try std.testing.expectEqual(w[4], std.mem.readInt(i32, x.bounds.max.?[0..4], .little));
    }
    // "min / max" of the row group.
    const b = try file.bounds(0, 0);
    try std.testing.expectEqual(-2136906554, std.mem.readInt(i32, b.min.?[0..4], .little));
    try std.testing.expectEqual(2145722375, std.mem.readInt(i32, b.max.?[0..4], .little));
    try std.testing.expectEqual(275, b.nulls.?);
}

test "column orders that are not one for each column" {
    const v = for (vectors.files) |v| {
        if (std.mem.eql(u8, v.name, "written/indexed-3.parquet")) break v;
    } else unreachable;
    const source: parquet.Source = .memory(v.bytes);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    try std.testing.expectEqual(.bytes, (try file.bounds(0, 0)).order.?);
    file.meta.column_orders = file.meta.column_orders.?[1..];
    try std.testing.expectEqual(null, (try file.bounds(0, 0)).order);
}

test "a limit for each row" {
    var n: usize = 0;
    for (vectors.files) |v| {
        if (!std.mem.startsWith(u8, v.name, "data/nested_")) continue;
        try expectRows(v, gpa, .{ .row_max = 1000 });
        try std.testing.expectError(error.RowTooLarge, exercise.rows(gpa, v.bytes, .{ .row_max = 5 }));
        n += 1;
    }
    try std.testing.expect(n >= 2);
}
