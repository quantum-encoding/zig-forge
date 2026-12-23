//! What changed between two renderings: pixels gathered into boxes, and elements that moved,
//! grew, changed their words or their colours.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const core = @import("zbrowse_core");
const describe = @import("describe.zig");
const dom = core.dom;
const Rect = core.list.Rect;
const View = describe.View;

const tile = 8;
pub const max_regions = 40;
pub const max_elements = 40;

pub const Pixels = struct {
    width: u32,
    height: u32,
    changed: u64,
    /// In device pixels, largest first.
    regions: []const Rect,
    /// One flag a pixel.
    mask: []const bool,
};

pub fn pixels(a: Allocator, x: zr.Surface, y: zr.Surface, tolerance: u8) !Pixels {
    const w = x.width;
    const h = @max(x.height, y.height);
    const mask = try a.alloc(bool, @as(usize, w) * h);
    const tw = (w + tile - 1) / tile;
    const th = (h + tile - 1) / tile;
    const tiles = try a.alloc(bool, @as(usize, tw) * th);
    @memset(tiles, false);
    var changed: u64 = 0;
    for (0..h) |r| for (0..w) |c| {
        // Below the end of the shorter page everything is new, or gone.
        const same = r < x.height and r < y.height and near(x.get(@intCast(c), @intCast(r)), y.get(@intCast(c), @intCast(r)), tolerance);
        mask[r * w + c] = !same;
        if (same) continue;
        changed += 1;
        tiles[r / tile * tw + c / tile] = true;
    };
    // Tiles that touch, or miss by one, are one region.
    var regions: std.ArrayList(Rect) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    for (0..tiles.len) |start| {
        if (!tiles[start]) continue;
        tiles[start] = false;
        try stack.append(a, @intCast(start));
        var x0: u32 = tw;
        var y0: u32 = th;
        var x1: u32 = 0;
        var y1: u32 = 0;
        while (stack.pop()) |t| {
            const c = t % tw;
            const r = t / tw;
            x0 = @min(x0, c);
            y0 = @min(y0, r);
            x1 = @max(x1, c + 1);
            y1 = @max(y1, r + 1);
            for (r -| 2..@min(th, r + 3)) |j| for (c -| 2..@min(tw, c + 3)) |i| {
                const n = j * tw + i;
                if (!tiles[n]) continue;
                tiles[n] = false;
                try stack.append(a, @intCast(n));
            };
        }
        try regions.append(a, .{ .x = @floatFromInt(x0 * tile), .y = @floatFromInt(y0 * tile), .w = @floatFromInt(@min(w, x1 * tile) - x0 * tile), .h = @floatFromInt(@min(h, y1 * tile) - y0 * tile) });
    }
    std.mem.sort(Rect, regions.items, {}, struct {
        fn more(_: void, p: Rect, q: Rect) bool {
            return p.w * p.h > q.w * q.h;
        }
    }.more);
    return .{ .width = w, .height = h, .changed = changed, .regions = regions.items[0..@min(regions.items.len, max_regions)], .mask = mask };
}

fn near(p: u32, q: u32, tolerance: u8) bool {
    if (p == q) return true;
    inline for (.{ 0, 8, 16 }) |s| {
        const x: i32 = @intCast((p >> s) & 255);
        const y: i32 = @intCast((q >> s) & 255);
        if (@abs(x - y) > tolerance) return false;
    }
    return true;
}

/// The new page, faded, with changed pixels in red and a frame around each region.
pub fn picture(gpa: Allocator, after: zr.Surface, d: *const Pixels) !zr.Surface {
    var s = try zr.Surface.init(gpa, d.width, d.height);
    errdefer s.deinit(gpa);
    for (0..d.height) |y| for (0..d.width) |x| {
        const p = if (y < after.height) after.get(@intCast(x), @intCast(y)) else 0xffffffff;
        const grey: u32 = (zr.color.red(p) * @as(u32, 77) + zr.color.green(p) * @as(u32, 150) + zr.color.blue(p) * @as(u32, 29)) >> 8;
        const pale: u8 = @intCast(170 + grey / 3);
        // Changed pixels keep some of their own shade, so letters stay readable.
        s.set(@intCast(x), @intCast(y), if (d.mask[y * d.width + x]) zr.color.pack(255, 225, @intCast(grey / 3), @intCast(grey / 3)) else zr.color.pack(255, pale, pale, pale));
    };
    const c = zr.Canvas.init(s);
    for (d.regions) |r| c.border(.{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 }, 3, 2, zr.color.rgb(0x1a5fb4));
    return s;
}

pub const Change = struct {
    what: []const u8,
    detail: []const u8 = "",
    selector: []const u8,
    box: Rect = .{},
    /// Page text, for changed words.
    before: []const u8 = "",
    after: []const u8 = "",
};

/// Names every element by the tags and classes above it and its place among those named alike,
/// so that a new neighbour of another kind does not rename the rest.
const Names = struct {
    of: [][]const u8,

    fn init(a: Allocator, v: *const View) !Names {
        const d = &v.p.doc;
        const paths = try a.alloc([]const u8, d.nodes.items.len);
        const of = try a.alloc([]const u8, d.nodes.items.len);
        @memset(paths, "");
        @memset(of, "");
        var count: std.StringHashMapUnmanaged(usize) = .empty;
        var n = d.nextInTree(dom.Document.root, dom.Document.root);
        while (n != dom.none) : (n = d.nextInTree(n, dom.Document.root)) {
            const e = d.get(n);
            if (e.kind != .element) continue;
            // Long chains of ancestors are cut, to keep names of deep pages short.
            const up = paths[e.parent];
            paths[n] = try std.fmt.allocPrint(a, "{s}>{s}.{s}", .{ up[up.len -| 400..], e.data, d.attr(n, "class") orelse "" });
            const c = try count.getOrPut(a, paths[n]);
            if (!c.found_existing) c.value_ptr.* = 0;
            c.value_ptr.* += 1;
            of[n] = try std.fmt.allocPrint(a, "{s}#{d}", .{ paths[n], c.value_ptr.* });
        }
        return .{ .of = of };
    }
};

/// Compare the two pages element by element.
pub fn elements(a: Allocator, x: *const View, y: *const View) ![]const Change {
    const xn = try Names.init(a, x);
    const yn = try Names.init(a, y);
    var old: std.StringHashMapUnmanaged(dom.NodeId) = .empty;
    for (x.p.doc.nodes.items, 0..) |*n, i| if (n.kind == .element and drawn(x, @intCast(i))) try old.put(a, xn.of[i], @intCast(i));
    var out: std.ArrayList(Change) = .empty;
    const Shift = struct { dx: i32, dy: i32 };
    var moves: std.AutoArrayHashMapUnmanaged(Shift, struct { n: usize, first: dom.NodeId }) = .empty;
    var kept: std.AutoHashMapUnmanaged(dom.NodeId, void) = .empty;
    for (y.p.doc.nodes.items, 0..) |*n, i| {
        const id: dom.NodeId = @intCast(i);
        if (n.kind != .element or !drawn(y, id)) continue;
        const sel = try y.selector(id);
        const r = y.rects[i];
        const was = old.get(yn.of[i]) orelse {
            // Only the top of a new part is worth a line.
            const up = n.parent;
            const known = up == dom.none or y.p.doc.get(up).kind != .element or old.contains(yn.of[up]);
            if (known) try out.append(a, .{ .what = "added", .selector = sel, .box = r });
            continue;
        };
        try kept.put(a, was, {});
        const q = x.rects[was];
        const before = try direct(a, &x.p.doc, was);
        const after = try direct(a, &y.p.doc, id);
        if (!std.mem.eql(u8, before, after)) try out.append(a, .{ .what = "text", .selector = sel, .box = r, .before = before, .after = after });
        const s = x.p.styles.of[was].?;
        const t = y.p.styles.of[id].?;
        var detail: std.ArrayList(u8) = .empty;
        if (!s.color.eql(t.color) and after.len > 0) try detail.print(a, "color #{x:0>2}{x:0>2}{x:0>2} to #{x:0>2}{x:0>2}{x:0>2} ", .{ s.color.r, s.color.g, s.color.b, t.color.r, t.color.g, t.color.b });
        if (!s.background_color.eql(t.background_color)) try detail.print(a, "background #{x:0>2}{x:0>2}{x:0>2}{x:0>2} to #{x:0>2}{x:0>2}{x:0>2}{x:0>2} ", .{ s.background_color.r, s.background_color.g, s.background_color.b, s.background_color.a, t.background_color.r, t.background_color.g, t.background_color.b, t.background_color.a });
        if (s.font_size != t.font_size and after.len > 0) try detail.print(a, "font-size {d:.1}px to {d:.1}px ", .{ s.font_size, t.font_size });
        if (s.weight != t.weight and after.len > 0) try detail.print(a, "font-weight {d} to {d} ", .{ s.weight, t.weight });
        if (detail.items.len > 0) try out.append(a, .{ .what = "style", .selector = sel, .box = r, .detail = std.mem.trimEnd(u8, detail.items, " ") });
        const grew = @abs(q.w - r.w) > 0.6 or @abs(q.h - r.h) > 0.6;
        if (grew) {
            // A parent that grew because its child did says nothing new.
            var child = y.p.doc.get(id).first;
            const deeper = while (child != dom.none) : (child = y.p.doc.get(child).next) {
                if (y.p.doc.get(child).kind != .element or !drawn(y, child)) continue;
                const o = old.get(yn.of[child]) orelse break true;
                const m = x.rects[o];
                const k = y.rects[child];
                if (@abs((k.w - m.w) - (r.w - q.w)) < 1 and @abs((k.h - m.h) - (r.h - q.h)) < 1) break true;
            } else false;
            if (!deeper) try out.append(a, .{ .what = "size", .selector = sel, .box = r, .detail = try std.fmt.allocPrint(a, "{d:.0}x{d:.0} to {d:.0}x{d:.0}", .{ q.w, q.h, r.w, r.h }) });
        }
        const dx: i32 = @intFromFloat(@round(std.math.clamp(r.x - q.x, -1e6, 1e6)));
        const dy: i32 = @intFromFloat(@round(std.math.clamp(r.y - q.y, -1e6, 1e6)));
        if (dx != 0 or dy != 0) {
            const e = try moves.getOrPut(a, .{ .dx = dx, .dy = dy });
            if (!e.found_existing) e.value_ptr.* = .{ .n = 0, .first = id };
            e.value_ptr.n += 1;
        }
    }
    for (x.p.doc.nodes.items, 0..) |*n, i| {
        const id: dom.NodeId = @intCast(i);
        if (n.kind != .element or !drawn(x, id) or kept.contains(id)) continue;
        const up = n.parent;
        if (up != dom.none and x.p.doc.get(up).kind == .element and drawn(x, up) and !kept.contains(up)) continue;
        try out.append(a, .{ .what = "removed", .selector = try x.selector(id) });
    }
    var it = moves.iterator();
    while (it.next()) |e| try out.append(a, .{
        .what = "moved",
        .selector = try y.selector(e.value_ptr.first),
        .box = y.rects[e.value_ptr.first],
        .detail = try std.fmt.allocPrint(a, "{d} px across, {d} px down, with {d} other elements", .{ e.key_ptr.dx, e.key_ptr.dy, e.value_ptr.n - 1 }),
    });
    return out.items[0..@min(out.items.len, max_elements)];
}

fn drawn(v: *const View, id: dom.NodeId) bool {
    return v.rects[id].w > 0 and v.rects[id].h > 0 and v.p.styles.of[id] != null;
}

fn direct(a: Allocator, d: *const dom.Document, id: dom.NodeId) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var c = d.get(id).first;
    while (c != dom.none) : (c = d.get(c).next) if (d.get(c).kind == .text) try out.appendSlice(a, d.get(c).data);
    return describe.clean(a, std.mem.trim(u8, out.items, " \t\n\r"), 300);
}

test "regions gather what is close and keep apart what is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try zr.Surface.init(a, 200, 100);
    const y = try zr.Surface.init(a, 200, 120);
    @memset(x.pixels, 0xffffffff);
    @memset(y.pixels, 0xffffffff);
    for (10..20) |i| y.set(@intCast(i), 10, 0xff000000);
    y.set(150, 60, 0xfffafafa);
    y.set(100, 40, 0xff000000);
    const d = try pixels(a, x, y, 8);
    // The line, the dot, and the 20 rows that only the second page has.
    try std.testing.expectEqual(@as(usize, 3), d.regions.len);
    try std.testing.expectEqual(@as(u64, 10 + 1 + 20 * 200), d.changed);
    try std.testing.expectEqual(@as(u64, 0), (try pixels(a, x, x, 0)).changed);
}
