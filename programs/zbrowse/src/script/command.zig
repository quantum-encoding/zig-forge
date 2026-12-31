//! Scripts for the commands that run without a window: the host a page's engine is given there,
//! and what its scripts had to say.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zbrowse_core");
const host = core.script_host;
const policy = core.script_policy;
const Engine = core.script_engine.Engine;
const fetch = @import("../net/fetch.zig");
const Session = @import("../agent/session.zig").Session;
const describe = @import("../agent/describe.zig");
const onBigStack = @import("../bigstack.zig").run;

pub const Line = struct { level: host.Level, line: u32, text: []const u8 };

pub const Asked = struct { arena: std.heap.ArenaAllocator, request: host.Request };

/// What a page's clock goes by, before a command moves it ahead. Set once, before any page is open.
pub var clock: std.Io.Clock = .awake;

pub const Live = struct {
    gpa: Allocator,
    io: std.Io,
    engine: *Engine,
    /// For what is kept of the messages.
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,
    /// Requests of the page that are to be sent, each from an arena of its own.
    asks: std.ArrayList(Asked) = .empty,
    began: std.Io.Timestamp,
    /// How far the page's clock was moved ahead of the real one, and how far it may be.
    ahead: f64 = 0,
    ahead_limit: f64 = 0,
    /// How far the page's clock may go ahead for each step.
    ahead_ms: f64 = policy.limits.command_ahead_ms,
    /// What a user does once the page has come to rest, one after the other: `click <selector>`,
    /// `type <text>`, `press <key>`, `pick <number>`, `back`, `forward`.
    steps: []const []const u8 = &.{},
    /// Called between the page's tasks. The runner of the public tests does here what a user would.
    between: ?*const fn (l: *Live) error{OutOfMemory}!void = null,

    /// Load a page with its scripts. Null: scripts of this page may not run.
    pub fn load(gpa: Allocator, io: std.Io, fonts: *core.text.Fonts, page: core.script_engine.Load, options: core.page.Options) !?*Live {
        const l = try gpa.create(Live);
        errdefer gpa.destroy(l);
        l.* = .{ .gpa = gpa, .io = io, .engine = undefined, .arena = .init(gpa), .began = clock.now(io) };
        errdefer l.arena.deinit();
        const h: host.Host = .{
            .ctx = l,
            .now = now,
            .epoch = @floatFromInt(std.Io.Clock.real.now(io).toMilliseconds()),
            .spent = spent,
            .random = random,
            .post = post,
        };
        l.engine = onBigStack(Engine.load, .{ gpa, fonts, page, h, options }) catch |e| {
            if (e != error.Refused) return e;
            l.arena.deinit();
            gpa.destroy(l);
            return null;
        };
        return l;
    }

    /// Closes the page as well.
    pub fn deinit(l: *Live) void {
        l.engine.deinit();
        for (l.asks.items) |x| x.arena.deinit();
        l.asks.deinit(l.gpa);
        l.arena.deinit();
        const gpa = l.gpa;
        gpa.destroy(l);
    }

    pub fn layout(l: *Live, o: core.page.Options) !void {
        if (l.ahead_limit == 0 or !std.meta.eql(o, l.engine.view.options)) l.ahead_limit = l.ahead + l.ahead_ms;
        l.engine.view.resize(o);
        _ = try l.engine.view.fresh();
    }

    /// With everything there that the page asked for: let its scripts go on until they are done, or
    /// ask for more, or have had their time. True when the page is to be laid out again.
    pub fn settle(l: *Live) error{OutOfMemory}!bool {
        const e = l.engine;
        const was = [2]u64{ e.world.version, e.view.arrivals };
        try e.proceed();
        if (l.asks.items.len > 0) return true;
        e.loaded();
        const frame_ms = 1000.0 / 60.0;
        var next_frame = now(l) + frame_ms;
        while (e.ended == null) {
            if (l.asks.items.len > 0) return true;
            if (l.between) |f| try f(l);
            if (e.turn()) continue;
            const wait = e.wait();
            const to_frame: ?f64 = if (e.wantsFrame()) @max(0, next_frame - now(l)) else null;
            const ms = if (wait) |x| (if (to_frame) |y| @min(x, y) else x) else to_frame orelse break;
            if (l.ahead + ms > l.ahead_limit) break;
            l.ahead += ms;
            if (to_frame) |y| if (y <= ms) {
                next_frame = now(l) + frame_ms;
                e.frame();
            };
        }
        if (was[0] != e.world.version or was[1] != e.view.arrivals) return true;
        if (l.steps.len == 0 or e.ended != null) return false;
        const text = l.steps[0];
        l.steps = l.steps[1..];
        if (try l.do(text)) |why| {
            const a = l.arena.allocator();
            try l.lines.append(a, .{ .level = .@"error", .line = 0, .text = try std.fmt.allocPrint(a, "Step \"{s}\" not done: {s}", .{ named(text), why }) });
            l.steps = &.{};
        }
        l.ahead_limit = l.ahead + l.ahead_ms;
        return true;
    }

    /// A step for an error line. What is typed may be a password, also after a misspelt `type`.
    fn named(step: []const u8) []const u8 {
        for ([_][]const u8{ "click ", "press ", "pick " }) |x| if (std.mem.startsWith(u8, step, x)) return step;
        return step[0 .. std.mem.indexOfScalar(u8, step, ' ') orelse step.len];
    }

    /// Null when done, else why not.
    fn do(l: *Live, step: []const u8) error{OutOfMemory}!?[]const u8 {
        const e = l.engine;
        const at = std.mem.indexOfScalar(u8, step, ' ') orelse step.len;
        const rest = std.mem.trim(u8, step[at..], " ");
        const What = enum { click, type, press, pick, back, forward };
        switch (std.meta.stringToEnum(What, step[0..at]) orelse return "unknown step") {
            .click => {
                var arena: std.heap.ArenaAllocator = .init(l.gpa);
                defer arena.deinit();
                const v = try describe.View.init(arena.allocator(), try e.view.fresh());
                const found = try v.find(rest) orelse return "not a valid selector";
                const d = &v.p.doc;
                var id: core.dom.NodeId = core.dom.Document.root;
                const first = while (id != core.dom.none) : (id = d.nextInTree(id, core.dom.Document.root)) {
                    if (std.mem.indexOfScalar(core.dom.NodeId, found, id) != null) break id;
                } else return "no element matches";
                e.reveal(first);
                const r = try e.view.rect(first);
                if (r.w < 1 or r.h < 1) return "the element takes no room";
                const s = &e.world.scroll;
                const x = r.x + r.w / 2 - s[0];
                const y = r.y + r.h / 2 - s[1];
                _ = e.give(.{ .move = .{ .x = x, .y = y } });
                _ = e.give(.{ .press = .{ .x = x, .y = y } });
                _ = e.give(.{ .release = .{ .x = x, .y = y } });
            },
            .type => {
                var it = (std.unicode.Utf8View.init(rest) catch return "not UTF-8").iterator();
                while (it.nextCodepointSlice()) |c| {
                    _ = e.give(.{ .key_down = .{ .key = c, .text = c } });
                    _ = e.give(.{ .key_up = .{ .key = c } });
                }
            },
            .press => {
                _ = e.give(.{ .key_down = .{ .key = rest } });
                _ = e.give(.{ .key_up = .{ .key = rest } });
            },
            .pick => _ = e.give(.{ .pick = std.fmt.parseInt(i32, rest, 10) catch return "not a number" }),
            .back => _ = e.give(.{ .go = -1 }),
            .forward => _ = e.give(.{ .go = 1 }),
        }
        return null;
    }

    fn now(ctx: *anyopaque) f64 {
        const l = of(ctx);
        const d = l.began.durationTo(clock.now(l.io));
        return @as(f64, @floatFromInt(d.nanoseconds)) / std.time.ns_per_ms + l.ahead;
    }

    /// A sheet, picture or font the page asked for has come, or failed.
    pub fn arrived(l: *Live, url: []const u8, ok: bool) !void {
        try l.engine.view.arrived(url, ok);
    }

    fn of(ctx: *anyopaque) *Live {
        return @ptrCast(@alignCast(ctx));
    }

    fn spent(ctx: *anyopaque) f64 {
        return @as(f64, @floatFromInt(std.Io.Clock.cpu_thread.now(of(ctx).io).nanoseconds)) / std.time.ns_per_ms;
    }

    fn random(ctx: *anyopaque, out: []u8) void {
        of(ctx).io.random(out);
    }

    fn post(ctx: *anyopaque, m: host.Message) error{OutOfMemory}!void {
        const l = of(ctx);
        const a = l.arena.allocator();
        switch (m) {
            .log => |x| try l.lines.append(a, .{ .level = x.level, .line = x.line, .text = try a.dupe(u8, x.text) }),
            .ended => |why| try l.lines.append(a, .{ .level = .@"error", .line = 0, .text = try a.dupe(u8, why) }),
            .ask => |r| {
                var arena: std.heap.ArenaAllocator = .init(l.gpa);
                errdefer arena.deinit();
                const own = try r.copy(arena.allocator());
                try l.asks.append(l.gpa, .{ .arena = arena, .request = own });
            },
            .cancel => |id| for (l.asks.items, 0..) |x, i| if (x.request.id == id) {
                x.arena.deinit();
                _ = l.asks.orderedRemove(i);
                break;
            },
            else => {},
        }
    }
};

/// One hop of a script's request, from a folder or from the network.
const Sender = struct {
    s: *Session,
    worker: usize,
    last: fetch.Result = .{ .failed = .canceled },

    fn send(ctx: *anyopaque, a: Allocator, h: core.script_network.Hop) error{OutOfMemory}!core.script_network.Raw {
        const x: *Sender = @ptrCast(@alignCast(ctx));
        const s = x.s;
        if (s.root) |root| if (h.near) {
            if (!std.mem.eql(u8, h.method, "GET") and !std.mem.eql(u8, h.method, "HEAD")) {
                x.last = .{ .ok = .{ .status = 405, .url = "", .body = "" } };
                return .{ .status = 405 };
            }
            const u = core.url.parse(a, h.url, null) catch return .{ .failure = "The address is malformed" };
            x.last = s.file(a, root, &u, .data) catch return error.OutOfMemory;
            switch (x.last) {
                .failed => |f| return .{ .failure = f.text() },
                .ok => |d| {
                    const list = try a.alloc(host.Header, 1);
                    list[0] = .{ .name = "content-type", .value = d.content_type };
                    return .{ .status = d.status, .body = d.body, .headers = if (d.content_type.len > 0) list else &.{} };
                },
            }
        };
        if (s.fetchers[x.worker] == null) s.fetchers[x.worker] = fetch.Fetcher.init(s.gpa, s.io, &s.strict);
        const list = try a.alloc(std.http.Header, h.headers.len);
        for (list, h.headers) |*to, y| to.* = .{ .name = y.name, .value = y.value };
        switch (fetch.hop(&s.fetchers[x.worker].?, a, .{
            .url = h.url,
            .method = h.method,
            .headers = list,
            .body = h.body,
            .trusted = h.near and s.root == null,
            .secure_parent = s.root == null and std.mem.eql(u8, s.origin.scheme, "https"),
        })) {
            .failed => |f| {
                x.last = .{ .failed = f };
                return .{ .failure = f.text() };
            },
            .ok => |d| {
                x.last = .{ .ok = .{ .status = d.status, .url = "", .body = "" } };
                const seen = try a.alloc(host.Header, d.headers.len);
                for (seen, d.headers) |*to, y| to.* = .{ .name = y.name, .value = y.value };
                return .{ .status = d.status, .reason = d.reason, .headers = seen, .body = d.body };
            },
        }
    }
};

/// The answer to a script's request, by the rules of `network.zig`. `last` is what came of the last
/// hop, for the list of what was loaded.
pub fn answer(s: *Session, worker: usize, a: Allocator, page: *const core.url.Url, r: *const host.Request, last: *fetch.Result) host.Answer {
    var sender: Sender = .{ .s = s, .worker = worker };
    defer last.* = sender.last;
    return core.script_network.answer(a, .{ .ctx = &sender, .send = Sender.send }, page, s.rules, r.*) catch .{ .failure = "There was not enough memory" };
}

/// What the scripts wrote, for a reader.
pub fn report(out: *std.Io.Writer, a: Allocator, live: ?*const Live) !void {
    const l = live orelse return out.writeAll("Scripts did not run: only pages on this computer may run them.\n");
    for (l.lines.items) |x| {
        try out.print("console {t}", .{x.level});
        if (x.line > 0) try out.print(" line {d}", .{x.line});
        try out.print(": {s}\n", .{try describe.quoted(a, x.text, 2000)});
    }
}

/// The same as fields of the object being written.
pub fn reportJson(j: *std.json.Stringify, a: Allocator, live: ?*const Live) !void {
    try j.objectField("scripts_ran");
    try j.write(live != null);
    try j.objectField("console");
    try j.beginArray();
    if (live) |l| for (l.lines.items) |x| {
        try j.beginObject();
        try j.objectField("level");
        try j.write(@tagName(x.level));
        try j.objectField("line");
        try j.write(x.line);
        try j.objectField("page_text");
        try j.write(try describe.clean(a, x.text, 2000));
        try j.endObject();
    };
    try j.endArray();
}

test "a step is named without what it types" {
    for ([_][2][]const u8{ .{ "click #a b", "click #a b" }, .{ "type hunter2 x", "type" }, .{ "typ hunter2", "typ" }, .{ "back", "back" } }) |x| try std.testing.expectEqualStrings(x[1], Live.named(x[0]));
}
