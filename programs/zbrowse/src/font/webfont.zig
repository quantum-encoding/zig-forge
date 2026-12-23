//! Fonts as pages send them: WOFF2, WOFF and plain TrueType, turned into a TrueType file that
//! `zfont` reads. A variable font is fixed at one weight on the way. Only the tables needed to
//! draw text are kept; hinting is dropped. Everything read is checked, and sizes are limited.

const std = @import("std");
const Allocator = std.mem.Allocator;
const brotli = @import("brotli.zig");
const Inflate = @import("zig_inflate").Inflate;
const variable = @import("variable.zig");

pub const Error = error{ OutOfMemory, BadFont, TooLarge, Unsupported };

pub const limits = struct {
    pub const max_file = 8 << 20;
    /// Of all tables together, unpacked.
    pub const max_size = 32 << 20;
    pub const max_tables = 64;
    pub const max_glyph_points = 4096;
};

/// Reads big-endian numbers in order.
pub const Reader = struct {
    d: []const u8,
    i: usize = 0,

    pub fn bytes(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.d.len - r.i) return error.BadFont;
        defer r.i += n;
        return r.d[r.i..][0..n];
    }
    pub fn byte(r: *Reader) Error!u8 {
        return (try r.bytes(1))[0];
    }
    pub fn u16_(r: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try r.bytes(2))[0..2], .big);
    }
    pub fn i16_(r: *Reader) Error!i16 {
        return @bitCast(try r.u16_());
    }
    pub fn u32_(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.bytes(4))[0..4], .big);
    }

    /// Seven bits a byte, no leading zeros, at most 32 bits.
    fn base128(r: *Reader) Error!u32 {
        var v: u32 = 0;
        for (0..5) |i| {
            const b = try r.byte();
            if (i == 0 and b == 0x80) return error.BadFont;
            if (v & 0xfe000000 != 0) return error.BadFont;
            v = v << 7 | (b & 0x7f);
            if (b & 0x80 == 0) return v;
        }
        return error.BadFont;
    }

    /// A 16-bit number in one to three bytes (section 6.1 of WOFF2).
    fn short(r: *Reader) Error!u16 {
        return switch (try r.byte()) {
            253 => try r.u16_(),
            254 => @as(u16, 506) + try r.byte(),
            255 => @as(u16, 253) + try r.byte(),
            else => |b| b,
        };
    }
};

pub const Tag = [4]u8;
pub const Table = struct { tag: Tag, data: []const u8 };

pub const Tables = struct {
    list: [limits.max_tables]Table = undefined,
    n: usize = 0,

    pub fn get(t: *const Tables, tag: *const Tag) ?[]const u8 {
        for (t.list[0..t.n]) |x| if (std.mem.eql(u8, &x.tag, tag)) return x.data;
        return null;
    }

    pub fn put(t: *Tables, tag: *const Tag, data: []const u8) Error!void {
        for (t.list[0..t.n]) |*x| if (std.mem.eql(u8, &x.tag, tag)) {
            x.data = data;
            return;
        };
        if (t.n == t.list.len) return error.Unsupported;
        t.list[t.n] = .{ .tag = tag.*, .data = data };
        t.n += 1;
    }
};

/// The tables that text needs. Others are not carried over.
const wanted = [_]*const Tag{ "head", "hhea", "maxp", "hmtx", "loca", "glyf", "cmap", "kern", "GPOS" };

/// Turn a font file into TrueType for text of `weight` (100 to 900). The result is `gpa`'s.
pub fn convert(gpa: Allocator, file: []const u8, weight: f32) Error![]u8 {
    if (file.len > limits.max_file) return error.TooLarge;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try read(a, file);
    if (t.get("glyf") == null) return if (t.get("CFF ") != null or t.get("CFF2") != null) error.Unsupported else error.BadFont;
    if (t.get("fvar") != null and t.get("gvar") != null) try variable.fix(a, &t, weight);
    return write(gpa, &t);
}

/// The weights a variable font spans; null for one with a single weight.
pub fn weights(gpa: Allocator, file: []const u8) Error!?[2]f32 {
    if (file.len > limits.max_file) return error.TooLarge;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const t = try read(arena_state.allocator(), file);
    return variable.weightRange(t.get("fvar") orelse return null);
}

pub fn read(a: Allocator, file: []const u8) Error!Tables {
    var r: Reader = .{ .d = file };
    return switch (try r.u32_()) {
        0x774F4632 => readWoff2(a, file),
        0x774F4646 => readWoff(a, file),
        0x00010000, 0x74727565, 0x4F54544F => readSfnt(file),
        else => error.Unsupported,
    };
}

fn readSfnt(file: []const u8) Error!Tables {
    var r: Reader = .{ .d = file, .i = 4 };
    var t: Tables = .{};
    const n = try r.u16_();
    _ = try r.bytes(6);
    for (0..n) |_| {
        const tag = (try r.bytes(4))[0..4];
        _ = try r.u32_();
        const at = try r.u32_();
        const len = try r.u32_();
        if (at > file.len or len > file.len - at) return error.BadFont;
        try t.put(tag, file[at..][0..len]);
    }
    return t;
}

fn readWoff(a: Allocator, file: []const u8) Error!Tables {
    var r: Reader = .{ .d = file, .i = 12 };
    const n = try r.u16_();
    r.i = 44;
    var t: Tables = .{};
    var total: usize = 0;
    for (0..n) |_| {
        const tag = (try r.bytes(4))[0..4];
        const at = try r.u32_();
        const packed_len = try r.u32_();
        const len = try r.u32_();
        _ = try r.u32_();
        if (at > file.len or packed_len > file.len - at or packed_len > len) return error.BadFont;
        total += len;
        if (total > limits.max_size) return error.TooLarge;
        const in = file[at..][0..packed_len];
        if (packed_len == len) {
            try t.put(tag, in);
            continue;
        }
        const out = try a.alloc(u8, len);
        var source: std.Io.Reader = .fixed(in);
        var window: [Inflate.buffer_len]u8 = undefined;
        var z: Inflate = .init(&source, .zlib, .leave, &window);
        z.reader.readSliceAll(out) catch return error.BadFont;
        // The checksum is compared at the end, which must be here.
        if (z.reader.takeByte()) |_| return error.BadFont else |e| if (e != error.EndOfStream) return error.BadFont;
        try t.put(tag, out);
    }
    return t;
}

// ---- WOFF2 -----------------------------------------------------------------------------------------

const known_tags = [63]*const Tag{
    "cmap", "head", "hhea", "hmtx", "maxp", "name", "OS/2", "post", "cvt ", "fpgm", "glyf", "loca", "prep", "CFF ", "VORG", "EBDT",
    "EBLC", "gasp", "hdmx", "kern", "LTSH", "PCLT", "VDMX", "vhea", "vmtx", "BASE", "GDEF", "GPOS", "GSUB", "EBSC", "JSTF", "MATH",
    "CBDT", "CBLC", "COLR", "CPAL", "SVG ", "sbix", "acnt", "avar", "bdat", "bloc", "bsln", "cvar", "fdsc", "feat", "fmtx", "fvar",
    "gvar", "hsty", "just", "lcar", "mort", "morx", "opbd", "prop", "trak", "Zapf", "Silf", "Glat", "Gloc", "Feat", "Sill",
};

fn readWoff2(a: Allocator, file: []const u8) Error!Tables {
    var r: Reader = .{ .d = file, .i = 4 };
    if (try r.u32_() == 0x74746366) return error.Unsupported; // a collection
    _ = try r.u32_();
    const n = try r.u16_();
    _ = try r.bytes(6);
    const packed_len = try r.u32_();
    r.i = 48;
    if (n > limits.max_tables) return error.Unsupported;
    const Entry = struct { tag: Tag, changed: bool, len: usize };
    var list: [limits.max_tables]Entry = undefined;
    var total: usize = 0;
    for (list[0..n]) |*e| {
        const flags = try r.byte();
        e.tag = if (flags & 63 == 63) (try r.bytes(4))[0..4].* else known_tags[flags & 63].*;
        const version = flags >> 6;
        const outline = std.mem.eql(u8, &e.tag, "glyf") or std.mem.eql(u8, &e.tag, "loca");
        // For these two the numbering runs the other way: 3 means as it was.
        e.changed = if (outline) version != 3 else version != 0;
        e.len = try r.base128();
        if (e.changed) e.len = try r.base128();
        total += e.len;
        if (total > limits.max_size) return error.TooLarge;
    }
    const data = brotli.decode(a, try r.bytes(packed_len), total) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadFont,
    };
    if (data.len != total) return error.BadFont;
    var t: Tables = .{};
    var changed_hmtx: ?[]const u8 = null;
    var changed_glyf: ?[]const u8 = null;
    var at: usize = 0;
    for (list[0..n]) |e| {
        const d = data[at..][0..e.len];
        at += e.len;
        if (!e.changed) {
            try t.put(&e.tag, d);
        } else if (std.mem.eql(u8, &e.tag, "glyf")) changed_glyf = d else if (std.mem.eql(u8, &e.tag, "hmtx")) changed_hmtx = d else if (!std.mem.eql(u8, &e.tag, "loca")) return error.BadFont;
    }
    var left_edges: []const i16 = &.{};
    if (changed_glyf) |d| left_edges = try rebuildGlyphs(a, d, &t);
    if (changed_hmtx) |d| try rebuildMetrics(a, d, &t, left_edges);
    return t;
}

pub const Out = struct {
    a: Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn int(o: *Out, comptime T: type, v: T) Error!void {
        var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try o.list.appendSlice(o.a, &b);
    }
    pub fn bytes(o: *Out, d: []const u8) Error!void {
        try o.list.appendSlice(o.a, d);
    }
};

pub const Point = struct { x: i32, y: i32, on: bool };

/// Write one simple glyph. Coordinates outside 16 bits make the font bad.
pub fn writeSimple(o: *Out, ends: []const u16, points: []const Point, box: ?[4]i16) Error!void {
    var b: [4]i32 = .{ 0, 0, 0, 0 };
    for (points, 0..) |p, i| {
        if (i == 0) b = .{ p.x, p.y, p.x, p.y };
        b = .{ @min(b[0], p.x), @min(b[1], p.y), @max(b[2], p.x), @max(b[3], p.y) };
    }
    try o.int(i16, @intCast(ends.len));
    for (0..4) |i| try o.int(i16, if (box) |x| x[i] else std.math.cast(i16, b[i]) orelse return error.BadFont);
    for (ends) |e| try o.int(u16, e);
    try o.int(u16, 0); // no instructions
    var last: Point = .{ .x = 0, .y = 0, .on = true };
    for (points) |p| {
        var f: u8 = @intFromBool(p.on);
        f |= axisFlags(p.x - last.x, 0x02, 0x10);
        f |= axisFlags(p.y - last.y, 0x04, 0x20);
        try o.list.append(o.a, f);
        last = p;
    }
    inline for (.{ "x", "y" }) |axis| {
        var from: i32 = 0;
        for (points) |p| {
            const d = @field(p, axis) - from;
            from = @field(p, axis);
            if (d == 0) continue;
            if (@abs(d) < 256) try o.list.append(o.a, @intCast(@abs(d))) else try o.int(i16, std.math.cast(i16, d) orelse return error.BadFont);
        }
    }
    if (o.list.items.len % 2 == 1) try o.list.append(o.a, 0);
}

/// One byte with its sign in the other bit, or the same as before, or two bytes.
fn axisFlags(d: i32, short: u8, same: u8) u8 {
    if (d == 0) return same;
    if (@abs(d) >= 256) return 0;
    return if (d > 0) short | same else short;
}

const component = struct {
    const words: u16 = 0x0001;
    const scale: u16 = 0x0008;
    const more: u16 = 0x0020;
    const two_scales: u16 = 0x0040;
    const matrix: u16 = 0x0080;
    const instructions: u16 = 0x0100;

    /// Bytes after the flags and glyph number.
    fn length(flags: u16) usize {
        return (if (flags & words != 0) @as(usize, 4) else 2) + (if (flags & scale != 0) @as(usize, 2) else if (flags & two_scales != 0) @as(usize, 4) else if (flags & matrix != 0) @as(usize, 8) else 0);
    }
};

/// Undo WOFF2's rearrangement of `glyf` and `loca` (section 5.1). Gives each glyph's left edge.
fn rebuildGlyphs(a: Allocator, d: []const u8, t: *Tables) Error![]const i16 {
    var r: Reader = .{ .d = d };
    _ = try r.u16_();
    const options = try r.u16_();
    const count = try r.u16_();
    _ = try r.u16_();
    var s: [7]Reader = undefined;
    var sizes: [7]u32 = undefined;
    for (&sizes) |*x| x.* = try r.u32_();
    for (&s, sizes) |*x, n| x.* = .{ .d = try r.bytes(n) };
    const contours, const counts, const flags, const coords, const composites, const boxes, const instructions = .{ &s[0], &s[1], &s[2], &s[3], &s[4], &s[5], &s[6] };
    if (options & 1 != 0) _ = try r.bytes((@as(usize, count) + 7) / 8);
    const has_box = try boxes.bytes(((@as(usize, count) + 31) / 32) * 4);
    const left_edges = try a.alloc(i16, count);
    var glyf: Out = .{ .a = a };
    var loca: Out = .{ .a = a };
    var ends: std.ArrayList(u16) = .empty;
    var points: std.ArrayList(Point) = .empty;
    for (0..count) |g| {
        try loca.int(u32, @intCast(glyf.list.items.len));
        if (glyf.list.items.len > limits.max_size) return error.TooLarge;
        left_edges[g] = 0;
        const boxed = has_box[g / 8] & (@as(u8, 0x80) >> @intCast(g % 8)) != 0;
        const kind = try contours.i16_();
        if (kind == 0) {
            if (boxed) return error.BadFont;
            continue;
        }
        const box: ?[4]i16 = if (boxed) .{ try boxes.i16_(), try boxes.i16_(), try boxes.i16_(), try boxes.i16_() } else null;
        if (kind < 0) {
            if (kind != -1) return error.BadFont;
            const b = box orelse return error.BadFont;
            left_edges[g] = b[0];
            try glyf.int(i16, -1);
            for (b) |v| try glyf.int(i16, v);
            var had = false;
            while (true) {
                const f = try composites.u16_();
                try glyf.int(u16, f & ~component.instructions);
                try glyf.int(u16, try composites.u16_());
                try glyf.bytes(try composites.bytes(component.length(f)));
                had = had or f & component.instructions != 0;
                if (f & component.more == 0) break;
            }
            if (had) _ = try instructions.bytes(try coords.short());
            if (glyf.list.items.len % 2 == 1) try glyf.list.append(a, 0);
            continue;
        }
        ends.clearRetainingCapacity();
        points.clearRetainingCapacity();
        var n: usize = 0;
        for (0..@intCast(kind)) |_| {
            n += try counts.short();
            if (n == 0 or n > limits.max_glyph_points) return error.BadFont;
            try ends.append(a, @intCast(n - 1));
        }
        var at: Point = .{ .x = 0, .y = 0, .on = true };
        for (0..n) |_| {
            const f = try flags.byte();
            const m = try step(coords, f & 0x7f);
            at = .{ .x = at.x + m[0], .y = at.y + m[1], .on = f & 0x80 == 0 };
            try points.append(a, at);
        }
        _ = try instructions.bytes(try coords.short());
        var left = points.items[0].x;
        for (points.items) |p| left = @min(left, p.x);
        left_edges[g] = if (box) |b| b[0] else std.math.cast(i16, left) orelse return error.BadFont;
        try writeSimple(&glyf, ends.items, points.items, box);
    }
    try loca.int(u32, @intCast(glyf.list.items.len));
    if (glyf.list.items.len == 0) try glyf.int(u32, 0);
    try t.put("glyf", glyf.list.items);
    try t.put("loca", loca.list.items);
    const head = try a.dupe(u8, t.get("head") orelse return error.BadFont);
    if (head.len < 54) return error.BadFont;
    std.mem.writeInt(i16, head[50..52], 1, .big);
    try t.put("head", head);
    return left_edges;
}

/// One move, whose size decides how many bytes it takes (section 5.2).
fn step(r: *Reader, kind: u8) Error![2]i32 {
    const sign = struct {
        fn f(bit: u8, v: i32) i32 {
            return if (bit & 1 != 0) v else -v;
        }
    }.f;
    if (kind < 10) return .{ 0, sign(kind, (@as(i32, kind & 14) << 7) + try r.byte()) };
    if (kind < 20) return .{ sign(kind, (@as(i32, (kind - 10) & 14) << 7) + try r.byte()), 0 };
    if (kind < 84) {
        const b = kind - 20;
        const v = try r.byte();
        return .{ sign(kind, 1 + @as(i32, b & 0x30) + (v >> 4)), sign(kind >> 1, 1 + (@as(i32, b & 0x0c) << 2) + (v & 15)) };
    }
    if (kind < 120) {
        const b = kind - 84;
        const v = try r.bytes(2);
        return .{ sign(kind, 1 + (@as(i32, b / 12) << 8) + v[0]), sign(kind >> 1, 1 + (@as(i32, (b % 12) >> 2) << 8) + v[1]) };
    }
    if (kind < 124) {
        const v = try r.bytes(3);
        return .{ sign(kind, (@as(i32, v[0]) << 4) + (v[1] >> 4)), sign(kind >> 1, (@as(i32, v[1] & 15) << 8) + v[2]) };
    }
    const v = try r.bytes(4);
    return .{ sign(kind, (@as(i32, v[0]) << 8) + v[1]), sign(kind >> 1, (@as(i32, v[2]) << 8) + v[3]) };
}

/// Left side bearings that equal the glyphs' left edges are left out of a changed `hmtx`.
fn rebuildMetrics(a: Allocator, d: []const u8, t: *Tables, left_edges: []const i16) Error!void {
    const hhea = t.get("hhea") orelse return error.BadFont;
    if (hhea.len < 36) return error.BadFont;
    const long = std.mem.readInt(u16, hhea[34..36], .big);
    if (long == 0 or long > left_edges.len) return error.BadFont;
    var r: Reader = .{ .d = d };
    const flags = try r.byte();
    if (flags & 0xfc != 0 or flags & 3 == 0) return error.BadFont;
    const advances = try r.bytes(@as(usize, long) * 2);
    var o: Out = .{ .a = a };
    for (left_edges, 0..) |edge, g| {
        if (g < long) try o.bytes(advances[g * 2 ..][0..2]);
        const given = flags & (if (g < long) @as(u8, 1) else 2) == 0;
        try o.int(i16, if (given) try r.i16_() else edge);
    }
    try t.put("hmtx", o.list.items);
}

/// Put the tables together as a TrueType file.
fn write(gpa: Allocator, t: *const Tables) Error![]u8 {
    var o: Out = .{ .a = gpa };
    errdefer o.list.deinit(gpa);
    var n: u16 = 0;
    for (wanted) |w| n += @intFromBool(t.get(w) != null);
    try o.int(u32, 0x00010000);
    try o.int(u16, n);
    try o.bytes(&@as([6]u8, @splat(0)));
    var at: usize = 12 + @as(usize, n) * 16;
    for (wanted) |w| {
        const d = t.get(w) orelse continue;
        if (at + d.len > limits.max_size) return error.TooLarge;
        try o.bytes(w);
        try o.int(u32, 0);
        try o.int(u32, @intCast(at));
        try o.int(u32, @intCast(d.len));
        at += std.mem.alignForward(usize, d.len, 4);
    }
    for (wanted) |w| {
        const d = t.get(w) orelse continue;
        try o.bytes(d);
        while (o.list.items.len % 4 != 0) try o.list.append(gpa, 0);
    }
    return o.list.toOwnedSlice(gpa);
}

/// Every table of a web font as a plain TrueType file, variations included.
pub fn unpacked(a: Allocator, file: []const u8) Error![]u8 {
    const t = try read(a, file);
    var o: Out = .{ .a = a };
    try o.int(u32, 0x00010000);
    try o.int(u16, @intCast(t.n));
    try o.bytes(&@as([6]u8, @splat(0)));
    var at = 12 + t.n * 16;
    for (t.list[0..t.n]) |x| {
        try o.bytes(&x.tag);
        try o.int(u32, 0);
        try o.int(u32, @intCast(at));
        try o.int(u32, @intCast(x.data.len));
        at += x.data.len;
    }
    for (t.list[0..t.n]) |x| try o.bytes(x.data);
    return o.list.items;
}
