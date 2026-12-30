//! The window and what hangs on it: `location`, `history`, `navigator`, `screen`, `performance`,
//! `matchMedia`, and the document's side of the window. HTML §7.

const std = @import("std");
const dom = @import("../html/dom.zig");
const url_mod = @import("../url.zig");
const sheet = @import("../css/sheet.zig");
const address = @import("address.zig");
const bind = @import("bind.zig");
const clone = @import("clone.zig");
const collection = @import("collection.zig");
const console = @import("console.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const geometry = @import("geometry.zig");
const node = @import("node.zig");
const shadow = @import("shadow.zig");
const policy = @import("policy.zig");
const reflect = @import("reflect.zig");
const world = @import("world.zig");
const request = @import("request.zig");
const xhr = @import("xhr.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const Url = url_mod.Url;
const none = dom.none;

/// The entries of the session history this page made, from the one it was loaded into.
pub const History = struct {
    entries: std.ArrayList(Entry) = .empty,
    at: usize = 0,
    /// Entries of the window before the page's own.
    before: u32 = 0,
    /// Bytes of all addresses the page has shown. They stay in the page's memory.
    bytes: usize = 0,

    pub const Entry = struct {
        /// From the page's arena.
        url: Url,
        state: Value = .null,
        scroll: [2]f32 = .{ 0, 0 },
    };

    pub fn trace(h: *const History, heap: *js.Heap) void {
        for (h.entries.items) |e| heap.visitValue(e.state);
    }

    pub fn deinit(h: *History, w: *World) void {
        h.entries.deinit(w.a);
    }
};

/// The page's first entry is made when something first asks.
fn history(w: *World) Error!*History {
    const h = &w.history;
    if (h.entries.items.len == 0) try h.entries.append(w.a, .{ .url = w.page_url.* });
    return h;
}

/// Show `u` as the page's address.
fn show(w: *World, u: *const Url) void {
    const v = w.view orelse return;
    v.page.url = u.*;
    w.page_url = &v.page.url;
    w.base_seen = null;
    // `:target` and relative addresses may read differently.
    w.version += 1;
}

/// Add an entry, or take the place of the present one.
fn enter(w: *World, u: *const Url, state: Value, replace: bool) Error!void {
    const v = w.view orelse return;
    const h = try history(w);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const s = try u.toString(arena.allocator());
    h.bytes += s.len;
    if (h.bytes > policy.limits.address_bytes or !replace and h.at + 1 >= policy.limits.history) {
        return exception.throw(w, .SecurityError, "The page has changed its address too often", .{});
    }
    const own = try address.copy(v.page.arena.allocator(), u);
    if (!replace) {
        h.entries.items[h.at].scroll = w.scroll;
        h.entries.shrinkRetainingCapacity(h.at + 1);
        try h.entries.append(w.a, .{ .url = own, .state = state });
        h.at += 1;
    } else {
        h.entries.items[h.at].url = own;
        h.entries.items[h.at].state = state;
    }
    show(w, &own);
    try w.host.post(w.host.ctx, .{ .address = .{ .url = s, .how = if (replace) .replace else .push } });
}

const Move = enum { back, forward, go, pushState, replaceState };

fn move(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const what: Move = @enumFromInt(c.native().magic);
    switch (what) {
        .back, .forward, .go => {
            const by: i32 = switch (what) {
                .back => -1,
                .forward => 1,
                else => try bind.long(rt, c.arg(0)),
            };
            if (by == 0) try reload(w) else try w.loop.post(w, .{ .run = traverseTask, .a = bind.number(by) });
        },
        .pushState, .replaceState => {
            try bind.need(rt, c, 2);
            const state = try clone.copy(w, c.args[0]);
            try rt.rootValue(state);
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            const a = arena.allocator();
            var u = w.page_url.*;
            const t = try bind.textOrEmpty(rt, c.arg(2));
            defer t.deinit();
            // Without one the address stays as it is, its fragment too.
            if (t.s.len > 0 and c.arg(2) != .undefined) {
                const want = try reflect.resolve(w, a, t.s);
                if (want == null or !policy.mayShow(w.page_url, &want.?))
                    return exception.throw(w, .SecurityError, "'{s}' cannot be shown as the address of this page", .{t.s[0..@min(t.s.len, 200)]});
                u = want.?;
            }
            try enter(w, &u, state, what == .replaceState);
        },
    }
    return .undefined;
}

fn traverseTask(w: *World, by: Value, _: Value) Error!void {
    try traverse(w, @intFromFloat(by.number), true);
}

/// Go to another entry the page made; beyond those the host decides. `tell`: the host does not
/// know yet.
pub fn traverse(w: *World, by: i32, tell: bool) Error!void {
    const h = try history(w);
    const to = @as(i64, @intCast(h.at)) + by;
    if (to < 0 or to >= h.entries.items.len) {
        if (tell) try w.host.post(w.host.ctx, .{ .go = by });
        return;
    }
    const rt = w.rt;
    h.entries.items[h.at].scroll = w.scroll;
    const old = w.page_url.*;
    h.at = @intCast(to);
    const e = h.entries.items[h.at];
    show(w, &e.url);
    if (tell) {
        var arena: std.heap.ArenaAllocator = .init(w.a);
        defer arena.deinit();
        try w.host.post(w.host.ctx, .{ .address = .{ .url = try e.url.toString(arena.allocator()), .how = .moved, .by = by } });
    }
    try rt.rootValue(e.state);
    const ev = try events.create(w, .PopStateEvent, "popstate", .{});
    ev.set(.PopStateEvent, "state", e.state);
    _ = try events.dispatch(w, ev, w.window.object);
    if (!same(old.fragment, e.url.fragment)) try hashChanged(w, &old, &e.url);
    if (w.scroll_by_page == .auto) try geometry.scrollTo(w, e.scroll[0], e.scroll[1]);
}

fn same(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

fn hashChanged(w: *World, old: *const Url, new: *const Url) Error!void {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const e = try events.create(w, .HashChangeEvent, "hashchange", .{});
    e.set(.HashChangeEvent, "oldURL", try bind.string(w.rt, try old.toString(arena.allocator())));
    e.set(.HashChangeEvent, "newURL", try bind.string(w.rt, try new.toString(arena.allocator())));
    _ = try events.dispatch(w, e, w.window.object);
}

/// Follow an address, as a link or `location.href = …` does. One that only names another place in
/// this page stays in it.
pub fn navigate(w: *World, u: *const Url, replace: bool) Error!void {
    if (u.fragment != null and u.sameDocument(w.page_url)) {
        const old = w.page_url.*;
        const again = same(old.fragment, u.fragment);
        try enter(w, u, .null, replace or again);
        try toFragment(w);
        // The old address lives in the page's arena.
        if (!again) try hashChanged(w, &old, w.page_url);
        return;
    }
    if (!u.isHttp()) return console.line(w, .warn, "Only http and https addresses are opened", 0);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    try w.host.post(w.host.ctx, .{ .navigate = .{ .url = try u.toString(arena.allocator()), .replace = replace } });
}

/// Scroll to what the address names.
pub fn toFragment(w: *World) Error!void {
    const v = w.view orelse return;
    const f = w.page_url.fragment orelse return;
    const p = try v.fresh();
    if (p.anchor(f)) |y| try geometry.scrollTo(w, null, y);
}

fn reload(w: *World) Error!void {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    try w.host.post(w.host.ctx, .{ .navigate = .{ .url = try w.page_url.toString(arena.allocator()), .replace = true } });
}

fn historyGet(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const h = try history(w);
    return switch (c.native().magic) {
        0 => bind.number(h.entries.items.len + h.before),
        1 => h.entries.items[h.at].state,
        else => bind.name_(rt, @tagName(w.scroll_by_page)),
    };
}

fn setScrollRestoration(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    if (std.meta.stringToEnum(world.World.ByPage, t.s)) |x| bind.ofRuntime(rt).scroll_by_page = x;
    return .undefined;
}

// ---- location --------------------------------------------------------------------------------------------

fn locationPart(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (c.this != .object or c.this.object != try only(w, .location)) return rt.throwType("Illegal invocation", .{});
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    return bind.string(rt, try address.partOf(arena.allocator(), w.page_url, @enumFromInt(c.native().magic)));
}

fn setLocation(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const p: address.Part = @enumFromInt(c.native().magic);
    if (p == .href) {
        const u = try reflect.resolve(w, a, t.s) orelse return exception.throw(w, .SyntaxError, "'{s}' is not a valid URL", .{t.s[0..@min(t.s.len, 200)]});
        try navigate(w, &u, false);
        return .undefined;
    }
    var u = try address.with(a, w.page_url, p, t.s) orelse return .undefined;
    if (p == .hash) {
        // `location.hash = ''` leaves the page at an empty fragment.
        if (u.fragment == null) u.fragment = "";
        if (same(u.fragment, w.page_url.fragment orelse "")) return .undefined;
    }
    try navigate(w, &u, false);
    return .undefined;
}

fn go(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (c.native().magic == 2) {
        try reload(w);
        return .undefined;
    }
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try reflect.resolve(w, arena.allocator(), t.s) orelse return exception.throw(w, .SyntaxError, "'{s}' is not a valid URL", .{t.s[0..@min(t.s.len, 200)]});
    try navigate(w, &u, c.native().magic == 1);
    return .undefined;
}

const location_attributes = blk: {
    const names = [_]address.Part{ .href, .origin, .protocol, .host, .hostname, .port, .pathname, .search, .hash };
    var out: [names.len]bind.Attribute = undefined;
    for (names, 0..) |p, i| out[i] = .{ .name = @tagName(p), .get = locationPart, .set = if (p == .origin) null else setLocation, .magic = @intFromEnum(p) };
    const all = out;
    break :blk all;
};

const location_methods = [_]bind.Method{
    .{ .name = "assign", .f = go, .len = 1, .magic = 0 },
    .{ .name = "replace", .f = go, .len = 1, .magic = 1 },
    .{ .name = "reload", .f = go, .magic = 2 },
    .{ .name = "toString", .f = locationPart, .magic = @intFromEnum(address.Part.href) },
};

/// Every document has a `location` of its own, with the same functions.
pub fn putLocation(w: *World, o: *js.Object) Error!void {
    const rt = w.rt;
    if (w.location_access[0] == null) {
        w.location_access[0] = try js.function.newNative(rt, documentLocation, "get location", 0, @intFromEnum(Single.location), &.{});
        w.location_access[1] = try js.function.newNative(rt, setLocation, "set location", 1, @intFromEnum(address.Part.href), &.{});
    }
    try o.putAccessor(rt, try bind.keyOf(rt, "location"), w.location_access[0], w.location_access[1], .{ .enumerable = true });
}

// ---- single objects ---------------------------------------------------------------------------------------------

/// The objects a window has one of each, made when first asked for.
pub const Single = enum { location, history, navigator, screen, performance, visualViewport };

const One = struct {
    world: *World,
    base: bind.Base = .{},
};

fn single(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return .{ .object = try only(w, @enumFromInt(c.native().magic)) };
}

fn documentLocation(rt: *Runtime, c: *const Call) Error!Value {
    return if (try node.this(rt, c) == dom.Document.root) single(rt, c) else .null;
}

fn only(w: *World, s: Single) Error!*js.Object {
    if (w.singles.get(s)) |o| return o;
    const id: bind.Id = switch (s) {
        .location => .Location,
        .history => .History,
        .navigator => .Navigator,
        .screen => .Screen,
        .performance => .Performance,
        .visualViewport => .VisualViewport,
    };
    const o = (try bind.makeAs(One, w, id, .{ .world = w })).base.object;
    if (s == .location) {
        const rt = w.rt;
        try rt.heap.root(&o.cell);
        try bind.putOwn(rt, o, &location_attributes, &location_methods);
        const value_of = try rt.realm.get(.object_prototype).get(rt, try bind.keyOf(rt, "valueOf"));
        try o.put(rt, try bind.keyOf(rt, "valueOf"), value_of, .none);
        try o.put(rt, rt.sym(.toPrimitive), .undefined, .none);
        o.flags.immutable_proto = true;
        o.flags.stays_extensible = true;
    }
    w.singles.set(s, o);
    return o;
}

const Nav = enum { userAgent, language, languages, onLine, platform, vendor, appName, appVersion, appCodeName, product, cookieEnabled, hardwareConcurrency, maxTouchPoints, webdriver, pdfViewerEnabled, doNotTrack };

/// The same on every computer, so that it tells pages nothing about this one.
fn navigator(rt: *Runtime, c: *const Call) Error!Value {
    return switch (@as(Nav, @enumFromInt(c.native().magic))) {
        .userAgent => bind.name_(rt, "Mozilla/5.0 (compatible) zbrowse"),
        .appVersion => bind.name_(rt, "5.0 (compatible) zbrowse"),
        .language => bind.name_(rt, "en-US"),
        .languages => .{ .object = try rt.newArray(&.{ try bind.name_(rt, "en-US"), try bind.name_(rt, "en") }) },
        .onLine => .{ .bool = true },
        .appName => bind.name_(rt, "Netscape"),
        .appCodeName => bind.name_(rt, "Mozilla"),
        .product => bind.name_(rt, "Gecko"),
        .platform, .vendor => bind.string(rt, ""),
        .cookieEnabled, .webdriver, .pdfViewerEnabled => .{ .bool = false },
        .hardwareConcurrency => bind.number(4),
        .maxTouchPoints => bind.number(0),
        .doNotTrack => .null,
    };
}

const Size = enum { width, height, availWidth, availHeight, colorDepth, pixelDepth, availLeft, availTop };

fn screen(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const v = w.view orelse return bind.number(0);
    return bind.number(@as(f64, switch (@as(Size, @enumFromInt(c.native().magic))) {
        .width, .availWidth => v.options.width,
        .height, .availHeight => v.options.height,
        .colorDepth, .pixelDepth => 24,
        .availLeft, .availTop => 0,
    }));
}

const Viewport = enum { width, height, offsetLeft, offsetTop, pageLeft, pageTop, scale };

fn viewport(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const v = w.view orelse return bind.number(0);
    return bind.number(@as(f64, switch (@as(Viewport, @enumFromInt(c.native().magic))) {
        .width => v.options.width,
        .height => v.options.height,
        .offsetLeft, .offsetTop => 0,
        .pageLeft => w.scroll[0],
        .pageTop => w.scroll[1],
        .scale => 1,
    }));
}

const Perf = enum { now, timeOrigin, mark, measure, clearMarks, clearMeasures, getEntries, getEntriesByName, getEntriesByType, toJSON };

/// Marks and measures are taken and not kept: there is no tool here to look at them.
fn performance(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const now = w.time();
    switch (@as(Perf, @enumFromInt(c.native().magic))) {
        .now => return bind.number(now),
        .timeOrigin => return bind.number(w.host.epoch),
        .getEntries, .getEntriesByName, .getEntriesByType => return .{ .object = try rt.newArray(&.{}) },
        .clearMarks, .clearMeasures => return .undefined,
        .mark, .measure, .toJSON => |what| {
            const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
            try rt.heap.root(&o.cell);
            if (what == .toJSON) {
                try o.put(rt, try bind.keyOf(rt, "timeOrigin"), bind.number(w.host.epoch), .all);
                return .{ .object = o };
            }
            try bind.need(rt, c, 1);
            try o.put(rt, try bind.keyOf(rt, "name"), .{ .string = try rt.toStr(c.args[0]) }, .all);
            try o.put(rt, try bind.keyOf(rt, "entryType"), try bind.name_(rt, @tagName(what)), .all);
            try o.put(rt, try bind.keyOf(rt, "startTime"), bind.number(now), .all);
            try o.put(rt, try bind.keyOf(rt, "duration"), bind.number(0), .all);
            try o.put(rt, try bind.keyOf(rt, "detail"), .null, .all);
            return .{ .object = o };
        },
    }
}

// ---- matchMedia ----------------------------------------------------------------------------------------------------

pub const Query = struct {
    world: *World,
    base: bind.Base = .{},
    text: []const u8,
    was: bool = false,

    pub fn deinit(q: *Query) void {
        q.world.a.free(q.text);
        for (q.world.queries.items, 0..) |x, i| if (x == q) {
            _ = q.world.queries.swapRemove(i);
            break;
        };
    }

    fn matches(q: *const Query) Error!bool {
        const v = q.world.view orelse return false;
        var arena: std.heap.ArenaAllocator = .init(q.world.a);
        defer arena.deinit();
        const o = v.options;
        return sheet.mediaText(arena.allocator(), q.text, .{ .width = o.width, .height = o.height, .dark = o.dark, .density = o.density });
    }
};

fn matchMedia(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const q = try bind.makeAs(Query, w, .MediaQueryList, .{ .world = w, .text = try w.a.dupe(u8, std.mem.trim(u8, t.s, " \t\n")) });
    q.was = try q.matches();
    try w.queries.append(w.a, q);
    return .{ .object = q.base.object };
}

fn queryGet(rt: *Runtime, c: *const Call) Error!Value {
    const q = try bind.self(Query, rt, c);
    return if (c.native().magic == 0) bind.boolean(try q.matches()) else bind.string(rt, q.text);
}

/// `addListener` and `removeListener`, from before media queries were event targets.
fn queryListen(rt: *Runtime, c: *const Call) Error!Value {
    const q = try bind.self(Query, rt, c);
    if (c.arg(0) != .object) return .undefined;
    const f = try q.base.object.get(rt, try bind.keyOf(rt, if (c.native().magic == 0) "addEventListener" else "removeEventListener"));
    _ = try rt.call(f, c.this, &.{ try bind.name_(rt, "change"), c.args[0] });
    return .undefined;
}

/// The window has another size or colour scheme.
pub fn resized(w: *World) Error!void {
    _ = try events.dispatch(w, try events.create(w, .UIEvent, "resize", .{}), w.window.object);
    var i: usize = 0;
    while (i < w.queries.items.len) : (i += 1) {
        const q = w.queries.items[i];
        const m = w.rt.heap.mark();
        defer w.rt.heap.release(m);
        try w.rt.heap.root(&q.base.object.cell);
        const is = try q.matches();
        if (is == q.was) continue;
        q.was = is;
        const e = try events.create(w, .MediaQueryListEvent, "change", .{});
        e.set(.MediaQueryListEvent, "matches", bind.boolean(is));
        e.set(.MediaQueryListEvent, "media", try bind.string(w.rt, q.text));
        _ = try events.dispatch(w, e, q.base.object);
    }
}

// ---- the window itself ---------------------------------------------------------------------------------------------------

const Win = enum { event, isSecureContext, origin, closed, length, name, crossOriginIsolated, frames, top, parent, opener, frameElement, status };

fn windowGet(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return switch (@as(Win, @enumFromInt(c.native().magic))) {
        .event => if (w.event) |o| .{ .object = o } else .undefined,
        .isSecureContext => bind.boolean(std.mem.eql(u8, w.page_url.scheme, "https") or policy.isThisComputer(w.page_url.host orelse "") or std.mem.endsWith(u8, w.page_url.host orelse "", ".localhost")),
        .origin => {
            const s = try w.page_url.originString(w.a);
            defer w.a.free(s);
            return bind.string(rt, s);
        },
        .closed, .crossOriginIsolated => .{ .bool = false },
        .length => bind.number(0),
        .name, .status => bind.string(rt, ""),
        .frames, .top, .parent => .{ .object = rt.realm.global_this },
        .opener, .frameElement => .null,
    };
}

/// "Replaceable" and `name`: what a script assigns is a property of the window from then on.
fn windowSet(rt: *Runtime, c: *const Call) Error!Value {
    const what: Win = @enumFromInt(c.native().magic);
    const v: Value = if (what == .name or what == .status) .{ .string = try rt.toStr(c.arg(0)) } else c.arg(0);
    try rt.rootValue(v);
    try rt.realm.global.put(rt, try bind.keyOf(rt, @tagName(what)), v, .all);
    return .undefined;
}

fn replaceSingle(rt: *Runtime, c: *const Call) Error!Value {
    try rt.realm.global.put(rt, try bind.keyOf(rt, @tagName(@as(Single, @enumFromInt(c.native().magic)))), c.arg(0), .all);
    return .undefined;
}

/// `alert`, `confirm`, `prompt`, `print`, `open` and the like need a user to answer. The page is
/// told that nobody did, and the console says so.
fn unanswered(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const names = [_][]const u8{ "alert", "confirm", "prompt", "print", "open" };
    const what = names[c.native().magic];
    const t: bind.Text = if (c.args.len > 0) try bind.text(rt, c.args[0]) else .{ .s = "", .a = w.a };
    defer t.deinit();
    const s = try std.mem.concat(w.a, u8, &.{ what, "() not shown: ", t.s });
    defer w.a.free(s);
    try console.line(w, .warn, s, 0);
    return switch (c.native().magic) {
        1 => .{ .bool = false },
        2, 4 => .null,
        else => .undefined,
    };
}

fn stop(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try request.stopAll(w);
    try xhr.stopAll(w);
    return .undefined;
}

fn nothing(_: *Runtime, _: *const Call) Error!Value {
    return .undefined;
}

// ---- the document's side -------------------------------------------------------------------------------------------------------

const Doc = enum { URL, documentURI, domain, referrer, cookie, lastModified, currentScript, defaultView, activeElement, visibilityState, hidden, implementation, scrollingElement, forms, images, links, anchors, embeds, plugins, scripts, dir, designMode, fullscreenElement, pointerLockElement };

/// What addresses in a document are relative to. One a script made has no address, unless it came
/// from `DOMParser`.
pub fn baseOf(w: *World, doc: NodeId) Error!Value {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const s = if (doc == dom.Document.root) try (try w.base()).toString(arena.allocator()) else if (w.doc.get(doc).extra2.len > 0) try w.page_url.toString(arena.allocator()) else "about:blank";
    return bind.string(w.rt, s);
}

/// A `DOMImplementation`.
const Maker = struct {
    world: *World,
    object: *js.Object = undefined,
    doc: NodeId,

    pub fn trace(m: *Maker, h: *js.Heap) void {
        m.world.keepTree(h, m.doc);
    }
};

fn documentGet(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try node.this(rt, c);
    const own = id == dom.Document.root;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    switch (@as(Doc, @enumFromInt(c.native().magic))) {
        .URL, .documentURI => return bind.string(rt, if (own or d.get(id).extra2.len > 0) try w.page_url.toString(a) else "about:blank"),
        .domain => return bind.string(rt, w.page_url.host orelse ""),
        // A page is not told how it was reached, and there are no cookies.
        .referrer, .cookie => return bind.string(rt, ""),
        .lastModified => return bind.string(rt, "01/01/1970 00:00:00"),
        .currentScript => return if (own) w.value(d.deref(w.current_script)) else .null,
        .defaultView => return if (own) .{ .object = rt.realm.global_this } else .null,
        .activeElement => {
            const f = d.deref(d.focus);
            if (f != none and d.isConnected(f)) return w.value(shadow.retarget(d, f, id));
            return w.value(element.bodyOf(d, id));
        },
        .visibilityState => return bind.name_(rt, "visible"),
        .hidden => return .{ .bool = false },
        .scrollingElement => {
            var x = d.get(id).first;
            while (x != none and d.get(x).kind != .element) : (d.walked()) x = d.get(x).next;
            return w.value(x);
        },
        .fullscreenElement, .pointerLockElement => return .null,
        .designMode => return bind.name_(rt, "off"),
        .dir => {
            const x = element.rootOf(d, id);
            const v: []const u8 = if (x == none) "" else d.attr(x, "dir") orelse "";
            return bind.name_(rt, for ([_][]const u8{ "ltr", "rtl", "auto" }) |k| {
                if (std.ascii.eqlIgnoreCase(v, k)) break k;
            } else "");
        },
        .implementation => {
            const x = try w.wrap(id);
            if (x.extra.get(.implementation)) |o| return .{ .object = o };
            const o = (try bind.makeAs(Maker, w, .DOMImplementation, .{ .world = w, .doc = id })).object;
            x.extra.set(.implementation, o);
            return .{ .object = o };
        },
        .forms => return collection.kept(w, id, .rows, .{ .where = isForm }),
        .images => return collection.kept(w, id, .bodies, .{ .where = isImage }),
        .links => return collection.kept(w, id, .labels, .{ .where = isLink }),
        .anchors => return collection.kept(w, id, .elements, .{ .where = isAnchor }),
        .embeds, .plugins => return collection.kept(w, id, .selected_options, .{ .where = isEmbed }),
        .scripts => return collection.kept(w, id, .options, .{ .where = isScript }),
    }
}

fn isForm(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return d.isHtml(id, .form);
}
fn isImage(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return d.isHtml(id, .img);
}
fn isLink(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return (d.isHtml(id, .a) or d.isHtml(id, .area)) and d.attr(id, "href") != null;
}
fn isAnchor(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return d.isHtml(id, .a) and d.attr(id, "name") != null;
}
fn isEmbed(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return d.get(id).ns == .html and std.mem.eql(u8, d.get(id).data, "embed");
}
fn isScript(d: *const dom.Document, _: NodeId, id: NodeId) bool {
    return d.isHtml(id, .script);
}

fn setCookie(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    _ = try rt.toStr(c.arg(0));
    if (!w.told_cookies) {
        w.told_cookies = true;
        try console.line(w, .warn, "Cookie not set: cookies are not supported", 0);
    }
    return .undefined;
}

fn hasFocus(_: *Runtime, _: *const Call) Error!Value {
    return .{ .bool = true };
}

fn createEvent(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const e = try events.createLegacy(w, t.s) orelse return exception.throw(w, .NotSupportedError, "The event type '{s}' is not supported", .{t.s[0..@min(t.s.len, 100)]});
    return e.value();
}

fn createHTMLDocument(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const markup = @import("markup.zig");
    const id = try markup.document(w, "<!doctype html><html><head></head><body></body></html>", false);
    if (c.arg(0) != .undefined) {
        const t = try bind.text(rt, c.arg(0));
        defer t.deinit();
        const title = try w.pin(try node.grow(w, w.doc.createElement(.html, "title")));
        try node.insert(w, title, try w.pin(try node.grow(w, w.doc.createData(.text, t.s))), dom.none);
        const html = w.doc.get(id).last;
        try node.insert(w, w.doc.get(html).first, title, dom.none);
    }
    return w.value(id);
}

fn createDocumentType(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const maker = try bind.self(Maker, rt, c);
    try bind.need(rt, c, 3);
    var t: [3]bind.Text = undefined;
    var n: usize = 0;
    defer for (t[0..n]) |x| x.deinit();
    while (n < 3) : (n += 1) t[n] = try bind.text(rt, c.args[n]);
    if (std.mem.indexOfAny(u8, t[0].s, " \t\n\x0c\r\x00>") != null) return exception.throw(w, .InvalidCharacterError, "Not a valid doctype name", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const id = try w.pin(try node.grow(w, w.doc.createData(.doctype, t[0].s)));
    try node.grow(w, w.doc.setExtra(id, t[1].s));
    try node.grow(w, w.doc.setExtra2(id, t[2].s));
    w.doc.get(id).owner = maker.doc;
    return w.value(id);
}

fn createDocument(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 2);
    const uri: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
    defer uri.deinit();
    const name = try bind.textOrEmpty(rt, c.args[1]);
    defer name.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    w.more_documents = true;
    const id = try w.pin(try node.grow(w, w.doc.create(.{ .kind = .document })));
    try node.grow(w, w.doc.setExtra(id, if (std.mem.eql(u8, uri.s, element.uriOf(.html))) "application/xhtml+xml" else if (std.mem.eql(u8, uri.s, element.uriOf(.svg))) "image/svg+xml" else "application/xml"));
    if (!c.arg(2).isNullish()) {
        const t = try node.argument(rt, c.args[2]);
        if (w.doc.get(t).kind != .doctype) return rt.throwType("parameter 3 is not of type 'DocumentType'", .{});
        try node.insert(w, id, t, dom.none);
    }
    if (name.s.len > 0) try node.insert(w, id, try element.elementNs(w, uri.s, name.s), dom.none);
    return w.value(id);
}

fn hasFeature(_: *Runtime, _: *const Call) Error!Value {
    return .{ .bool = true };
}

fn elementFromPoint(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 2);
    const x = try bind.finite(rt, c.args[0]);
    const y = try bind.finite(rt, c.args[1]);
    const v = w.view orelse return .null;
    const outside = x < 0 or y < 0 or x > v.options.width or y > v.options.height;
    const from = if (bind.cast(@import("world.zig").Wrap, c.this)) |n| n.id else dom.Document.root;
    if (c.native().magic == 0) {
        const found = if (outside) none else try v.elementAt(@floatCast(x), @floatCast(y));
        return if (found == none) .null else w.value(shadow.retarget(w.doc, found, from));
    }
    var all: std.ArrayList(NodeId) = .empty;
    defer all.deinit(w.a);
    if (!outside) _ = try v.elementsAt(@floatCast(x), @floatCast(y), &all);
    const out = try rt.newArray(&.{});
    try rt.heap.root(&out.cell);
    var last: NodeId = none;
    var n: u32 = 0;
    for (all.items) |id| {
        const seen = shadow.retarget(w.doc, id, from);
        if (seen == last or seen == none) continue;
        last = seen;
        try out.put(rt, .{ .index = n }, try w.value(seen), .all);
        n += 1;
    }
    return .{ .object = out };
}

// ---- tables ----------------------------------------------------------------------------------------------------------------------

fn table(comptime E: type, comptime get: js.NativeFn) [std.enums.values(E).len]bind.Attribute {
    var out: [std.enums.values(E).len]bind.Attribute = undefined;
    for (std.enums.values(E), 0..) |x, i| out[i] = .{ .name = @tagName(x), .get = get, .magic = @intFromEnum(x) };
    return out;
}

fn perf(comptime p: Perf, comptime len: u32) bind.Method {
    return .{ .name = @tagName(p), .f = performance, .len = len, .magic = @intFromEnum(p) };
}

fn step(comptime m: Move, comptime len: u32) bind.Method {
    return .{ .name = @tagName(m), .f = move, .len = len, .magic = @intFromEnum(m) };
}

pub const document_attributes = blk: {
    var out = table(Doc, documentGet);
    out[@intFromEnum(Doc.cookie)].set = setCookie;
    out[@intFromEnum(Doc.dir)].set = setDir;
    const all = out;
    break :blk all;
};

fn setDir(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const doc = try node.this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    const x = element.rootOf(w.doc, doc);
    if (x != none) try element.setAttr(w, x, .none, "dir", t.s);
    return .undefined;
}

/// `write` and `writeln`, for the parser to read once the script is done. Later the page would be
/// thrown away for the new text; it is left as it is, and the console says so.
fn write(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (w.custom.parsing) return exception.throw(w, .InvalidStateError, "The parser waits for a custom element", .{});
    const here = try node.this(rt, c) == dom.Document.root;
    if (!w.may_write or !here) {
        try console.line(w, .warn, if (here) "document.write() ignored: the page has been read already" else "document.write() ignored: only the page itself can be written to", 0);
        return .undefined;
    }
    for (c.args) |v| {
        const t = try bind.text(rt, v);
        defer t.deinit();
        w.written_total += t.s.len;
        if (w.written_total > policy.limits.written) return rt.throwRange("document.write() has written too much", .{});
        try w.written.ensureUnusedCapacity(w.a, t.s.len);
        for (t.s, 0..) |ch, i| {
            if (ch == '\n' and i > 0 and t.s[i - 1] == '\r') continue;
            try w.written.append(w.a, if (ch == '\r') '\n' else ch);
        }
    }
    if (c.native().magic == 1) try w.written.append(w.a, '\n');
    return .undefined;
}

/// `open` and `close` around such writes change nothing.
fn openOrClose(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (w.custom.parsing) return exception.throw(w, .InvalidStateError, "The parser waits for a custom element", .{});
    return if (c.native().magic == 1) c.this else .undefined;
}

/// Of documents and shadow roots.
pub const tree_methods = [_]bind.Method{ .{ .name = "elementFromPoint", .f = elementFromPoint, .len = 2 }, .{ .name = "elementsFromPoint", .f = elementFromPoint, .len = 2, .magic = 1 } };
pub const document_methods = [_]bind.Method{
    .{ .name = "write", .f = write, .magic = 0 },
    .{ .name = "writeln", .f = write, .magic = 1 },
    .{ .name = "open", .f = openOrClose, .magic = 1 },
    .{ .name = "close", .f = openOrClose, .magic = 2 },
    .{ .name = "hasFocus", .f = hasFocus },
    .{ .name = "createEvent", .f = createEvent, .len = 1 },
};

pub const window_attributes = blk: {
    var out = table(Single, single);
    out[@intFromEnum(Single.location)].set = setLocation;
    out[@intFromEnum(Single.location)].set_magic = @intFromEnum(address.Part.href);
    out[@intFromEnum(Single.location)].unforgeable = true;
    for ([_]Single{ .screen, .performance, .visualViewport }) |x| out[@intFromEnum(x)].set = replaceSingle;
    const all = out;
    var win = table(Win, windowGet);
    win[@intFromEnum(Win.top)].unforgeable = true;
    for ([_]Win{ .event, .origin, .length, .name, .status, .frames, .parent, .opener }) |x| win[@intFromEnum(x)].set = windowSet;
    const more = win;
    break :blk all ++ more;
};

pub const window_methods = [_]bind.Method{
    .{ .name = "matchMedia", .f = matchMedia, .len = 1 },
    .{ .name = "alert", .f = unanswered, .magic = 0 },
    .{ .name = "confirm", .f = unanswered, .magic = 1 },
    .{ .name = "prompt", .f = unanswered, .magic = 2 },
    .{ .name = "print", .f = unanswered, .magic = 3 },
    .{ .name = "open", .f = unanswered, .magic = 4 },
    .{ .name = "focus", .f = nothing },
    .{ .name = "blur", .f = nothing },
    .{ .name = "stop", .f = stop },
    .{ .name = "close", .f = nothing },
};

pub const interfaces = [_]bind.Interface{
    .{
        .id = .Location,
    },
    .{
        .id = .History,
        .attributes = &.{
            .{ .name = "length", .get = historyGet, .magic = 0 },
            .{ .name = "state", .get = historyGet, .magic = 1 },
            .{ .name = "scrollRestoration", .get = historyGet, .set = setScrollRestoration, .magic = 2 },
        },
        .methods = &.{ step(.back, 0), step(.forward, 0), step(.go, 0), step(.pushState, 2), step(.replaceState, 2) },
    },
    .{ .id = .Navigator, .attributes = &table(Nav, navigator), .methods = &.{.{ .name = "javaEnabled", .f = javaEnabled }} },
    .{ .id = .Screen, .attributes = &table(Size, screen) },
    .{ .id = .VisualViewport, .parent = .EventTarget, .attributes = &table(Viewport, viewport) },
    .{
        .id = .Performance,
        .parent = .EventTarget,
        .attributes = &.{.{ .name = "timeOrigin", .get = performance, .magic = @intFromEnum(Perf.timeOrigin) }},
        .methods = &.{ perf(.now, 0), perf(.mark, 1), perf(.measure, 1), perf(.clearMarks, 0), perf(.clearMeasures, 0), perf(.getEntries, 0), perf(.getEntriesByName, 1), perf(.getEntriesByType, 1), perf(.toJSON, 0) },
    },
    .{
        .id = .MediaQueryList,
        .parent = .EventTarget,
        .attributes = &.{ .{ .name = "matches", .get = queryGet, .magic = 0 }, .{ .name = "media", .get = queryGet, .magic = 1 } },
        .methods = &.{ .{ .name = "addListener", .f = queryListen, .len = 1, .magic = 0 }, .{ .name = "removeListener", .f = queryListen, .len = 1, .magic = 1 } },
    },
    .{ .id = .DOMImplementation, .methods = &.{ .{ .name = "hasFeature", .f = hasFeature }, .{ .name = "createHTMLDocument", .f = createHTMLDocument }, .{ .name = "createDocument", .f = createDocument, .len = 2 }, .{ .name = "createDocumentType", .f = createDocumentType, .len = 3 } } },
};

fn javaEnabled(_: *Runtime, _: *const Call) Error!Value {
    return .{ .bool = false };
}
