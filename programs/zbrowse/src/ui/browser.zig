//! The browser itself: one page at a time, its history, and the bar above it. It draws into
//! whatever surface it is given and is told of events, so the same code runs in a window and
//! headless.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zwin = @import("zwin");
const core = @import("zbrowse_core");
const loader_mod = @import("../net/loader.zig");
const fetch = @import("../net/fetch.zig");
const pages = @import("pages.zig");
const Field = @import("field.zig").Field;
const textindex = @import("textindex.zig");
const onBigStack = @import("../bigstack.zig").run;
const Loader = loader_mod.Loader;
const Page = core.page.Page;
const Color = core.values.Color;
const url_mod = core.url;
const render = core.render;
const sym = zwin.sym;

pub const bar_height: f32 = 44;
const strip_height: f32 = 30;
const status_height: f32 = 24;

const Entry = struct {
    url: []const u8,
    title: []const u8 = "",
    scroll: f32 = 0,
    /// Typed or picked by the user, so it may be on the local network.
    trusted: bool = false,
};

const Security = enum { internal, secure, insecure, local };

const Theme = struct {
    bar: u24,
    line: u24,
    field: u24,
    text: u24,
    dim: u24,
    accent: u24,
    danger: u24,
    button: u24,

    const light: Theme = .{ .bar = 0xf3f3f6, .line = 0xd6d6de, .field = 0xffffff, .text = 0x202026, .dim = 0x757581, .accent = 0x0b57d0, .danger = 0xb3261e, .button = 0xe2e2e9 };
    const dark: Theme = .{ .bar = 0x2a2931, .line = 0x44424e, .field = 0x1c1b22, .text = 0xededf2, .dim = 0x9d9caa, .accent = 0x8ab4f8, .danger = 0xf2908a, .button = 0x3d3b47 };
};

/// Parts of the bar the mouse can hit.
const Target = enum { none, back, forward, reload, address, shade, find_prev, find_next, find_close, find_field };

pub const Browser = struct {
    gpa: Allocator,
    fonts: *core.text.Fonts,
    loader: *Loader,
    renderer: render.Renderer,
    window: ?zwin.Window = null,

    width: f32 = 1024,
    height: f32 = 720,
    scale: f32 = 1,
    zoom: f32 = 1,
    dark: bool = false,
    /// `dark` was asked for here, and no longer goes by the system.
    shade_chosen: bool = false,

    history: std.ArrayList(Entry) = .empty,
    at: usize = 0,
    page: ?*Page = null,
    security: Security = .internal,
    /// Number of the newest navigation; results of older ones are dropped.
    page_id: u64 = 0,
    /// The page on screen belongs to this navigation.
    shown_id: u64 = 0,
    loading: bool = false,
    pending: ?Entry = null,
    /// Where in the history the pending page goes: a new entry, or an old one.
    pending_at: ?usize = null,
    needs_layout: bool = false,
    fragment: ?[]const u8 = null,

    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    offsets: render.ScrollOffsets = .empty,
    dragging_bar: bool = false,

    address: Field = .{},
    finding: bool = false,
    find: Field = .{},
    index: ?textindex.Index = null,
    matches: []const [2]u32 = &.{},
    match: usize = 0,
    selection: ?[2]u32 = null,
    selecting: bool = false,
    /// Where the drag that selects started, in the page's text.
    select_from: u32 = 0,
    pressed_link: ?core.dom.NodeId = null,
    press_at: [2]f32 = .{ 0, 0 },

    pointer: [2]f32 = .{ -1, -1 },
    hover: Target = .none,
    status: std.ArrayList(u8) = .empty,
    /// A message that stays until the next click.
    notice: std.ArrayList(u8) = .empty,
    script_notice: bool = false,

    pub fn init(gpa: Allocator, fonts: *core.text.Fonts, loader: *Loader) !*Browser {
        const b = try gpa.create(Browser);
        b.* = .{ .gpa = gpa, .fonts = fonts, .loader = loader, .renderer = .{ .gpa = gpa, .fonts = fonts } };
        return b;
    }

    pub fn deinit(b: *Browser) void {
        const gpa = b.gpa;
        b.dropPage();
        for (b.history.items) |e| b.freeEntry(e);
        b.history.deinit(gpa);
        if (b.pending) |e| b.freeEntry(e);
        if (b.fragment) |f| gpa.free(f);
        b.offsets.deinit(gpa);
        b.address.deinit(gpa);
        b.find.deinit(gpa);
        b.status.deinit(gpa);
        b.notice.deinit(gpa);
        b.renderer.deinit();
        gpa.destroy(b);
    }

    fn freeEntry(b: *Browser, e: Entry) void {
        b.gpa.free(e.url);
        b.gpa.free(e.title);
    }

    fn dropPage(b: *Browser) void {
        b.clearIndex();
        b.renderer.scaled.clear(b.gpa);
        b.renderer.pictures = null;
        if (b.page) |p| p.deinit();
        b.page = null;
        b.offsets.clearRetainingCapacity();
    }

    fn clearIndex(b: *Browser) void {
        if (b.index) |*x| x.deinit(b.gpa);
        b.index = null;
        b.gpa.free(b.matches);
        b.matches = &.{};
        b.selection = null;
        b.selecting = false;
    }

    // ---- going places --------------------------------------------------------------------------

    /// Open what was typed: an address, with https assumed when no scheme is given.
    pub fn openTyped(b: *Browser, typed_in: []const u8) !void {
        const typed = std.mem.trim(u8, typed_in, " \t\n\r");
        if (typed.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(b.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (std.ascii.eqlIgnoreCase(typed, "about:home") or std.ascii.eqlIgnoreCase(typed, "about:blank")) return b.openHome();
        // `localhost:8080` and `example.org:81/x` have a port where a scheme would be.
        const colon = std.mem.indexOfScalar(u8, typed, ':');
        const has_scheme = if (colon) |c| (std.mem.startsWith(u8, typed[c + 1 ..], "//") or !(c + 1 < typed.len and std.ascii.isDigit(typed[c + 1]))) else false;
        const text = if (has_scheme) typed else try std.fmt.allocPrint(a, "https://{s}", .{typed});
        const u = url_mod.parse(a, text, null) catch return b.showProblem("That is not an address", "zbrowse opens web addresses such as example.org. It has no search.", typed, null);
        if (!u.isHttp()) return b.showProblem("zbrowse does not open this", "Only http and https addresses are opened.", typed, null);
        // Names without a dot are machines on the local network, which rarely have
        // certificates.
        var v = u;
        v.username = "";
        v.password = "";
        try b.go(try v.toString(a), true, null, false);
    }

    pub fn openHome(b: *Browser) !void {
        b.cancel();
        try b.push(.{ .url = try b.gpa.dupe(u8, ""), .title = try b.gpa.dupe(u8, "zbrowse") }, null);
        try b.showOwn(pages.home, "https://about.invalid/", .internal);
        b.address.focused = true;
    }

    /// Start loading. `at` is a place in the history to return to.
    fn go(b: *Browser, address: []const u8, trusted: bool, at: ?usize, again: bool) !void {
        b.cancel();
        b.page_id += 1;
        b.loader.leave(b.page_id);
        b.pending = .{ .url = try b.gpa.dupe(u8, address), .title = try b.gpa.dupe(u8, ""), .trusted = trusted, .scroll = if (at) |i| b.history.items[i].scroll else 0 };
        b.pending_at = at;
        b.loading = true;
        b.notice.clearRetainingCapacity();
        try b.address.set(b.gpa, address);
        b.address.focused = false;
        try b.loader.submit(.{ .page = b.page_id, .kind = .document, .url = address, .trusted = trusted, .reload = again });
        b.redraw();
    }

    fn cancel(b: *Browser) void {
        if (b.pending) |e| b.freeEntry(e);
        b.pending = null;
        b.pending_at = null;
        b.loading = false;
    }

    fn push(b: *Browser, e: Entry, at: ?usize) !void {
        if (at) |i| {
            b.freeEntry(b.history.items[i]);
            b.history.items[i] = e;
            b.at = i;
            return;
        }
        if (b.history.items.len > 0) {
            while (b.history.items.len > b.at + 1) b.freeEntry(b.history.pop().?);
        }
        try b.history.append(b.gpa, e);
        b.at = b.history.items.len - 1;
    }

    fn remember(b: *Browser) void {
        if (b.history.items.len > 0) b.history.items[b.at].scroll = b.scroll_y;
    }

    pub fn goBack(b: *Browser) !void {
        if (b.at == 0) return;
        b.remember();
        try b.travel(b.at - 1);
    }

    pub fn goForward(b: *Browser) !void {
        if (b.at + 1 >= b.history.items.len) return;
        b.remember();
        try b.travel(b.at + 1);
    }

    fn travel(b: *Browser, i: usize) !void {
        const e = b.history.items[i];
        if (e.url.len == 0) {
            b.cancel();
            b.at = i;
            return b.showOwn(pages.home, "https://about.invalid/", .internal);
        }
        try b.go(e.url, e.trusted, i, false);
    }

    pub fn reload(b: *Browser) !void {
        if (b.loading) return b.stop();
        if (b.history.items.len == 0 or b.history.items[b.at].url.len == 0) return;
        b.remember();
        const e = b.history.items[b.at];
        try b.go(e.url, e.trusted, b.at, true);
    }

    fn stop(b: *Browser) void {
        b.page_id += 1;
        b.loader.leave(b.page_id);
        b.shown_id = 0;
        b.cancel();
        b.showAddress() catch {};
        b.redraw();
    }

    fn showAddress(b: *Browser) !void {
        const u = if (b.history.items.len > 0) b.history.items[b.at].url else "";
        try b.address.set(b.gpa, u);
    }

    // ---- results ---------------------------------------------------------------------------------

    /// Collect finished loads. True when something changed.
    pub fn pump(b: *Browser) !bool {
        var any = false;
        while (b.loader.next()) |d| {
            defer b.loader.release(d);
            any = true;
            if (d.job.kind == .document) {
                if (d.job.page == b.page_id and b.loading) try b.arrived(d);
                continue;
            }
            if (d.job.page != b.shown_id) continue;
            const p = b.page orelse continue;
            switch (d.job.kind) {
                .sheet => {
                    const ok = if (d.result == .ok and d.result.ok.status == 200) d.result.ok else null;
                    try p.giveSheet(d.job.slot, if (ok) |o| o.body else null, if (ok) |o| o.content_type else null);
                    b.needs_layout = true;
                },
                .image => {
                    p.giveImage(d.job.url, d.picture);
                    if (d.picture != null) b.needs_layout = true;
                    d.picture = null;
                },
                .font => {
                    try p.giveFont(d.job.url, if (d.result == .ok and d.result.ok.status == 200) d.result.ok.body else null);
                    b.needs_layout = true;
                },
                .document => unreachable,
                // Only scripts ask for these, and the window runs none.
                .script, .data => {},
            }
        }
        if (b.needs_layout) try b.layout();
        if (any) b.redraw();
        return any;
    }

    fn arrived(b: *Browser, d: *loader_mod.Done) !void {
        const e = b.pending.?;
        const at = b.pending_at;
        b.pending = null;
        b.pending_at = null;
        b.loading = false;
        b.remember();
        const scroll = e.scroll;
        const ok = switch (d.result) {
            .failed => |f| {
                try b.push(e, at);
                const https = std.mem.startsWith(u8, e.url, "https://");
                var plain: ?[]u8 = null;
                defer if (plain) |x| b.gpa.free(x);
                // Only for a site that does not answer on https. After a failed certificate check
                // the offer would lead into the arms of whoever caused it.
                if (https and e.trusted and (f == .refused_connection or f == .timeout)) plain = try std.fmt.allocPrint(b.gpa, "http://{s}", .{e.url[8..]});
                return b.showProblemHere("This page could not be opened", f.text(), e.url, plain);
            },
            .ok => |o| o,
        };
        // The history keeps the address the page ended up at.
        b.gpa.free(e.url);
        var here = e;
        here.url = try b.gpa.dupe(u8, ok.url);
        try b.push(here, at);
        try b.showAddress();
        b.security = if (ok.local) .local else if (std.mem.startsWith(u8, ok.url, "https:")) .secure else .insecure;

        const kind = kindOf(ok);
        if (std.ascii.startsWithIgnoreCase(std.mem.trim(u8, ok.disposition, " "), "attachment") or kind == .other) {
            var buf: [256]u8 = undefined;
            const what = std.fmt.bufPrint(&buf, "It is {s}, {d} KB. zbrowse shows web pages, plain text and pictures, and does not download files.", .{ if (ok.content_type.len > 0 and ok.content_type.len < 80) ok.content_type else "a file", (ok.body.len + 1023) / 1024 }) catch "zbrowse does not download files.";
            return b.showProblemHere("This is a file, not a page", what, ok.url, null);
        }
        if (ok.status >= 400 and std.mem.trim(u8, ok.body, " \t\r\n").len == 0) {
            var buf: [100]u8 = undefined;
            return b.showProblemHere("The site has no such page", std.fmt.bufPrint(&buf, "It answered with error {d} and nothing else.", .{ok.status}) catch "", ok.url, null);
        }
        switch (kind) {
            .html => try b.show(ok.body, ok.url, ok.content_type),
            .text => {
                const decoded = try core.charset.decodeText(b.gpa, ok.body, ok.content_type, if (std.unicode.utf8ValidateSlice(ok.body)) "utf-8" else "windows-1252");
                defer b.gpa.free(decoded.text);
                const page = try pages.plain(b.gpa, ok.url, decoded.text);
                defer b.gpa.free(page);
                try b.show(page, ok.url, "text/html; charset=utf-8");
            },
            .picture => {
                const page = try pages.picture(b.gpa, ok.url);
                defer b.gpa.free(page);
                try b.show(page, ok.url, "text/html; charset=utf-8");
            },
            .other => unreachable,
        }
        b.scroll_y = scroll;
        if (std.mem.indexOfScalar(u8, ok.url, '#')) |i| if (scroll == 0) {
            if (b.fragment) |f| b.gpa.free(f);
            b.fragment = try b.gpa.dupe(u8, ok.url[i + 1 ..]);
            b.jump();
        };
        b.clampScroll();
    }

    const DocumentKind = enum { html, text, picture, other };

    fn kindOf(o: fetch.Success) DocumentKind {
        const end = std.mem.indexOfScalar(u8, o.content_type, ';') orelse o.content_type.len;
        const t = std.mem.trim(u8, o.content_type[0..end], " \t");
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(t, "text/html") or eq(t, "application/xhtml+xml")) return .html;
        if (core.decode.formatOf(o.body) != null and (t.len == 0 or std.ascii.startsWithIgnoreCase(t, "image/"))) return .picture;
        if (std.ascii.startsWithIgnoreCase(t, "text/") or eq(t, "application/json") or eq(t, "application/xml") or std.ascii.endsWithIgnoreCase(t, "+xml") or std.ascii.endsWithIgnoreCase(t, "+json") or eq(t, "application/javascript")) return .text;
        if (t.len > 0) return .other;
        // No type given: a page if it starts like one, text if it holds no NUL.
        const head = std.mem.trimStart(u8, o.body[0..@min(o.body.len, 512)], " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(head, "<!doctype") or std.ascii.startsWithIgnoreCase(head, "<html") or std.ascii.startsWithIgnoreCase(head, "<head") or std.ascii.startsWithIgnoreCase(head, "<!--")) return .html;
        return if (std.mem.indexOfScalar(u8, head, 0) == null) .text else .other;
    }

    /// Put an error in the history and on screen.
    fn showProblem(b: *Browser, title: []const u8, why: []const u8, address: []const u8, plain: ?[]const u8) !void {
        b.cancel();
        b.remember();
        try b.push(.{ .url = try b.gpa.dupe(u8, ""), .title = try b.gpa.dupe(u8, title) }, null);
        try b.showProblemHere(title, why, address, plain);
        try b.address.set(b.gpa, address);
    }

    fn showProblemHere(b: *Browser, title: []const u8, why: []const u8, address: []const u8, plain: ?[]const u8) !void {
        const page = try pages.problem(b.gpa, title, why, address, plain);
        defer b.gpa.free(page);
        try b.showOwn(page, "https://about.invalid/", .internal);
    }

    fn showOwn(b: *Browser, html: []const u8, address: []const u8, security: Security) !void {
        try b.show(html, address, "text/html; charset=utf-8");
        b.security = security;
        b.script_notice = false;
        if (security == .internal) try b.showAddress();
    }

    fn show(b: *Browser, bytes: []const u8, address: []const u8, content_type: []const u8) !void {
        const p = try onBigStack(Page.init, .{ b.gpa, b.fonts, address, bytes, @as(?[]const u8, content_type) });
        b.dropPage();
        b.page = p;
        b.shown_id = b.page_id;
        b.renderer.pictures = p.pictures();
        b.scroll_x = 0;
        b.scroll_y = 0;
        b.notice.clearRetainingCapacity();
        b.finding = false;
        if (p.unsupported_encoding) |e| {
            try b.notice.appendSlice(b.gpa, "This page is written in an encoding zbrowse cannot read yet: ");
            try b.notice.appendSlice(b.gpa, e);
        }
        if (b.history.items.len > 0) {
            const e = &b.history.items[b.at];
            const title = if (p.title.len > 0) p.title else e.url;
            const copy = try b.gpa.dupe(u8, title);
            b.gpa.free(e.title);
            e.title = copy;
            if (b.window) |w| w.setTitle(if (copy.len > 0) copy else "zbrowse");
        }
        try b.layout();
        // A page with scripts and little text is likely to be missing something.
        b.script_notice = p.has_script and b.textLength() < 600;
    }

    fn textLength(b: *const Browser) usize {
        var n: usize = 0;
        for (b.page.?.display.items) |*i| if (i.kind == .text) {
            n += i.kind.text.s.len;
        };
        return n;
    }

    fn topEdge(b: *const Browser) f32 {
        var y = bar_height;
        if (b.finding) y += strip_height;
        if (b.script_notice or b.notice.items.len > 0) y += strip_height;
        return y;
    }

    fn viewHeight(b: *const Browser) f32 {
        return @max(1, b.height - b.topEdge());
    }

    pub fn layout(b: *Browser) !void {
        const p = b.page orelse return;
        b.needs_layout = false;
        // Keep the words at the top of the window where they are when things above them change
        // size.
        const keep = b.placeAtTop();
        const query = b.matches.len > 0;
        b.clearIndex();
        try onBigStack(Page.layout, .{ p, core.page.Options{ .width = b.width / b.zoom, .height = b.viewHeight() / b.zoom, .density = b.scale * b.zoom, .dark = b.dark, .invert = b.shade_chosen } });
        for (p.takeWants()) |w| {
            const secure = std.mem.eql(u8, p.url.scheme, "https") and b.security != .internal;
            b.loader.submit(.{ .page = b.shown_id, .kind = switch (w.kind) {
                .sheet => .sheet,
                .image => .image,
                .font => .font,
            }, .slot = w.slot, .url = w.url, .trusted = b.security == .local, .secure_parent = secure }) catch {};
        }
        if (keep) |k| b.restore(k);
        if (b.fragment != null) b.jump();
        b.clampScroll();
        if (query or b.finding) try b.search(false);
    }

    const Anchor = struct { node: core.dom.NodeId, dy: f32 };

    fn placeAtTop(b: *const Browser) ?Anchor {
        const p = b.page orelse return null;
        if (b.scroll_y < 1) return null;
        for (p.display.items) |*i| {
            if (i.kind != .text or i.node == core.dom.none or i.kind.text.generated) continue;
            if (i.rect.y >= b.scroll_y) return .{ .node = i.node, .dy = i.rect.y - b.scroll_y };
        }
        return null;
    }

    fn restore(b: *Browser, k: Anchor) void {
        for (b.page.?.display.items) |*i| if (i.kind == .text and i.node == k.node) {
            b.scroll_y = i.rect.y - k.dy;
            return;
        };
    }

    fn jump(b: *Browser) void {
        const f = b.fragment orelse return;
        const p = b.page orelse return;
        if (p.anchor(f)) |y| b.scroll_y = y;
        // Pictures and sheets still to come may move it, until everything is here.
        if (b.loader.busy() <= 1) {
            b.gpa.free(f);
            b.fragment = null;
        }
        b.clampScroll();
    }

    fn clampScroll(b: *Browser) void {
        const p = b.page orelse return;
        b.scroll_y = std.math.clamp(b.scroll_y, 0, @max(0, p.display.height - b.viewHeight() / b.zoom));
        b.scroll_x = std.math.clamp(b.scroll_x, 0, @max(0, p.display.width - b.width / b.zoom));
    }

    fn redraw(b: *Browser) void {
        if (b.window) |w| w.requestFrame();
    }

    // ---- events --------------------------------------------------------------------------------------

    pub fn event(b: *Browser, w: zwin.Window, e: zwin.Event) !void {
        b.window = w;
        try b.followSystem(w);
        switch (e) {
            .resize => |r| {
                b.width = r.width;
                b.height = r.height;
                b.scale = r.scale;
                try b.layout();
                b.redraw();
            },
            .wake => _ = try b.pump(),
            .close => w.close(),
            .key => |k| if (k.pressed) {
                try b.key(w, k);
                b.redraw();
            },
            .scroll => |s| {
                b.wheel(s.x, s.y, s.dx, s.dy);
                b.pointer = .{ s.x, s.y };
                b.updateHover();
                b.redraw();
            },
            .motion => |m| try b.motion(m.x, m.y),
            .button => |x| try b.button(x.x, x.y, x.button, x.pressed, x.clicks, x.mods),
            .leave => {
                b.pointer = .{ -1, -1 };
                b.hover = .none;
                b.status.clearRetainingCapacity();
                b.redraw();
            },
            .preedit, .focus => {},
        }
    }

    fn key(b: *Browser, w: zwin.Window, k: zwin.Key) !void {
        const cmd = k.mods.shortcut();
        if (cmd) {
            switch (k.sym) {
                'l' => {
                    b.address.focused = true;
                    b.find.focused = false;
                    b.address.selectAll();
                },
                'r' => try b.reload(),
                '[', sym.left => if (b.field() == null or k.sym == '[') try b.goBack() else b.field().?.move(.home, k.mods.shift),
                ']', sym.right => if (b.field() == null or k.sym == ']') try b.goForward() else b.field().?.move(.end, k.mods.shift),
                'f' => {
                    b.finding = true;
                    b.address.focused = false;
                    b.find.focused = true;
                    b.find.selectAll();
                    b.clampScroll();
                },
                'g' => b.nextMatch(k.mods.shift),
                '=', '+' => try b.setZoom(b.zoom * 1.1),
                '-' => try b.setZoom(b.zoom / 1.1),
                '0' => try b.setZoom(1),
                'd' => try b.toggleDark(),
                'c', 'x' => {
                    if (b.field()) |f| {
                        if (f.selectedText().len > 0) w.writeClipboard(f.selectedText());
                        if (k.sym == 'x') f.deleteSelection();
                        if (f == &b.find) try b.search(true);
                    } else if (b.selectedText()) |t| w.writeClipboard(t);
                },
                'v' => if (b.field()) |f| {
                    if (try w.readClipboard(b.gpa)) |t| {
                        defer b.gpa.free(t);
                        try f.insert(b.gpa, t);
                        if (f == &b.find) try b.search(true);
                    }
                },
                'a' => if (b.field()) |f| f.selectAll() else {
                    const x = try b.textIndex();
                    b.selection = .{ 0, @intCast(x.text.items.len) };
                },
                'w', 'q' => w.close(),
                sym.backspace => if (b.field()) |f| f.delete(.home),
                sym.up => b.scrollTo(0),
                sym.down => b.scrollTo(1e9),
                else => {},
            }
            return;
        }
        if (k.sym == sym.escape) {
            if (b.finding) {
                b.finding = false;
                b.find.focused = false;
                b.gpa.free(b.matches);
                b.matches = &.{};
            } else if (b.address.focused) {
                b.address.focused = false;
                if (!b.loading) try b.showAddress();
            } else if (b.loading) b.stop();
            return;
        }
        if (b.field()) |f| return b.fieldKey(f, k);
        const screen = b.viewHeight() / b.zoom;
        switch (k.sym) {
            sym.space => b.scrollBy(if (k.mods.shift) -screen * 0.9 else screen * 0.9),
            sym.page_down => b.scrollBy(screen * 0.9),
            sym.page_up => b.scrollBy(-screen * 0.9),
            sym.down => b.scrollBy(48),
            sym.up => b.scrollBy(-48),
            sym.left => {
                b.scroll_x -= 48;
                b.clampScroll();
            },
            sym.right => {
                b.scroll_x += 48;
                b.clampScroll();
            },
            sym.home => b.scrollTo(0),
            sym.end => b.scrollTo(1e9),
            else => {},
        }
    }

    fn field(b: *Browser) ?*Field {
        if (b.address.focused) return &b.address;
        if (b.finding and b.find.focused) return &b.find;
        return null;
    }

    fn fieldKey(b: *Browser, f: *Field, k: zwin.Key) !void {
        const shift = k.mods.shift;
        const by_word = k.mods.alt;
        switch (k.sym) {
            sym.@"return", sym.kp_enter => {
                if (f == &b.address) {
                    const typed = try b.gpa.dupe(u8, f.text.items);
                    defer b.gpa.free(typed);
                    f.focused = false;
                    try b.openTyped(typed);
                } else b.nextMatch(shift);
            },
            sym.left => f.move(if (by_word) .word_left else .left, shift),
            sym.right => f.move(if (by_word) .word_right else .right, shift),
            sym.home, sym.up => f.move(.home, shift),
            sym.end, sym.down => f.move(.end, shift),
            sym.backspace, sym.delete => {
                f.delete(if (k.sym == sym.delete) .right else if (by_word) .word_left else .left);
                if (f == &b.find) try b.search(true);
            },
            else => if (k.text.len > 0 and !k.mods.ctrl) {
                try f.insert(b.gpa, k.text);
                if (f == &b.find) try b.search(true);
            },
        }
    }

    pub fn setZoom(b: *Browser, z: f32) !void {
        b.zoom = std.math.clamp(if (@abs(z - 1) < 0.04) 1 else z, 0.3, 5);
        try b.layout();
    }

    /// Take the system's shade, until the user picks one. Pages with a dark style show it; the
    /// others stay as they were made.
    fn followSystem(b: *Browser, w: zwin.Window) !void {
        if (b.shade_chosen or w.isDark() == b.dark) return;
        b.dark = !b.dark;
        try b.layout();
        b.redraw();
    }

    /// Whether what the page area shows is dark, whatever the bars are.
    fn pageDark(b: *const Browser) bool {
        return b.dark and if (b.page) |p| p.invert or p.isDark() else true;
    }

    pub fn toggleDark(b: *Browser) !void {
        b.dark = !b.dark;
        b.shade_chosen = true;
        try b.layout();
        b.redraw();
    }

    fn scrollBy(b: *Browser, dy: f32) void {
        b.scroll_y += dy;
        b.clampScroll();
    }

    fn scrollTo(b: *Browser, y: f32) void {
        b.scroll_y = y;
        b.clampScroll();
    }

    /// Scroll the innermost box under the pointer that still can, or else the page.
    fn wheel(b: *Browser, x: f32, y: f32, dx: f32, dy: f32) void {
        const p = b.page orelse return;
        if (y < b.topEdge()) return;
        var left_x = dx / b.zoom;
        var left_y = dy / b.zoom;
        if (b.itemAt(x, y, false)) |i| {
            var c = p.display.items[i].clip;
            while (c != 0) : (c = p.display.clips[c].parent) {
                const k = &p.display.clips[c];
                if (k.scroller == core.dom.none) continue;
                const slot = b.offsets.getOrPut(b.gpa, k.scroller) catch break;
                if (!slot.found_existing) slot.value_ptr.* = .{ 0, 0 };
                const max_x = if (k.scroll_x) @max(0, k.content_w - k.rect.w) else 0;
                const max_y = if (k.scroll_y) @max(0, k.content_h - k.rect.h) else 0;
                const nx = std.math.clamp(slot.value_ptr[0] + left_x, 0, max_x);
                const ny = std.math.clamp(slot.value_ptr[1] + left_y, 0, max_y);
                if (nx != slot.value_ptr[0]) left_x = 0;
                if (ny != slot.value_ptr[1]) left_y = 0;
                slot.value_ptr.* = .{ nx, ny };
            }
        }
        b.scroll_x += left_x;
        b.scroll_y += left_y;
        b.clampScroll();
    }

    /// The part of the window the page shows in, in device pixels.
    fn pageArea(b: *const Browser) zr.Rect {
        const top = snapped(b.topEdge() * b.scale);
        return zr.Rect.fromEdges(0, top, snapped(b.width * b.scale), snapped(b.height * b.scale));
    }

    fn snapped(v: f32) i64 {
        return @intFromFloat(@min(v, 1e6) + 0.5);
    }

    fn view(b: *const Browser, area: zr.Rect) render.View {
        return .{ .scale = b.scale * b.zoom, .x = b.scroll_x, .y = b.scroll_y, .area = area, .invert = if (b.page) |p| p.invert else false, .paper = Color.hex(if (b.pageDark()) 0x1c1b22 else 0xffffff) };
    }

    /// The topmost item at a window position. With `only_text`, the nearest text instead.
    fn itemAt(b: *Browser, x: f32, y: f32, only_text: bool) ?u32 {
        const p = b.page orelse return null;
        const l = &p.display;
        const v = b.view(b.pageArea());
        const px = x / b.zoom;
        const py = (y - b.topEdge()) / b.zoom;
        var best: ?u32 = null;
        var best_d: f32 = std.math.inf(f32);
        var n = l.items.len;
        while (n > 0) {
            n -= 1;
            const i = &l.items[n];
            if (only_text and (i.kind != .text or i.kind.text.generated)) continue;
            const at = render.fromView(l, i, v, &b.offsets, px, py) orelse continue;
            if (i.rect.contains(at[0], at[1])) return @intCast(n);
            if (!only_text) continue;
            const dy = @max(0, @max(i.rect.y - at[1], at[1] - i.rect.y - i.rect.h));
            const dx = @max(0, @max(i.rect.x - at[0], at[0] - i.rect.x - i.rect.w));
            const d = dy * 10 + dx;
            if (d < best_d) {
                best_d = d;
                best = @intCast(n);
            }
        }
        return best;
    }

    fn textAt(b: *Browser, x: f32, y: f32) !?u32 {
        const n = b.itemAt(x, y, true) orelse return null;
        const p = b.page.?;
        const i = &p.display.items[n];
        const at = render.fromView(&p.display, i, b.view(b.pageArea()), &b.offsets, x / b.zoom, (y - b.topEdge()) / b.zoom) orelse return null;
        const local = at[0] - i.rect.x;
        const index = try b.textIndex();
        return index.offset(.{ .item = n, .at = render.textIndex(b.fonts, &i.kind.text, local) });
    }

    fn textIndex(b: *Browser) !*const textindex.Index {
        if (b.index == null) b.index = try textindex.Index.build(b.gpa, if (b.page) |p| &p.display else &.{});
        return &b.index.?;
    }

    pub fn selectedText(b: *Browser) ?[]const u8 {
        const s = b.selection orelse return null;
        const x = b.textIndex() catch return null;
        if (s[1] <= s[0] or s[1] > x.text.items.len) return null;
        return x.text.items[s[0]..s[1]];
    }

    fn motion(b: *Browser, x: f32, y: f32) !void {
        b.pointer = .{ x, y };
        if (b.dragging_bar) {
            b.dragScrollbar(y);
            return b.redraw();
        }
        if (b.selecting) {
            if (@abs(x - b.press_at[0]) + @abs(y - b.press_at[1]) > 3) b.pressed_link = null;
            if (b.pressed_link == null) if (try b.textAt(x, y)) |t| {
                const a = b.select_from;
                b.selection = .{ @min(a, t), @max(a, t) };
            };
            // Past the edge of the window the page follows.
            if (y > b.height - 4) b.scrollBy(12);
            if (y < b.topEdge() + 4) b.scrollBy(-12);
            return b.redraw();
        }
        const before = b.hover;
        const had = b.status.items.len;
        b.updateHover();
        if (b.hover != before or b.status.items.len != had or b.status.items.len > 0) b.redraw();
    }

    fn updateHover(b: *Browser) void {
        const x = b.pointer[0];
        const y = b.pointer[1];
        b.hover = b.targetAt(x, y);
        b.status.clearRetainingCapacity();
        var cursor: zwin.Cursor = .arrow;
        if (b.hover == .address or b.hover == .find_field) cursor = .text;
        if (y >= b.topEdge()) if (b.itemAt(x, y, false)) |n| {
            const p = b.page.?;
            const i = &p.display.items[n];
            if (i.kind == .text) cursor = .text;
            if (p.linkAt(i.node) catch null) |l| {
                cursor = .hand;
                b.describeLink(l);
            }
        };
        if (b.window) |w| w.setCursor(cursor);
    }

    /// The status line for a link: the real address, in ASCII, host and all.
    fn describeLink(b: *Browser, l: Page.Link) void {
        if (l.url) |*u| {
            const s = u.toString(b.gpa) catch return;
            defer b.gpa.free(s);
            b.status.appendSlice(b.gpa, s) catch {};
        } else {
            b.status.appendSlice(b.gpa, "Not opened by zbrowse: ") catch {};
            b.status.appendSlice(b.gpa, l.written[0..@min(l.written.len, 200)]) catch {};
        }
    }

    fn button(b: *Browser, x: f32, y: f32, which: u16, pressed: bool, clicks: u8, mods: zwin.Mods) !void {
        b.pointer = .{ x, y };
        if (which != zwin.event.button_left) return;
        defer b.redraw();
        if (!pressed) {
            b.dragging_bar = false;
            const was = b.selecting;
            b.selecting = false;
            if (b.pressed_link) |n| {
                b.pressed_link = null;
                if (was) try b.follow(n);
            }
            return;
        }
        const target = b.targetAt(x, y);
        b.address.focused = target == .address;
        b.find.focused = target == .find_field;
        switch (target) {
            .none => {},
            .back => return b.goBack(),
            .forward => return b.goForward(),
            .reload => return b.reload(),
            .shade => return b.toggleDark(),
            .find_prev => return b.nextMatch(true),
            .find_next => return b.nextMatch(false),
            .find_close => {
                b.finding = false;
                b.gpa.free(b.matches);
                b.matches = &.{};
                return;
            },
            .address, .find_field => {
                const f = if (target == .address) &b.address else &b.find;
                const r = if (target == .address) b.addressRect() else b.findRect();
                if (clicks >= 2 or (target == .address and f.selected()[0] == f.selected()[1] and !f.focused)) {
                    f.selectAll();
                } else {
                    f.cursor = b.fieldIndex(f, x - r.x - text_inset(target) + f.scroll);
                    f.anchor = f.cursor;
                }
                return;
            },
        }
        if (!b.loading and !b.address.focused) try b.showAddress();
        if (y < b.topEdge()) return;
        if (b.notice.items.len > 0) {
            b.notice.clearRetainingCapacity();
            b.clampScroll();
        }
        if (x > b.width - 14 and b.scrollable()) {
            b.dragging_bar = true;
            b.dragScrollbar(y);
            return;
        }
        b.press_at = .{ x, y };
        b.selecting = true;
        b.pressed_link = null;
        if (b.itemAt(x, y, false)) |n| if (try b.page.?.linkAt(b.page.?.display.items[n].node)) |l| {
            b.pressed_link = l.node;
        };
        const t = try b.textAt(x, y) orelse return;
        const index = try b.textIndex();
        if (clicks == 2) {
            b.selection = index.word(t);
            b.pressed_link = null;
        } else if (clicks >= 3) {
            b.selection = index.paragraph(t);
            b.pressed_link = null;
        } else if (mods.shift and b.selection != null) {
            b.selection = .{ @min(b.selection.?[0], t), @max(b.selection.?[1], t) };
        } else {
            b.select_from = t;
            b.selection = null;
        }
        if (clicks >= 2) b.select_from = b.selection.?[0];
    }

    /// Open a link the user clicked.
    pub fn follow(b: *Browser, node: core.dom.NodeId) !void {
        const p = b.page orelse return;
        const l = try p.linkAt(node) orelse return;
        const u = l.url orelse {
            b.notice.clearRetainingCapacity();
            try b.notice.appendSlice(b.gpa, "zbrowse opens only http and https links, not: ");
            try b.notice.appendSlice(b.gpa, l.written[0..@min(l.written.len, 120)]);
            b.clampScroll();
            return;
        };
        if (u.fragment != null and u.sameDocument(&p.url) and b.security != .internal) {
            b.remember();
            const s = try u.toString(b.gpa);
            const now = b.history.items[b.at];
            try b.push(.{ .url = s, .title = try b.gpa.dupe(u8, now.title), .trusted = now.trusted }, null);
            try b.showAddress();
            if (p.anchor(u.fragment.?)) |y| b.scrollTo(y);
            return;
        }
        const s = try u.toString(b.gpa);
        defer b.gpa.free(s);
        // Links on zbrowse's own error pages lead where the user already asked to go. A page
        // on the local network may lead further into it; one on the public web may not.
        try b.go(s, b.security == .local or b.security == .internal, null, false);
    }

    fn scrollable(b: *const Browser) bool {
        const p = b.page orelse return false;
        return p.display.height * b.zoom > b.viewHeight() + 1;
    }

    fn thumb(b: *const Browser) [2]f32 {
        const p = b.page.?;
        const track = b.viewHeight();
        const total = p.display.height * b.zoom;
        const h = @max(28, track * track / total);
        const room = @max(1, total - track);
        return .{ b.topEdge() + (track - h) * std.math.clamp(b.scroll_y * b.zoom / room, 0, 1), h };
    }

    fn dragScrollbar(b: *Browser, y: f32) void {
        const h = b.thumb()[1];
        const track = b.viewHeight();
        const f = std.math.clamp((y - b.topEdge() - h / 2) / @max(1, track - h), 0, 1);
        b.scrollTo(f * (b.page.?.display.height - track / b.zoom));
    }

    // ---- finding --------------------------------------------------------------------------------------

    fn search(b: *Browser, move: bool) !void {
        const x = try b.textIndex();
        b.gpa.free(b.matches);
        b.matches = &.{};
        b.matches = try x.find(b.gpa, b.find.text.items);
        b.match = 0;
        if (!move or b.matches.len == 0) return;
        // Start from what is on screen.
        for (b.matches, 0..) |m, i| {
            const pl = x.place(m[0]) orelse continue;
            if (b.page.?.display.items[pl.item].rect.y >= b.scroll_y) {
                b.match = i;
                break;
            }
        }
        b.showMatch();
    }

    /// Search the page for `text`, as typing it into the find bar does.
    pub fn findText(b: *Browser, text: []const u8) !usize {
        b.finding = true;
        try b.find.set(b.gpa, text);
        try b.search(true);
        return b.matches.len;
    }

    fn nextMatch(b: *Browser, back: bool) void {
        if (b.matches.len == 0) return;
        b.match = if (back) (b.match + b.matches.len - 1) % b.matches.len else (b.match + 1) % b.matches.len;
        b.showMatch();
    }

    fn showMatch(b: *Browser) void {
        const x = b.textIndex() catch return;
        const pl = x.place(b.matches[b.match][0]) orelse return;
        const y = b.page.?.display.items[pl.item].rect.y;
        const screen = b.viewHeight() / b.zoom;
        if (y < b.scroll_y + 10 or y > b.scroll_y + screen - 40) b.scrollTo(y - screen / 3);
    }

    // ---- the bar ---------------------------------------------------------------------------------------

    fn buttonRect(i: usize) core.list.Rect {
        return .{ .x = 8 + @as(f32, @floatFromInt(i)) * 34, .y = 7, .w = 30, .h = 30 };
    }

    fn shadeRect(b: *const Browser) core.list.Rect {
        return .{ .x = b.width - 38, .y = 7, .w = 30, .h = 30 };
    }

    fn addressRect(b: *const Browser) core.list.Rect {
        return .{ .x = 116, .y = 7, .w = @max(40, b.width - 116 - 46), .h = 30 };
    }

    fn findRect(b: *const Browser) core.list.Rect {
        return .{ .x = 60, .y = bar_height + 3, .w = @max(40, @min(320, b.width - 260)), .h = 24 };
    }

    fn findButton(b: *const Browser, i: usize) core.list.Rect {
        const f = b.findRect();
        return .{ .x = f.x + f.w + 8 + @as(f32, @floatFromInt(i)) * 28, .y = f.y, .w = 24, .h = 24 };
    }

    fn text_inset(t: Target) f32 {
        return if (t == .address) 12 else 8;
    }

    fn targetAt(b: *const Browser, x: f32, y: f32) Target {
        if (buttonRect(0).contains(x, y)) return .back;
        if (buttonRect(1).contains(x, y)) return .forward;
        if (buttonRect(2).contains(x, y)) return .reload;
        if (b.shadeRect().contains(x, y)) return .shade;
        if (b.addressRect().contains(x, y)) return .address;
        if (b.finding) {
            if (b.findRect().contains(x, y)) return .find_field;
            if (b.findButton(0).contains(x, y)) return .find_prev;
            if (b.findButton(1).contains(x, y)) return .find_next;
            if (b.findButton(2).contains(x, y)) return .find_close;
        }
        return .none;
    }

    const ui_size: f32 = 13.5;

    fn uiFont(bold: bool) core.text.FontId {
        return core.text.fontId(.sans, bold, false);
    }

    fn fieldIndex(b: *const Browser, f: *const Field, x: f32) usize {
        const t: core.list.Text = .{ .s = f.text.items, .font = uiFont(false), .size = ui_size, .color = .{}, .baseline = 0 };
        return render.textIndex(b.fonts, &t, x);
    }

    // ---- drawing ------------------------------------------------------------------------------------------

    pub fn draw(b: *Browser, w: zwin.Window, f: zwin.Frame) !void {
        try b.followSystem(w);
        b.paint(f.surface, f.scale);
    }

    /// Draw the whole window.
    pub fn paint(b: *Browser, s: zr.Surface, scale: f32) void {
        b.scale = scale;
        const top: i32 = @intFromFloat(@round(b.topEdge() * scale));
        const area = zr.Rect.fromEdges(0, top, s.width, s.height);
        var marks: std.ArrayList(render.Mark) = .empty;
        defer marks.deinit(b.gpa);
        b.collectMarks(&marks) catch {};
        if (b.page) |p| {
            b.renderer.draw(s, &p.display, b.view(area), &b.offsets, marks.items);
        } else zr.Canvas.init(s).fillSrc(area, zr.color.rgb(if (b.dark) 0x1c1b22 else 0xffffff));
        b.paintBars(s, scale);
    }

    /// Draw only the page, from its top, for a picture of the whole of it.
    pub fn paintPage(b: *Browser, s: zr.Surface, scale: f32) void {
        const p = b.page orelse return;
        var v = b.view(s.bounds());
        v.scale = scale * b.zoom;
        v.y = 0;
        b.renderer.draw(s, &p.display, v, &b.offsets, &.{});
    }

    fn collectMarks(b: *Browser, out: *std.ArrayList(render.Mark)) !void {
        if (b.selection) |r| if (r[1] > r[0]) {
            const x = try b.textIndex();
            try x.marks(b.gpa, r, Color.hex(if (b.pageDark()) 0x2f5a94 else 0xb5d5ff), out);
        };
        if (b.finding and b.matches.len > 0) {
            const x = try b.textIndex();
            for (b.matches, 0..) |m, i| {
                const current = i == b.match;
                const c: u24 = if (b.pageDark()) (if (current) 0xa8620a else 0x5f5312) else (if (current) 0xff9d2e else 0xffe58a);
                try x.marks(b.gpa, m, Color.hex(c), out);
            }
        }
        std.mem.sort(render.Mark, out.items, {}, struct {
            fn less(_: void, p: render.Mark, q: render.Mark) bool {
                return p.item < q.item;
            }
        }.less);
    }

    const Pen = struct {
        b: *Browser,
        c: zr.Canvas,
        s: f32,

        fn rect(p: Pen, r: core.list.Rect) zr.Rect {
            return zr.Rect.fromEdges(px(r.x * p.s), px(r.y * p.s), px((r.x + r.w) * p.s), px((r.y + r.h) * p.s));
        }

        fn px(v: f32) i64 {
            return @intFromFloat(@round(v));
        }

        fn fill(p: Pen, r: core.list.Rect, color: u24) void {
            p.c.fill(p.rect(r), zr.color.rgb(color));
        }

        fn round(p: Pen, r: core.list.Rect, radius: f32, color: u24) void {
            p.c.roundedRect(zr.RectF.fromRect(p.rect(r)), radius * p.s, zr.color.rgb(color));
        }

        fn outline(p: Pen, r: core.list.Rect, radius: f32, thick: f32, color: u24) void {
            p.c.border(zr.RectF.fromRect(p.rect(r)), radius * p.s, @max(1, thick * p.s), zr.color.rgb(color));
        }

        /// Draw text from a left edge and baseline; returns the x after it.
        fn text(p: Pen, x: f32, baseline: f32, s: []const u8, size: f32, bold: bool, color: u24) f32 {
            var it = core.text.Iterator.init(p.b.fonts, uiFont(bold), size * p.s, s, 0);
            const y: i32 = @intFromFloat(@round(baseline * p.s));
            while (it.next()) |g| {
                const q: i64 = @intFromFloat(@floor((x * p.s + g.x) * 4 + 0.5));
                const e = p.b.fonts.bitmap(g.g, size * p.s, @intCast(@mod(q, 4))) catch continue;
                if (e.w == 0) continue;
                const stride = p.b.fonts.pageStride();
                const mask: zr.Mask = .{ .data = p.b.fonts.page(e.page)[@as(usize, e.y) * stride + e.x ..], .width = e.w, .height = e.h, .stride = stride };
                p.c.mask(@as(i32, @intCast(@divFloor(q, 4))) + e.left, y + e.top, mask, zr.color.rgb(color));
            }
            return x + it.x / p.s;
        }

        fn width(p: Pen, s: []const u8, size: f32, bold: bool) f32 {
            return p.b.fonts.width(uiFont(bold), size, s, 0);
        }

        fn centred(p: Pen, r: core.list.Rect, s: []const u8, size: f32, color: u24) void {
            _ = p.text(r.x + (r.w - p.width(s, size, false)) / 2, r.y + r.h / 2 + size * 0.36, s, size, false, color);
        }

        fn within(p: Pen, r: core.list.Rect) Pen {
            return .{ .b = p.b, .c = p.c.clipped(p.rect(r)), .s = p.s };
        }
    };

    fn paintBars(b: *Browser, s: zr.Surface, scale: f32) void {
        const t = if (b.dark) Theme.dark else Theme.light;
        const p: Pen = .{ .b = b, .c = zr.Canvas.init(s), .s = scale };
        p.fill(.{ .x = 0, .y = 0, .w = b.width, .h = b.topEdge() }, t.bar);

        const can = [3]bool{ b.at > 0, b.at + 1 < b.history.items.len, b.loading or (b.history.items.len > 0 and b.history.items[b.at].url.len > 0) };
        const icons = [3][]const u8{ "←", "→", if (b.loading) "×" else "↻" };
        const targets = [3]Target{ .back, .forward, .reload };
        for (icons, can, targets, 0..) |icon, on, target, i| {
            const r = buttonRect(i);
            if (on and b.hover == target) p.round(r, 6, t.button);
            p.centred(r, icon, 17, if (on) t.text else t.line);
        }
        if (b.hover == .shade) p.round(b.shadeRect(), 6, t.button);
        // A half-dark disc: the switch between light and dark.
        const d = b.shadeRect();
        const disc: core.list.Rect = .{ .x = d.x + 8, .y = d.y + 8, .w = 14, .h = 14 };
        p.within(.{ .x = disc.x + 7, .y = disc.y, .w = 7, .h = 14 }).round(disc, 7, t.text);
        p.outline(disc, 7, 1.3, t.text);

        b.paintAddress(p, t);

        var y = bar_height;
        if (b.finding) {
            b.paintFind(p, t);
            y += strip_height;
        }
        if (b.notice.items.len > 0 or b.script_notice) {
            const r: core.list.Rect = .{ .x = 0, .y = y, .w = b.width, .h = strip_height };
            p.fill(r, if (b.dark) 0x4a3f16 else 0xfff3cd);
            const words = if (b.notice.items.len > 0) b.notice.items else "This page has JavaScript, which zbrowse does not run. Parts of it may be missing.";
            _ = p.within(r).text(14, y + 20, words, 13, false, if (b.dark) 0xf5e6b3 else 0x574300);
            y += strip_height;
        }
        p.fill(.{ .x = 0, .y = y - 1 / scale, .w = b.width, .h = 1 / scale }, t.line);

        if (b.scrollable()) {
            const h = b.thumb();
            p.round(.{ .x = b.width - 10, .y = h[0] + 2, .w = 6, .h = h[1] - 4 }, 3, if (b.pageDark()) 0x6b6977 else 0xb3b3bf);
        }
        if (b.status.items.len > 0) {
            const words = b.status.items[0..utf8Cut(b.status.items, 300)];
            const w = @min(b.width * 0.75, p.width(words, 12.5, false) + 20);
            const r: core.list.Rect = .{ .x = 0, .y = b.height - status_height, .w = w, .h = status_height };
            p.fill(r, t.bar);
            p.fill(.{ .x = 0, .y = r.y, .w = w, .h = 1 / scale }, t.line);
            p.fill(.{ .x = w, .y = r.y, .w = 1 / scale, .h = r.h }, t.line);
            _ = p.within(r).text(10, r.y + 16.5, words, 12.5, false, t.text);
        }
    }

    fn utf8Cut(s: []const u8, max: usize) usize {
        if (s.len <= max) return s.len;
        var n = max;
        while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
        return n;
    }

    fn paintAddress(b: *Browser, p: Pen, t: Theme) void {
        const r = b.addressRect();
        p.round(r, 7, t.field);
        p.outline(r, 7, if (b.address.focused) 2 else 1, if (b.address.focused) t.accent else t.line);
        const base = r.y + 19.8;
        const inner = p.within(.{ .x = r.x + 4, .y = r.y, .w = r.w - 8, .h = r.h });
        const f = &b.address;
        if (f.focused) return paintField(inner, f, r.x + 12, base, r.w - 24, t);

        var x = r.x + 12;
        const s = f.text.items;
        if (s.len == 0) {
            _ = inner.text(x, base, "Type an address", ui_size, false, t.dim);
            return;
        }
        // What is known about the connection comes first; plain http is called out in red.
        if (!b.loading) switch (b.security) {
            .insecure => x = inner.text(x, base, "Not secure", 12.5, true, t.danger) + 10,
            .local => x = inner.text(x, base, "Local", 12.5, true, t.dim) + 10,
            .secure, .internal => {},
        };
        // The host stands out from the rest, so a long path cannot pass for one.
        const host = hostRange(s);
        if (std.mem.indexOf(u8, s[host[0]..host[1]], "xn--") != null) x = inner.text(x, base, "Unusual letters", 12.5, true, t.danger) + 10;
        x = inner.text(x, base, s[0..host[0]], ui_size, false, t.dim);
        x = inner.text(x, base, s[host[0]..host[1]], ui_size, false, t.text);
        const rest = s[host[1]..];
        x = inner.text(x, base, rest[0..utf8Cut(rest, 400)], ui_size, false, t.dim);
        if (b.zoom != 1) {
            var buf: [16]u8 = undefined;
            const z = std.fmt.bufPrint(&buf, "{d:.0}%", .{b.zoom * 100}) catch return;
            const w = p.width(z, 12, false);
            p.fill(.{ .x = r.x + r.w - w - 18, .y = r.y + 3, .w = w + 12, .h = r.h - 6 }, t.field);
            _ = p.text(r.x + r.w - w - 12, base, z, 12, false, t.dim);
        }
        if (b.loading) p.fill(.{ .x = r.x + 8, .y = r.y + r.h - 2, .w = 60, .h = 2 }, t.accent);
    }

    fn hostRange(s: []const u8) [2]usize {
        const a = (std.mem.indexOf(u8, s, "://") orelse return .{ 0, s.len }) + 3;
        const end = std.mem.indexOfAnyPos(u8, s, a, "/?#") orelse s.len;
        const at = if (std.mem.lastIndexOfScalar(u8, s[a..end], '@')) |i| a + i + 1 else a;
        return .{ at, end };
    }

    fn paintField(p: Pen, f: *Field, x: f32, base: f32, room: f32, t: Theme) void {
        const s = f.text.items;
        const caret = p.width(s[0..f.cursor], ui_size, false);
        if (caret - f.scroll > room) f.scroll = caret - room;
        if (caret < f.scroll) f.scroll = caret;
        const sel = f.selected();
        const from = x - f.scroll;
        if (sel[0] < sel[1]) {
            const a = p.width(s[0..sel[0]], ui_size, false);
            const e = p.width(s[0..sel[1]], ui_size, false);
            p.fill(.{ .x = from + a, .y = base - 14, .w = e - a, .h = 19 }, if (t.bar == Theme.dark.bar) 0x2f5a94 else 0xb5d5ff);
        }
        _ = p.text(from, base, s, ui_size, false, t.text);
        p.fill(.{ .x = from + caret, .y = base - 14, .w = 1.5, .h = 19 }, t.accent);
    }

    fn paintFind(b: *Browser, p: Pen, t: Theme) void {
        const r = b.findRect();
        const base = r.y + 16.8;
        _ = p.text(16, base, "Find", 13, false, t.dim);
        p.round(r, 5, t.field);
        p.outline(r, 5, if (b.find.focused) 2 else 1, if (b.find.focused) t.accent else t.line);
        const inner = p.within(.{ .x = r.x + 4, .y = r.y, .w = r.w - 8, .h = r.h });
        if (b.find.focused) {
            paintField(inner, &b.find, r.x + 8, base, r.w - 16, t);
        } else _ = inner.text(r.x + 8, base, b.find.text.items, ui_size, false, t.text);
        const icons = [3][]const u8{ "↑", "↓", "×" };
        const targets = [3]Target{ .find_prev, .find_next, .find_close };
        for (icons, targets, 0..) |icon, target, i| {
            const q = b.findButton(i);
            if (b.hover == target) p.round(q, 5, t.button);
            p.centred(q, icon, 14, t.text);
        }
        if (b.find.text.items.len == 0) return;
        var buf: [40]u8 = undefined;
        const words = if (b.matches.len == 0) "Not found" else std.fmt.bufPrint(&buf, "{d} of {d}", .{ b.match + 1, b.matches.len }) catch return;
        _ = p.text(b.findButton(2).x + 36, base, words, 13, false, if (b.matches.len == 0) t.danger else t.dim);
    }
};
