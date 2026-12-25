//! `image` elements. Only `data:` URLs are read: a document cannot name a file or a host.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zi = @import("zig_image");
const inflate = @import("zig_inflate");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const path = @import("path.zig");
const render = @import("render.zig");
const Svg = @import("root.zig").Svg;
const Renderer = render.Renderer;
const Error = render.Error;

/// Bytes of a compressed SVG picture once unpacked.
const max_inflated = 16 << 20;

pub const Limits = struct {
    /// Pixels of one picture.
    max_pixels: u64 = 1 << 26,
    /// SVG pictures inside SVG pictures.
    max_nesting: u8 = 4,
};

pub const Picture = struct {
    kind: union(enum) { pixels: struct { list: []zr.Pixel, w: u32, h: u32 }, svg: struct { svg: Svg, bytes: []u8 } },

    pub fn deinit(p: *Picture, gpa: Allocator) void {
        switch (p.kind) {
            .pixels => |b| gpa.free(b.list),
            .svg => |*s| {
                s.svg.deinit(gpa);
                gpa.free(s.bytes);
            },
        }
        gpa.destroy(p);
    }

    pub fn size(p: *const Picture) [2]f64 {
        return switch (p.kind) {
            .pixels => |b| .{ @floatFromInt(b.w), @floatFromInt(b.h) },
            .svg => |*s| .{ s.svg.width, s.svg.height },
        };
    }

    /// `placed` takes the picture to user space, where only `shown` of it is seen.
    pub noinline fn draw(p: *const Picture, r: *Renderer, st: render.State, placed: geom.Matrix, shown: geom.Box, c: *const render.Canvas) Error!void {
        const m = st.m.mul(placed);
        var edge: path.Path = .{};
        defer edge.deinit(r.gpa);
        try edge.rect(r.gpa, shown);
        switch (p.kind) {
            .pixels => |b| {
                const back = m.invert() orelse return;
                try r.fill(&edge, st.m, .nonzero, .{ .bitmap = .{ .back = back, .pixels = b.list, .w = b.w, .h = b.h, .repeat = false, .filter = st.style.image_filter } }, st.style.smooth, c);
            },
            .svg => |*s| {
                const area = render.around(st.m.box(shown)).intersect(c.clip);
                if (area.isEmpty() or !m.finite()) return;
                var own = try r.layer(area);
                defer r.drop(&own);
                try s.svg.drawInto(.{
                    .gpa = r.gpa,
                    .work = r.work,
                    .memory = r.memory,
                    .languages = r.languages,
                    .image_limits = r.image_limits,
                    .nesting = r.nesting + 1,
                    .depth = (try r.below(try r.below(st))).depth,
                    .max_depth = r.max_depth,
                }, m, &own);
                const mask = try r.coverage(&edge, st.m, area);
                defer r.gpa.free(mask);
                try r.multiply(&own, mask);
                try r.composite(&own, c, 1, .normal);
            },
        }
    }
};

/// The picture an element names, read once; null if there is none that can be shown.
pub fn get(r: *Renderer, id: doc.Id, st: render.State) Error!?*const Picture {
    if (r.pictures.get(id)) |p| return p;
    try r.pictures.ensureUnusedCapacity(r.gpa, 1);
    const p = try load(r, id, st);
    r.pictures.putAssumeCapacity(id, p);
    return p;
}

noinline fn load(r: *Renderer, id: doc.Id, st: render.State) Error!?*Picture {
    const text = values.trim(r.d.get(id, .href) orelse return null);
    try r.work.spend(text.len * 4);
    var bytes = (try dataUrl(r.gpa, text)) orelse return null;
    var keep = false;
    defer if (!keep) r.gpa.free(bytes);
    const p = try r.gpa.create(Picture);
    errdefer r.gpa.destroy(p);
    if (zi.detect(bytes) != null) {
        var limits: zi.Limits = .{};
        limits.max_pixels = @min(limits.max_pixels, r.image_limits.max_pixels, r.memory.* / 8);
        const about = zi.info(r.gpa, bytes, .{ .limits = limits }) catch |e| return refuse(r, p, e);
        const pixels = @as(u64, about.width) * about.height;
        if (pixels > limits.max_pixels) return refuse(r, p, error.TooLarge);
        try r.work.spend(pixels * 20);
        var image = zi.decode(r.gpa, bytes, .{ .limits = limits, .damage = .keep }) catch |e| return refuse(r, p, e);
        defer image.deinit(r.gpa);
        const list = try r.gpa.alloc(zr.Pixel, @as(usize, image.width) * image.height);
        for (list, 0..) |*o, i| {
            const q = image.pixels[i * 4 ..][0..4];
            o.* = zr.color.premultiply(q[0], q[1], q[2], q[3]);
        }
        r.memory.* -|= list.len * 4;
        p.* = .{ .kind = .{ .pixels = .{ .list = list, .w = image.width, .h = image.height } } };
        return p;
    }
    if (r.nesting >= r.image_limits.max_nesting) return refuse(r, p, error.TooLarge);
    if (std.mem.startsWith(u8, bytes, "\x1f\x8b")) {
        // Deflate makes at most 1032 bytes of one. Paid even if they turn out to be of no use.
        const most: u64 = @min(@as(u64, bytes.len) * 1032, max_inflated);
        try r.work.spend(most * 4);
        const plain = inflate.decodeAlloc(r.gpa, bytes, .gzip, max_inflated) catch |e| return refuse(r, p, e);
        r.gpa.free(bytes);
        bytes = plain;
    }
    try r.work.spend(bytes.len * 20);
    // Its own pictures are read on the way, so it counts as one more level already.
    const svg = Svg.parseShared(bytes, .{ .fonts = r.fonts }, .{
        .gpa = r.gpa,
        .work = r.work,
        .memory = r.memory,
        .languages = r.languages,
        .image_limits = r.image_limits,
        .nesting = r.nesting + 1,
        .depth = (try r.below(try r.below(st))).depth,
        .max_depth = r.max_depth,
    }) catch |e| return refuse(r, p, e);
    p.* = .{ .kind = .{ .svg = .{ .svg = svg, .bytes = bytes } } };
    keep = true;
    return p;
}

/// A picture that cannot be read is left out; only a lack of memory stops the drawing.
fn refuse(r: *Renderer, p: *Picture, e: anyerror) Error!?*Picture {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    r.gpa.destroy(p);
    return null;
}

/// The bytes of `data:[type][;base64],...`.
fn dataUrl(gpa: Allocator, s: []const u8) Error!?[]u8 {
    if (s.len < 5 or !std.ascii.eqlIgnoreCase(s[0..5], "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    const head = values.trim(s[5..comma]);
    const packed_ = std.ascii.endsWithIgnoreCase(head, "base64");
    // Percent signs first: they may stand for characters of the base64 text.
    var out = try gpa.alloc(u8, s.len - comma - 1);
    errdefer gpa.free(out);
    var n: usize = 0;
    var i = comma + 1;
    while (i < s.len) : (i += 1) {
        var c = s[i];
        if (c == '%' and i + 2 < s.len) escape: {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch break :escape;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch break :escape;
            c = hi * 16 + lo;
            i += 2;
        }
        if (packed_ and (std.ascii.isWhitespace(c) or c == '=')) continue;
        out[n] = c;
        n += 1;
    }
    if (packed_) {
        const decoder = std.base64.standard_no_pad.Decoder;
        const size = decoder.calcSizeForSlice(out[0..n]) catch 0;
        const plain = try gpa.alloc(u8, size);
        errdefer gpa.free(plain);
        if (size > 0) decoder.decode(plain, out[0..n]) catch {
            gpa.free(plain);
            gpa.free(out);
            return null;
        };
        gpa.free(out);
        return plain;
    }
    out = try gpa.realloc(out, n);
    return out;
}
