//! `transition` and `animation`: as written, and as lists. css-transitions-1, css-animations-1.

const std = @import("std");

/// So many transitions or animations of an element count, and so much of what is written.
const most = 64;
const most_text = 4096;

/// As written. A shorthand clears what its longhands said.
pub const Said = struct {
    transition: Set = .{},
    animation: Set = .{},

    const Set = struct {
        all: []const u8 = "",
        name: []const u8 = "",
        duration: []const u8 = "",
        delay: []const u8 = "",
        count: []const u8 = "",
        state: []const u8 = "",
    };

    pub fn any(m: *const Said) bool {
        return m.transition.all.len + m.transition.duration.len + m.transition.delay.len + m.animation.all.len + m.animation.name.len > 0;
    }

    pub fn set(m: *Said, full: []const u8, raw: []const u8) void {
        const prop = if (std.mem.startsWith(u8, full, "-webkit-")) full[8..] else full;
        const wide = for ([_][]const u8{ "initial", "unset", "revert", "revert-layer" }) |x| {
            if (std.ascii.eqlIgnoreCase(raw, x)) break true;
        } else false;
        const value = if (wide) "" else raw;
        inline for (.{ "transition", "animation" }) |group| if (std.mem.startsWith(u8, prop, group)) {
            const s = &@field(m, group);
            const rest = prop[group.len..];
            if (rest.len == 0) {
                s.* = .{ .all = value };
                return;
            }
            inline for (.{ .{ "-property", "name" }, .{ "-name", "name" }, .{ "-duration", "duration" }, .{ "-delay", "delay" }, .{ "-iteration-count", "count" }, .{ "-play-state", "state" } }) |x| {
                // `initial` over a shorthand must count too.
                if (std.mem.eql(u8, rest, x[0])) @field(s, x[1]) = if (wide) Default.of(x[1]) else raw;
            }
            return;
        };
    }

    const Default = struct {
        fn of(name: []const u8) []const u8 {
            if (std.mem.eql(u8, name, "count")) return "1";
            return if (std.mem.eql(u8, name, "state")) "running" else if (std.mem.eql(u8, name, "name")) "" else "0s";
        }
    };

    pub const Place = [24]usize;

    /// Where in memory all of it stands.
    pub fn place(m: *const Said) Place {
        var p: Place = @splat(0);
        var i: usize = 0;
        inline for (.{ "transition", "animation" }) |g| inline for (.{ "all", "name", "duration", "delay", "count", "state" }) |f| {
            const x = @field(@field(m, g), f);
            if (x.len > 0) p[i..][0..2].* = .{ @intFromPtr(x.ptr), x.len };
            i += 2;
        };
        return p;
    }

    /// `steps` goes up by the work.
    pub fn read(m: *const Said, arena: std.mem.Allocator, steps: *u64) std.mem.Allocator.Error!Moves {
        var t = m.transition;
        // Only times are given.
        if (t.all.len + t.name.len == 0) t.name = "all";
        var out: Moves = .{ .transitions = try list(&t, arena, steps), .animations = .{} };
        if (m.animation.all.len + m.animation.name.len == 0) return out;
        out.animations = try list(&m.animation, arena, steps);
        var names: std.hash.Wyhash = .init(1);
        var times: std.hash.Wyhash = .init(2);
        for (out.animations.of) |*a| {
            names.update(a.name);
            names.update(",");
            for ([_]f64{ a.length, a.delay, a.rounds, if (a.paused) 1 else 0 }) |x| times.update(std.mem.asBytes(&x));
        }
        out.names = names.final() | 1;
        out.times = times.final();
        return out;
    }

    fn list(s: *const Set, arena: std.mem.Allocator, steps: *u64) std.mem.Allocator.Error!List {
        var parts: [6][most][]const u8 = undefined;
        var n: [6]usize = undefined;
        const fields = .{ "all", "name", "duration", "delay", "count", "state" };
        inline for (fields, 0..) |f, i| {
            const text = @field(s, f);
            steps.* +%= 1 + @min(text.len, most_text) / 16;
            n[i] = if (text.len > 0) split(text, &parts[i]) else 0;
        }
        var out: List = .{ .lens = undefined };
        inline for (.{ 2, 3, 4, 5 }, &out.lens) |i, *x| x.* = @intCast(if (n[i] > 0) n[i] else n[0]);
        const of = try arena.alloc(One, if (n[1] > 0) n[1] else n[0]);
        // Values are repeated until there is one for each name.
        for (of, 0..) |*x, i| {
            x.* = .{ .name = "" };
            if (n[0] > 0) shorthand(parts[0][i % n[0]], x);
            if (n[1] > 0) x.name = std.mem.trim(u8, parts[1][i], "\"'");
            if (n[2] > 0) x.length = time(parts[2][i % n[2]]) orelse 0;
            if (n[3] > 0) x.delay = time(parts[3][i % n[3]]) orelse 0;
            if (n[4] > 0) x.rounds = roundsOf(parts[4][i % n[4]]) orelse 1;
            if (n[5] > 0) x.paused = std.ascii.eqlIgnoreCase(parts[5][i % n[5]], "paused");
        }
        out.of = of;
        return out;
    }

    /// The parts between commas. At least one.
    fn split(text: []const u8, into: *[most][]const u8) usize {
        var n: usize = 0;
        var from: usize = 0;
        var depth: usize = 0;
        for (text[0..@min(text.len, most_text)], 0..) |c, k| {
            if (c == '(') depth += 1;
            if (c == ')') depth -|= 1;
            if (c != ',' or depth > 0) continue;
            into[n] = std.mem.trim(u8, text[from..k], " \t\r\n");
            n += 1;
            from = k + 1;
            if (n == most) return n;
        }
        // The part that the end of what is read cuts through is left out.
        if (text.len > most_text) {
            if (n > 0) return n;
            into[0] = "";
        } else into[n] = std.mem.trim(u8, text[from..], " \t\r\n");
        return n + 1;
    }

    fn shorthand(text: []const u8, x: *One) void {
        var from: usize = 0;
        var depth: usize = 0;
        var times: usize = 0;
        for (0..text.len + 1) |k| {
            const c = if (k < text.len) text[k] else ' ';
            if (c == '(') depth += 1;
            if (c == ')') depth -|= 1;
            if (depth > 0 or c != ' ' and c != '\t' and c != '\n' and c != '\r') continue;
            const w = text[from..k];
            from = k + 1;
            if (w.len == 0) continue;
            if (time(w)) |t| {
                if (times == 0) x.length = t else x.delay = t;
                times += 1;
            } else if (std.ascii.eqlIgnoreCase(w, "paused")) {
                x.paused = true;
            } else if (roundsOf(w)) |n| {
                x.rounds = n;
            } else if (std.mem.indexOfScalar(u8, w, '(') == null and !keyword(w)) x.name = std.mem.trim(u8, w, "\"'");
        }
    }

    fn keyword(w: []const u8) bool {
        for ([_][]const u8{
            "ease",    "linear",    "ease-in",           "ease-out", "ease-in-out", "step-start", "step-end",       "normal",
            "reverse", "alternate", "alternate-reverse", "none",     "forwards",    "backwards",  "both",           "running",
            "auto",    "allow-discrete",
        }) |x| if (std.ascii.eqlIgnoreCase(w, x)) return true;
        return false;
    }

    fn time(w: []const u8) ?f64 {
        const ms = std.ascii.endsWithIgnoreCase(w, "ms");
        if (!ms and !std.ascii.endsWithIgnoreCase(w, "s")) return null;
        const n = number(w[0 .. w.len - @as(usize, if (ms) 2 else 1)]) orelse return null;
        // Longer than any page lives, and far from what cannot be added up.
        return std.math.clamp(if (ms) n else n * 1000, -1e15, 1e15);
    }

    fn roundsOf(w: []const u8) ?f64 {
        if (std.ascii.eqlIgnoreCase(w, "infinite")) return std.math.inf(f64);
        const n = number(w) orelse return null;
        return if (n < 0) null else n;
    }

    fn number(w: []const u8) ?f64 {
        if (w.len == 0 or std.mem.indexOfNone(u8, w, "0123456789.+-eE") != null) return null;
        const n = std.fmt.parseFloat(f64, w) catch return null;
        return if (std.math.isFinite(n)) n else null;
    }
};

/// Milliseconds.
pub const One = struct { name: []const u8, length: f64 = 0, delay: f64 = 0, rounds: f64 = 1, paused: bool = false };

pub const List = struct {
    of: []const One = &.{},
    /// How many values there are for duration, delay, count and play state.
    lens: [4]u8 = @splat(0),
};

pub const Moves = struct {
    transitions: List,
    animations: List,
    /// Another number when the animations have other names; 0 without any.
    names: u64 = 0,
    /// Another number when they have other times.
    times: u64 = 0,

    /// The transition of a longhand: the last in the list that names it. Its name is the
    /// longhand's, or that of the part of the transform it means.
    pub fn transitionOf(m: *const Moves, longhand: []const u8) ?One {
        var i = m.transitions.of.len;
        while (i > 0) {
            i -= 1;
            var own = m.transitions.of[i];
            const name = if (std.mem.startsWith(u8, own.name, "-webkit-")) own.name[8..] else own.name;
            own.name = longhand;
            if (std.mem.eql(u8, longhand, "transform")) for ([_][]const u8{ "translate", "scale", "rotate" }) |y| if (std.ascii.eqlIgnoreCase(name, y)) {
                own.name = y;
                return own;
            };
            if (name.len == 0 or covers(name, longhand)) return own;
        }
        return null;
    }

    /// Whether `name`, a longhand, a shorthand or `all`, stands for the longhand.
    fn covers(name: []const u8, longhand: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(name, "all") or std.ascii.eqlIgnoreCase(name, longhand)) return true;
        if (std.ascii.eqlIgnoreCase(name, "gap")) return std.mem.endsWith(u8, longhand, "-gap");
        if (std.ascii.eqlIgnoreCase(name, "inset")) return for ([_][]const u8{ "top", "right", "bottom", "left" }) |x| {
            if (std.mem.eql(u8, x, longhand)) break true;
        } else false;
        // `border-color` is every `border-*-color`, `border-top` every `border-top-*`.
        for ([_][]const u8{ "border-color", "border-width", "border-radius" }) |x| if (std.ascii.eqlIgnoreCase(name, x))
            return std.mem.startsWith(u8, longhand, "border-") and std.mem.endsWith(u8, longhand, x[6..]);
        return longhand.len > name.len and longhand[name.len] == '-' and std.ascii.eqlIgnoreCase(name, longhand[0..name.len]);
    }
};

test "transitions and animations are read from shorthands, longhands and lists" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const get = struct {
        fn f(x: *std.heap.ArenaAllocator, said: *const Said) !Moves {
            var steps: u64 = 0;
            return said.read(x.allocator(), &steps);
        }
    }.f;
    var m: Said = .{};
    m.set("transition", "opacity .3s ease-in, transform 200ms cubic-bezier(0, 1, .5, 1) 1s");
    try std.testing.expectEqual(@as(f64, 300), (try get(&arena, &m)).transitionOf("opacity").?.length);
    try std.testing.expectEqual(@as(f64, 1000), (try get(&arena, &m)).transitionOf("transform").?.delay);
    try std.testing.expect((try get(&arena, &m)).transitionOf("color") == null);
    m.set("transition-duration", "1s");
    try std.testing.expectEqual(@as(f64, 1000), (try get(&arena, &m)).transitionOf("transform").?.length);
    m.set("transition", "border-color 1s, all 2s, margin 3s");
    try std.testing.expectEqual(@as(f64, 2000), (try get(&arena, &m)).transitionOf("border-top-color").?.length);
    try std.testing.expectEqual(@as(f64, 3000), (try get(&arena, &m)).transitionOf("margin-left").?.length);
    m.set("transition", "translate 1s");
    try std.testing.expectEqualStrings("translate", (try get(&arena, &m)).transitionOf("transform").?.name);
    m.set("transition", "none");
    try std.testing.expect(!(((try get(&arena, &m)).transitionOf("opacity") orelse One{ .name = "" }).length > 0));
    m = .{};
    m.set("transition-duration", "50ms");
    try std.testing.expectEqual(@as(f64, 50), (try get(&arena, &m)).transitionOf("left").?.length);

    m.set("animation", "2s spin infinite linear, fade 100ms 3 ease-out 50ms both");
    const l = (try get(&arena, &m)).animations.of;
    try std.testing.expectEqual(2, l.len);
    try std.testing.expectEqualStrings("spin", l[0].name);
    try std.testing.expect(std.math.isInf(l[0].rounds));
    try std.testing.expectEqualStrings("fade", l[1].name);
    try std.testing.expectEqual([3]f64{ 100, 50, 3 }, [3]f64{ l[1].length, l[1].delay, l[1].rounds });
    // Of a long list the beginning counts.
    const long: [100_000]u8 = @splat(',');
    m.set("animation-name", &long);
    var steps: u64 = 0;
    try std.testing.expectEqual(most, (try m.read(arena.allocator(), &steps)).animations.of.len);
    const one: [100_000]u8 = @splat('a');
    m.set("animation-name", &one);
    try std.testing.expectEqualStrings("", (try m.read(arena.allocator(), &steps)).animations.of[0].name);
    try std.testing.expect(steps > 500);
}
