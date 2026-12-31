//! What CSS transitions and animations tell of themselves (css-transitions-1 §5, css-animations-1
//! §4.2). Pages wait for `transitionend` to take things away, so it comes when the time is over,
//! though the steps in between are not drawn: a style shows its end at once.
//!
//! After each layout the values of every element are held against those of the layout before.

const std = @import("std");
const dom = @import("../html/dom.zig");
const style = @import("../css/style.zig");
const values = @import("../css/values.zig");
const bind = @import("bind.zig");
const events = @import("events.zig");
const policy = @import("policy.zig");
const World = @import("world.zig").World;
const Page = @import("../page.zig").Page;
const Style = style.Style;
const Error = bind.Error;

/// The longhands that can move, by the names the events give them.
const names = [_][]const u8{
    "opacity",              "color",             "background-color",  "transform",          "width",                      "height",
    "min-width",            "min-height",        "max-width",         "max-height",         "margin-top",                 "margin-right",
    "margin-bottom",        "margin-left",       "padding-top",       "padding-right",      "padding-bottom",             "padding-left",
    "top",                  "right",             "bottom",            "left",               "border-top-width",           "border-right-width",
    "border-bottom-width",  "border-left-width", "border-top-color",  "border-right-color", "border-bottom-color",        "border-left-color",
    "border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius", "font-size", "font-weight",
    "line-height",          "letter-spacing",    "word-spacing",      "text-indent",        "visibility",                 "z-index",
    "flex-grow",            "flex-shrink",       "flex-basis",        "row-gap",            "column-gap",                 "box-shadow",
    "text-shadow",          "filter",            "backdrop-filter",   "outline-width",      "outline-color",              "outline-offset",
    "clip-path",            "fill",              "stroke",            "stroke-width",       "stroke-dashoffset",          "grid-template-rows",
    "grid-template-columns",
};

/// 0: nothing to move from or to, such as `auto`.
const Print = [names.len]u32;

fn printOf(s: *const Style) Print {
    var p: Print = undefined;
    var i: usize = 0;
    const put = struct {
        fn f(q: *Print, at: *usize, x: anytype) void {
            q[at.*] = hash(x);
            at.* += 1;
        }
        fn length(q: *Print, at: *usize, l: values.Length) void {
            q[at.*] = if (l.kind == .len) hash(l) else 0;
            at.* += 1;
        }
    };
    put.f(&p, &i, s.opacity);
    put.f(&p, &i, s.color);
    put.f(&p, &i, s.background_color);
    put.f(&p, &i, .{ s.move, if (s.transform) |t| t.ops else null });
    for ([_]values.Length{ s.width, s.height, s.min_width, s.min_height, s.max_width, s.max_height } ++ s.margin ++ s.padding ++ s.inset) |l| put.length(&p, &i, l);
    for (s.border) |b| put.f(&p, &i, b.width);
    for (s.border) |b| put.f(&p, &i, b.color);
    for (s.radius) |l| put.length(&p, &i, l);
    put.f(&p, &i, s.font_size);
    put.f(&p, &i, s.weight);
    put.f(&p, &i, s.line_height);
    put.f(&p, &i, s.letter_spacing);
    put.f(&p, &i, s.word_spacing);
    put.length(&p, &i, s.text_indent);
    put.f(&p, &i, s.visibility);
    put.f(&p, &i, s.z_index);
    if (s.z_index == null) p[i - 1] = 0;
    put.f(&p, &i, s.flex_grow);
    put.f(&p, &i, s.flex_shrink);
    put.length(&p, &i, s.flex_basis);
    put.length(&p, &i, s.row_gap);
    put.length(&p, &i, s.column_gap);
    put.f(&p, &i, s.shadows);
    put.f(&p, &i, s.text_shadows);
    put.f(&p, &i, s.filters);
    put.f(&p, &i, s.backdrop);
    put.f(&p, &i, s.outline.width);
    put.f(&p, &i, s.outline.color);
    put.f(&p, &i, s.outline.offset);
    put.f(&p, &i, s.shape);
    put.f(&p, &i, s.ink.fill);
    put.f(&p, &i, s.ink.stroke);
    put.length(&p, &i, s.ink.width);
    put.length(&p, &i, s.ink.dash_offset);
    put.f(&p, &i, s.grid_rows);
    put.f(&p, &i, s.grid_columns);
    std.debug.assert(i == names.len);
    return p;
}

/// Never 0.
fn hash(x: anytype) u32 {
    var h: std.hash.Wyhash = .init(0);
    mix(&h, x);
    const r: u32 = @truncate(h.final());
    return if (r == 0) 1 else r;
}

fn mix(h: *std.hash.Wyhash, x: anytype) void {
    const T = @TypeOf(x);
    switch (@typeInfo(T)) {
        // -0 is 0.
        .float => h.update(std.mem.asBytes(&(x + 0.0))),
        .int, .bool => h.update(std.mem.asBytes(&x)),
        .@"enum" => h.update(std.mem.asBytes(&@intFromEnum(x))),
        .null, .void => {},
        .optional => {
            h.update(&.{@intFromBool(x != null)});
            if (x) |y| mix(h, y);
        },
        .array => for (x) |y| mix(h, y),
        .pointer => |p| if (p.size == .slice) {
            h.update(std.mem.asBytes(&x.len));
            for (x) |y| mix(h, y);
        } else mix(h, x.*),
        .@"struct" => |s| inline for (s.field_names) |n| mix(h, @field(x, n)),
        .@"union" => switch (x) {
            inline else => |y, tag| {
                mix(h, @as(u16, @intFromEnum(tag)));
                mix(h, y);
            },
        },
        else => @compileError("no print of " ++ @typeName(T)),
    }
}

const Before = struct {
    print: Print,
    /// `Moves.names` and `Moves.times`.
    names: u64,
    times: u64,
    /// No `display: none` hid it.
    shown: bool,
    round: u32,
};

/// A transition or an animation on its way. Times are the page's, in milliseconds.
const Move = struct {
    /// Of `names`; null for an animation.
    prop: ?u8,
    /// What the events call it. Owned.
    name: []const u8,
    set: f64,
    /// How long it had gone on, delay included, when it was paused.
    held: ?f64 = null,
    delay: f64,
    /// Of one round.
    length: f64,
    rounds: f64 = 1,
    /// `fresh`: the page has not heard of it yet.
    phase: enum { fresh, waits, runs } = .fresh,
    /// The round it is in, once it runs.
    round: f64 = 0,
    /// Before this no other round is told.
    quiet: f64 = 0,

    fn whole(m: *const Move) f64 {
        return if (m.length > 0) m.length * m.rounds else 0;
    }

    /// When its next event is due.
    fn due(m: *const Move) f64 {
        if (m.phase == .fresh) return m.set;
        if (m.held) |h| return if (m.phase == .waits and h >= m.delay) m.set else std.math.inf(f64);
        const began = m.set + m.delay;
        if (m.phase == .waits) return began;
        return @min(began + m.whole(), @max(m.quiet, began + m.length * (m.round + 1)));
    }
};

const Kind = enum { transitionrun, transitionstart, transitionend, transitioncancel, animationstart, animationiteration, animationend, animationcancel };

/// An event to send. The name is owned.
const Tell = struct { node: dom.Ref, kind: Kind, name: []const u8, elapsed: f64, at: f64 };

const List = std.ArrayList(Move);

pub const Motion = struct {
    before: std.AutoHashMapUnmanaged(dom.Ref, Before) = .empty,
    /// The moves of each element that has some.
    moves: std.AutoArrayHashMapUnmanaged(dom.Ref, List) = .empty,
    count: usize = 0,
    /// Those from `head` on are still to be sent.
    untold: std.ArrayList(Tell) = .empty,
    head: usize = 0,
    /// No event is due before. Infinite when none is to come.
    soonest: f64 = std.math.inf(f64),
    round: u32 = 0,
    /// Some element has a transition or an animation that takes time.
    some: bool = false,
    /// The page of the last layout, when nothing in it could move and nothing was kept of it: its
    /// styles stand until the next, and are those of the nodes with these generations.
    still: ?*const Page = null,
    gens: std.ArrayList(u32) = .empty,

    /// Events of one move that nobody could tell apart are not all told.
    const frame_ms = 1000.0 / 60.0;

    pub fn deinit(m: *Motion, w: *World) void {
        for (m.moves.values()) |*l| {
            for (l.items) |x| w.a.free(x.name);
            l.deinit(w.a);
        }
        for (m.untold.items[m.head..]) |x| w.a.free(x.name);
        m.moves.deinit(w.a);
        m.untold.deinit(w.a);
        m.before.deinit(w.a);
        m.gens.deinit(w.a);
    }

    /// Page time of the next event; null when none is to come.
    pub fn next(m: *const Motion, now: f64) ?f64 {
        if (m.head < m.untold.items.len) return now;
        return if (std.math.isFinite(m.soonest)) m.soonest else null;
    }

    // ---- what a layout changed ------------------------------------------------------------------------

    /// A script writes the first transition of the page, most often together with what is to move:
    /// that moves from where it was at the last layout.
    pub fn styled(m: *Motion, w: *World, text: []const u8) error{OutOfMemory}!void {
        const p = m.still orelse return;
        if (std.mem.indexOf(u8, text, "transition") == null) return;
        m.still = null;
        m.round +%= 1;
        w.steps +%= p.styles.of.len * print_steps;
        for (p.styles.of, m.gens.items, 0..) |maybe, gen, i| {
            const s = maybe orelse continue;
            const ref = w.doc.ref(@intCast(i));
            if (ref.gen == gen) try m.before.put(w.a, ref, .{ .print = printOf(s), .names = 0, .times = 0, .shown = s.display != .none, .round = m.round });
        }
    }

    /// The page has been laid out anew. No script runs here: events wait for `turn`.
    ///
    /// An element that is hidden, or in something hidden, has no style or `display: none`.
    pub fn compare(m: *Motion, w: *World, p: *const Page) error{OutOfMemory}!void {
        const some = for (p.styles.of) |x| {
            if (x) |s| if (s.moves != null) break true;
        } else false;
        // Without a transition anywhere there is nothing to remember.
        if (!some and m.count == 0 and !p.styles.may_move) {
            m.before.clearRetainingCapacity();
            try m.gens.resize(w.a, p.styles.of.len);
            for (m.gens.items, 0..) |*g, i| g.* = w.doc.get(@intCast(i)).gen;
            m.still = p;
            return;
        }
        m.some = m.some or some;
        const c: Compare = .{ .m = m, .w = w, .p = p, .now = w.host.now(w.host.ctx) };
        const last = m.round;
        m.round +%= 1;
        w.steps +%= p.styles.of.len * print_steps;
        for (p.styles.of, 0..) |maybe, i| {
            const s = maybe orelse continue;
            const ref = w.doc.ref(@intCast(i));
            const got = try m.before.getOrPut(w.a, ref);
            const old: ?Before = if (got.found_existing and got.value_ptr.round == last) got.value_ptr.* else null;
            const shown = s.display != .none;
            const animated = if (s.moves) |x| shown and x.names != 0 else false;
            got.value_ptr.* = .{
                .print = printOf(s),
                .names = if (animated) s.moves.?.names else 0,
                .times = if (animated) s.moves.?.times else 0,
                .shown = shown,
                .round = m.round,
            };
            const new = got.value_ptr.*;
            if (old) |o| if (shown and o.shown and !std.mem.eql(u32, &o.print, &new.print) and (s.moves != null or m.moves.contains(ref)))
                for (o.print, new.print, 0..) |a, b, k| if (a != b) try c.changed(ref, s, @intCast(k), a != 0 and b != 0);
            const was: [2]u64 = if (old) |o| .{ o.names, o.times } else .{ 0, 0 };
            if (new.names != was[0]) {
                if (was[0] != 0) try c.stop(ref, .animations);
                if (animated) try c.animate(ref, s.moves.?);
            } else if (new.times != was[1]) c.retime(ref, s.moves.?);
        }
        // What has left the page, or is shown no more, moves no more.
        for (m.moves.keys()) |ref| {
            const b = m.before.get(ref);
            if (b == null or b.?.round != m.round or !b.?.shown) try c.stop(ref, .all);
        }
        try m.sweep(w);
        var gone: std.ArrayList(dom.Ref) = .empty;
        defer gone.deinit(w.a);
        var it = m.before.iterator();
        while (it.next()) |e| if (e.value_ptr.round != m.round) try gone.append(w.a, e.key_ptr.*);
        for (gone.items) |r| _ = m.before.remove(r);
        m.look();
    }

    /// Take out the elements that have no moves left.
    fn sweep(m: *Motion, w: *World) error{OutOfMemory}!void {
        const some = for (m.moves.values()) |l| {
            if (l.items.len == 0) break true;
        } else false;
        if (!some) return;
        var left: @TypeOf(m.moves) = .empty;
        errdefer left.deinit(w.a);
        try left.ensureTotalCapacity(w.a, m.moves.count());
        for (m.moves.keys(), m.moves.values()) |node, l| if (l.items.len > 0) try left.put(w.a, node, l);
        for (m.moves.values()) |*l| if (l.items.len == 0) l.deinit(w.a);
        m.moves.deinit(w.a);
        m.moves = left;
    }

    /// Work out `soonest`.
    fn look(m: *Motion) void {
        m.soonest = std.math.inf(f64);
        for (m.moves.values()) |l| for (l.items) |*x| {
            m.soonest = @min(m.soonest, x.due());
        };
    }

    // ---- events ---------------------------------------------------------------------------------------

    /// Send the next event that is due. False when none was.
    pub fn turn(m: *Motion, w: *World) Error!bool {
        const now = w.host.now(w.host.ctx);
        if (m.head == m.untold.items.len) {
            m.untold.clearRetainingCapacity();
            m.head = 0;
            if (m.soonest > now) return false;
            try m.collect(w, now);
            w.noteWork();
            if (m.untold.items.len == 0) return false;
        }
        const t = m.untold.items[m.head];
        m.head += 1;
        defer w.a.free(t.name);
        const id = w.doc.deref(t.node);
        if (id == dom.none) return true;
        const target = (try w.wrap(id)).base.object;
        const name: bind.js.Value = .{ .string = try bind.js.string.fromUtf8(w.rt, t.name) };
        try w.rt.rootValue(name);
        const e = switch (t.kind) {
            .transitionrun, .transitionstart, .transitionend, .transitioncancel => blk: {
                const e = try events.create(w, .TransitionEvent, @tagName(t.kind), .{ .bubbles = true, .cancelable = t.kind == .transitionend });
                e.set(.TransitionEvent, "propertyName", name);
                e.set(.TransitionEvent, "elapsedTime", bind.number(t.elapsed / 1000));
                break :blk e;
            },
            else => blk: {
                const e = try events.create(w, .AnimationEvent, @tagName(t.kind), .{ .bubbles = true });
                e.set(.AnimationEvent, "animationName", name);
                e.set(.AnimationEvent, "elapsedTime", bind.number(t.elapsed / 1000));
                break :blk e;
            },
        };
        _ = try events.dispatch(w, e, target);
        return true;
    }

    /// css-transitions-2 §4.3, css-animations-2 §4.1: what has happened to each since the last time,
    /// in the order of time.
    fn collect(m: *Motion, w: *World, now: f64) error{OutOfMemory}!void {
        w.steps +%= m.count;
        for (m.moves.keys(), m.moves.values()) |node, *l| {
            var k: usize = 0;
            while (k < l.items.len) {
                const x = &l.items[k];
                if (x.due() <= now and try m.pass(w, node, x, now)) m.drop(w, l, k) else k += 1;
            }
        }
        try m.sweep(w);
        std.mem.sort(Tell, m.untold.items, {}, struct {
            fn before(_: void, a: Tell, b: Tell) bool {
                return a.at < b.at;
            }
        }.before);
        m.look();
    }

    /// True when it is over.
    fn pass(m: *Motion, w: *World, node: dom.Ref, x: *Move, now: f64) error{OutOfMemory}!bool {
        const moves = x.prop != null;
        // What is asked here and in `due` has to come out alike to the last digit: something that is
        // due and does not happen would be due for ever.
        const began = x.set + x.delay;
        const active = if (x.held) |h| h - x.delay else now - began;
        if (x.phase == .fresh) {
            if (moves) try m.tell(w, node, .transitionrun, x.name, 0, x.set);
            x.phase = .waits;
        }
        if (active < 0) return false;
        // One with a delay below 0 begins in the middle.
        if (x.phase == .waits) try m.tell(w, node, if (moves) .transitionstart else .animationstart, x.name, @min(@max(0, -x.delay), x.whole()), @max(x.set, began));
        if (x.held == null and began + x.whole() <= now) {
            try m.tell(w, node, if (moves) .transitionend else .animationend, x.name, x.whole(), began + x.whole());
            return true;
        }
        // No number that is exact is as large as the number of rounds may be.
        const n = if (x.length > 0) @min(@floor(active / x.length), 1e15) else 0;
        if (x.phase == .runs) {
            const at = @min(n * x.length, active);
            if (n > x.round) try m.tell(w, node, .animationiteration, x.name, at, began + at);
            x.quiet = now + frame_ms;
        }
        x.phase = .runs;
        x.round = n;
        return false;
    }

    fn drop(m: *Motion, w: *World, l: *List, k: usize) void {
        w.a.free(l.items[k].name);
        _ = l.orderedRemove(k);
        m.count -= 1;
    }

    fn tell(m: *Motion, w: *World, node: dom.Ref, kind: Kind, called: []const u8, elapsed: f64, at: f64) error{OutOfMemory}!void {
        const name = try w.a.dupe(u8, called);
        errdefer w.a.free(name);
        try m.untold.append(w.a, .{ .node = node, .kind = kind, .name = name, .elapsed = elapsed, .at = at });
    }
};

/// What the print of an element costs, beside what a step elsewhere does.
const print_steps = 32;

const Compare = struct {
    m: *Motion,
    w: *World,
    p: *const Page,
    now: f64,

    fn changed(c: *const Compare, node: dom.Ref, s: *const Style, prop: u8, can: bool) error{OutOfMemory}!void {
        try c.stop(node, .{ .transition = prop });
        if (!can) return;
        const moves = s.moves orelse return;
        c.w.steps +%= moves.transitions.of.len;
        const t = moves.transitionOf(names[prop]) orelse return;
        if (!(@max(t.length, 0) + t.delay > 0)) return;
        try c.start(node, .{ .prop = prop, .name = t.name, .set = c.now, .delay = t.delay, .length = @max(0, t.length) });
    }

    fn animate(c: *const Compare, node: dom.Ref, moves: *const style.Moves) error{OutOfMemory}!void {
        c.w.steps +%= moves.animations.of.len;
        for (moves.animations.of) |a| {
            if (!c.p.styles.hasFrames(a.name)) continue;
            // Without a length its events come one after the other at once.
            try c.start(node, .{ .prop = null, .name = a.name, .set = c.now, .held = if (a.paused) 0 else null, .delay = a.delay, .length = @max(0, a.length), .rounds = if (a.length > 0) a.rounds else 1 });
        }
    }

    /// The animations are the ones they were, with other times, or paused, or going again.
    fn retime(c: *const Compare, node: dom.Ref, moves: *const style.Moves) void {
        const l = c.m.moves.getPtr(node) orelse return;
        c.w.steps +%= l.items.len * moves.animations.of.len;
        for (l.items) |*x| if (x.prop == null) for (moves.animations.of) |a| if (std.mem.eql(u8, a.name, x.name)) {
            if (x.held) |h| x.set = c.now - h;
            x.held = if (a.paused) c.now - x.set else null;
            x.delay = a.delay;
            x.length = @max(0, a.length);
            x.rounds = if (a.length > 0) a.rounds else 1;
        };
    }

    fn start(c: *const Compare, node: dom.Ref, x: Move) error{OutOfMemory}!void {
        const m = c.m;
        const a = c.w.a;
        if (m.count >= policy.limits.timers) return;
        var own = x;
        own.name = try a.dupe(u8, x.name);
        errdefer a.free(own.name);
        const got = try m.moves.getOrPut(a, node);
        if (!got.found_existing) got.value_ptr.* = .empty;
        try got.value_ptr.append(a, own);
        m.count += 1;
    }

    /// The page hears of the end of what it has heard of.
    fn stop(c: *const Compare, node: dom.Ref, which: union(enum) { all, animations, transition: u8 }) error{OutOfMemory}!void {
        const m = c.m;
        const l = m.moves.getPtr(node) orelse return;
        c.w.steps +%= l.items.len;
        var i: usize = 0;
        while (i < l.items.len) {
            const x = &l.items[i];
            if (!switch (which) {
                .all => true,
                .animations => x.prop == null,
                .transition => |k| x.prop == k,
            }) {
                i += 1;
                continue;
            }
            if (x.phase != .fresh and (x.prop != null or x.phase == .runs)) {
                const active = (x.held orelse c.now - x.set) - x.delay;
                try m.tell(c.w, node, if (x.prop == null) .animationcancel else .transitioncancel, x.name, @min(@max(0, active), x.whole()), c.now);
            }
            m.drop(c.w, l, i);
        }
    }
};
