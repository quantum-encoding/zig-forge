//! A Parquet file: its footer, and the way to its columns.

const std = @import("std");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const Schema = @import("Schema.zig");
const Source = @import("Source.zig");
const Column = @import("Column.zig");
const Bounds = @import("bounds.zig").Bounds;
const Bloom = @import("Bloom.zig");
const Pages = @import("Pages.zig");
const File = @This();

pub const OpenError = thrift.Error || Source.Error || Schema.Error || error{
    /// No "PAR1" at the beginning and the end.
    NotParquet,
    /// The footer is encrypted, or the column is.
    Encrypted,
    InvalidFooter,
    /// The footer is larger than `Options.footer_max`.
    FooterTooLarge,
};

pub const ColumnError = error{
    OutOfMemory,
    Encrypted,
    /// The metadata of the column does not fit the schema or the file.
    InvalidMetadata,
    /// The column is in another file.
    ExternalFile,
};

pub const Options = struct {
    /// Up to 33 times as much memory is taken for it.
    footer_max: usize = 64 << 20,
    /// Bytes of one part of a page index. Up to 33 times as much memory is taken for it.
    index_max: usize = 16 << 20,
};

arena: std.heap.ArenaAllocator,
gpa: std.mem.Allocator,
source: *const Source,
meta: format.FileMetaData,
schema: Schema,
/// Where the footer begins, before which everything else is.
end: u64,
index_max: usize,

/// `source` has to stay where it is until `deinit`.
pub fn open(gpa: std.mem.Allocator, source: *const Source, options: Options) OpenError!File {
    var head: [4]u8 = undefined;
    var tail: [8]u8 = undefined;
    if (source.size < 12) return error.NotParquet;
    try source.read(0, &head);
    try source.read(source.size - 8, &tail);
    if (std.mem.eql(u8, tail[4..], format.magic_encrypted) and std.mem.eql(u8, &head, format.magic_encrypted)) return error.Encrypted;
    if (!std.mem.eql(u8, tail[4..], format.magic) or !std.mem.eql(u8, &head, format.magic)) return error.NotParquet;
    const len = std.mem.readInt(u32, tail[0..4], .little);
    if (len > source.size - 12) return error.InvalidFooter;
    if (len > options.footer_max) return error.FooterTooLarge;
    const end = source.size - 8 - len;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const footer = try a.alloc(u8, len);
    try source.read(end, footer);
    var r: thrift.Reader = .{ .b = footer, .budget = 32 * footer.len + 4096 };
    // What follows the metadata in a file with a signed footer is the signature.
    const meta = r.decode(format.FileMetaData, a) catch |e| return if (e == error.Truncated) error.InvalidFooter else e;
    const schema: Schema = try .init(a, meta.schema);
    if (meta.num_rows < 0) return error.InvalidFooter;
    for (meta.row_groups) |*g| {
        if (g.columns.len != schema.leaves.len or g.num_rows < 0) return error.InvalidFooter;
    }
    return .{ .arena = arena, .gpa = gpa, .source = source, .meta = meta, .schema = schema, .end = end, .index_max = options.index_max };
}

pub fn deinit(f: *File) void {
    f.arena.deinit();
    f.* = undefined;
}

/// Read a column of a row group. Columns are independent of each other.
pub fn column(f: *const File, group: usize, leaf: usize, options: Column.Options) ColumnError!Column {
    return .init(f.gpa, f.source, try f.place(group, leaf), options);
}

/// The metadata of a column, checked for what the readers rely on.
pub fn chunk(f: *const File, group: usize, leaf: usize) ColumnError!*const format.ColumnMetaData {
    const c = &f.meta.row_groups[group].columns[leaf];
    if (c.crypto_metadata != null) return error.Encrypted;
    if (c.file_path) |p| if (p.len > 0) return error.ExternalFile;
    const m = if (c.meta_data) |*m| m else return error.InvalidMetadata;
    if (m.type != f.schema.nodes[f.schema.leaves[leaf]].type.?) return error.InvalidMetadata;
    return m;
}

/// What the footer says about the values of a column in a row group.
pub fn bounds(f: *const File, group: usize, leaf: usize) ColumnError!Bounds {
    const m = try f.chunk(group, leaf);
    const s = if (m.statistics) |*s| s else return .{};
    return .ofChunk(f.node(leaf), f.order(leaf), s, @intCast(@max(0, m.num_values)));
}

fn node(f: *const File, leaf: usize) *const Schema.Node {
    return &f.schema.nodes[f.schema.leaves[leaf]];
}

fn order(f: *const File, leaf: usize) ?format.ColumnOrder {
    const all = f.meta.column_orders orelse return null;
    return if (all.len == f.schema.leaves.len) all[leaf] else null;
}

/// The Bloom filter of a column in a row group, or null if it has none.
pub fn bloom(f: *const File, group: usize, leaf: usize) (ColumnError || Bloom.Error)!?Bloom {
    const m = try f.chunk(group, leaf);
    const offset = std.math.cast(u64, m.bloom_filter_offset orelse return null) orelse return error.InvalidBloomFilter;
    return try .open(f.source, offset, f.end);
}

/// The page index of a column in a row group, or null if it has none.
pub fn pages(f: *const File, group: usize, leaf: usize) (ColumnError || Pages.Error)!?Pages {
    const c = &f.meta.row_groups[group].columns[leaf];
    const p = try f.place(group, leaf);
    const locations = try f.part(c.offset_index_offset, c.offset_index_length) orelse return null;
    return try .init(f.gpa, f.source, .{
        .node = f.node(leaf),
        .column_order = f.order(leaf),
        .offset = p.offset,
        .end = p.end,
        .rows = p.rows,
        .values = p.values,
    }, locations, try f.part(c.column_index_offset, c.column_index_length), f.index_max);
}

fn part(f: *const File, offset: ?i64, len: ?i32) error{InvalidIndex}!?Pages.Part {
    const o = std.math.cast(u64, offset orelse return null) orelse return error.InvalidIndex;
    const n = std.math.cast(u32, len orelse return null) orelse return error.InvalidIndex;
    if (o > f.end or n > f.end - o) return error.InvalidIndex;
    return .{ .offset = o, .len = n };
}

/// Read only the data pages from `from` to before `to`, which are not empty and in `index`,
/// the index of this very column.
pub fn columnPages(f: *const File, group: usize, leaf: usize, index: *const Pages, from: usize, to: usize, options: Column.Options) ColumnError!Column {
    std.debug.assert(from < to and to <= index.pages.len);
    var p = try f.place(group, leaf);
    const last = &index.pages[to - 1];
    p.jump = .{ .from = index.pages[0].offset, .to = index.pages[from].offset };
    p.end = last.offset + last.size;
    p.rows = last.first_row + last.rows - index.pages[from].first_row;
    return .init(f.gpa, f.source, p, options);
}

fn place(f: *const File, group: usize, leaf: usize) ColumnError!Column.Place {
    const m = try f.chunk(group, leaf);
    const n = &f.schema.nodes[f.schema.leaves[leaf]];
    var offset = m.data_page_offset;
    // Some writers say 0 where they mean that there is none.
    if (m.dictionary_page_offset) |d| if (d > 0 and d < offset) {
        offset = d;
    };
    if (m.num_values < 0 or m.total_compressed_size < 0) return error.InvalidMetadata;
    const rows: u64 = @intCast(f.meta.row_groups[group].num_rows);
    const values: u64 = @intCast(m.num_values);
    if (n.rep == 0 and values != rows or values < rows) return error.InvalidMetadata;
    const empty = values == 0;
    if (!empty and (offset < 4 or offset >= f.end)) return error.InvalidMetadata;
    const from: u64 = if (empty) 0 else @intCast(offset);
    const size: u64 = if (empty) 0 else @intCast(m.total_compressed_size);
    if (size > f.end - from) return error.InvalidMetadata;
    // parquet-mr before 1.2.9 left the header of the dictionary page out of the size
    // (PARQUET-816). It is never this long.
    const more: u64 = if (!empty and shortened(f.meta.created_by orelse "")) 100 else 0;
    return .{
        .type = m.type,
        .length = n.length,
        .def = n.def,
        .rep = n.rep,
        .codec = m.codec,
        .offset = from,
        .end = @min(from + size + more, f.end),
        .values = values,
        .rows = rows,
    };
}

fn shortened(created_by: []const u8) bool {
    const name = "parquet-mr";
    if (!std.mem.startsWith(u8, created_by, name)) return false;
    var rest = created_by[name.len..];
    if (!std.mem.startsWith(u8, rest, " version ")) return true;
    rest = rest[" version ".len..];
    var version: [3]u32 = .{ 0, 0, 0 };
    var parts = std.mem.splitScalar(u8, rest[0 .. std.mem.indexOfNone(u8, rest, "0123456789.") orelse rest.len], '.');
    for (&version) |*v| v.* = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    return std.mem.order(u32, &version, &.{ 1, 2, 9 }) == .lt;
}

test shortened {
    try std.testing.expect(shortened("parquet-mr"));
    try std.testing.expect(shortened("parquet-mr version 1.2.8 (build abc)"));
    try std.testing.expect(!shortened("parquet-mr version 1.2.9"));
    try std.testing.expect(!shortened("parquet-mr version 1.12.0-SNAPSHOT"));
    try std.testing.expect(!shortened("parquet-cpp version 1.2.0"));
}

test "indexes that are not in the file" {
    var f: File = undefined;
    f.end = 100;
    try std.testing.expectEqual(null, try f.part(null, 5));
    try std.testing.expectEqual(null, try f.part(4, null));
    try std.testing.expectEqual(Pages.Part{ .offset = 90, .len = 10 }, (try f.part(90, 10)).?);
    for ([_]i64{ 91, 101, -1, std.math.maxInt(i64) }) |o| try std.testing.expectError(error.InvalidIndex, f.part(o, 10));
    try std.testing.expectError(error.InvalidIndex, f.part(4, -1));
}
