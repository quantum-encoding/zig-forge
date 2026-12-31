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
const inline_layout = @import("../layout/inline.zig");
const list = @import("../paint/list.zig");
const effects = @import("../css/effects.zig");
const style = @import("../css/style.zig");
const url_mod = @import("../url.zig");
const data_url = @import("../data_url.zig");
const decode = @import("../image/decode.zig");
const page_mod = @import("../page.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const cssom = @import("cssom.zig");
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
    /// The boxes that can be scrolled, as of the last measuring. The first stands for the window.
    areas: std.ArrayList(Area) = .empty,
    area_of: std.AutoHashMapUnmanaged(NodeId, u32) = .empty,
    /// How far scripts and users have scrolled each.
    scrolls: std.AutoHashMapUnmanaged(NodeId, Scrolled) = .empty,
    /// Elements whose `scroll` event is still to come.
    untold: std.ArrayList(dom.Ref) = .empty,
    /// Goes up when something in the page is scrolled.
    moves: u64 = 0,
    /// The window's offsets and `moves` as of the last measuring.
    measured: struct { [2]f32, u64 } = .{ .{ 0, 0 }, 0 },
    /// Some box keeps its place in the window while the page is scrolled.
    holds: bool = false,
    /// The sheet of each `style` element.
    inline_sheets: std.AutoHashMapUnmanaged(NodeId, Inline) = .empty,
    /// The sheets of `style` elements in shadow trees, by media and text: every instance of a
    /// component brings the same.
    shared_sheets: std.StringHashMapUnmanaged(usize) = .empty,
    /// The sheet of each `CSSStyleSheet` that trees have adopted, by its edition. Null where there
    /// was no room.
    editions: std.AutoHashMapUnmanaged(u64, struct { slot: ?usize, scan: u64 }) = .empty,
    /// By slot, the last scan that found it in use.
    used_in: std.ArrayList(u64) = .empty,
    scans: u64 = 0,
    laying: bool = false,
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

    const Scrolled = struct { node: dom.Ref, at: [2]f32 };

    pub const Area = struct {
        node: NodeId,
        /// The padding box, before transforms and scrolling.
        box: Rect,
        /// Where its content ends.
        end: [2]f32,
        at: [2]f32,
        /// `overflow: clip` cannot be scrolled, not even by a script.
        scrolls: bool,

        pub fn most(a: *const Area) [2]f32 {
            if (!a.scrolls) return .{ 0, 0 };
            return .{ @max(0, a.end[0] - a.box.x - a.box.w), @max(0, a.end[1] - a.box.y - a.box.h) };
        }

        fn reach(a: *Area, r: Rect) void {
            if (r.w <= 0 and r.h <= 0) return;
            a.end = .{ @max(a.end[0], r.x + r.w), @max(a.end[1], r.y + r.h) };
        }
    };

    const Inline = struct { gen: u32, slot: usize, text: []u8, used: bool };

    pub fn init(world: *World, page: *Page, options: page_mod.Options) View {
        return .{ .page = page, .world = world, .gpa = page.gpa, .options = options };
    }

    pub fn deinit(v: *View) void {
        v.rects.deinit(v.gpa);
        v.boxes.deinit(v.gpa);
        v.flat.deinit(v.gpa);
        v.areas.deinit(v.gpa);
        v.area_of.deinit(v.gpa);
        v.scrolls.deinit(v.gpa);
        v.untold.deinit(v.gpa);
        v.page.offsets.deinit(v.gpa);
        v.page.offsets = .empty;
        var it = v.inline_sheets.valueIterator();
        while (it.next()) |x| {
            v.page.sheets.items[x.slot].text = "";
            v.gpa.free(x.text);
        }
        v.inline_sheets.deinit(v.gpa);
        var sh = v.shared_sheets.iterator();
        while (sh.next()) |x| {
            v.page.sheets.items[x.value_ptr.*] = .{ .text = "", .base = &v.page.base };
            v.gpa.free(x.key_ptr.*);
        }
        v.shared_sheets.deinit(v.gpa);
        v.editions.deinit(v.gpa);
        v.used_in.deinit(v.gpa);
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

    pub fn isFresh(v: *const View) bool {
        const s = v.seen orelse return false;
        return s[0] == v.world.version and s[1] == v.arrivals;
    }

    /// The page as it is now, laid out.
    pub fn fresh(v: *View) !*Page {
        // Nothing that is asked in the middle of a layout may start another: it would take the
        // first one's memory.
        if (v.laying) return error.OutOfMemory;
        v.laying = true;
        defer v.laying = false;
        defer v.world.noteWork();
        cssom.noteAdopted(v.world);
        const now = [2]u64{ v.world.version, v.arrivals };
        if (v.seen) |s| if (s[0] == now[0] and s[1] == now[1]) {
            const same = std.meta.eql(v.measured[0], v.world.scroll);
            if (v.measured[1] != v.moves or v.holds and !same) try v.measure();
            return v.page;
        };
        v.seen = null;
        // Style rules ask what controls hold, and with that the engine: its patterns, its limits.
        v.world.enter();
        defer v.world.rt.leave();
        try v.scan();
        v.world.motion.still = null;
        try v.page.layout(v.options);
        v.world.steps +%= v.page.doc.nodes.items.len + v.page.styles.steps;
        v.layouts += 1;
        try v.world.motion.compare(v.world, v.page);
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
        p.inner.clearRetainingCapacity();
        p.node_images.clearRetainingCapacity();
        p.declares_dark = false;
        v.scanned = v.world.version;
        v.awaited = 0;
        var it = v.inline_sheets.valueIterator();
        while (it.next()) |x| x.used = false;
        v.scans += 1;
        if (p.used.bit_length > 0) v.noteCharacters();
        var id = d.nextInAll(dom.Document.root, dom.Document.root);
        while (id != dom.none) : (id = d.nextInAll(id, dom.Document.root)) {
            const n = d.get(id);
            if (n.kind != .element or n.ns != .html) continue;
            switch (n.tag) {
                .style => if (try v.inlineSheet(id)) |slot| {
                    try v.order(id, slot);
                    if (try p.awaitsSheet(slot, v.options)) v.awaited += 1;
                },
                .link => if (try v.link(id)) |slot| {
                    try v.order(id, slot);
                    const at = try p.sheets.items[slot].base.requestString(v.gpa);
                    defer v.gpa.free(at);
                    if (v.came.get(at)) |ok| {
                        if (ok and try p.awaitsSheet(slot, v.options)) v.awaited += 1 else try v.tell(id, ok);
                    } else v.awaited += 1;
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
        try v.adopted(dom.Document.root);
        var trees = d.shadows.iterator();
        while (trees.next()) |t| if (d.isConnected(t.key_ptr.*)) try v.adopted(t.value_ptr.root);
        std.mem.sort(Page.Inner, p.inner.items, {}, Page.Inner.before);
        try v.sweepSheets();
    }

    /// What a tree has adopted comes after its own sheets.
    fn adopted(v: *View, root: NodeId) !void {
        var found: std.ArrayList(cssom.Adopted) = .empty;
        defer found.deinit(v.world.a);
        try cssom.adoptedBy(v.world, root, &found);
        const p = v.page;
        const a = p.arena.allocator();
        for (found.items) |x| {
            v.world.steps +%= 1;
            const g = try v.editions.getOrPut(v.gpa, x.edition);
            if (!g.found_existing) {
                errdefer _ = v.editions.remove(x.edition);
                g.value_ptr.* = .{ .slot = try v.sharedSheet(x.text, x.media, x.base), .scan = 0 };
            }
            g.value_ptr.scan = v.scans;
            const slot = g.value_ptr.slot orelse continue;
            v.used_in.items[slot] = v.scans;
            if (root == dom.Document.root) try p.order.append(a, slot) else try p.inner.append(a, .{ .root = root, .slot = slot });
        }
    }

    /// The sheet of the `style` or `link` at `id` comes next in its tree.
    fn order(v: *View, id: NodeId, slot: usize) !void {
        const p = v.page;
        const a = p.arena.allocator();
        const top = if (p.doc.shadows.count() == 0) dom.Document.root else p.doc.topOf(id);
        if (top == dom.Document.root) try p.order.append(a, slot) else try p.inner.append(a, .{ .root = top, .slot = slot });
    }

    /// The picture an `img` shows or would show.
    pub fn pictureOf(v: *const View, id: NodeId) ?@import("../image/image.zig").Image {
        const key = v.pictures.get(v.page.doc.attr(id, "src") orelse return null) orelse return null;
        return v.page.images.get(key orelse return null) orelse null;
    }

    /// Whether the picture came whole; null while it is on its way.
    fn arrivalOf(v: *const View, key: []const u8) ?bool {
        return if (data_url.is(key) or blob.isObjectUrl(key)) v.page.images.get(key).? != null else v.came.get(key);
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
        const css = if (cssom.textOf(v.world, id, own)) |x| blk: {
            defer v.gpa.free(own);
            break :blk try v.gpa.dupe(u8, x);
        } else own;
        if (p.doc.shadows.count() > 0 and p.doc.hostOf(p.doc.topOf(id)) != dom.none) {
            defer v.gpa.free(css);
            return v.sharedSheet(css, p.doc.attr(id, "media") orelse "", "");
        }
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

    fn sharedSheet(v: *View, css: []const u8, media: []const u8, base: []const u8) !?usize {
        const p = v.page;
        v.world.steps +%= 1 + css.len / 16;
        const key = try std.mem.join(v.gpa, "\x00", &.{ media, css, base });
        const g = v.shared_sheets.getOrPut(v.gpa, key) catch |e| {
            v.gpa.free(key);
            return e;
        };
        if (g.found_existing) {
            v.gpa.free(key);
            v.used_in.items[g.value_ptr.*] = v.scans;
            return g.value_ptr.*;
        }
        errdefer {
            v.shared_sheets.removeByPtr(g.key_ptr);
            v.gpa.free(key);
        }
        if (p.css_bytes + css.len > page_mod.limits.max_css or v.free_slots.items.len == 0 and p.sheets.items.len >= limits.sheets) {
            v.shared_sheets.removeByPtr(g.key_ptr);
            v.gpa.free(key);
            return null;
        }
        const slot = v.free_slots.pop() orelse blk: {
            try p.sheets.append(p.arena.allocator(), .{ .text = "", .base = &p.base });
            break :blk p.sheets.items.len - 1;
        };
        if (slot >= v.used_in.items.len) try v.used_in.appendNTimes(v.gpa, 0, slot + 1 - v.used_in.items.len);
        p.css_bytes += css.len;
        var from: *const @import("../url.zig").Url = &p.base;
        if (base.len > 0) if (try p.resolve(base, &p.url)) |u| {
            const own = try p.arena.allocator().create(@TypeOf(from.*));
            own.* = u;
            from = own;
        };
        p.sheets.items[slot] = .{ .text = key[media.len + 1 ..][0..css.len], .base = from, .media = key[0..media.len] };
        g.value_ptr.* = slot;
        v.used_in.items[slot] = v.scans;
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
        var sh = v.shared_sheets.iterator();
        while (sh.next()) |x| {
            const slot = x.value_ptr.*;
            if (v.used_in.items[slot] == v.scans) continue;
            const key = x.key_ptr.*;
            try v.free_slots.append(v.gpa, slot);
            p.css_bytes -|= p.sheets.items[slot].text.?.len;
            p.sheets.items[slot] = .{ .text = "", .base = &p.base };
            v.shared_sheets.removeByPtr(x.key_ptr);
            v.gpa.free(key);
        }
        var ed = v.editions.iterator();
        while (ed.next()) |x| if (x.value_ptr.slot == null or x.value_ptr.scan != v.scans) v.editions.removeByPtr(x.key_ptr);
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
        if (p.images.getKey(src)) |k| if (data_url.is(src) or blob.isObjectUrl(src)) return k;
        if (p.images.count() >= page_mod.limits.max_images) return null;
        if (blob.isObjectUrl(src)) {
            const key = try a.dupe(u8, src);
            try p.images.put(a, key, null);
            const b = blob.ofUrl(v.world, src) orelse return key;
            const img = decode.decode(p.gpa, b.bytes) catch return key;
            p.images.getPtr(key).?.* = img;
            return key;
        }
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
        // Twice when content has shrunk under a box that was scrolled further than is left.
        for (0..2) |_| {
            @memset(v.rects.items, .{});
            @memset(v.flat.items, .{});
            @memset(v.boxes.items, box.none);
            v.areas.clearRetainingCapacity();
            v.area_of.clearRetainingCapacity();
            v.page.offsets.clearRetainingCapacity();
            v.holds = false;
            const o = v.options;
            try v.areas.append(v.gpa, .{ .node = dom.none, .box = .{ .w = o.width, .h = o.height }, .end = .{ 0, 0 }, .at = v.world.scroll, .scrolls = true });
            if (v.page.tree.root != box.none) {
                const s = v.world.scroll;
                const page_: Place = .{};
                try v.walk(v.page.tree.root, 0, 0, .{ .flow = page_, .placed = page_, .window = .{ .m = .{ 1, 0, 0, 1, s[0], s[1] }, .fixed = true } }, 0);
            }
            var again = false;
            for (v.areas.items[1..]) |*a| {
                const most = a.most();
                const to = [2]f32{ @min(a.at[0], most[0]), @min(a.at[1], most[1]) };
                if (std.meta.eql(to, a.at)) continue;
                try v.keepScroll(a.node, to);
                again = true;
            }
            if (!again) break;
        }
        v.measured = .{ v.world.scroll, v.moves };
    }

    fn keepScroll(v: *View, id: NodeId, to: [2]f32) !void {
        const r = v.page.doc.ref(id);
        try v.scrolls.put(v.gpa, id, .{ .node = r, .at = to });
        v.moves += 1;
        for (v.untold.items) |x| if (std.meta.eql(x, r)) return;
        try v.untold.append(v.gpa, r);
    }

    /// The box of `id` as something to scroll, or null. The window is not among them.
    pub fn areaOf(v: *View, id: NodeId) !?*const Area {
        _ = try v.fresh();
        return &v.areas.items[v.area_of.get(id) orelse return null];
    }

    /// Null keeps a side where it is.
    pub fn scrollBox(v: *View, id: NodeId, x: ?f64, y: ?f64) !void {
        const a = try v.areaOf(id) orelse return;
        var to = a.at;
        for ([2]?f64{ x, y }, a.most(), &to) |want, most, *t| if (want) |k| {
            t.* = @floatCast(std.math.clamp(if (std.math.isFinite(k)) k else 0, 0, most));
        };
        if (!std.meta.eql(to, a.at)) try v.keepScroll(id, to);
    }

    /// Where boxes stand: the way from the page as laid out to the page as seen, and the area whose
    /// scrolling moves them.
    const Place = struct { m: effects.Matrix = effects.identity, area: u32 = 0, fixed: bool = false };
    /// By how a box is positioned: by its parent, by the nearest positioned box, by the window.
    const Around = struct { flow: Place, placed: Place, window: Place };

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

    fn walk(v: *View, id: box.BoxId, x: f32, y: f32, around: Around, depth: usize) std.mem.Allocator.Error!void {
        const t = &v.page.tree;
        const b = t.get(id);
        // Boxes nest no deeper than `box.limits.max_depth` elements, each with a few of its own.
        if (depth > 1500) return;
        const own = !b.anonymous and b.kind != .@"inline";
        const s = b.style;
        var p = if (!own) around.flow else switch (s.position) {
            .absolute => around.placed,
            .fixed => around.window,
            else => around.flow,
        };
        const r: Rect = .{ .x = x, .y = y, .w = b.w, .h = b.h };
        if (own and s.position == .fixed) v.holds = true;
        if (own and s.position == .sticky and b.parent != box.none and !p.fixed) {
            const up = t.get(b.parent);
            const a = &v.areas.items[p.area];
            const top = a.box.y + a.at[1];
            const held: list.Sticky = .{
                .top = s.inset[0].get(up.h),
                .bottom = s.inset[2].get(up.h),
                .box = .{ .x = x, .y = y, .w = b.w, .h = b.h },
                .within = .{ .x = x - b.x, .y = y - b.y + up.border[0] + up.padding[0], .w = up.w, .h = up.h - up.border[0] - up.border[2] - up.padding[0] - up.padding[2] },
            };
            p.m = effects.multiply(p.m, .{ 1, 0, 0, 1, 0, held.shift(top, top + a.box.h) });
            v.holds = true;
        }
        const m = if (own and s.transform != null) effects.multiply(p.m, s.transform.?.matrix(x, y, b.w, b.h)) else p.m;
        const shown = own and b.laid_out;
        if (shown and b.node != dom.none and !b.pseudo) {
            v.put(b.node, m, r);
            v.boxes.items[b.node] = id;
        }
        if (own) v.areas.items[p.area].reach(r);

        var inner: Place = .{ .m = m, .area = p.area, .fixed = p.fixed };
        if (shown and s.clips() and b.node != dom.none and !b.pseudo and !v.page.doc.isHtml(b.node, .html) and !v.page.doc.isHtml(b.node, .body)) {
            const pad: Rect = .{ .x = x + b.border[3], .y = y + b.border[0], .w = @max(0, b.w - b.border[1] - b.border[3]), .h = @max(0, b.h - b.border[0] - b.border[2]) };
            const at = if (v.scrolls.get(b.node)) |k| (if (v.page.doc.deref(k.node) == b.node) k.at else [2]f32{ 0, 0 }) else [2]f32{ 0, 0 };
            inner = .{ .m = effects.multiply(m, .{ 1, 0, 0, 1, -at[0], -at[1] }), .area = @intCast(v.areas.items.len) };
            const scrollable = s.overflow_x != .clip and s.overflow_y != .clip;
            try v.areas.append(v.gpa, .{ .node = b.node, .box = pad, .end = .{ pad.x + pad.w, @max(pad.y + pad.h, y + b.scroll_h - b.border[2]) }, .at = at, .scrolls = scrollable });
            if (scrollable) try v.area_of.put(v.gpa, b.node, inner.area);
            if (at[0] != 0 or at[1] != 0) try v.page.offsets.put(v.gpa, b.node, at);
        }
        const in: Around = .{
            .flow = inner,
            .placed = if (own and s.isPositioned()) inner else around.placed,
            .window = if (own and s.transform != null) inner else around.window,
        };
        for (t.linesOf(id)) |*l| for (t.fragsOf(l)) |f| if (f.kind == .atomic) {
            // An inline element is as wide as a picture in it, and as high as its own text would be.
            const n = t.get(f.box);
            var at = n.parent;
            while (at != box.none and t.get(at).kind == .@"inline") : (at = t.get(at).parent) {
                const up = t.get(at);
                if (up.node == dom.none or up.pseudo) continue;
                const reach = inline_layout.reachOf(v.page.fonts, up.style);
                v.put(up.node, inner.m, .{ .x = x + f.x - n.margin[3], .y = y + f.baseline + up.y - reach[0], .w = n.margin[3] + f.w + n.margin[1], .h = reach[0] + reach[1] });
            }
        } else {
            if (inner.area != 0) v.areas.items[inner.area].reach(.{ .x = x + f.x, .y = y + f.y, .w = f.w, .h = f.h });
            // Text counts towards the inline elements around it.
            var at = if (f.kind == .text) t.get(f.box).parent else f.box;
            while (at != box.none and t.get(at).kind == .@"inline") : (at = t.get(at).parent) {
                if (t.get(at).node != dom.none and !t.get(at).pseudo) v.put(t.get(at).node, inner.m, .{ .x = x + f.x, .y = y + f.y, .w = f.w, .h = f.h });
            }
        };
        try v.children(b.first, id, x, y, in, depth);
    }

    fn moved(m: effects.Matrix, r: Rect) Rect {
        if (std.meta.eql(m, effects.identity)) return r;
        const o = list.mapped(m, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
        return .{ .x = o.x, .y = o.y, .w = o.w, .h = o.h };
    }

    fn children(v: *View, first: box.BoxId, frame: box.BoxId, x: f32, y: f32, around: Around, depth: usize) std.mem.Allocator.Error!void {
        const t = &v.page.tree;
        var c = first;
        while (c != box.none) : (c = t.get(c).next) {
            const n = t.get(c);
            if (n.kind == .text or n.kind == .br) continue;
            if (n.kind == .@"inline") {
                var in = around;
                if (n.style.isPositioned()) in.placed = around.flow;
                if (depth < 1500) try v.children(n.first, frame, x, y, in, depth + 1);
                continue;
            }
            const o = list.offsetOf(n, t.get(frame));
            try v.walk(c, x + n.x + o[0], y + n.y + o[1], around, depth + 1);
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

    /// HTML, "being rendered": also true of an empty line box or a picture without a file, which
    /// have no size.
    pub fn isRendered(v: *View, id: NodeId) !bool {
        _ = try v.fresh();
        return v.wasRendered(id);
    }

    /// The same as of the last layout.
    pub fn wasRendered(v: *const View, id: NodeId) bool {
        const d = v.world.doc;
        const flat = &v.page.styles.flat;
        var at = id;
        while (at != dom.none and d.get(at).kind == .element) : ({ d.walked(); at = flat.parent(at); }) {
            const s = v.lastStyleOf(at) orelse return false;
            if (s.display == .none or at == id and s.visibility != .visible) return false;
        }
        return at == dom.Document.root;
    }

    /// The topmost element at a place in the window, or `none`.
    pub fn elementAt(v: *View, x: f32, y: f32) !NodeId {
        return v.elementsAt(x, y, null);
    }

    /// The topmost element at a place. All of them go to `all`, from the top down, when it is given.
    pub fn elementsAt(v: *View, x: f32, y: f32, all: ?*std.ArrayList(NodeId)) !NodeId {
        const p = try v.fresh();
        const d = &p.doc;
        const l = &p.display;
        const at: render.View = .{ .scale = 1, .x = v.world.scroll[0], .y = v.world.scroll[1], .area = .{ .x = 0, .y = 0, .w = @intFromFloat(@round(v.options.width)), .h = @intFromFloat(@round(v.options.height)) } };
        var n = l.items.len;
        while (n > 0) {
            n -= 1;
            const i = &l.items[n];
            if (i.node == dom.none or i.kind == .push or i.kind == .pop or i.kind == .shadow) continue;
            const q = render.fromView(l, i, at, &p.offsets, x, y) orelse continue;
            if (!i.rect.contains(q[0], q[1])) continue;
            var id = i.node;
            // Text is its parent's, whichever slot shows it.
            while (id != dom.none and d.get(id).kind != .element) : (d.walked()) id = d.parentOrHost(id);
            if (id == dom.none) continue;
            if (id < p.styles.of.len) if (p.styles.get(id)) |s| if (s.pointer_events == .none) continue;
            const out = all orelse return id;
            try v.world.rt.tick(1 + out.items.len / 8);
            if (std.mem.indexOfScalar(NodeId, out.items, id) == null) try out.append(v.world.a, id);
        }
        const root = d.find(.html);
        if (root == dom.none or !d.isConnected(root)) return dom.none;
        if (all) |out| if (std.mem.indexOfScalar(NodeId, out.items, root) == null) try out.append(v.world.a, root);
        return root;
    }

    /// Good until the page changes.
    pub fn boxOf(v: *View, id: NodeId) !?*const box.Box {
        const p = try v.fresh();
        if (id >= v.boxes.items.len or v.boxes.items[id] == box.none) return null;
        return p.tree.get(v.boxes.items[id]);
    }

    /// Of `::before` or `::after`, where there is one.
    pub fn pseudoStyleOf(v: *View, id: NodeId, after: bool) !?*const style.Style {
        const p = try v.fresh();
        return (if (after) p.styles.after else p.styles.before).get(id);
    }

    pub fn styleOf(v: *View, id: NodeId) !?*const style.Style {
        _ = try v.fresh();
        return v.lastStyleOf(id);
    }

    /// The same as of the last layout.
    pub fn lastStyleOf(v: *const View, id: NodeId) ?*const style.Style {
        const p = v.page;
        if (id >= p.styles.of.len) return null;
        // Inside a picture, the style of the element where it stands.
        return p.styles.get(id) orelse p.styles.svg.get(.{ .instance = 0, .node = id });
    }
};

fn sendArrival(w: *World, target: bind.js.Value, ok: bind.js.Value) bind.Error!void {
    const e = try events.create(w, .Event, if (ok.bool) "load" else "error", .{});
    _ = try events.dispatch(w, e, target.object);
}
