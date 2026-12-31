//! A page: bytes in, a display list out. It never fetches anything itself; it says which
//! style sheets and pictures it wants, and is laid out again as they arrive.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("html/dom.zig");
const parser = @import("html/parser.zig");
const charset = @import("charset.zig");
const url_mod = @import("url.zig");
const sheet = @import("css/sheet.zig");
const css = @import("css/style.zig");
const props = @import("css/props.zig");
const box = @import("layout/box.zig");
const flow = @import("layout/flow.zig");
const list = @import("paint/list.zig");
const render = @import("paint/render.zig");
const text = @import("text.zig");
const image = @import("image/image.zig");
const decode = @import("image/decode.zig");
const data_url = @import("data_url.zig");
const webfont = @import("font/webfont.zig");
const Url = url_mod.Url;

pub const limits = struct {
    /// Layouts of one page, for containers within containers.
    pub const max_rounds = 6;
    pub const max_nodes = 400_000;
    pub const max_sheets = 64;
    pub const max_images = 400;
    pub const max_fonts = 64;
    pub const max_font_bytes = 32 << 20;
    /// Weights of variable fonts count one each.
    pub const max_font_instances = 48;
    /// Bytes of style sheets, all told.
    pub const max_css = 12 << 20;
    /// The same as read for shadow trees: a sheet counts once for each different list it is in.
    pub const max_scoped_css = max_css;
};

pub const Want = struct {
    pub const Kind = enum { sheet, image, font };
    kind: Kind,
    /// Resolved address, without fragment.
    url: []const u8,
    /// Which sheet slot the text goes into.
    slot: usize = 0,
};

const Sheet = struct {
    /// Text of the sheet, once here; empty when it failed.
    text: ?[]const u8 = null,
    base: *const Url,
    media: []const u8 = "",
    /// Sheets this one imports, already given slots; filled in as it is parsed.
    imports_known: bool = false,
    imports: []const Import = &.{},
    depth: u8 = 0,

    const Import = struct { slot: usize, layer_anon: bool };
};

pub const Options = struct {
    width: f32 = 1000,
    height: f32 = 700,
    density: f32 = 1,
    dark: bool = false,
    /// Turn a page that has no dark style of its own dark all the same.
    invert: bool = true,
};

pub const Page = struct {
    gpa: Allocator,
    /// The document and what never changes.
    arena: std.heap.ArenaAllocator,
    /// Styles, boxes and the display list: replaced by each layout.
    view: std.heap.ArenaAllocator,
    fonts: *text.Fonts,
    url: Url,
    /// `<base href>`, or the page's own address.
    base: Url,
    doc: dom.Document,
    title: []const u8 = "",
    encoding: []const u8,
    unsupported_encoding: ?[]const u8 = null,
    sheets: std.ArrayList(Sheet) = .empty,
    /// Sheets in document order.
    order: std.ArrayList(usize) = .empty,
    /// Those of the shadow trees, each tree's together and in order. Kept by the scripts' side.
    inner: std.ArrayList(Inner) = .empty,
    /// Pictures by address; null while (or because) there is none.
    images: std.StringArrayHashMapUnmanaged(?image.Image) = .empty,
    node_images: std.AutoHashMapUnmanaged(dom.NodeId, []const u8) = .empty,
    wants: std.ArrayList(Want) = .empty,
    css_bytes: usize = 0,
    /// The same as read for the last layout, a sheet each time it was.
    css_read: usize = 0,
    has_script: bool = false,
    /// Offsets of the line breaks in the source, to turn positions into line numbers.
    breaks: []const u32 = &.{},
    styles: css.Styles = .{ .of = &.{}, .flat = undefined },
    /// Fonts the sheets name, with the address resolved.
    font_faces: []const sheet.Rules.FontFace = &.{},
    /// Font files by address, and the fonts made from them, one for each weight in use.
    files: std.StringArrayHashMapUnmanaged(File) = .empty,
    file_bytes: usize = 0,
    instances: std.AutoHashMapUnmanaged(Instance, ?text.FontId) = .empty,
    /// What this layout has picked, so as to pick once.
    picked: std.AutoHashMapUnmanaged(Pick, text.FontId) = .empty,
    choices: std.ArrayList(text.FontId) = .empty,
    font_units: std.AutoHashMapUnmanaged(text.FontId, text.Units) = .empty,
    /// Characters the page has, by number.
    used: std.DynamicBitSetUnmanaged = .{},
    /// Containers are nested deeper than was worked out, so the innermost sizes may be off.
    unsettled: bool = false,
    /// A container is asked for more than its size.
    odd_query: bool = false,
    /// The page says it has a dark style.
    declares_dark: bool = false,
    options: Options = .{},
    tree: box.Tree = undefined,
    display: list.List = .{},
    /// The page came out light in dark mode, so its colours are turned dark when drawn.
    invert: bool = false,
    /// How far the boxes in the page are scrolled, by element. Kept by the scripts' side.
    offsets: render.ScrollOffsets = .empty,

    pub const Inner = struct {
        root: dom.NodeId,
        slot: usize,

        pub fn before(_: void, a: Inner, b: Inner) bool {
            return a.root < b.root;
        }
    };

    const File = struct {
        bytes: ?[]u8 = null,
        failed: bool = false,
        /// Null for a font of one weight.
        weights: ?[2]f32 = null,
    };
    const Instance = struct { file: usize, weight: u16 };
    const Pick = struct { families: usize, count: usize, weight: u16, italic: bool };

    /// Parse a page. `url` is where it came from, after redirects.
    pub fn init(gpa: Allocator, fonts: *text.Fonts, url: []const u8, bytes: []const u8, content_type: ?[]const u8) !*Page {
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        p.* = .{ .gpa = gpa, .arena = .init(gpa), .view = .init(gpa), .fonts = fonts, .url = undefined, .base = undefined, .doc = undefined, .encoding = "utf-8" };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        p.url = try url_mod.parse(a, url, null);
        const decoded = try charset.decodeHtml(gpa, bytes, content_type);
        defer gpa.free(decoded.text);
        p.encoding = decoded.encoding;
        p.unsupported_encoding = decoded.unsupported;
        // Tags and attributes are copied into the arena; the text itself is let go.
        p.doc = try parser.parse(a, gpa, decoded.text, .{ .max_nodes = limits.max_nodes });
        var breaks: std.ArrayList(u32) = .empty;
        for (decoded.text, 0..) |c, i| if (c == '\n') try breaks.append(a, @intCast(i));
        p.breaks = breaks.items;
        p.base = p.url;
        try p.scan();
        return p;
    }

    /// Line of the source an offset is on, from 1; 0 when it has none.
    pub fn lineOf(p: *const Page, pos: u32) usize {
        if (pos == dom.no_pos) return 0;
        var lo: usize = 0;
        var hi: usize = p.breaks.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (p.breaks[mid] < pos) lo = mid + 1 else hi = mid;
        }
        return lo + 1;
    }

    pub fn deinit(p: *Page) void {
        for (p.images.values()) |*i| if (i.*) |*x| x.deinit(p.gpa);
        p.forgetChoices();
        var fonts = p.instances.valueIterator();
        while (fonts.next()) |x| if (x.*) |id| p.fonts.remove(id);
        for (p.files.values()) |x| if (x.bytes) |b| p.gpa.free(b);
        p.view.deinit();
        p.arena.deinit();
        const gpa = p.gpa;
        gpa.destroy(p);
    }

    /// Whether page text may name `u` as something to load or open.
    pub fn allowed(p: *const Page, u: *const Url) bool {
        _ = p;
        return u.isHttp() and u.host != null and u.host.?.len > 0;
    }

    /// Resolve an address written in the page. Null when it is not one the web may use here:
    /// only http and https are, so never `file:`, `javascript:` or `data:`.
    pub fn resolve(p: *Page, href: []const u8, base: *const Url) !?Url {
        return p.resolveIn(p.arena.allocator(), href, base);
    }

    fn resolveIn(p: *Page, a: Allocator, href: []const u8, base: *const Url) !?Url {
        const u = url_mod.parse(a, href, base) catch |e| switch (e) {
            error.InvalidUrl => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return if (p.allowed(&u)) u else null;
    }

    fn want(p: *Page, kind: Want.Kind, u: *const Url, slot: usize) ![]const u8 {
        const s = try u.requestString(p.arena.allocator());
        try p.wants.append(p.arena.allocator(), .{ .kind = kind, .url = s, .slot = slot });
        return s;
    }

    /// Requests not yet handed out.
    pub fn takeWants(p: *Page) []const Want {
        const w = p.wants.items;
        p.wants = .empty;
        return w;
    }

    fn scan(p: *Page) !void {
        const a = p.arena.allocator();
        const d = &p.doc;
        const base = d.find(.base);
        if (base != dom.none) if (d.attr(base, "href")) |h| if (try p.resolve(h, &p.url)) |u| {
            p.base = u;
        };
        const t = d.find(.title);
        if (t != dom.none) p.title = try collapseSpace(a, try d.textContent(t, a));
        var id = d.nextInTree(dom.Document.root, dom.Document.root);
        while (id != dom.none) : (id = d.nextInTree(id, dom.Document.root)) {
            const n = d.get(id);
            if (n.kind != .element) continue;
            if (n.ns != .html) {
                if (n.ns == .svg and std.mem.eql(u8, n.data, "script")) p.has_script = true;
                continue;
            }
            switch (n.tag) {
                .script => p.has_script = p.has_script or isScript(d.attr(id, "type")),
                .style => {
                    if (p.sheets.items.len >= limits.max_sheets) continue;
                    const css_text = try d.textContent(id, a);
                    p.css_bytes += css_text.len;
                    if (p.css_bytes > limits.max_css) continue;
                    try p.order.append(a, p.sheets.items.len);
                    try p.sheets.append(a, .{ .text = css_text, .base = &p.base, .media = d.attr(id, "media") orelse "" });
                },
                .link => try p.link(id),
                .meta => if (d.attr(id, "name")) |name| if (std.ascii.eqlIgnoreCase(name, "color-scheme")) {
                    if (std.ascii.findIgnoreCase(d.attr(id, "content") orelse "", "dark") != null) p.declares_dark = true;
                },
                .img, .input => try p.picture(id),
                else => {},
            }
        }
    }

    fn isScript(kind: ?[]const u8) bool {
        const k = kind orelse return true;
        return k.len == 0 or std.ascii.eqlIgnoreCase(k, "module") or std.ascii.findIgnoreCase(k, "javascript") != null or std.ascii.findIgnoreCase(k, "ecmascript") != null;
    }

    fn link(p: *Page, id: dom.NodeId) !void {
        const d = &p.doc;
        const rel = d.attr(id, "rel") orelse return;
        var style = false;
        var alternate = false;
        var it = std.mem.tokenizeAny(u8, rel, " \t\n\x0c\r");
        while (it.next()) |r| {
            if (std.ascii.eqlIgnoreCase(r, "stylesheet")) style = true;
            if (std.ascii.eqlIgnoreCase(r, "alternate")) alternate = true;
        }
        if (!style or alternate or d.attr(id, "disabled") != null) return;
        const href = d.attr(id, "href") orelse return;
        const u = try p.resolve(href, &p.base) orelse return;
        const slot = try p.addSheet(&u, d.attr(id, "media") orelse "", 0) orelse return;
        try p.order.append(p.arena.allocator(), slot);
    }

    fn addSheet(p: *Page, u: *const Url, media: []const u8, depth: u8) !?usize {
        if (p.sheets.items.len >= limits.max_sheets) return null;
        const a = p.arena.allocator();
        const slot = p.sheets.items.len;
        const at = try a.create(Url);
        at.* = u.*;
        try p.sheets.append(a, .{ .base = at, .media = media, .depth = depth });
        _ = try p.want(.sheet, u, slot);
        return slot;
    }

    fn picture(p: *Page, id: dom.NodeId) !void {
        const d = &p.doc;
        if (d.get(id).tag == .input and !std.ascii.eqlIgnoreCase(d.attr(id, "type") orelse "", "image")) return;
        // `srcset` is passed over: `src` is the picture every browser can fall back to. Pages
        // that load pictures by script keep the address in `data-src`.
        var src = d.attr(id, "src") orelse "";
        // Pages that load pictures by script put a stand-in here: a clear or grey dot.
        const other = d.attr(id, "data-src") orelse d.attr(id, "data-srcset");
        if (src.len == 0 or data_url.is(src) and other != null) src = d.attr(id, "data-src") orelse firstOfSrcset(d.attr(id, "srcset") orelse d.attr(id, "data-srcset") orelse "");
        if (src.len == 0) return;
        if (data_url.is(src)) {
            if (try p.dataPicture(src)) try p.node_images.put(p.arena.allocator(), id, src);
            return;
        }
        const u = try p.resolve(src, &p.base) orelse return;
        const key = try p.wantImage(&u) orelse return;
        try p.node_images.put(p.arena.allocator(), id, key);
    }

    /// Take in a picture written into the page. False when there is no room for it.
    fn dataPicture(p: *Page, src: []const u8) !bool {
        if (p.images.contains(src)) return true;
        if (p.images.count() >= limits.max_images) return false;
        const key = try p.arena.allocator().dupe(u8, src);
        try p.images.put(p.arena.allocator(), key, null);
        const bytes = try data_url.read(p.gpa, src) orelse return true;
        defer p.gpa.free(bytes);
        const img = decode.decode(p.gpa, bytes) catch return true;
        p.images.getPtr(src).?.* = img;
        return true;
    }

    fn firstOfSrcset(s: []const u8) []const u8 {
        var it = std.mem.tokenizeAny(u8, s, " \t\n,");
        return it.next() orelse "";
    }

    fn wantImage(p: *Page, u: *const Url) !?[]const u8 {
        const a = p.arena.allocator();
        const s = try u.requestString(a);
        if (p.images.getKey(s)) |k| return k;
        if (p.images.count() >= limits.max_images) return null;
        try p.images.put(a, s, null);
        try p.wants.append(a, .{ .kind = .image, .url = s });
        return s;
    }

    /// Hand over a style sheet, or null when it could not be had.
    pub fn giveSheet(p: *Page, slot: usize, bytes: ?[]const u8, content_type: ?[]const u8) !void {
        const s = &p.sheets.items[slot];
        s.text = "";
        const b = bytes orelse return;
        // As every browser does, refuse a sheet the server says is something else.
        if (content_type) |c| if (c.len > 0 and std.ascii.findIgnoreCase(c, "text/css") == null) return;
        p.css_bytes += b.len;
        if (p.css_bytes > limits.max_css) return;
        const d = try charset.decodeText(p.gpa, b, content_type, p.encoding);
        defer p.gpa.free(d.text);
        s.text = try p.arena.allocator().dupe(u8, d.text);
    }

    /// Hand over a decoded picture, which the page now owns.
    pub fn giveImage(p: *Page, url: []const u8, img: ?image.Image) void {
        var x = img orelse return;
        if (p.images.getPtr(url)) |slot| if (slot.* == null) {
            slot.* = x;
            return;
        };
        x.deinit(p.gpa);
    }

    // ---- fonts ------------------------------------------------------------------------------------

    /// Hand over a font file, or null when it could not be had.
    pub fn giveFont(p: *Page, url: []const u8, bytes: ?[]const u8) !void {
        const x = p.files.getPtr(url) orelse return;
        if (x.bytes != null) return;
        x.failed = true;
        const b = bytes orelse return;
        if (p.file_bytes + b.len > limits.max_font_bytes) return;
        x.weights = webfont.weights(p.gpa, b) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        x.bytes = try p.gpa.dupe(u8, b);
        x.failed = false;
        p.file_bytes += b.len;
    }

    fn chooser(p: *Page) css.Chooser {
        return .{ .ctx = p, .pick = pickFont, .units = unitsOfFont };
    }

    fn unitsOfFont(ctx: *anyopaque, id: text.FontId) ?text.Units {
        const p: *Page = @ptrCast(@alignCast(ctx));
        if (!text.isOwn(id)) return null;
        const g = p.font_units.getOrPut(p.arena.allocator(), id) catch return null;
        if (!g.found_existing) g.value_ptr.* = text.unitsIn(p.fonts, id);
        return g.value_ptr.*;
    }

    fn pickFont(ctx: *anyopaque, families: []const []const u8, weight: u16, italic: bool) text.FontId {
        const p: *Page = @ptrCast(@alignCast(ctx));
        const base = text.fontId(text.familyOf(families), weight >= 600, italic);
        if (p.font_faces.len == 0) return base;
        const key: Pick = .{ .families = @intFromPtr(families.ptr), .count = families.len, .weight = weight, .italic = italic };
        if (p.picked.get(key)) |id| return id;
        const id = p.pickNew(families, weight, italic, base) catch base;
        p.picked.put(p.view.allocator(), key, id) catch {};
        return id;
    }

    fn pickNew(p: *Page, families: []const []const u8, weight: u16, italic: bool, base: text.FontId) !text.FontId {
        const v = p.view.allocator();
        var parts: std.ArrayList(text.Part) = .empty;
        for (families[0..@min(families.len, 12)]) |name| {
            // The faces nearest to what is asked, which may share the characters out among them.
            var best: f32 = std.math.inf(f32);
            for (p.font_faces) |*x| if (std.mem.eql(u8, x.family, name)) {
                best = @min(best, distance(x, weight, italic));
            };
            if (best == std.math.inf(f32)) {
                if (text.isBundled(name)) break;
                continue;
            }
            var i = p.font_faces.len;
            // Of two for the same character the later one counts.
            while (i > 0) {
                i -= 1;
                const x = &p.font_faces[i];
                if (!std.mem.eql(u8, x.family, name) or distance(x, weight, italic) != best or !p.needs(x.ranges)) continue;
                const file = try p.fontFile(x.url orelse continue) orelse continue;
                if (try p.instance(file, weight)) |id| try parts.append(v, .{ .font = id, .ranges = x.ranges });
            }
        }
        if (parts.items.len == 0) return base;
        const id = try p.fonts.choose(parts.items, base);
        errdefer p.fonts.unchoose(id);
        try p.choices.append(p.arena.allocator(), id);
        return id;
    }

    fn forgetChoices(p: *Page) void {
        for (p.choices.items) |id| p.fonts.unchoose(id);
        p.choices.clearRetainingCapacity();
        p.picked = .empty;
    }

    /// How far a face is from a weight and style, by the order the standard tries them in
    /// (CSS Fonts 4, section 5.2).
    fn distance(x: *const sheet.Rules.FontFace, weight: u16, italic: bool) f32 {
        const w: f32 = @floatFromInt(weight);
        const lo = x.weight[0];
        const hi = x.weight[1];
        const wrong: f32 = if (x.italic != italic) 10_000 else 0;
        if (w >= lo and w <= hi) return wrong;
        if (w >= 400 and w <= 500) return wrong + (if (lo > w and lo <= 500) lo - w else if (hi < w) 1000 + w - hi else 2000 + lo - w);
        if (w < 400) return wrong + (if (hi < w) w - hi else 1000 + lo - w);
        return wrong + (if (lo > w) lo - w else 1000 + w - hi);
    }

    /// Whether the page has any character a face is for.
    fn needs(p: *Page, ranges: []const text.Range) bool {
        if (ranges.len == 0) return true;
        for (ranges) |r| for (r[0]..@as(usize, r[1]) + 1) |c| {
            if (c < p.used.bit_length and p.used.isSet(c)) return true;
        };
        return false;
    }

    /// Note which characters are in the text, those browsers and sheets add included.
    fn noteCharacters(p: *Page) !void {
        p.used = try .initEmpty(p.arena.allocator(), 0x30000);
        p.used.setRangeValue(.{ .start = 0x20, .end = 0x7f }, true);
        for ([_]u21{ 0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2026 }) |c| p.used.set(c);
        for (p.doc.nodes.items) |*n| if (n.kind == .text) {
            var it = std.unicode.Utf8View.initUnchecked(n.data).iterator();
            while (it.i < n.data.len) {
                const len = std.unicode.utf8ByteSequenceLength(n.data[it.i]) catch break;
                if (it.i + len > n.data.len) break;
                const c = it.nextCodepoint() orelse break;
                if (c < p.used.bit_length) p.used.set(c);
            }
        };
    }

    /// The place of a font file that is here; asked for when it is not. `url` is absolute.
    fn fontFile(p: *Page, url: []const u8) !?usize {
        const a = p.arena.allocator();
        if (p.files.getIndex(url)) |i| return if (p.files.values()[i].bytes != null) i else null;
        if (p.files.count() >= limits.max_fonts) return null;
        const key = try a.dupe(u8, url);
        try p.files.put(a, key, .{});
        if (data_url.is(key)) {
            const bytes = try data_url.read(p.gpa, key);
            defer if (bytes) |b| p.gpa.free(b);
            try p.giveFont(key, bytes);
            return if (p.files.get(key).?.bytes != null) p.files.getIndex(key) else null;
        }
        try p.wants.append(a, .{ .kind = .font, .url = key });
        return null;
    }

    fn instance(p: *Page, file: usize, weight: u16) !?text.FontId {
        const x = &p.files.values()[file];
        const w: u16 = if (x.weights) |r| @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(weight)), r[0], r[1])) else 0;
        const g = try p.instances.getOrPut(p.arena.allocator(), .{ .file = file, .weight = w });
        if (g.found_existing) return g.value_ptr.*;
        g.value_ptr.* = null;
        if (p.instances.count() > limits.max_font_instances) return null;
        const ttf = webfont.convert(p.gpa, x.bytes.?, @floatFromInt(w)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                x.failed = true;
                return null;
            },
        };
        const id = p.fonts.add(ttf) catch {
            p.gpa.free(ttf);
            x.failed = true;
            return null;
        };
        g.value_ptr.* = id;
        return id;
    }

    fn imageOf(p: *const Page, node: dom.NodeId) ?*const image.Image {
        const key = p.node_images.get(node) orelse return null;
        const slot = p.images.getPtr(key) orelse return null;
        return if (slot.*) |*x| x else null;
    }

    fn imageSize(ctx: *const anyopaque, node: dom.NodeId) ?[2]f32 {
        const p: *const Page = @ptrCast(@alignCast(ctx));
        const i = p.imageOf(node) orelse return null;
        return i.size();
    }

    fn pictureByNode(ctx: *anyopaque, node: dom.NodeId) ?*const image.Image {
        const p: *const Page = @ptrCast(@alignCast(ctx));
        return p.imageOf(node);
    }

    fn pictureByUrl(ctx: *anyopaque, u: []const u8) ?*const image.Image {
        const p: *Page = @ptrCast(@alignCast(ctx));
        const slot = p.images.getPtr(u) orelse blk: {
            // Named in a `style` attribute, as written there.
            var buf: [8192]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const full = (p.resolve(u, &p.base) catch return null) orelse return null;
            break :blk p.images.getPtr(full.requestString(fba.allocator()) catch return null) orelse return null;
        };
        return if (slot.*) |*x| x else null;
    }

    pub fn pictures(p: *Page) render.Pictures {
        return .{ .ctx = p, .by_node = pictureByNode, .by_url = pictureByUrl };
    }

    // ---- style and layout ------------------------------------------------------------------------

    fn addRules(p: *Page, rules: *sheet.Rules, slot: usize, layer: u16) !void {
        const s = p.sheets.items[slot];
        const body = s.text orelse return;
        if (s.media.len > 0 and !try sheet.mediaText(p.view.allocator(), s.media, rules.env)) return;
        // Imports go before the sheet's own rules.
        for (try p.importsOf(slot, rules.env)) |i| {
            var under = layer;
            if (i.layer_anon) {
                under = @intCast(@min(rules.layers.items.len, 999));
                try rules.layers.append(rules.arena, try std.fmt.allocPrint(rules.arena, "(import {d})", .{i.slot}));
            }
            try p.addRules(rules, i.slot, under);
        }
        p.css_read += body.len;
        const first = rules.list.items.len;
        const first_face = rules.font_faces.items.len;
        try rules.add(body, layer, p.doc.quirks == .quirks);
        for (rules.font_faces.items[first_face..]) |*x| if (x.url) |u| {
            if (!data_url.is(u)) x.url = try p.absolute(u, s.base);
        };
        // Pictures named in the sheet are relative to the sheet.
        for (rules.list.items[first..]) |*r| for (r.decls) |*d| {
            if (d.kind != .value) continue;
            switch (d.value) {
                .image => |x| @constCast(d).value = .{ .image = try p.absoluteImage(x, s.base) },
                .list => |l| for (l) |*x| if (x.* == .image) {
                    @constCast(x).* = .{ .image = try p.absoluteImage(x.image, s.base) };
                },
                else => {},
            }
        };
    }

    /// How much there is to read for the sheet at `slot`, with what it imports.
    fn lengthOf(p: *Page, slot: usize, env: sheet.Env) !usize {
        var n = (p.sheets.items[slot].text orelse return 0).len;
        for (try p.importsOf(slot, env)) |i| n += try p.lengthOf(i.slot, env);
        return n;
    }

    /// The sheets that the one at `slot`, which is here, imports. They are asked for the first time.
    fn importsOf(p: *Page, slot: usize, env: sheet.Env) ![]const Sheet.Import {
        const s = p.sheets.items[slot];
        if (s.imports_known) return s.imports;
        var found: std.ArrayList(Sheet.Import) = .empty;
        if (s.depth < 5 and std.ascii.findIgnoreCase(s.text.?, "@import") != null) {
            var arena: std.heap.ArenaAllocator = .init(p.gpa);
            defer arena.deinit();
            var probe = sheet.Rules.init(arena.allocator(), p.gpa, env);
            defer probe.deinit();
            try probe.add(s.text.?, sheet.unlayered, false);
            for (probe.imports.items) |i| {
                const u = try p.resolve(i.url, s.base) orelse continue;
                const n = try p.addSheet(&u, "", s.depth + 1) orelse break;
                try found.append(p.arena.allocator(), .{ .slot = n, .layer_anon = i.layer != sheet.unlayered });
            }
        }
        p.sheets.items[slot].imports = found.items;
        p.sheets.items[slot].imports_known = true;
        return found.items;
    }

    /// Whether the sheet at `slot`, or one it imports, is still to come.
    pub fn awaitsSheet(p: *Page, slot: usize, o: Options) !bool {
        const s = p.sheets.items[slot];
        if (s.text == null) return true;
        const env = envOf(o);
        if (s.media.len > 0) {
            var arena: std.heap.ArenaAllocator = .init(p.gpa);
            defer arena.deinit();
            if (!try sheet.mediaText(arena.allocator(), s.media, env)) return false;
        }
        for (try p.importsOf(slot, env)) |i| if (try p.awaitsSheet(i.slot, o)) return true;
        return false;
    }

    fn envOf(o: Options) sheet.Env {
        return .{ .width = o.width, .height = o.height, .dark = o.dark, .density = o.density };
    }

    fn absoluteImage(p: *Page, x: props.Image, base: *const Url) !props.Image {
        if (x != .url or data_url.is(x.url)) return x;
        return if (try p.absolute(x.url, base)) |u| .{ .url = u } else .none;
    }

    fn absolute(p: *Page, href: []const u8, base: *const Url) !?[]const u8 {
        const u = try p.resolveIn(p.view.allocator(), href, base) orelse return null;
        return try u.requestString(p.view.allocator());
    }

    /// Style and lay out the page for a window, with whatever sheets and pictures are here.
    pub fn layout(p: *Page, o: Options) !void {
        p.options = o;
        p.display = .{};
        try p.layoutOnce(o.dark and p.declares_dark);
        p.invert = false;
        if (!o.dark or !o.invert or p.isDark()) return;
        p.invert = true;
    }

    fn layoutOnce(p: *Page, ua_dark: bool) !void {
        p.forgetChoices();
        p.css_read = 0;
        _ = p.view.reset(.retain_capacity);
        const v = p.view.allocator();
        const o = p.options;
        var dark = ua_dark;
        var rules = sheet.Rules.init(v, p.gpa, envOf(o));
        defer rules.deinit();
        try p.addAll(&rules, p.order.items);
        const scopes = try p.scopesOf(rules.env);
        p.font_faces = rules.font_faces.items;
        if (p.font_faces.len > 0 and p.used.bit_length == 0) try p.noteCharacters();
        // Styles that go by a container's size need a layout to know it. No container is sized by
        // what it holds, so each round settles one more level of containers within containers.
        var sizes: css.Sizes = .empty;
        defer sizes.deinit(p.gpa);
        p.unsettled = false;
        p.odd_query = rules.odd_query;
        var by_size = rules.uses_container or rules.uses_container_units;
        for (scopes) |s| {
            p.odd_query = p.odd_query or s.rules.odd_query;
            by_size = by_size or s.rules.uses_container or s.rules.uses_container_units;
        }
        var round: usize = 0;
        while (true) : (round += 1) {
            dark = ua_dark or (o.dark and rules.dark_scheme);
            const styles = try css.compute(v, p.gpa, &p.doc, &rules, scopes, dark, p.chooser(), &sizes);
            p.styles = styles;
            p.tree = try box.build(v, &p.doc, &styles, .{ .ctx = p, .size = imageSize });
            _ = try flow.run(&p.tree, p.gpa, &p.doc, p.fonts, .{ .width = o.width, .height = o.height, .images = .{ .ctx = p, .size = imageSize } });
            if (!by_size and !styles.container_units) break;
            if (!try p.measureContainers(&sizes)) break;
            if (round + 1 == limits.max_rounds) {
                p.unsettled = true;
                break;
            }
        }
        try p.backgroundImages(&p.styles);
        p.display = try list.build(v, p.gpa, &p.tree, &p.doc, p.fonts, o.width, dark);
        p.display.doc = &p.doc;
        p.display.styles = &p.styles;
    }

    /// The rules of the shadow trees that have sheets. Trees with the same sheets, as the
    /// instances of a component have, share them.
    fn scopesOf(p: *Page, env: sheet.Env) ![]const css.Scope {
        const v = p.view.allocator();
        var out: std.ArrayList(css.Scope) = .empty;
        const Made = struct { slots: []const usize, rules: *const sheet.Rules };
        var made: std.AutoHashMapUnmanaged(u64, Made) = .empty;
        const all = p.inner.items;
        var slots: std.ArrayList(usize) = try .initCapacity(v, all.len);
        var read: usize = 0;
        var i: usize = 0;
        while (i < all.len) {
            const first = i;
            var h = std.hash.Wyhash.init(0);
            while (i < all.len and all[i].root == all[first].root) : (i += 1) {
                h.update(std.mem.asBytes(&all[i].slot));
                try slots.append(v, all[i].slot);
            }
            const own = slots.items[first..i];
            const g = try made.getOrPut(v, h.final());
            const rules = if (g.found_existing and std.mem.eql(usize, g.value_ptr.slots, own)) g.value_ptr.rules else blk: {
                const r = try v.create(sheet.Rules);
                r.* = sheet.Rules.init(v, v, env);
                for (own) |s| read += try p.lengthOf(s, env);
                if (read <= limits.max_scoped_css) try p.addAll(r, own);
                g.value_ptr.* = .{ .slots = own, .rules = r };
                break :blk r;
            };
            try out.append(v, .{ .root = all[first].root, .rules = rules });
        }
        return out.items;
    }

    /// Of a sheet that is there many times the first place counts, for the order of layers, and the last.
    fn addAll(p: *Page, rules: *sheet.Rules, slots: []const usize) !void {
        const a = p.view.allocator();
        var places: std.AutoHashMapUnmanaged(usize, [2]usize) = .empty;
        for (slots, 0..) |s, i| {
            const g = try places.getOrPut(a, s);
            g.value_ptr.* = .{ if (g.found_existing) g.value_ptr[0] else i, i };
        }
        for (slots, 0..) |s, i| {
            const at = places.get(s).?;
            if (i == at[0] or i == at[1]) try p.addRules(rules, s, sheet.unlayered);
        }
    }


    /// Note the content box of every container. True when one is not what the styles went by.
    fn measureContainers(p: *Page, sizes: *css.Sizes) !bool {
        var changed = false;
        for (p.tree.boxes.items) |*b| {
            if (b.node == dom.none or b.anonymous or b.pseudo or b.kind == .text or b.style.container == .none) continue;
            const now = [2]f32{
                @max(0, b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3]),
                @max(0, b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2]),
            };
            const g = try sizes.getOrPut(p.gpa, b.node);
            const same = g.found_existing and @abs(g.value_ptr[0] - now[0]) < 0.01 and
                (b.style.container == .width or @abs(g.value_ptr[1] - now[1]) < 0.01);
            if (same) continue;
            g.value_ptr.* = now;
            changed = true;
        }
        return changed;
    }

    /// Ask for the background pictures of the elements on the page, not of every rule.
    fn backgroundImages(p: *Page, styles: *const css.Styles) !void {
        for (styles.of) |s_| if (s_) |s| {
            for ([_][]const css.Layer{ s.background_layers, s.masks }) |layers| for (layers) |l| {
                if (l.image != .url or p.images.contains(l.image.url)) continue;
                if (data_url.is(l.image.url)) {
                    _ = try p.dataPicture(l.image.url);
                    continue;
                }
                const u = try p.resolve(l.image.url, &p.base) orelse continue;
                _ = try p.wantImage(&u);
            };
        };
    }

    /// Whether what the page painted is dark already: its background, or its text when it
    /// painted none.
    pub fn isDark(p: *const Page) bool {
        if (p.display.canvas.a > 128) return p.display.canvas.luminance() < 0.2;
        const root = p.tree.get(p.tree.root).first;
        if (root == box.none) return false;
        return p.tree.get(root).style.color.luminance() > 0.4;
    }

    /// The nearest link around `node`, resolved; null when there is none or it is refused.
    pub fn linkAt(p: *Page, node: dom.NodeId) !?Link {
        var n = node;
        while (n != dom.none) : (n = if (n < p.styles.of.len) p.styles.flat.parent(n) else p.doc.get(n).parent) {
            if (!p.doc.isHtml(n, .a) and !p.doc.isHtml(n, .area)) continue;
            const href = p.doc.attr(n, "href") orelse continue;
            const u = url_mod.parse(p.arena.allocator(), href, &p.base) catch return .{ .node = n, .url = null, .written = href };
            return .{ .node = n, .url = if (p.allowed(&u)) u else null, .written = href };
        }
        return null;
    }

    pub const Link = struct { node: dom.NodeId, url: ?Url, written: []const u8 };

    /// Vertical place of the element a fragment names, in CSS pixels.
    pub fn anchor(p: *Page, fragment: []const u8) ?f32 {
        const name = url_mod.percentDecode(p.view.allocator(), fragment) catch return null;
        const id = p.named(name);
        if (id != dom.none) return p.topOf(id);
        return if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "top")) 0 else null;
    }

    /// The element that a fragment, decoded, points at.
    pub fn named(p: *const Page, name: []const u8) dom.NodeId {
        if (name.len == 0) return dom.none;
        // Not what is in a template or a shadow tree.
        var id = p.doc.nextInTree(dom.Document.root, dom.Document.root);
        while (id != dom.none) : (id = p.doc.nextInTree(id, dom.Document.root)) {
            if (p.doc.get(id).kind != .element) continue;
            if (p.doc.attr(id, "id")) |v| if (std.mem.eql(u8, v, name)) return id;
            if (p.doc.get(id).tag == .a) if (p.doc.attr(id, "name")) |v| if (std.mem.eql(u8, v, name)) return id;
        }
        return dom.none;
    }

    fn topOf(p: *Page, node: dom.NodeId) ?f32 {
        // The first thing drawn for the element or anything after it.
        var n = node;
        var steps: usize = 0;
        while (n != dom.none and steps < 2000) : (steps += 1) {
            for (p.tree.boxes.items, 0..) |*b, i| if (b.node == n and b.kind != .text and b.kind != .@"inline" and b.laid_out) return p.pageTop(@intCast(i));
            for (p.display.items) |*i| if (i.node == n and i.kind == .text) return i.rect.y;
            n = p.doc.nextInTree(n, dom.Document.root);
        }
        return null;
    }

    fn pageTop(p: *const Page, id: box.BoxId) f32 {
        var y: f32 = 0;
        var at = id;
        while (at != box.none) {
            y += p.tree.get(at).y;
            at = p.tree.get(at).parent;
            while (at != box.none and p.tree.get(at).kind == .@"inline") at = p.tree.get(at).parent;
        }
        return y;
    }
};

fn collapseSpace(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\n\x0c\r");
    while (it.next()) |w| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, w);
        if (out.items.len > 1000) break;
    }
    return out.items;
}
