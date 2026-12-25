//! The page index of a column chunk: where its data pages are, which rows they begin with, and
//! what is known of their values.

const std = @import("std");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const Schema = @import("Schema.zig");
const Source = @import("Source.zig");
const Bounds = @import("bounds.zig").Bounds;
const Pages = @This();

pub const Error = Source.Error || error{
    OutOfMemory,
    /// The index makes no sense, or does not fit its column.
    InvalidIndex,
    /// It is larger than `Options.index_max`.
    IndexTooLarge,
};

pub const Page = struct {
    offset: u64,
    /// With its header.
    size: u32,
    first_row: u64,
    rows: u64,
    /// Whether there are certainly nulls only.
    empty: bool = false,
    bounds: Bounds = .{},
};

pub const Order = enum { unordered, ascending, descending };

arena: std.heap.ArenaAllocator,
/// Ordered by their rows, and by where they are. All rows of the row group are in them.
pages: []const Page,
/// Of `Page.bounds`, as the file says.
order: Order = .unordered,

pub const Part = struct { offset: u64, len: u32 };

/// What the index is about.
pub const Of = struct {
    node: *const Schema.Node,
    column_order: ?format.ColumnOrder,
    /// The column chunk.
    offset: u64,
    end: u64,
    rows: u64,
    values: u64,
};

pub fn init(gpa: std.mem.Allocator, source: *const Source, of: Of, locations: Part, values: ?Part, max: usize) Error!Pages {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const all = (try read(format.OffsetIndex, a, source, locations, max)).page_locations;
    const pages = try a.alloc(Page, all.len);
    var at = of.offset;
    for (pages, all, 0..) |*p, l, i| {
        const offset = std.math.cast(u64, l.offset) orelse return error.InvalidIndex;
        const size = std.math.cast(u32, l.compressed_page_size) orelse return error.InvalidIndex;
        const row = std.math.cast(u64, l.first_row_index) orelse return error.InvalidIndex;
        const row_end = if (i + 1 < all.len) std.math.cast(u64, all[i + 1].first_row_index) orelse return error.InvalidIndex else of.rows;
        if (offset < at or offset > of.end or size > of.end - offset) return error.InvalidIndex;
        if (i == 0 and row != 0 or row >= row_end or row_end > of.rows) return error.InvalidIndex;
        at = offset + size;
        p.* = .{ .offset = offset, .size = size, .first_row = row, .rows = row_end - row };
    }
    if (all.len == 0 and of.rows > 0) return error.InvalidIndex;
    var result: Pages = .{ .arena = undefined, .pages = pages };
    if (values) |part| {
        const c = try read(format.ColumnIndex, a, source, part, max);
        const n = pages.len;
        if (c.null_pages.len != n or c.min_values.len != n or c.max_values.len != n) return error.InvalidIndex;
        for ([_]?[]const i64{ c.null_counts, c.nan_counts }) |l| if (l) |x| if (x.len != n) return error.InvalidIndex;
        for (pages, 0..) |*p, i| {
            if (!c.null_pages[i]) p.bounds = .of(of.node, of.column_order, c.min_values[i], c.max_values[i]);
            if (c.null_counts) |l| p.bounds.nulls = Bounds.known(l[i], of.values);
            // parquet-mr says so of all pages, too, if it was not told anything about them:
            // of columns that have no nulls, and with -1 for their number.
            p.empty = c.null_pages[i] and of.node.def > 0 and (c.null_counts == null or p.bounds.nulls != null) and
                (of.node.rep > 0 or p.bounds.nulls == null or p.bounds.nulls == p.rows);
            if (c.nan_counts) |l| if (p.bounds.order) |o| if (o.isFloat()) {
                p.bounds.nans = Bounds.known(l[i], of.values);
            };
        }
        result.order = switch (c.boundary_order) {
            .ascending => .ascending,
            .descending => .descending,
            else => .unordered,
        };
    }
    result.arena = arena;
    return result;
}

pub fn deinit(p: *Pages) void {
    p.arena.deinit();
    p.* = undefined;
}

fn read(comptime T: type, arena: std.mem.Allocator, source: *const Source, part: Part, max: usize) Error!T {
    if (part.len > max) return error.IndexTooLarge;
    const b = try arena.alloc(u8, part.len);
    try source.read(part.offset, b);
    // A page takes two bytes or more here, and up to 48 in memory.
    var r: thrift.Reader = .{ .b = b, .budget = 32 * b.len };
    return r.decode(T, arena) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidIndex,
    };
}

/// The page that has this row.
pub fn find(p: *const Pages, row: u64) ?usize {
    const i = std.sort.partitionPoint(Page, p.pages, row, struct {
        fn before(r: u64, x: Page) bool {
            return x.first_row <= r;
        }
    }.before);
    if (i == 0) return null;
    const x = &p.pages[i - 1];
    return if (row - x.first_row < x.rows) i - 1 else null;
}

/// Whether page `i` may have a value from `low` to `high`; see `Bounds.mayHold`.
pub fn mayHold(p: *const Pages, i: usize, low: ?[]const u8, high: ?[]const u8) bool {
    return !p.pages[i].empty and p.pages[i].bounds.mayHold(low, high);
}

const TestIndex = struct {
    /// Bytes of an OffsetIndex and a ColumnIndex.
    offsets: []const u8,
    columns: []const u8,
    node: Schema.Node = .{ .name = "x", .repetition = .optional, .type = .byte_array, .length = 0, .logical = .string, .field_id = null, .parent = 0, .end = 2, .first_leaf = 0, .end_leaf = 1, .def = 1, .rep = 0 },
    max: usize = 100,

    fn open(t: TestIndex) Error!Pages {
        var b: [200]u8 = undefined;
        @memcpy(b[100..][0..t.offsets.len], t.offsets);
        @memcpy(b[150..][0..t.columns.len], t.columns);
        const source: Source = .memory(&b);
        // A chunk from 4 to 90, with 10 rows.
        return .init(std.testing.allocator, &source, .{ .node = &t.node, .column_order = .type_defined, .offset = 4, .end = 90, .rows = 10, .values = 10 }, .{ .offset = 100, .len = @intCast(t.offsets.len) }, .{ .offset = 150, .len = @intCast(t.columns.len) }, t.max);
    }
};

test "an index by hand" {
    // Two pages: 40 bytes at 10 from row 0, 20 bytes at 50 from row 7.
    const offsets = [_]u8{ 0x19, 0x2c, 0x16, 20, 0x15, 80, 0x16, 0, 0, 0x16, 100, 0x15, 40, 0x16, 14, 0, 0 };
    // The first has "b" to "d", the second only nulls, three.
    const columns = [_]u8{ 0x19, 0x21, 2, 1, 0x19, 0x28, 1, 'b', 0, 0x19, 0x28, 1, 'd', 0, 0x15, 2, 0x19, 0x26, 2, 6, 0 };
    const good: TestIndex = .{ .offsets = &offsets, .columns = &columns };
    var p = try good.open();
    defer p.deinit();
    try std.testing.expectEqual(2, p.pages.len);
    try std.testing.expectEqual(.ascending, p.order);
    try std.testing.expectEqual(7, p.pages[0].rows);
    try std.testing.expectEqual(3, p.pages[1].rows);
    try std.testing.expect(p.mayHold(0, "c", "c") and !p.mayHold(0, "e", null) and !p.mayHold(0, null, "a"));
    try std.testing.expect(!p.mayHold(1, null, null));
    for ([_]?usize{ 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, null, null }, 0..) |want, row| try std.testing.expectEqual(want, p.find(row));

    // The second page is not taken to be empty: with an unknown or another number of nulls, or
    // where there can be none.
    for ([_]u8{ 1, 4, 22 }) |nulls| {
        var c = columns;
        c[c.len - 2] = nulls;
        var x = try (TestIndex{ .offsets = &offsets, .columns = &c }).open();
        defer x.deinit();
        try std.testing.expect(x.mayHold(1, "a", null));
    }
    var required = good;
    required.node.def = 0;
    var x = try required.open();
    defer x.deinit();
    try std.testing.expect(x.mayHold(1, "a", null));

    try std.testing.expectError(error.IndexTooLarge, (TestIndex{ .offsets = &offsets, .columns = &columns, .max = columns.len - 1 }).open());
    const Change = struct { usize, u8 };
    // An offset before the chunk or in the page before, a page that is longer than the chunk or
    // has a negative size, rows that do not begin with 0, do not grow, or are more than there are.
    for ([_]Change{ .{ 3, 6 }, .{ 10, 98 }, .{ 12, 82 }, .{ 12, 1 }, .{ 7, 2 }, .{ 14, 0 }, .{ 14, 1 }, .{ 14, 20 }, .{ 14, 22 }, .{ 3, 1 }, .{ 1, 0x2d } }) |c| {
        var b = offsets;
        b[c[0]] = c[1];
        try std.testing.expectError(error.InvalidIndex, (TestIndex{ .offsets = &b, .columns = &columns }).open());
    }
    // Lists of another length: pages, least and greatest values, nulls.
    const short = [_][]const u8{
        &.{ 0x19, 0x11, 1, 0x19, 0x28, 0, 0, 0x19, 0x28, 0, 0, 0x15, 0, 0 },
        &.{ 0x19, 0x21, 1, 1, 0x19, 0x18, 0, 0x19, 0x28, 0, 0, 0x15, 0, 0 },
        &.{ 0x19, 0x21, 1, 1, 0x19, 0x28, 0, 0, 0x19, 0x18, 0, 0x15, 0, 0 },
        &.{ 0x19, 0x21, 1, 1, 0x19, 0x28, 0, 0, 0x19, 0x28, 0, 0, 0x15, 0, 0x19, 0x16, 0, 0 },
        &.{ 0x19, 0x21, 1, 1, 0x19, 0x28, 0, 0, 0x19, 0x28, 0, 0, 0x15, 0, 0x49, 0x16, 0, 0 },
    };
    for (short) |c| try std.testing.expectError(error.InvalidIndex, (TestIndex{ .offsets = &offsets, .columns = c }).open());
    // Rows, but no pages.
    try std.testing.expectError(error.InvalidIndex, (TestIndex{ .offsets = &.{ 0x19, 0x0c, 0 }, .columns = &.{ 0x19, 0x01, 0x19, 0x08, 0x19, 0x08, 0x15, 0, 0 } }).open());
}
