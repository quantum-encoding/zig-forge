//! AVIF (AV1 Image File Format 1.2 on HEIF, ISO/IEC 23008-12): still pictures, grids, separate
//! alpha, cropping and turning, and image sequences. AV1 itself is zig_video's work. YCbCr
//! becomes RGB with libavif's arithmetic, chroma interpolated bilinearly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zv = @import("zig_video");
const types = @import("types.zig");
const Error = types.Error;
const Context = types.Context;

pub const limits = struct {
    pub const max_tiles = 1024;
    pub const max_items = 8192;
    pub const max_references = 8192;
    pub const max_boxes = 65536;
    /// AV1 frames in one item or sample, those that are never shown included. A picture has one
    /// for each layer, of which AV1 allows 32.
    pub const max_frames = 32;
};

// ---- boxes -------------------------------------------------------------------------------------

const Bytes = struct {
    d: []const u8,

    fn take(b: *Bytes, n: usize) Error![]const u8 {
        if (n > b.d.len) return error.Damaged;
        defer b.d = b.d[n..];
        return b.d[0..n];
    }
    fn int(b: *Bytes, comptime T: type) Error!T {
        return std.mem.readInt(T, (try b.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
    /// A number of 0 to 8 bytes.
    fn number(b: *Bytes, n: usize) Error!u64 {
        var v: u64 = 0;
        for (try b.take(n)) |x| v = v << 8 | x;
        return v;
    }
};

const Box = struct {
    kind: [4]u8,
    body: []const u8,

    fn is(b: Box, kind: *const [4]u8) bool {
        return std.mem.eql(u8, &b.kind, kind);
    }
    /// Version, flags and what follows them.
    fn full(b: Box) Error!struct { u8, u24, Bytes } {
        var r: Bytes = .{ .d = b.body };
        const v = try r.int(u32);
        return .{ @intCast(v >> 24), @truncate(v), r };
    }
};

const Boxes = struct {
    d: []const u8,
    left: usize = limits.max_boxes,

    fn next(s: *Boxes) Error!?Box {
        if (s.d.len == 0) return null;
        if (s.left == 0) return error.TooLarge;
        s.left -= 1;
        var r: Bytes = .{ .d = s.d };
        var size: u64 = try r.int(u32);
        const kind = (try r.take(4))[0..4].*;
        if (size == 1) size = try r.int(u64) else if (size == 0) size = s.d.len;
        const head = s.d.len - r.d.len;
        if (size < head or size > s.d.len) return error.Damaged;
        defer s.d = s.d[@intCast(size)..];
        return .{ .kind = kind, .body = s.d[head..@intCast(size)] };
    }

    fn find(d: []const u8, kind: *const [4]u8) Error!?Box {
        var it: Boxes = .{ .d = d };
        while (try it.next()) |b| if (b.is(kind)) return b;
        return null;
    }
};

/// Major and compatible brands.
fn hasBrand(d: []const u8, brands: []const *const [4]u8) bool {
    if (d.len < 16 or !std.mem.eql(u8, d[4..8], "ftyp")) return false;
    const n = @min(std.mem.readInt(u32, d[0..4], .big), d.len, 1024);
    var i: usize = 8;
    while (i + 4 <= n) : (i += 4) for (brands) |b| {
        if (i != 12 and std.mem.eql(u8, d[i..][0..4], b)) return true;
    };
    return false;
}

pub fn is(d: []const u8) bool {
    return hasBrand(d, &.{ "avif", "avis" });
}

// ---- items -------------------------------------------------------------------------------------

/// Colour as numbers (ITU-T H.273).
const Cicp = struct { primaries: u16 = 2, transfer: u16 = 2, matrix: u16 = 2, full: bool = false };

const Colour = struct {
    cicp: ?Cicp = null,
    icc: ?[]const u8 = null,

    fn read(c: *Colour, b: []const u8) Error!void {
        var r: Bytes = .{ .d = b };
        const kind = try r.take(4);
        if (std.mem.eql(u8, kind, "nclx")) {
            if (c.cicp != null) return;
            c.cicp = .{ .primaries = try r.int(u16), .transfer = try r.int(u16), .matrix = try r.int(u16), .full = try r.int(u8) >> 7 == 1 };
        } else if (std.mem.eql(u8, kind, "prof") or std.mem.eql(u8, kind, "rICC")) {
            if (c.icc == null) c.icc = r.d;
        }
    }
};

const Properties = struct {
    size: ?[2]u32 = null,
    colour: Colour = .{},
    alpha: bool = false,
    point: u5 = 0,
    crop: ?[8]u32 = null,
    turn: u2 = 0,
    mirror: ?u1 = null,
    has_config: bool = false,

    fn orientation(p: Properties) types.Orientation {
        // The turn is anticlockwise and comes before the mirroring.
        const o = ([4]types.Orientation{ .normal, .rotate270, .rotate180, .rotate90 })[p.turn];
        return o.then(if (p.mirror) |m| (if (m == 0) .flip else .mirror) else .normal);
    }
};

/// The tables of a file's meta box.
const Meta = struct {
    file: []const u8,
    primary: u32,
    infos: []const Info,
    references: []const Reference,
    locations: Bytes,
    location_version: u8,
    idat: []const u8 = &.{},
    properties: []const Box,
    /// By item, in rising order.
    associations: []const Association,

    const Info = struct { id: u32, kind: [4]u8 };
    const Reference = struct { kind: [4]u8, from: u32, to: u32 };
    /// The properties of one item: indexes, with 0x8000 for an essential one.
    const Association = struct {
        id: u32,
        indexes: []const u16,

        fn before(_: void, a: Association, b: Association) bool {
            return a.id < b.id;
        }
        fn order(id: u32, a: Association) std.math.Order {
            return std.math.order(id, a.id);
        }
    };

    fn read(a: Allocator, file: []const u8) Error!Meta {
        const box = blk: {
            var it: Boxes = .{ .d = file };
            // What follows the meta box may be cut off.
            while (try it.next()) |b| if (b.is("meta")) break :blk b;
            return error.Damaged;
        };
        const body = (try box.full())[2].d;
        const handler = try Boxes.find(body, "hdlr") orelse return error.Damaged;
        if (handler.body.len < 12 or !std.mem.eql(u8, handler.body[8..12], "pict")) return error.Damaged;
        var primary: ?u32 = null;
        var infos: std.ArrayList(Info) = .empty;
        var references: std.ArrayList(Reference) = .empty;
        var properties: std.ArrayList(Box) = .empty;
        var associations: std.ArrayList(Association) = .empty;
        var locations: ?Bytes = null;
        var location_version: u8 = 0;
        var idat: []const u8 = &.{};
        var it: Boxes = .{ .d = body };
        while (try it.next()) |b| {
            if (b.is("pitm")) {
                const version, _, var r = try b.full();
                primary = if (version == 0) try r.int(u16) else try r.int(u32);
            } else if (b.is("iinf")) {
                const version, _, var r = try b.full();
                _ = try r.number(if (version == 0) 2 else 4);
                var entries: Boxes = .{ .d = r.d };
                while (try entries.next()) |e| {
                    if (!e.is("infe")) continue;
                    const v, _, var q = try e.full();
                    if (v < 2) continue;
                    if (infos.items.len == limits.max_items) return error.TooLarge;
                    const id: u32 = if (v == 2) try q.int(u16) else try q.int(u32);
                    _ = try q.int(u16);
                    try infos.append(a, .{ .id = id, .kind = (try q.take(4))[0..4].* });
                }
            } else if (b.is("iref")) {
                const version, _, const r = try b.full();
                const wide: usize = if (version == 0) 2 else 4;
                var entries: Boxes = .{ .d = r.d };
                while (try entries.next()) |e| {
                    var q: Bytes = .{ .d = e.body };
                    const from: u32 = @intCast(try q.number(wide));
                    for (0..try q.int(u16)) |_| {
                        if (references.items.len == limits.max_references) return error.TooLarge;
                        try references.append(a, .{ .kind = e.kind, .from = from, .to = @intCast(try q.number(wide)) });
                    }
                }
            } else if (b.is("iloc")) {
                location_version, _, locations = try b.full();
            } else if (b.is("idat")) {
                idat = b.body;
            } else if (b.is("iprp")) {
                var parts: Boxes = .{ .d = b.body };
                while (try parts.next()) |e| {
                    if (e.is("ipco")) {
                        if (properties.items.len > 0) return error.Damaged;
                        var all: Boxes = .{ .d = e.body };
                        while (try all.next()) |x| try properties.append(a, x);
                    } else if (e.is("ipma")) {
                        const version, const flags, var r = try e.full();
                        for (0..try r.int(u32)) |_| {
                            const id: u32 = if (version == 0) try r.int(u16) else try r.int(u32);
                            const indexes = try a.alloc(u16, try r.int(u8));
                            for (indexes) |*o| o.* = if (flags & 1 == 1) try r.int(u16) else blk: {
                                const v: u16 = try r.int(u8);
                                break :blk ((v & 0x80) << 8) | (v & 0x7f);
                            };
                            try associations.append(a, .{ .id = id, .indexes = indexes });
                        }
                    }
                }
            }
        }
        std.mem.sort(Association, associations.items, {}, Association.before);
        // An item is listed once (ISO/IEC 23008-12, 9.3.1), which bounds the work of looking at one.
        for (associations.items, 0..) |x, i| if (i > 0 and associations.items[i - 1].id == x.id) return error.Damaged;
        return .{
            .file = file,
            .primary = primary orelse return error.Damaged,
            .infos = infos.items,
            .references = references.items,
            .locations = locations orelse return error.Damaged,
            .location_version = location_version,
            .idat = idat,
            .properties = properties.items,
            .associations = associations.items,
        };
    }

    fn kindOf(m: *const Meta, id: u32) Error![4]u8 {
        for (m.infos) |i| if (i.id == id) return i.kind;
        return error.Damaged;
    }

    /// The first item that refers to `to`, and is accepted by `ok`.
    fn referring(m: *const Meta, kind: *const [4]u8, to: u32, ok: *const fn (*const Meta, u32) Error!bool) Error!?u32 {
        for (m.references) |r| if (r.to == to and std.mem.eql(u8, &r.kind, kind) and try ok(m, r.from)) return r.from;
        return null;
    }

    fn refers(m: *const Meta, kind: *const [4]u8, from: u32, to: u32) bool {
        for (m.references) |r| if (r.from == from and r.to == to and std.mem.eql(u8, &r.kind, kind)) return true;
        return false;
    }

    fn propertiesOf(m: *const Meta, id: u32) Error!Properties {
        var p: Properties = .{};
        const at = std.sort.binarySearch(Association, m.associations, id, Association.order) orelse return p;
        for (m.associations[at].indexes) |x| {
            const index = x & 0x7fff;
            if (index == 0) continue;
            if (index > m.properties.len) return error.Damaged;
            const b = m.properties[index - 1];
            var r: Bytes = .{ .d = b.body };
            if (b.is("ispe")) {
                _ = try r.int(u32);
                p.size = .{ try r.int(u32), try r.int(u32) };
            } else if (b.is("colr")) {
                try p.colour.read(b.body);
            } else if (b.is("auxC")) {
                p.alpha = try namesAlpha(b.body);
            } else if (b.is("a1op")) {
                p.point = std.math.cast(u5, try r.int(u8)) orelse return error.Damaged;
            } else if (b.is("clap")) {
                var v: [8]u32 = undefined;
                for (&v) |*o| o.* = try r.int(u32);
                p.crop = v;
            } else if (b.is("irot")) {
                p.turn = @truncate(try r.int(u8));
            } else if (b.is("imir")) {
                p.mirror = @truncate(try r.int(u8));
            } else if (b.is("av1C")) {
                p.has_config = true;
            } else if (x & 0x8000 != 0 and !b.is("pixi") and !b.is("pasp") and !b.is("lsel")) {
                // Something without which the picture is not to be shown.
                return error.Unsupported;
            }
        }
        return p;
    }

    /// An item's bytes, joined when the file has them in pieces.
    fn data(m: *const Meta, a: Allocator, id: u32) Error![]const u8 {
        var r = m.locations;
        const version = m.location_version;
        if (version > 2) return error.Unsupported;
        const sizes = try r.int(u16);
        const offset_size = sizes >> 12;
        const length_size = sizes >> 8 & 15;
        const base_size = sizes >> 4 & 15;
        const index_size = if (version > 0) sizes & 15 else 0;
        for ([4]u16{ offset_size, length_size, base_size, index_size }) |n| if (n != 0 and n != 4 and n != 8) return error.Damaged;
        const count: u32 = if (version < 2) try r.int(u16) else try r.int(u32);
        for (0..count) |_| {
            const this: u32 = if (version < 2) try r.int(u16) else try r.int(u32);
            const method = if (version > 0) try r.int(u16) & 15 else 0;
            if (try r.int(u16) != 0 and this == id) return error.Unsupported;
            const base = try r.number(base_size);
            const extents = try r.int(u16);
            if (this != id) {
                _ = try r.take(@as(usize, extents) * (index_size + offset_size + length_size));
                continue;
            }
            const from = switch (method) {
                0 => m.file,
                1 => m.idat,
                else => return error.Unsupported,
            };
            var joined: std.ArrayList(u8) = .empty;
            for (0..extents) |_| {
                _ = try r.number(index_size);
                const at = std.math.add(u64, base, try r.number(offset_size)) catch return error.Damaged;
                const length = try r.number(length_size);
                if (at > from.len) return error.Damaged;
                const n = if (length == 0) from.len - at else length;
                if (n > from.len - at) return error.Damaged;
                const part = from[@intCast(at)..][0..@intCast(n)];
                if (extents == 1) return part;
                // Pieces may not add up to more than the file they come from.
                if (joined.items.len + part.len > from.len) return error.Damaged;
                try joined.appendSlice(a, part);
            }
            if (joined.items.len == 0) return error.Damaged;
            return joined.items;
        }
        return error.Damaged;
    }
};

/// Whether an auxC or auxi box says that the picture is another one's alpha.
fn namesAlpha(body: []const u8) Error!bool {
    const text = body[@min(4, body.len)..];
    const urn = text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse return error.Damaged];
    return std.mem.eql(u8, urn, "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha") or std.mem.eql(u8, urn, "urn:mpeg:hevc:2015:auxid:1");
}

fn isAlpha(m: *const Meta, id: u32) Error!bool {
    return (try m.propertiesOf(id)).alpha;
}

// ---- planes ------------------------------------------------------------------------------------

/// Samples of a whole picture.
const Planar = struct {
    w: u32,
    h: u32,
    depth: u4,
    sx: u1,
    sy: u1,
    mono: bool,
    cicp: Cicp,
    /// Luma, then chroma of `cw` samples a row.
    y: []u16,
    u: []u16,
    v: []u16,
    cw: usize,
    ch: usize,

    fn init(a: Allocator, w: u32, h: u32, c: zv.header.ColorConfig) Error!Planar {
        const cw = (@as(usize, w) + c.subsampling_x) >> c.subsampling_x;
        const ch = (@as(usize, h) + c.subsampling_y) >> c.subsampling_y;
        const chroma = if (c.mono_chrome) 0 else cw * ch;
        return .{
            .w = w,
            .h = h,
            .depth = c.bit_depth,
            .sx = c.subsampling_x,
            .sy = c.subsampling_y,
            .mono = c.mono_chrome,
            .cicp = .{ .primaries = c.color_primaries, .transfer = c.transfer_characteristics, .matrix = c.matrix_coefficients, .full = c.full_range },
            .y = try a.alloc(u16, @as(usize, w) * h),
            .u = try a.alloc(u16, chroma),
            .v = try a.alloc(u16, chroma),
            .cw = cw,
            .ch = ch,
        };
    }

    /// Copy a decoded picture to a place in this one, as much of it as falls inside.
    fn put(p: *Planar, o: zv.Output, x: usize, y: usize) Error!void {
        const c = o.color;
        if (c.bit_depth != p.depth or c.mono_chrome != p.mono) return error.Damaged;
        if (!p.mono and (c.subsampling_x != p.sx or c.subsampling_y != p.sy)) return error.Damaged;
        const planes = [3]struct { []u16, usize, usize, usize, usize }{
            .{ p.y, p.w, p.h, x, y },
            .{ p.u, p.cw, p.ch, x >> p.sx, y >> p.sy },
            .{ p.v, p.cw, p.ch, x >> p.sx, y >> p.sy },
        };
        for (planes[0..if (p.mono) 1 else 3], o.planes[0..if (p.mono) 1 else 3]) |to, from| {
            const data, const w, const h, const x0, const y0 = to;
            if (x0 >= w or y0 >= h) continue;
            const n = @min(from.width, w - x0);
            for (0..@min(from.height, h - y0)) |j| @memcpy(data[(y0 + j) * w + x0 ..][0..n], from.row(j)[0..n]);
        }
    }
};

/// The errors of zig_video by this library's names.
fn ours(e: zv.decoder.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FrameTooLarge => error.TooLarge,
        error.Unsupported => error.Unsupported,
        else => error.Damaged,
    };
}

/// Pixels that may still be decoded, counted before that is done: frames that are never shown
/// cost as much as others, and may take a few bytes each.
const Work = struct {
    left: u64,

    /// A grid's tiles have less than four times the area of the picture, and so has its alpha.
    fn still(l: types.Limits) Work {
        return .{ .left = l.max_pixels *| 8 };
    }
    /// Colour and alpha, and as many frames that are not shown.
    fn animation(l: types.Limits) Work {
        return .{ .left = l.max_animation_pixels *| 4 };
    }

    fn charge(k: *Work, d: []const u8, w: u32, h: u32) Error!void {
        var it: zv.obu.Iterator = .{ .data = d };
        var n: usize = 0;
        while (it.next() catch return error.Damaged) |o| switch (o.type) {
            .frame, .frame_header => {
                n += 1;
                if (n > limits.max_frames) return error.TooLarge;
                k.left = std.math.sub(u64, k.left, @as(u64, w) * h) catch return error.TooLarge;
            },
            else => {},
        };
    }
};

fn decoderFor(c: Context, w: u32, h: u32, point: u5) zv.Decoder {
    return .init(c.gpa, .{ .max_frame_samples = @as(u64, w) * h, .operating_point = point });
}

/// One item, coded or a grid of others, as planes.
fn planar(c: Context, a: Allocator, work: *Work, m: *const Meta, id: u32) Error!Planar {
    const p = try m.propertiesOf(id);
    const size = p.size orelse return error.Damaged;
    try c.limits.check(size[0], size[1]);
    const kind = try m.kindOf(id);
    if (std.mem.eql(u8, &kind, "av01")) {
        var out: ?Planar = null;
        try tile(c, a, work, m, id, size, 0, 0, &out);
        return out.?;
    }
    if (!std.mem.eql(u8, &kind, "grid")) return error.Unsupported;

    var r: Bytes = .{ .d = try m.data(a, id) };
    if (try r.int(u8) != 0) return error.Unsupported;
    const wide = try r.int(u8) & 1 == 1;
    const down = @as(usize, try r.int(u8)) + 1;
    const across = @as(usize, try r.int(u8)) + 1;
    const w: u32 = if (wide) try r.int(u32) else try r.int(u16);
    const h: u32 = if (wide) try r.int(u32) else try r.int(u16);
    if (w != size[0] or h != size[1]) return error.Damaged;
    if (down * across > limits.max_tiles) return error.TooLarge;
    var n: usize = 0;
    var first: [2]u32 = undefined;
    var out: ?Planar = null;
    for (m.references) |f| {
        if (f.from != id or !std.mem.eql(u8, &f.kind, "dimg")) continue;
        if (n == down * across) return error.Damaged;
        if (!std.mem.eql(u8, &try m.kindOf(f.to), "av01")) return error.Unsupported;
        const s = (try m.propertiesOf(f.to)).size orelse return error.Damaged;
        if (n == 0) {
            first = s;
            // The tiles cover the picture, and none is outside it: so their area, which is the
            // work there is, is less than four times the picture's.
            const tw: u64 = s[0];
            const th: u64 = s[1];
            if (tw * across < w or th * down < h or tw * (across - 1) >= w or th * (down - 1) >= h) return error.Damaged;
        } else if (s[0] != first[0] or s[1] != first[1]) return error.Damaged;
        if (n == 0) {
            // Take the format from the first tile, then make room for all of them.
            var one: ?Planar = null;
            try tile(c, a, work, m, f.to, s, 0, 0, &one);
            const o = one.?;
            if ((o.sx == 1 and s[0] % 2 == 1 and across > 1) or (o.sy == 1 and s[1] % 2 == 1 and down > 1)) return error.Damaged;
            var all = try Planar.init(a, w, h, .{ .bit_depth = o.depth, .subsampling_x = o.sx, .subsampling_y = o.sy, .mono_chrome = o.mono });
            all.cicp = o.cicp;
            copy(all.y, all.w, o.y, o.w);
            if (!o.mono) {
                copy(all.u, all.cw, o.u, o.cw);
                copy(all.v, all.cw, o.v, o.cw);
            }
            out = all;
        } else try tile(c, a, work, m, f.to, s, @as(usize, n % across) * first[0], @as(usize, n / across) * first[1], &out);
        n += 1;
    }
    if (n != down * across) return error.Damaged;
    return out.?;
}

/// The top left of one plane, as far as both go.
fn copy(to: []u16, tw: usize, from: []const u16, fw: usize) void {
    const n = @min(tw, fw);
    for (0..@min(to.len / tw, from.len / fw)) |j| @memcpy(to[j * tw ..][0..n], from[j * fw ..][0..n]);
}

/// Decode an av01 item into `out`, which is made to fit when it is null.
fn tile(c: Context, a: Allocator, work: *Work, m: *const Meta, id: u32, size: [2]u32, x: usize, y: usize, out: *?Planar) Error!void {
    const p = try m.propertiesOf(id);
    if (!p.has_config) return error.Damaged;
    try c.limits.check(size[0], size[1]);
    var dec = decoderFor(c, size[0], size[1], p.point);
    defer dec.deinit();
    const d = try m.data(a, id);
    try work.charge(d, size[0], size[1]);
    dec.decode(d) catch |e| return ours(e);
    var got = false;
    // Of a picture in layers the last is the best.
    while (try dec.next()) |o| {
        if (o.width != size[0] or o.height != size[1]) continue;
        if (out.* == null) out.* = try .init(a, o.width, o.height, o.color);
        try out.*.?.put(o, x, y);
        got = true;
    }
    if (!got) return error.Damaged;
}

// ---- colour ------------------------------------------------------------------------------------

/// Kr and Kb, or null for a matrix that is not of that kind.
fn weights(c: Cicp) ?[2]f32 {
    return switch (c.matrix) {
        1 => .{ 0.2126, 0.0722 },
        4 => .{ 0.30, 0.11 },
        // Unspecified is taken for BT.601, as by libavif.
        2, 5, 6 => .{ 0.299, 0.114 },
        7 => .{ 0.212, 0.087 },
        9 => .{ 0.2627, 0.0593 },
        // Derived from the primaries.
        12 => switch (c.primaries) {
            1, 2 => .{ 0.2126, 0.0722 },
            9 => .{ 0.2627, 0.0593 },
            else => null,
        },
        else => null,
    };
}

fn draw(a: Allocator, p: Planar, c: Cicp, alpha: ?Planar, premultiplied: bool, out: []u8) Error!void {
    const top = (@as(u32, 1) << p.depth) - 1;
    const unit = @as(u32, 1) << (p.depth - 8);
    const identity = c.matrix == 0;
    const ycgco = c.matrix == 8;
    if (!p.mono) {
        if (identity and (p.sx == 1 or p.sy == 1)) return error.Damaged;
        if (!identity and !ycgco and weights(c) == null) return error.Unsupported;
    }
    const k = weights(c) orelse [2]f32{ 0, 0 };
    const kr = k[0];
    const kb = k[1];
    const kg = 1 - kr - kb;
    const luma = try a.alloc(f32, top + 1);
    const chroma = try a.alloc(f32, top + 1);
    const y_low: f32 = @floatFromInt(if (c.full) 0 else 16 * unit);
    const y_range: f32 = @floatFromInt(if (c.full) top else 219 * unit);
    const c_range: f32 = @floatFromInt(if (c.full) top else 224 * unit);
    const middle: f32 = @floatFromInt(@as(u32, 1) << (p.depth - 1));
    for (luma, chroma, 0..) |*l, *q, i| {
        const v: f32 = @floatFromInt(i);
        l.* = (v - y_low) / y_range;
        q.* = if (identity) l.* else (v - middle) / c_range;
    }
    for (0..p.h) |j| {
        const line = p.y[j * p.w ..][0..p.w];
        const near = (j >> p.sy) * p.cw;
        const far = if (p.sy == 0 or j == 0 or (j == p.h - 1 and j % 2 == 1)) near else if (j % 2 == 1) near + p.cw else near - p.cw;
        for (line, 0..) |s, i| {
            const l = luma[@min(s, top)];
            var rgb: [3]f32 = @splat(l);
            if (!p.mono) {
                const n = i >> p.sx;
                const f = if (p.sx == 0 or i == 0 or (i == p.w - 1 and i % 2 == 1)) n else if (i % 2 == 1) n + 1 else n - 1;
                var q: [2]f32 = undefined;
                for (&q, [2][]const u16{ p.u, p.v }) |*o, plane| {
                    const at = struct {
                        fn at(t: []const f32, x: []const u16, z: usize) f32 {
                            return t[@min(x[z], t.len - 1)];
                        }
                    }.at;
                    o.* = if (p.sx == 0 and p.sy == 0)
                        at(chroma, plane, near + n)
                    else
                        (at(chroma, plane, near + n) * (9.0 / 16.0)) + (at(chroma, plane, near + f) * (3.0 / 16.0)) + (at(chroma, plane, far + n) * (3.0 / 16.0)) + (at(chroma, plane, far + f) * (1.0 / 16.0));
                }
                rgb = if (identity) .{ q[1], l, q[0] } else if (ycgco) .{ l - q[0] + q[1], l + q[0], l - q[0] - q[1] } else .{
                    l + (2 * (1 - kr)) * q[1],
                    l - ((2 * ((kr * (1 - kr) * q[1]) + (kb * (1 - kb) * q[0]))) / kg),
                    l + (2 * (1 - kb)) * q[0],
                };
            }
            const o = out[(j * p.w + i) * 4 ..][0..4];
            for (o[0..3], rgb) |*v, x| v.* = @intFromFloat(0.5 + std.math.clamp(x, 0, 1) * 255);
            o[3] = if (alpha) |q| opacity(q, j * p.w + i) else 255;
            if (premultiplied and alpha != null and o[3] < 255) for (o[0..3]) |*v| {
                v.* = if (o[3] == 0) 0 else @intFromFloat(@min(255, @floor(@as(f32, @floatFromInt(v.*)) * 255 / @as(f32, @floatFromInt(o[3])) + 0.5)));
            };
        }
    }
}

fn opacity(p: Planar, i: usize) u8 {
    const top = (@as(u32, 1) << p.depth) - 1;
    const unit = @as(u32, 1) << (p.depth - 8);
    var v: u32 = @min(p.y[i], top);
    if (!p.cicp.full) v = @min(top, ((v -| 16 * unit) * top + 219 * unit / 2) / (219 * unit));
    if (p.depth == 8) return @intCast(v);
    return @intFromFloat(0.5 + @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(top)) * 255);
}

/// What `types.Raw` needs to know of a picture's colours.
fn describe(c: Context, colour: Colour, cicp: Cicp, out: *types.Raw) Error!void {
    if (colour.icc) |d| {
        // One too large to use still makes the colours not sRGB.
        out.icc = try c.gpa.dupe(u8, if (d.len <= c.limits.max_profile) d else &.{});
        return;
    }
    const d65 = [2]f64{ 0.3127, 0.3290 };
    const primaries: ?[4][2]f64 = switch (cicp.primaries) {
        5 => .{ d65, .{ 0.64, 0.33 }, .{ 0.29, 0.60 }, .{ 0.15, 0.06 } },
        6, 7 => .{ d65, .{ 0.63, 0.34 }, .{ 0.31, 0.595 }, .{ 0.155, 0.07 } },
        9 => .{ d65, .{ 0.708, 0.292 }, .{ 0.170, 0.797 }, .{ 0.131, 0.046 } },
        11 => .{ .{ 0.314, 0.351 }, .{ 0.68, 0.32 }, .{ 0.265, 0.69 }, .{ 0.15, 0.06 } },
        12 => .{ d65, .{ 0.68, 0.32 }, .{ 0.265, 0.69 }, .{ 0.15, 0.06 } },
        22 => .{ d65, .{ 0.63, 0.34 }, .{ 0.295, 0.605 }, .{ 0.155, 0.077 } },
        else => null,
    };
    const gamma: f64 = switch (cicp.transfer) {
        5 => 1.0 / 2.8,
        8 => 1,
        // PQ and HLG are brighter than sRGB can be; that takes tone mapping, which this is not.
        16, 18 => {
            out.icc = try c.gpa.alloc(u8, 0);
            return;
        },
        // The curves of video and sRGB are all meant for much the same screen.
        else => 1.0 / 2.2,
    };
    if (primaries != null or cicp.transfer == 5 or cicp.transfer == 8) out.described = .{ .gamma = gamma, .primaries = primaries };
}

// ---- pictures ----------------------------------------------------------------------------------

pub fn info(c: Context, d: []const u8) Error!types.Info {
    if (!is(d)) return error.Damaged;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    if (hasBrand(d, &.{"avis"})) if (try Player.init(c, d)) |p| {
        var player = p;
        defer player.deinit();
        return .{ .format = .avif, .width = p.w, .height = p.h, .frames = p.color.demux.sample_count, .has_profile = p.colour.icc != null };
    };
    const m = try Meta.read(arena.allocator(), d);
    const p = try m.propertiesOf(m.primary);
    const size = p.size orelse return error.Damaged;
    try c.limits.check(size[0], size[1]);
    return .{ .format = .avif, .width = size[0], .height = size[1], .orientation = p.orientation(), .has_profile = p.colour.icc != null };
}

/// The primary picture; of a file with only a sequence, its first frame.
pub fn decode(c: Context, d: []const u8) Error!types.Raw {
    if (!is(d)) return error.Damaged;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const m = Meta.read(a, d) catch |e| {
        if (e != error.Damaged) return e;
        var p = try Player.init(c, d) orelse return e;
        defer p.deinit();
        _ = try p.next() orelse return e;
        var out: types.Raw = .{ .image = .{ .width = p.w, .height = p.h, .pixels = p.canvas } };
        try p.describeTo(&out);
        p.canvas = &.{};
        return out;
    };
    const p = try m.propertiesOf(m.primary);
    var work: Work = .still(c.limits);
    const picture = try planar(c, a, &work, &m, m.primary);
    const alpha_id = try m.referring("auxl", m.primary, isAlpha);
    var alpha: ?Planar = null;
    if (alpha_id) |id| alpha = try planar(c, a, &work, &m, id) else if (std.mem.eql(u8, &try m.kindOf(m.primary), "grid")) alpha = try tileAlpha(c, a, &work, &m);
    if (alpha) |x| if (x.w != picture.w or x.h != picture.h) return error.Unsupported;

    var out: types.Raw = .{ .image = try .init(c.gpa, picture.w, picture.h), .orientation = p.orientation(), .crop = null };
    errdefer out.deinit(c.gpa);
    const cicp = p.colour.cicp orelse picture.cicp;
    try draw(a, picture, cicp, alpha, alpha_id != null and m.refers("prem", m.primary, alpha_id.?), out.image.pixels);
    if (p.crop) |v| out.crop = try rectangle(v, picture.w, picture.h);
    try describe(c, p.colour, cicp, &out);
    return out;
}

/// Alpha of a grid whose tiles each have their own: the same grid again, of those.
fn tileAlpha(c: Context, a: Allocator, work: *Work, m: *const Meta) Error!?Planar {
    var tiles: std.ArrayList(Meta.Reference) = .empty;
    for (m.references) |r| {
        if (r.from != m.primary or !std.mem.eql(u8, &r.kind, "dimg")) continue;
        if (tiles.items.len == limits.max_tiles) return error.TooLarge;
        try tiles.append(a, r);
    }
    const found = try a.alloc(bool, tiles.items.len);
    @memset(found, false);
    // Once through the references, as each may name an item with many properties.
    for (m.references) |r| {
        if (!std.mem.eql(u8, &r.kind, "auxl")) continue;
        var alpha: ?bool = null;
        for (tiles.items, found) |*t, *f| {
            if (f.* or t.to != r.to) continue;
            if (alpha == null) alpha = try isAlpha(m, r.from);
            if (!alpha.?) break;
            t.to = r.from;
            f.* = true;
        }
    }
    if (tiles.items.len == 0 or std.mem.indexOfScalar(bool, found, false) != null) return null;
    var other = m.*;
    other.references = tiles.items;
    return try planar(c, a, work, &other, m.primary);
}

/// A clean aperture as whole pixels: left, top, width, height.
fn rectangle(v: [8]u32, w: u32, h: u32) Error![4]u32 {
    var out: [4]u32 = undefined;
    for ([2]u32{ w, h }, 0..) |side, i| {
        const n: i64 = v[i * 2];
        const d: i64 = v[i * 2 + 1];
        const on: i64 = @as(i32, @bitCast(v[4 + i * 2]));
        const od: i64 = v[5 + i * 2];
        if (d == 0 or od == 0 or @rem(n, d) != 0 or od > 1 << 30) return error.Damaged;
        const length = @divExact(n, d);
        if (length < 1 or length > side) return error.Damaged;
        // The centre is moved by on/od: left = (side - length) / 2 + on / od.
        const twice = (side - length) * od + 2 * on;
        if (twice < 0 or @rem(twice, 2 * od) != 0) return error.Damaged;
        const left = @divExact(twice, 2 * od);
        if (left + length > side) return error.Damaged;
        out[i] = @intCast(left);
        out[i + 2] = @intCast(length);
    }
    return out;
}

// ---- sequences ---------------------------------------------------------------------------------

const Track = struct {
    demux: zv.container.mp4.Demuxer,
    decoder: zv.Decoder,
};

/// The frames of an image sequence.
pub const Player = struct {
    c: Context,
    work: Work,
    /// The tracks' boxes, and what they need for a frame.
    arena: std.heap.ArenaAllocator,
    w: u32,
    h: u32,
    color: Track,
    alpha: ?Track,
    premultiplied: bool,
    colour: Colour,
    cicp: ?Cicp = null,
    canvas: []u8 = &.{},
    loops: u32,
    index: u32 = 0,

    /// Null when the file has no sequence that can be played.
    pub fn init(c: Context, d: []const u8) Error!?Player {
        if (!hasBrand(d, &.{"avis"})) return null;
        const moov = blk: {
            var it: Boxes = .{ .d = d };
            while (it.next() catch return null) |b| if (b.is("moov")) break :blk b.body;
            return null;
        };
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var found: ?Header = null;
        var it: Boxes = .{ .d = moov };
        while (try it.next()) |b| if (b.is("trak")) {
            const h = try Header.read(b.body);
            if (found == null and h.is("pict")) found = h;
        };
        const main = found orelse {
            arena.deinit();
            return null;
        };
        var second: ?Header = null;
        it = .{ .d = moov };
        while (try it.next()) |b| if (b.is("trak")) {
            const h = try Header.read(b.body);
            if (h.is("auxv") and h.alpha and h.aux_for == main.id and second == null) second = h;
        };
        const color = try open(c, a, d, main);
        const i = color.demux.info;
        try c.limits.check(i.width, i.height);
        if (color.demux.sample_count > c.limits.max_frames) return error.TooLarge;
        var alpha: ?Track = null;
        if (second) |s| {
            const t = try open(c, a, d, s);
            if (t.demux.info.width != i.width or t.demux.info.height != i.height) return error.Unsupported;
            alpha = t;
        }
        return .{
            .c = c,
            .work = .animation(c.limits),
            .arena = arena,
            .w = i.width,
            .h = i.height,
            .color = color,
            .alpha = alpha,
            .premultiplied = if (second) |s| main.premultiplied_by == s.id else false,
            .colour = main.colour,
            .loops = main.loops,
        };
    }

    /// The parts of a trak box that zig_video's demuxer does not give.
    const Header = struct {
        body: []const u8,
        id: u32,
        handler: [4]u8,
        aux_for: u32 = 0,
        premultiplied_by: u32 = 0,
        /// True unless the track says that it is something else, such as depth.
        alpha: bool = true,
        colour: Colour = .{},
        loops: u32 = 0,

        fn is(h: Header, kind: *const [4]u8) bool {
            return std.mem.eql(u8, &h.handler, kind);
        }

        fn read(b: []const u8) Error!Header {
            const version, _, var r = try (try Boxes.find(b, "tkhd") orelse return error.Damaged).full();
            const wide: usize = if (version == 1) 8 else 4;
            _ = try r.take(2 * wide);
            var h: Header = .{ .body = b, .id = try r.int(u32), .handler = undefined };
            _ = try r.int(u32);
            const duration = try r.number(wide);
            const mdia = try Boxes.find(b, "mdia") orelse return error.Damaged;
            const hdlr = try Boxes.find(mdia.body, "hdlr") orelse return error.Damaged;
            if (hdlr.body.len < 12) return error.Damaged;
            h.handler = hdlr.body[8..12].*;
            if (try Boxes.find(b, "tref")) |t| {
                var it: Boxes = .{ .d = t.body };
                while (try it.next()) |x| {
                    var q: Bytes = .{ .d = x.body };
                    if (x.is("auxl")) h.aux_for = try q.int(u32);
                    if (x.is("prem")) h.premultiplied_by = try q.int(u32);
                }
            }
            if (try Boxes.find(b, "edts")) |e| if (try Boxes.find(e.body, "elst")) |l| {
                const v, const flags, var q = try l.full();
                if (try q.int(u32) == 1) {
                    const segment = try q.number(if (v == 1) 8 else 4);
                    const forever: u64 = if (version == 1) std.math.maxInt(u64) else std.math.maxInt(u32);
                    if (flags & 1 == 0) h.loops = 1 else if (duration != forever and segment > 0) h.loops = std.math.cast(u32, @max(1, duration / segment + @intFromBool(duration % segment != 0))) orelse 0;
                }
            };
            const minf = try Boxes.find(mdia.body, "minf") orelse return error.Damaged;
            const stbl = try Boxes.find(minf.body, "stbl") orelse return error.Damaged;
            const stsd = try Boxes.find(stbl.body, "stsd") orelse return error.Damaged;
            if (stsd.body.len < 8) return error.Damaged;
            const av01 = try Boxes.find(stsd.body[8..], "av01") orelse return h;
            if (av01.body.len < 78) return error.Damaged;
            var it: Boxes = .{ .d = av01.body[78..] };
            while (try it.next()) |x| {
                if (x.is("colr")) try h.colour.read(x.body);
                if (x.is("auxi")) h.alpha = try namesAlpha(x.body);
            }
            return h;
        }
    };

    /// A demuxer for one track: it takes the first it sees, so it is shown only this one, and
    /// then given the file its samples are in.
    fn open(c: Context, a: Allocator, d: []const u8, h: Header) Error!Track {
        const only = try a.alloc(u8, 16 + h.body.len);
        std.mem.writeInt(u32, only[0..4], std.math.cast(u32, only.len) orelse return error.TooLarge, .big);
        @memcpy(only[4..8], "moov");
        std.mem.writeInt(u32, only[8..12], @intCast(8 + h.body.len), .big);
        @memcpy(only[12..16], "trak");
        @memcpy(only[16..], h.body);
        var demux = zv.container.mp4.Demuxer.init(only) catch |e| return if (e == error.Unsupported) error.Unsupported else error.Damaged;
        demux.file = d;
        return .{ .demux = demux, .decoder = decoderFor(c, demux.info.width, demux.info.height, 0) };
    }

    pub fn deinit(p: *Player) void {
        p.c.gpa.free(p.canvas);
        p.color.decoder.deinit();
        if (p.alpha) |*t| t.decoder.deinit();
        p.arena.deinit();
    }

    pub fn describeTo(p: *const Player, out: *types.Raw) Error!void {
        try describe(p.c, p.colour, p.colour.cicp orelse p.cicp orelse .{}, out);
    }

    /// The next picture of a track, and how long it lasts.
    fn step(p: *Player, a: Allocator, t: *Track) Error!?struct { Planar, u32 } {
        const from = t.demux.dts;
        const packet = (t.demux.next() catch return error.Damaged) orelse return null;
        const ticks: u64 = @intCast(@max(0, t.demux.dts -| from));
        const ms = (@as(u128, ticks) * 1000 + t.demux.info.timebase_den / 2) / t.demux.info.timebase_den;
        try p.work.charge(packet.data, p.w, p.h);
        t.decoder.decode(packet.data) catch |e| return ours(e);
        var out: ?Planar = null;
        while (try t.decoder.next()) |o| {
            if (o.width != p.w or o.height != p.h) return error.Damaged;
            if (out == null) out = try .init(a, p.w, p.h, o.color);
            try out.?.put(o, 0, 0);
        }
        return .{ out orelse return error.Damaged, std.math.cast(u32, ms) orelse std.math.maxInt(u32) };
    }

    pub fn next(p: *Player) Error!?types.Frame {
        var arena = std.heap.ArenaAllocator.init(p.c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const picture, const ms = try p.step(a, &p.color) orelse return null;
        const alpha: ?Planar = if (p.alpha) |*t| (try p.step(a, t) orelse return error.Damaged)[0] else null;
        if (p.canvas.len == 0) p.canvas = try p.c.gpa.alloc(u8, @as(usize, p.w) * p.h * 4);
        p.cicp = picture.cicp;
        try draw(a, picture, p.colour.cicp orelse picture.cicp, alpha, p.premultiplied, p.canvas);
        p.index += 1;
        return .{ .pixels = p.canvas, .delay_ms = ms };
    }
};
