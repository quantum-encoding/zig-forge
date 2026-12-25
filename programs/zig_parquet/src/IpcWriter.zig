//! Writes Arrow's IPC format, as a stream or as a file. Batches are arrays like those that
//! `ipc` reads. After an error there is nothing left to do but `deinit`.

const std = @import("std");
const flat = @import("flat.zig");
const arrow = @import("arrow.zig");
const Compressor = @import("compress.zig").Compressor;
const Writer = @This();

const Allocator = std.mem.Allocator;
const Array = arrow.Array;
const Field = arrow.Field;
const Slot = flat.Builder.Slot;

pub const Error = std.Io.Writer.Error || Array.Error || error{
    OutOfMemory,
    MetadataTooLarge,
    /// Columns that are not those of the schema, or of another length than the batch.
    InvalidBatch,
    /// A dictionary has other values than before, and a file can only add to them.
    DictionaryReplaced,
};

pub const Codec = enum { none, lz4, zstd };

pub const Options = struct {
    format: enum { stream, file } = .stream,
    codec: Codec = .none,
    /// Of Zstandard.
    level: i32 = 1,
};

const zeros: [8]u8 = @splat(0);
const Block = struct { offset: u64, metadata: u32, body: u64 };
const Written = struct { dictionary: *const arrow.Dictionary, version: u32, parts: usize };

gpa: Allocator,
out: *std.Io.Writer,
options: Options,
/// Has to live as long as the writer.
schema: *const arrow.Schema,
at: u64 = 0,
dictionaries: std.AutoHashMapUnmanaged(i64, Written) = .empty,
dictionary_blocks: std.ArrayList(Block) = .empty,
batch_blocks: std.ArrayList(Block) = .empty,
compressor: Compressor,
/// For one message.
memory: std.heap.ArenaAllocator,

pub fn init(gpa: Allocator, out: *std.Io.Writer, schema: *const arrow.Schema, options: Options) Error!Writer {
    var w: Writer = .{ .gpa = gpa, .out = out, .options = options, .schema = schema, .compressor = .{ .gpa = gpa, .level = options.level }, .memory = .init(gpa) };
    errdefer w.deinit();
    if (options.format == .file) try w.put("ARROW1\x00\x00");
    var b: flat.Builder = try .init(w.memory.allocator());
    const message = try header(&b, 1, 0);
    try writeSchema(&b, message, schema);
    _ = try w.send(b.out.items, &.{}, 0);
    return w;
}

pub fn deinit(w: *Writer) void {
    w.dictionaries.deinit(w.gpa);
    w.dictionary_blocks.deinit(w.gpa);
    w.batch_blocks.deinit(w.gpa);
    w.compressor.deinit();
    w.memory.deinit();
    w.* = undefined;
}

fn put(w: *Writer, b: []const u8) Error!void {
    try w.out.writeAll(b);
    w.at += b.len;
}

/// A message, up to the offset of what it is about, which is returned.
fn header(b: *flat.Builder, kind: i8, body: u64) Error!usize {
    // Version 5.
    const t = try b.table(4, .{ .{ .i16 = 4 }, .{ .i8 = kind }, .ref, .{ .i64 = @intCast(body) } });
    try b.refer(0, t.at);
    return t.fields[2];
}

fn send(w: *Writer, metadata: []const u8, body: []const []const u8, body_len: u64) Error!Block {
    const n = std.mem.alignForward(usize, metadata.len, 8);
    const block: Block = .{ .offset = w.at, .metadata = std.math.cast(u31, n + 8) orelse return error.MetadataTooLarge, .body = body_len };
    var head: [8]u8 = @splat(0xff);
    std.mem.writeInt(u32, head[4..], @intCast(n), .little);
    try w.put(&head);
    try w.put(metadata);
    try w.pad();
    for (body) |b| {
        try w.put(b);
        try w.pad();
    }
    std.debug.assert(w.at == block.offset + block.metadata + block.body);
    return block;
}

fn pad(w: *Writer) Error!void {
    try w.put(zeros[0..@intCast(std.mem.alignForward(u64, w.at, 8) - w.at)]);
}

/// Write a batch, and before it the dictionaries of its columns, as far as they are not there.
pub fn batch(w: *Writer, b: *const arrow.Batch) Error!void {
    if (b.columns.len != w.schema.fields.len) return error.InvalidBatch;
    for (b.columns, w.schema.fields) |*c, *f| {
        if (c.len != b.len or !c.field.same(f) or (c.dictionary == null) != (f.dictionary == null)) return error.InvalidBatch;
        try w.learn(c);
    }
    const block = try w.record(b, 3, null);
    if (w.options.format == .file) try w.batch_blocks.append(w.gpa, block);
}

fn learn(w: *Writer, a: *const Array) Error!void {
    for (a.children) |*c| try w.learn(c);
    const d = a.dictionary orelse return;
    const id = (a.field.dictionary orelse return error.InvalidBatch).id;
    const parts = d.parts.items;
    var from: usize = 0;
    if (w.dictionaries.get(id)) |old| {
        if (old.dictionary == d and old.version == d.version and old.parts <= parts.len) {
            from = old.parts;
        } else if (w.options.format == .file) return error.DictionaryReplaced;
    }
    // Dictionaries inside of its values come first. All parts have the same ones, so that the
    // last part is enough if none is new.
    for (parts[@min(from, parts.len -| 1)..]) |*p| {
        if (p.field != a.field and !p.field.sameValues(a.field)) return error.InvalidBatch;
        try w.learn(&values(p));
    }
    try w.dictionaries.put(w.gpa, id, .{ .dictionary = d, .version = d.version, .parts = parts.len });
    for (parts[from..], from..) |*p, i| {
        const block = try w.record(&.{ .len = p.len, .columns = p[0..1] }, 2, .{ .id = id, .delta = i > 0 });
        if (w.options.format == .file) try w.dictionary_blocks.append(w.gpa, block);
    }
}

/// Of a dictionary it is the values that are written, not indices.
fn values(part: *const Array) Array {
    var v = part.*;
    v.dictionary = null;
    return v;
}

const Part = struct { id: i64, delta: bool };

/// What a batch is made of, in the order of the format.
const Pieces = struct {
    w: *Writer,
    nodes: std.ArrayList([2]i64) = .empty,
    places: std.ArrayList([2]i64) = .empty,
    body: std.ArrayList([]const u8) = .empty,
    views: std.ArrayList(i64) = .empty,
    len: u64 = 0,

    fn array(p: *Pieces, a: *const Array) Error!void {
        try a.check();
        const gpa = p.w.memory.allocator();
        const f = a.field;
        const n = a.len;
        const t = &f.type;
        const coded = a.dictionary != null;
        const nulls = if (!coded and t.* == .null) n else if (a.validity.len > 0) n - ones(a.validity, n) else 0;
        try p.nodes.append(gpa, .{ @intCast(n), @intCast(nulls) });
        const validity = if (nulls > 0 and a.validity.len > 0) a.validity[0..arrow.bitmap(n)] else "";
        if (coded) {
            try p.buffer(validity);
            return p.buffer(a.data[0 .. n * (f.dictionary.?.index.bits / 8)]);
        }
        const layout = t.layout();
        if (layout.validity) try p.buffer(validity);
        if (t.* == .@"union") try p.buffer(a.data[0..n]);
        if (layout.offsets) {
            const width = t.offsetWidth().?;
            const count = if (layout.sizes or t.* == .@"union") n else n + 1;
            // Without values the first offset can be missing or anything, but not all can read that.
            try p.buffer(if (n == 0) zeros[0 .. count * width] else a.offsets[0 .. count * width]);
        }
        if (layout.sizes) try p.buffer(a.sizes[0 .. n * t.offsetWidth().?]);
        if (layout.data and t.* != .@"union") try p.buffer(switch (t.*) {
            .bool => a.data[0..arrow.bitmap(n)],
            .binary, .utf8, .large_binary, .large_utf8 => a.data[0..if (n == 0) 0 else end: {
                const last = a.range(n - 1);
                break :end last.from + last.len;
            }],
            else => a.data[0 .. n * t.width().?],
        });
        if (layout.views) {
            for (a.buffers) |b| try p.buffer(b);
            try p.views.append(gpa, @intCast(a.buffers.len));
        }
        for (a.children) |*c| try p.array(c);
    }

    fn ones(b: []const u8, n: usize) usize {
        var sum: usize = 0;
        for (b[0 .. n / 8]) |x| sum += @popCount(x);
        if (n % 8 != 0) sum += @popCount(b[n / 8] & (@as(u8, 1) << @intCast(n % 8)) - 1);
        return sum;
    }

    fn buffer(p: *Pieces, plain: []const u8) Error!void {
        const gpa = p.w.memory.allocator();
        var b = plain;
        if (p.w.options.codec != .none and plain.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            try out.appendNTimes(gpa, 0, 8);
            // The compressor's allocator is another one, so the list has to change hands.
            var small: std.ArrayList(u8) = .empty;
            defer small.deinit(p.w.gpa);
            if (p.w.options.codec == .lz4) {
                try p.w.compressor.frame(plain, &small);
            } else p.w.compressor.compress(.zstd, plain, &small) catch return error.OutOfMemory;
            const smaller = small.items.len < plain.len;
            std.mem.writeInt(i64, out.items[0..8], if (smaller) @intCast(plain.len) else -1, .little);
            try out.appendSlice(gpa, if (smaller) small.items else plain);
            b = out.items;
        }
        try p.places.append(gpa, .{ @intCast(p.len), @intCast(b.len) });
        if (b.len == 0) return;
        try p.body.append(gpa, b);
        p.len += std.mem.alignForward(u64, b.len, 8);
    }
};

fn record(w: *Writer, x: *const arrow.Batch, kind: i8, part: ?Part) Error!Block {
    _ = w.memory.reset(.retain_capacity);
    var p: Pieces = .{ .w = w };
    for (x.columns) |*c| {
        try p.array(if (part == null) c else &values(c));
    }
    var b: flat.Builder = try .init(w.memory.allocator());
    var at = try header(&b, kind, p.len);
    if (part) |d| {
        const t = try b.table(3, .{ .{ .i64 = d.id }, .ref, .{ .bool = d.delta } });
        try b.refer(at, t.at);
        at = t.fields[1];
    }
    const t = try b.table(5, .{
        .{ .i64 = @intCast(x.len) },
        .ref,
        .ref,
        if (w.options.codec == .none) .none else .ref,
        if (p.views.items.len == 0) .none else .ref,
    });
    try b.refer(at, t.at);
    for ([_]usize{ t.fields[1], t.fields[2] }, [_][]const [2]i64{ p.nodes.items, p.places.items }) |from, all| {
        const v = try b.vector(from, all.len, 16, 8);
        for (all, 0..) |pair, i| for (pair, 0..) |n, k| std.mem.writeInt(i64, b.out.items[v + 16 * i + 8 * k ..][0..8], n, .little);
    }
    if (w.options.codec != .none) {
        const c = try b.table(2, .{ .{ .i8 = if (w.options.codec == .lz4) 0 else 1 }, .{ .i8 = 0 } });
        try b.refer(t.fields[3], c.at);
    }
    if (p.views.items.len > 0) {
        const v = try b.vector(t.fields[4], p.views.items.len, 8, 8);
        for (p.views.items, 0..) |n, i| std.mem.writeInt(i64, b.out.items[v + 8 * i ..][0..8], n, .little);
    }
    return w.send(b.out.items, p.body.items, p.len);
}

/// Write the end, and the index of a file. Does not flush `out`.
pub fn finish(w: *Writer) Error!void {
    try w.put(&.{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 });
    if (w.options.format == .stream) return;
    _ = w.memory.reset(.retain_capacity);
    var b: flat.Builder = try .init(w.memory.allocator());
    const t = try b.table(4, .{ .{ .i16 = 4 }, .ref, .ref, .ref });
    try b.refer(0, t.at);
    try writeSchema(&b, t.fields[1], w.schema);
    for (t.fields[2..4], [_][]const Block{ w.dictionary_blocks.items, w.batch_blocks.items }) |from, all| {
        const v = try b.vector(from, all.len, 24, 8);
        for (all, 0..) |x, i| {
            const to = b.out.items[v + 24 * i ..][0..24];
            std.mem.writeInt(u64, to[0..8], x.offset, .little);
            std.mem.writeInt(u32, to[8..12], x.metadata, .little);
            std.mem.writeInt(u64, to[16..24], x.body, .little);
        }
    }
    try w.put(b.out.items);
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, std.math.cast(u31, b.out.items.len) orelse return error.MetadataTooLarge, .little);
    try w.put(&n);
    try w.put("ARROW1");
}

fn writeSchema(b: *flat.Builder, from: usize, s: *const arrow.Schema) Error!void {
    const t = try b.table(3, .{ .{ .i16 = 0 }, .ref, if (s.metadata.len > 0) .ref else .none });
    try b.refer(from, t.at);
    try writeFields(b, t.fields[1], s.fields);
    if (s.metadata.len > 0) try writeMetadata(b, t.fields[2], s.metadata);
}

fn writeMetadata(b: *flat.Builder, from: usize, all: []const arrow.KeyValue) Error!void {
    const v = try b.vector(from, all.len, 4, 4);
    for (all, 0..) |*m, i| {
        const t = try b.table(2, .{ .ref, .ref });
        try b.refer(v + 4 * i, t.at);
        try b.string(t.fields[0], m.key);
        try b.string(t.fields[1], m.value);
    }
}

fn writeFields(b: *flat.Builder, from: usize, all: []const Field) Error!void {
    const v = try b.vector(from, all.len, 4, 4);
    for (all, 0..) |*f, i| {
        const t = try b.table(7, .{
            .ref,
            .{ .bool = f.nullable },
            .{ .i8 = @intCast(@intFromEnum(f.type) + 1) },
            .ref,
            if (f.dictionary == null) .none else .ref,
            .ref,
            if (f.metadata.len == 0) .none else .ref,
        });
        try b.refer(v + 4 * i, t.at);
        try b.string(t.fields[0], f.name);
        try writeType(b, t.fields[3], &f.type);
        if (f.dictionary) |*d| {
            const x = try b.table(3, .{ .{ .i64 = d.id }, .ref, .{ .bool = d.ordered } });
            try b.refer(t.fields[4], x.at);
            const index = try b.table(2, .{ .{ .i32 = d.index.bits }, .{ .bool = d.index.signed } });
            try b.refer(x.fields[1], index.at);
        }
        try writeFields(b, t.fields[5], f.children);
        if (f.metadata.len > 0) try writeMetadata(b, t.fields[6], f.metadata);
    }
}

fn writeType(b: *flat.Builder, from: usize, t: *const arrow.Type) Error!void {
    var ids: ?[]const u7 = null;
    var zone: ?[]const u8 = null;
    const slots: [3]Slot = switch (t.*) {
        .int => |x| .{ .{ .i32 = x.bits }, .{ .bool = x.signed }, .none },
        .float => |x| .{ .{ .i16 = @intFromEnum(x) }, .none, .none },
        .decimal => |x| .{ .{ .i32 = x.precision }, .{ .i32 = x.scale }, .{ .i32 = @as(i32, x.bytes) * 8 } },
        .date => |x| .{ .{ .i16 = @intFromEnum(x) }, .none, .none },
        .time => |x| .{ .{ .i16 = @intFromEnum(x.unit) }, .{ .i32 = x.bits }, .none },
        .timestamp => |x| stamp: {
            zone = x.zone;
            break :stamp .{ .{ .i16 = @intFromEnum(x.unit) }, if (x.zone == null) .none else .ref, .none };
        },
        .duration => |x| .{ .{ .i16 = @intFromEnum(x) }, .none, .none },
        .interval => |x| .{ .{ .i16 = @intFromEnum(x) }, .none, .none },
        .@"union" => |x| members: {
            ids = x.ids;
            break :members .{ .{ .i16 = @intFromBool(x.dense) }, .ref, .none };
        },
        .fixed_size_binary, .fixed_size_list => |n| .{ .{ .i32 = n }, .none, .none },
        .map => |x| .{ .{ .bool = x.sorted }, .none, .none },
        else => .{ .none, .none, .none },
    };
    const x = try b.table(3, slots);
    try b.refer(from, x.at);
    if (zone) |z| try b.string(x.fields[1], z);
    if (ids) |all| {
        const v = try b.vector(x.fields[1], all.len, 4, 4);
        for (all, 0..) |id, i| std.mem.writeInt(i32, b.out.items[v + 4 * i ..][0..4], id, .little);
    }
}

test "a schema with a body" {
    const ipc = @import("ipc.zig");
    const gpa = std.testing.allocator;
    for ([_]u64{ 0, 8 }) |body| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var b: flat.Builder = try .init(arena.allocator());
        try writeSchema(&b, try header(&b, 1, body), &.{ .fields = &.{} });
        var head: [8]u8 = @splat(0xff);
        std.mem.writeInt(u32, head[4..], @intCast(b.out.items.len), .little);
        const all = try std.mem.concat(arena.allocator(), u8, &.{ &head, b.out.items, &zeros });
        var in: std.Io.Reader = .fixed(all);
        const got = ipc.Stream.init(gpa, &in, .{});
        if (body == 0) {
            var s = try got;
            s.deinit();
        } else try std.testing.expectError(error.InvalidMetadata, got);
    }
}
