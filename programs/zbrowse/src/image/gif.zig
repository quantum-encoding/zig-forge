//! GIF: the first frame, on a transparent background. Animations stand still.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const zr = @import("zraster");
const Error = image.Error;

const Reader = struct {
    d: []const u8,
    i: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.i >= r.d.len) return error.BadImage;
        r.i += 1;
        return r.d[r.i - 1];
    }

    fn word(r: *Reader) Error!u16 {
        const lo = try r.byte();
        return @as(u16, try r.byte()) << 8 | lo;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.d.len - r.i) return error.BadImage;
        r.i += n;
        return r.d[r.i - n ..][0..n];
    }

    fn skipBlocks(r: *Reader) Error!void {
        while (true) {
            const n = try r.byte();
            if (n == 0) return;
            _ = try r.take(n);
        }
    }
};

pub fn decode(gpa: Allocator, d: []const u8) Error!image.Image {
    var r: Reader = .{ .d = d, .i = 6 };
    const w = try r.word();
    const h = try r.word();
    const flags = try r.byte();
    _ = try r.take(2);
    try image.checkSize(w, h);
    var global: []const u8 = &.{};
    if (flags & 0x80 != 0) global = try r.take(@as(usize, 3) << @intCast((flags & 7) + 1));
    var clear: ?u8 = null;
    while (true) switch (try r.byte()) {
        0x21 => {
            const label = try r.byte();
            if (label == 0xF9) {
                const n = try r.byte();
                const b = try r.take(n);
                if (n >= 4 and b[0] & 1 != 0) clear = b[3];
            }
            try r.skipBlocks();
        },
        0x2C => break,
        else => return error.BadImage,
    };
    const x0 = try r.word();
    const y0 = try r.word();
    const fw = try r.word();
    const fh = try r.word();
    const f = try r.byte();
    var palette = global;
    if (f & 0x80 != 0) palette = try r.take(@as(usize, 3) << @intCast((f & 7) + 1));
    const interlaced = f & 0x40 != 0;
    if (fw == 0 or fh == 0) return error.BadImage;

    var out = zr.Surface.init(gpa, w, h) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSize => error.TooLarge,
    };
    errdefer out.deinit(gpa);

    const min = try r.byte();
    if (min < 1 or min > 11) return error.BadImage;
    var lzw: Lzw = .{ .r = &r, .min = @intCast(min) };
    lzw.reset();
    var x: u32 = 0;
    var line: u32 = 0;
    var pass: u2 = 0;
    var y: u32 = 0;
    while (try lzw.next()) |s| {
        for (s) |v| {
            if (line == fh) break;
            const px = @as(u32, x0) + x;
            const py = @as(u32, y0) + y;
            if (px < w and py < h and v != clear and @as(usize, v) * 3 + 2 < palette.len)
                out.set(px, py, zr.color.pack(255, palette[@as(usize, v) * 3], palette[@as(usize, v) * 3 + 1], palette[@as(usize, v) * 3 + 2]));
            x += 1;
            if (x < fw) continue;
            x = 0;
            line += 1;
            if (!interlaced) {
                y = line;
                continue;
            }
            // Rows 0, 8, …; then 4, 12, …; then 2, 6, …; then the odd ones.
            y += ([4]u32{ 8, 8, 4, 2 })[pass];
            while (y >= fh and pass < 3) {
                pass += 1;
                y = ([4]u32{ 0, 4, 2, 1 })[pass];
            }
        }
        if (line == fh) break;
    }
    return .{ .surface = out };
}

const Lzw = struct {
    r: *Reader,
    min: u4,
    bits: u32 = 0,
    have: u5 = 0,
    block: usize = 0,
    ended: bool = false,
    size: u4 = 0,
    count: u16 = 0,
    prev: ?u16 = null,
    prefix: [4096]u16 = undefined,
    suffix: [4096]u8 = undefined,
    stack: [4097]u8 = undefined,

    fn reset(l: *Lzw) void {
        l.size = l.min + 1;
        l.count = (@as(u16, 1) << l.min) + 2;
        l.prev = null;
        for (0..@as(usize, 1) << l.min) |i| l.suffix[i] = @truncate(i);
    }

    fn code(l: *Lzw) Error!?u16 {
        while (l.have < l.size) {
            if (l.block == 0) {
                if (l.ended) return null;
                l.block = l.r.byte() catch 0;
                if (l.block == 0) {
                    l.ended = true;
                    return null;
                }
            }
            const b = l.r.byte() catch {
                l.ended = true;
                l.block = 0;
                return null;
            };
            l.block -= 1;
            l.bits |= @as(u32, b) << l.have;
            l.have += 8;
        }
        const v: u16 = @intCast(l.bits & ((@as(u32, 1) << l.size) - 1));
        l.bits >>= l.size;
        l.have -= l.size;
        return v;
    }

    /// The next string of colour indexes; null at the end.
    fn next(l: *Lzw) Error!?[]const u8 {
        const clear = @as(u16, 1) << l.min;
        while (true) {
            const c = try l.code() orelse return null;
            if (c == clear) {
                l.reset();
                continue;
            }
            if (c == clear + 1) return null;
            var n = l.stack.len;
            var at = c;
            if (c >= l.count) {
                // The one code that may name itself: the last string plus its first byte.
                const p = l.prev orelse return error.BadImage;
                if (c != l.count) return error.BadImage;
                n -= 1;
                at = p;
            } else if (l.prev == null and c > clear) return error.BadImage;
            while (at > clear) {
                n -= 1;
                l.stack[n] = l.suffix[at];
                at = l.prefix[at];
                if (n == 1) return error.BadImage;
            }
            n -= 1;
            l.stack[n] = l.suffix[at];
            const first = l.stack[n];
            if (c == l.count) l.stack[l.stack.len - 1] = first;
            if (l.prev) |p| if (l.count < 4096) {
                l.prefix[l.count] = p;
                l.suffix[l.count] = first;
                l.count += 1;
                if (l.count == @as(u16, 1) << l.size and l.size < 12) l.size += 1;
            };
            l.prev = c;
            return l.stack[n..];
        }
    }
};
