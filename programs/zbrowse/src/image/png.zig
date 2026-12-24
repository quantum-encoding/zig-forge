//! PNG: every colour type and depth, Adam7 interlacing, transparency. Checked against
//! PngSuite. Chunk checksums are verified; colour profiles and gamma are ignored, as browsers
//! mostly do for untagged pictures.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const zr = @import("zraster");
const Inflate = @import("zig_inflate").Inflate;
const Error = image.Error;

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

/// The IDAT chunks as one stream.
const Idat = struct {
    d: []const u8,
    at: usize,
    left: usize = 0,
    reader: std.Io.Reader,

    fn init(d: []const u8, at: usize, buffer: []u8) Idat {
        return .{ .d = d, .at = at, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const s: *Idat = @alignCast(@fieldParentPtr("reader", r));
        while (s.left == 0) {
            const c = chunk(s.d, s.at) orelse return error.EndOfStream;
            if (!std.mem.eql(u8, c.kind, "IDAT")) return error.EndOfStream;
            if (!c.ok) return error.ReadFailed;
            s.left = c.data.len;
            s.at += 8;
            if (s.left == 0) s.at += 4;
        }
        const n = @min(s.left, @intFromEnum(limit));
        const wrote = try w.write(s.d[s.at..][0..n]);
        s.at += wrote;
        s.left -= wrote;
        if (s.left == 0) s.at += 4;
        return wrote;
    }
};

const Chunk = struct { kind: *const [4]u8, data: []const u8, ok: bool };

fn chunk(d: []const u8, at: usize) ?Chunk {
    if (at > d.len or d.len - at < 12) return null;
    const n = std.mem.readInt(u32, d[at..][0..4], .big);
    if (n > d.len - at - 12) return null;
    const body = d[at + 4 ..][0 .. 4 + @as(usize, n)];
    const crc = std.mem.readInt(u32, d[at + 8 + n ..][0..4], .big);
    return .{ .kind = d[at + 4 ..][0..4], .data = body[4..], .ok = std.hash.Crc32.hash(body) == crc };
}

pub fn decode(gpa: Allocator, d: []const u8) Error!image.Image {
    var at: usize = 8;
    const first = chunk(d, at) orelse return error.BadImage;
    if (!std.mem.eql(u8, first.kind, "IHDR") or first.data.len != 13 or !first.ok) return error.BadImage;
    const h: Header = .{
        .w = std.mem.readInt(u32, first.data[0..4], .big),
        .h = std.mem.readInt(u32, first.data[4..8], .big),
        .depth = first.data[8],
        .color = first.data[9],
        .interlaced = first.data[12] == 1,
    };
    const depth_ok = switch (h.color) {
        0 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
        3 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
        2, 4, 6 => h.depth == 8 or h.depth == 16,
        else => false,
    };
    if (!depth_ok or first.data[10] != 0 or first.data[11] != 0 or first.data[12] > 1) return error.BadImage;
    try image.checkSize(h.w, h.h);
    at += 12 + first.data.len;

    var palette: [256]u32 = @splat(0xff000000);
    var colors: usize = 0;
    var key: ?[3]u16 = null;
    while (chunk(d, at)) |c| {
        if (std.mem.eql(u8, c.kind, "IDAT")) break;
        if (std.mem.eql(u8, c.kind, "IEND")) return error.BadImage;
        if (std.mem.eql(u8, c.kind, "PLTE")) {
            if (!c.ok or c.data.len % 3 != 0 or c.data.len > 768 or c.data.len == 0) return error.BadImage;
            colors = c.data.len / 3;
            for (0..colors) |i| palette[i] = zr.color.pack(255, c.data[i * 3], c.data[i * 3 + 1], c.data[i * 3 + 2]);
        } else if (std.mem.eql(u8, c.kind, "tRNS") and c.ok) switch (h.color) {
            3 => for (c.data[0..@min(c.data.len, 256)], 0..) |a, i| {
                const p = palette[i];
                palette[i] = zr.color.premultiply(zr.color.red(p), zr.color.green(p), zr.color.blue(p), a);
            },
            0 => if (c.data.len >= 2) {
                key = @splat(std.mem.readInt(u16, c.data[0..2], .big));
            },
            2 => if (c.data.len >= 6) {
                key = .{ std.mem.readInt(u16, c.data[0..2], .big), std.mem.readInt(u16, c.data[2..4], .big), std.mem.readInt(u16, c.data[4..6], .big) };
            },
            else => {},
        };
        at += 12 + c.data.len;
    } else return error.BadImage;
    if (h.color == 3 and colors == 0) return error.BadImage;

    var out = zr.Surface.init(gpa, h.w, h.h) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSize => error.TooLarge,
    };
    errdefer out.deinit(gpa);

    var in_buf: [4096]u8 = undefined;
    var idat = Idat.init(d, at, &in_buf);
    const window = try gpa.alloc(u8, Inflate.buffer_len);
    defer gpa.free(window);
    // Rows are drawn as they come, so a wrong checksum at the end leaves the picture as it is.
    var inflate = Inflate.init(&idat.reader, .zlib, .leave, window);
    const full = h.rowBytes(h.w);
    const rows = try gpa.alloc(u8, 2 * full);
    defer gpa.free(rows);

    const whole = [1]Pass{.{ .x0 = 0, .y0 = 0, .dx = 1, .dy = 1 }};
    const passes: []const Pass = if (h.interlaced) &adam7 else &whole;
    const bpp = @max(1, h.channels() * h.depth / 8);
    for (passes, 0..) |p, pass_index| {
        if (p.x0 >= h.w or p.y0 >= h.h) continue;
        const w = (h.w - p.x0 + p.dx - 1) / p.dx;
        const n = h.rowBytes(w);
        var prev = rows[0..n];
        var cur = rows[full..][0..n];
        @memset(prev, 0);
        var y = p.y0;
        while (y < h.h) : (y += p.dy) {
            var filter: [1]u8 = undefined;
            const got = blk: {
                inflate.reader.readSliceAll(&filter) catch break :blk false;
                inflate.reader.readSliceAll(cur) catch break :blk false;
                break :blk true;
            };
            if (!got) {
                // A picture cut short shows what arrived.
                if (pass_index == 0 and y == p.y0) return error.BadImage;
                return .{ .surface = out };
            }
            try unfilter(filter[0], cur, prev, bpp);
            expand(h, cur, w, out.row(y), p, &palette, key);
            std.mem.swap([]u8, &prev, &cur);
        }
    }
    return .{ .surface = out };
}

fn unfilter(kind: u8, cur: []u8, prev: []const u8, bpp: usize) Error!void {
    switch (kind) {
        0 => {},
        1 => for (cur, 0..) |*c, i| if (i >= bpp) {
            c.* +%= cur[i - bpp];
        },
        2 => for (cur, prev) |*c, u| {
            c.* +%= u;
        },
        3 => for (cur, prev, 0..) |*c, u, i| {
            const l: u16 = if (i >= bpp) cur[i - bpp] else 0;
            c.* +%= @intCast((l + u) / 2);
        },
        4 => for (cur, prev, 0..) |*c, u, i| {
            const l: i16 = if (i >= bpp) cur[i - bpp] else 0;
            const ul: i16 = if (i >= bpp) prev[i - bpp] else 0;
            const p = l + u - ul;
            const pa = @abs(p - l);
            const pb = @abs(p - u);
            const pc = @abs(p - ul);
            c.* +%= if (pa <= pb and pa <= pc) @as(u8, @intCast(l)) else if (pb <= pc) u else @as(u8, @intCast(ul));
        },
        else => return error.BadImage,
    }
}

fn expand(h: Header, row: []const u8, w: usize, out: []u32, p: Pass, palette: *const [256]u32, key: ?[3]u16) void {
    const ch = h.channels();
    for (0..w) |i| {
        const x = p.x0 + i * p.dx;
        if (h.depth < 8) {
            const bit = i * h.depth;
            const shift: u3 = @intCast(8 - h.depth - bit % 8);
            const max: u8 = (@as(u8, 1) << @intCast(h.depth)) - 1;
            const v = (row[bit / 8] >> shift) & max;
            if (h.color == 3) {
                out[x] = palette[v];
            } else {
                const g = v * (255 / max);
                out[x] = if (key != null and key.?[0] == v) 0 else zr.color.pack(255, g, g, g);
            }
            continue;
        }
        var s: [4]u16 = undefined;
        for (0..ch) |c| s[c] = if (h.depth == 16) std.mem.readInt(u16, row[(i * ch + c) * 2 ..][0..2], .big) else row[i * ch + c];
        if (h.color == 3) {
            out[x] = palette[s[0]];
            continue;
        }
        if (key) |k| if (s[0] == k[0] and (ch == 1 or (s[1] == k[1] and s[2] == k[2]))) {
            out[x] = 0;
            continue;
        };
        var b: [4]u8 = undefined;
        for (0..ch) |c| b[c] = if (h.depth == 16) @intCast((@as(u32, s[c]) * 255 + 32895) >> 16) else @intCast(s[c]);
        out[x] = switch (h.color) {
            0 => zr.color.pack(255, b[0], b[0], b[0]),
            2 => zr.color.pack(255, b[0], b[1], b[2]),
            4 => zr.color.premultiply(b[0], b[0], b[0], b[1]),
            else => zr.color.premultiply(b[0], b[1], b[2], b[3]),
        };
    }
}
