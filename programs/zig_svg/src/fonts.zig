//! The fonts a caller provides, and choosing among them as CSS does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zf = @import("zfont");
const zs = @import("zig_shape");
const values = @import("values.zig");

pub const Slant = enum { normal, italic, oblique };

/// What a document asks for.
pub const Request = struct {
    /// `font-family` as written.
    families: []const u8 = "",
    slant: Slant = .normal,
    weight: f64 = 400,
    /// 1 to 9, 5 being normal.
    stretch: u8 = 5,
};

/// One font file, with its measures in font units.
pub const Face = struct {
    names: []const []const u8,
    slant: Slant,
    weight: u16,
    stretch: u8,
    outlines: zf.Font,
    shape: zs.Face,
    ascent: f64,
    descent: f64,
    x_height: f64,
    underline: f64,
    thickness: f64,
    strike: f64,
    subscript: f64,
    superscript: f64,

    pub fn glyph(f: *const Face, cp: u32) ?u32 {
        const g = f.shape.cmap.glyph(cp) orelse return null;
        return if (g == 0) null else g;
    }
};

pub const Index = u16;

pub const Fonts = struct {
    faces: std.ArrayList(*Face) = .empty,
    /// The families that CSS's general names stand for.
    serif: []const u8 = "",
    @"sans-serif": []const u8 = "",
    cursive: []const u8 = "",
    fantasy: []const u8 = "",
    monospace: []const u8 = "",

    pub const AddError = error{ OutOfMemory, TooMany } || zf.truetype.Error;

    /// Add a TrueType file, which must outlive this. Fonts with CFF outlines, collections and
    /// fonts of pictures only are refused.
    pub fn add(f: *Fonts, gpa: Allocator, bytes: []const u8) AddError!void {
        if (f.faces.items.len == std.math.maxInt(Index)) return error.TooMany;
        const outlines: zf.Font = try .init(bytes);
        const shape = zs.Face.init(bytes, 0) catch return error.NotTrueType;
        const face = try gpa.create(Face);
        errdefer gpa.destroy(face);
        const os2 = shape.table(zs.tag("OS/2"));
        const post = shape.table(zs.tag("post"));
        const em: f64 = @floatFromInt(shape.upem);
        const selection = os2.u16At(62);
        const ascent: f64 = @floatFromInt(shape.ascender orelse outlines.ascender);
        const descent: f64 = @floatFromInt(shape.descender);
        const x_height: f64 = @floatFromInt(if (os2.u16At(0) >= 2) os2.i16At(86) else 0);
        const tall = if (x_height > 0) x_height else (ascent - descent) * 0.45;
        const thickness: f64 = @floatFromInt(post.i16At(10));
        const has_os2 = os2.b.len >= 32;
        face.* = .{
            .names = try familyNames(gpa, shape.table(zs.tag("name"))),
            .slant = if (selection & 1 != 0) .italic else if (selection & 0x200 != 0) .oblique else .normal,
            .weight = if (os2.b.len >= 8 and os2.u16At(4) > 0) os2.u16At(4) else 400,
            .stretch = if (os2.u16At(6) >= 1 and os2.u16At(6) <= 9) @intCast(os2.u16At(6)) else 5,
            .outlines = outlines,
            .shape = shape,
            .ascent = ascent,
            .descent = descent,
            .x_height = tall,
            .underline = if (post.b.len >= 12) @floatFromInt(post.i16At(8)) else -em / 9,
            .thickness = if (thickness > 0) thickness else em / 12,
            .strike = if (has_os2) @floatFromInt(os2.i16At(28)) else tall / 2,
            .subscript = if (has_os2) @floatFromInt(os2.i16At(16)) else em / 5,
            .superscript = if (has_os2) @floatFromInt(os2.i16At(24)) else em / 3,
        };
        errdefer freeNames(gpa, face.names);
        try f.faces.append(gpa, face);
    }

    pub fn deinit(f: *Fonts, gpa: Allocator) void {
        for (f.faces.items) |p| {
            freeNames(gpa, p.names);
            gpa.destroy(p);
        }
        f.faces.deinit(gpa);
        f.* = undefined;
    }

    /// The best face of the first family there is; else of the serif family; else any.
    pub fn choose(f: *const Fonts, want: Request) ?Index {
        if (f.faces.items.len == 0) return null;
        var list: Families = .{ .s = want.families };
        while (list.next()) |family| if (f.best(f.general(family) orelse family, want)) |i| return i;
        return f.best(f.serif, want) orelse f.best(null, want);
    }

    /// The first face with a glyph for `cp` that shares a trait with the face chosen first.
    pub fn instead(f: *const Fonts, cp: u32, used: []const Index) ?Index {
        const first = f.faces.items[used[0]];
        for (f.faces.items, 0..) |p, i| {
            const at: Index = @intCast(i);
            if (std.mem.indexOfScalar(Index, used, at) != null) continue;
            if (p.slant != first.slant and p.weight != first.weight and p.stretch != first.stretch) continue;
            if (p.glyph(cp) != null) return at;
        }
        return null;
    }

    fn general(f: *const Fonts, name: []const u8) ?[]const u8 {
        inline for (.{ "serif", "sans-serif", "cursive", "fantasy", "monospace" }) |g| {
            if (std.mem.eql(u8, name, g)) return @field(f, g);
        }
        return null;
    }

    /// CSS Fonts 4, 5.2: first the width, then the slant, then the weight.
    fn best(f: *const Fonts, family: ?[]const u8, want: Request) ?Index {
        var found: ?Index = null;
        var least: [3]f64 = undefined;
        for (f.faces.items, 0..) |p, i| {
            if (family) |name| {
                for (p.names) |n| {
                    if (std.ascii.eqlIgnoreCase(n, name)) break;
                } else continue;
            }
            const rank = [3]f64{ widthRank(want.stretch, p.stretch), slantRank(want.slant, p.slant), weightRank(want.weight, @floatFromInt(p.weight)) };
            const better = found == null or for (rank, least) |a, b| {
                if (a != b) break a < b;
            } else false;
            if (better) {
                found = @intCast(i);
                least = rank;
            }
        }
        return found;
    }
};

/// Nearest first, those on the preferred side before all others.
fn sided(want: f64, have: f64, below: bool) f64 {
    const d = have - want;
    if (d == 0) return 0;
    return if ((d < 0) == below) @abs(d) else 10_000 + @abs(d);
}

fn widthRank(want: u8, have: u8) f64 {
    return sided(@floatFromInt(want), @floatFromInt(have), want <= 5);
}

fn slantRank(want: Slant, have: Slant) f64 {
    const order: [3]Slant = switch (want) {
        .normal => .{ .normal, .oblique, .italic },
        .italic => .{ .italic, .oblique, .normal },
        .oblique => .{ .oblique, .italic, .normal },
    };
    return @floatFromInt(std.mem.indexOfScalar(Slant, &order, have).?);
}

fn weightRank(want: f64, have: f64) f64 {
    // Between 400 and 500, first up to 500, then down.
    if (want >= 400 and want <= 500 and have > want and have <= 500) return have - want;
    if (want >= 400 and want <= 500 and have < want) return 1000 + want - have;
    return sided(want, have, want <= 500);
}

/// The names in `font-family`, quoted or not.
pub const Families = struct {
    s: []const u8,

    pub fn next(l: *Families) ?[]const u8 {
        while (l.s.len > 0) {
            l.s = values.trim(l.s);
            if (l.s.len == 0) return null;
            const q = l.s[0];
            if (q == '\'' or q == '"') {
                const end = std.mem.indexOfScalarPos(u8, l.s, 1, q) orelse l.s.len;
                const name = l.s[1..end];
                const rest = l.s[@min(end + 1, l.s.len)..];
                l.s = rest[if (std.mem.indexOfScalar(u8, rest, ',')) |c| c + 1 else rest.len..];
                if (name.len > 0) return name;
                continue;
            }
            const end = std.mem.indexOfScalar(u8, l.s, ',') orelse l.s.len;
            const name = values.trim(l.s[0..end]);
            l.s = l.s[@min(end + 1, l.s.len)..];
            if (name.len > 0) return name;
        }
        return null;
    }
};

const max_names = 32;

fn freeNames(gpa: Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

/// The family in every language given: name 16, which counts all weights as one family, or 1.
fn familyNames(gpa: Allocator, t: zs.Data) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |n| gpa.free(n);
        out.deinit(gpa);
    }
    const strings = t.at16(4);
    for ([_]u16{ 16, 1 }) |id| {
        for (0..t.clamp(6, t.u16At(2), 12)) |i| {
            const rec = 6 + i * 12;
            if (t.u16At(rec + 6) != id or out.items.len == max_names) continue;
            const text = strings.sub(t.u16At(rec + 10), t.u16At(rec + 8)).b;
            const platform = t.u16At(rec);
            var name: std.ArrayList(u8) = .empty;
            defer name.deinit(gpa);
            if (platform == 0 or platform == 3) {
                var k: usize = 0;
                while (k + 1 < text.len) : (k += 2) {
                    var c: u21 = std.mem.readInt(u16, text[k..][0..2], .big);
                    if (c >= 0xD800 and c < 0xDC00 and k + 3 < text.len) {
                        const low = std.mem.readInt(u16, text[k + 2 ..][0..2], .big);
                        if (low >= 0xDC00 and low < 0xE000) {
                            c = 0x10000 + ((c - 0xD800) << 10) + (low - 0xDC00);
                            k += 2;
                        }
                    }
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch continue;
                    try name.appendSlice(gpa, buf[0..n]);
                }
            } else if (platform == 1) {
                for (text) |c| if (c < 0x80) try name.append(gpa, c);
            }
            if (name.items.len == 0) continue;
            const owned = try name.toOwnedSlice(gpa);
            errdefer gpa.free(owned);
            try out.append(gpa, owned);
        }
        if (out.items.len > 0) break;
    }
    return out.toOwnedSlice(gpa);
}

test "font families as written" {
    var l: Families = .{ .s = " 'Noto Sans' ,Times New Roman,, \"a,b\", serif " };
    for ([_][]const u8{ "Noto Sans", "Times New Roman", "a,b", "serif" }) |want| try std.testing.expectEqualStrings(want, l.next().?);
    try std.testing.expectEqual(null, l.next());
}

test "weights in the order of CSS Fonts 4, 5.2" {
    const order = struct {
        fn check(want: f64, list: []const f64) !void {
            for (list[0 .. list.len - 1], list[1..]) |a, b| try std.testing.expect(weightRank(want, a) < weightRank(want, b));
        }
    }.check;
    try order(400, &.{ 400, 450, 500, 300, 100, 600, 900 });
    try order(450, &.{ 450, 500, 400, 300, 600 });
    try order(500, &.{ 500, 400, 300, 600, 700 });
    try order(300, &.{ 300, 200, 100, 400, 900 });
    try order(700, &.{ 700, 800, 900, 600, 100 });
}
