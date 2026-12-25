//! Reads Arrow's IPC format: streams of messages, and files, which have an index as well.

const std = @import("std");
const flat = @import("flat.zig");
const arrow = @import("arrow.zig");
const lz4 = @import("lz4.zig");
const Codec = @import("codec.zig").Codec;
const Source = @import("Source.zig");

pub const Writer = @import("IpcWriter.zig");

const Allocator = std.mem.Allocator;
const Array = arrow.Array;
const Field = arrow.Field;

pub const Options = struct {
    /// Of a message or footer.
    metadata_max: u32 = 64 << 20,
    /// Of the body of a message, as it is and decompressed.
    body_max: usize = 1 << 30,
    /// Memory for all dictionaries together, their arrays as well.
    dictionaries_max: usize = 1 << 30,
};

pub const Error = arrow.SchemaError || arrow.Array.Error || error{
    /// Neither a stream nor a file of Arrow.
    NotArrow,
    /// It ends in the middle.
    Truncated,
    /// More than the options allow.
    TooLarge,
    UnsupportedVersion,
    /// A tensor, or a kind of message that is not known here.
    UnsupportedMessage,
    UnsupportedCodec,
    /// A message that is not allowed where it is.
    UnexpectedMessage,
    InvalidCompressedData,
    /// Dictionaries that no field has, or that contradict each other.
    InvalidDictionary,
};

const Kind = enum(u8) { schema = 1, dictionary = 2, batch = 3, _ };

const Message = struct {
    kind: Kind,
    header: flat.Table,
    body: u64,
    old: bool,

    fn init(b: []const u8) Error!Message {
        const t: flat.Table = try .root(b);
        const old = switch (try t.get(i16, 0, 0)) {
            3 => true,
            4 => false,
            else => return error.UnsupportedVersion,
        };
        return .{
            .kind = @enumFromInt(try t.get(u8, 1, 0)),
            .header = try t.table(2) orelse return error.InvalidMetadata,
            .body = std.math.cast(u64, try t.get(i64, 3, 0)) orelse return error.InvalidMetadata,
            .old = old,
        };
    }
};

/// The schema, and what comes before the batches.
const Shared = struct {
    gpa: Allocator,
    options: Options,
    /// For the schema.
    arena: std.heap.ArenaAllocator,
    schema: arrow.Schema = .{ .fields = &.{} },
    endian: std.builtin.Endian = .little,
    dictionaries: std.AutoHashMapUnmanaged(i64, *Entry) = .empty,
    held: usize = 0,
    codec: Codec,

    /// `field` is one of those that have the dictionary.
    const Entry = struct {
        field: *const Field,
        dictionary: arrow.Dictionary = .{},
        memory: std.heap.ArenaAllocator,
        held: usize = 0,
    };

    fn init(gpa: Allocator, options: Options) Shared {
        return .{ .gpa = gpa, .options = options, .arena = .init(gpa), .codec = .{ .gpa = gpa } };
    }

    fn deinit(s: *Shared) void {
        var i = s.dictionaries.valueIterator();
        while (i.next()) |e| e.*.memory.deinit();
        s.dictionaries.deinit(s.gpa);
        s.codec.deinit();
        s.arena.deinit();
        s.* = undefined;
    }

    /// `b` is the metadata that `t` is in.
    fn setSchema(s: *Shared, t: *const flat.Table) Error!void {
        const arena = s.arena.allocator();
        // Names point into the metadata.
        const copy: flat.Table = .{ .b = try arena.dupe(u8, t.b), .at = t.at, .fields = t.fields, .len = t.len };
        s.schema, s.endian = try arrow.readSchema(arena, &copy);
        try s.gather(s.schema.fields);
    }

    fn gather(s: *Shared, fields: []const Field) Error!void {
        for (fields) |*f| {
            if (f.dictionary) |d| {
                const got = try s.dictionaries.getOrPut(s.gpa, d.id);
                if (got.found_existing) {
                    if (!got.value_ptr.*.field.sameValues(f)) return error.InvalidDictionary;
                } else {
                    errdefer s.dictionaries.removeByPtr(got.key_ptr);
                    const e = try s.arena.allocator().create(Entry);
                    e.* = .{ .field = f, .memory = .init(s.gpa) };
                    got.value_ptr.* = e;
                }
            }
            try s.gather(f.children);
        }
    }

    /// Take a dictionary, or a part of one.
    fn learn(s: *Shared, m: *const Message, body: []const u8) Error!void {
        const e = s.dictionaries.get(try m.header.get(i64, 0, 0)) orelse return error.InvalidDictionary;
        const data = try m.header.table(1) orelse return error.InvalidMetadata;
        if (!try m.header.get(bool, 2, false)) {
            e.dictionary = .{ .version = e.dictionary.version +% 1 };
            _ = e.memory.reset(.free_all);
            s.count(e);
        }
        errdefer s.count(e);
        const a = e.memory.allocator();
        // Bodies do not outlive their message, but this does.
        const left = s.options.dictionaries_max -| s.held;
        if (body.len > left) return error.TooLarge;
        const own = try a.dupe(u8, body);
        var d: Decoder = .{ .s = s, .arena = a, .body = own, .old = m.old, .room = left - body.len };
        const all = try d.batch(&data, e.field[0..1], true);
        try e.dictionary.add(a, all.columns[0]);
        // Empty parts, too, have arrays, one for each field in them.
        s.count(e);
        if (s.held > s.options.dictionaries_max) return error.TooLarge;
    }

    fn count(s: *Shared, e: *Entry) void {
        s.held -= e.held;
        e.held = e.memory.queryCapacity();
        s.held += e.held;
    }

    fn batch(s: *Shared, arena: Allocator, m: *const Message, body: []const u8) Error!arrow.Batch {
        var d: Decoder = .{ .s = s, .arena = arena, .body = body, .old = m.old, .room = s.options.body_max };
        return d.batch(&m.header, s.schema.fields, false);
    }
};

/// Takes the body of a message apart.
const Decoder = struct {
    s: *Shared,
    arena: Allocator,
    body: []const u8,
    old: bool,
    /// Bytes that may still be decompressed.
    room: usize,
    nodes: flat.Vector = undefined,
    node: usize = 0,
    buffers: flat.Vector = undefined,
    next: usize = 0,
    variadic: ?flat.Vector = null,
    view: usize = 0,
    codec: enum { none, lz4, zstd } = .none,

    const none: flat.Vector = .{ .b = &.{}, .at = 0, .len = 0, .size = 1 };

    fn batch(d: *Decoder, t: *const flat.Table, fields: []const Field, values: bool) Error!arrow.Batch {
        const len = std.math.cast(usize, try t.get(i64, 0, 0)) orelse return error.InvalidArray;
        d.nodes = try t.vector(1, 16) orelse none;
        d.buffers = try t.vector(2, 16) orelse none;
        d.variadic = try t.vector(4, 8);
        if (try t.table(3)) |c| {
            if (try c.get(i8, 1, 0) != 0) return error.UnsupportedCodec;
            d.codec = switch (try c.get(i8, 0, 0)) {
                0 => .lz4,
                1 => .zstd,
                else => return error.UnsupportedCodec,
            };
        }
        const columns = try d.arena.alloc(Array, fields.len);
        for (columns, fields) |*c, *f| {
            c.* = try d.array(f, values);
            if (c.len != len) return error.InvalidArray;
        }
        if (d.node != d.nodes.len or d.next != d.buffers.len) return error.InvalidArray;
        return .{ .len = len, .columns = columns };
    }

    /// `values`: those of its dictionary, not the indices.
    fn array(d: *Decoder, f: *const Field, values: bool) Error!Array {
        if (d.node == d.nodes.len) return error.InvalidArray;
        const len = std.math.cast(usize, d.nodes.get(i64, d.node, 0)) orelse return error.InvalidArray;
        const nulls = std.math.cast(usize, d.nodes.get(i64, d.node, 8)) orelse return error.InvalidArray;
        d.node += 1;
        if (nulls > len) return error.InvalidArray;
        var a: Array = .{ .field = f, .len = len };
        if (f.dictionary != null and !values) {
            a.dictionary = &d.s.dictionaries.get(f.dictionary.?.id).?.dictionary;
            try d.valid(&a, nulls);
            a.data = try d.buffer(&.{f.dictionary.?.index.bits / 8});
            try a.check();
            return a;
        }
        const t = &f.type;
        const layout = t.layout();
        if (layout.validity) try d.valid(&a, nulls) else if (t.* == .@"union" and d.old) {
            // Before version 5, unions could be null themselves.
            _ = try d.buffer(&.{});
            if (nulls != 0) return error.UnsupportedVersion;
        }
        // Type ids come before offsets, but the bytes of strings after them.
        if (t.* == .@"union") a.data = try d.buffer(&.{});
        if (layout.offsets) a.offsets = try d.buffer(&.{@intCast(t.offsetWidth().?)});
        if (layout.sizes) a.sizes = try d.buffer(&.{@intCast(t.offsetWidth().?)});
        if (layout.data and t.* != .@"union") a.data = try d.buffer(switch (t.*) {
            .bool, .binary, .utf8, .large_binary, .large_utf8, .fixed_size_binary => &.{},
            .binary_view, .utf8_view => &.{0},
            .interval => |x| if (x == .month_day_nano) &.{ 4, 4, 8 } else &.{4},
            else => &.{@intCast(t.width().?)},
        });
        if (layout.views) {
            const counts = d.variadic orelse return error.InvalidArray;
            if (d.view == counts.len) return error.InvalidArray;
            const n = counts.get(i64, d.view, 0);
            d.view += 1;
            if (n < 0 or n > d.buffers.len - d.next) return error.InvalidArray;
            const all = try d.arena.alloc([]const u8, @intCast(n));
            for (all) |*b| b.* = try d.buffer(&.{});
            a.buffers = all;
        }
        if (f.children.len > 0) {
            const children = try d.arena.alloc(Array, f.children.len);
            for (children, f.children) |*c, *x| c.* = try d.array(x, false);
            a.children = children;
        }
        try a.check();
        return a;
    }

    fn valid(d: *Decoder, a: *Array, nulls: usize) Error!void {
        const b = try d.buffer(&.{});
        if (nulls == 0) return;
        if (b.len < arrow.bitmap(a.len)) return error.InvalidArray;
        a.validity = b;
    }

    /// The next buffer. `parts` are the sizes of the numbers in it, over and over, where their
    /// order of bytes matters; 0 stands for a view.
    fn buffer(d: *Decoder, parts: []const u8) Error![]const u8 {
        if (d.next == d.buffers.len) return error.InvalidArray;
        const from = d.buffers.get(i64, d.next, 0);
        const len = d.buffers.get(i64, d.next, 8);
        d.next += 1;
        if (from < 0 or len < 0 or from > d.body.len or len > d.body.len - @as(usize, @intCast(from))) return error.InvalidArray;
        var b = d.body[@intCast(from)..][0..@intCast(len)];
        if (d.codec != .none and b.len > 0) {
            if (b.len < 8) return error.InvalidCompressedData;
            const plain = std.mem.readInt(i64, b[0..8], .little);
            b = b[8..];
            if (plain != -1) {
                const n = std.math.cast(usize, plain) orelse return error.InvalidCompressedData;
                if (n > d.room) return error.TooLarge;
                if (!Codec.plausible(if (d.codec == .lz4) .lz4_raw else .zstd, b.len, n)) return error.InvalidCompressedData;
                d.room -= n;
                const out = try d.arena.alloc(u8, n);
                if (d.codec == .lz4) {
                    lz4.decodeFrame(b, out) catch return error.InvalidCompressedData;
                } else d.s.codec.decode(.zstd, b, out) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidCompressedData;
                b = out;
            }
        }
        if (d.s.endian == .little or parts.len == 0 or parts.len == 1 and parts[0] == 1) return b;
        if (b.len > d.room) return error.TooLarge;
        d.room -= b.len;
        const out = try d.arena.dupe(u8, b);
        turn(out, parts);
        return out;
    }

    fn turn(b: []u8, parts: []const u8) void {
        var at: usize = 0;
        while (true) for (parts) |n| {
            if (n == 0) {
                if (b.len - at < 16) return;
                std.mem.reverse(u8, b[at..][0..4]);
                if (std.mem.readInt(i32, b[at..][0..4], .little) > 12) {
                    std.mem.reverse(u8, b[at + 8 ..][0..4]);
                    std.mem.reverse(u8, b[at + 12 ..][0..4]);
                }
                at += 16;
            } else {
                if (b.len - at < n) return;
                std.mem.reverse(u8, b[at..][0..n]);
                at += n;
            }
        };
    }
};

/// Batches one after the other, from anywhere that can be read from.
pub const Stream = struct {
    shared: Shared,
    in: *std.Io.Reader,
    /// For the message and the batch from it.
    memory: std.heap.ArenaAllocator,
    ended: bool = false,

    pub const StreamError = Error || error{ReadFailed};

    pub fn init(gpa: Allocator, in: *std.Io.Reader, options: Options) StreamError!Stream {
        var s: Stream = .{ .shared = .init(gpa, options), .in = in, .memory = .init(gpa) };
        errdefer s.deinit();
        const b = try s.metadata() orelse return error.Truncated;
        const m: Message = try .init(b);
        if (m.kind != .schema) return error.UnexpectedMessage;
        if (m.body != 0) return error.InvalidMetadata;
        try s.shared.setSchema(&m.header);
        return s;
    }

    pub fn deinit(s: *Stream) void {
        s.shared.deinit();
        s.memory.deinit();
        s.* = undefined;
    }

    pub fn schema(s: *const Stream) *const arrow.Schema {
        return &s.shared.schema;
    }

    /// Good until the next call.
    pub fn next(s: *Stream) StreamError!?arrow.Batch {
        while (!s.ended) {
            _ = s.memory.reset(.retain_capacity);
            const b = try s.metadata() orelse break;
            const m: Message = try .init(b);
            if (m.body > s.shared.options.body_max) return error.TooLarge;
            const body = try s.take(@intCast(m.body));
            switch (m.kind) {
                .dictionary => try s.shared.learn(&m, body),
                .batch => return try s.shared.batch(s.memory.allocator(), &m, body),
                .schema => return error.UnexpectedMessage,
                _ => return error.UnsupportedMessage,
            }
        }
        s.ended = true;
        return null;
    }

    fn metadata(s: *Stream) StreamError!?[]const u8 {
        var n = s.in.takeInt(u32, .little) catch |e| switch (e) {
            error.ReadFailed => return error.ReadFailed,
            // The mark of the end can be left out, but not a part of it.
            error.EndOfStream => return if (s.in.bufferedLen() == 0) null else error.Truncated,
        };
        // Before version 0.15 there was only the length.
        const marked = n == 0xffffffff;
        if (marked) n = s.in.takeInt(u32, .little) catch |e| return short(e);
        if (n == 0) return null;
        // Without the mark it can be the beginning of anything.
        if (n > s.shared.options.metadata_max) return if (marked) error.TooLarge else error.NotArrow;
        return try s.take(n);
    }

    fn short(e: std.Io.Reader.Error) StreamError {
        return if (e == error.EndOfStream) error.Truncated else error.ReadFailed;
    }

    /// Memory is taken as the bytes come, not because someone says that they will.
    fn take(s: *Stream, n: usize) StreamError![]const u8 {
        const a = s.memory.allocator();
        var all: std.ArrayList(u8) = .empty;
        while (all.items.len < n) {
            const more = @min(n - all.items.len, @max(64 << 10, all.items.len));
            s.in.readSliceAll(try all.addManyAsSlice(a, more)) catch |e| return short(e);
        }
        return all.items;
    }
};

/// Batches by their number. The source has to live as long as this.
pub const File = struct {
    shared: Shared,
    source: *const Source,
    batches: []const Block,

    const Block = struct { offset: u64, metadata: u32, body: u64 };

    pub const FileError = Error || Source.Error;

    const magic = "ARROW1";

    pub fn open(gpa: Allocator, source: *const Source, options: Options) FileError!File {
        var tail: [10]u8 = undefined;
        var head: [8]u8 = undefined;
        if (source.size < head.len + tail.len) return error.NotArrow;
        try source.read(0, &head);
        try source.read(source.size - tail.len, &tail);
        if (!std.mem.eql(u8, head[0..6], magic) or !std.mem.eql(u8, tail[4..], magic)) return error.NotArrow;
        const n = std.mem.readInt(u32, tail[0..4], .little);
        if (n > source.size - head.len - tail.len) return error.InvalidMetadata;
        if (n > options.metadata_max) return error.TooLarge;

        var f: File = .{ .shared = .init(gpa, options), .source = source, .batches = &.{} };
        errdefer f.shared.deinit();
        const arena = f.shared.arena.allocator();
        const footer = try arena.alloc(u8, n);
        const end = source.size - tail.len - n;
        try source.read(end, footer);
        const t: flat.Table = try .root(footer);
        // Its version is not looked at: Java wrote none before 1.0. Each message has one.
        try f.shared.setSchema(&(try t.table(1) orelse return error.InvalidMetadata));
        const dictionaries = try blocks(arena, &t, 2, end);
        f.batches = try blocks(arena, &t, 3, end);
        for (dictionaries) |*b| {
            var memory: std.heap.ArenaAllocator = .init(gpa);
            defer memory.deinit();
            const m, const body = try f.message(memory.allocator(), b);
            if (m.kind != .dictionary) return error.UnexpectedMessage;
            try f.shared.learn(&m, body);
        }
        return f;
    }

    pub fn deinit(f: *File) void {
        f.shared.deinit();
        f.* = undefined;
    }

    pub fn schema(f: *const File) *const arrow.Schema {
        return &f.shared.schema;
    }

    fn blocks(arena: Allocator, t: *const flat.Table, id: u16, end: u64) FileError![]const Block {
        const v = try t.vector(id, 24) orelse return &.{};
        const all = try arena.alloc(Block, v.len);
        for (all, 0..) |*b, i| {
            const offset = v.get(i64, i, 0);
            const metadata = v.get(i32, i, 8);
            const body = v.get(i64, i, 16);
            if (offset < 0 or metadata < 8 or body < 0) return error.InvalidMetadata;
            b.* = .{ .offset = @intCast(offset), .metadata = @intCast(metadata), .body = @intCast(body) };
            if (b.offset > end or b.metadata > end - b.offset or b.body > end - b.offset - b.metadata) return error.InvalidMetadata;
        }
        return all;
    }

    /// Batch `i`. Its arrays are in `arena`, or in the source if that is in memory.
    pub fn batch(f: *File, arena: Allocator, i: usize) FileError!arrow.Batch {
        const m, const body = try f.message(arena, &f.batches[i]);
        if (m.kind != .batch) return error.UnexpectedMessage;
        return f.shared.batch(arena, &m, body);
    }

    fn get(f: *const File, arena: Allocator, offset: u64, n: usize) FileError![]const u8 {
        if (f.source.from == .memory) return f.source.from.memory[@intCast(offset)..][0..n];
        const b = try arena.alloc(u8, n);
        try f.source.read(offset, b);
        return b;
    }

    fn message(f: *const File, arena: Allocator, b: *const Block) FileError!struct { Message, []const u8 } {
        if (b.metadata > f.shared.options.metadata_max or b.body > f.shared.options.body_max) return error.TooLarge;
        const all = try f.get(arena, b.offset, b.metadata);
        const new = std.mem.readInt(u32, all[0..4], .little) == 0xffffffff;
        const head: usize = if (new) 8 else 4;
        const n = std.mem.readInt(u32, all[head - 4 ..][0..4], .little);
        if (n > all.len - head) return error.InvalidMetadata;
        const m: Message = try .init(all[head..][0..n]);
        if (m.body > b.body) return error.InvalidMetadata;
        return .{ m, try f.get(arena, b.offset + b.metadata, @intCast(m.body)) };
    }
};
