//! WebP files (RFC 9649): the container, separate alpha, and animations. The pictures in them
//! are in vp8.zig and vp8l.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const exif = @import("exif.zig");
const vp8 = @import("vp8.zig");
const vp8l = @import("vp8l.zig");
const Error = types.Error;
const Context = types.Context;

pub fn is(d: []const u8) bool {
    return d.len >= 16 and std.mem.eql(u8, d[0..4], "RIFF") and std.mem.eql(u8, d[8..12], "WEBP");
}

const Chunk = struct {
    tag: [4]u8,
    data: []const u8,
    /// Whether the file ends before the chunk does.
    cut: bool,

    fn is(c: Chunk, tag: *const [4]u8) bool {
        return std.mem.eql(u8, &c.tag, tag);
    }
    fn isPicture(c: Chunk) bool {
        return c.is("VP8 ") or c.is("VP8L");
    }
};

const Chunks = struct {
    d: []const u8,
    i: usize = 0,

    /// The chunks of a file, as far as its header says it goes.
    fn of(d: []const u8) Chunks {
        const n = @as(u64, std.mem.readInt(u32, d[4..8], .little)) + 8;
        return .{ .d = if (n >= 12 and n < d.len) d[0..@intCast(n)] else d, .i = 12 };
    }

    fn next(c: *Chunks) ?Chunk {
        if (c.d.len - c.i < 8) return null;
        const size = std.mem.readInt(u32, c.d[c.i + 4 ..][0..4], .little);
        const from = c.i + 8;
        const n = @min(size, c.d.len - from);
        const out: Chunk = .{ .tag = c.d[c.i..][0..4].*, .data = c.d[from..][0..n], .cut = n < size };
        c.i = @min(c.d.len, from + n + n % 2);
        return out;
    }
};

fn int24(d: *const [3]u8) u32 {
    return std.mem.readInt(u24, d, .little);
}

fn sizeOf(c: Chunk) Error![2]u32 {
    if (c.is("VP8L")) {
        const s = try vp8l.sizeOf(c.data);
        return .{ s.w, s.h };
    }
    const s = try vp8.sizeOf(c.data);
    return .{ s.w, s.h };
}

/// The parts of the file that matter.
const Contents = struct {
    w: u32 = 0,
    h: u32 = 0,
    extended: bool = false,
    alpha: ?[]const u8 = null,
    picture: ?Chunk = null,
    /// Where the first animation frame is, how many there are, and how often to play them.
    first: ?usize = null,
    frames: u32 = 0,
    loops: u32 = 0,
    icc: ?[]const u8 = null,
    orientation: types.Orientation = .normal,

    fn read(c: Context, d: []const u8) Error!Contents {
        if (!is(d)) return error.Damaged;
        var s: Contents = .{};
        var chunks: Chunks = .of(d);
        while (true) {
            const at = chunks.i;
            const k = chunks.next() orelse break;
            if (k.is("VP8X")) {
                if (k.data.len < 10 or s.extended) return error.Damaged;
                s.extended = true;
                s.w = int24(k.data[4..7]) + 1;
                s.h = int24(k.data[7..10]) + 1;
            } else if (k.is("ALPH")) {
                if (s.picture == null) s.alpha = k.data;
            } else if (k.isPicture()) {
                if (s.picture != null or s.first != null) continue;
                s.picture = k;
                const size = try sizeOf(k);
                if (!s.extended) {
                    s.w = size[0];
                    s.h = size[1];
                    // A simple file is one picture, and what follows is not part of it.
                    break;
                } else if (s.w != size[0] or s.h != size[1]) return error.Damaged;
            } else if (k.is("ANIM")) {
                if (k.data.len < 6) return error.Damaged;
                s.loops = std.mem.readInt(u16, k.data[4..6], .little);
            } else if (k.is("ANMF")) {
                if (!s.extended or s.picture != null) return error.Damaged;
                if (s.first == null) s.first = at;
                s.frames += 1;
                if (s.frames > c.limits.max_frames) return error.TooLarge;
            } else if (k.is("ICCP") and !k.cut) {
                s.icc = k.data;
            } else if (k.is("EXIF") and !k.cut) {
                // Some writers put JPEG's prefix before the block.
                s.orientation = exif.orientation(if (std.mem.startsWith(u8, k.data, "Exif\x00\x00")) k.data[6..] else k.data);
            }
        }
        if (s.picture == null and s.first == null) return error.Damaged;
        try c.limits.check(s.w, s.h);
        return s;
    }
};

/// Decode one picture into `out`, which is as large as it. False when part is missing.
fn picture(c: Context, k: Chunk, alpha: ?[]const u8, out: []u8) Error!bool {
    var arena_state = std.heap.ArenaAllocator.init(c.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    if (k.is("VP8L")) {
        // The header's word on whether there is alpha is only a hint (RFC 9649, section 3.4).
        for (try vp8l.decode(a, k.data), 0..) |p, i| {
            out[i * 4 ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), @truncate(p >> 24) };
        }
        return true;
    }
    const size = try vp8.sizeOf(k.data);
    var whole = true;
    const cover = if (alpha) |x| alphaPlane(a, x, size.w, size.h) catch |e| blk: {
        if (e != error.Damaged) return e;
        try c.damaged();
        whole = false;
        break :blk null;
    } else null;
    return try vp8.decode(c, a, k.data, cover, out) and whole;
}

fn alphaPlane(a: Allocator, d: []const u8, w: u32, h: u32) Error![]const u8 {
    if (d.len < 1) return error.Damaged;
    const n = @as(usize, w) * h;
    const out = try a.alloc(u8, n);
    switch (d[0] & 3) {
        0 => {
            if (d.len - 1 < n) return error.Damaged;
            @memcpy(out, d[1..][0..n]);
        },
        1 => for (out, try vp8l.run(a, d[1..], w, h)) |*o, p| {
            o.* = @truncate(p >> 8);
        },
        else => return error.Damaged,
    }
    const how = d[0] >> 2 & 3;
    if (how == 0) return out;
    for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        const guess: u8 = if (i == 0) 0 else if (y == 0) out[i - 1] else if (x == 0) out[i - w] else switch (how) {
            1 => out[i - 1],
            2 => out[i - w],
            else => @intCast(std.math.clamp(@as(i32, out[i - 1]) + out[i - w] - out[i - w - 1], 0, 255)),
        };
        out[i] +%= guess;
    };
    return out;
}

pub fn info(c: Context, d: []const u8) Error!types.Info {
    const s = try Contents.read(c, d);
    return .{ .format = .webp, .width = s.w, .height = s.h, .orientation = s.orientation, .frames = @max(s.frames, 1), .has_profile = s.icc != null };
}

/// The picture, or an animation's first frame.
pub fn decode(c: Context, d: []const u8) Error!types.Raw {
    const s = try Contents.read(c, d);
    var out: types.Raw = .{ .image = undefined, .orientation = s.orientation };
    if (s.picture) |k| {
        out.image = try .init(c.gpa, s.w, s.h);
        errdefer out.image.deinit(c.gpa);
        out.image.complete = try picture(c, k, s.alpha, out.image.pixels);
        if (s.icc) |p| if (p.len <= c.limits.max_profile) {
            out.icc = try c.gpa.dupe(u8, p);
        };
        return out;
    }
    var p = (try Player.init(c, d)).?;
    defer p.deinit();
    _ = try p.next() orelse return error.Damaged;
    const icc = try p.profile();
    out.icc = icc;
    out.image = .{ .width = s.w, .height = s.h, .pixels = p.canvas };
    p.canvas = &.{};
    return out;
}

/// The frames of an animation, each a whole canvas, put together as libwebp's WebPAnimDecoder
/// does: on a clear canvas, without the background colour.
pub const Player = struct {
    c: Context,
    s: Contents,
    chunks: Chunks,
    canvas: []u8,
    last: ?Rectangle = null,
    index: u32 = 0,

    const Rectangle = struct {
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        clear: bool,
        /// Nothing drawn before this frame shows after it.
        key: bool,

        fn has(r: Rectangle, x: usize, y: usize) bool {
            return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
        }
    };

    /// Null for a still picture.
    pub fn init(c: Context, d: []const u8) Error!?Player {
        const s = try Contents.read(c, d);
        var chunks: Chunks = .of(d);
        chunks.i = s.first orelse return null;
        const canvas = try c.gpa.alloc(u8, @as(usize, s.w) * s.h * 4);
        @memset(canvas, 0);
        return .{ .c = c, .s = s, .chunks = chunks, .canvas = canvas };
    }

    pub fn deinit(p: *Player) void {
        p.c.gpa.free(p.canvas);
    }

    pub fn profile(p: *const Player) Error!?[]u8 {
        const d = p.s.icc orelse return null;
        return if (d.len <= p.c.limits.max_profile) try p.c.gpa.dupe(u8, d) else null;
    }

    pub fn next(p: *Player) Error!?types.Frame {
        const gpa = p.c.gpa;
        const k = while (p.chunks.next()) |k| {
            if (k.is("ANMF")) break k;
        } else return null;
        const d = k.data;
        if (d.len < 16) return error.Damaged;
        const x = int24(d[0..3]) * 2;
        const y = int24(d[3..6]) * 2;
        const w = int24(d[6..9]) + 1;
        const h = int24(d[9..12]) + 1;
        const delay = int24(d[12..15]);
        const blend = d[15] & 2 == 0;
        if (x + w > p.s.w or y + h > p.s.h) return error.Damaged;
        var inner: Chunks = .{ .d = d, .i = 16 };
        var alpha: ?[]const u8 = null;
        const found = while (inner.next()) |i| {
            if (i.is("ALPH")) alpha = i.data;
            if (i.isPicture()) break i;
        } else return error.Damaged;
        const size = try sizeOf(found);
        if (size[0] != w or size[1] != h) return error.Damaged;
        const part = try gpa.alloc(u8, @as(usize, w) * h * 4);
        defer gpa.free(part);
        // A frame with a hole in it would spoil those after it, so damage is always an error.
        var strict = p.c;
        strict.damage = .refuse;
        _ = try picture(strict, found, alpha, part);

        const stride = @as(usize, p.s.w) * 4;
        const full = w == p.s.w and h == p.s.h;
        const has_alpha = if (found.is("VP8L")) (try vp8l.sizeOf(found.data)).has_alpha else alpha != null;
        const key = if (p.last) |l| (full and (!has_alpha or !blend)) or (l.clear and (l.key or (l.w == p.s.w and l.h == p.s.h))) else true;
        // Where the last frame was cleared away the new pixels are taken as they are: blending
        // them with nothing would round them.
        const bare = if (p.last) |l| (if (l.clear) l else null) else null;
        if (key) @memset(p.canvas, 0) else if (bare) |l| {
            for (l.y..l.y + l.h) |j| @memset(p.canvas[j * stride + l.x * 4 ..][0 .. l.w * 4], 0);
        }
        for (0..h) |j| {
            const from = part[j * w * 4 ..][0 .. w * 4];
            const to = p.canvas[(y + j) * stride + x * 4 ..][0 .. w * 4];
            if (!blend or key) @memcpy(to, from) else for (0..w) |i| {
                if (bare != null and bare.?.has(x + i, y + j)) to[i * 4 ..][0..4].* = from[i * 4 ..][0..4].* else over(to[i * 4 ..][0..4], from[i * 4 ..][0..4].*);
            }
        }
        p.last = .{ .x = x, .y = y, .w = w, .h = h, .clear = d[15] & 1 == 1, .key = key };
        p.index += 1;
        return .{ .pixels = p.canvas, .delay_ms = delay };
    }
};

/// One pixel over another, with libwebp's rounding.
fn over(dst: *[4]u8, src: [4]u8) void {
    if (src[3] == 0) return;
    if (src[3] == 255) {
        dst.* = src;
        return;
    }
    const a: u32 = src[3];
    const under = @as(u32, dst[3]) * (256 - a) >> 8;
    const all = a + under;
    const scale = (@as(u32, 1) << 24) / all;
    for (dst[0..3], src[0..3]) |*d, s| d.* = @intCast((s * a + d.* * under) * scale >> 24);
    dst[3] = @intCast(all);
}
