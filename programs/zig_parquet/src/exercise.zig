//! Reads everything in a file, for the tests and the fuzzer.

const std = @import("std");
const parquet = @import("parquet");

pub const Hash = std.crypto.hash.sha2.Sha256;

pub const Options = struct {
    column: parquet.Column.Options = .{},
    /// Go through `Source.reader`, not through memory.
    reader: bool = false,
    /// Rows, and batches of each column, after which to stop. Damaged files can claim any
    /// number of nulls.
    most: u64 = std.math.maxInt(u64),
    /// Of one row, as in `Rows`.
    row_max: usize = parquet.value.Effort.default,
};

fn read(context: *anyopaque, offset: u64, out: []u8) parquet.Source.Error!void {
    const b: *const []const u8 = @ptrCast(@alignCast(context));
    @memcpy(out, b.*[@intCast(offset)..][0..out.len]);
}

/// The SHA-256 of all rows, each with a newline.
pub fn rows(gpa: std.mem.Allocator, bytes: []const u8, options: Options) ![Hash.digest_length]u8 {
    var b = bytes;
    const source: parquet.Source = if (options.reader)
        .{ .size = b.len, .from = .{ .reader = .{ .context = @ptrCast(&b), .read = read } } }
    else
        .memory(b);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer.Hashing(Hash) = .init(&buffer);
    for (0..file.meta.row_groups.len) |g| {
        var r: parquet.Rows = try .init(gpa, &file, g, null, options.column);
        defer r.deinit();
        r.row_max = options.row_max;
        var n: u64 = 0;
        while (n < options.most and try r.next(&out.writer)) : (n += 1) try out.writer.writeByte('\n');
    }
    try out.writer.flush();
    return out.hasher.finalResult();
}

/// Compare the rows from `from` on with the same ones of the whole row group, for each group.
pub fn later(gpa: std.mem.Allocator, bytes: []const u8, options: Options, starts_wanted: usize) !void {
    const source: parquet.Source = .memory(bytes);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    for (0..file.meta.row_groups.len) |g| {
        var all: std.Io.Writer.Allocating = .init(gpa);
        defer all.deinit();
        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(gpa);
        {
            var r: parquet.Rows = try .init(gpa, &file, g, null, options.column);
            defer r.deinit();
            try starts.append(gpa, 0);
            while (try r.next(&all.writer)) try starts.append(gpa, all.written().len);
        }
        const n = starts.items.len - 1;
        var from: usize = 0;
        while (from <= n) : (from += 1 + n / starts_wanted) {
            var part: std.Io.Writer.Allocating = .init(gpa);
            defer part.deinit();
            var r: parquet.Rows = try .initFrom(gpa, &file, g, null, from, options.column);
            defer r.deinit();
            while (try r.next(&part.writer)) {}
            try std.testing.expectEqualStrings(all.written()[starts.items[from]..], part.written());
        }
    }
}

/// What there was to be checked.
pub const Claims = struct { chunks: usize = 0, pages: usize = 0, nulls: usize = 0, blooms: usize = 0 };

/// Compare what the file says about its values with the values: bounds, numbers of nulls and
/// NaN, and Bloom filters, of all chunks and pages.
pub fn claims(gpa: std.mem.Allocator, bytes: []const u8) !Claims {
    const source: parquet.Source = .memory(bytes);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var n: Claims = .{};
    for (0..file.meta.row_groups.len) |g| for (0..file.schema.leaves.len) |l| {
        const b = try file.bounds(g, l);
        const bloom = try file.bloom(g, l);
        {
            var c = try file.column(g, l, .{});
            defer c.deinit();
            try hold(&c, &b, bloom, false);
        }
        n.chunks += @intFromBool(b.min != null or b.max != null);
        n.nulls += @intFromBool(b.nulls != null);
        n.blooms += @intFromBool(bloom != null);
        var index = try file.pages(g, l) orelse continue;
        defer index.deinit();
        for (index.pages, 0..) |*p, i| {
            var c = try file.columnPages(g, l, &index, i, i + 1, .{});
            defer c.deinit();
            try hold(&c, &p.bounds, null, p.empty);
            n.pages += @intFromBool(p.empty or p.bounds.min != null or p.bounds.max != null);
        }
        try std.testing.expect(ordered(&index));
    };
    return n;
}

/// Whether the bounds are in the order that the index says.
fn ordered(p: *const parquet.Pages) bool {
    if (p.order == .unordered) return true;
    const wrong: std.math.Order = if (p.order == .ascending) .gt else .lt;
    var last: ?*const parquet.Bounds = null;
    for (p.pages) |*x| {
        if (x.empty or x.bounds.min == null or x.bounds.max == null) continue;
        defer last = &x.bounds;
        const y = last orelse continue;
        const o = x.bounds.order.?;
        if (o.compare(y.min.?, x.bounds.min.?) == wrong or o.compare(y.max.?, x.bounds.max.?) == wrong) return false;
    }
    return true;
}

fn hold(c: *parquet.Column, b: *const parquet.Bounds, bloom: ?parquet.Bloom, empty: bool) !void {
    var entries: u64 = 0;
    var values: u64 = 0;
    var nans: u64 = 0;
    while (try c.next()) |x| {
        entries += x.len;
        values += x.values.len();
        switch (x.values) {
            inline else => |all, t| for (all) |*v| {
                const raw: []const u8 = if (t == .byte_array or t == .fixed_len_byte_array) v.* else std.mem.asBytes(v);
                const nan = switch (t) {
                    .float, .double => std.math.isNan(v.*),
                    else => b.order == .float16 and std.math.isNan(@as(f16, @bitCast(std.mem.readInt(u16, raw[0..2], .little)))),
                };
                nans += @intFromBool(nan);
                if (!b.mayHold(raw, raw)) return error.OutOfBounds;
                if (bloom) |f| if (!try f.mayHold(parquet.Bloom.hash(raw))) return error.NotInFilter;
            },
        }
    }
    if (empty and values > 0) return error.NotEmpty;
    // Entries without a value: where a list is empty or missing, some writers count no null.
    if (b.nulls) |n| if (c.place.rep == 0 and n != entries - values or n > entries - values) return error.OtherNulls;
    if (b.nans) |n| if (n != nans) return error.OtherNans;
}

/// Read each column by itself, so that an error in one does not hide the others, and by its
/// index. Every byte that is given out is looked at.
pub fn columns(gpa: std.mem.Allocator, bytes: []const u8, options: Options) !u64 {
    const source: parquet.Source = .memory(bytes);
    var file: parquet.File = try .open(gpa, &source, .{ .index_max = 1 << 20 });
    defer file.deinit();
    var sum: u64 = 0;
    for (file.meta.row_groups, 0..) |*group, g| {
        for (0..file.schema.leaves.len) |l| {
            if (file.column(g, l, options.column)) |column| {
                var c = column;
                defer c.deinit();
                sum +%= drain(&c, options.most);
            } else |_| {}
            if (file.bounds(g, l)) |b| sum +%= look(&b, file.schema.nodes[file.schema.leaves[l]]) else |_| {}
            if (file.bloom(g, l)) |found| if (found) |b| {
                for (0..20) |i| sum +%= @intFromBool(b.mayHold(parquet.Bloom.hash(std.mem.asBytes(&i))) catch false);
            } else {} else |_| {}
            var index = (file.pages(g, l) catch continue) orelse continue;
            defer index.deinit();
            const n = index.pages.len;
            for (index.pages) |*p| sum +%= look(&p.bounds, file.schema.nodes[file.schema.leaves[l]]) +% (index.find(p.first_row) orelse 0);
            if (n == 0) continue;
            var c = file.columnPages(g, l, &index, n / 2, n, options.column) catch continue;
            defer c.deinit();
            sum +%= drain(&c, options.most);
        }
        // Only as far as it is quick: that many rows have to be read if there is no index.
        const from = @min(options.most, @as(u64, @intCast(group.num_rows)) / 2);
        var none: [256]u8 = undefined;
        var w: std.Io.Writer.Discarding = .init(&none);
        var r = parquet.Rows.initFrom(gpa, &file, g, null, from, options.column) catch continue;
        defer r.deinit();
        for (0..10) |_| if (!(r.next(&w.writer) catch break)) break;
    }
    return sum;
}

fn look(b: *const parquet.Bounds, node: parquet.Schema.Node) u64 {
    var sum: u64 = 0;
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer.Discarding = .init(&buffer);
    for ([_]?[]const u8{ b.min, b.max }) |v| if (v) |x| {
        sum +%= std.hash.Crc32.hash(x) +% @intFromBool(b.mayHold(x, x));
        parquet.value.writePlain(&w.writer, &node, x) catch {};
    };
    return sum;
}

fn drain(c: *parquet.Column, most: u64) u64 {
    var sum: u64 = 0;
    var n: u64 = 0;
    while (n < most) : (n += 1) {
        const batch = (c.next() catch break) orelse break;
        if (batch.def) |d| sum +%= std.hash.Crc32.hash(d);
        if (batch.rep) |d| sum +%= std.hash.Crc32.hash(d);
        switch (batch.values) {
            .byte_array, .fixed_len_byte_array => |v| for (v) |s| {
                // A long string can be there many times over.
                sum +%= std.hash.Crc32.hash(s[0..@min(s.len, 64)]);
                sum +%= std.hash.Crc32.hash(s[s.len -| 64..]);
            },
            inline else => |v| sum +%= std.hash.Crc32.hash(std.mem.sliceAsBytes(v)),
        }
    }
    return sum;
}

/// The same rows as a new file.
pub fn rewrite(gpa: std.mem.Allocator, bytes: []const u8, options: parquet.Writer.Options, column: parquet.Column.Options) ![]u8 {
    const source: parquet.Source = .memory(bytes);
    var file: parquet.File = try .open(gpa, &source, .{});
    defer file.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const each = try gpa.alloc(parquet.Writer.ColumnOptions, file.schema.leaves.len);
    defer gpa.free(each);
    for (each, file.schema.leaves) |*c, l| {
        c.* = options.column;
        if (!parquet.Writer.allowed(file.schema.nodes[l].type.?, c.encoding)) c.encoding = .auto;
    }
    var o = options;
    o.columns = each;
    var w: parquet.Writer = try .init(gpa, &out.writer, file.meta.schema, o);
    defer w.deinit();
    for (0..file.meta.row_groups.len) |g| {
        try w.appendGroup(&file, g, column);
        try w.endGroup();
    }
    try w.finish(file.meta.key_value_metadata);
    return out.toOwnedSlice();
}

/// The SHA-256 of all rows of a stream or file of Arrow, each with a newline.
pub fn arrowRows(gpa: std.mem.Allocator, bytes: []const u8, options: Options) ![Hash.digest_length]u8 {
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer.Hashing(Hash) = .init(&buffer);
    var left = options.most;
    var b = bytes;
    if (std.mem.startsWith(u8, bytes, "ARROW1")) {
        const source: parquet.Source = if (options.reader)
            .{ .size = b.len, .from = .{ .reader = .{ .context = @ptrCast(&b), .read = read } } }
        else
            .memory(b);
        var f: parquet.ipc.File = try .open(gpa, &source, .{ .body_max = 1 << 24, .dictionaries_max = 1 << 24 });
        defer f.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var checker: parquet.arrow.Checker = .{ .gpa = gpa };
        defer checker.deinit();
        for (0..f.batches.len) |i| {
            _ = arena.reset(.free_all);
            const batch = try f.batch(arena.allocator(), i);
            try arrowBatch(&out.writer, &checker, &batch, &left, options.row_max);
        }
    } else {
        var all: std.Io.Reader = .fixed(b);
        // One that has to be filled again and again.
        var few: [16]u8 = undefined;
        var limited = all.limited(.unlimited, &few);
        var s: parquet.ipc.Stream = try .init(gpa, if (options.reader) &limited.interface else &all, .{ .body_max = 1 << 24, .dictionaries_max = 1 << 24 });
        defer s.deinit();
        var checker: parquet.arrow.Checker = .{ .gpa = gpa };
        defer checker.deinit();
        while (try s.next()) |batch| try arrowBatch(&out.writer, &checker, &batch, &left, options.row_max);
    }
    try out.writer.flush();
    return out.hasher.finalResult();
}

fn arrowBatch(w: *std.Io.Writer, c: *parquet.arrow.Checker, b: *const parquet.arrow.Batch, left: *u64, row_max: usize) !void {
    const good = if (c.check(b)) |_| true else |e| if (e == error.OutOfMemory) return error.OutOfMemory else false;
    const n = @min(left.*, b.len);
    for (0..@intCast(n)) |i| {
        parquet.arrow.writeRow(w, b, i, .{ .row_max = row_max }) catch |e| return if (good and e == error.InvalidIndex) error.CheckerMissed else e;
        try w.writeByte('\n');
    }
    left.* -= n;
}

/// The same batches as a new stream or file.
pub fn arrowRewrite(gpa: std.mem.Allocator, bytes: []const u8, options: parquet.ipc.Writer.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    if (std.mem.startsWith(u8, bytes, "ARROW1")) {
        const source: parquet.Source = .memory(bytes);
        var f: parquet.ipc.File = try .open(gpa, &source, .{});
        defer f.deinit();
        var w: parquet.ipc.Writer = try .init(gpa, &out.writer, f.schema(), options);
        defer w.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (0..f.batches.len) |i| {
            _ = arena.reset(.free_all);
            const b = try f.batch(arena.allocator(), i);
            try w.batch(&b);
        }
        try w.finish();
    } else {
        var in: std.Io.Reader = .fixed(bytes);
        var s: parquet.ipc.Stream = try .init(gpa, &in, .{});
        defer s.deinit();
        var w: parquet.ipc.Writer = try .init(gpa, &out.writer, s.schema(), options);
        defer w.deinit();
        while (try s.next()) |b| try w.batch(&b);
        try w.finish();
    }
    return out.toOwnedSlice();
}

/// Break something. Most of a file is data, so half of the changes go to its last part.
pub fn damage(r: std.Random, b: []u8) []u8 {
    if (b.len == 0) return b;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        const from = if (r.boolean()) 0 else b.len -| 2000;
        const at = r.intRangeLessThan(usize, from, b.len);
        switch (r.uintLessThan(u8, 6)) {
            0 => b[at] = r.int(u8),
            1 => b[at] ^= @as(u8, 1) << r.int(u3),
            2 => b[at] = ([_]u8{ 0, 1, 0x7f, 0x80, 0xff, 0xfe })[r.uintLessThan(usize, 6)],
            3 => b[at] +%= 1,
            4 => b[at] -%= 1,
            else => {
                const n = @min(b.len - at, r.uintAtMost(usize, 8));
                const other = r.uintAtMost(usize, b.len - n);
                std.mem.copyForwards(u8, b[at..][0..n], b[other..][0..n]);
            },
        }
    }
    return b;
}
