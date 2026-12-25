//! The data types of RFC 4251 section 5, read from and written to memory the caller owns.
//! A length read from the peer is only ever compared with what is left, never allocated.

const std = @import("std");

pub const Error = error{Malformed};

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }

    pub fn rest(r: *const Reader) []const u8 {
        return r.buf[r.pos..];
    }

    pub fn bytes(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.buf.len - r.pos) return error.Malformed;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }

    pub fn array(r: *Reader, comptime n: usize) Error![n]u8 {
        return (try r.bytes(n))[0..n].*;
    }

    pub fn byte(r: *Reader) Error!u8 {
        return (try r.bytes(1))[0];
    }

    /// "All non-zero values MUST be interpreted as TRUE."
    pub fn boolean(r: *Reader) Error!bool {
        return try r.byte() != 0;
    }

    pub fn int(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, &(try r.array(4)), .big);
    }

    pub fn int64(r: *Reader) Error!u64 {
        return std.mem.readInt(u64, &(try r.array(8)), .big);
    }

    pub fn string(r: *Reader) Error![]const u8 {
        return r.bytes(try r.int());
    }

    /// A string whose length is part of the format.
    pub fn stringOf(r: *Reader, comptime n: usize) Error![n]u8 {
        const s = try r.string();
        if (s.len != n) return error.Malformed;
        return s[0..n].*;
    }

    /// Checked: names are printable US-ASCII and not empty.
    pub fn nameList(r: *Reader) Error!NameList {
        const s = try r.string();
        if (s.len == 0) return .{ .text = s };
        var previous: u8 = ',';
        for (s) |c| {
            if (c <= ' ' or c >= 0x7f) return error.Malformed;
            if (c == ',' and previous == ',') return error.Malformed;
            previous = c;
        }
        if (previous == ',') return error.Malformed;
        return .{ .text = s };
    }

    /// Nothing may follow what was read.
    pub fn end(r: *const Reader) Error!void {
        if (r.pos != r.buf.len) return error.Malformed;
    }
};

pub const NameList = struct {
    text: []const u8,

    pub fn iterator(l: NameList) Iterator {
        return .{ .left = l.text };
    }

    pub fn contains(l: NameList, name: []const u8) bool {
        var it = l.iterator();
        while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    pub fn first(l: NameList) []const u8 {
        var it = l.iterator();
        return it.next() orelse "";
    }

    pub const Iterator = struct {
        left: []const u8,

        pub fn next(it: *Iterator) ?[]const u8 {
            if (it.left.len == 0) return null;
            const n = std.mem.indexOfScalar(u8, it.left, ',') orelse it.left.len;
            const name = it.left[0..n];
            it.left = it.left[@min(n + 1, it.left.len)..];
            return name;
        }
    };
};

/// Writes into a buffer of fixed size, so that nothing secret is left behind by a reallocation.
pub const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    pub const Full = error{MessageTooLong};

    pub fn init(buf: []u8) Writer {
        return .{ .buf = buf };
    }

    pub fn written(w: *const Writer) []u8 {
        return w.buf[0..w.pos];
    }

    /// Space for `n` bytes, which the caller fills.
    pub fn space(w: *Writer, n: usize) Full![]u8 {
        if (n > w.buf.len - w.pos) return error.MessageTooLong;
        defer w.pos += n;
        return w.buf[w.pos..][0..n];
    }

    pub fn bytes(w: *Writer, b: []const u8) Full!void {
        @memcpy(try w.space(b.len), b);
    }

    pub fn byte(w: *Writer, b: u8) Full!void {
        (try w.space(1))[0] = b;
    }

    pub fn boolean(w: *Writer, b: bool) Full!void {
        try w.byte(@intFromBool(b));
    }

    pub fn int(w: *Writer, v: u32) Full!void {
        std.mem.writeInt(u32, (try w.space(4))[0..4], v, .big);
    }

    pub fn int64(w: *Writer, v: u64) Full!void {
        std.mem.writeInt(u64, (try w.space(8))[0..8], v, .big);
    }

    pub fn string(w: *Writer, s: []const u8) Full!void {
        if (s.len > std.math.maxInt(u32)) return error.MessageTooLong;
        try w.int(@intCast(s.len));
        try w.bytes(s);
    }

    /// An unsigned number, given big-endian, as an mpint: no needless leading zeros, and one
    /// zero byte where the top bit would make it negative.
    pub fn mpint(w: *Writer, big_endian: []const u8) Full!void {
        var n = big_endian;
        while (n.len != 0 and n[0] == 0) n = n[1..];
        const pad = n.len != 0 and n[0] & 0x80 != 0;
        if (n.len >= std.math.maxInt(u32)) return error.MessageTooLong;
        try w.int(@intCast(n.len + @intFromBool(pad)));
        if (pad) try w.byte(0);
        try w.bytes(n);
    }

    pub fn nameList(w: *Writer, names: []const []const u8) Full!void {
        const at = w.pos;
        try w.int(0);
        for (names, 0..) |name, i| {
            if (i != 0) try w.byte(',');
            try w.bytes(name);
        }
        std.mem.writeInt(u32, w.buf[at..][0..4], @intCast(w.pos - at - 4), .big);
    }
};
