//! The laid-out page as scripts and the host see it. Everything goes through `fresh`, which lays
//! out only when something changed since the last time: a task may change the page a thousand
//! times for one layout.
//!
//! Boxes point into the text of the document, which a script may free. So the tree of a page that
//! has changed is never looked at, only replaced.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const render = @import("../paint/render.zig");
const box = @import("../layout/box.zig");
const list = @import("../paint/list.zig");
const effects = @import("../css/effects.zig");
const style = @import("../css/style.zig");
const url_mod = @import("../url.zig");
const data_url = @import("../data_url.zig");
const decode = @import("../image/decode.zig");
const page_mod = @import("../page.zig");
const bind = @import("bind.zig");
const events = @import("events.zig");
const World = @import("world.zig").World;
const Page = page_mod.Page;
const NodeId = dom.NodeId;

pub const limits = struct {
    /// Sheets of a page whose scripts add them one by one, as component libraries do.
    pub const sheets = 512;
    /// Different addresses of sheets and pictures a page may name in its life. Each costs memory
    /// until the page is closed.
    pub const addresses = 4_000;
};

pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

pub const View = struct {
    page: *Page,
    world: *World,
    gpa: Allocator,
    options: page_mod.Options,
    /// `World.version` and `arrivals` as of the last layout.
    seen: ?[2]u64 = null,
    /// Goes up when a sheet, a picture or a font arrives, or the window changes.
    arrivals: u64 = 0,
    /// How many layouts there were.
    layouts: u64 = 0,
    /// By node, as of the last layout.
    rects: std.ArrayList(Rect) = .empty,
    boxes: std.ArrayList(box.BoxId) = .empty,
    /// The same boxes before transforms.
    flat: std.ArrayList(Rect) = .empty,
    /// The sheet of each `style` element.
    inline_sheets: std.AutoHashMapUnmanaged(NodeId, Inline) = .empty,
    /// What an address in the page led to, so that each is resolved and asked for once.
    links: std.StringHashMapUnmanaged(?usize) = .empty,
    pictures: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    free_slots: std.ArrayList(usize) = .empty,
    /// What was asked for and has come, or failed.
    came: std.StringHashMapUnmanaged(bool) = .empty,
    /// Pictures outside the page that are being loaded.
    loose: std.ArrayList(dom.Ref) = .empty,
    /// `World.version` as of the last scan.
    scanned: ?u64 = null,
    /// Sheets of the page still on their way, as of the last scan.
    awaited: usize = 0,

    const Inline = struct { gen: u32, slot: usize, text: []u8, used: bool };

    pub fn init(world: *World, page: *Page, options: page_mod.Options) View {
        return .{ .page = page, .world = world, .gpa = page.gpa, .options = options };
    }

    pub fn deinit(v: *View) void {
        v.rects.deinit(v.gpa);
        v.boxes.deinit(v.gpa);
        v.flat.deinit(v.gpa);
        var it = v.inline_sheets.valueIterator();
        while (it.next()) |x| {
            v.page.sheets.items[x.slot].text = "";
            v.gpa.free(x.text);
        }
        v.inline_sheets.deinit(v.gpa);
        v.free_slots.deinit(v.gpa);
        var a = v.links.keyIterator();
        while (a.next()) |k| v.gpa.free(k.*);
        v.links.deinit(v.gpa);
        var b = v.pictures.keyIterator();
        while (b.next()) |k| v.gpa.free(k.*);
        v.pictures.deinit(v.gpa);
        var c = v.came.keyIterator();
        while (c.next()) |k| v.gpa.free(k.*);
        v.came.deinit(v.gpa);
        v.loose.deinit(v.gpa);
    }

    /// The sheet, picture or font at `url` has come, and been given to the page, or failed.
    pub fn arrived(v: *View, url: []const u8, ok: bool) !void {
        v.arrivals += 1;
        v.scanned = null;
        if (v.came.contains(url)) return;
        const own = try v.gpa.dupe(u8, url);
        errdefer v.gpa.free(own);
        try v.came.put(v.gpa, own, ok);
    }

    pub fn keepLoose(v: *View, id: NodeId) !void {
        const r = v.page.doc.ref(id);
        for (v.loose.items) |x| if (std.meta.eql(x, r)) return;
        if (v.loose.items.len < limits.addresses) try v.loose.append(v.gpa, r);
    }

    /// Whether a sheet the page has named so far is still to come.
    pub fn awaitsSheets(v: *View) !bool {
        if (v.scanned != v.world.version) try v.scan();
        return v.awaited > 0;
    }

    pub fn resize(v: *View, o: page_mod.Options) void {
        if (std.meta.eql(o, v.options)) return;
        v.options = o;
        v.arrivals += 1;
    }

    /// The page as it is now, laid out.
    pub fn fresh(v: *View) !*Page {
        const now = [2]u64{ v.world.version, v.arrivals };
        if (v.seen) |s| if (s[0] == now[0] and s[1] == now[1]) return v.page;
        v.seen = null;
        try v.scan();
        try v.page.layout(v.options);
        v.layouts += 1;
        try v.measure();
        v.seen = now;
        return v.page;
    }

    // ---- what the page names --------------------------------------------------------------------------

    fn scan(v: *View) !void {
        const p = v.page;
        const a = p.arena.allocator();
        const d = &p.doc;
        _ = try v.world.base();
        p.order.clearRetainingCapacity();
        p.node_images.clearRetainingCapacity();
        p.declares_dark = false;
        v.scanned = v.world.version;
        v.awaited = 0;
        var it = v.inline_sheets.valueIterator();
        while (it.next()) |x| x.used = false;
        if (p.used.bit_length > 0) v.noteCharacters();
        var id = d.nextInTree(dom.Document.root, dom.Document.root);
        while (id != dom.none) : (id = d.nextInTree(id, dom.Document.root)) {
            const n = d.get(id);
            if (n.kind != .element or n.ns != .html) continue;
            switch (n.tag) {
                .style => if (try v.inlineSheet(id)) |slot| try p.order.append(a, slot),
                .link => if (try v.link(id)) |slot| {
                    try p.order.append(a, slot);
                    const at = try p.sheets.items[slot].base.requestString(v.gpa);
                    defer v.gpa.free(at);
                    if (v.came.get(at)) |ok| try v.tell(id, ok) else v.awaited += 1;
                },
                .meta => if (std.ascii.eqlIgnoreCase(d.attr(id, "name") orelse "", "color-scheme")) {
                    if (std.ascii.findIgnoreCase(d.attr(id, "content") orelse "", "dark") != null) p.declares_dark = true;
                },
                .img, .input => if (try v.picture(id)) |key| {
                    try p.node_images.put(a, id, key);
                    if (v.arrivalOf(key)) |ok| try v.tell(id, ok);
                },
                else => {},
            }
        }
        var i: usize = 0;
        while (i < v.loose.items.len) {
            const x = d.deref(v.loose.items[i]);
            const key = if (x == dom.none or d.isConnected(x)) null else try v.picture(x);
            if (key) |k| if (!d.get(x).script.started) if (v.arrivalOf(k)) |ok| try v.tell(x, ok);
            if (key != null and !d.get(x).script.started) i += 1 else _ = v.loose.orderedRemove(i);
        }
        try v.sweepSheets();
    }

    /// The picture an `img` shows or would show.
    pub fn pictureOf(v: *const View, id: NodeId) ?@import("../image/image.zig").Image {
        const key = v.pictures.get(v.page.doc.attr(id, "src") orelse return null) orelse return null;
        return v.page.images.get(key orelse return null) orelse null;
    }

    /// Whether the picture came whole; null while it is on its way.
    fn arrivalOf(v: *const View, key: []const u8) ?bool {
        return if (data_url.is(key)) v.page.images.get(key).? != null else v.came.get(key);
    }

    /// Send `load` or `error` to an element whose file has come, once for each address.
    fn tell(v: *View, id: NodeId, ok: bool) !void {
        const n = v.page.doc.get(id);
        if (n.script.started) return;
        n.script.started = true;
        const w = v.world;
        const m = w.rt.heap.mark();
        defer w.rt.heap.release(m);
        const x = w.wrap(id) catch return error.OutOfMemory;
        w.loop.post(w, .{ .run = sendArrival, .a = .{ .object = x.base.object }, .b = .{ .bool = ok } }) catch return error.OutOfMemory;
    }

    fn noteCharacters(v: *View) void {
        const p = v.page;
        for (p.doc.nodes.items) |*n| if (n.kind == .text) {
            // The text is UTF-8 whoever wrote it: scripts' strings are converted on the way in.
            var it = std.unicode.Utf8View.initUnchecked(n.data).iterator();
            while (it.nextCodepoint()) |c| if (c < p.used.bit_length) p.used.set(c);
        };
    }

    fn inlineSheet(v: *View, id: NodeId) !?usize {
        const p = v.page;
        const own = try p.doc.textContent(id, v.gpa);
        const css = if (@import("cssom.zig").textOf(v.world, id, own)) |x| blk: {
            defer v.gpa.free(own);
            break :blk try v.gpa.dupe(u8, x);
        } else own;
        errdefer v.gpa.free(css);
        const gen = p.doc.get(id).gen;
        const e = try v.inline_sheets.getOrPut(v.gpa, id);
        if (e.found_existing) {
            const x = e.value_ptr;
            if (x.gen == gen and std.mem.eql(u8, x.text, css)) {
                v.gpa.free(css);
            } else {
                p.css_bytes -|= x.text.len;
                v.gpa.free(x.text);
                x.text = css;
                x.gen = gen;
                p.css_bytes += css.len;
                p.sheets.items[x.slot].imports_known = false;
                p.sheets.items[x.slot].imports = &.{};
            }
            x.used = true;
            const s = &p.sheets.items[x.slot];
            s.text = if (p.css_bytes > page_mod.limits.max_css) "" else x.text;
            // The attribute may be freed before the next scan, and nobody reads it in between.
            s.media = p.doc.attr(id, "media") orelse "";
            return x.slot;
        }
        errdefer _ = v.inline_sheets.remove(id);
        const slot = v.free_slots.pop() orelse blk: {
            if (p.sheets.items.len >= limits.sheets) {
                _ = v.inline_sheets.remove(id);
                v.gpa.free(css);
                return null;
            }
            try p.sheets.append(p.arena.allocator(), .{ .text = "", .base = &p.base });
            break :blk p.sheets.items.len - 1;
        };
        e.value_ptr.* = .{ .gen = gen, .slot = slot, .text = css, .used = true };
        p.css_bytes += css.len;
        const s = &p.sheets.items[slot];
        s.* = .{ .text = if (p.css_bytes > page_mod.limits.max_css) "" else css, .base = &p.base, .media = p.doc.attr(id, "media") orelse "" };
        return slot;
    }

    /// Take back the places of `style` elements that are no longer in the page.
    fn sweepSheets(v: *View) !void {
        const p = v.page;
        var it = v.inline_sheets.iterator();
        while (it.next()) |x| {
            if (x.value_ptr.used) continue;
            const slot = x.value_ptr.slot;
            try v.free_slots.append(v.gpa, slot);
            p.css_bytes -|= x.value_ptr.text.len;
            p.sheets.items[slot] = .{ .text = "", .base = &p.base };
            v.gpa.free(x.value_ptr.text);
            // Removing keeps the other entries where they are.
            v.inline_sheets.removeByPtr(x.key_ptr);
        }
    }

    fn link(v: *View, id: NodeId) !?usize {
        const p = v.page;
        const d = &p.doc;
        var sheet = false;
        var it = std.mem.tokenizeAny(u8, d.attr(id, "rel") orelse return null, " \t\n\x0c\r");
        while (it.next()) |r| {
            if (std.ascii.eqlIgnoreCase(r, "stylesheet")) sheet = true;
            if (std.ascii.eqlIgnoreCase(r, "alternate")) return null;
        }
        if (!sheet or d.attr(id, "disabled") != null) return null;
        const href = d.attr(id, "href") orelse return null;
        const media = d.attr(id, "media") orelse "";
        const key = try std.mem.join(v.gpa, "\n", &.{ href, media });
        if (v.links.get(key)) |slot| {
            v.gpa.free(key);
            return slot;
        }
        errdefer v.gpa.free(key);
        if (v.links.count() + v.pictures.count() >= limits.addresses) {
            v.gpa.free(key);
            return null;
        }
        var slot: ?usize = null;
        if (p.sheets.items.len < limits.sheets) if (try p.resolve(href, &p.base)) |u| {
            const a = p.arena.allocator();
            const at = try a.create(url_mod.Url);
            at.* = u;
            slot = p.sheets.items.len;
            try p.sheets.append(a, .{ .base = at, .media = try a.dupe(u8, media) });
            try p.wants.append(a, .{ .kind = .sheet, .url = try u.requestString(a), .slot = slot.? });
        };
        try v.links.put(v.gpa, key, slot);
        return slot;
    }

    /// What the `link` element has loaded. Null while it is on its way, and when it failed.
    pub fn linked(v: *View, id: NodeId) !?struct { text: []const u8, base: *const url_mod.Url } {
        const s = v.page.sheets.items[try v.link(id) orelse return null];
        const t = s.text orelse return null;
        return if (t.len == 0) null else .{ .text = t, .base = s.base };
    }

    fn picture(v: *View, id: NodeId) !?[]const u8 {
        const p = v.page;
        const d = &p.doc;
        if (d.get(id).tag == .input and !std.ascii.eqlIgnoreCase(d.attr(id, "type") orelse "", "image")) return null;
        const src = d.attr(id, "src") orelse "";
        if (src.len == 0) return null;
        if (v.pictures.get(src)) |key| return key;
        if (v.links.count() + v.pictures.count() >= limits.addresses) return null;
        const own = try v.gpa.dupe(u8, src);
        errdefer v.gpa.free(own);
        const key = try v.newPicture(src);
        try v.pictures.put(v.gpa, own, key);
        return key;
    }

    fn newPicture(v: *View, src: []const u8) !?[]const u8 {
        const p = v.page;
        const a = p.arena.allocator();
        if (p.images.getKey(src)) |k| if (data_url.is(src)) return k;
        if (p.images.count() >= page_mod.limits.max_images) return null;
        if (data_url.is(src)) {
            const key = try a.dupe(u8, src);
            try p.images.put(a, key, null);
            const bytes = try data_url.read(p.gpa, src) orelse return key;
            defer p.gpa.free(bytes);
            const img = decode.decode(p.gpa, bytes) catch return key;
            p.images.getPtr(key).?.* = img;
            return key;
        }
        const u = try p.resolve(src, &p.base) orelse return null;
        const s = try u.requestString(a);
        if (p.images.getKey(s)) |k| return k;
        try p.images.put(a, s, null);
        try p.wants.append(a, .{ .kind = .image, .url = s });
        return s;
    }

    // ---- where things are --------------------------------------------------------------------------------

    fn measure(v: *View) !void {
        const n = v.page.doc.nodes.items.len;
        try v.rects.resize(v.gpa, n);
        try v.boxes.resize(v.gpa, n);
        try v.flat.resize(v.gpa, n);
        @memset(v.rects.items, .{});
        @memset(v.flat.items, .{});
        @memset(v.boxes.items, box.none);
        if (v.page.tree.root != box.none) v.walk(v.page.tree.root, 0, 0, effects.identity, 0);
    }

    fn put(v: *View, node: NodeId, m: effects.Matrix, r: Rect) void {
        join(&v.flat.items[node], r);
        join(&v.rects.items[node], moved(m, r));
    }

    fn join(o: *Rect, r: Rect) void {
        if (o.w == 0 and o.h == 0) {
            o.* = r;
            return;
        }
        const x = @min(o.x, r.x);
        const y = @min(o.y, r.y);
        o.* = .{ .x = x, .y = y, .w = @max(o.x + o.w, r.x + r.w) - x, .h = @max(o.y + o.h, r.y + r.h) - y };
    }

    fn walk(v: *View, id: box.BoxId, x: f32, y: f32, outer: effects.Matrix, depth: usize) void {
        const t = &v.page.tree;
        const b = t.get(id);
        // Boxes nest no deeper than `box.limits.max_depth` elements, each with a few of its own.
        if (depth > 1500) return;
        const m = if (!b.anonymous and b.kind != .@"inline" and b.style.transform != null) effects.multiply(outer, b.style.transform.?.matrix(x, y, b.w, b.h)) else outer;
        if (b.kind != .@"inline" and b.laid_out and b.node != dom.none and !b.anonymous and !b.pseudo) {
            v.put(b.node, m, .{ .x = x, .y = y, .w = b.w, .h = b.h });
            v.boxes.items[b.node] = id;
        }
        for (t.linesOf(id)) |*l| for (t.fragsOf(l)) |f| if (f.kind != .atomic) {
            // Text counts towards the inline elements around it.
            var at = if (f.kind == .text) t.get(f.box).parent else f.box;
            while (at != box.none and t.get(at).kind == .@"inline") : (at = t.get(at).parent) {
                if (t.get(at).node != dom.none and !t.get(at).pseudo) v.put(t.get(at).node, m, .{ .x = x + f.x, .y = y + f.y, .w = f.w, .h = f.h });
            }
        };
        v.children(b.first, id, x, y, m, depth);
    }

    fn moved(m: effects.Matrix, r: Rect) Rect {
        if (std.meta.eql(m, effects.identity)) return r;
        const o = list.mapped(m, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
        return .{ .x = o.x, .y = o.y, .w = o.w, .h = o.h };
    }

    fn children(v: *View, first: box.BoxId, frame: box.BoxId, x: f32, y: f32, outer: effects.Matrix, depth: usize) void {
        const t = &v.page.tree;
        var c = first;
        while (c != box.none) : (c = t.get(c).next) {
            const n = t.get(c);
            if (n.kind == .text or n.kind == .br) continue;
            if (n.kind == .@"inline") {
                if (depth < 1500) v.children(n.first, frame, x, y, outer, depth + 1);
                continue;
            }
            const o = list.offsetOf(n, t.get(frame));
            v.walk(c, x + n.x + o[0], y + n.y + o[1], outer, depth + 1);
        }
    }

    /// The border box on the page; nothing for a node that shows nothing.
    pub fn rect(v: *View, id: NodeId) !Rect {
        _ = try v.fresh();
        return if (id < v.rects.items.len) v.rects.items[id] else .{};
    }

    /// The same without transforms, as of the last layout.
    pub fn flatOf(v: *const View, id: NodeId) Rect {
        return if (id < v.flat.items.len) v.flat.items[id] else .{};
    }

    /// Whether the node had a box in the last layout.
    pub fn isShown(v: *const View, id: NodeId) bool {
        if (id >= v.boxes.items.len) return false;
        const f = v.flat.items[id];
        return v.boxes.items[id] != box.none or f.w != 0 or f.h != 0;
    }

    /// The topmost element at a place in the window, or `none`.
    pub fn elementAt(v: *View, x: f32, y: f32) !NodeId {
        const p = try v.fresh();
        const d = &p.doc;
        const l = &p.display;
        const at: render.View = .{ .scale = 1, .x = v.world.scroll[0], .y = v.world.scroll[1], .area = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        const offsets: render.ScrollOffsets = .empty;
        var n = l.items.len;
        while (n > 0) {
            n -= 1;
            const i = &l.items[n];
            if (i.node == dom.none or i.kind == .push or i.kind == .pop or i.kind == .shadow) continue;
            const q = render.fromView(l, i, at, &offsets, x, y) orelse continue;
            if (!i.rect.contains(q[0], q[1])) continue;
            var id = i.node;
            while (id != dom.none and d.get(id).kind != .element) id = d.get(id).parent;
            if (id == dom.none) continue;
            if (id < p.styles.of.len) if (p.styles.get(id)) |s| if (s.pointer_events == .none) continue;
            return id;
        }
        const root = d.find(.html);
        return if (root != dom.none and d.isConnected(root)) root else dom.none;
    }

    /// Good until the page changes.
    pub fn boxOf(v: *View, id: NodeId) !?*const box.Box {
        const p = try v.fresh();
        if (id >= v.boxes.items.len or v.boxes.items[id] == box.none) return null;
        return p.tree.get(v.boxes.items[id]);
    }

    pub fn styleOf(v: *View, id: NodeId) !?*const style.Style {
        const p = try v.fresh();
        return if (id < p.styles.of.len) p.styles.get(id) else null;
    }
};

fn sendArrival(w: *World, target: bind.js.Value, ok: bind.js.Value) bind.Error!void {
    const e = try events.create(w, .Event, if (ok.bool) "load" else "error", .{});
    _ = try events.dispatch(w, e, target.object);
}
