//! Reads one column of one row group, a batch at a time. Memory depends on the size of the
//! batch and of the pages, never on how many values a page says it has.

const std = @import("std");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const bits = @import("bits.zig");
const delta = @import("delta.zig");
const Hybrid = @import("hybrid.zig").Hybrid;
const Alp = @import("alp.zig").Alp;
const Codec = @import("codec.zig").Codec;
const Schema = @import("Schema.zig");
const Source = @import("Source.zig");
const Column = @This();

comptime {
    // Values are taken from the file as they are.
    if (@import("builtin").cpu.arch.endian() != .little) @compileError("zig_parquet needs a little endian target");
    // Lengths of runs times widths have more than 32 bits.
    if (@bitSizeOf(usize) < 64) @compileError("zig_parquet needs a target of 64 bits");
}

pub const Error = thrift.Error || Source.Error || error{
    /// Sizes, offsets or counts of a page make no sense.
    InvalidPage,
    InvalidEncoding,
    InvalidCompressedData,
    ChecksumMismatch,
    /// Levels above their maximum, or a column that begins inside a row.
    InvalidLevels,
    /// The pages have another number of values or rows than the footer says.
    CountMismatch,
    UnsupportedCodec,
    /// Also an encoding that is not defined for the type.
    UnsupportedEncoding,
    /// A page is larger than `Options.page_max`.
    PageTooLarge,
};

pub const Options = struct {
    /// Entries in a batch, at most.
    batch: u32 = 4096,
    /// Bytes of a page, compressed and not.
    page_max: usize = 256 << 20,
    /// Bytes of a page's header, which has statistics in it.
    header_max: usize = 16 << 20,
    /// Compare the checksum of pages that have one.
    checksums: bool = true,
    /// Bytes that a batch may take for strings that have to be put together. One value
    /// that is longer comes alone.
    strings: usize = 256 << 10,
    /// Bytes to read from the file at once.
    read_ahead: usize = 1 << 20,
};

pub const Values = union(format.Type) {
    boolean: []const bool,
    int32: []const i32,
    int64: []const i64,
    int96: []const [12]u8,
    float: []const f32,
    double: []const f64,
    byte_array: []const []const u8,
    fixed_len_byte_array: []const []const u8,

    pub fn len(v: Values) usize {
        return switch (v) {
            inline else => |x| x.len,
        };
    }
};

/// Good until the next call of `next`.
pub const Batch = struct {
    /// Entries: values and nulls and empty lists.
    len: usize,
    /// None if they are all zero because nothing in the schema is optional or repeats.
    def: ?[]const u8,
    rep: ?[]const u8,
    /// Only of the entries whose definition level is the column's own.
    values: Values,
};

/// Where a chunk is, checked against the file.
pub const Place = struct {
    type: format.Type,
    /// Of FIXED_LEN_BYTE_ARRAY.
    length: u31,
    def: u8,
    rep: u8,
    codec: format.Codec,
    offset: u64,
    end: u64,
    values: u64,
    rows: u64,
    /// Pages to leave out: those from `from` to before `to`. What is before them is no data
    /// page. `values` is then only the most that there may be.
    jump: ?struct { from: u64, to: u64 } = null,
};

const Decoder = union(enum) {
    none,
    /// Values of a fixed size, one after the other.
    plain,
    plain_bits,
    plain_strings,
    split,
    rle: Hybrid,
    dictionary: Hybrid,
    delta32: delta.Delta(u32),
    delta64: delta.Delta(u64),
    lengths: delta.Lengths,
    prefixed: delta.Prefixed,
    alp32: Alp(f32),
    alp64: Alp(f64),
};

const Levels = union(enum) { hybrid: Hybrid, bit_packed: struct { in: []const u8, next: usize = 0 } };

gpa: std.mem.Allocator,
place: Place,
options: Options,
codec: Codec,
window: Source.Window,
/// The next page.
offset: u64,
/// Entries that the chunk still has, and rows that have begun.
left: u64,
rows: u64 = 0,

page: []u8 = &.{},
/// Of the current page: entries not yet read, and the bytes of its values.
page_left: usize = 0,
def_levels: ?Levels = null,
rep_levels: ?Levels = null,
data: []const u8 = &.{},
/// In `data`: a byte, or for `plain_bits` a bit and for `split` a value.
at: usize = 0,
decoder: Decoder = .none,

/// Levels that were read: those before `given` belong to batches that are gone.
def: []u8 = &.{},
rep: []u8 = &.{},
level_at: usize = 0,
level_end: usize = 0,

values: []align(16) u8,
strings: []u8 = &.{},
dictionary: ?Dictionary = null,
index: []u32 = &.{},

const Dictionary = struct { bytes: []u8, values: []align(16) u8, len: usize };

pub fn init(gpa: std.mem.Allocator, source: *const Source, place: Place, options: Options) error{OutOfMemory}!Column {
    std.debug.assert(options.batch > 0);
    var c: Column = .{
        .gpa = gpa,
        .place = place,
        .options = options,
        .codec = .{ .gpa = gpa },
        .window = .{ .source = source, .gpa = gpa, .ahead = options.read_ahead, .end = place.end },
        .offset = place.offset,
        .left = place.values,
        .values = &.{},
    };
    errdefer c.deinit();
    c.values = try gpa.alignedAlloc(u8, .@"16", options.batch * width(place.type));
    if (place.def > 0) c.def = try gpa.alloc(u8, options.batch);
    if (place.rep > 0) c.rep = try gpa.alloc(u8, options.batch);
    return c;
}

pub fn deinit(c: *Column) void {
    c.closeDecoder();
    c.codec.deinit();
    c.window.deinit();
    c.gpa.free(c.page);
    c.gpa.free(c.def);
    c.gpa.free(c.rep);
    c.gpa.free(c.values);
    c.gpa.free(c.strings);
    c.gpa.free(c.index);
    if (c.dictionary) |d| c.freeDictionary(d);
    c.* = undefined;
}

fn freeDictionary(c: *Column, d: Dictionary) void {
    c.gpa.free(d.bytes);
    c.gpa.free(d.values);
}

fn closeDecoder(c: *Column) void {
    switch (c.decoder) {
        .prefixed => |*p| p.deinit(),
        .alp32 => |*a| a.deinit(c.gpa),
        .alp64 => |*a| a.deinit(c.gpa),
        else => {},
    }
    c.decoder = .none;
}

/// The size in memory.
fn width(t: format.Type) usize {
    return switch (t) {
        .boolean => 1,
        .int32, .float => 4,
        .int64, .double => 8,
        .int96 => 12,
        else => @sizeOf([]const u8),
    };
}

/// The next batch, or null at the end of the column. After an error there is no going on.
pub fn next(c: *Column) Error!?Batch {
    while (c.level_at == c.level_end and c.page_left == 0) {
        if (if (c.place.jump == null) c.left == 0 else c.offset == c.place.end) {
            if (c.rows != c.place.rows) return error.CountMismatch;
            return null;
        }
        try c.nextPage();
    }
    if (c.level_at == c.level_end) try c.readLevels();

    const def = if (c.place.def > 0) c.def[c.level_at..c.level_end] else null;
    const entries = c.level_end - c.level_at;
    const present = if (def) |d| count(d, c.place.def) else entries;
    const got = try c.readValues(present);
    var n = entries;
    if (got.len() < present) {
        // Strings filled their space first. The levels that are left wait for the next call.
        n = 0;
        var seen: usize = 0;
        while (true) : (n += 1) {
            if (def == null or def.?[n] == c.place.def) {
                if (seen == got.len()) break;
                seen += 1;
            }
        }
    }
    defer c.level_at += n;
    return .{
        .len = n,
        .def = if (def) |d| d[0..n] else null,
        .rep = if (c.place.rep > 0) c.rep[c.level_at..][0..n] else null,
        .values = got,
    };
}

fn count(levels: []const u8, level: u8) usize {
    var n: usize = 0;
    for (levels) |l| n += @intFromBool(l == level);
    return n;
}

fn readLevels(c: *Column) Error!void {
    const n = @min(c.page_left, c.options.batch);
    if (c.place.rep > 0) {
        const rep = c.rep[0..n];
        try fillLevels(&c.rep_levels.?, rep, c.place.rep);
        if (c.rows == 0 and rep[0] != 0) return error.InvalidLevels;
        c.rows += count(rep, 0);
    } else c.rows += n;
    if (c.place.def > 0) try fillLevels(&c.def_levels.?, c.def[0..n], c.place.def);
    c.page_left -= n;
    c.level_at = 0;
    c.level_end = n;
}

fn fillLevels(l: *Levels, out: []u8, max: u8) Error!void {
    switch (l.*) {
        .hybrid => |*h| try h.read(u8, out),
        .bit_packed => |*b| {
            bits.unpackHighFirst(out, b.in, b.next, levelWidth(max));
            b.next += out.len;
        },
    }
    var most: u8 = 0;
    for (out) |v| most = @max(most, v);
    if (most > max) return error.InvalidLevels;
}

fn levelWidth(max: u8) u4 {
    return @intCast(8 - @clz(max));
}

fn typed(comptime T: type, b: anytype, n: usize) if (@TypeOf(b) == []align(16) u8) []T else []const T {
    return @as(if (@TypeOf(b) == []align(16) u8) [*]T else [*]const T, @ptrCast(@alignCast(b.ptr)))[0..n];
}

fn readValues(c: *Column, n: usize) Error!Values {
    switch (c.place.type) {
        .boolean => {
            const out = typed(bool, c.values, n);
            if (n > 0) try c.readBools(@ptrCast(out));
            return .{ .boolean = out };
        },
        inline .int32, .int64, .int96, .float, .double => |t| {
            const T = std.meta.Elem(@FieldType(Values, @tagName(t)));
            const out = typed(T, c.values, n);
            if (n > 0) try c.readNumbers(T, out);
            return @unionInit(Values, @tagName(t), out);
        },
        inline .byte_array, .fixed_len_byte_array => |t| {
            const out = typed([]const u8, c.values, n);
            const got = if (n > 0) try c.readStrings(out) else 0;
            return @unionInit(Values, @tagName(t), out[0..got]);
        },
        _ => unreachable,
    }
}

fn readBools(c: *Column, out: []u8) Error!void {
    switch (c.decoder) {
        .plain_bits => {
            if (bits.size(c.at + out.len, 1) > c.data.len) return error.InvalidPage;
            bits.unpack(u8, out, c.data, c.at, 1);
            c.at += out.len;
        },
        // The width is 1, and so is the largest value.
        .rle => |*h| try h.read(u8, out),
        .dictionary => try c.look(u8, out),
        else => unreachable,
    }
}

fn readNumbers(c: *Column, comptime T: type, out: []T) Error!void {
    const size = @sizeOf(T);
    switch (c.decoder) {
        .plain => {
            if (out.len > (c.data.len - c.at) / size) return error.InvalidPage;
            @memcpy(std.mem.sliceAsBytes(out), c.data[c.at..][0 .. out.len * size]);
            c.at += out.len * size;
        },
        .dictionary => try c.look(T, out),
        .split => {
            const stride = c.data.len / size;
            if (out.len > stride - c.at) return error.InvalidPage;
            unsplit(size, std.mem.sliceAsBytes(out), c.data, stride, c.at);
            c.at += out.len;
        },
        .delta32 => |*d| if (T == i32) try d.read(@ptrCast(out)) else unreachable,
        .delta64 => |*d| if (T == i64) try d.read(@ptrCast(out)) else unreachable,
        .alp32 => |*a| if (T == f32) try a.read(out) else unreachable,
        .alp64 => |*a| if (T == f64) try a.read(out) else unreachable,
        else => unreachable,
    }
}

/// Put values together whose first bytes come first, then all the second ones, and so on.
fn unsplit(comptime size: usize, out: []u8, in: []const u8, stride: usize, from: usize) void {
    const n = out.len / size;
    var streams: [size][]const u8 = undefined;
    for (&streams, 0..) |*s, k| s.* = in[k * stride + from ..][0..n];
    var i: usize = 0;
    if (size == 4 or size == 8) {
        const V = @Vector(16, u8);
        while (n - i >= 16) : (i += 16) {
            var v: [size]V = undefined;
            for (&v, streams) |*x, s| x.* = s[i..][0..16].*;
            comptime var step = size / 2;
            // Each round interleaves what lies half of the rest apart.
            inline while (step > 0) : (step /= 2) {
                var w: [size]V = undefined;
                inline for (0..size / 2) |k| {
                    const low = comptime zip(0);
                    const high = comptime zip(8);
                    w[2 * k] = @shuffle(u8, v[k], v[k + size / 2], low);
                    w[2 * k + 1] = @shuffle(u8, v[k], v[k + size / 2], high);
                }
                v = w;
            }
            for (v, 0..) |x, k| out[i * size + 16 * k ..][0..16].* = x;
        }
    }
    while (i < n) : (i += 1) {
        for (streams, 0..) |s, k| out[i * size + k] = s[i];
    }
}

fn zip(from: i32) @Vector(16, i32) {
    var m: [16]i32 = undefined;
    for (0..8) |k| {
        m[2 * k] = from + @as(i32, k);
        m[2 * k + 1] = ~(from + @as(i32, k));
    }
    return m;
}

fn readStrings(c: *Column, out: [][]const u8) Error!usize {
    const fixed = c.place.length;
    switch (c.decoder) {
        .plain => {
            if (out.len > (c.data.len - c.at) / fixed) return error.InvalidPage;
            for (out) |*o| {
                o.* = c.data[c.at..][0..fixed];
                c.at += fixed;
            }
        },
        .plain_strings => c.at = try plainStrings(c.data, c.at, out),
        .dictionary => try c.look([]const u8, out),
        .split => {
            const stride = c.data.len / fixed;
            if (out.len > stride - c.at) return error.InvalidPage;
            const n = @min(out.len, @max(1, c.options.strings / fixed));
            if (c.strings.len < n * fixed) {
                c.gpa.free(c.strings);
                c.strings = &.{};
                c.strings = try c.gpa.alloc(u8, n * fixed);
            }
            for (out[0..n], 0..) |*o, i| {
                const v = c.strings[i * fixed ..][0..fixed];
                for (v, 0..) |*b, k| b.* = c.data[k * stride + c.at + i];
                o.* = v;
            }
            c.at += n;
            return n;
        },
        .lengths => |*l| try l.read(out),
        .prefixed => |*p| {
            const n = try p.read(out);
            if (fixed > 0) for (out[0..n]) |v| if (v.len != fixed) return error.InvalidEncoding;
            return n;
        },
        else => unreachable,
    }
    return out.len;
}

/// Returns where the next one begins.
fn plainStrings(in: []const u8, from: usize, out: [][]const u8) Error!usize {
    var at = from;
    for (out) |*o| {
        if (in.len - at < 4) return error.InvalidPage;
        const n = std.mem.readInt(u32, in[at..][0..4], .little);
        at += 4;
        if (n > in.len - at) return error.InvalidPage;
        o.* = in[at..][0..n];
        at += n;
    }
    return at;
}

/// Values by their index in the dictionary.
fn look(c: *Column, comptime T: type, out: []T) Error!void {
    if (c.index.len == 0) c.index = try c.gpa.alloc(u32, c.options.batch);
    const index = c.index[0..out.len];
    try c.decoder.dictionary.read(u32, index);
    const d = c.dictionary.?;
    const all = typed(T, @as([]align(16) const u8, d.values), d.len);
    var most: u32 = 0;
    for (index) |i| most = @max(most, i);
    if (most >= all.len) return error.InvalidEncoding;
    for (index, out) |i, *o| o.* = all.ptr[i];
}

fn nextPage(c: *Column) Error!void {
    if (c.place.jump) |j| if (c.offset < j.to) {
        if (c.offset == j.from) c.offset = j.to;
        if (c.offset > j.from and c.offset < j.to) return error.InvalidPage;
    };
    var want: usize = 256;
    const head: format.PageHeader, const size: usize = while (true) {
        const rest = c.place.end - c.offset;
        const n: usize = @intCast(@min(want, rest));
        const b = try c.window.get(c.offset, n);
        const part = b[0..@min(b.len, c.options.header_max)];
        var r: thrift.Reader = .{ .b = part };
        // A page's header has no lists: nothing is allocated.
        const h = r.decode(format.PageHeader, c.gpa) catch |e| switch (e) {
            error.Truncated => {
                if (part.len == rest or part.len == c.options.header_max) return error.InvalidPage;
                want = part.len * 2;
                continue;
            },
            else => |x| return x,
        };
        break .{ h, r.at };
    };
    if (head.compressed_page_size < 0 or head.uncompressed_page_size < 0) return error.InvalidPage;
    const compressed: usize = @intCast(head.compressed_page_size);
    const plain: usize = @intCast(head.uncompressed_page_size);
    c.offset += size;
    if (compressed > c.place.end - c.offset) return error.InvalidPage;
    if (compressed > c.options.page_max or plain > c.options.page_max) return error.PageTooLarge;
    const from = c.offset;
    c.offset += compressed;
    switch (head.type) {
        .data, .data_v2, .dictionary => {},
        // There is nothing in them that is needed.
        else => return,
    }
    const body = (try c.window.get(from, compressed))[0..compressed];
    if (c.options.checksums) if (head.crc) |crc| {
        if (std.hash.Crc32.hash(body) != @as(u32, @bitCast(crc))) return error.ChecksumMismatch;
    };
    switch (head.type) {
        .dictionary => try c.dictionaryPage(head.dictionary orelse return error.InvalidPage, body, plain),
        .data => try c.dataPage(head.data orelse return error.InvalidPage, body, plain),
        .data_v2 => try c.dataPageV2(head.data_v2 orelse return error.InvalidPage, body, plain),
        else => unreachable,
    }
}

/// Decode into memory that is kept for the next page. What is not compressed stays where
/// it is.
fn decompress(c: *Column, body: []const u8, plain: usize) Error![]const u8 {
    if (c.place.codec == .uncompressed) {
        if (body.len != plain) return error.InvalidPage;
        return body;
    }
    if (!Codec.plausible(c.place.codec, body.len, plain)) return error.InvalidCompressedData;
    if (c.page.len < plain) {
        c.gpa.free(c.page);
        c.page = &.{};
        c.page = try c.gpa.alloc(u8, plain);
    }
    try c.codec.decode(c.place.codec, body, c.page[0..plain]);
    return c.page[0..plain];
}

fn dictionaryPage(c: *Column, h: format.DictionaryPageHeader, body: []const u8, plain: usize) Error!void {
    // It is the first page, if there is one.
    if (c.dictionary != null or c.left != c.place.values) return error.InvalidPage;
    if (h.num_values < 0) return error.InvalidPage;
    if (h.encoding != .plain and h.encoding != .plain_dictionary) return error.UnsupportedEncoding;
    const n: usize = @intCast(h.num_values);
    const data = try c.decompress(body, plain);
    const t = c.place.type;
    const room = switch (t) {
        .boolean => data.len *| 8,
        .byte_array => data.len / 4,
        .fixed_len_byte_array => data.len / c.place.length,
        else => data.len / width(t),
    };
    if (n > room) return error.InvalidPage;
    const values = try c.gpa.alignedAlloc(u8, .@"16", n * width(t));
    errdefer c.gpa.free(values);
    switch (t) {
        .boolean => bits.unpack(u8, values, data, 0, 1),
        .byte_array, .fixed_len_byte_array => {
            const bytes = try c.gpa.dupe(u8, data);
            errdefer c.gpa.free(bytes);
            const out = typed([]const u8, values, n);
            if (t == .byte_array) {
                _ = try plainStrings(bytes, 0, out);
            } else for (out, 0..) |*o, i| {
                o.* = bytes[i * c.place.length ..][0..c.place.length];
            }
            c.dictionary = .{ .bytes = bytes, .values = values, .len = n };
            return;
        },
        else => @memcpy(values, data[0..values.len]),
    }
    c.dictionary = .{ .bytes = &.{}, .values = values, .len = n };
}

fn begin(c: *Column, num_values: i32) Error!void {
    if (num_values < 0) return error.InvalidPage;
    const n: u32 = @intCast(num_values);
    if (n > c.left) return error.CountMismatch;
    c.closeDecoder();
    c.left -= n;
    c.page_left = n;
    c.level_at = 0;
    c.level_end = 0;
    c.def_levels = null;
    c.rep_levels = null;
}

fn dataPage(c: *Column, h: format.DataPageHeader, body: []const u8, plain: usize) Error!void {
    try c.begin(h.num_values);
    if (c.page_left == 0) return;
    var data = try c.decompress(body, plain);
    if (c.place.rep > 0) c.rep_levels = try c.openLevels(&data, h.repetition_level_encoding, c.place.rep);
    if (c.place.def > 0) c.def_levels = try c.openLevels(&data, h.definition_level_encoding, c.place.def);
    try c.openValues(h.encoding, data);
}

fn openLevels(c: *Column, data: *[]const u8, encoding: format.Encoding, max: u8) Error!Levels {
    const w = levelWidth(max);
    switch (encoding) {
        .rle => {
            const part = try prefixed(data);
            return .{ .hybrid = try .init(part, w) };
        },
        .bit_packed => {
            const n = bits.size(c.page_left, w);
            if (n > data.len) return error.InvalidPage;
            defer data.* = data.*[n..];
            return .{ .bit_packed = .{ .in = data.*[0..n] } };
        },
        else => return error.UnsupportedEncoding,
    }
}

/// What a length of four bytes stands before.
fn prefixed(data: *[]const u8) Error![]const u8 {
    const d = data.*;
    if (d.len < 4) return error.InvalidPage;
    const n = std.mem.readInt(u32, d[0..4], .little);
    if (n > d.len - 4) return error.InvalidPage;
    data.* = d[4 + n ..];
    return d[4..][0..n];
}

fn dataPageV2(c: *Column, h: format.DataPageHeaderV2, body: []const u8, plain: usize) Error!void {
    try c.begin(h.num_values);
    if (c.page_left == 0) return;
    if (h.num_nulls < 0 or h.num_rows < 0) return error.InvalidPage;
    if (h.repetition_levels_byte_length < 0 or h.definition_levels_byte_length < 0) return error.InvalidPage;
    const rep: usize = @intCast(h.repetition_levels_byte_length);
    const def: usize = @intCast(h.definition_levels_byte_length);
    if (rep > body.len or def > body.len - rep or rep + def > plain) return error.InvalidPage;
    if (c.place.rep > 0) c.rep_levels = .{ .hybrid = try .init(body[0..rep], levelWidth(c.place.rep)) };
    if (c.place.def > 0) c.def_levels = .{ .hybrid = try .init(body[rep..][0..def], levelWidth(c.place.def)) };
    const rest = body[rep + def ..];
    // Where there are only nulls, some writers compress nothing at all to nothing at all.
    const data = if (h.is_compressed == false or rest.len == 0) rest else try c.decompress(rest, plain - rep - def);
    try c.openValues(h.encoding, data);
}

fn openValues(c: *Column, encoding: format.Encoding, data: []const u8) Error!void {
    const t = c.place.type;
    c.data = data;
    c.at = 0;
    // A page of nulls need not have what comes before the values.
    if (data.len == 0) {
        c.decoder = switch (t) {
            .boolean => .plain_bits,
            .byte_array => .plain_strings,
            else => .plain,
        };
        return;
    }
    // Not in place: what fails half way must not look like a decoder to `closeDecoder`.
    const decoder: Decoder = switch (encoding) {
        .plain => switch (t) {
            .boolean => .plain_bits,
            .byte_array => .plain_strings,
            else => .plain,
        },
        .plain_dictionary, .rle_dictionary => dict: {
            if (c.dictionary == null) return error.InvalidPage;
            break :dict .{ .dictionary = try .init(data[1..], data[0]) };
        },
        .rle => rle: {
            if (t != .boolean) return error.UnsupportedEncoding;
            var rest = data;
            break :rle .{ .rle = try .init(try prefixed(&rest), 1) };
        },
        .delta_binary_packed => switch (t) {
            .int32 => .{ .delta32 = try .init(data) },
            .int64 => .{ .delta64 = try .init(data) },
            else => return error.UnsupportedEncoding,
        },
        .delta_length_byte_array => switch (t) {
            .byte_array => .{ .lengths = try .init(data) },
            else => return error.UnsupportedEncoding,
        },
        .delta_byte_array => switch (t) {
            .byte_array, .fixed_len_byte_array => .{ .prefixed = try .init(c.gpa, data, c.options.strings) },
            else => return error.UnsupportedEncoding,
        },
        .byte_stream_split => split: {
            const size = switch (t) {
                .int32, .int64, .float, .double => width(t),
                .fixed_len_byte_array => c.place.length,
                else => return error.UnsupportedEncoding,
            };
            if (data.len % size != 0) return error.InvalidPage;
            break :split .split;
        },
        .alp => switch (t) {
            .float => .{ .alp32 = try .init(c.gpa, data) },
            .double => .{ .alp64 = try .init(c.gpa, data) },
            else => return error.UnsupportedEncoding,
        },
        else => return error.UnsupportedEncoding,
    };
    c.decoder = decoder;
}
