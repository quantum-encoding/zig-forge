//! PNG encoder: the smallest of grey, palette, RGB and RGBA that holds every pixel exactly, with
//! a filter chosen for each row.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const types = @import("types.zig");
const png = @import("png.zig");

pub const Error = Allocator.Error || Writer.Error || error{TooLarge};

pub const Options = struct {
    level: flate.Compress.Options = .default,
};

const Kind = union(enum) {
    gray,
    gray_alpha,
    rgb,
    rgba,
    palette: Palette,

    fn code(k: Kind) u8 {
        return switch (k) {
            .gray => 0,
            .rgb => 2,
            .palette => 3,
            .gray_alpha => 4,
            .rgba => 6,
        };
    }
    fn channels(k: Kind) usize {
        return switch (k) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

const Color = [4]u8;

/// Up to 256 colours, those with alpha first.
const Palette = struct {
    colors: [256]Color = undefined,
    len: usize = 0,
    /// Slots of a hash table: an index and one, or 0.
    slots: [1024]u16 = @splat(0),

    fn slot(p: *const Palette, c: Color) usize {
        var i: usize = (@as(u32, @bitCast(c)) *% 0x9e3779b1) >> 22;
        while (p.slots[i] != 0 and !std.mem.eql(u8, &p.colors[p.slots[i] - 1], &c)) i = (i + 1) % p.slots.len;
        return i;
    }

    fn add(p: *Palette, c: Color) bool {
        const i = p.slot(c);
        if (p.slots[i] != 0) return true;
        if (p.len == 256) return false;
        p.colors[p.len] = c;
        p.len += 1;
        p.slots[i] = @intCast(p.len);
        return true;
    }

    fn sort(p: *Palette) void {
        std.mem.sort(Color, p.colors[0..p.len], {}, struct {
            fn before(_: void, a: Color, b: Color) bool {
                if (a[3] != b[3]) return a[3] < b[3];
                return std.mem.order(u8, a[0..3], b[0..3]) == .lt;
            }
        }.before);
        p.slots = @splat(0);
        for (p.colors[0..p.len], 1..) |c, n| p.slots[p.slot(c)] = @intCast(n);
    }

    fn indexOf(p: *const Palette, c: Color) u8 {
        return @intCast(p.slots[p.slot(c)] - 1);
    }
};

fn choose(i: types.Image) struct { Kind, u8 } {
    var gray = true;
    var solid = true;
    var few = true;
    // Whether every grey value can be written with 1, 2 or 4 bits.
    var steps: [3]bool = @splat(true);
    var palette: Palette = .{};
    var k: usize = 0;
    while (k < i.pixels.len) : (k += 4) {
        const c = i.pixels[k..][0..4].*;
        if (k > 0 and std.mem.eql(u8, &c, i.pixels[k - 4 ..][0..4])) continue;
        gray = gray and c[0] == c[1] and c[0] == c[2];
        solid = solid and c[3] == 255;
        for (&steps, [3]u8{ 255, 85, 17 }) |*s, n| s.* = s.* and c[0] % n == 0;
        few = few and palette.add(c);
        if (!gray and !solid and !few) break;
    }
    if (gray and solid) for (steps, [3]u8{ 1, 2, 4 }) |s, depth| {
        if (s) return .{ .gray, depth };
    };
    const depth: u8 = if (palette.len <= 2) 1 else if (palette.len <= 4) 2 else if (palette.len <= 16) 4 else 8;
    // A palette in 8 bits is no smaller than grey, and does not filter.
    if (few and !(gray and solid and depth == 8)) {
        // Its own 3 or 4 bytes a colour must pay.
        const plain = i.pixels.len / 4 * (if (gray) @as(usize, 1) else 3);
        if (plain > i.pixels.len / 4 * depth / 8 + palette.len * 3) {
            palette.sort();
            return .{ .{ .palette = palette }, depth };
        }
    }
    if (gray) return .{ if (solid) .gray else .gray_alpha, 8 };
    return .{ if (solid) .rgb else .rgba, 8 };
}

fn chunk(w: *Writer, kind: *const [4]u8, body: []const u8) Error!void {
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(body);
    try w.writeInt(u32, std.math.cast(u31, body.len) orelse return error.TooLarge, .big);
    try w.writeAll(kind);
    try w.writeAll(body);
    try w.writeInt(u32, crc.final(), .big);
}

pub fn encode(gpa: Allocator, w: *Writer, image: types.Image, options: Options) Error!void {
    std.debug.assert(image.width > 0 and image.height > 0 and image.pixels.len == @as(usize, image.width) * image.height * 4);
    if (image.width > std.math.maxInt(u31) or image.height > std.math.maxInt(u31)) return error.TooLarge;
    const kind, const depth = choose(image);
    try w.writeAll(png.signature);
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], image.width, .big);
    std.mem.writeInt(u32, head[4..8], image.height, .big);
    head[8..13].* = .{ depth, kind.code(), 0, 0, 0 };
    try chunk(w, "IHDR", &head);
    if (kind == .palette) {
        const p = &kind.palette;
        var body: [768]u8 = undefined;
        var alpha: [256]u8 = undefined;
        var clear: usize = 0;
        for (p.colors[0..p.len], 0..) |c, i| {
            body[i * 3 ..][0..3].* = c[0..3].*;
            alpha[i] = c[3];
            if (c[3] < 255) clear = i + 1;
        }
        try chunk(w, "PLTE", body[0 .. p.len * 3]);
        if (clear > 0) try chunk(w, "tRNS", alpha[0..clear]);
    }

    const bpp = kind.channels();
    const n = (@as(usize, image.width) * bpp * depth + 7) / 8;
    // Two rows, and a row for each filter with its number before it.
    const room = try gpa.alloc(u8, 2 * n + 5 * (n + 1));
    defer gpa.free(room);
    @memset(room, 0);
    var cur = room[0..n];
    var prev = room[n..][0..n];
    var tries: [5][]u8 = undefined;
    for (&tries, 0..) |*t, f| {
        t.* = room[2 * n + f * (n + 1) ..][0 .. n + 1];
        t.*[0] = @intCast(f);
    }

    var out: Writer.Allocating = try .initCapacity(gpa, 1 << 12);
    defer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const z = try gpa.create(flate.Compress);
    defer gpa.destroy(z);
    // The only thing that can stop writing to memory is a lack of it.
    z.* = flate.Compress.init(&out.writer, window, .zlib, options.level) catch return error.OutOfMemory;
    for (0..image.height) |y| {
        pack(image.row(y), kind, depth, cur);
        var best: usize = 0;
        if (kind != .palette and depth == 8) {
            var least: u64 = std.math.maxInt(u64);
            for (tries, 0..) |t, f| {
                const sum = filter(@intCast(f), cur, prev, bpp, t[1..]);
                if (sum < least) {
                    least = sum;
                    best = f;
                }
            }
        } else @memcpy(tries[0][1..], cur);
        z.writer.writeAll(tries[best]) catch return error.OutOfMemory;
        std.mem.swap([]u8, &cur, &prev);
    }
    z.finish() catch return error.OutOfMemory;
    var rest: []const u8 = out.written();
    while (rest.len > 0) {
        const part = rest[0..@min(rest.len, 1 << 30)];
        try chunk(w, "IDAT", part);
        rest = rest[part.len..];
    }
    try chunk(w, "IEND", "");
}

fn pack(row: []const u8, kind: Kind, depth: u8, out: []u8) void {
    switch (kind) {
        .rgba => @memcpy(out, row),
        .rgb => for (0..row.len / 4) |x| {
            out[x * 3 ..][0..3].* = row[x * 4 ..][0..3].*;
        },
        .gray_alpha => for (0..row.len / 4) |x| {
            out[x * 2 ..][0..2].* = .{ row[x * 4], row[x * 4 + 3] };
        },
        .gray, .palette => {
            @memset(out, 0);
            for (0..row.len / 4) |x| {
                const c = row[x * 4 ..][0..4].*;
                const v = if (kind == .palette) kind.palette.indexOf(c) else c[0] >> @intCast(8 - depth);
                const bit = x * depth;
                out[bit / 8] |= v << @intCast(8 - depth - bit % 8);
            }
        },
    }
}

/// Filter a row, and add up how far its bytes are from 0.
fn filter(kind: u3, cur: []const u8, prev: []const u8, bpp: usize, out: []u8) u64 {
    var sum: u64 = 0;
    for (cur, prev, out, 0..) |c, b, *o, i| {
        const a = if (i >= bpp) cur[i - bpp] else 0;
        const v = c -% switch (kind) {
            0 => 0,
            1 => a,
            2 => b,
            3 => @as(u8, @intCast((@as(u16, a) + b) / 2)),
            else => png.paeth(a, b, if (i >= bpp) prev[i - bpp] else 0),
        };
        o.* = v;
        sum += @min(v, 0 -% v);
    }
    return sum;
}
