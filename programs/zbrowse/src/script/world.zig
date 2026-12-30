//! One page and one engine: which object stands for which node, and what of both is alive.
//!
//! There is one collector, the engine's. A node lives while its tree does, and a tree lives while
//! it is the document, while the parser or native code holds a node of it, or while a script
//! holds an object of any node in it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const bind = @import("bind.zig");
const policy = @import("policy.zig");
const host = @import("host.zig");
const abort = @import("abort.zig");
const loader = @import("loader.zig");
const request = @import("request.zig");
const address = @import("address.zig");
const input = @import("input.zig");
const window = @import("window.zig");
const console = @import("console.zig");
const events = @import("events.zig");
const Loop = @import("loop.zig").Loop;
const observer = @import("observer.zig");
const custom = @import("custom.zig");
const Url = @import("../url.zig").Url;
const View = @import("view.zig").View;
const handlers = @import("handlers.zig");
const select = @import("select.zig");
const js = bind.js;
const NodeId = dom.NodeId;

pub const Wrap = struct {
    world: *World,
    base: bind.Base = .{},
    id: NodeId,
    /// `click()` is under way.
    clicking: bool = false,
    /// Set once it is a custom element, or its constructor has failed.
    custom: ?*custom.Definition = null,
    custom_failed: bool = false,
    /// Its constructor has got as far as `HTMLElement`.
    begun: bool = false,
    /// Objects that belong to the node and are the same each time: `style`, `classList`, …
    extra: std.EnumArray(Extra, ?*js.Object) = .initFill(null),

    /// Those that look at this node, and live while it does.
    observers: std.ArrayList(*js.Object) = .empty,

    pub const Extra = enum { style, class_list, attributes, dataset, children, child_nodes, options, elements, sheet, adopted, rel_list, part, rows, bodies, labels, implementation, files, selected_options, internals };

    pub const naming = @import("collection.zig").form_names;

    pub fn trace(w: *Wrap, h: *js.Heap) void {
        for (w.extra.values) |o| if (o) |x| h.visit(&x.cell);
        for (w.observers.items) |o| h.visit(&o.cell);
        w.world.keepTree(h, w.id);
    }

    pub fn deinit(w: *Wrap) void {
        w.observers.deinit(w.world.a);
        if (w.id < w.world.wraps.items.len and w.world.wraps.items[w.id] == w) w.world.wraps.items[w.id] = null;
    }
};

pub const World = struct {
    a: Allocator,
    rt: *js.Runtime,
    doc: *dom.Document,
    host: host.Host,
    protos: Protos = .{},
    constructors: Protos = .{},
    /// By node number.
    wraps: std.ArrayList(?*Wrap) = .empty,
    /// Nodes native code is at work on. Used like `Heap.temps`.
    pins: std.ArrayList(NodeId) = .empty,
    toggles: std.ArrayList(@import("html.zig").Toggle) = .empty,
    toggle_serial: u32 = 0,
    /// Slots whose `slotchange` is still to come.
    slots_changed: std.ArrayList(dom.Ref) = .empty,
    /// The trees whose `adoptedStyleSheets` a script has seen, and what was in them last.
    adopters: std.ArrayList(dom.Ref) = .empty,
    adopted_seen: u64 = 0,
    /// Numbers for the states of sheets that scripts made, and for the readings of `adoptedStyleSheets`.
    editions: u64 = 0,
    /// A script chose nothing in some list: `selectedIndex = -1`.
    cleared_select: bool = false,
    /// The parser of the page, while it has not reached the end.
    parser: ?*parser.Parser = null,
    /// Marks of the collection under way.
    epoch: u32 = 0,
    /// Goes up with every change that could be seen or measured.
    version: u64 = 0,
    window: bind.Base = .{},
    selectors: select.Cache = undefined,
    /// Of the console: lines written, how far groups are indented, counters and timers.
    lines: u32 = 0,
    indent: u32 = 0,
    counts: std.StringHashMapUnmanaged(f64) = .empty,
    timers: std.StringHashMapUnmanaged(f64) = .empty,
    /// `window.event`.
    event: ?*js.Object = null,
    /// Events under way, one inside the other.
    dispatching: u32 = 0,
    /// Number of the last listener added.
    serial: u64 = 0,
    /// Calls from the browser into scripts, one inside the other.
    depth: u32 = 0,
    /// What clicks do besides calling listeners. Null: nothing yet in this page.
    activation: ?*const Activation = null,
    /// Whether the running script has had its time.
    interrupt: ?*const fn (w: *World) bool = null,
    /// Sets the limits for work that no task of the page began.
    start: ?*const fn (w: *World) void = null,
    /// Nodes gone past since that was last charged.
    steps: u64 = 0,
    /// How many of them have been charged for.
    paid: u64 = 0,
    /// The most that was charged at one time, for tests.
    longest: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},
    owner: ?*anyopaque = null,
    loop: Loop = .{},
    motion: @import("motion.zig").Motion = .{},
    net: request.Net = .{},
    loader: loader.Loader = .{},
    watch: observer.Watch = .{},
    custom: custom.Registry = .{},
    /// From `URL.createObjectURL`, by address.
    object_urls: std.StringArrayHashMapUnmanaged(*js.Object) = .empty,
    /// While a script or a timer holds them.
    animations: std.ArrayList(*@import("animation.zig").Animation) = .empty,
    /// Scripts have made `script` elements that may still have to run.
    loose_scripts: bool = false,
    object_freeze: ?*js.Object = null,
    /// Open `BroadcastChannel`s.
    channels: std.ArrayList(*js.Object) = .empty,
    json_parse: ?*js.Object = null,
    json_stringify: ?*js.Object = null,
    ready: Ready = .loading,
    /// The page's address, as `location` shows it.
    page_url: *const Url = &.{ .scheme = "about", .path = "blank", .is_opaque = true },
    /// The page may load files of its own origin, but not read them.
    reads_nothing: bool = false,
    /// Rejected promises nobody has handled so far.
    rejections: std.ArrayList(Rejection) = .empty,
    /// Promises the page was told of, the latest last, in case they are handled after all.
    told: std.ArrayList(Rejection) = .empty,
    /// Forms whose `formdata` event is under way.
    collecting: std.ArrayList(NodeId) = .empty,
    /// Where the button that was pressed last sends its form from, for one that is a picture.
    spot: struct { button: dom.Ref = .{}, x: i32 = 0, y: i32 = 0 } = .{},
    /// Microtasks are being run.
    in_checkpoint: bool = false,
    /// An exception is being told to the page.
    in_report: bool = false,
    /// Where the source of each script came from.
    scripts: std.ArrayList(Script) = .empty,
    view: ?*View = null,
    history: window.History = .{},
    singles: std.EnumArray(window.Single, ?*js.Object) = .initFill(null),
    /// The getter that every event has as a property of its own.
    is_trusted: ?*js.Object = null,
    /// How every document reads and sets its `location`.
    location_access: [2]?*js.Object = .{ null, null },
    /// The body whose attributes have become the window's handlers.
    body_told: dom.Ref = .{},
    /// `NodeIterator`s that scripts hold: they step aside when their node goes.
    iterators: std.ArrayList(*@import("range.zig").Walker) = .empty,
    /// All that scripts hold: they follow what happens to the tree.
    ranges: std.ArrayList(*@import("range.zig").Range) = .empty,
    selection: ?*js.Object = null,
    /// Scripts have made documents besides the page.
    more_documents: bool = false,
    /// Of `matchMedia`, while a script holds them.
    queries: std.ArrayList(*window.Query) = .empty,
    /// Who puts the window back where it was when the page moves in its history.
    scroll_by_page: ByPage = .auto,
    /// The document's base address, and the version it is from.
    base_seen: ?u64 = null,
    input: input.State = .{},
    /// The focused field was typed in since its last `change`.
    input_typed: bool = false,
    told_cookies: bool = false,
    told_canvas: bool = false,
    /// How far the window is scrolled, and whether that is still to be told to the page.
    scroll: [2]f32 = .{ 0, 0 },
    scrolled: bool = false,
    /// `document.currentScript`.
    current_script: dom.Ref = .{},
    /// From `document.write`, while a script the parser waits for is running. The parser reads it
    /// when the script is done.
    written: std.ArrayList(u8) = .empty,
    written_total: usize = 0,
    may_write: bool = false,
    on_abort: ?*const fn (w: *World, s: *abort.Signal) bind.Error!void = null,
    /// Told of exceptions no script caught.
    on_error: ?*const fn (w: *World, v: js.Value) bind.Error!void = null,

    pub const ByPage = enum { auto, manual };

    /// `document.readyState`.
    pub const Ready = enum { loading, interactive, complete };

    const Rejection = struct { promise: js.Value, reason: js.Value };

    pub const Script = struct {
        source: *js.string.String,
        /// Owned by the world.
        name: []const u8,
        /// The line of the file its first line is.
        line: u32,
        /// What its imports are relative to, or empty for the document's own. Owned by the world.
        base: []const u8,
    };

    pub const Activation = struct {
        begin: *const fn (w: *World, e: *events.Event, path: []const events.Step) bind.Error!?u64,
        /// `from` is where the event was sent.
        end: *const fn (w: *World, e: *events.Event, state: u64, from: *js.Object) bind.Error!void,
    };

    pub const Protos = struct {
        of: std.EnumArray(bind.Id, ?*js.Object) = .initFill(null),

        pub fn get(p: *const Protos, id: bind.Id) ?*js.Object {
            return p.of.get(id);
        }
        pub fn set(p: *Protos, id: bind.Id, o: *js.Object) void {
            p.of.set(id, o);
        }
    };

    /// `w` must stay where it is: the engine keeps its address.
    pub fn init(w: *World, gpa: Allocator, doc: *dom.Document, h: host.Host) error{OutOfMemory}!void {
        var seed: [4]u8 = undefined;
        h.random(h.ctx, &seed);
        const rt = try js.Runtime.create(gpa, .{
            .host = .{ .ctx = w, .now = now, .tz_offset = if (h.zone != null) zone else null, .random = random, .interrupt = interrupted, .roots = roots, .marked = marked, .rejection = rejected, .load_module = loader.get, .import_module = loader.import, .import_meta = loader.meta },
            .memory_limit = policy.limits.memory,
            .instruction_limit = policy.limits.task_work,
            .max_frames = policy.limits.calls,
            .native_stack = policy.limits.native_stack,
            .hash_seed = std.mem.readInt(u32, &seed, .little),
        });
        w.* = .{ .a = rt.gpa, .rt = rt, .doc = doc, .host = h };
        w.window.object = rt.realm.global;
        w.selectors = .init(rt.gpa);
        doc.heap = rt.gpa;
        doc.asks = .{ .ctx = w, .f = @import("forms.zig").hasState, .named = @import("internals.zig").hasState, .around = around };
    }

    pub fn deinit(w: *World) void {
        w.doc.releaseHeap();
        w.doc.asks = null;
        // Objects are finalized by the engine's end, and look at the table.
        const wraps = w.wraps;
        w.wraps = .empty;
        var left = wraps;
        left.deinit(w.a);
        w.pins.deinit(w.a);
        w.toggles.deinit(w.a);
        w.slots_changed.deinit(w.a);
        w.adopters.deinit(w.a);
        w.window.listeners.deinit(w.a);
        w.selectors.deinit();
        w.loop.deinit(w);
        w.net.deinit(w);
        w.loader.deinit(w);
        w.watch.deinit(w);
        w.custom.deinit(w);
        for (w.object_urls.keys()) |k| w.a.free(k);
        w.object_urls.deinit(w.a);
        w.channels.deinit(w.a);
        w.written.deinit(w.a);
        const ranges = w.ranges;
        w.ranges = .empty;
        var k = ranges;
        k.deinit(w.a);
        w.motion.deinit(w);
        w.motion = .{};
        const playing = w.animations;
        w.animations = .empty;
        var l = playing;
        l.deinit(w.a);
        const walking = w.iterators;
        w.iterators = .empty;
        var i = walking;
        i.deinit(w.a);
        w.history.deinit(w);
        w.input.deinit(w);
        const queries = w.queries;
        w.queries = .empty;
        var q = queries;
        q.deinit(w.a);
        w.rejections.deinit(w.a);
        w.told.deinit(w.a);
        w.collecting.deinit(w.a);
        for (w.scripts.items) |s| {
            w.a.free(s.name);
            w.a.free(s.base);
        }
        w.scripts.deinit(w.a);
        console.deinit(w);
        w.rt.destroy();
    }

    /// Milliseconds since the page began, no finer than scripts may measure.
    pub fn time(w: *World) f64 {
        return @floor(w.host.now(w.host.ctx) * 10) / 10;
    }

    /// What addresses in the page are relative to: the first `base` with an `href`, or the page.
    pub fn base(w: *World) error{OutOfMemory}!*const Url {
        const v = w.view orelse return w.page_url;
        const p = v.page;
        if (w.base_seen == w.version) return &p.base;
        const d = w.doc;
        var href: ?[]const u8 = null;
        if (d.has_base) {
            var c = d.nextInTree(dom.Document.root, dom.Document.root);
            while (c != dom.none and href == null) : (c = d.nextInTree(c, dom.Document.root)) if (d.isHtml(c, .base)) {
                href = d.attr(c, "href");
            };
        }
        var arena: std.heap.ArenaAllocator = .init(w.a);
        defer arena.deinit();
        const want = if (href) |s| @import("../url.zig").parse(arena.allocator(), s, w.page_url) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUrl => w.page_url.*,
        } else w.page_url.*;
        const now_ = try p.base.toString(arena.allocator());
        const new = try want.toString(arena.allocator());
        w.base_seen = w.version;
        if (std.mem.eql(u8, now_, new) or w.history.bytes + new.len > policy.limits.address_bytes) return &p.base;
        w.history.bytes += new.len;
        p.base = try address.copy(p.arena.allocator(), &want);
        return &p.base;
    }

    /// Run a classic script whose first line is line `line` of the file `name`, and whose imports are
    /// relative to `base_`.
    pub fn runSource(w: *World, source: []const u8, name: []const u8, line: u32, base_: []const u8) bind.Error!js.Value {
        const s = try js.string.fromUtf8(w.rt, source);
        try w.rt.heap.root(&s.cell);
        try w.addScript(s, name, line, base_);
        return js.runScript(w.rt, try js.compiler.compile(w.rt, s, .{}));
    }

    /// Remember where a source is from, for messages. Past the first thousand they are forgotten:
    /// a page can make scripts without end.
    pub fn addScript(w: *World, s: *js.string.String, name: []const u8, line: u32, base_: []const u8) bind.Error!void {
        if (w.scripts.items.len >= 1000) return;
        const own = try w.a.dupe(u8, name);
        errdefer w.a.free(own);
        const at = try w.a.dupe(u8, base_);
        errdefer w.a.free(at);
        try w.scripts.append(w.a, .{ .source = s, .name = own, .line = line, .base = at });
    }

    pub fn scriptOf(w: *const World, s: *const js.string.String) ?*const Script {
        for (w.scripts.items) |*x| if (x.source == s) return x;
        return null;
    }

    fn of(ctx: ?*anyopaque) *World {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn now(ctx: ?*anyopaque) f64 {
        const w = of(ctx);
        return @floor(w.host.epoch + w.host.now(w.host.ctx));
    }

    fn zone(ctx: ?*anyopaque, ms: f64, is_local: bool) f64 {
        const w = of(ctx);
        return w.host.zone.?(w.host.ctx, ms, is_local);
    }

    fn interrupted(ctx: ?*anyopaque) bool {
        const w = of(ctx);
        return if (w.interrupt) |f| f(w) else false;
    }

    fn random(ctx: ?*anyopaque) u64 {
        const w = of(ctx);
        var b: [8]u8 = undefined;
        w.host.random(w.host.ctx, &b);
        return std.mem.readInt(u64, &b, .little);
    }

    // ---- nodes ---------------------------------------------------------------------------------------

    pub fn pin(w: *World, id: NodeId) error{OutOfMemory}!NodeId {
        try w.pins.append(w.a, id);
        return id;
    }

    /// The object of a node, the same one for as long as anything can tell. Rooted.
    pub fn wrap(w: *World, id: NodeId) bind.Error!*Wrap {
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| {
            try w.rt.heap.root(&x.base.object.cell);
            return x;
        };
        const m = w.pins.items.len;
        defer w.pins.shrinkRetainingCapacity(m);
        _ = try w.pin(id);
        if (id >= w.wraps.items.len) try w.wraps.appendNTimes(w.a, null, id + 1 - w.wraps.items.len);
        const x = try bind.makeAs(Wrap, w, if (w.doc.hostOf(id) != dom.none) .ShadowRoot else interfaceOf(w.doc.get(id)), .{ .world = w, .id = id });
        w.wraps.items[id] = x;
        if (w.doc.isHtml(id, .form) or w.doc.isHtml(id, .select)) x.base.object.data.host.tag = &bind.Class(Wrap).naming.class;
        if (w.doc.get(id).kind == .document) try window.putLocation(w, x.base.object);
        if (w.doc.get(id).kind == .element) try handlers.adopt(w, id, &x.base);
        return x;
    }

    pub fn value(w: *World, id: NodeId) bind.Error!js.Value {
        return if (id == dom.none) .null else .{ .object = (try w.wrap(id)).base.object };
    }

    pub fn baseOf(w: *World, v: js.Value) ?*bind.Base {
        if (v != .object) return null;
        if (v.object == w.rt.realm.global or v.object == w.rt.realm.global_this) return &w.window;
        return bind.baseIn(v.object);
    }

    // ---- calls into scripts --------------------------------------------------------------------------

    /// Call `f` as the browser does: an exception is reported and gives null, and promise jobs run
    /// once no script is left on the stack.
    pub fn callback(w: *World, f: js.Value, this: js.Value, args: []const js.Value) bind.Error!?js.Value {
        w.depth += 1;
        const r: ?js.Value = w.rt.call(f, this, args) catch |e| blk: {
            errdefer w.depth -= 1;
            if (e != error.Throw) return e;
            try w.report(try w.rt.catchValue());
            break :blk null;
        };
        w.depth -= 1;
        if (r) |v| try w.rt.rootValue(v);
        try w.checkpoint();
        return r;
    }

    /// The same for a callback interface: its method is looked up at each call.
    pub fn callMember(w: *World, o: *js.Object, name: []const u8, args: []const js.Value) bind.Error!?js.Value {
        const f = o.get(w.rt, try bind.keyOf(w.rt, name)) catch |e| {
            if (e != error.Throw) return e;
            try w.report(try w.rt.catchValue());
            return null;
        };
        return w.callback(f, .{ .object = o }, args);
    }

    /// HTML's microtask checkpoint.
    pub fn checkpoint(w: *World) bind.Error!void {
        if (w.depth > 0 or w.rt.nframes > 0 or w.in_checkpoint) return;
        w.in_checkpoint = true;
        defer w.in_checkpoint = false;
        // A timer set in a microtask is not set by the timer that ran before.
        const level = w.loop.level;
        w.loop.level = 0;
        defer w.loop.level = level;
        try w.rt.runJobs();
        // Whoever handles a rejection before the next task has handled it.
        if (w.rejections.items.len > 0) try w.loop.post(w, .{ .run = notify });
    }

    /// An exception no script caught: to the page's `error` listeners, then to the console.
    pub fn report(w: *World, v: js.Value) bind.Error!void {
        const rt = w.rt;
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        try rt.rootValue(v);
        if (!w.in_report and w.window.listeners.items.len > 0) {
            w.in_report = true;
            defer w.in_report = false;
            const e = try events.create(w, .ErrorEvent, "error", .{ .cancelable = true });
            const s = try console.show(w, v);
            defer w.a.free(s);
            const line = try std.mem.concat(w.a, u8, &.{ "Uncaught ", s });
            defer w.a.free(line);
            const at = console.placeOfError(w, v);
            e.set(.ErrorEvent, "message", try bind.string(rt, line));
            // A script in the page has no name of its own.
            const file = if (at.name.len > 0 or at.line == 0) try w.a.dupe(u8, at.name) else try w.page_url.toString(w.a);
            defer w.a.free(file);
            e.set(.ErrorEvent, "filename", try bind.string(rt, file));
            e.set(.ErrorEvent, "lineno", bind.number(at.line));
            e.set(.ErrorEvent, "colno", bind.number(at.column));
            e.set(.ErrorEvent, "error", v);
            if (!try events.dispatch(w, e, w.window.object)) return;
        }
        if (w.on_error) |f| try f(w, v);
    }

    fn rejected(ctx: ?*anyopaque, _: *js.Runtime, p: js.Value, reason: js.Value, handled: bool) void {
        const w = of(ctx);
        if (!handled) {
            // Without memory for the note the page is about to be ended for that anyway.
            w.rejections.append(w.a, .{ .promise = p, .reason = reason }) catch {};
            return;
        }
        for (w.rejections.items, 0..) |r, i| if (r.promise.object == p.object) {
            _ = w.rejections.orderedRemove(i);
            return;
        };
        for (w.told.items, 0..) |r, i| if (r.promise.object == p.object) {
            w.loop.post(w, .{ .run = handledLate, .a = r.promise, .b = r.reason }) catch return;
            _ = w.told.orderedRemove(i);
            return;
        };
    }

    fn handledLate(w: *World, p: js.Value, reason: js.Value) bind.Error!void {
        const e = try events.create(w, .PromiseRejectionEvent, "rejectionhandled", .{});
        e.set(.PromiseRejectionEvent, "promise", p);
        e.set(.PromiseRejectionEvent, "reason", reason);
        _ = try events.dispatch(w, e, w.window.object);
    }

    fn notify(w: *World, _: js.Value, _: js.Value) bind.Error!void {
        const rt = w.rt;
        while (w.rejections.items.len > 0) {
            const r = w.rejections.orderedRemove(0);
            const m = rt.heap.mark();
            defer rt.heap.release(m);
            try rt.rootValue(r.promise);
            try rt.rootValue(r.reason);
            const e = try events.create(w, .PromiseRejectionEvent, "unhandledrejection", .{ .cancelable = true });
            e.set(.PromiseRejectionEvent, "promise", r.promise);
            e.set(.PromiseRejectionEvent, "reason", r.reason);
            if (try events.dispatch(w, e, w.window.object)) if (w.on_error) |f| try f(w, r.reason);
            if (r.promise.object.data.promise.handled) continue;
            if (w.told.items.len >= policy.limits.told_rejections) _ = w.told.orderedRemove(0);
            try w.told.append(w.a, r);
        }
    }

    // ---- collection ----------------------------------------------------------------------------------

    fn roots(ctx: ?*anyopaque, h: *js.Heap) void {
        const w = of(ctx);
        w.epoch +%= 1;
        // 0 is what new nodes carry.
        if (w.epoch == 0) w.epoch = 1;
        for ([_]*const Protos{ &w.protos, &w.constructors }) |p| for (p.of.values) |o| if (o) |x| h.visit(&x.cell);
        w.window.trace(h);
        for (w.scripts.items) |s| h.visit(&s.source.cell);
        w.loop.trace(h);
        w.net.trace(h);
        w.loader.trace(h);
        w.watch.trace(h);
        w.custom.trace(w, h);
        for (w.object_urls.values()) |o| h.visit(&o.cell);
        for ([_]?*js.Object{ w.json_parse, w.json_stringify, w.object_freeze }) |o| if (o) |x| h.visit(&x.cell);
        for (w.channels.items) |o| h.visit(&o.cell);
        w.history.trace(h);
        for (w.singles.values) |o| if (o) |x| h.visit(&x.cell);
        for ([_]?*js.Object{ w.is_trusted, w.selection, w.location_access[0], w.location_access[1] }) |o| if (o) |x| h.visit(&x.cell);
        // One that listens may be all that is left of what a script asked for.
        for (w.queries.items) |q| if (q.base.listeners.items.len > 0) h.visit(&q.base.object.cell);
        for ([_][]Rejection{ w.rejections.items, w.told.items }) |list| for (list) |r| {
            h.visitValue(r.promise);
            h.visitValue(r.reason);
        };
        if (w.event) |o| h.visit(&o.cell);
        w.keepTree(h, 0);
        w.keepTree(h, w.custom.parsed);
        for (w.pins.items) |id| w.keepTree(h, id);
        for ([_]dom.Ref{ w.doc.focus, w.doc.hover, w.doc.active, w.current_script, w.input.pressed, w.input.armed }) |r| w.keepTree(h, w.doc.deref(r));
        if (w.view) |v| for (v.loose.items) |r| w.keepTree(h, w.doc.deref(r));
        if (w.parser) |p| {
            const held = p.held();
            for (held.lists) |l| for (l) |id| w.keepTree(h, id);
            for (held.single) |id| w.keepTree(h, id);
            for (p.puts.items) |x| for ([_]NodeId{ x.parent, x.id, x.prev, x.next }) |id| w.keepTree(h, id);
        }
    }

    /// Charge for the nodes that were gone past.
    pub fn worked(w: *World) bind.Error!void {
        const n = w.steps -% w.paid;
        w.paid = w.steps;
        if (builtin.is_test) w.longest = @max(w.longest, n);
        try w.rt.tick(n);
    }

    /// Go into the engine for something that is not a task of the page's, with limits of its own.
    /// `rt.leave` ends it.
    pub fn enter(w: *World) void {
        if (w.rt.entry_depth == 0) if (w.start) |f| f(w);
        w.rt.enter();
    }

    /// The same around many questions of style rules, so that all share one limit.
    fn around(ctx: *anyopaque, on: bool) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        if (on) w.enter() else w.rt.leave();
    }

    /// The same where nothing can fail; the next step of the script does.
    pub fn noteWork(w: *World) void {
        if (builtin.is_test) w.longest = @max(w.longest, w.steps -% w.paid);
        w.rt.charge(w.steps -% w.paid);
        w.paid = w.steps;
    }

    /// Mark the whole tree `id` is in, with the contents of its templates and the objects that
    /// stand for its nodes. Without recursion: a script chooses how deep a tree is.
    pub fn keepTree(w: *World, h: *js.Heap, id: NodeId) void {
        const d = w.doc;
        if (id == dom.none or d.get(id).kind == .free or d.get(id).mark == w.epoch) return;
        var top = id;
        while (true) {
            const n = d.get(top);
            const up = if (n.parent != dom.none) n.parent else n.host;
            if (up == dom.none) break;
            top = up;
            h.visited += 1;
        }
        var list = top;
        d.get(top).gray = dom.none;
        const owner = d.get(top).owner;
        if (owner != top and d.get(owner).kind == .document and d.get(owner).mark != w.epoch) {
            d.get(owner).gray = top;
            list = owner;
        }
        while (list != dom.none) {
            const root = list;
            list = d.get(root).gray;
            var n = root;
            while (n != dom.none) : (n = d.nextInTree(n, root)) {
                const x = d.get(n);
                x.mark = w.epoch;
                h.visited += 1;
                if (n < w.wraps.items.len) if (w.wraps.items[n]) |o| h.visit(&o.base.object.cell);
                for ([_]NodeId{ x.content, d.shadowOf(n) }) |more| if (more != dom.none and d.get(more).mark != w.epoch) {
                    d.get(more).gray = list;
                    list = more;
                };
            }
        }
    }

    fn marked(ctx: ?*anyopaque, h: *js.Heap) void {
        const w = of(ctx);
        for (w.doc.nodes.items, 0..) |*n, i| {
            if (n.kind == .free or n.mark == w.epoch) continue;
            if (i < w.wraps.items.len) if (w.wraps.items[i]) |x| {
                // Its object dies in this same collection.
                std.debug.assert(!x.base.object.cell.marked);
                w.wraps.items[i] = null;
            };
            w.doc.destroy(@intCast(i));
        }
        h.visited += w.doc.nodes.items.len / 8;
    }
};

pub fn interfaceOf(n: *const dom.Node) bind.Id {
    return switch (n.kind) {
        .document => .HTMLDocument,
        .fragment => .DocumentFragment,
        .doctype => .DocumentType,
        .text => if (n.extra.len > 0) .CDATASection else .Text,
        .comment => .Comment,
        .pi => .ProcessingInstruction,
        .free => unreachable,
        .element => switch (n.ns) {
            .math => .MathMLElement,
            .svg => @import("svg.zig").interfaceOf(n.data),
            .other => .Element,
            .html => ofTag(n.data),
        },
    };
}

fn ofTag(name: []const u8) bind.Id {
    return tags.get(name) orelse if (std.mem.indexOfScalar(u8, name, '-') != null) .HTMLElement else .HTMLUnknownElement;
}

const tags = blk: {
    const I = bind.Id;
    const L = struct { []const u8, I };
    const plain = .{ "abbr", "acronym", "address", "article", "aside", "b", "basefont", "bdi", "bdo", "big", "center", "cite", "code", "dd", "dfn", "dt", "em", "figcaption", "figure", "footer", "header", "hgroup", "i", "kbd", "main", "mark", "nav", "noembed", "noframes", "noscript", "nobr", "plaintext", "rb", "rp", "rt", "rtc", "ruby", "s", "samp", "search", "section", "small", "strike", "strong", "sub", "summary", "sup", "tt", "u", "var", "wbr" };
    const special = [_]L{
        .{ "a", .HTMLAnchorElement },             .{ "area", .HTMLAreaElement },         .{ "audio", .HTMLAudioElement },
        .{ "base", .HTMLBaseElement },            .{ "blockquote", .HTMLQuoteElement },  .{ "body", .HTMLBodyElement },
        .{ "br", .HTMLBRElement },                .{ "button", .HTMLButtonElement },     .{ "canvas", .HTMLCanvasElement },
        .{ "caption", .HTMLTableCaptionElement }, .{ "col", .HTMLTableColElement },      .{ "colgroup", .HTMLTableColElement },
        .{ "data", .HTMLDataElement },            .{ "datalist", .HTMLDataListElement }, .{ "del", .HTMLModElement },
        .{ "dir", .HTMLDirectoryElement },        .{ "font", .HTMLFontElement },         .{ "frame", .HTMLFrameElement },
        .{ "frameset", .HTMLFrameSetElement },    .{ "marquee", .HTMLMarqueeElement },
        .{ "details", .HTMLDetailsElement },      .{ "dialog", .HTMLDialogElement },     .{ "div", .HTMLDivElement },
        .{ "dl", .HTMLDListElement },             .{ "embed", .HTMLEmbedElement },       .{ "fieldset", .HTMLFieldSetElement },
        .{ "form", .HTMLFormElement },            .{ "h1", .HTMLHeadingElement },        .{ "h2", .HTMLHeadingElement },
        .{ "h3", .HTMLHeadingElement },           .{ "h4", .HTMLHeadingElement },        .{ "h5", .HTMLHeadingElement },
        .{ "h6", .HTMLHeadingElement },           .{ "head", .HTMLHeadElement },         .{ "hr", .HTMLHRElement },
        .{ "html", .HTMLHtmlElement },            .{ "iframe", .HTMLIFrameElement },     .{ "img", .HTMLImageElement },
        .{ "input", .HTMLInputElement },          .{ "ins", .HTMLModElement },           .{ "label", .HTMLLabelElement },
        .{ "legend", .HTMLLegendElement },        .{ "li", .HTMLLIElement },             .{ "link", .HTMLLinkElement },
        .{ "listing", .HTMLPreElement },          .{ "map", .HTMLMapElement },           .{ "menu", .HTMLMenuElement },
        .{ "meta", .HTMLMetaElement },            .{ "meter", .HTMLMeterElement },       .{ "object", .HTMLObjectElement },
        .{ "ol", .HTMLOListElement },             .{ "optgroup", .HTMLOptGroupElement }, .{ "option", .HTMLOptionElement },
        .{ "output", .HTMLOutputElement },        .{ "p", .HTMLParagraphElement },       .{ "picture", .HTMLPictureElement },
        .{ "pre", .HTMLPreElement },              .{ "progress", .HTMLProgressElement }, .{ "q", .HTMLQuoteElement },
        .{ "script", .HTMLScriptElement },        .{ "select", .HTMLSelectElement },     .{ "slot", .HTMLSlotElement },
        .{ "source", .HTMLSourceElement },        .{ "span", .HTMLSpanElement },         .{ "style", .HTMLStyleElement },
        .{ "table", .HTMLTableElement },          .{ "tbody", .HTMLTableSectionElement }, .{ "td", .HTMLTableCellElement },
        .{ "template", .HTMLTemplateElement },    .{ "textarea", .HTMLTextAreaElement }, .{ "tfoot", .HTMLTableSectionElement },
        .{ "th", .HTMLTableCellElement },         .{ "thead", .HTMLTableSectionElement }, .{ "time", .HTMLTimeElement },
        .{ "title", .HTMLTitleElement },          .{ "tr", .HTMLTableRowElement },       .{ "track", .HTMLTrackElement },
        .{ "ul", .HTMLUListElement },             .{ "video", .HTMLVideoElement },       .{ "xmp", .HTMLPreElement },
    };
    var list: [plain.len + special.len]L = undefined;
    for (plain, 0..) |n, i| list[i] = .{ n, .HTMLElement };
    for (special, 0..) |x, i| list[plain.len + i] = x;
    @setEvalBranchQuota(20_000);
    break :blk std.StaticStringMap(I).initComptime(list);
};
