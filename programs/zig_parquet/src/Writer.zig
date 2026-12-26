//! Writes Parquet files. Columns are appended in batches, like those that `Column` gives, in
//! any order; each row group is kept in memory, encoded and compressed, until it ends. After an
//! error there is no file: all that is left to do is `deinit`.

const std = @import("std");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const bits = @import("bits.zig");
const encode = @import("encode.zig");
const Schema = @import("Schema.zig");
const Column = @import("Column.zig");
const File = @import("File.zig");
const Bloom = @import("Bloom.zig");
const Order = @import("bounds.zig").Order;
const Compressor = @import("compress.zig").Compressor;
const Writer = @This();

const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);

pub const Error = std.Io.Writer.Error || error{
    OutOfMemory,
    InvalidSchema,
    /// Levels or values that do not fit the column or each other.
    InvalidBatch,
    /// Columns of a row group with different numbers of rows.
    RowsDisagree,
    /// A page has more bytes than its header can say. One row alone can be too large.
    PageTooLarge,
    UnsupportedCodec,
    /// Also one that is not for the type of the column.
    UnsupportedEncoding,
};

pub const Encoding = enum {
    /// A dictionary as long as it is smaller than the values, and then `plain`.
    auto,
    plain,
    /// Of booleans.
    rle,
    delta_binary_packed,
    delta_length_byte_array,
    delta_byte_array,
    byte_stream_split,
};

pub const ColumnOptions = struct {
    encoding: Encoding = .auto,
    codec: format.Codec = .zstd,
    /// Write a Bloom filter for about so many different values in a row group. One of a
    /// hundred values that are not there will seem to be.
    bloom: ?u32 = null,
};

pub const Options = struct {
    /// For all columns, or `columns` for each of them.
    column: ColumnOptions = .{},
    columns: ?[]const ColumnOptions = null,
    /// Of Zstandard or gzip.
    level: i32 = 3,
    page_version: enum { v1, v2 } = .v1,
    /// A page ends after a row with which it has so many bytes, not encoded, or rows.
    page_size: usize = 1 << 20,
    page_rows: u32 = 20_000,
    dictionary_max: usize = 1 << 20,
    checksums: bool = true,
    /// Page indexes. Without them, only whole row groups can be left out.
    index: bool = true,
    /// Bounds that are longer are cut off.
    bound_max: usize = 64,
    created_by: []const u8 = "zig-parquet version 0.1.0 (build 0)",
};

gpa: Allocator,
arena: std.heap.ArenaAllocator,
out: *std.Io.Writer,
/// Bytes written.
at: u64 = 0,
options: Options,
schema: Schema,
elements: []const format.SchemaElement,
chunks: []Chunk,
groups: std.ArrayList(format.RowGroup) = .empty,
indexes: std.ArrayList(Index) = .empty,
rows: u64 = 0,
compressor: Compressor,
/// Room for a page.
body: List = .empty,
small: List = .empty,
header: List = .empty,

const Index = struct { chunk: *format.ColumnChunk, column: ?format.ColumnIndex, offset: format.OffsetIndex };

/// `elements` are the schema, depth first, the root first. Names have to live as long as the
/// writer. Whoever gives only `logical_type` gets the older `converted_type` with it.
pub fn init(gpa: Allocator, out: *std.Io.Writer, elements: []const format.SchemaElement, options: Options) Error!Writer {
    std.debug.assert(options.page_rows > 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const all = try a.dupe(format.SchemaElement, elements);
    for (all) |*e| legacy(e);
    const schema: Schema = try .init(a, all);
    if (options.columns) |c| if (c.len != schema.leaves.len) return error.InvalidSchema;
    const chunks = try a.alloc(Chunk, schema.leaves.len);
    for (chunks, schema.leaves, 0..) |*c, l, i| {
        const node = &schema.nodes[l];
        const o = if (options.columns) |x| x[i] else options.column;
        if (!Compressor.supports(o.codec)) return error.UnsupportedCodec;
        if (!allowed(node.type.?, o.encoding)) return error.UnsupportedEncoding;
        const path = try a.alloc([]const u8, node_depth: {
            var n: usize = 0;
            var x = l;
            while (x != 0) : (x = schema.nodes[x].parent) n += 1;
            break :node_depth n;
        });
        var x = l;
        var k = path.len;
        while (x != 0) : (x = schema.nodes[x].parent) {
            k -= 1;
            path[k] = schema.nodes[x].name;
        }
        c.* = .{ .node = node, .path = path, .options = o, .order = Order.of(node, .type_defined) };
        c.reset(gpa);
    }
    try out.writeAll(format.magic);
    return .{ .gpa = gpa, .arena = arena, .out = out, .at = 4, .options = options, .schema = schema, .elements = all, .chunks = chunks, .compressor = .{ .gpa = gpa, .level = options.level } };
}

pub fn deinit(w: *Writer) void {
    for (w.chunks) |*c| c.deinit(w.gpa);
    w.compressor.deinit();
    w.body.deinit(w.gpa);
    w.small.deinit(w.gpa);
    w.header.deinit(w.gpa);
    w.arena.deinit();
    w.* = undefined;
}

/// Whether a column of this type can have the encoding.
pub fn allowed(t: format.Type, e: Encoding) bool {
    return switch (e) {
        .auto, .plain => true,
        .rle => t == .boolean,
        .delta_binary_packed => t == .int32 or t == .int64,
        .delta_length_byte_array => t == .byte_array,
        .delta_byte_array => t == .byte_array or t == .fixed_len_byte_array,
        .byte_stream_split => switch (t) {
            .int32, .int64, .float, .double, .fixed_len_byte_array => true,
            else => false,
        },
    };
}

/// What readers know that are older than logical types.
fn legacy(e: *format.SchemaElement) void {
    const l = e.logical_type orelse return;
    if (e.converted_type != null) return;
    e.converted_type = switch (l) {
        .string => .utf8,
        .map => .map,
        .list, .finite_vector => .list,
        .@"enum" => .@"enum",
        .decimal => |d| decimal: {
            e.precision = d.precision;
            e.scale = d.scale;
            break :decimal .decimal;
        },
        .date => .date,
        // LogicalTypes.md: only for what is in UTC.
        .time => |t| if (!t.utc) null else switch (t.unit) {
            .millis => .time_millis,
            .micros => .time_micros,
            else => null,
        },
        .timestamp => |t| if (!t.utc or e.type != .int64) null else switch (t.unit) {
            .millis => .timestamp_millis,
            .micros => .timestamp_micros,
            else => null,
        },
        .integer => |i| switch (i.bits) {
            8 => if (i.signed) .int_8 else .uint_8,
            16 => if (i.signed) .int_16 else .uint_16,
            32 => if (i.signed) .int_32 else .uint_32,
            64 => if (i.signed) .int_64 else .uint_64,
            else => null,
        },
        .json => .json,
        .bson => .bson,
        else => null,
    };
}

/// Append entries to a column of the current row group. That the levels of columns in the same
/// group of the schema agree is not checked.
pub fn append(w: *Writer, leaf: usize, b: Column.Batch) Error!void {
    const c = &w.chunks[leaf];
    try c.check(&b);
    var e: usize = 0;
    var v: usize = 0;
    while (e < b.len) {
        if ((b.rep == null or b.rep.?[e] == 0) and (c.size >= w.options.page_size or c.page_rows >= w.options.page_rows)) try w.flush(c);
        const part = c.cut(&b, e, v, &w.options);
        try c.add(w, &b, e, v, part);
        e += part.entries;
        v += part.values;
    }
}

/// Append all rows of a row group of a file whose columns have the same types and levels.
pub fn appendGroup(w: *Writer, file: *const File, group: usize, options: Column.Options) (Error || File.ColumnError || Column.Error)!void {
    if (file.schema.leaves.len != w.chunks.len) return error.InvalidSchema;
    for (0..w.chunks.len) |l| {
        var c = try file.column(group, l, options);
        defer c.deinit();
        while (try c.next()) |b| try w.append(l, b);
    }
}

const Part = struct { entries: usize, values: usize, rows: u32 };

const Bound = struct {
    low: List = .empty,
    high: List = .empty,
    known: bool = false,

    fn deinit(b: *Bound, gpa: Allocator) void {
        b.low.deinit(gpa);
        b.high.deinit(gpa);
    }

    fn widen(b: *Bound, gpa: Allocator, o: Order, low: []const u8, high: []const u8) !void {
        if (!b.known or o.compare(low, b.low.items) == .lt) try set(gpa, &b.low, low);
        if (!b.known or o.compare(high, b.high.items) == .gt) try set(gpa, &b.high, high);
        b.known = true;
    }

    fn set(gpa: Allocator, to: *List, v: []const u8) !void {
        to.clearRetainingCapacity();
        try to.appendSlice(gpa, v);
    }
};

/// A column chunk on its way.
const Chunk = struct {
    node: *const Schema.Node,
    path: []const []const u8,
    options: ColumnOptions,
    order: ?Order,

    // The page.
    def: List = .empty,
    rep: List = .empty,
    /// Values one after the other, and the lengths of strings. A boolean takes a byte.
    plain: List = .empty,
    lengths: std.ArrayList(u32) = .empty,
    /// The same as numbers of values in the dictionary, while there is one.
    index: std.ArrayList(u32) = .empty,
    entries: u32 = 0,
    values: u32 = 0,
    page_rows: u32 = 0,
    nans: u64 = 0,
    /// Of the values, in PLAIN.
    size: usize = 0,
    bound: Bound = .{},

    // The chunk.
    dictionary: ?Dictionary = null,
    /// One that is written, but not used any more.
    closed: ?Dictionary = null,
    /// Pages that need one of them.
    dictionary_pages: i32 = 0,
    other_pages: i32 = 0,
    pages: List = .empty,
    /// With headers, before compression.
    uncompressed: u64 = 0,
    all_entries: u64 = 0,
    all_rows: u64 = 0,
    all_nulls: u64 = 0,
    all_nans: u64 = 0,
    all: Bound = .{},
    locations: std.ArrayList(format.PageLocation) = .empty,
    about: std.ArrayList(About) = .empty,
    bloom: []align(16) u8 = &.{},

    /// For the index. The bounds are in the writer's arena.
    const About = struct { low: ?[]const u8, high: ?[]const u8, nulls: u64, nans: u64, empty: bool };

    fn deinit(c: *Chunk, gpa: Allocator) void {
        inline for (.{ "def", "rep", "plain", "lengths", "index", "bound", "pages", "all", "locations", "about" }) |f| @field(c, f).deinit(gpa);
        if (c.dictionary) |*d| d.deinit(gpa);
        if (c.closed) |*d| d.deinit(gpa);
        gpa.free(c.bloom);
    }

    /// Begin a new chunk.
    fn reset(c: *Chunk, gpa: Allocator) void {
        if (c.dictionary) |*d| d.deinit(gpa);
        const t = c.node.type.?;
        c.dictionary = if (c.options.encoding == .auto and t != .boolean) .{ .width = if (t == .byte_array) 0 else c.width() } else null;
        inline for (.{ "pages", "locations", "about" }) |f| @field(c, f).clearRetainingCapacity();
        inline for (.{ "dictionary_pages", "other_pages", "uncompressed", "all_entries", "all_rows", "all_nulls", "all_nans" }) |f| @field(c, f) = 0;
        c.all.known = false;
        @memset(c.bloom, 0);
    }

    /// Bytes of a value, but 1 for strings.
    fn width(c: *const Chunk) usize {
        return switch (c.node.type.?) {
            .int32, .float => 4,
            .int64, .double => 8,
            .int96 => 12,
            .fixed_len_byte_array => c.node.length,
            else => 1,
        };
    }

    fn check(c: *const Chunk, b: *const Column.Batch) Error!void {
        const n = c.node;
        var present = b.len;
        if ((b.def == null) != (n.def == 0) or (b.rep == null) != (n.rep == 0)) return error.InvalidBatch;
        if (b.def) |d| {
            if (d.len != b.len) return error.InvalidBatch;
            present = 0;
            for (d) |x| {
                if (x > n.def) return error.InvalidBatch;
                present += @intFromBool(x == n.def);
            }
        }
        if (b.rep) |r| {
            if (r.len != b.len) return error.InvalidBatch;
            for (r) |x| if (x > n.rep) return error.InvalidBatch;
            if (b.len > 0 and r[0] != 0 and c.all_entries + c.entries == 0) return error.InvalidBatch;
        }
        if (b.values != n.type.? or b.values.len() != present) return error.InvalidBatch;
        switch (b.values) {
            .byte_array => |v| for (v) |x| if (x.len > std.math.maxInt(i32)) return error.PageTooLarge,
            .fixed_len_byte_array => |v| for (v) |x| if (x.len != n.length) return error.InvalidBatch,
            else => {},
        }
    }

    /// How much of the batch goes into the page before it has to be asked again whether the
    /// page is full. The first entry always does.
    fn cut(c: *const Chunk, b: *const Column.Batch, e: usize, v: usize, o: *const Options) Part {
        const rows_left = @max(1, o.page_rows -| c.page_rows);
        const strings: ?[]const []const u8 = switch (b.values) {
            .byte_array => |x| x,
            else => null,
        };
        if (b.rep == null and strings == null) {
            const most = @max(1, (o.page_size -| c.size) / c.width());
            const n = @min(b.len - e, rows_left, most);
            const values = if (b.def) |d| std.mem.countScalar(u8, d[e..][0..n], c.node.def) else n;
            return .{ .entries = n, .values = values, .rows = @intCast(n) };
        }
        var p: Part = .{ .entries = 0, .values = 0, .rows = 0 };
        var size = c.size;
        while (e + p.entries < b.len) : (p.entries += 1) {
            const i = e + p.entries;
            if (b.rep == null or b.rep.?[i] == 0) {
                if (p.entries > 0 and (p.rows == rows_left or size >= o.page_size)) break;
                p.rows += 1;
            }
            if (b.def == null or b.def.?[i] == c.node.def) {
                size += if (strings) |s| s[v + p.values].len + 4 else c.width();
                p.values += 1;
            }
        }
        return p;
    }

    fn add(c: *Chunk, w: *Writer, b: *const Column.Batch, e: usize, v: usize, p: Part) Error!void {
        const gpa = w.gpa;
        if (p.entries > std.math.maxInt(i32) - c.entries) return error.PageTooLarge;
        if (b.def) |d| try c.def.appendSlice(gpa, d[e..][0..p.entries]);
        if (b.rep) |r| try c.rep.appendSlice(gpa, r[e..][0..p.entries]);
        c.entries += @intCast(p.entries);
        c.values += @intCast(p.values);
        c.page_rows += p.rows;
        if (p.values == 0) return;
        switch (b.values) {
            inline else => |all, t| {
                const values = all[v..][0..p.values];
                try c.measure(gpa, t, values);
                if (c.options.bloom) |n| if (c.bloom.len == 0) {
                    c.bloom = try Bloom.create(gpa, n);
                };
                const strings = t == .byte_array or t == .fixed_len_byte_array;
                var done: usize = 0;
                if (c.dictionary) |*d| {
                    try c.index.ensureUnusedCapacity(gpa, values.len);
                    for (values) |*x| {
                        const raw = if (strings) x.* else std.mem.asBytes(x);
                        const before = d.count;
                        const i = try d.put(gpa, raw, w.options.dictionary_max) orelse break;
                        if (c.bloom.len > 0 and i == before) c.mark(raw);
                        try c.index.append(gpa, i);
                        c.size += raw.len + if (t == .byte_array) 4 else 0;
                        done += 1;
                    }
                    if (done < values.len) try c.spell(gpa);
                }
                const rest = values[done..];
                if (rest.len == 0) return;
                if (c.bloom.len > 0) for (rest) |*x| c.mark(if (strings) x.* else std.mem.asBytes(x));
                if (strings) {
                    for (rest) |x| {
                        try c.plain.appendSlice(gpa, x);
                        if (t == .byte_array) try c.lengths.append(gpa, @intCast(x.len));
                        c.size += x.len + if (t == .byte_array) 4 else 0;
                    }
                } else {
                    try c.plain.appendSlice(gpa, std.mem.sliceAsBytes(rest));
                    c.size += rest.len * @sizeOf(@TypeOf(rest[0]));
                }
            },
        }
    }

    /// Put a value into the Bloom filter. Zeros go in with both signs, because they are equal,
    /// but not their hashes.
    fn mark(c: *const Chunk, v: []const u8) void {
        Bloom.insert(c.bloom, Bloom.hash(v));
        if (!zero(c, v)) return;
        var other: [8]u8 = undefined;
        @memcpy(other[0..v.len], v);
        other[v.len - 1] ^= 0x80;
        Bloom.insert(c.bloom, Bloom.hash(other[0..v.len]));
    }

    /// Do without the dictionary from this page on.
    fn spell(c: *Chunk, gpa: Allocator) Error!void {
        const d = &c.dictionary.?;
        for (c.index.items) |i| {
            const v = d.get(i);
            try c.plain.appendSlice(gpa, v);
            if (d.width == 0) try c.lengths.append(gpa, @intCast(v.len));
        }
        c.index.clearRetainingCapacity();
        if (c.dictionary_pages > 0) {
            // Its values have to be written. No more of them will be looked up.
            gpa.free(d.table);
            d.table = &.{};
            c.closed = c.dictionary;
        } else d.deinit(gpa);
        c.dictionary = null;
    }

    /// Find the least and the greatest of the values, and NaN.
    fn measure(c: *Chunk, gpa: Allocator, comptime t: format.Type, values: anytype) Error!void {
        const o = c.order orelse return;
        switch (t) {
            .int32 => return if (o == .uint32) c.range(gpa, o, u32, @ptrCast(values)) else c.range(gpa, o, i32, values),
            .int64 => return if (o == .uint64) c.range(gpa, o, u64, @ptrCast(values)) else c.range(gpa, o, i64, values),
            .boolean => return c.range(gpa, o, u8, @ptrCast(values)),
            .float => return c.range(gpa, o, f32, values),
            .double => return c.range(gpa, o, f64, values),
            .byte_array, .fixed_len_byte_array => {
                var low: ?[]const u8 = null;
                var high: []const u8 = undefined;
                for (values) |raw| {
                    // No bytes are read as the decimal 0, and are no bound.
                    const v = if (o == .decimal and raw.len == 0) "\x00" else raw;
                    if (o == .float16 and o.isNan(v)) {
                        c.nans += 1;
                        continue;
                    }
                    if (low == null) {
                        low = v;
                        high = v;
                    } else if (o.compare(v, low.?) == .lt) {
                        low = v;
                    } else if (o.compare(v, high) == .gt) high = v;
                }
                if (low) |l| try c.bound.widen(gpa, o, l, high);
            },
            else => {},
        }
    }

    fn range(c: *Chunk, gpa: Allocator, o: Order, comptime T: type, values: []const T) Error!void {
        var i: usize = 0;
        const float = @typeInfo(T) == .float;
        if (float) while (i < values.len and std.math.isNan(values[i])) : (i += 1) {
            c.nans += 1;
        };
        if (i == values.len) return;
        var low = values[i];
        var high = low;
        for (values[i..]) |v| {
            if (float) c.nans += @intFromBool(std.math.isNan(v));
            low = if (v < low) v else low;
            high = if (v > high) v else high;
        }
        try c.bound.widen(gpa, o, std.mem.asBytes(&low), std.mem.asBytes(&high));
    }
};

/// Different values, each with its number.
const Dictionary = struct {
    /// Of each value, or 0 for strings.
    width: usize,
    bytes: List = .empty,
    ends: std.ArrayList(usize) = .empty,
    count: u32 = 0,
    /// Numbers plus one, by hash; as many as a power of two.
    table: []u32 = &.{},

    /// A value that is farther from its place in the table than this ends the dictionary, so
    /// that no choice of values can make it slow.
    const far = 128;

    fn deinit(d: *Dictionary, gpa: Allocator) void {
        d.bytes.deinit(gpa);
        d.ends.deinit(gpa);
        gpa.free(d.table);
    }

    fn get(d: *const Dictionary, i: u32) []const u8 {
        if (d.width > 0) return d.bytes.items[i * d.width ..][0..d.width];
        return d.bytes.items[if (i == 0) 0 else d.ends.items[i - 1]..d.ends.items[i]];
    }

    /// In PLAIN.
    fn size(d: *const Dictionary) usize {
        return d.bytes.items.len + 4 * d.ends.items.len;
    }

    /// The number of a value, new or not. Null if there is no more room.
    fn put(d: *Dictionary, gpa: Allocator, v: []const u8, max: usize) error{OutOfMemory}!?u32 {
        if (d.table.len == 0) {
            d.table = try gpa.alloc(u32, 1024);
            @memset(d.table, 0);
        }
        var at: usize = @truncate(std.hash.Wyhash.hash(0, v));
        for (0..far) |_| {
            at &= d.table.len - 1;
            const x = d.table[at];
            if (x == 0) {
                if (d.size() + v.len + 4 > max) return null;
                if (2 * @as(usize, d.count) >= d.table.len) {
                    if (!try d.grow(gpa)) return null;
                    return d.put(gpa, v, max);
                }
                try d.bytes.appendSlice(gpa, v);
                if (d.width == 0) try d.ends.append(gpa, d.bytes.items.len);
                d.count += 1;
                d.table[at] = d.count;
                return d.count - 1;
            }
            if (std.mem.eql(u8, d.get(x - 1), v)) return x - 1;
            at += 1;
        }
        return null;
    }

    fn grow(d: *Dictionary, gpa: Allocator) error{OutOfMemory}!bool {
        const table = try gpa.alloc(u32, d.table.len * 2);
        @memset(table, 0);
        gpa.free(d.table);
        d.table = table;
        next: for (0..d.count) |i| {
            var at: usize = @truncate(std.hash.Wyhash.hash(0, d.get(@intCast(i))));
            for (0..far) |_| {
                at &= table.len - 1;
                if (table[at] == 0) {
                    table[at] = @intCast(i + 1);
                    continue :next;
                }
                at += 1;
            }
            return false;
        }
        return true;
    }
};

fn sized(n: usize) error{PageTooLarge}!i32 {
    return std.math.cast(i32, n) orelse error.PageTooLarge;
}

/// End the page.
fn flush(w: *Writer, c: *Chunk) Error!void {
    if (c.entries == 0) return;
    const gpa = w.gpa;
    if (c.dictionary) |*d| {
        // Before the first page it can still be left out.
        const index_size = bits.size(c.index.items.len, encode.widthOf(d.count -| 1));
        if (c.dictionary_pages == 0 and c.values > 0 and d.size() + index_size >= c.size) try c.spell(gpa);
    }
    const body = &w.body;
    body.clearRetainingCapacity();
    const v2 = w.options.page_version == .v2;
    var level_bytes: [2]usize = .{ 0, 0 };
    for ([_]*List{ &c.rep, &c.def }, [_]u8{ c.node.rep, c.node.def }, &level_bytes) |l, max, *n| if (max > 0) {
        const from = body.items.len;
        if (!v2) try body.appendNTimes(gpa, 0, 4);
        try encode.hybrid(u8, gpa, body, l.items, encode.widthOf(max));
        n.* = body.items.len - from;
        if (!v2) std.mem.writeInt(u32, body.items[from..][0..4], @intCast(try sized(n.* - 4)), .little);
    };
    const levels = body.items.len;
    const encoding = try w.encodeValues(c, body);

    const start = c.pages.items.len;
    const small = &w.small;
    small.clearRetainingCapacity();
    // In version 2 the levels are not compressed.
    if (v2) try small.appendSlice(gpa, body.items[0..levels]);
    try w.compressor.compress(c.options.codec, body.items[if (v2) levels else 0..], small);
    var stored: []const u8 = small.items;
    const compressed = !v2 or small.items.len < body.items.len;
    if (!compressed) stored = body.items;
    const nulls = c.entries - c.values;
    var h: format.PageHeader = .{
        .type = if (v2) .data_v2 else .data,
        .uncompressed_page_size = try sized(body.items.len),
        .compressed_page_size = try sized(stored.len),
        .crc = w.crc(stored),
        .data = null,
        .dictionary = null,
        .data_v2 = null,
    };
    if (v2) h.data_v2 = .{
        .num_values = @intCast(c.entries),
        .num_nulls = @intCast(nulls),
        .num_rows = @intCast(c.page_rows),
        .encoding = encoding,
        .definition_levels_byte_length = @intCast(level_bytes[1]),
        .repetition_levels_byte_length = @intCast(level_bytes[0]),
        .is_compressed = compressed,
        .statistics = null,
    } else h.data = .{
        .num_values = @intCast(c.entries),
        .encoding = encoding,
        .definition_level_encoding = .rle,
        .repetition_level_encoding = .rle,
        .statistics = null,
    };
    try w.page(&c.pages, h, stored);
    c.uncompressed += c.pages.items.len - start - stored.len + body.items.len;

    if (w.options.index) {
        try c.locations.append(gpa, .{ .offset = @intCast(start), .compressed_page_size = try sized(c.pages.items.len - start), .first_row_index = @intCast(c.all_rows) });
        const known = c.bound.known;
        try c.about.append(gpa, .{
            .low = if (known) (try w.least(c, &c.bound)).@"0" else null,
            .high = if (known) (try w.greatest(c, &c.bound)).@"0" else null,
            .nulls = nulls,
            .nans = c.nans,
            .empty = c.values == 0,
        });
    }
    if (c.bound.known) try c.all.widen(gpa, c.order.?, c.bound.low.items, c.bound.high.items);
    if (encoding == .rle_dictionary) c.dictionary_pages += 1 else c.other_pages += 1;
    c.all_entries += c.entries;
    c.all_rows += c.page_rows;
    c.all_nulls += nulls;
    c.all_nans += c.nans;
    inline for (.{ "def", "rep", "plain", "lengths", "index" }) |f| @field(c, f).clearRetainingCapacity();
    inline for (.{ "entries", "values", "page_rows", "nans", "size" }) |f| @field(c, f) = 0;
    c.bound.known = false;
}

fn crc(w: *const Writer, b: []const u8) ?i32 {
    return if (w.options.checksums) @bitCast(std.hash.Crc32.hash(b)) else null;
}

fn page(w: *Writer, out: *List, h: format.PageHeader, body: []const u8) Error!void {
    try thrift.write(w.gpa, out, h);
    try out.appendSlice(w.gpa, body);
}

fn encodeValues(w: *Writer, c: *Chunk, out: *List) Error!format.Encoding {
    const gpa = w.gpa;
    const t = c.node.type.?;
    if (c.dictionary) |*d| {
        const width = encode.widthOf(d.count -| 1);
        try out.append(gpa, width);
        try encode.hybrid(u32, gpa, out, c.index.items, width);
        return .rle_dictionary;
    }
    const plain = c.plain.items;
    switch (c.options.encoding) {
        .auto, .plain => {
            switch (t) {
                .boolean => try encode.pack(u8, gpa, out, plain, 1),
                .byte_array => {
                    try out.ensureUnusedCapacity(gpa, plain.len + 4 * c.lengths.items.len);
                    var at: usize = 0;
                    for (c.lengths.items) |n| {
                        try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, n)));
                        try out.appendSlice(gpa, plain[at..][0..n]);
                        at += n;
                    }
                },
                else => try out.appendSlice(gpa, plain),
            }
            return .plain;
        },
        .rle => {
            const from = out.items.len;
            try out.appendNTimes(gpa, 0, 4);
            try encode.hybrid(u8, gpa, out, plain, 1);
            std.mem.writeInt(u32, out.items[from..][0..4], @intCast(try sized(out.items.len - from - 4)), .little);
            return .rle;
        },
        .delta_binary_packed => {
            const four = t == .int32;
            // The list has no alignment, so the values are copied to one that has.
            if (four) try w.deltas(u32, plain, out) else try w.deltas(u64, plain, out);
            return .delta_binary_packed;
        },
        .delta_length_byte_array => {
            try encode.delta(u32, gpa, out, c.lengths.items);
            try out.appendSlice(gpa, plain);
            return .delta_length_byte_array;
        },
        .delta_byte_array => {
            const prefixes = try gpa.alloc(u32, c.values);
            defer gpa.free(prefixes);
            const rests = try gpa.alloc(u32, c.values);
            defer gpa.free(rests);
            var at: usize = 0;
            var last: []const u8 = "";
            for (prefixes, rests, 0..) |*p, *r, i| {
                const v = plain[at..][0..if (t == .byte_array) c.lengths.items[i] else c.node.length];
                p.* = @intCast(encode.common(last, v));
                r.* = @intCast(v.len - p.*);
                at += v.len;
                last = v;
            }
            try encode.delta(u32, gpa, out, prefixes);
            try encode.delta(u32, gpa, out, rests);
            at = 0;
            for (prefixes, rests) |p, r| {
                try out.appendSlice(gpa, plain[at + p ..][0..r]);
                at += p + r;
            }
            return .delta_byte_array;
        },
        .byte_stream_split => {
            try encode.split(gpa, out, plain, c.width());
            return .byte_stream_split;
        },
    }
}

fn deltas(w: *Writer, comptime T: type, plain: []const u8, out: *List) Error!void {
    const all = try w.gpa.alloc(T, plain.len / @sizeOf(T));
    defer w.gpa.free(all);
    @memcpy(std.mem.sliceAsBytes(all), plain);
    try encode.delta(T, w.gpa, out, all);
}

/// A lower bound that is not longer than wanted, and whether it is a value.
fn least(w: *Writer, c: *const Chunk, b: *const Bound) error{OutOfMemory}!struct { []const u8, bool } {
    const a = w.arena.allocator();
    const v = b.low.items;
    if (zero(c, v)) {
        const z = try a.dupe(u8, v);
        z[z.len - 1] = 0x80;
        return .{ z, true };
    }
    const n = w.cutAt(c, v);
    return .{ try a.dupe(u8, v[0..n]), n == v.len };
}

fn greatest(w: *Writer, c: *const Chunk, b: *const Bound) error{OutOfMemory}!struct { []const u8, bool } {
    const a = w.arena.allocator();
    const v = b.high.items;
    if (zero(c, v)) {
        const z = try a.alloc(u8, v.len);
        @memset(z, 0);
        return .{ z, true };
    }
    const n = w.cutAt(c, v);
    if (n < v.len) {
        const short = try a.dupe(u8, v[0..n]);
        if (raise(short, text(c))) |x| return .{ x, false };
    }
    return .{ try a.dupe(u8, v), true };
}

/// Zeros are written as -0 where they are the least value, and +0 where they are the
/// greatest, because the other one may be there, too (ColumnOrder in parquet.thrift).
fn zero(c: *const Chunk, v: []const u8) bool {
    if (!(c.order orelse return false).isFloat()) return false;
    return std.mem.allEqual(u8, v[0 .. v.len - 1], 0) and v[v.len - 1] & 0x7f == 0;
}

/// Where to cut a string so that it is one still.
fn cutAt(w: *const Writer, c: *const Chunk, v: []const u8) usize {
    if (c.node.type != .byte_array or c.order != .bytes or v.len <= w.options.bound_max) return v.len;
    var n = w.options.bound_max;
    if (text(c)) while (n > 0 and v[n] & 0xc0 == 0x80) {
        n -= 1;
    };
    return n;
}

fn text(c: *const Chunk) bool {
    return switch (c.node.logical) {
        .string, .@"enum", .json => true,
        else => false,
    };
}

/// The least string of this length or less that is above all that begin with `v`.
fn raise(v: []u8, utf8: bool) ?[]u8 {
    var n = v.len;
    while (n > 0) {
        if (!utf8) {
            n -= 1;
            if (v[n] == 0xff) continue;
            v[n] += 1;
            return v[0 .. n + 1];
        }
        var from = n - 1;
        while (from > 0 and v[from] & 0xc0 == 0x80) from -= 1;
        // The schema can say UTF-8 where it is not, and `utf8Decode` asserts that lengths fit.
        if (!std.unicode.utf8ValidateSlice(v[from..n])) return null;
        const point = std.unicode.utf8Decode(v[from..n]) catch return null;
        // The surrogates are no characters.
        const next: u21 = if (point == 0xd7ff) 0xe000 else point + 1;
        const size = std.unicode.utf8CodepointSequenceLength(next) catch 0;
        if (size == n - from) {
            _ = std.unicode.utf8Encode(next, v[from..n]) catch return null;
            return v[0..n];
        }
        n = from;
    }
    return null;
}

fn put(w: *Writer, b: []const u8) Error!void {
    try w.out.writeAll(b);
    w.at += b.len;
}

/// End the row group, if it has rows.
pub fn endGroup(w: *Writer) Error!void {
    if (w.chunks.len == 0) return;
    for (w.chunks) |*c| {
        try w.flush(c);
        if (c.all_rows != w.chunks[0].all_rows) return error.RowsDisagree;
    }
    const rows = w.chunks[0].all_rows;
    if (rows == 0) return;
    const a = w.arena.allocator();
    const columns = try a.alloc(format.ColumnChunk, w.chunks.len);
    const start = w.at;
    var uncompressed: u64 = 0;
    for (w.chunks, columns) |*c, *x| {
        x.* = .{ .file_path = null, .file_offset = 0, .meta_data = null, .offset_index_offset = null, .offset_index_length = null, .column_index_offset = null, .column_index_length = null, .crypto_metadata = null, .encrypted_column_metadata = null };
        x.meta_data = try w.column(c, x);
        uncompressed += c.uncompressed;
    }
    const compressed = w.at - start;
    for (w.chunks, columns) |*c, *x| if (c.bloom.len > 0) {
        w.header.clearRetainingCapacity();
        try thrift.write(w.gpa, &w.header, format.BloomFilterHeader{ .num_bytes = @intCast(c.bloom.len), .algorithm = .block, .hash = .xxhash, .compression = .uncompressed });
        x.meta_data.?.bloom_filter_offset = @intCast(w.at);
        x.meta_data.?.bloom_filter_length = @intCast(w.header.items.len + c.bloom.len);
        try w.put(w.header.items);
        try w.put(c.bloom);
    };
    try w.groups.append(a, .{
        .columns = columns,
        .total_byte_size = @intCast(uncompressed),
        .num_rows = @intCast(rows),
        .sorting_columns = null,
        .file_offset = @intCast(start),
        .total_compressed_size = @intCast(compressed),
        .ordinal = std.math.cast(i16, w.groups.items.len),
    });
    w.rows += rows;
    for (w.chunks) |*c| c.reset(w.gpa);
}

fn column(w: *Writer, c: *Chunk, x: *format.ColumnChunk) Error!format.ColumnMetaData {
    const a = w.arena.allocator();
    const start = w.at;
    var encodings: std.ArrayList(format.Encoding) = .empty;
    var stats: std.ArrayList(format.PageEncodingStats) = .empty;
    const data: format.PageType = if (w.options.page_version == .v2) .data_v2 else .data;
    const with_dictionary = c.dictionary_pages > 0;
    if (with_dictionary) {
        const d = if (c.dictionary) |*d| d else &c.closed.?;
        const n = try w.dictionaryPage(c, d);
        c.uncompressed += n;
        try encodings.appendSlice(a, &.{ .plain, .rle_dictionary });
        try stats.append(a, .{ .page_type = .dictionary, .encoding = .plain, .count = 1 });
        try stats.append(a, .{ .page_type = data, .encoding = .rle_dictionary, .count = c.dictionary_pages });
    }
    if (c.other_pages > 0) {
        const e: format.Encoding = switch (c.options.encoding) {
            .auto, .plain => .plain,
            inline else => |t| @field(format.Encoding, @tagName(t)),
        };
        if (e != .plain or !with_dictionary) try encodings.append(a, e);
        try stats.append(a, .{ .page_type = data, .encoding = e, .count = c.other_pages });
    }
    if ((c.node.def > 0 or c.node.rep > 0) and std.mem.findScalar(format.Encoding, encodings.items, .rle) == null) try encodings.append(a, .rle);

    const first = w.at;
    try w.put(c.pages.items);
    if (w.options.index) {
        const locations = try a.dupe(format.PageLocation, c.locations.items);
        for (locations) |*l| l.offset += @intCast(first);
        try w.indexes.append(a, .{ .chunk = x, .column = try w.columnIndex(c), .offset = .{ .page_locations = locations, .unencoded_byte_array_data_bytes = null } });
    }
    var s: format.Statistics = .{ .max = null, .min = null, .null_count = @intCast(c.all_nulls), .distinct_count = null, .max_value = null, .min_value = null, .is_max_value_exact = null, .is_min_value_exact = null, .nan_count = null };
    if (c.order) |o| {
        if (o.isFloat()) s.nan_count = @intCast(c.all_nans);
        if (c.all.known) {
            s.min_value, s.is_min_value_exact = try w.least(c, &c.all);
            s.max_value, s.is_max_value_exact = try w.greatest(c, &c.all);
        }
    }
    if (c.closed) |*d| d.deinit(w.gpa);
    c.closed = null;
    return .{
        .type = c.node.type.?,
        .encodings = encodings.items,
        .path_in_schema = c.path,
        .codec = c.options.codec,
        .num_values = @intCast(c.all_entries),
        .total_uncompressed_size = @intCast(c.uncompressed),
        .total_compressed_size = @intCast(w.at - start),
        .key_value_metadata = null,
        .data_page_offset = @intCast(first),
        .index_page_offset = null,
        .dictionary_page_offset = if (with_dictionary) @intCast(start) else null,
        .statistics = s,
        .encoding_stats = stats.items,
        .bloom_filter_offset = null,
        .bloom_filter_length = null,
        .size_statistics = null,
        .geospatial_statistics = null,
    };
}

/// Returns its size before compression.
fn dictionaryPage(w: *Writer, c: *const Chunk, d: *const Dictionary) Error!usize {
    const gpa = w.gpa;
    var plain: []const u8 = d.bytes.items;
    if (d.width == 0) {
        w.body.clearRetainingCapacity();
        for (0..d.count) |i| {
            const v = d.get(@intCast(i));
            try w.body.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, @intCast(v.len))));
            try w.body.appendSlice(gpa, v);
        }
        plain = w.body.items;
    }
    w.small.clearRetainingCapacity();
    try w.compressor.compress(c.options.codec, plain, &w.small);
    w.header.clearRetainingCapacity();
    try thrift.write(gpa, &w.header, format.PageHeader{
        .type = .dictionary,
        .uncompressed_page_size = try sized(plain.len),
        .compressed_page_size = try sized(w.small.items.len),
        .crc = w.crc(w.small.items),
        .data = null,
        .dictionary = .{ .num_values = @intCast(d.count), .encoding = .plain, .is_sorted = null },
        .data_v2 = null,
    });
    try w.put(w.header.items);
    try w.put(w.small.items);
    return w.header.items.len + plain.len;
}

/// Null if there is a page with values that has no bounds.
fn columnIndex(w: *Writer, c: *const Chunk) Error!?format.ColumnIndex {
    const o = c.order orelse return null;
    const a = w.arena.allocator();
    const all = c.about.items;
    const empty = try a.alloc(bool, all.len);
    const low = try a.alloc([]const u8, all.len);
    const high = try a.alloc([]const u8, all.len);
    const nulls = try a.alloc(i64, all.len);
    const nans = try a.alloc(i64, all.len);
    var up = true;
    var down = true;
    var last: ?usize = null;
    for (all, 0..) |*x, i| {
        empty[i] = x.empty;
        nulls[i] = @intCast(x.nulls);
        nans[i] = @intCast(x.nans);
        low[i] = if (x.empty) "" else x.low orelse return null;
        high[i] = if (x.empty) "" else x.high orelse return null;
        if (x.empty) continue;
        defer last = i;
        const y = last orelse continue;
        const l = o.compare(low[y], low[i]);
        const h = o.compare(high[y], high[i]);
        up = up and l != .gt and h != .gt;
        down = down and l != .lt and h != .lt;
    }
    return .{
        .null_pages = empty,
        .min_values = low,
        .max_values = high,
        .boundary_order = if (up) .ascending else if (down) .descending else .unordered,
        .null_counts = nulls,
        .repetition_level_histograms = null,
        .definition_level_histograms = null,
        .nan_counts = if (o.isFloat()) nans else null,
    };
}

/// End the last row group and write the footer. `metadata` is anything that the caller wants to
/// keep in the file. Does not flush `out`.
pub fn finish(w: *Writer, metadata: ?[]const format.KeyValue) Error!void {
    try w.endGroup();
    for (w.indexes.items) |*i| if (i.column) |x| {
        i.chunk.column_index_offset, i.chunk.column_index_length = try w.footed(x);
    };
    for (w.indexes.items) |*i| i.chunk.offset_index_offset, i.chunk.offset_index_length = try w.footed(i.offset);
    const orders = try w.arena.allocator().alloc(format.ColumnOrder, w.chunks.len);
    @memset(orders, .type_defined);
    _, const n = try w.footed(format.FileMetaData{
        .version = 2,
        .schema = w.elements,
        .num_rows = @intCast(w.rows),
        .row_groups = w.groups.items,
        .key_value_metadata = metadata,
        .created_by = w.options.created_by,
        .column_orders = orders,
        .encryption_algorithm = null,
        .footer_signing_key_metadata = null,
    });
    try w.put(std.mem.asBytes(&std.mem.nativeToLittle(i32, n)));
    try w.put(format.magic);
}

fn footed(w: *Writer, v: anytype) Error!struct { i64, i32 } {
    w.header.clearRetainingCapacity();
    try thrift.write(w.gpa, &w.header, v);
    const at: i64 = @intCast(w.at);
    try w.put(w.header.items);
    return .{ at, try sized(w.header.items.len) };
}
