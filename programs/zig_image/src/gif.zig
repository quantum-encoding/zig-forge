//! GIF87a and GIF89a: every frame, drawn on a clear canvas the way browsers do. The background
//! colour is not used, as nothing uses it.

const std = @import("std");
const types = @import("types.zig");
const Error = types.Error;
const Context = types.Context;

const Reader = struct {
    d: []const u8,
    i: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.i >= r.d.len) return error.Damaged;
        r.i += 1;
        return r.d[r.i - 1];
    }

    fn word(r: *Reader) Error!u16 {
        const lo = try r.byte();
        return @as(u16, try r.byte()) << 8 | lo;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.d.len - r.i) return error.Damaged;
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

pub fn is(d: []const u8) bool {
    return std.mem.startsWith(u8, d, "GIF87a") or std.mem.startsWith(u8, d, "GIF89a");
}

/// A frame's place, colours and settings.
const Picture = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    interlaced: bool,
    palette: []const u8,
    clear: ?u8,
    dispose: u3,
    delay_ms: u32,
};

pub const Player = struct {
    c: Context,
    r: Reader,
    w: u32,
    h: u32,
    global: []const u8 = &.{},
    canvas: []u8 = &.{},
    saved: []u8 = &.{},
    /// Times to play, 0 for ever.
    loops: u32 = 1,
    index: u32 = 0,
    last: ?Picture = null,
    complete: bool = true,

    pub fn init(c: Context, d: []const u8) Error!Player {
        if (!is(d)) return error.Damaged;
        var r: Reader = .{ .d = d, .i = 6 };
        const w = try r.word();
        const h = try r.word();
        const flags = try r.byte();
        _ = try r.take(2);
        var p: Player = .{ .c = c, .r = r, .w = w, .h = h };
        if (flags & 0x80 != 0) p.global = try p.r.take(@as(usize, 3) << @intCast((flags & 7) + 1));
        // The canvas is as large as the first frame needs, whatever the screen's size.
        var look = p;
        const first = try look.header() orelse return error.Damaged;
        p.w = @max(p.w, first.x + first.w);
        p.h = @max(p.h, first.y + first.h);
        p.loops = look.loops;
        try c.limits.check(p.w, p.h);
        return p;
    }

    pub fn deinit(p: *Player) void {
        p.c.gpa.free(p.canvas);
        p.c.gpa.free(p.saved);
    }

    /// How many frames there are.
    pub fn count(p: *const Player) Error!u32 {
        var s = p.*;
        s.index = 1;
        var n: u32 = 0;
        while (s.header() catch null) |_| {
            _ = s.r.byte() catch break;
            n += 1;
            if (n > p.c.limits.max_frames) return error.TooLarge;
            s.r.skipBlocks() catch break;
        }
        return @max(n, 1);
    }

    /// Read up to a frame's compressed data. Null at the end of the file.
    fn header(p: *Player) Error!?Picture {
        const r = &p.r;
        var f: Picture = .{ .x = 0, .y = 0, .w = 0, .h = 0, .interlaced = false, .palette = p.global, .clear = null, .dispose = 0, .delay_ms = 0 };
        while (true) switch (r.byte() catch return p.end()) {
            0x21 => {
                const label = try r.byte();
                const b = try r.take(try r.byte());
                if (label == 0xf9 and b.len >= 4) {
                    f.clear = if (b[0] & 1 != 0) b[3] else null;
                    f.dispose = @intCast(b[0] >> 2 & 7);
                    f.delay_ms = @as(u32, std.mem.readInt(u16, b[1..3], .little)) * 10;
                }
                if (b.len == 0) continue;
                if (label == 0xff and (std.mem.eql(u8, b, "NETSCAPE2.0") or std.mem.eql(u8, b, "ANIMEXTS1.0"))) {
                    const n = try r.byte();
                    const s = try r.take(n);
                    if (n == 0) continue;
                    if (n >= 3 and s[0] == 1) {
                        const times: u32 = std.mem.readInt(u16, s[1..3], .little);
                        p.loops = if (times == 0) 0 else times + 1;
                    }
                }
                try r.skipBlocks();
            },
            0x2c => break,
            0x3b => return null,
            // Zeros between blocks are common enough to be let pass.
            0 => {},
            else => return p.end(),
        };
        f.x = try r.word();
        f.y = try r.word();
        f.w = try r.word();
        f.h = try r.word();
        const flags = try r.byte();
        if (flags & 0x80 != 0) f.palette = try r.take(@as(usize, 3) << @intCast((flags & 7) + 1));
        f.interlaced = flags & 0x40 != 0;
        if (f.w == 0 or f.h == 0) return error.Damaged;
        return f;
    }

    /// Something that is no block. Files without an end marker, or with other things behind the
    /// last frame, are common; one with no frame at all is damaged.
    fn end(p: *const Player) Error!?Picture {
        return if (p.index > 0) null else error.Damaged;
    }

    pub fn next(p: *Player) Error!?types.Frame {
        const gpa = p.c.gpa;
        if (!p.complete) return null;
        const f = try p.header() orelse return null;
        if (p.index >= p.c.limits.max_frames) return error.TooLarge;
        const stride = @as(usize, p.w) * 4;
        if (p.canvas.len == 0) {
            p.canvas = try gpa.alloc(u8, stride * p.h);
            @memset(p.canvas, 0);
        }
        if (p.last) |l| switch (l.dispose) {
            2 => {
                const x1 = @min(l.x + l.w, p.w);
                if (l.x < x1) for (l.y..@max(l.y, @min(l.y + l.h, p.h))) |y| @memset(p.canvas[y * stride + l.x * 4 .. y * stride + x1 * 4], 0);
            },
            3 => @memcpy(p.canvas, p.saved),
            else => {},
        };
        if (f.dispose == 3) {
            if (p.saved.len == 0) p.saved = try gpa.alloc(u8, p.canvas.len);
            @memcpy(p.saved, p.canvas);
        }
        p.complete = try p.draw(f);
        if (!p.complete) try p.c.damaged();
        p.last = f;
        p.index += 1;
        return .{ .pixels = p.canvas, .delay_ms = f.delay_ms };
    }

    /// False when the data ended before the picture.
    fn draw(p: *Player, f: Picture) Error!bool {
        const min = p.r.byte() catch return false;
        // Browsers read sizes past the 8 bits a pixel can have.
        if (min < 1 or min > 11) return false;
        var colors: [256][4]u8 = @splat(.{ 0, 0, 0, 0 });
        for (colors[0 .. f.palette.len / 3], 0..) |*c, i| c.* = f.palette[i * 3 ..][0..3].* ++ [1]u8{255};
        // Without a palette the numbers are taken as shades of grey.
        if (f.palette.len == 0) for (&colors, 0..) |*c, i| {
            const v: u8 = @intCast(i);
            c.* = .{ v, v, v, 255 };
        };
        if (f.clear) |c| colors[c] = @splat(0);
        var lzw: Lzw = .{ .r = &p.r, .min = @intCast(min) };
        lzw.reset();
        const stride = @as(usize, p.w) * 4;
        var x: u32 = 0;
        var line: u32 = 0;
        var pass: u2 = 0;
        var y: u32 = 0;
        while (line < f.h) {
            const s = (lzw.next() catch return false) orelse return false;
            for (s) |v| {
                const px = f.x + x;
                const py = f.y + y;
                if (px < p.w and py < p.h and colors[v][3] != 0) p.canvas[py * stride + px * 4 ..][0..4].* = colors[v];
                x += 1;
                if (x < f.w) continue;
                x = 0;
                line += 1;
                if (line == f.h) break;
                if (!f.interlaced) {
                    y = line;
                    continue;
                }
                // Rows 0, 8, …; then 4, 12, …; then 2, 6, …; then the odd ones.
                y += ([4]u32{ 8, 8, 4, 2 })[pass];
                while (y >= f.h and pass < 3) {
                    pass += 1;
                    y = ([4]u32{ 0, 4, 2, 1 })[pass];
                }
            }
        }
        // What is left of the data, usually the end code.
        if (!lzw.ended) {
            _ = p.r.take(lzw.block) catch return true;
            p.r.skipBlocks() catch return true;
        }
        return true;
    }
};

const Lzw = struct {
    r: *Reader,
    min: u4,
    bits: u32 = 0,
    have: u5 = 0,
    /// Bytes left in the block being read.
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
                if (!l.ended) l.block = try l.r.byte();
                if (l.block == 0) {
                    l.ended = true;
                    return null;
                }
            }
            l.bits |= @as(u32, try l.r.byte()) << l.have;
            l.block -= 1;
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
                if (c != l.count) return error.Damaged;
                at = l.prev orelse return error.Damaged;
                n -= 1;
            } else if (l.prev == null and c > clear) return error.Damaged;
            while (at > clear) {
                n -= 1;
                l.stack[n] = l.suffix[at];
                at = l.prefix[at];
                if (n == 1) return error.Damaged;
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

pub fn info(c: Context, d: []const u8) Error!types.Info {
    const p = try Player.init(c, d);
    return .{ .format = .gif, .width = p.w, .height = p.h, .frames = try p.count() };
}

/// The first frame.
pub fn decode(c: Context, d: []const u8) Error!types.Raw {
    var p = try Player.init(c, d);
    defer p.deinit();
    _ = try p.next() orelse return error.Damaged;
    const pixels = p.canvas;
    p.canvas = &.{};
    return .{ .image = .{ .width = p.w, .height = p.h, .pixels = pixels, .complete = p.complete } };
}
