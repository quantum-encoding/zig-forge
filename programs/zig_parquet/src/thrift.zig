//! The compact protocol of Apache Thrift, as far as Parquet uses it.
//!
//! A struct says which fields it has in `pub const fields`: tuples of the field's number,
//! its name and `.required` or `.optional`. Optional ones have an optional type. A union
//! has tuples of number and name, and an `unknown: i16` for numbers that are not listed.

const std = @import("std");
const encode = @import("encode.zig");

pub const Error = error{
    /// The input ends inside a value.
    Truncated,
    InvalidThrift,
    /// A field that the format requires is not there.
    MissingField,
    /// Lists take more memory than `Reader.budget`.
    TooLarge,
    OutOfMemory,
};

const Kind = enum(u4) { stop = 0, true = 1, false = 2, i8 = 3, i16 = 4, i32 = 5, i64 = 6, double = 7, binary = 8, list = 9, set = 10, map = 11, @"struct" = 12, uuid = 13, _ };

/// How deep unknown fields may nest. Known ones are as deep as their types.
const skip_depth = 32;

pub const Reader = struct {
    b: []const u8,
    at: usize = 0,
    /// Bytes that lists may still take: a few bytes of input can be a struct of hundreds.
    budget: usize = std.math.maxInt(usize),

    fn byte(r: *Reader) Error!u8 {
        if (r.at == r.b.len) return error.Truncated;
        defer r.at += 1;
        return r.b[r.at];
    }

    fn varint(r: *Reader) Error!u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) : (shift += 7) {
            const c = try r.byte();
            if (shift == 63 and c > 1) return error.InvalidThrift;
            v |= @as(u64, c & 0x7f) << @intCast(shift);
            if (c < 0x80) return v;
        }
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        const v = try r.varint();
        const signed = @as(i64, @bitCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
        return std.math.cast(T, signed) orelse error.InvalidThrift;
    }

    fn take(r: *Reader, n: u64) Error![]const u8 {
        if (n > r.b.len - r.at) return error.Truncated;
        defer r.at += @intCast(n);
        return r.b[r.at..][0..@intCast(n)];
    }

    const Head = struct { kind: Kind, id: i16 };

    fn field(r: *Reader, last: i16) Error!Head {
        const c = try r.byte();
        const kind: Kind = @enumFromInt(@as(u4, @truncate(c)));
        if (kind == .stop) {
            if (c != 0) return error.InvalidThrift;
            return .{ .kind = .stop, .id = 0 };
        }
        const delta = c >> 4;
        const id = if (delta == 0) try r.int(i16) else std.math.add(i16, last, delta) catch return error.InvalidThrift;
        return .{ .kind = kind, .id = id };
    }

    const ListHead = struct { kind: Kind, len: usize };

    fn list(r: *Reader) Error!ListHead {
        const c = try r.byte();
        const n = if (c >> 4 == 15) try r.varint() else c >> 4;
        // Every element takes a byte or more.
        if (n > r.b.len - r.at) return error.Truncated;
        return .{ .kind = @enumFromInt(@as(u4, @truncate(c))), .len = @intCast(n) };
    }

    fn skip(r: *Reader, kind: Kind, element: bool, depth: usize) Error!void {
        if (depth == 0) return error.InvalidThrift;
        switch (kind) {
            // In a field the type is the value.
            .true, .false => if (element) {
                _ = try r.byte();
            },
            .i8 => _ = try r.byte(),
            .i16, .i32, .i64 => _ = try r.varint(),
            .double => _ = try r.take(8),
            .uuid => _ = try r.take(16),
            .binary => _ = try r.take(try r.varint()),
            .list, .set => {
                const h = try r.list();
                for (0..h.len) |_| try r.skip(h.kind, true, depth - 1);
            },
            .map => {
                const n = try r.varint();
                if (n == 0) return;
                if (n > r.b.len - r.at) return error.Truncated;
                const c = try r.byte();
                for (0..@intCast(n)) |_| {
                    try r.skip(@enumFromInt(@as(u4, @truncate(c >> 4))), true, depth - 1);
                    try r.skip(@enumFromInt(@as(u4, @truncate(c))), true, depth - 1);
                }
            },
            .@"struct" => {
                var last: i16 = 0;
                while (true) {
                    const h = try r.field(last);
                    if (h.kind == .stop) return;
                    last = h.id;
                    try r.skip(h.kind, false, depth - 1);
                }
            },
            .stop, _ => return error.InvalidThrift,
        }
    }

    /// Decode a struct or union. Lists come from `arena`; strings are parts of the input.
    pub fn decode(r: *Reader, comptime T: type, arena: std.mem.Allocator) Error!T {
        if (@typeInfo(T) == .@"union") return r.decodeUnion(T, arena);
        var out: T = undefined;
        inline for (T.fields) |f| if (f[2] == .optional) {
            @field(out, f[1]) = null;
        };
        var seen: u32 = 0;
        var last: i16 = 0;
        next: while (true) {
            const h = try r.field(last);
            if (h.kind == .stop) break;
            last = h.id;
            inline for (T.fields, 0..) |f, i| if (h.id == f[0]) {
                const F = Bare(@FieldType(T, f[1]));
                // What has another type than it should is no such field.
                if (!fits(F, h.kind)) break;
                @field(out, f[1]) = try r.value(F, h.kind, false, arena);
                seen |= 1 << i;
                continue :next;
            };
            try r.skip(h.kind, false, skip_depth);
        }
        inline for (T.fields, 0..) |f, i| {
            if (f[2] == .required and seen & 1 << i == 0) return error.MissingField;
        }
        return out;
    }

    fn decodeUnion(r: *Reader, comptime T: type, arena: std.mem.Allocator) Error!T {
        const h = try r.field(0);
        if (h.kind == .stop) return .{ .unknown = 0 };
        const out: T = found: {
            inline for (T.fields) |f| if (h.id == f[0] and h.kind == .@"struct") {
                const F = @FieldType(T, f[1]);
                if (F == void) {
                    try r.skip(h.kind, false, skip_depth);
                    break :found @unionInit(T, f[1], {});
                }
                break :found @unionInit(T, f[1], try r.decode(F, arena));
            };
            try r.skip(h.kind, false, skip_depth);
            break :found .{ .unknown = h.id };
        };
        if ((try r.field(h.id)).kind != .stop) return error.InvalidThrift;
        return out;
    }

    fn value(r: *Reader, comptime T: type, kind: Kind, element: bool, arena: std.mem.Allocator) Error!T {
        switch (T) {
            bool => return if (element) try r.byte() == 1 else kind == .true,
            i8 => return @bitCast(try r.byte()),
            i16, i32, i64 => return r.int(T),
            f64 => return @bitCast(std.mem.readInt(u64, (try r.take(8))[0..8], .little)),
            []const u8 => return r.take(try r.varint()),
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"enum" => return @enumFromInt(try r.int(i32)),
            .@"struct", .@"union" => return r.decode(T, arena),
            .pointer => {
                const E = std.meta.Elem(T);
                const h = try r.list();
                if (h.len == 0) return &.{};
                if (!fits(E, h.kind)) return error.InvalidThrift;
                if (h.len > (r.b.len - r.at) / least(E)) return error.Truncated;
                const size = std.math.mul(usize, h.len, @sizeOf(E)) catch return error.TooLarge;
                if (size > r.budget) return error.TooLarge;
                r.budget -= size;
                const all = try arena.alloc(E, h.len);
                for (all) |*e| e.* = try r.value(E, h.kind, true, arena);
                return all;
            },
            else => comptime unreachable,
        }
    }
};

/// Append a struct or union as `Reader.decode` reads it.
pub fn write(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(v);
    if (@typeInfo(T) == .@"union") {
        inline for (T.fields) |f| if (std.mem.eql(u8, @tagName(v), f[1])) {
            try writeHead(gpa, out, 0, f[0], .@"struct");
            if (@FieldType(T, f[1]) == void) try out.append(gpa, 0) else try write(gpa, out, @field(v, f[1]));
        };
        return out.append(gpa, 0);
    }
    var last: i16 = 0;
    inline for (T.fields) |f| {
        const field = @field(v, f[1]);
        if (if (f[2] == .optional) field else @as(?@TypeOf(field), field)) |x| {
            try writeHead(gpa, out, last, f[0], if (@TypeOf(x) == bool and !x) .false else kindOf(@TypeOf(x)));
            if (@TypeOf(x) != bool) try writeValue(gpa, out, x);
            last = f[0];
        }
    }
    try out.append(gpa, 0);
}

fn writeHead(gpa: std.mem.Allocator, out: *std.ArrayList(u8), last: i16, id: i16, kind: Kind) error{OutOfMemory}!void {
    const k: u8 = @intFromEnum(kind);
    if (id > last and id - last < 16) return out.append(gpa, @as(u8, @intCast(id - last)) << 4 | k);
    try out.append(gpa, k);
    try encode.varint(gpa, out, encode.zigzag(id));
}

fn writeValue(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(v);
    switch (T) {
        // Only as an element: in a field it is part of the head.
        bool => try out.append(gpa, if (v) 1 else 2),
        i8 => try out.append(gpa, @bitCast(v)),
        i16, i32, i64 => try encode.varint(gpa, out, encode.zigzag(v)),
        f64 => try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(v)))),
        []const u8 => {
            try encode.varint(gpa, out, v.len);
            try out.appendSlice(gpa, v);
        },
        else => switch (@typeInfo(T)) {
            .@"enum" => try encode.varint(gpa, out, encode.zigzag(@intFromEnum(v))),
            .@"struct", .@"union" => try write(gpa, out, v),
            .pointer => {
                const k: u8 = @intFromEnum(kindOf(std.meta.Elem(T)));
                if (v.len < 15) try out.append(gpa, @as(u8, @intCast(v.len)) << 4 | k) else {
                    try out.append(gpa, 0xf0 | k);
                    try encode.varint(gpa, out, v.len);
                }
                for (v) |x| try writeValue(gpa, out, x);
            },
            else => comptime unreachable,
        },
    }
}

fn kindOf(comptime T: type) Kind {
    return switch (T) {
        bool => .true,
        i8 => .i8,
        i16 => .i16,
        i32 => .i32,
        i64 => .i64,
        f64 => .double,
        []const u8 => .binary,
        else => switch (@typeInfo(T)) {
            .@"enum" => .i32,
            .@"struct", .@"union" => .@"struct",
            .pointer => .list,
            else => comptime unreachable,
        },
    };
}

fn Bare(comptime T: type) type {
    return if (@typeInfo(T) == .optional) std.meta.Child(T) else T;
}

/// The fewest bytes that a value takes.
fn least(comptime T: type) usize {
    if (@typeInfo(T) != .@"struct") return 1;
    comptime var n = 1;
    inline for (T.fields) |f| if (f[2] == .required) {
        n += if (@FieldType(T, f[1]) == bool) 1 else 2;
    };
    return n;
}

fn fits(comptime T: type, kind: Kind) bool {
    return switch (T) {
        bool => kind == .true or kind == .false,
        i8 => kind == .i8,
        i16 => kind == .i16,
        i32 => kind == .i32,
        i64 => kind == .i64,
        f64 => kind == .double,
        []const u8 => kind == .binary,
        else => switch (@typeInfo(T)) {
            .@"enum" => kind == .i32,
            .@"struct", .@"union" => kind == .@"struct",
            .pointer => kind == .list or kind == .set,
            else => comptime unreachable,
        },
    };
}

const TestPair = struct {
    a: i32,
    list: ?[]const i64,
    pub const fields = .{ .{ 1, "a", .required }, .{ 20, "list", .optional } };
};

fn testDecode(in: []const u8, budget: usize) Error!TestPair {
    const buffer = struct {
        var bytes: [256]u8 align(8) = undefined;
    };
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer.bytes);
    var r: Reader = .{ .b = in, .budget = budget };
    const p = try r.decode(TestPair, fixed.allocator());
    if (r.at != in.len) return error.InvalidThrift;
    return p;
}

test "fields of the compact protocol" {
    const expectError = std.testing.expectError;
    // thrift-compact-protocol.md: 50399 is DF 89 03 as ULEB128, and zigzag makes -1 of 1.
    var r: Reader = .{ .b = &.{ 0xdf, 0x89, 0x03, 0x01 } };
    try std.testing.expectEqual(50399, try r.varint());
    try std.testing.expectEqual(-1, try r.int(i32));

    try std.testing.expectEqual(3, (try testDecode(&.{ 0x15, 6, 0 }, 0)).a);
    // The long form of a field's header has the number as a zigzag integer.
    try std.testing.expectEqual(3, (try testDecode(&.{ 0x05, 2, 6, 0 }, 0)).a);
    // Unknown fields of each type: booleans, i8, i64, double, binary, a list, a map, a struct
    // with a boolean, a UUID.
    try std.testing.expectEqual(3, (try testDecode(&([_]u8{ 0x15, 6 } ++ .{ 0x11, 0x12 } ++ .{ 0x13, 0xff } ++ .{ 0x16, 0x80, 1 } ++
        .{ 0x17, 0, 0, 0, 0, 0, 0, 0, 0 } ++ .{ 0x18, 2, 'a', 'b' } ++ .{ 0x19, 0x21, 1, 2 } ++ .{ 0x1b, 1, 0x85, 1, 'k', 8 } ++ .{ 0x1b, 0 } ++
        .{ 0x1c, 0x11, 0 } ++ .{ 0x1d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ .{0}), 0)).a);
    // Two numbers in field 20, and the memory that they take.
    const two = [_]u8{ 0x15, 6, 0x09, 40, 0x26, 2, 4, 0 };
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, (try testDecode(&two, 16)).list.?);
    try expectError(error.TooLarge, testDecode(&two, 15));
    // As elements of a list, i32 are no i64. An empty list has no elements to be wrong.
    try expectError(error.InvalidThrift, testDecode(&.{ 0x15, 6, 0x09, 40, 0x25, 2, 4, 0 }, 100));
    try std.testing.expectEqual(0, (try testDecode(&.{ 0x15, 6, 0x09, 40, 0x05, 0 }, 100)).list.?.len);
    // A field with another type than it should have is not that field.
    try expectError(error.MissingField, testDecode(&.{ 0x16, 6, 0 }, 0));
    try expectError(error.InvalidThrift, testDecode(&.{ 0x15, 0x80, 0x80, 0x80, 0x80, 0x20, 0 }, 0));
}

test "unknown fields nest only so deep" {
    // Lists of one list each.
    var in: [100]u8 = @splat(0x19);
    in[0..2].* = .{ 0x15, 6 };
    for ([_]usize{ skip_depth, skip_depth + 1 }) |depth| {
        // The field, the lists in it, an empty one, and the end of the struct.
        in[2 + depth] = 0x09;
        in[3 + depth] = 0;
        const got = testDecode(in[0 .. depth + 4], 0);
        if (depth == skip_depth) try std.testing.expectEqual(3, (try got).a) else try std.testing.expectError(error.InvalidThrift, got);
        in[2 + depth] = 0x19;
    }
}

test "what is written is read" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try write(gpa, &out, TestPair{ .a = 3, .list = null });
    try std.testing.expectEqualSlices(u8, &.{ 0x15, 6, 0 }, out.items);
    out.clearRetainingCapacity();
    // The field after the next 15 has the long form of the head, and so has a list of 15.
    const long: [15]i64 = @splat(-1);
    try write(gpa, &out, TestPair{ .a = 3, .list = &long });
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0x15, 6, 0x09, 40, 0xf6, 15 } ++ @as([15]u8, @splat(1)) ++ [_]u8{0}), out.items);
    try std.testing.expectEqualSlices(i64, &long, (try testDecode(out.items, 120)).list.?);
}

test "fields far from each other" {
    const Far = struct {
        a: i32,
        b: i32,
        c: i32,
        const fields = .{ .{ 1, "a", .required }, .{ 16, "b", .required }, .{ 32, "c", .required } };
    };
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try write(gpa, &out, Far{ .a = 1, .b = 2, .c = 3 });
    // 15 fits beside the type, and 16 does not: then the number itself follows.
    try std.testing.expectEqualSlices(u8, &.{ 0x15, 2, 0xf5, 4, 0x05, 64, 6, 0 }, out.items);
}
