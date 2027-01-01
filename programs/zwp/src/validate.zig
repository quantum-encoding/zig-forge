//! Field rules shared by the encoder and the decoder, and the two checks the decoder cannot
//! make alone: a buffer against its memfd's size, and title sanitising.

const std = @import("std");
const p = @import("protocol.zig");
const ProtocolError = @import("errors.zig").ProtocolError;

/// Width and height in 1..max_dimension, stride a multiple of 4 and at least width * 4,
/// offset a multiple of 4. The format is an enum, so a decoded one is already known.
pub fn checkBufferCreate(b: p.BufferCreate) ProtocolError!void {
    if (b.width == 0 or b.height == 0) return error.ZeroSize;
    if (b.width > p.max_dimension or b.height > p.max_dimension) return error.SizeTooLarge;
    // u64: width * 4 cannot wrap whatever the caller passes.
    if (@as(u64, b.stride) < @as(u64, b.width) * 4) return error.StrideTooSmall;
    if (b.stride % 4 != 0) return error.StrideUnaligned;
    if (b.offset % 4 != 0) return error.OffsetUnaligned;
}

/// `offset + stride * height <= memfd_size`, in overflow-checked 64-bit arithmetic, after
/// `checkBufferCreate`. Only the transport adapter knows `memfd_size` (from fstat, once
/// F_SEAL_SHRINK is confirmed), so zcomp calls this after decoding `buffer_create`.
pub fn validateBufferLayout(b: p.BufferCreate, memfd_size: u64) ProtocolError!void {
    try checkBufferCreate(b);
    const bytes = std.math.mul(u64, b.stride, b.height) catch return error.BufferOutOfBounds;
    const end = std.math.add(u64, b.offset, bytes) catch return error.BufferOutOfBounds;
    if (end > memfd_size) return error.BufferOutOfBounds;
}

/// Width and height not negative; `x + width` and `y + height` inside `i32`.
pub fn checkRect(r: p.Rect) ProtocolError!void {
    if (r.width < 0 or r.height < 0) return error.RectOverflow;
    _ = std.math.add(i32, r.x, r.width) catch return error.RectOverflow;
    _ = std.math.add(i32, r.y, r.height) catch return error.RectOverflow;
}

/// 0 means no limit; otherwise at most `max_dimension`.
pub fn checkSizeLimit(s: p.Size) ProtocolError!void {
    if (s.width > p.max_dimension or s.height > p.max_dimension) return error.SizeTooLarge;
}

/// A reserve of 1..max_dimension, and a height that covers it, or 0.
pub fn checkPanelDock(d: p.PanelDock) ProtocolError!void {
    if (d.reserve == 0) return error.ZeroSize;
    if (d.reserve > p.max_dimension or d.height > p.max_dimension) return error.SizeTooLarge;
    if (d.height != 0 and d.height < d.reserve) return error.RectOverflow;
}

/// Each number at most `max_dimension`: the sums cannot wrap.
pub fn checkPanelShape(s: p.PanelShape) ProtocolError!void {
    for ([_]u32{ s.x, s.y, s.width, s.height }) |n| if (n > p.max_dimension) return error.SizeTooLarge;
}

pub fn checkUtf8(s: []const u8) ProtocolError!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.BadUtf8;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7F and cp < 0xA0);
}

/// `client_name`: 1..64 bytes of UTF-8 with no control characters.
pub fn checkClientName(s: []const u8) ProtocolError!void {
    if (s.len > p.max_name_bytes) return error.StringTooLong;
    if (s.len == 0) return error.BadString;
    try checkUtf8(s);
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| if (isControl(cp)) return error.BadString;
}

/// `keymap_name`, and a theme's name: 1..64 bytes of printable ASCII.
pub fn checkKeymapName(s: []const u8) ProtocolError!void {
    if (s.len > p.max_name_bytes) return error.StringTooLong;
    if (s.len == 0) return error.BadString;
    for (s) |c| if (c < 0x20 or c > 0x7E) return error.BadString;
}

/// A MIME type: 1..127 bytes of printable ASCII without spaces, quotes or backslashes,
/// containing a '/'.
pub fn checkMime(s: []const u8) ProtocolError!void {
    if (s.len > p.max_mime_bytes) return error.StringTooLong;
    if (s.len == 0) return error.BadString;
    for (s) |c| if (c <= 0x20 or c > 0x7E or c == '"' or c == '\\') return error.BadString;
    if (std.mem.indexOfScalar(u8, s, '/') == null) return error.BadString;
}

/// A title as sent: at most 256 bytes of valid UTF-8.
pub fn checkTitle(s: []const u8) ProtocolError!void {
    if (s.len > p.max_title_bytes) return error.StringTooLong;
    try checkUtf8(s);
}

/// `in` (already `checkTitle`d) with C0 controls, DEL and C1 controls (U+0080..U+009F)
/// removed, written to `out`.
pub fn sanitizeTitle(in: []const u8, out: *[p.max_title_bytes]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < in.len) {
        const len = std.unicode.utf8ByteSequenceLength(in[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > in.len) break;
        const cp = std.unicode.utf8Decode(in[i..][0..len]) catch {
            i += 1;
            continue;
        };
        if (!isControl(cp) and n + len <= out.len) {
            @memcpy(out[n..][0..len], in[i..][0..len]);
            n += len;
        }
        i += len;
    }
    return out[0..n];
}
