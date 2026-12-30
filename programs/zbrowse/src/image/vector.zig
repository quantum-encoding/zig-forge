//! An SVG file used as a picture. It is parsed and styled on its own, apart from the page that
//! shows it, and can load nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const css = @import("../css/style.zig");
const sheet = @import("../css/sheet.zig");
const svg = @import("../svg.zig");
const text = @import("../text.zig");
const path = @import("../paint/path.zig");
const image = @import("image.zig");
const charset = @import("../charset.zig");

pub const limits = struct {
    pub const max_bytes = 8 << 20;
    pub const max_nodes = 200_000;
};

/// Whether the bytes look like SVG: an `svg` element, or XML that leads to one.
pub fn looksLike(d: []const u8) bool {
    var s = d[0..@min(d.len, 4096)];
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = s[3..];
    s = std.mem.trimStart(u8, s, " \t\r\n");
    if (std.mem.startsWith(u8, s, "<svg")) return true;
    if (!std.mem.startsWith(u8, s, "<?xml") and !std.mem.startsWith(u8, s, "<!--") and !std.ascii.startsWithIgnoreCase(s, "<!doctype svg")) return false;
    return std.mem.indexOf(u8, s, "<svg") != null;
}

/// The encoding an XML declaration names.
fn declared(bytes: []const u8) []const u8 {
    const head = bytes[0..@min(bytes.len, 200)];
    if (std.mem.startsWith(u8, head, "<?xml")) if (std.mem.indexOf(u8, head, "encoding=")) |i| {
        const rest = head[i + "encoding=".len ..];
        if (rest.len > 2) if (std.mem.indexOfScalarPos(u8, rest, 1, rest[0])) |e| return charset.fromLabel(rest[1..e]) orelse "UTF-8";
    };
    return "UTF-8";
}

/// Line ends made plain, the document type taken out, and the entities it defines, which some
/// drawing programs use for namespaces and colours, put in place. Entities within entities
/// are left as they are.
fn prepare(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const Entity = struct { name: []const u8, value: []const u8 };
    var entities: [64]Entity = undefined;
    var count: usize = 0;
    var from: usize = 0;
    var to: usize = 0;
    if (std.ascii.findIgnoreCase(s[0..@min(s.len, 8192)], "<!doctype")) |b| {
        const bracket = std.mem.indexOfScalarPos(u8, s, b, '[');
        const plain = std.mem.indexOfScalarPos(u8, s, b, '>') orelse s.len;
        from = b;
        to = @min(s.len, plain + 1);
        if (bracket) |o| if (o < plain) {
            const close = std.mem.indexOfScalarPos(u8, s, o, ']') orelse s.len;
            to = @min(s.len, (std.mem.indexOfScalarPos(u8, s, close, '>') orelse s.len) + 1);
            var i = o;
            while (std.mem.indexOfPos(u8, s[0..close], i, "<!ENTITY")) |e| {
                i = e + "<!ENTITY".len;
                var it = std.mem.tokenizeAny(u8, s[i..close], " \t\r\n");
                const name = it.next() orelse break;
                const q = std.mem.indexOfAnyPos(u8, s[0..close], i, "\"'") orelse break;
                const e2 = std.mem.indexOfScalarPos(u8, s[0..close], q + 1, s[q]) orelse break;
                if (count == entities.len) break;
                entities[count] = .{ .name = name, .value = s[q + 1 .. e2] };
                count += 1;
                i = e2 + 1;
            }
        };
    }
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    var i: usize = 0;
    outer: while (i < s.len) {
        if (i == from and to > from) {
            i = to;
            from = to;
            continue;
        }
        if (s[i] == '&' and out.items.len < limits.max_bytes) for (entities[0..count]) |e| {
            const end = i + 1 + e.name.len;
            if (end < s.len and s[end] == ';' and std.mem.eql(u8, s[i + 1 .. end], e.name)) {
                try out.appendSlice(a, e.value);
                i = end + 1;
                continue :outer;
            }
        };
        if (s[i] == '\r') {
            try out.append(a, '\n');
            i += if (i + 1 < s.len and s[i + 1] == '\n') 2 else 1;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

pub const Vector = struct {
    arena: std.heap.ArenaAllocator,
    doc: dom.Document,
    styles: css.Styles,
    root: dom.NodeId,
    /// In CSS pixels.
    size: [2]f32,

    pub fn create(gpa: Allocator, bytes: []const u8) image.Error!*Vector {
        if (bytes.len > limits.max_bytes) return error.TooLarge;
        const v = try gpa.create(Vector);
        errdefer gpa.destroy(v);
        v.arena = .init(gpa);
        errdefer v.arena.deinit();
        const a = v.arena.allocator();
        const decoded = charset.decodeText(gpa, bytes, null, declared(bytes)) catch return error.OutOfMemory;
        defer gpa.free(decoded.text);
        const input = try prepare(a, decoded.text);
        v.doc = try parser.parse(a, gpa, input, .{ .max_nodes = limits.max_nodes });
        v.root = for (v.doc.nodes.items, 0..) |*n, i| {
            if (n.kind == .element and n.ns == .svg and std.mem.eql(u8, n.data, "svg")) break @intCast(i);
        } else return error.BadImage;
        v.size = svg.naturalSize(&v.doc, v.root);
        var rules = sheet.Rules.init(a, gpa, .{ .width = v.size[0], .height = v.size[1] });
        defer rules.deinit();
        for (v.doc.nodes.items, 0..) |*n, i| {
            if (n.kind == .element and n.ns == .svg and std.mem.eql(u8, n.data, "style")) try rules.add(try v.doc.textContent(@intCast(i), a), sheet.unlayered, false);
        }
        v.styles = try css.compute(a, gpa, &v.doc, &rules, &.{}, false, null, &css.no_sizes);
        if (v.styles.get(v.root) == null) return error.BadImage;
        return v;
    }

    pub fn destroy(v: *Vector, gpa: Allocator) void {
        v.arena.deinit();
        gpa.destroy(v);
    }

    /// The same, for a drawing inside another one: what that has embedded is kept only while
    /// it is drawn.
    pub fn drawPlain(v: *const Vector, gpa: Allocator, fonts: *const text.Fonts, w: u32, h: u32) !zr.Surface {
        var raster: path.Raster = .{};
        defer raster.deinit(gpa);
        var embedded: svg.Embedded = .{};
        defer embedded.deinit(gpa);
        return v.draw(gpa, fonts, &raster, &embedded, w, h);
    }

    /// The drawing at `w` by `h` pixels.
    pub fn draw(v: *const Vector, gpa: Allocator, fonts: *const text.Fonts, raster: *path.Raster, embedded: *svg.Embedded, w: u32, h: u32) !zr.Surface {
        const s = try zr.Surface.init(gpa, w, h);
        const back = v.styles.get(v.root).?.background_color;
        @memset(s.pixels, zr.color.premultiply(back.r, back.g, back.b, back.a));
        const kx = @as(f32, @floatFromInt(w)) / v.size[0];
        const ky = @as(f32, @floatFromInt(h)) / v.size[1];
        svg.draw(gpa, .{ .doc = &v.doc, .styles = &v.styles }, fonts, raster, embedded, v.root, v.styles.get(v.root).?, s, s.bounds(), .{ kx, 0, 0, ky, 0, 0 }, v.size);
        return s;
    }
};
