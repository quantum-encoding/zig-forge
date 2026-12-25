//! Bounds-checked cursor over untrusted bytes, and the big-endian writer used for every
//! message this library emits.

const std = @import("std");

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub const Error = error{DecodeError};

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn remaining(r: *const Reader) usize {
        return r.bytes.len - r.pos;
    }

    pub fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.remaining()) return error.DecodeError;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    /// A big-endian unsigned integer of `T`'s width (u8, u16, u24, u32).
    pub fn int(r: *Reader, comptime T: type) Error!T {
        const n = @divExact(@bitSizeOf(T), 8);
        const b = try r.take(n);
        return std.mem.readInt(T, b[0..n], .big);
    }

    /// A vector prefixed by a length of `T`'s width.
    pub fn vector(r: *Reader, comptime T: type) Error![]const u8 {
        return r.take(try r.int(T));
    }

    /// The structure must end here: trailing bytes are an error, never ignored.
    pub fn finish(r: *const Reader) Error!void {
        if (r.remaining() != 0) return error.DecodeError;
    }
};

/// Appends to a caller-owned list. Lengths are written as placeholders and patched by `close`,
/// which refuses a body longer than its length field can say.
pub const Writer = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(u8),

    pub const Error = error{ OutOfMemory, InternalError };

    pub fn raw(w: Writer, b: []const u8) Error!void {
        try w.list.appendSlice(w.gpa, b);
    }

    pub fn int(w: Writer, comptime T: type, v: T) Error!void {
        var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try w.raw(&b);
    }

    pub fn vector(w: Writer, comptime T: type, b: []const u8) Error!void {
        try w.int(T, std.math.cast(T, b.len) orelse return error.InternalError);
        try w.raw(b);
    }

    /// Open a length-prefixed block; returns the mark to hand to `close`.
    pub fn open(w: Writer, comptime T: type) Error!usize {
        const mark = w.list.items.len;
        try w.int(T, 0);
        return mark;
    }

    pub fn close(w: Writer, comptime T: type, mark: usize) Error!void {
        const n = @divExact(@bitSizeOf(T), 8);
        const body = w.list.items.len - mark - n;
        const len = std.math.cast(T, body) orelse return error.InternalError;
        std.mem.writeInt(T, w.list.items[mark..][0..n], len, .big);
    }
};

test "a vector longer than its input is refused" {
    var r = Reader.init(&.{ 0x00, 0x05, 1, 2 });
    try std.testing.expectError(error.DecodeError, r.vector(u16));
    var t = Reader.init(&.{ 0x01, 0xaa, 0xbb });
    _ = try t.vector(u8);
    try std.testing.expectError(error.DecodeError, t.finish());
}
