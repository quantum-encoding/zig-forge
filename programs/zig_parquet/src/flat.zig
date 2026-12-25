//! FlatBuffers, as far as Arrow's metadata needs them. Reading trusts no offset; writing puts
//! each table before what it refers to.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Error = error{InvalidMetadata};

fn int(comptime T: type, b: []const u8, at: usize) Error!T {
    if (at > b.len or b.len - at < @sizeOf(T)) return error.InvalidMetadata;
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

/// Where the offset at `at` leads to.
fn follow(b: []const u8, at: usize) Error!usize {
    // No overflow: `at` is inside of the bytes, and those are fewer than 2^63.
    return at + try int(u32, b, at);
}

pub const Table = struct {
    b: []const u8,
    at: usize,
    fields: usize,
    /// Bytes of the offsets of its fields.
    len: u16,

    pub fn root(b: []const u8) Error!Table {
        return .init(b, try follow(b, 0));
    }

    fn init(b: []const u8, at: usize) Error!Table {
        const fields = std.math.cast(usize, @as(i64, @intCast(at)) - try int(i32, b, at)) orelse return error.InvalidMetadata;
        const len = try int(u16, b, fields);
        if (len < 4 or len % 2 != 0 or len > b.len - fields) return error.InvalidMetadata;
        return .{ .b = b, .at = at, .fields = fields, .len = len };
    }

    /// Where a field is, if it is there.
    fn field(t: *const Table, id: u16) Error!?usize {
        const slot = 4 + 2 * @as(usize, id);
        if (slot >= t.len) return null;
        const offset = try int(u16, t.b, t.fields + slot);
        return if (offset == 0) null else t.at + offset;
    }

    pub fn has(t: *const Table, id: u16) Error!bool {
        return try t.field(id) != null;
    }

    pub fn get(t: *const Table, comptime T: type, id: u16, default: T) Error!T {
        const at = try t.field(id) orelse return default;
        if (T == bool) return try int(u8, t.b, at) != 0;
        return int(T, t.b, at);
    }

    pub fn table(t: *const Table, id: u16) Error!?Table {
        const at = try t.field(id) orelse return null;
        return try .init(t.b, try follow(t.b, at));
    }

    pub fn string(t: *const Table, id: u16) Error!?[]const u8 {
        const v = try t.vector(id, 1) orelse return null;
        return v.bytes();
    }

    /// Elements have `size` bytes each. Those of tables are offsets, of 4 bytes.
    pub fn vector(t: *const Table, id: u16, size: usize) Error!?Vector {
        const at = try follow(t.b, try t.field(id) orelse return null);
        const len = try int(u32, t.b, at);
        if (len > (t.b.len - at - 4) / size) return error.InvalidMetadata;
        return .{ .b = t.b, .at = at + 4, .len = len, .size = size };
    }
};

pub const Vector = struct {
    b: []const u8,
    at: usize,
    len: usize,
    size: usize,

    pub fn bytes(v: *const Vector) []const u8 {
        return v.b[v.at..][0 .. v.len * v.size];
    }

    /// An integer at `offset` in element `i`.
    pub fn get(v: *const Vector, comptime T: type, i: usize, offset: usize) T {
        return std.mem.readInt(T, v.bytes()[i * v.size + offset ..][0..@sizeOf(T)], .little);
    }

    pub fn table(v: *const Vector, i: usize) Error!Table {
        std.debug.assert(i < v.len and v.size == 4);
        return .init(v.b, try follow(v.b, v.at + i * 4));
    }
};

pub const Builder = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    pub const Slot = union(enum) {
        none,
        bool: bool,
        i8: i8,
        i16: i16,
        i32: i32,
        i64: i64,
        /// An offset, to be set with `refer`.
        ref,
    };

    /// Begin with the offset of the root.
    pub fn init(gpa: Allocator) error{OutOfMemory}!Builder {
        var b: Builder = .{ .gpa = gpa };
        try b.out.appendNTimes(gpa, 0, 4);
        return b;
    }

    pub fn deinit(b: *Builder) void {
        b.out.deinit(b.gpa);
    }

    /// Up to a multiple of `n`, after `extra` more bytes.
    fn pad(b: *Builder, n: usize, extra: usize) error{OutOfMemory}!void {
        const at = b.out.items.len + extra;
        try b.out.appendNTimes(b.gpa, 0, std.mem.alignForward(usize, at, n) - at);
    }

    /// Write a table and say where each of its fields is.
    pub fn table(b: *Builder, comptime n: usize, slots: [n]Slot) error{OutOfMemory}!struct { at: usize, fields: [n]usize } {
        // The table is aligned to 8 bytes, and its fields, the largest first, by themselves.
        const head = 4 + 2 * n;
        try b.pad(8, head);
        const from = b.out.items.len;
        const at = from + head;
        var where: [n]usize = @splat(0);
        var len: usize = 4;
        // The first four bytes are the way to the offsets, so the next four come before those of 8.
        for ([_]usize{ 4, 8, 2, 1 }) |size| {
            for (slots, &where) |s, *w| if (sizeOf(s) == size) {
                len = std.mem.alignForward(usize, len, size);
                w.* = len;
                len += size;
            };
        }
        try b.out.appendNTimes(b.gpa, 0, head + len);
        const to = b.out.items[from..];
        std.mem.writeInt(u16, to[0..2], @intCast(head), .little);
        std.mem.writeInt(u16, to[2..4], @intCast(len), .little);
        std.mem.writeInt(i32, to[head..][0..4], @intCast(head), .little);
        for (slots, where, 0..) |s, w, i| {
            std.mem.writeInt(u16, to[4 + 2 * i ..][0..2], @intCast(w), .little);
            const f = to[head + w ..];
            switch (s) {
                .none, .ref => {},
                .bool => |v| f[0] = @intFromBool(v),
                inline .i8, .i16, .i32, .i64 => |v| std.mem.writeInt(@TypeOf(v), f[0..@sizeOf(@TypeOf(v))], v, .little),
            }
        }
        for (&where) |*w| w.* += at;
        return .{ .at = at, .fields = where };
    }

    fn sizeOf(s: Slot) usize {
        return switch (s) {
            .none => 0,
            .bool, .i8 => 1,
            .i16 => 2,
            .i32, .ref => 4,
            .i64 => 8,
        };
    }

    /// Let the offset at `from` lead to `to`.
    pub fn refer(b: *Builder, from: usize, to: usize) error{MetadataTooLarge}!void {
        const n = std.math.cast(u31, to - from) orelse return error.MetadataTooLarge;
        std.mem.writeInt(u32, b.out.items[from..][0..4], n, .little);
    }

    pub fn string(b: *Builder, from: usize, s: []const u8) error{ OutOfMemory, MetadataTooLarge }!void {
        const to = try b.vector(from, s.len, 1, 4);
        @memcpy(b.out.items[to..][0..s.len], s);
        // Strings end with a zero that is not in their length.
        try b.out.append(b.gpa, 0);
    }

    /// Room for `len` elements that are aligned to `alignment`.
    pub fn vector(b: *Builder, from: usize, len: usize, size: usize, alignment: usize) error{ OutOfMemory, MetadataTooLarge }!usize {
        try b.pad(@max(4, alignment), 4);
        const at = b.out.items.len;
        const n = std.math.cast(u31, len) orelse return error.MetadataTooLarge;
        try b.out.appendNTimes(b.gpa, 0, 4 + len * size);
        std.mem.writeInt(u32, b.out.items[at..][0..4], n, .little);
        try b.refer(from, at);
        return at + 4;
    }
};

test "what is written is read" {
    const gpa = std.testing.allocator;
    var b: Builder = try .init(gpa);
    defer b.deinit();
    const t = try b.table(6, .{ .{ .i16 = -4 }, .none, .{ .i64 = 1 << 40 }, .{ .bool = true }, .ref, .ref });
    try b.refer(0, t.at);
    try b.string(t.fields[4], "name");
    const v = try b.vector(t.fields[5], 2, 4, 4);
    for (0..2) |i| {
        const c = try b.table(1, .{.{ .i32 = @intCast(i + 7) }});
        try b.refer(v + 4 * i, c.at);
    }
    const all = b.out.items;
    const r: Table = try .root(all);
    // The format wants everything at a multiple of its size.
    try std.testing.expectEqual(0, r.at % 8);
    try std.testing.expectEqual(0, (try r.field(2)).? % 8);
    try std.testing.expectEqual(-4, try r.get(i16, 0, 0));
    try std.testing.expectEqual(5, try r.get(i32, 1, 5));
    try std.testing.expectEqual(1 << 40, try r.get(i64, 2, 0));
    try std.testing.expect(try r.get(bool, 3, false));
    try std.testing.expectEqualStrings("name", (try r.string(4)).?);
    try std.testing.expectEqual(null, try r.string(6));
    const list = (try r.vector(5, 4)).?;
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqual(8, try (try list.table(1)).get(i32, 0, 0));

    // Whatever is changed or cut off, nothing outside is read.
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..20_000) |_| {
        const n = if (random.boolean()) all.len else random.uintLessThan(usize, all.len);
        const copy = try gpa.dupe(u8, all[0..n]);
        defer gpa.free(copy);
        for (0..random.uintLessThan(usize, 4)) |_| if (n > 0) {
            copy[random.uintLessThan(usize, n)] = random.int(u8);
        };
        everything(copy) catch {};
    }
}

fn everything(b: []const u8) !void {
    const r: Table = try .root(b);
    for (0..8) |id| {
        _ = r.get(i64, @intCast(id), 0) catch {};
        if (r.string(@intCast(id)) catch null) |s| std.mem.doNotOptimizeAway(std.hash.Crc32.hash(s));
        if (r.vector(@intCast(id), 4) catch null) |v| for (0..v.len) |i| {
            std.mem.doNotOptimizeAway(v.get(i32, i, 0));
            const t = v.table(i) catch continue;
            _ = t.get(i64, 0, 0) catch {};
        };
        if (r.table(@intCast(id)) catch null) |t| _ = t.get(i64, 0, 0) catch {};
    }
}

test "elements lie where their size wants it" {
    const gpa = std.testing.allocator;
    var b: Builder = try .init(gpa);
    defer b.out.deinit(gpa);
    const t = try b.table(3, .{ .ref, .ref, .ref });
    try b.refer(0, t.at);
    for (t.fields[1..], [_]usize{ 4, 8 }) |from, alignment| for (0..9) |n| {
        try b.string(t.fields[0], "abcdefgh"[0..n]);
        try std.testing.expectEqual(0, try b.vector(from, 1, alignment, alignment) % alignment);
    };
}
