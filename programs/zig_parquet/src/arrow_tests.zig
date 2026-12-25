//! Whole streams and files of Arrow. Where they come from, and who says what is in them:
//! vectors/README.md.

const std = @import("std");
const parquet = @import("parquet");
const exercise = @import("exercise");
const guard = @import("guard");
const vectors = @import("arrow_vectors");

const gpa = std.testing.allocator;
const Array = parquet.arrow.Array;
const Field = parquet.arrow.Field;

fn expectRows(v: *const vectors.File, a: std.mem.Allocator, bytes: []const u8, options: exercise.Options) !void {
    errdefer std.debug.print("{s}\n", .{v.name});
    const got = exercise.arrowRows(a, bytes, options);
    if (v.failure) |e| return std.testing.expectError(e, got);
    try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(try got, .lower));
}

test "rows of every stream and file of Arrow" {
    for (&vectors.files) |*v| for ([_]bool{ false, true }) |reader| try expectRows(v, gpa, v.bytes, .{ .reader = reader });
}

test "a file has what the stream of the same name has" {
    var n: usize = 0;
    for (&vectors.files) |*v| if (std.mem.cutSuffix(u8, v.name, ".stream")) |name| for (&vectors.files) |*f| {
        const other = std.mem.cutSuffix(u8, f.name, ".arrow_file") orelse continue;
        if (!std.mem.eql(u8, name, other)) continue;
        try std.testing.expectEqualStrings(v.rows, f.rows);
        n += 1;
    };
    try std.testing.expect(n > 70);
}

test "guarded: Arrow, as it is and damaged" {
    if (!guard.supported) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..8) |round| for (&vectors.files) |*v| {
        const a = if (round % 2 == 0) guard.Place.end.allocator() else guard.Place.start.allocator();
        const all = try a.dupe(u8, v.bytes);
        defer a.free(all);
        const o: exercise.Options = .{ .most = 200, .reader = round % 4 > 1 };
        if (round < 2) try expectRows(v, a, all, .{}) else _ = exercise.arrowRows(a, exercise.damage(r, all), o) catch {};
    };
}

test "Arrow that ends early" {
    for (&vectors.files) |*v| {
        if (v.failure != null) continue;
        var n: usize = 0;
        while (n < v.bytes.len) : (n += 1 + v.bytes.len / 50) {
            const got = exercise.arrowRows(gpa, v.bytes[0..n], .{});
            // A stream can end after any message, a file cannot.
            if (got) |_| try std.testing.expect(n % 8 == 0 and !std.mem.startsWith(u8, v.bytes, "ARROW1")) else |_| {}
        }
    }
}

test "out of memory while reading Arrow" {
    for (&vectors.files) |*v| {
        if (v.bytes.len > 3000 or v.failure != null) continue;
        var n: usize = 0;
        while (true) : (n += 1) {
            var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = n });
            if (exercise.arrowRows(failing.allocator(), v.bytes, .{})) |rows| {
                try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(rows, .lower));
            } else |e| if (e != error.OutOfMemory) return e;
            if (!failing.has_induced_failure) break;
        }
    }
}

test "Arrow written anew has the same rows" {
    const W = parquet.ipc.Writer.Options;
    for (&vectors.files) |*v| if (v.failure == null) for ([_]W{ .{}, .{ .format = .file, .codec = .lz4 }, .{ .codec = .zstd }, .{ .format = .file } }) |o| {
        errdefer std.debug.print("{s}, {any}\n", .{ v.name, o });
        const new = exercise.arrowRewrite(gpa, v.bytes, o) catch |e| {
            // What the format of files cannot say.
            if (e == error.DictionaryReplaced and o.format == .file and std.mem.find(u8, v.name, ".stream") != null) continue;
            return e;
        };
        defer gpa.free(new);
        try std.testing.expectEqualStrings(v.rows, &std.fmt.bytesToHex(try exercise.arrowRows(gpa, new, .{}), .lower));
    };
}

/// A stream of one batch, whose columns are these.
fn stream(a: std.mem.Allocator, columns: []const Array) ![]u8 {
    const fields = try a.alloc(Field, columns.len);
    for (fields, columns) |*f, *c| f.* = c.field.*;
    const schema: parquet.arrow.Schema = .{ .fields = fields };
    var out: std.Io.Writer.Allocating = .init(a);
    var w: parquet.ipc.Writer = try .init(a, &out.writer, &schema, .{});
    try w.batch(&.{ .len = columns[0].len, .columns = columns });
    try w.finish();
    return out.toOwnedSlice();
}

test "what the check of an array accepts can be written and read" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const child: Field = .{ .type = .bool };
    const pair: Field = .{ .type = .@"struct", .children = &.{ child, child } };
    const junk = "\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63";
    const run: Field = .{ .type = .{ .int = .{ .bits = 16, .signed = true } } };
    const none: Array = .{ .field = &child, .len = 0 };
    const no_runs: Array = .{ .field = &run, .len = 0 };
    const no_pairs: Array = .{ .field = &pair, .len = 0, .children = &.{ none, none } };
    const one: Array = .{ .field = &child, .len = 1, .data = junk };
    for ([_]Field{
        .{ .type = .null },
        .{ .type = .bool },
        .{ .type = .{ .int = .{ .bits = 64, .signed = true } } },
        .{ .type = .{ .fixed_size_binary = 5 } },
        .{ .type = .binary },
        .{ .type = .utf8 },
        .{ .type = .large_binary },
        .{ .type = .large_utf8 },
        .{ .type = .binary_view },
        .{ .type = .utf8_view },
        .{ .type = .list, .children = &.{child} },
        .{ .type = .large_list, .children = &.{child} },
        .{ .type = .list_view, .children = &.{child} },
        .{ .type = .large_list_view, .children = &.{child} },
        .{ .type = .{ .fixed_size_list = 3 }, .children = &.{child} },
        .{ .type = .{ .map = .{ .sorted = false } }, .children = &.{pair} },
        .{ .type = .@"struct", .children = &.{child} },
        .{ .type = .{ .@"union" = .{ .dense = true, .ids = &.{7} } }, .children = &.{child} },
        .{ .type = .{ .@"union" = .{ .dense = false, .ids = &.{7} } }, .children = &.{child} },
        .{ .type = .run_end_encoded, .children = &.{ run, child } },
    }) |f| for (0..junk.len + 1) |n| for (0..2) |len| for ([_]Array{ none, one }) |inner| {
        errdefer std.debug.print("{t}, {d} bytes, {d} values\n", .{ f.type, n, len });
        const children: []const Array = switch (f.type) {
            .map => &.{no_pairs},
            .run_end_encoded => &.{ no_runs, none },
            else => if (f.children.len == 0) &.{} else &.{inner},
        };
        // Each buffer is `n` bytes of junk, or not there.
        for (0..16) |which| {
            const x: Array = .{
                .field = &f,
                .len = len,
                .validity = if (which & 1 != 0) junk[0..n] else "",
                .data = if (which & 2 != 0) junk[0..n] else "",
                .offsets = if (which & 4 != 0) junk[0..n] else "",
                .sizes = if (which & 8 != 0) junk[0..n] else "",
                .children = children,
            };
            x.check() catch continue;
            var in: std.Io.Reader = .fixed(try stream(a, &.{x}));
            var s: parquet.ipc.Stream = try .init(gpa, &in, .{});
            defer s.deinit();
            const b = (try s.next()).?;
            try std.testing.expectEqual(len, b.len);
            for (0..len) |i| {
                var rows: [2]std.Io.Writer.Allocating = .{ .init(a), .init(a) };
                try parquet.arrow.writeValue(&rows[0].writer, &x, i, .{});
                try parquet.arrow.writeValue(&rows[1].writer, &b.columns[0], i, .{});
                try std.testing.expectEqualStrings(rows[0].written(), rows[1].written());
            }
        }
        _ = arena.reset(.retain_capacity);
    };
}

test "arrays that do not fit their fields" {
    const child: Field = .{ .type = .bool };
    const other: Field = .{ .type = .utf8 };
    const coded: Field = .{ .type = .bool, .dictionary = .{ .id = 1 } };
    const none: Array = .{ .field = &child, .len = 0 };
    for ([_]Field{
        .{ .type = .null },
        .{ .type = .run_end_encoded, .children = &.{ .{ .type = .{ .int = .{ .bits = 16, .signed = true } } }, child } },
    }) |f| {
        const ends: Array = .{ .field = &f.children.ptr[0], .len = 1, .data = "\x01\x00" };
        const one: Array = .{ .field = &child, .len = 1, .data = "\x01" };
        const children: []const Array = if (f.children.len == 0) &.{} else &.{ ends, one };
        try (Array{ .field = &f, .len = 1, .children = children }).check();
        try std.testing.expectError(error.InvalidArray, (Array{ .field = &f, .len = 1, .validity = "\x00", .children = children }).check());
    }
    const list: Field = .{ .type = .list, .children = &.{child} };
    try (Array{ .field = &list, .len = 0, .children = &.{none} }).check();
    try std.testing.expectError(error.InvalidArray, (Array{ .field = &list, .len = 0, .children = &.{.{ .field = &other, .len = 0 }} }).check());
    // Values where the schema has indices.
    const coded_list: Field = .{ .type = .list, .children = &.{coded} };
    try std.testing.expectError(error.InvalidArray, (Array{ .field = &coded_list, .len = 0, .children = &.{.{ .field = &coded, .len = 0 }} }).check());

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidBatch, stream(a, &.{.{ .field = &coded, .len = 0 }}));
    var d: parquet.arrow.Dictionary = .{};
    try d.add(a, .{ .field = &other, .len = 0 });
    try std.testing.expectError(error.InvalidBatch, stream(a, &.{.{ .field = &coded, .len = 0, .dictionary = &d }}));
}

test "parts of a dictionary" {
    const f: Field = .{ .type = .{ .int = .{ .bits = 8, .signed = false } }, .dictionary = .{ .id = 1 } };
    var d: parquet.arrow.Dictionary = .{};
    defer d.deinit(gpa);
    try std.testing.expectEqual(null, d.get(0));
    for ([_][]const u8{ "", "ab", "", "", "c", "def", "" }) |b| try d.add(gpa, .{ .field = &f, .len = b.len, .data = b });
    for ("abcdef", 0..) |c, i| {
        const p = d.get(i).?;
        try std.testing.expectEqual(c, p.array.data[p.index]);
    }
    try std.testing.expectEqual(null, d.get(6));
    try d.add(gpa, .{ .field = &f, .len = std.math.maxInt(usize) - 6 });
    try std.testing.expectError(error.InvalidArray, d.add(gpa, .{ .field = &f, .len = 1 }));
}

test "memory for dictionaries has a limit, also where their parts are empty" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var members: [500]Field = @splat(.{ .type = .bool });
    const f: Field = .{ .type = .@"struct", .children = &members, .dictionary = .{ .id = 1 } };
    var empty: [members.len]Array = undefined;
    for (&empty, &members) |*x, *m| x.* = .{ .field = m, .len = 0 };
    var d: parquet.arrow.Dictionary = .{};
    for (0..200) |_| try d.add(a, .{ .field = &f, .len = 0, .children = &empty });
    const bytes = try stream(a, &.{.{ .field = &f, .len = 0, .dictionary = &d }});
    var counted: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer std.testing.expectEqual(.ok, counted.deinit()) catch @panic("leak");
    for ([_]usize{ 1 << 20, 1 << 30 }) |max| {
        counted.requested_memory_limit = @min(max * 4, 1 << 30);
        var in: std.Io.Reader = .fixed(bytes);
        var s: parquet.ipc.Stream = try .init(counted.allocator(), &in, .{ .dictionaries_max = max });
        defer s.deinit();
        if (max == 1 << 20) {
            try std.testing.expectError(error.TooLarge, s.next());
        } else try std.testing.expectEqual(200, (try s.next()).?.columns[0].dictionary.?.parts.items.len);
    }
}

fn expectTooLarge(columns: []const Array) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bytes = try stream(arena.allocator(), columns);
    try std.testing.expect(bytes.len < 10_000);
    var in: std.Io.Reader = .fixed(bytes);
    var s: parquet.ipc.Stream = try .init(gpa, &in, .{});
    defer s.deinit();
    const b = (try s.next()).?;
    var c: parquet.arrow.Checker = .{ .gpa = gpa };
    defer c.deinit();
    try c.check(&b);
    var none: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.RowTooLarge, parquet.arrow.writeRow(&none.writer, &b, 0, .{ .row_max = 100_000 }));
    try std.testing.expect(none.fullCount() < 100_000 * 100);
}

test "a row that sees the same values again and again" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // List views in each other, whose elements all see both of the next.
    {
        var f: *const Field = &.{ .type = .{ .int = .{ .bits = 8, .signed = true } } };
        var x: Array = .{ .field = f, .len = 2, .data = "\x01\x02" };
        for (0..40) |_| {
            const outer = try a.create(Field);
            outer.* = .{ .type = .list_view, .children = f[0..1] };
            const inner = try a.dupe(Array, &.{x});
            inner[0].field = &outer.children[0];
            x = .{ .field = outer, .len = 2, .offsets = &@as([8]u8, @splat(0)), .sizes = "\x02\x00\x00\x00\x02\x00\x00\x00", .children = inner };
            f = outer;
        }
        try expectTooLarge(&.{x});
    }
    // One run.
    {
        const end: Field = .{ .type = .{ .int = .{ .bits = 32, .signed = true } } };
        const val: Field = .{ .type = .bool };
        const runs: Field = .{ .type = .run_end_encoded, .children = &.{ end, val } };
        const list: Field = .{ .type = .list, .children = &.{runs} };
        const inner: Array = .{ .field = &runs, .len = 1 << 30, .children = &.{
            .{ .field = &end, .len = 1, .data = "\x00\x00\x00\x40" },
            .{ .field = &val, .len = 1, .data = "\x01" },
        } };
        try expectTooLarge(&.{.{ .field = &list, .len = 1, .offsets = "\x00\x00\x00\x00\x00\x00\x00\x40", .children = &.{inner} }});
    }
    // A long string that all indices mean, and dictionaries in dictionaries.
    {
        const text: Field = .{ .type = .utf8, .dictionary = .{ .id = 1, .index = .{ .bits = 8, .signed = true } } };
        const list: Field = .{ .type = .list, .children = &.{text}, .dictionary = .{ .id = 2, .index = .{ .bits = 8, .signed = true } } };
        const outer: Field = .{ .type = .list, .children = &.{list} };
        const long: [4096]u8 = @splat('x');
        const many: [1000]u8 = @splat(0);
        var strings: parquet.arrow.Dictionary = .{};
        try strings.add(a, .{ .field = &text, .len = 1, .offsets = "\x00\x00\x00\x00\x00\x10\x00\x00", .data = &long });
        var lists: parquet.arrow.Dictionary = .{};
        const offsets = "\x00\x00\x00\x00\xe8\x03\x00\x00";
        try lists.add(a, .{ .field = &list, .len = 1, .offsets = offsets, .children = &.{.{ .field = &text, .len = 1000, .data = &many, .dictionary = &strings }} });
        try expectTooLarge(&.{.{ .field = &outer, .len = 1, .offsets = offsets, .children = &.{.{ .field = &list, .len = 1000, .data = &many, .dictionary = &lists }} }});
    }
}

test "indices that are not in their dictionaries" {
    const inner: Field = .{ .type = .bool, .dictionary = .{ .id = 1, .index = .{ .bits = 8, .signed = true } } };
    const outer: Field = .{ .type = .@"struct", .children = &.{inner}, .dictionary = .{ .id = 2, .index = .{ .bits = 8, .signed = true } } };
    var bools: parquet.arrow.Dictionary = .{};
    defer bools.deinit(gpa);
    try bools.add(gpa, .{ .field = &inner, .len = 2, .data = "\x01" });
    var structs: parquet.arrow.Dictionary = .{};
    defer structs.deinit(gpa);
    try structs.add(gpa, .{ .field = &outer, .len = 2, .children = &.{.{ .field = &inner, .len = 2, .data = "\x01\x00", .dictionary = &bools }} });
    var c: parquet.arrow.Checker = .{ .gpa = gpa };
    defer c.deinit();
    const of = struct {
        fn of(f: *const Field, d: *const parquet.arrow.Dictionary, indices: []const u8, validity: []const u8) parquet.arrow.Batch {
            const S = struct {
                var column: [1]Array = undefined;
            };
            S.column = .{.{ .field = f, .len = indices.len, .data = indices, .validity = validity, .dictionary = d }};
            return .{ .len = indices.len, .columns = &S.column };
        }
    }.of;
    try c.check(&of(&outer, &structs, "\x01\x00", ""));
    try std.testing.expectError(error.InvalidIndex, c.check(&of(&outer, &structs, "\x01\x02", "")));
    try std.testing.expectError(error.InvalidIndex, c.check(&of(&outer, &structs, "\xff", "")));
    // Under a null can be anything.
    try c.check(&of(&outer, &structs, "\x01\x02", "\x01"));
    // A part with an index that is only there when the inner one has grown, too.
    try structs.add(gpa, .{ .field = &outer, .len = 1, .children = &.{.{ .field = &inner, .len = 1, .data = "\x02", .dictionary = &bools }} });
    try std.testing.expectError(error.InvalidIndex, c.check(&of(&outer, &structs, "\x00", "")));
    try bools.add(gpa, .{ .field = &inner, .len = 1, .data = "\x01" });
    try c.check(&of(&outer, &structs, "\x02", ""));
    // The inner one is another one, with less in it.
    bools.parts.clearRetainingCapacity();
    bools.ends.clearRetainingCapacity();
    bools.version += 1;
    try bools.add(gpa, .{ .field = &inner, .len = 1, .data = "\x01" });
    try std.testing.expectError(error.InvalidIndex, c.check(&of(&outer, &structs, "\x00", "")));
}

fn expectSchema(want: anyerror!void, fields: []const Field) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const schema: parquet.arrow.Schema = .{ .fields = fields };
    var w: parquet.ipc.Writer = try .init(gpa, &out.writer, &schema, .{});
    w.deinit();
    var in: std.Io.Reader = .fixed(out.written());
    const got = parquet.ipc.Stream.init(gpa, &in, .{});
    if (want) |_| {
        var s = try got;
        s.deinit();
    } else |e| try std.testing.expectError(e, got);
}

test "schemas that are refused" {
    const child: Field = .{ .type = .bool };
    var many: [129]Field = @splat(child);
    var ids: [129]u7 = undefined;
    for (&ids, 0..) |*id, i| id.* = @truncate(i);
    try expectSchema({}, &.{.{ .type = .{ .@"union" = .{ .dense = true, .ids = ids[0..128] } }, .children = many[0..128] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .@"union" = .{ .dense = true, .ids = &ids } }, .children = &many }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .@"union" = .{ .dense = true, .ids = &.{ 3, 3 } } }, .children = many[0..2] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .@"union" = .{ .dense = true, .ids = &.{3} } }, .children = many[0..2] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .list }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .list, .children = many[0..2] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .bool, .children = many[0..1] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .map = .{ .sorted = false } }, .children = many[0..1] }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .run_end_encoded, .children = many[0..2] }});
    try expectSchema({}, &.{.{ .type = .{ .time = .{ .unit = .seconds, .bits = 32 } } }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .time = .{ .unit = .seconds, .bits = 64 } } }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .time = .{ .unit = .nanos, .bits = 32 } } }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .int = .{ .bits = 24, .signed = true } } }});
    try expectSchema({}, &.{.{ .type = .{ .decimal = .{ .precision = 38, .scale = 0, .bytes = 16 } } }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .decimal = .{ .precision = 39, .scale = 0, .bytes = 16 } } }});
    try expectSchema(error.InvalidSchema, &.{.{ .type = .{ .decimal = .{ .precision = 0, .scale = 0, .bytes = 16 } } }});
    // Two fields with one dictionary, which have to mean the same.
    const coded: Field = .{ .type = .bool, .dictionary = .{ .id = 1 } };
    try expectSchema({}, &.{ coded, coded });
    try expectSchema(error.InvalidDictionary, &.{ coded, .{ .type = .utf8, .dictionary = .{ .id = 1 } } });
    // Levels.
    var lists: [parquet.arrow.depth_max + 1]Field = undefined;
    lists[0] = child;
    for (lists[1..], 0..) |*f, i| f.* = .{ .type = .list, .children = lists[i..][0..1] };
    try expectSchema({}, lists[lists.len - 2 ..][0..1]);
    try expectSchema(error.InvalidSchema, lists[lists.len - 1 ..][0..1]);
}

test "row by row, Parquet and Arrow have the same limit" {
    var none: std.Io.Writer.Discarding = .init(&.{});
    const f: Field = .{ .name = "x", .type = .utf8 };
    const text: [640]u8 = @splat('x');
    const b: parquet.arrow.Batch = .{ .len = 1, .columns = &.{.{ .field = &f, .len = 1, .offsets = "\x00\x00\x00\x00\x80\x02\x00\x00", .data = &text }} };
    // The name, the value and its bytes.
    try parquet.arrow.writeRow(&none.writer, &b, 0, .{ .row_max = 13 });
    try std.testing.expectError(error.RowTooLarge, parquet.arrow.writeRow(&none.writer, &b, 0, .{ .row_max = 12 }));
}
