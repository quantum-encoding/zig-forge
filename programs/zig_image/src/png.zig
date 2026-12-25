//! PNG (ISO/IEC 15948): every colour type and depth, Adam7 interlacing, transparency, and the
//! animation chunks acTL, fcTL and fdAT. Samples of 16 bits are rounded to 8.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const exif = @import("exif.zig");
const inflate = @import("zig_inflate");
const Inflate = inflate.Inflate;
const Error = types.Error;
const Context = types.Context;

pub const signature = "\x89PNG\r\n\x1a\n";

const Header = struct {
    w: u32,
    h: u32,
    depth: u8,
    color: u8,
    interlaced: bool,

    fn channels(h: Header) usize {
        return switch (h.color) {
            2 => 3,
            4 => 2,
            6 => 4,
            else => 1,
        };
    }

    fn rowBytes(h: Header, w: usize) usize {
        return (w * h.channels() * h.depth + 7) / 8;
    }
};

const Pass = struct { x0: u32, y0: u32, dx: u32, dy: u32 };
const adam7 = [7]Pass{
    .{ .x0 = 0, .y0 = 0, .dx = 8, .dy = 8 }, .{ .x0 = 4, .y0 = 0, .dx = 8, .dy = 8 }, .{ .x0 = 0, .y0 = 4, .dx = 4, .dy = 8 },
    .{ .x0 = 2, .y0 = 0, .dx = 4, .dy = 4 }, .{ .x0 = 0, .y0 = 2, .dx = 2, .dy = 4 }, .{ .x0 = 1, .y0 = 0, .dx = 2, .dy = 2 },
    .{ .x0 = 0, .y0 = 1, .dx = 1, .dy = 2 },
};

const Chunk = struct {
    kind: [4]u8,
    data: []const u8,
    intact: bool,

    fn is(c: Chunk, kind: *const [4]u8) bool {
        return std.mem.eql(u8, &c.kind, kind);
    }
    fn critical(c: Chunk) bool {
        return c.kind[0] & 0x20 == 0;
    }
    fn next(c: Chunk, at: usize) usize {
        return at + 12 + c.data.len;
    }
};

fn chunk(d: []const u8, at: usize) ?Chunk {
    if (at > d.len or d.len - at < 12) return null;
    const n = std.mem.readInt(u32, d[at..][0..4], .big);
    if (n > d.len - at - 12) return null;
    const body = d[at + 4 ..][0 .. 4 + @as(usize, n)];
    const crc = std.mem.readInt(u32, d[at + 8 + n ..][0..4], .big);
    return .{ .kind = body[0..4].*, .data = body[4..], .intact = std.hash.Crc32.hash(body) == crc };
}

/// A run of IDAT or fdAT chunks as one stream.
const Pixels = struct {
    d: []const u8,
    at: usize,
    kind: *const [4]u8,
    /// The number the next fdAT must carry.
    sequence: ?*u32,
    now: []const u8 = &.{},
    reader: std.Io.Reader,

    fn init(d: []const u8, at: usize, sequence: ?*u32, buffer: []u8) Pixels {
        return .{
            .d = d,
            .at = at,
            .kind = if (sequence == null) "IDAT" else "fdAT",
            .sequence = sequence,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const s: *Pixels = @alignCast(@fieldParentPtr("reader", r));
        while (s.now.len == 0) {
            // A last chunk cut short still has rows in it.
            const c = chunk(s.d, s.at) orelse {
                s.now = s.tail() orelse return error.EndOfStream;
                break;
            };
            if (!c.is(s.kind)) return error.EndOfStream;
            if (!c.intact) return error.ReadFailed;
            s.now = c.data;
            if (s.sequence) |q| {
                if (c.data.len < 4 or std.mem.readInt(u32, c.data[0..4], .big) != q.*) return error.ReadFailed;
                q.* +%= 1;
                s.now = c.data[4..];
            }
            s.at = c.next(s.at);
        }
        const n = try w.write(limit.sliceConst(s.now));
        s.now = s.now[n..];
        return n;
    }

    fn tail(s: *Pixels) ?[]const u8 {
        if (s.at >= s.d.len or s.d.len - s.at < 9 or s.sequence != null) return null;
        if (!std.mem.eql(u8, s.d[s.at + 4 ..][0..4], s.kind)) return null;
        const n = std.mem.readInt(u32, s.d[s.at..][0..4], .big);
        const from = s.at + 8;
        s.at = s.d.len;
        return s.d[from..][0..@min(n, s.d.len - from)];
    }
};

/// What the chunks before the pixels say.
const Head = struct {
    h: Header,
    /// Where the first IDAT is.
    at: usize = 0,
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    colors: usize = 0,
    key: ?[3]u16 = null,
    icc: ?[]const u8 = null,
    srgb: bool = false,
    gamma: ?u32 = null,
    primaries: ?[8]u32 = null,
    orientation: types.Orientation = .normal,
    /// Frames and repeats, from acTL.
    animation: ?[2]u32 = null,
    counted: bool = false,

    fn read(c: Context, d: []const u8) Error!Head {
        if (!std.mem.startsWith(u8, d, signature)) return error.Damaged;
        var at: usize = 8;
        const first = chunk(d, at) orelse return error.Damaged;
        if (!first.is("IHDR") or first.data.len != 13 or !first.intact) return error.Damaged;
        const b = first.data[0..13];
        const h: Header = .{
            .w = std.mem.readInt(u32, b[0..4], .big),
            .h = std.mem.readInt(u32, b[4..8], .big),
            .depth = b[8],
            .color = b[9],
            .interlaced = b[12] == 1,
        };
        const depth_ok = switch (h.color) {
            0 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
            3 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
            2, 4, 6 => h.depth == 8 or h.depth == 16,
            else => false,
        };
        if (!depth_ok or b[10] != 0 or b[11] != 0 or b[12] > 1) return error.Damaged;
        try c.limits.check(h.w, h.h);
        var s: Head = .{ .h = h };
        at = first.next(at);
        while (chunk(d, at)) |k| : (at = k.next(at)) {
            if (k.is("IDAT")) break;
            if (k.critical()) {
                if (!k.intact or !k.is("PLTE")) return error.Damaged;
                if (s.colors > 0 or k.data.len % 3 != 0 or k.data.len > 768 or k.data.len == 0) return error.Damaged;
                s.colors = k.data.len / 3;
                // Transparency belongs after the palette, even one that is only a suggestion.
                s.key = null;
                for (s.palette[0..s.colors], 0..) |*p, i| p[0..3].* = k.data[i * 3 ..][0..3].*;
            } else if (k.intact) s.ancillary(k);
        } else {
            // The start of the pixels may be all there is.
            if (d.len - at < 9 or !std.mem.eql(u8, d[at + 4 ..][0..4], "IDAT")) return error.Damaged;
        }
        if (h.color == 3 and s.colors == 0) return error.Damaged;
        s.at = at;
        return s;
    }

    fn ancillary(s: *Head, k: Chunk) void {
        const b = k.data;
        const deep = struct {
            fn f(p: *const [2]u8, depth: u8) u16 {
                return std.mem.readInt(u16, p, .big) & @as(u16, @intCast((@as(u32, 1) << @intCast(depth)) - 1));
            }
        }.f;
        if (k.is("tRNS")) switch (s.h.color) {
            3 => if (s.colors > 0) for (b[0..@min(b.len, s.colors)], 0..) |a, i| {
                s.palette[i][3] = a;
            },
            0 => if (b.len >= 2) {
                s.key = @splat(deep(b[0..2], s.h.depth));
            },
            2 => if (b.len >= 6) {
                s.key = .{ deep(b[0..2], s.h.depth), deep(b[2..4], s.h.depth), deep(b[4..6], s.h.depth) };
            },
            else => {},
        } else if (k.is("iCCP")) {
            const name = std.mem.indexOfScalar(u8, b[0..@min(b.len, 80)], 0) orelse return;
            if (b.len > name + 2 and b[name + 1] == 0 and s.icc == null) s.icc = b[name + 2 ..];
        } else if (k.is("sRGB")) {
            s.srgb = true;
        } else if (k.is("gAMA")) {
            if (b.len == 4) s.gamma = std.mem.readInt(u32, b[0..4], .big);
        } else if (k.is("cHRM")) {
            if (b.len == 32) {
                var v: [8]u32 = undefined;
                for (&v, 0..) |*o, i| o.* = std.mem.readInt(u32, b[i * 4 ..][0..4], .big);
                s.primaries = v;
            }
        } else if (k.is("eXIf")) {
            s.orientation = exif.orientation(b);
        } else if (k.is("acTL")) {
            const frames = if (b.len == 8) std.mem.readInt(u32, b[0..4], .big) else 0;
            // An impossible count, or two of them, leaves a still picture.
            s.animation = if (frames > 0 and frames < 1 << 31 and !s.counted) .{ frames, std.mem.readInt(u32, b[4..8], .big) } else null;
            s.counted = true;
        }
    }

    pub fn space(s: *const Head) types.Raw.Space {
        return if (s.h.color == 0 or s.h.color == 4) .gray else .rgb;
    }

    /// A stored colour description. A profile that does not decompress comes out empty, which no
    /// profile is.
    pub fn describe(s: *const Head, c: Context, out: *types.Raw) Error!void {
        if (s.icc) |z| {
            out.icc = inflate.decodeAlloc(c.gpa, z, .zlib, c.limits.max_profile) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => try c.gpa.alloc(u8, 0),
            };
            return;
        }
        if (s.srgb) return;
        const g = s.gamma orelse return;
        if (g == 0) return;
        out.described = .{ .gamma = @as(f64, @floatFromInt(g)) / 100000, .primaries = null };
        if (s.primaries) |p| {
            var v: [4][2]f64 = undefined;
            for (&v, 0..) |*o, i| o.* = .{ @as(f64, @floatFromInt(p[i * 2])) / 100000, @as(f64, @floatFromInt(p[i * 2 + 1])) / 100000 };
            out.described.?.primaries = v;
        }
    }
};

/// Fill `out`, with what was decoded just before an error too.
fn take(z: *Inflate, out: []u8) bool {
    var n: usize = 0;
    while (n < out.len) {
        const r, const have = if (z.reader.peekGreedy(1)) |b| .{ &z.reader, b } else |_| .{ &z.decoder.reader, z.decoder.reader.buffered() };
        if (have.len == 0) return false;
        const k = @min(have.len, out.len - n);
        @memcpy(out[n..][0..k], have[0..k]);
        r.toss(k);
        n += k;
    }
    return true;
}

/// Decode one stream of rows into `out`, `h.w` by `h.h` pixels of four bytes. False when it was
/// damaged part of the way.
fn rows(c: Context, s: *const Head, h: Header, source: *Pixels, out: []u8) Error!bool {
    const window = try c.gpa.alloc(u8, Inflate.buffer_len);
    defer c.gpa.free(window);
    var z = Inflate.init(&source.reader, .zlib, .leave, window);
    const full = h.rowBytes(h.w);
    const both = try c.gpa.alloc(u8, 2 * full);
    defer c.gpa.free(both);

    const whole = [1]Pass{.{ .x0 = 0, .y0 = 0, .dx = 1, .dy = 1 }};
    const passes: []const Pass = if (h.interlaced) &adam7 else &whole;
    const bpp = @max(1, h.channels() * h.depth / 8);
    var first = true;
    for (passes) |p| {
        if (p.x0 >= h.w or p.y0 >= h.h) continue;
        const w = (h.w - p.x0 + p.dx - 1) / p.dx;
        const n = h.rowBytes(w);
        var prev = both[0..n];
        var cur = both[full..][0..n];
        @memset(prev, 0);
        var y = p.y0;
        while (y < h.h) : (y += p.dy) {
            const ok = blk: {
                var filter: [1]u8 = undefined;
                break :blk take(&z, &filter) and take(&z, cur) and unfilter(filter[0], cur, prev, bpp);
            };
            if (!ok) {
                try c.damaged();
                return if (first) error.Damaged else false;
            }
            first = false;
            expand(s, h, cur, w, out[@as(usize, y) * h.w * 4 ..][0 .. @as(usize, h.w) * 4], p);
            std.mem.swap([]u8, &prev, &cur);
        }
    }
    // The checksum comes after the last row. A stream that goes on after it is let be, as by
    // libpng, but only so far as it takes to see that it does.
    _ = z.reader.discardAll(1) catch |e| switch (e) {
        error.EndOfStream => return true,
        error.ReadFailed => {
            try c.damaged();
            return false;
        },
    };
    return true;
}

pub inline fn paeth(left: u8, up: u8, corner: u8) u8 {
    const l: i16 = left;
    const u: i16 = up;
    const c: i16 = corner;
    const pa = @abs(u - c);
    const pb = @abs(l - c);
    const pc = @abs(l + u - 2 * c);
    return if (pa <= pb and pa <= pc) left else if (pb <= pc) up else corner;
}

fn unfilter(kind: u8, cur: []u8, prev: []const u8, bpp: usize) bool {
    switch (kind) {
        0 => {},
        1 => for (cur[@min(bpp, cur.len)..], 0..) |*c, i| {
            c.* +%= cur[i];
        },
        2 => for (cur, prev) |*c, u| {
            c.* +%= u;
        },
        3 => for (cur, prev, 0..) |*c, u, i| {
            const l: u16 = if (i >= bpp) cur[i - bpp] else 0;
            c.* +%= @intCast((l + u) / 2);
        },
        4 => for (cur, prev, 0..) |*c, u, i| {
            c.* +%= paeth(if (i >= bpp) cur[i - bpp] else 0, u, if (i >= bpp) prev[i - bpp] else 0);
        },
        else => return false,
    }
    return true;
}

fn expand(s: *const Head, h: Header, row: []const u8, w: usize, out: []u8, p: Pass) void {
    const ch = h.channels();
    if (h.color == 6 and h.depth == 8 and p.dx == 1) return @memcpy(out, row);
    for (0..w) |i| {
        const o = out[(p.x0 + i * p.dx) * 4 ..][0..4];
        if (h.depth < 8) {
            const bit = i * h.depth;
            const shift: u3 = @intCast(8 - h.depth - bit % 8);
            const max: u8 = (@as(u8, 1) << @intCast(h.depth)) - 1;
            const v = (row[bit / 8] >> shift) & max;
            if (h.color == 3) {
                o.* = s.palette[v];
            } else {
                const g = v * (255 / max);
                o.* = .{ g, g, g, if (s.key != null and s.key.?[0] == v) 0 else 255 };
            }
            continue;
        }
        var v: [4]u16 = undefined;
        for (0..ch) |c| v[c] = if (h.depth == 16) std.mem.readInt(u16, row[(i * ch + c) * 2 ..][0..2], .big) else row[i * ch + c];
        if (h.color == 3) {
            o.* = s.palette[v[0]];
            continue;
        }
        const clear = if (s.key) |k| v[0] == k[0] and (ch == 1 or (v[1] == k[1] and v[2] == k[2])) else false;
        var b: [4]u8 = undefined;
        for (0..ch) |c| b[c] = if (h.depth == 16) @intCast((@as(u32, v[c]) * 255 + 32895) >> 16) else @intCast(v[c]);
        const a: u8 = if (clear) 0 else 255;
        o.* = switch (h.color) {
            0 => .{ b[0], b[0], b[0], a },
            2 => .{ b[0], b[1], b[2], a },
            4 => .{ b[0], b[0], b[0], b[1] },
            else => b,
        };
    }
}

pub fn info(c: Context, d: []const u8) Error!types.Info {
    const s = try Head.read(c, d);
    return .{
        .format = .png,
        .width = s.h.w,
        .height = s.h.h,
        .orientation = s.orientation,
        .frames = if (s.animation) |a| a[0] else 1,
        .has_profile = s.icc != null,
    };
}

pub fn decode(c: Context, d: []const u8) Error!types.Raw {
    const s = try Head.read(c, d);
    var out: types.Raw = .{ .image = try .init(c.gpa, s.h.w, s.h.h), .orientation = s.orientation, .space = s.space() };
    errdefer out.deinit(c.gpa);
    var buffer: [4096]u8 = undefined;
    var source: Pixels = .init(d, s.at, null, &buffer);
    out.image.complete = try rows(c, &s, s.h, &source, out.image.pixels);
    try s.describe(c, &out);
    return out;
}

/// The frames of an animated PNG, each a whole canvas.
pub const Player = struct {
    c: Context,
    d: []const u8,
    head: Head,
    canvas: []u8,
    /// The canvas before the last frame, when that is to be put back.
    saved: []u8 = &.{},
    at: usize,
    index: u32 = 0,
    sequence: u32 = 0,
    /// The rectangle of the last frame and what becomes of it.
    last: ?Control = null,

    const Control = struct {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        delay_ms: u32,
        dispose: u8,
        blend: u8,
    };

    /// Null when the file is a still picture.
    pub fn init(c: Context, d: []const u8) Error!?Player {
        const head = try Head.read(c, d);
        const a = head.animation orelse return null;
        if (a[0] > c.limits.max_frames) return error.TooLarge;
        const canvas = try c.gpa.alloc(u8, @as(usize, head.h.w) * head.h.h * 4);
        @memset(canvas, 0);
        return .{ .c = c, .d = d, .head = head, .canvas = canvas, .at = 8 };
    }

    pub fn deinit(p: *Player) void {
        p.c.gpa.free(p.canvas);
        p.c.gpa.free(p.saved);
    }

    fn control(p: *Player, b: []const u8) Error!Control {
        if (b.len != 26) return error.Damaged;
        const word = struct {
            fn f(x: []const u8, i: usize) u32 {
                return std.mem.readInt(u32, x[i * 4 ..][0..4], .big);
            }
        }.f;
        if (word(b, 0) != p.sequence) return error.Damaged;
        p.sequence +%= 1;
        const num: u32 = std.mem.readInt(u16, b[20..22], .big);
        const den: u32 = std.mem.readInt(u16, b[22..24], .big);
        const k: Control = .{
            .w = word(b, 1),
            .h = word(b, 2),
            .x = word(b, 3),
            .y = word(b, 4),
            .delay_ms = num * 1000 / (if (den == 0) 100 else den),
            .dispose = b[24],
            .blend = b[25],
        };
        const w = p.head.h.w;
        const h = p.head.h.h;
        if (k.w == 0 or k.h == 0 or k.w > w or k.h > h or k.x > w - k.w or k.y > h - k.h) return error.Damaged;
        if (k.dispose > 2 or k.blend > 1) return error.Damaged;
        return k;
    }

    pub fn next(p: *Player) Error!?types.Frame {
        const gpa = p.c.gpa;
        if (p.index == p.head.animation.?[0]) return null;
        // On to the frame's fcTL, and from there to its pixels.
        var k: ?Control = null;
        var still = false;
        while (chunk(p.d, p.at)) |c| : (p.at = c.next(p.at)) {
            if (c.is("fcTL")) {
                if (!c.intact or k != null) return error.Damaged;
                k = try p.control(c.data);
            } else if (c.is("IDAT")) {
                if (k == null) continue;
                still = true;
                break;
            } else if (c.is("fdAT")) {
                if (k == null) return error.Damaged;
                break;
            } else if (c.is("IEND")) return error.Damaged;
        } else return error.Damaged;
        const f = k orelse return error.Damaged;
        if (still and (p.index > 0 or f.w != p.head.h.w or f.h != p.head.h.h)) return error.Damaged;

        const stride = @as(usize, p.head.h.w) * 4;
        if (p.last) |l| switch (l.dispose) {
            1 => for (l.y..l.y + l.h) |y| @memset(p.canvas[y * stride + l.x * 4 ..][0 .. l.w * 4], 0),
            2 => @memcpy(p.canvas, p.saved),
            else => {},
        };
        if (f.dispose == 2) {
            if (p.saved.len == 0) p.saved = try gpa.alloc(u8, p.canvas.len);
            @memcpy(p.saved, p.canvas);
        }

        var h = p.head.h;
        h.w = f.w;
        h.h = f.h;
        const part = try gpa.alloc(u8, @as(usize, f.w) * f.h * 4);
        defer gpa.free(part);
        @memset(part, 0);
        var buffer: [4096]u8 = undefined;
        var source: Pixels = .init(p.d, p.at, if (still) null else &p.sequence, &buffer);
        // A frame with a hole in it would spoil those after it, so damage is always an error.
        var strict = p.c;
        strict.damage = .refuse;
        _ = try rows(strict, &p.head, h, &source, part);
        // Past every chunk of this frame, those that held nothing more included.
        while (chunk(p.d, source.at)) |c| : (source.at = c.next(source.at)) {
            if (!c.is(source.kind)) break;
            if (!still) {
                if (c.data.len < 4 or std.mem.readInt(u32, c.data[0..4], .big) != p.sequence) return error.Damaged;
                p.sequence +%= 1;
            }
        }
        p.at = source.at;

        for (0..f.h) |y| {
            const from = part[y * f.w * 4 ..][0 .. f.w * 4];
            const to = p.canvas[(f.y + y) * stride + f.x * 4 ..][0 .. f.w * 4];
            if (f.blend == 0) @memcpy(to, from) else for (0..f.w) |x| types.over(to[x * 4 ..][0..4], from[x * 4 ..][0..4].*);
        }
        p.last = f;
        p.index += 1;
        return .{ .pixels = p.canvas, .delay_ms = f.delay_ms };
    }
};
