//! Bounded reading and writing of the byte forms QUIC and HTTP/3 share: big-endian integers and
//! the variable-length integer of RFC 9000 section 16. Neither type ever reads or writes past
//! its slice; both report it as an error.
const std = @import("std");

/// The largest value a variable-length integer can hold.
pub const max_varint: u64 = (1 << 62) - 1;

pub const ReadError = error{Truncated};
pub const WriteError = error{NoSpace};

/// Bytes `writeVarint` uses for `v`. `v` must not exceed `max_varint`.
pub fn varintLen(v: u64) usize {
    std.debug.assert(v <= max_varint);
    if (v < 1 << 6) return 1;
    if (v < 1 << 14) return 2;
    if (v < 1 << 30) return 4;
    return 8;
}

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }

    pub fn remaining(r: *const Reader) usize {
        return r.buf.len - r.pos;
    }

    pub fn atEnd(r: *const Reader) bool {
        return r.pos == r.buf.len;
    }

    pub fn rest(r: *Reader) []const u8 {
        defer r.pos = r.buf.len;
        return r.buf[r.pos..];
    }

    pub fn bytes(r: *Reader, n: u64) ReadError![]const u8 {
        if (n > r.remaining()) return error.Truncated;
        const len: usize = @intCast(n);
        defer r.pos += len;
        return r.buf[r.pos..][0..len];
    }

    pub fn array(r: *Reader, comptime n: usize) ReadError![n]u8 {
        return (try r.bytes(n))[0..n].*;
    }

    pub fn byte(r: *Reader) ReadError!u8 {
        return (try r.bytes(1))[0];
    }

    pub fn int(r: *Reader, comptime T: type) ReadError!T {
        const n = @divExact(@bitSizeOf(T), 8);
        return std.mem.readInt(T, (try r.bytes(n))[0..n], .big);
    }

    pub fn varint(r: *Reader) ReadError!u64 {
        const first = try r.byte();
        const more = (@as(usize, 1) << @intCast(first >> 6)) - 1;
        if (more > r.remaining()) {
            r.pos -= 1;
            return error.Truncated;
        }
        var v: u64 = first & 0x3f;
        for (r.buf[r.pos..][0..more]) |b| v = (v << 8) | b;
        r.pos += more;
        return v;
    }

    /// A varint length followed by that many bytes.
    pub fn varBytes(r: *Reader) ReadError![]const u8 {
        const n = try r.varint();
        return r.bytes(n);
    }
};

pub const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn init(buf: []u8) Writer {
        return .{ .buf = buf };
    }

    pub fn remaining(w: *const Writer) usize {
        return w.buf.len - w.pos;
    }

    pub fn written(w: *const Writer) []u8 {
        return w.buf[0..w.pos];
    }

    pub fn bytes(w: *Writer, b: []const u8) WriteError!void {
        if (b.len > w.remaining()) return error.NoSpace;
        @memcpy(w.buf[w.pos..][0..b.len], b);
        w.pos += b.len;
    }

    pub fn byte(w: *Writer, b: u8) WriteError!void {
        try w.bytes(&.{b});
    }

    pub fn int(w: *Writer, comptime T: type, v: T) WriteError!void {
        var tmp: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .big);
        try w.bytes(&tmp);
    }

    pub fn varint(w: *Writer, v: u64) WriteError!void {
        try w.varintSized(v, varintLen(v));
    }

    /// `v` in exactly `n` bytes (1, 2, 4 or 8); longer than needed is allowed by RFC 9000
    /// section 16, and is how a length field is reserved before the length is known.
    pub fn varintSized(w: *Writer, v: u64, n: usize) WriteError!void {
        std.debug.assert(varintLen(v) <= n);
        switch (n) {
            1 => try w.int(u8, @intCast(v)),
            2 => try w.int(u16, @as(u16, @intCast(v)) | 0x4000),
            4 => try w.int(u32, @as(u32, @intCast(v)) | 0x8000_0000),
            8 => try w.int(u64, v | 0xc000_0000_0000_0000),
            else => unreachable,
        }
    }

    pub fn varBytes(w: *Writer, b: []const u8) WriteError!void {
        try w.varint(b.len);
        try w.bytes(b);
    }

    pub fn splat(w: *Writer, b: u8, n: usize) WriteError!void {
        if (n > w.remaining()) return error.NoSpace;
        @memset(w.buf[w.pos..][0..n], b);
        w.pos += n;
    }
};
