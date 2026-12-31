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
    /// Of the names of its animations, 0 for none.
    animations: u64,
    /// Of their times.
    timing: u32,
    /// Its own `display` is not `none`.
    shown: bool,
    round: u32,
};

/// A transition or an animation on its way. Times are the page's, in milliseconds.
const Move = struct {
    node: dom.Ref,
    /// Of `names`; null for an animation.
    prop: ?u8,
    /// What the events call it. Owned.
    name: []const u8,
    /// The delay is over.
    began: f64,
    /// Before the delay.
    set: f64,
    /// How long it had gone on, delay included, when it was paused.
    held: ?f64 = null,
    /// Of one round.
    length: f64,
    rounds: f64 = 1,
    /// Rounds that are over, once it runs.
    round: ?f64 = null,

    fn due(m: *const Move) f64 {
        if (m.held != null) return std.math.inf(f64);
        const n = m.round orelse return m.began;
        return m.began + m.length * @min(n + 1, m.rounds);
    }
};

const Kind = enum { transitionrun, transitionstart, transitionend, transitioncancel, animationstart, animationiteration, animationend, animationcancel };

/// An event to send. The name is owned.
const Tell = struct { node: dom.Ref, kind: Kind, name: []const u8, elapsed: f64 };

pub const Motion = struct {
    before: std.AutoHashMapUnmanaged(dom.Ref, Before) = .empty,
    moves: std.ArrayList(Move) = .empty,
    untold: std.ArrayList(Tell) = .empty,
    round: u32 = 0,
    /// Some element has a transition or an animation that takes time.
    some: bool = false,
    /// The page of the last layout, when nothing in it could move and nothing was kept of it: its
    /// styles stand until the next, and are those of the nodes with these generations.
    still: ?*const Page = null,
    gens: std.ArrayList(u32) = .empty,

    pub fn deinit(m: *Motion, w: *World) void {
        for (m.moves.items) |x| w.a.free(x.name);
        for (m.untold.items) |x| w.a.free(x.name);
        m.moves.deinit(w.a);
        m.untold.deinit(w.a);
        m.before.deinit(w.a);
        m.gens.deinit(w.a);
    }

    /// Page time of the next event; null when none is to come.
    pub fn next(m: *const Motion, now: f64) ?f64 {
        if (m.untold.items.len > 0) return now;
        var best: ?f64 = null;
        for (m.moves.items) |*x| {
            const t = x.due();
            if (std.math.isFinite(t) and (best == null or t < best.?)) best = t;
        }
        return best;
    }

    // ---- what a layout changed ------------------------------------------------------------------------

    /// A script writes the first transition of the page, most often together with what is to move:
    /// that moves from where it was at the last layout.
    pub fn styled(m: *Motion, w: *World, text: []const u8) error{OutOfMemory}!void {
        const p = m.still orelse return;
        if (std.mem.indexOf(u8, text, "transition") == null) return;
        m.still = null;
        m.round +%= 1;
        w.steps +%= p.styles.of.len;
        for (p.styles.of, m.gens.items, 0..) |maybe, gen, i| {
            const s = maybe orelse continue;
            const ref = w.doc.ref(@intCast(i));
            if (ref.gen == gen) try m.before.put(w.a, ref, .{ .print = printOf(s), .animations = 0, .timing = 0, .shown = s.display != .none, .round = m.round });
        }
    }

    /// The page has been laid out anew. No script runs here: events wait for `turn`.
    pub fn compare(m: *Motion, w: *World, p: *const Page) error{OutOfMemory}!void {
        const some = for (p.styles.of) |x| {
            if (x) |s| if (s.moves != null) break true;
        } else false;
        // Without a transition anywhere there is nothing to remember.
        if (!some and m.moves.items.len == 0 and !p.styles.may_move) {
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
        w.steps +%= p.styles.of.len;
        for (p.styles.of, 0..) |maybe, i| {
            const s = maybe orelse continue;
            const id: dom.NodeId = @intCast(i);
            const ref = w.doc.ref(id);
            const old = m.before.get(ref);
            const print = printOf(s);
            if (old) |o| if (o.round == last and !std.mem.eql(u32, &o.print, &print)) {
                if (m.moves.items.len > 0 or s.moves != null) if (c.rendered(id, false) and c.rendered(id, true))
                    for (o.print, print, 0..) |a, b, k| if (a != b) try c.changed(ref, s, @intCast(k), a != 0 and b != 0);
            };
            var running: u64 = 0;
            var timing: u32 = 0;
            if (s.moves) |x| if (x.animates() and c.rendered(id, false)) {
                running = x.key();
                timing = timingOf(x);
                if (running != if (old) |o| o.animations else 0) {
                    try c.cancel(ref);
                    try c.animate(ref, x);
                } else if (timing != old.?.timing) c.retime(ref, x);
            };
            if (running == 0) if (old) |o| if (o.animations != 0) try c.cancel(ref);
            try m.before.put(w.a, ref, .{ .print = print, .animations = running, .timing = timing, .shown = s.display != .none, .round = m.round });
        }
        // What has left the page, or is shown no more, moves no more.
        var i: usize = 0;
        while (i < m.moves.items.len) {
            const id = w.doc.deref(m.moves.items[i].node);
            if (id != dom.none and w.doc.isConnected(id) and c.rendered(id, false)) i += 1 else try c.stop(i, id != dom.none and w.doc.isConnected(id));
        }
        var gone: std.ArrayList(dom.Ref) = .empty;
        defer gone.deinit(w.a);
        var it = m.before.iterator();
        while (it.next()) |e| if (e.value_ptr.round != m.round) try gone.append(w.a, e.key_ptr.*);
        for (gone.items) |r| _ = m.before.remove(r);
    }

    // ---- events ---------------------------------------------------------------------------------------

    /// Send what is due, in the order of time. False when nothing was.
    pub fn turn(m: *Motion, w: *World) Error!bool {
        const now = w.host.now(w.host.ctx);
        if (m.untold.items.len == 0) {
            var best: ?usize = null;
            for (m.moves.items, 0..) |*x, i| if (x.due() <= now and (best == null or x.due() < m.moves.items[best.?].due())) {
                best = i;
            };
            try m.pass(w, best orelse return false, now);
        }
        const t = m.untold.orderedRemove(0);
        defer w.a.free(t.name);
        if (t.kind == .transitionrun) try m.startAtOnce(w, &t, now);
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

    /// A transition without a delay starts before others are told that they run.
    fn startAtOnce(m: *Motion, w: *World, t: *const Tell, now: f64) error{OutOfMemory}!void {
        w.steps +%= m.moves.items.len;
        for (m.moves.items) |*x| if (x.prop != null and x.round == null and std.meta.eql(x.node, t.node) and std.mem.eql(u8, x.name, t.name)) {
            if (x.due() > now) return;
            try m.tell(w, x, .transitionstart, 0);
            x.round = 0;
            // To the front.
            return std.mem.rotate(Tell, m.untold.items, m.untold.items.len - 1);
        };
    }

    /// The next thing that happens to move `i`.
    fn pass(m: *Motion, w: *World, i: usize, now: f64) Error!void {
        const x = &m.moves.items[i];
        const n = x.round orelse {
            x.round = 0;
            // One with a delay below 0 begins in the middle.
            return m.tell(w, x, if (x.prop == null) .animationstart else .transitionstart, 0);
        };
        if (n + 1 >= x.rounds) {
            const whole = x.length * x.rounds;
            try m.tell(w, x, if (x.prop == null) .animationend else .transitionend, whole);
            w.a.free(x.name);
            _ = m.moves.orderedRemove(i);
            return;
        }
        // Rounds that nobody could watch count as one.
        x.round = @max(n + 1, @min(@floor((now - x.began) / x.length), x.rounds - 1));
        try m.tell(w, x, .animationiteration, x.round.? * x.length);
    }

    fn tell(m: *Motion, w: *World, x: *const Move, kind: Kind, elapsed: f64) error{OutOfMemory}!void {
        const name = try w.a.dupe(u8, x.name);
        errdefer w.a.free(name);
        try m.untold.append(w.a, .{ .node = x.node, .kind = kind, .name = name, .elapsed = elapsed });
    }
};

fn timingOf(moves: *const style.Moves) u32 {
    var h: std.hash.Wyhash = .init(0);
    var it = moves.animations();
    while (it.next()) |a| mix(&h, .{ a.length, a.delay, a.rounds, a.paused });
    return @truncate(h.final());
}

const Compare = struct {
    m: *Motion,
    w: *World,
    p: *const Page,
    now: f64,

    /// Whether no `display: none` hides the element, now or at the layout before.
    fn rendered(c: *const Compare, id: dom.NodeId, before: bool) bool {
        var at = id;
        while (at != dom.none) : (at = c.p.styles.flat.parent(at)) {
            c.w.steps +%= 1;
            if (c.w.doc.get(at).kind != .element) continue;
            if (before) {
                const b = c.m.before.get(c.w.doc.ref(at)) orelse return false;
                if (!b.shown) return false;
            } else {
                const s = if (at < c.p.styles.of.len) c.p.styles.of[at] orelse return false else return false;
                if (s.display == .none) return false;
            }
        }
        return true;
    }

    fn changed(c: *const Compare, node: dom.Ref, s: *const Style, prop: u8, can: bool) error{OutOfMemory}!void {
        for (c.m.moves.items, 0..) |*x, i| if (x.prop == prop and std.meta.eql(x.node, node)) {
            try c.stop(i, true);
            break;
        };
        if (!can) return;
        const t = (s.moves orelse return).transitionOf(names[prop]) orelse return;
        if (!(@max(t.length, 0) + t.delay > 0)) return;
        try c.start(.{ .node = node, .prop = prop, .name = t.name, .set = c.now, .began = c.now + t.delay, .length = @max(0, t.length) });
    }

    fn animate(c: *const Compare, node: dom.Ref, moves: *const style.Moves) error{OutOfMemory}!void {
        var it = moves.animations();
        while (it.next()) |a| {
            if (!c.p.styles.hasFrames(a.name)) continue;
            // Without a length its events come one after the other at once.
            try c.start(.{ .node = node, .prop = null, .name = a.name, .set = c.now, .held = if (a.paused) 0 else null, .began = c.now + a.delay, .length = @max(0, a.length), .rounds = if (a.length > 0) a.rounds else 1 });
        }
    }

    /// The animations are the ones they were, with other times, or paused, or going again.
    fn retime(c: *const Compare, node: dom.Ref, moves: *const style.Moves) void {
        c.w.steps +%= c.m.moves.items.len;
        for (c.m.moves.items) |*x| if (x.prop == null and std.meta.eql(x.node, node)) {
            var it = moves.animations();
            while (it.next()) |a| if (std.mem.eql(u8, a.name, x.name)) {
                if (x.held) |h| x.set = c.now - h;
                x.held = if (a.paused) c.now - x.set else null;
                x.began = x.set + a.delay;
                x.length = @max(0, a.length);
                x.rounds = if (a.length > 0) a.rounds else 1;
            };
        };
    }

    fn start(c: *const Compare, x: Move) error{OutOfMemory}!void {
        const m = c.m;
        const a = c.w.a;
        if (m.moves.items.len >= policy.limits.timers) return;
        var own = x;
        own.name = try a.dupe(u8, x.name);
        errdefer a.free(own.name);
        try m.moves.append(a, own);
        if (x.prop != null) try m.tell(c.w, &own, .transitionrun, 0);
    }

    fn cancel(c: *const Compare, node: dom.Ref) error{OutOfMemory}!void {
        var i: usize = 0;
        while (i < c.m.moves.items.len) {
            const x = &c.m.moves.items[i];
            if (x.prop == null and std.meta.eql(x.node, node)) try c.stop(i, true) else i += 1;
        }
    }

    fn stop(c: *const Compare, i: usize, told: bool) error{OutOfMemory}!void {
        const x = c.m.moves.items[i];
        defer c.w.a.free(x.name);
        _ = c.m.moves.orderedRemove(i);
        if (told) try c.m.tell(c.w, &x, if (x.prop == null) .animationcancel else .transitioncancel, @max(0, c.now - x.began));
    }
};
