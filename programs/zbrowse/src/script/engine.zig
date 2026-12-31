//! A page with its scripts switched on: loads it, runs what it says to run, and keeps scripts
//! within `policy.limits`. A script that breaks a limit ends all scripts of its page; the page
//! itself stays as it was at that moment and can still be laid out and read.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const charset = @import("../charset.zig");
const url_mod = @import("../url.zig");
const page_mod = @import("../page.zig");
const text = @import("../text.zig");
const bind = @import("bind.zig");
const console = @import("console.zig");
const events = @import("events.zig");
const host = @import("host.zig");
const input = @import("input.zig");
const interfaces = @import("interfaces.zig");
const loader = @import("loader.zig");
const observer = @import("observer.zig");
const shadow = @import("shadow.zig");
const custom = @import("custom.zig");
const policy = @import("policy.zig");
const request = @import("request.zig");
const window = @import("window.zig");
const World = @import("world.zig").World;
const View = @import("view.zig").View;
const js = bind.js;
const Page = page_mod.Page;
const NodeId = dom.NodeId;

pub const Load = struct {
    url: []const u8,
    bytes: []const u8,
    content_type: ?[]const u8 = null,
    source: policy.Source,
    task_ms: f64 = policy.limits.task_ms,
};

pub const Engine = struct {
    gpa: Allocator,
    page: *Page,
    world: World,
    view: View,
    host: host.Host,
    parser: parser.Parser = undefined,
    /// The decoded source, which the parser reads from while the page loads.
    source: []const u8,
    parsing: bool = false,
    /// `DOMContentLoaded` has been sent.
    content_told: bool = false,
    task_ms: f64,
    /// When the running task began, and what all tasks before it took: processor time, and the
    /// page's clock, which stands still or runs like the one on the wall while a task runs.
    began: f64 = 0,
    total: f64 = 0,
    wall_began: f64 = 0,
    wall_total: f64 = 0,
    /// Null: a page in a window, whose scripts may go on for as long as it is open.
    total_limit: ?f64 = policy.limits.command_ms,
    /// Why scripts of this page no longer run.
    ended: ?Ended = null,

    pub const Ended = enum {
        time,
        memory,

        pub fn text(e: Ended) []const u8 {
            return switch (e) {
                .time => "Scripts stopped: they ran for too long",
                .memory => "Scripts stopped: they used too much memory",
            };
        }
    };

    /// Parse the page and run its scripts. `error.Refused`: this page's scripts may not run, and
    /// nothing was looked at.
    pub fn load(gpa: Allocator, fonts: *text.Fonts, l: Load, h: host.Host, options: page_mod.Options) !*Engine {
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);
        const p = try gpa.create(Page);
        errdefer gpa.destroy(p);
        p.* = .{ .gpa = gpa, .arena = .init(gpa), .view = .init(gpa), .fonts = fonts, .url = undefined, .base = undefined, .doc = undefined, .encoding = "utf-8" };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        p.url = try url_mod.parse(a, l.url, null);
        if (!policy.mayRun(&p.url, l.source)) return error.Refused;
        p.base = p.url;
        const decoded = try charset.decodeHtml(gpa, l.bytes, l.content_type);
        errdefer gpa.free(decoded.text);
        p.encoding = decoded.encoding;
        p.unsupported_encoding = decoded.unsupported;
        var breaks: std.ArrayList(u32) = .empty;
        for (decoded.text, 0..) |c, i| if (c == '\n') try breaks.append(a, @intCast(i));
        p.breaks = breaks.items;
        p.doc = try dom.Document.init(a);
        p.tree.root = @import("../layout/box.zig").none;
        e.* = .{ .gpa = gpa, .page = p, .world = undefined, .view = undefined, .host = h, .source = decoded.text, .task_ms = l.task_ms };
        try e.world.init(gpa, &p.doc, h);
        errdefer e.world.deinit();
        e.world.interrupt = overTime;
        e.world.start = start;
        p.doc.steps = &e.world.steps;
        e.world.owner = e;
        e.world.on_error = uncaught;
        e.view = .init(&e.world, p, options);
        errdefer e.view.deinit();
        e.world.view = &e.view;
        e.world.page_url = &p.url;
        e.world.reads_nothing = !policy.Rules.of(l.source).read_own_origin;
        e.began = h.spent(h.ctx);
        e.wall_began = h.now(h.ctx);
        {
            e.world.rt.enter();
            defer e.world.rt.leave();
            interfaces.install(&e.world) catch return error.OutOfMemory;
        }
        try e.parser.init(&p.doc, a, gpa, e.source, .{ .max_nodes = page_mod.limits.max_nodes, .scripting = true, .shadows = true });
        e.parser.host = .{ .ctx = e, .element = parsedElement, .inserted = parsedIn };
        e.parsing = true;
        errdefer if (e.parsing) e.parser.deinit();
        e.world.parser = &e.parser;
        try e.proceed();
        return e;
    }

    /// Go on loading: build the tree and run the scripts whose turn it is, until one has to be waited
    /// for or nothing is left. To be called when something the page asked for has come.
    pub fn proceed(e: *Engine) error{OutOfMemory}!void {
        const w = &e.world;
        while (e.ended == null) {
            var due: Due = .{ .e = e };
            e.task(&due, Due.find);
            if (due.wait) return;
            if (due.did) continue;
            if (e.parsing) {
                if (try e.step()) |id| e.task(Found{ .id = id, .line = e.lineAfterTag(e.page.doc.get(id).pos) }, Found.run);
            } else if (!e.content_told) {
                e.content_told = true;
                e.task({}, struct {
                    fn run(_: void, w_: *World) bind.Error!void {
                        try custom.upgradeAll(w_);
                    }
                }.run);
                e.task(EventTask{ .id = .Event, .kind = "DOMContentLoaded", .init = .{ .bubbles = true }, .document = true }, EventTask.run);
            } else return;
        }
        // Without its scripts the page is still there to be read.
        while (e.parsing) _ = try e.step();
        w.parser = null;
    }

    /// Runs the script whose turn it is, if there is one.
    const Due = struct {
        e: *Engine,
        did: bool = false,
        /// Nothing can go on before something comes.
        wait: bool = false,

        fn find(x: *Due, w: *World) bind.Error!void {
            const l = &w.loader;
            var next = try l.soon(w);
            if (next == null) if (if (x.e.parsing) l.blocks() else l.deferred()) |s| {
                // A script may measure what the sheets before it style.
                x.wait = !try l.settled(w, s) or x.e.view.awaitsSheets() catch return error.OutOfMemory;
                if (x.wait) return;
                next = s;
            };
            x.did = next != null;
            if (next) |s| {
                try custom.upgradeAll(w);
                try loader.execute(w, s);
            }
        }
    };

    const Found = struct {
        id: NodeId,
        line: u32,

        fn run(f: Found, w: *World) bind.Error!void {
            try custom.upgradeAll(w);
            try loader.prepare(w, f.id, f.line);
        }
    };

    fn notes(e: *const Engine) bool {
        return observer.isWatched(&e.world) or e.page.doc.shadows.count() > 0;
    }

    /// Mutation observers and slots hear of what the parser has put in the tree.
    fn tellPuts(e: *Engine) void {
        if (e.parser.puts.items.len == 0) return;
        e.task(e, struct {
            fn run(e_: *Engine, w: *World) bind.Error!void {
                const m = w.pins.items.len;
                defer w.pins.shrinkRetainingCapacity(m);
                for (e_.parser.puts.items) |x| try w.pins.appendSlice(w.a, &.{ x.parent, x.id, x.prev, x.next });
                if (observer.isWatched(w)) for (e_.parser.puts.items) |x| try observer.children(w, x.parent, &.{x.id}, &.{}, x.prev, x.next);
                for (e_.parser.puts.items) |x| if (w.doc.get(x.id).parent == x.parent) try shadow.childChanged(w, x.parent, x.id);
                if (w.doc.has_autofocus) for (e_.parser.puts.items) |x| try input.hopes(w, x.id);
            }
        }.run);
        e.parser.puts.clearRetainingCapacity();
    }

    const New = struct {
        name: []const u8,
        attrs: []const dom.Attr,
        fn run(x: New, w: *World) bind.Error!void {
            return custom.parsed(w, x.name, x.attrs);
        }
    };

    fn parsedElement(ctx: *anyopaque, name: []const u8, attrs: []const dom.Attr) parser.Error!?dom.NodeId {
        const e: *Engine = @ptrCast(@alignCast(ctx));
        const w = &e.world;
        if (e.ended != null or custom.definitionOf(w, name) == null) return null;
        w.version += 1;
        e.tellPuts();
        w.custom.parsed = dom.none;
        e.task(New{ .name = name, .attrs = attrs }, New.run);
        e.parser.noting = e.notes();
        return if (w.custom.parsed == dom.none) null else w.custom.parsed;
    }

    fn parsedIn(ctx: *anyopaque, id: dom.NodeId) parser.Error!void {
        const e: *Engine = @ptrCast(@alignCast(ctx));
        e.world.custom.parsed = dom.none;
        e.world.version += 1;
        e.tellPuts();
        e.task(id, struct {
            fn run(x: dom.NodeId, w: *World) bind.Error!void {
                const c = custom.begin(w);
                errdefer custom.abandon(w, c);
                if (w.doc.isConnected(x)) try custom.inserted(w, x, x);
                try custom.end(w, c);
            }
        }.run);
        e.parser.noting = e.notes();
    }

    /// One step of the parser. Gives the script it has come to the end of.
    fn step(e: *Engine) error{OutOfMemory}!?NodeId {
        e.parser.noting = e.notes();
        const x: parser.Step = e.parser.next() catch |x| switch (x) {
            error.TooManyNodes => .end,
            error.OutOfMemory => return error.OutOfMemory,
        };
        e.world.version += 1;
        e.tellPuts();
        switch (x) {
            .script => |id| return id,
            .end => {
                // Before the events: what they ask for is no part of the parsing.
                e.parsing = false;
                e.world.parser = null;
                e.parser.deinit();
                e.become(.interactive);
                return null;
            },
        }
    }

    /// The answer to request `id` of the page.
    pub fn answer(e: *Engine, id: u32, x: *const host.Answer) error{OutOfMemory}!void {
        const Came = struct {
            id: u32,
            x: *const host.Answer,
            fn run(c: @This(), w: *World) bind.Error!void {
                try request.answered(w, c.id, c.x);
            }
        };
        e.task(Came{ .id = id, .x = x }, Came.run);
        try e.proceed();
    }

    fn become(e: *Engine, r: World.Ready) void {
        e.world.ready = r;
        e.task(EventTask{ .id = .Event, .kind = "readystatechange", .document = true }, EventTask.run);
    }

    /// Everything the page named has come or failed.
    pub fn loaded(e: *Engine) void {
        if (e.world.ready == .complete or !e.content_told or e.world.loader.busy()) return;
        e.become(.complete);
        e.task(EventTask{ .id = .Event, .kind = "load" }, EventTask.run);
        e.task(EventTask{ .id = .PageTransitionEvent, .kind = "pageshow" }, EventTask.run);
    }

    const EventTask = struct {
        id: bind.Id,
        kind: []const u8,
        init: events.Init = .{},
        /// Sent to the document, else to the window.
        document: bool = false,

        fn run(t: EventTask, w: *World) bind.Error!void {
            const target = if (t.document) (try w.wrap(dom.Document.root)).base.object else w.window.object;
            const ev = switch (t.id) {
                .PageTransitionEvent => try events.create(w, .PageTransitionEvent, t.kind, t.init),
                else => try events.create(w, .Event, t.kind, t.init),
            };
            _ = try events.dispatch(w, ev, target);
        }
    };

    /// Tell the page what the user did. True when the page dealt with it.
    pub fn give(e: *Engine, i: host.Input) bool {
        const Give = struct { i: host.Input, handled: *bool };
        var handled = false;
        e.task(Give{ .i = i, .handled = &handled }, struct {
            fn run(g: Give, w: *World) bind.Error!void {
                const m = w.pins.items.len;
                defer w.pins.shrinkRetainingCapacity(@min(m, w.pins.items.len));
                g.handled.* = try input.give(w, g.i);
            }
        }.run);
        return handled;
    }

    /// The window has another size, density or colour scheme.
    pub fn resize(e: *Engine, o: page_mod.Options) void {
        if (std.meta.eql(o, e.view.options)) return;
        e.view.resize(o);
        e.task({}, struct {
            fn run(_: void, w: *World) bind.Error!void {
                try window.resized(w);
            }
        }.run);
    }

    // ---- later ---------------------------------------------------------------------------------------------

    /// Run the next task or timer that is due. False when there is none.
    pub fn turn(e: *Engine) bool {
        if (e.ended != null) return false;
        var did = false;
        e.task(&did, stepOnce);
        return did;
    }

    fn stepOnce(did: *bool, w: *World) bind.Error!void {
        did.* = true;
        did.* = try w.loop.step(w);
    }

    /// The callbacks of an animation frame. For just before the page is drawn.
    pub fn frame(e: *Engine) void {
        if (e.wantsFrame()) e.task({}, runFrame);
    }

    fn runFrame(_: void, w: *World) bind.Error!void {
        try input.autofocus(w);
        if (w.scrolled) {
            w.scrolled = false;
            const ev = try events.create(w, .Event, "scroll", .{ .bubbles = true });
            const o = (try w.wrap(dom.Document.root)).base.object;
            _ = try events.dispatch(w, ev, o);
            _ = try events.dispatch(w, try events.create(w, .Event, "scrollend", .{ .bubbles = true }), o);
        }
        if (w.view) |v| if (v.untold.items.len > 0) {
            // What the listeners scroll in turn is told with the next frame.
            var list = v.untold;
            v.untold = .empty;
            defer list.deinit(v.gpa);
            for ([_][]const u8{ "scroll", "scrollend" }) |name| for (list.items) |r| {
                const id = w.doc.deref(r);
                if (id == dom.none) continue;
                _ = try events.dispatch(w, try events.create(w, .Event, name, .{}), (try w.wrap(id)).base.object);
            };
        };
        try w.loop.frame(w);
        try observer.update(w);
        // What the callbacks changed may set something moving.
        if (w.motion.some) if (w.view) |v| {
            _ = try v.fresh();
        };
    }

    /// Scroll so that an element can be seen.
    pub fn reveal(e: *Engine, id: dom.NodeId) void {
        e.task(id, struct {
            fn f(x: dom.NodeId, w: *World) bind.Error!void {
                try @import("geometry.zig").reveal(w, x);
            }
        }.f);
    }

    pub fn wantsFrame(e: *const Engine) bool {
        return e.ended == null and (e.world.loop.frames.items.len > 0 or e.world.scrolled or input.wantsFrame(&e.world) or e.view.untold.items.len > 0 or e.world.watch.wants(&e.world) or e.world.motion.some and !e.view.isFresh());
    }

    /// Milliseconds until `turn` has something to do; null when nothing is waiting.
    pub fn wait(e: *const Engine) ?f64 {
        if (e.ended != null) return null;
        return e.world.loop.wait(&e.world, e.host.now(e.host.ctx));
    }

    pub fn deinit(e: *Engine) void {
        const gpa = e.gpa;
        if (e.parsing) e.parser.deinit();
        e.view.deinit();
        e.world.deinit();
        e.page.deinit();
        gpa.free(e.source);
        gpa.destroy(e);
    }

    // ---- running ---------------------------------------------------------------------------------------

    /// How many times as long scripts may run in tests of whole applications, which a Debug build on
    /// slow cores is not quick with. No other program looks at it.
    pub var patience: f64 = 1;

    fn overTime(w: *World) bool {
        const e: *Engine = @ptrCast(@alignCast(w.owner.?));
        const now = e.host.spent(e.host.ctx) - e.began;
        const wall = e.host.now(e.host.ctx) - e.wall_began;
        const more: f64 = if (builtin.is_test) patience else 1;
        const task_ms = e.task_ms * more;
        if (now > task_ms or wall > task_ms * policy.limits.wall) return true;
        const all_ms = (e.total_limit orelse return false) * more;
        return e.total + now > all_ms or e.wall_total + wall > all_ms * policy.limits.wall;
    }

    fn start(w: *World) void {
        const e: *Engine = @ptrCast(@alignCast(w.owner.?));
        e.began = e.host.spent(e.host.ctx);
        e.wall_began = e.host.now(e.host.ctx);
        w.rt.setInstructionLimit(policy.limits.task_work);
    }

    /// Run one task of the page's. An exception in it is reported; a broken limit ends all scripts.
    pub fn task(e: *Engine, ctx: anytype, comptime f: fn (@TypeOf(ctx), *World) bind.Error!void) void {
        if (e.ended != null) return;
        const w = &e.world;
        const rt = w.rt;
        start(w);
        rt.enter();
        defer rt.leave();
        run(ctx, w, f) catch |x| {
            // Neither leaves anything half done in the document: a change is made or it is not.
            e.ended = if (x == error.OutOfMemory) .memory else .time;
            // No script runs any more, and the page is still to be laid out.
            rt.heap.limit += policy.limits.memory_after;
            e.page.has_script = true;
            w.depth = 0;
            w.dispatching = 0;
            w.event = null;
            w.pins.clearRetainingCapacity();
            e.host.post(e.host.ctx, .{ .ended = e.ended.?.text() }) catch {};
        };
        e.total += e.host.spent(e.host.ctx) - e.began;
        e.wall_total += e.host.now(e.host.ctx) - e.wall_began;
    }

    fn run(ctx: anytype, w: *World, comptime f: fn (@TypeOf(ctx), *World) bind.Error!void) error{ OutOfMemory, Terminated }!void {
        body(ctx, w, f) catch |x| switch (x) {
            error.Throw => {
                const v = w.rt.catchValue() catch return error.OutOfMemory;
                w.report(v) catch |y| if (y != error.Throw) return @errorCast(y);
            },
            else => return @errorCast(x),
        };
        w.checkpoint() catch |x| if (x != error.Throw) return @errorCast(x);
    }

    fn body(ctx: anytype, w: *World, comptime f: fn (@TypeOf(ctx), *World) bind.Error!void) bind.Error!void {
        try @import("handlers.zig").ofBody(w);
        return f(ctx, w);
    }

    fn uncaught(w: *World, v: js.Value) bind.Error!void {
        const s = try console.show(w, v);
        defer w.a.free(s);
        const line = try std.mem.concat(w.a, u8, &.{ "Uncaught ", s });
        defer w.a.free(line);
        try console.line(w, .@"error", line, console.placeOfError(w, v).line);
    }

    // ---- scripts in the page --------------------------------------------------------------------------------

    /// The line of the page on which the content of the tag at `pos` begins.
    fn lineAfterTag(e: *Engine, pos: u32) u32 {
        if (pos == dom.no_pos) return 1;
        var quote: u8 = 0;
        var at: usize = pos;
        while (at < e.source.len) : (at += 1) {
            const c = e.source[at];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
        }
        return @intCast(e.page.lineOf(@intCast(at)));
    }
};
