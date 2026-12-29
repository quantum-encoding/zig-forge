//! Scripts for the commands that run without a window: the host a page's engine is given there,
//! and what its scripts had to say.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zbrowse_core");
const host = core.script_host;
const policy = core.script_policy;
const Engine = core.script_engine.Engine;
const describe = @import("../agent/describe.zig");
const onBigStack = @import("../bigstack.zig").run;

pub const Line = struct { level: host.Level, line: u32, text: []const u8 };

pub const Live = struct {
    gpa: Allocator,
    io: std.Io,
    engine: *Engine,
    /// For what is kept of the messages.
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,
    began: std.Io.Timestamp,
    /// How far the page's clock was moved ahead of the real one, and how far it may be.
    ahead: f64 = 0,
    ahead_limit: f64 = 0,

    /// Load a page with its scripts. Null: scripts of this page may not run.
    pub fn load(gpa: Allocator, io: std.Io, fonts: *core.text.Fonts, page: core.script_engine.Load, options: core.page.Options) !?*Live {
        const l = try gpa.create(Live);
        errdefer gpa.destroy(l);
        l.* = .{ .gpa = gpa, .io = io, .engine = undefined, .arena = .init(gpa), .began = std.Io.Clock.awake.now(io) };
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
        l.arena.deinit();
        const gpa = l.gpa;
        gpa.destroy(l);
    }

    pub fn layout(l: *Live, o: core.page.Options) !void {
        if (l.ahead_limit == 0 or !std.meta.eql(o, l.engine.view.options)) l.ahead_limit = l.ahead + policy.limits.command_ahead_ms;
        l.engine.view.resize(o);
        _ = try l.engine.view.fresh();
    }

    /// With everything there that the page asked for: let its scripts go on until they are done, or
    /// ask for more, or have had their time. True when the page is to be laid out again.
    pub fn settle(l: *Live) error{OutOfMemory}!bool {
        const e = l.engine;
        const was = [2]u64{ e.world.version, e.view.arrivals };
        e.loaded();
        const frame_ms = 1000.0 / 60.0;
        var next_frame = now(l) + frame_ms;
        while (e.ended == null) {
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
        return was[0] != e.world.version or was[1] != e.view.arrivals;
    }

    fn now(ctx: *anyopaque) f64 {
        return spent(ctx) + of(ctx).ahead;
    }

    /// Something the page asked for has come.
    pub fn arrived(l: *Live) void {
        l.engine.view.arrivals += 1;
    }

    fn of(ctx: *anyopaque) *Live {
        return @ptrCast(@alignCast(ctx));
    }

    fn spent(ctx: *anyopaque) f64 {
        const l = of(ctx);
        const d = l.began.durationTo(std.Io.Clock.awake.now(l.io));
        return @as(f64, @floatFromInt(d.nanoseconds)) / std.time.ns_per_ms;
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
            else => {},
        }
    }
};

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
