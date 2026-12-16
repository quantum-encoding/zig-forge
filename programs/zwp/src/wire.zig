//! The frame: a 16-byte little-endian header, then the payload, padded to a multiple of 8.
//!
//! Integers sit at offsets aligned to their size; a string is a u32 byte count, the bytes,
//! then zero padding to the next multiple of 8. Every padding byte must be zero, so a valid
//! message has exactly one encoding. Reads never assume alignment of the input buffer.

const std = @import("std");
const ProtocolError = @import("errors.zig").ProtocolError;

pub const header_size = 16;
pub const max_message_size = 4096;

pub const Header = struct {
    length: u32,
    opcode: u16,
    fd_count: u16,
    object_id: u32,
    serial: u32,

    pub fn read(bytes: *const [header_size]u8) Header {
        return .{
            .length = std.mem.readInt(u32, bytes[0..4], .little),
            .opcode = std.mem.readInt(u16, bytes[4..6], .little),
            .fd_count = std.mem.readInt(u16, bytes[6..8], .little),
            .object_id = std.mem.readInt(u32, bytes[8..12], .little),
            .serial = std.mem.readInt(u32, bytes[12..16], .little),
        };
    }

    pub fn write(h: Header, out: *[header_size]u8) void {
        std.mem.writeInt(u32, out[0..4], h.length, .little);
        std.mem.writeInt(u16, out[4..6], h.opcode, .little);
        std.mem.writeInt(u16, out[6..8], h.fd_count, .little);
        std.mem.writeInt(u32, out[8..12], h.object_id, .little);
        std.mem.writeInt(u32, out[12..16], h.serial, .little);
    }
};

pub const WriteError = error{NoSpace};

/// Writes a payload after the header's 16 bytes; `finish` pads and writes the header.
pub const Writer = struct {
    buf: []u8,
    pos: usize = header_size,

    pub fn init(buf: []u8) WriteError!Writer {
        if (buf.len < header_size) return error.NoSpace;
        return .{ .buf = buf };
    }

    fn padTo(w: *Writer, alignment: usize) WriteError!void {
        const to = std.mem.alignForward(usize, w.pos, alignment);
        if (to > w.buf.len) return error.NoSpace;
        @memset(w.buf[w.pos..to], 0);
        w.pos = to;
    }

    /// `v` at the next offset aligned to its size, zero-padding the gap.
    pub fn int(w: *Writer, comptime T: type, v: T) WriteError!void {
        const n = @sizeOf(T);
        try w.padTo(n);
        if (w.buf.len - w.pos < n) return error.NoSpace;
        std.mem.writeInt(T, w.buf[w.pos..][0..n], v, .little);
        w.pos += n;
    }

    pub fn string(w: *Writer, s: []const u8) WriteError!void {
        try w.int(u32, std.math.cast(u32, s.len) orelse return error.NoSpace);
        if (w.buf.len - w.pos < s.len) return error.NoSpace;
        @memcpy(w.buf[w.pos..][0..s.len], s);
        w.pos += s.len;
        try w.padTo(8);
    }

    /// Pads to a multiple of 8, writes the header, returns the whole message.
    pub fn finish(w: *Writer, opcode: u16, fd_count: u16, object_id: u32, serial: u32) WriteError![]u8 {
        try w.padTo(8);
        const h: Header = .{
            .length = std.math.cast(u32, w.pos) orelse return error.NoSpace,
            .opcode = opcode,
            .fd_count = fd_count,
            .object_id = object_id,
            .serial = serial,
        };
        h.write(w.buf[0..header_size]);
        return w.buf[0..w.pos];
    }
};

/// Reads a payload; `end` insists the rest is zero padding and nothing more.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = header_size,

    fn skipPad(r: *Reader, alignment: usize) ProtocolError!void {
        const to = std.mem.alignForward(usize, r.pos, alignment);
        if (to > r.bytes.len) return error.PayloadSize;
        for (r.bytes[r.pos..to]) |b| if (b != 0) return error.BadPadding;
        r.pos = to;
    }

    pub fn int(r: *Reader, comptime T: type) ProtocolError!T {
        const n = @sizeOf(T);
        try r.skipPad(n);
        if (r.bytes.len - r.pos < n) return error.PayloadSize;
        const v = std.mem.readInt(T, r.bytes[r.pos..][0..n], .little);
        r.pos += n;
        return v;
    }

    /// The string's bytes, a slice of the datagram. Longer than `max` is `StringTooLong`.
    pub fn string(r: *Reader, max: usize) ProtocolError![]const u8 {
        const len = try r.int(u32);
        if (len > max) return error.StringTooLong;
        if (r.bytes.len - r.pos < len) return error.PayloadSize;
        const s = r.bytes[r.pos..][0..len];
        r.pos += len;
        try r.skipPad(8);
        return s;
    }

    /// Everything after the last field is zero padding up to the next multiple of 8, and
    /// the message ends there.
    pub fn end(r: *Reader) ProtocolError!void {
        try r.skipPad(8);
        if (r.pos != r.bytes.len) return error.PayloadSize;
    }
};
