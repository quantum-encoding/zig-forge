//! The cascade: which declarations win for each element, and the computed style they give.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const Flat = @import("../html/flat.zig").Flat;
const tk = @import("tokenizer.zig");
const values = @import("values.zig");
const props = @import("props.zig");
const effects = @import("effects.zig");
const selector = @import("selector.zig");
const sheet = @import("sheet.zig");
const typefaces = @import("../text.zig");
const path = @import("../paint/path.zig");
const Color = values.Color;
const Length = values.Length;
const Kw = props.Kw;
const Decl = props.Decl;
const Prop = props.Prop;
const NodeId = dom.NodeId;
const Document = dom.Document;

pub const LineHeight = union(enum) { normal, factor: f32, px: f32 };

pub const Side = struct {
    width: f32 = 0,
    style: Kw = .none,
    /// Null means the element's own `color`.
    color: ?Color = null,
};

pub const Shadow = struct { x: f32, y: f32, blur: f32, spread: f32, color: ?Color, inset: bool = false };

/// One picture of a background or a mask; the first of a list is on top.
pub const Layer = struct {
    image: props.Image,
    repeat: Kw = .repeat,
    /// `cover`, `contain`, or `auto` when `size` says.
    fit: Kw = .auto,
    size: [2]Length = @splat(Length.auto),
    pos: [2]Length = @splat(Length.zero),
    /// The box it is painted within, and the box it is placed in.
    clip: Kw = .border_box,
    origin: Kw = .padding_box,
    /// How a mask combines with the ones below it.
    composite: Kw = .add,
};

/// How SVG shapes and text are painted. Inherited, except the last five.
pub const Ink = struct {
    pub const Paint = union(enum) {
        none,
        context_fill,
        context_stroke,
        /// Null means the element's own `color`.
        color: ?Color,
        server: struct { id: []const u8, fallback: *const Paint },
    };

    fill: Paint = .{ .color = Color.black },
    stroke: Paint = .none,
    width: Length = .{ .px = 1 },
    cap: path.Cap = .butt,
    join: path.Join = .miter,
    miter_limit: f32 = 4,
    dash: []const Length = &.{},
    dash_offset: Length = .zero,
    fill_rule: path.Rule = .non_zero,
    clip_rule: path.Rule = .non_zero,
    fill_opacity: f32 = 1,
    stroke_opacity: f32 = 1,
    anchor: Kw = .start,
    baseline: Kw = .auto,
    fixed_width: bool = false,
    /// Ids of the markers at the start, the corners between and the end.
    markers: [3]?[]const u8 = @splat(null),
    stroke_first: bool = false,
    stop_color: ?Color = Color.black,
    stop_opacity: f32 = 1,

    pub const initial: Ink = .{};

    fn isDefaultHere(i: *const Ink) bool {
        return i.baseline == .auto and !i.fixed_width and i.stop_opacity == 1 and i.stop_color != null and i.stop_color.?.eql(Color.black);
    }
};

/// A transform that does more than move the box.
pub const Transform = struct {
    ops: []const effects.Op,
    origin: [2]Length,

    /// The matrix for a border box at `x`, `y` on the page.
    pub fn matrix(t: *const Transform, x: f32, y: f32, w: f32, h: f32) effects.Matrix {
        const ox = x + t.origin[0].resolve(w);
        const oy = y + t.origin[1].resolve(h);
        var m: effects.Matrix = .{ 1, 0, 0, 1, ox, oy };
        for (t.ops) |op| m = effects.multiply(m, switch (op) {
            .move => |v| .{ 1, 0, 0, 1, v[0].resolve(w), v[1].resolve(h) },
            .matrix => |k| k,
        });
        return effects.multiply(m, .{ 1, 0, 0, 1, -ox, -oy });
    }
};

pub const Container = enum {
    none,
    width,
    both,

    fn of(value: []const u8) Container {
        var it = std.mem.tokenizeAny(u8, value, " \t\n");
        while (it.next()) |w| {
            if (std.ascii.eqlIgnoreCase(w, "inline-size")) return .width;
            if (std.ascii.eqlIgnoreCase(w, "size")) return .both;
        }
        return .none;
    }
};

/// Content boxes of the page's containers, by element.
pub const Sizes = std.AutoHashMapUnmanaged(NodeId, [2]f32);
pub const no_sizes: Sizes = .empty;

pub const Outline = struct {
    width: f32 = 3,
    /// `auto` is the browser's own focus ring.
    style: Kw = .none,
    /// Null where the page leaves it to the browser: the ring's colour for `auto`, else the text's.
    color: ?Color = null,
    offset: f32 = 0,
};

pub const Style = struct {
    // Inherited.
    font_size: f32 = 16,
    color: Color = Color.black,
    line_height: LineHeight = .normal,
    visibility: Kw = .visible,
    pointer_events: Kw = .auto,
    families: []const []const u8 = &.{"serif"},
    weight: u16 = 400,
    italic: bool = false,
    /// The font these three come to.
    face: typefaces.FontId = 0,
    small_caps: bool = false,
    text_align: Kw = .start,
    text_transform: Kw = .none,
    text_indent: Length = .zero,
    letter_spacing: f32 = 0,
    word_spacing: f32 = 0,
    white_space: Kw = .normal,
    /// Words may be split when they do not fit a line.
    break_words: bool = false,
    break_all: bool = false,
    list_type: Kw = .disc,
    list_string: ?[]const u8 = null,
    list_inside: bool = false,
    collapse: bool = false,
    spacing_x: f32 = 0,
    spacing_y: f32 = 0,
    caption_bottom: bool = false,
    quotes: []const []const u8 = &.{ "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}" },
    /// Decorations drawn over this element's text: its own and those of the inline elements
    /// around it.
    decoration: u8 = 0,
    decoration_color: ?Color = null,
    /// Null for the usual thickness and distance below the baseline.
    decoration_thick: ?f32 = null,
    decoration_style: Kw = .solid,
    underline_offset: ?f32 = null,
    vars: ?*const Vars = null,
    text_shadows: []const Shadow = &.{},
    /// What a chosen checkbox or radio button is filled with; null for the browser's own colour.
    accent: ?Color = null,
    ink: *const Ink = &Ink.initial,

    // Not inherited.
    display: Kw = .@"inline",
    position: Kw = .static,
    float: Kw = .none,
    clear: Kw = .none,
    border_box: bool = false,
    opacity: f32 = 1,
    overflow_x: Kw = .visible,
    overflow_y: Kw = .visible,
    z_index: ?i32 = null,
    clip_hidden: bool = false,
    width: Length = .auto,
    height: Length = .auto,
    min_width: Length = .auto,
    min_height: Length = .auto,
    max_width: Length = .none,
    max_height: Length = .none,
    aspect_ratio: f32 = 0,
    margin: [4]Length = @splat(Length.zero),
    padding: [4]Length = @splat(Length.zero),
    inset: [4]Length = @splat(Length.auto),
    border: [4]Side = @splat(.{}),
    radius: [4]Length = @splat(Length.zero),
    background_color: Color = Color.transparent,
    background_layers: []const Layer = &.{},
    /// The box the background colour fills; `text` cuts the whole background to the text.
    background_clip: Kw = .border_box,
    vertical_align: Kw = .baseline,
    vertical_shift: Length = .zero,
    content: ?[]const props.ContentItem = null,
    counter_reset: []const props.CounterOp = &.{},
    counter_increment: []const props.CounterOp = &.{},
    table_fixed: bool = false,
    flex_direction: Kw = .row,
    flex_wrap: Kw = .nowrap,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: Length = .auto,
    justify_content: Kw = .normal,
    align_items: Kw = .normal,
    align_self: Kw = .auto,
    align_content: Kw = .normal,
    justify_items: Kw = .normal,
    justify_self: Kw = .auto,
    order: i32 = 0,
    row_gap: Length = .zero,
    column_gap: Length = .zero,
    grid_columns: []const props.Track = &.{},
    grid_rows: []const props.Track = &.{},
    grid_auto_rows: []const props.Track = &.{},
    grid_auto_columns: []const props.Track = &.{},
    grid_areas: props.Areas = .{ .cols = 0, .cells = &.{} },
    grid_column_flow: bool = false,
    grid_row: [2]props.Line = .{ .auto, .auto },
    grid_column: [2]props.Line = .{ .auto, .auto },
    outline: Outline = .{},
    /// Form controls look as the browser draws them, not only as the page's rules say.
    native: bool = true,
    object_fit: Kw = .fill,
    object_pos: [2]Length = .{ .{ .pct = 0.5 }, .{ .pct = 0.5 } },
    masks: []const Layer = &.{},
    shadows: []const Shadow = &.{},
    /// A transform that only moves the box, in the box's own size where it is a percentage.
    move: ?[2]Length = null,
    transform: ?*const Transform = null,
    filters: []const effects.Filter = &.{},
    backdrop: []const effects.Filter = &.{},
    shape: ?effects.Shape = null,
    blend: effects.Blend = .normal,
    /// Blending inside stays inside.
    isolated: bool = false,
    /// An animation moves, shows or cuts it in some way that is not worked out here.
    animated: bool = false,
    /// Its transitions and animations, when some are set.
    moves: ?*const Moves = null,
    /// What `@container` and the `cqw` units inside may go by: nothing, its width, or both
    /// its sides.
    container: Container = .none,
    /// Its names, spaces between them.
    container_names: []const u8 = "",
    /// `transform-origin`, when set.
    origin: ?[2]Length = null,
    /// Show at most this many lines; 0 for all.
    clamp: u16 = 0,
    ellipsis: bool = false,

    pub const initial: Style = .{};

    /// The starting point for a child: inherited values kept, the rest initial.
    pub fn inherit(p: *const Style) Style {
        var s: Style = .{};
        inline for (inherited_fields) |f| @field(s, f) = @field(p, f);
        return s;
    }

    pub fn isPositioned(s: *const Style) bool {
        return s.position != .static or s.move != null or s.transform != null;
    }

    /// Everything inside is painted together, then put on the page through some effect.
    pub fn isolates(s: *const Style) bool {
        return s.opacity < 1 or s.transform != null or s.filters.len > 0 or s.backdrop.len > 0 or s.masks.len > 0 or s.shape != null or s.blend != .normal or s.isolated;
    }

    pub fn outOfFlow(s: *const Style) bool {
        return s.position == .absolute or s.position == .fixed;
    }

    pub fn clips(s: *const Style) bool {
        return s.overflow_x != .visible or s.overflow_y != .visible;
    }

    pub fn borderColor(s: *const Style, i: usize) Color {
        return s.border[i].color orelse s.color;
    }
};

const inherited_fields = .{
    "font_size",      "color",       "line_height",   "visibility",  "pointer_events", "families",     "weight",         "italic",      "face",
    "small_caps",     "text_align",  "text_transform", "text_indent", "letter_spacing", "word_spacing", "white_space",
    "break_words",    "break_all",   "list_type",     "list_string", "list_inside",  "collapse",       "spacing_x",
    "spacing_y",      "caption_bottom", "quotes",     "decoration",  "decoration_color", "decoration_thick", "decoration_style", "underline_offset", "vars", "text_shadows", "accent", "ink",
};

/// `transition` and `animation` as written. A shorthand clears what its longhands said.
pub const Moves = struct {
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

    fn any(m: *const Moves) bool {
        return m.transition.all.len + m.transition.duration.len + m.transition.delay.len + m.animation.all.len + m.animation.name.len > 0;
    }

    fn set(m: *Moves, full: []const u8, raw: []const u8) void {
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

    pub fn animates(m: *const Moves) bool {
        return m.animation.all.len + m.animation.name.len > 0;
    }

    /// Another number when its animations have other names; never 0.
    pub fn key(m: *const Moves) u64 {
        var h: std.hash.Wyhash = .init(1);
        var it = m.animations();
        while (it.next()) |a| {
            h.update(a.name);
            h.update(",");
        }
        return h.final() | 1;
    }

    /// Milliseconds.
    pub const One = struct { name: []const u8, length: f64 = 0, delay: f64 = 0, rounds: f64 = 1, paused: bool = false };

    pub const Iterator = struct {
        set: Set,
        i: usize = 0,

        /// How many values a longhand has: its own, or one for each part of the shorthand.
        pub fn count(it: *const Iterator, comptime longhand: []const u8) usize {
            const own = @field(it.set, longhand);
            var n: usize = 0;
            while (pick(if (own.len > 0) own else it.set.all, n, false) != null) n += 1;
            return n;
        }

        pub fn next(it: *Iterator) ?One {
            const s = &it.set;
            const names = if (s.name.len > 0) s.name else s.all;
            const text = pick(names, it.i, false) orelse return null;
            // Values are repeated until there is one for each name.
            var x: One = .{ .name = "" };
            if (s.all.len > 0) if (pick(s.all, it.i, true)) |t| shorthand(t, &x);
            if (s.name.len > 0) x.name = std.mem.trim(u8, text, "\"'");
            if (s.duration.len > 0) x.length = time(pick(s.duration, it.i, true).?) orelse 0;
            if (s.delay.len > 0) x.delay = time(pick(s.delay, it.i, true).?) orelse 0;
            if (s.count.len > 0) x.rounds = roundsOf(pick(s.count, it.i, true).?) orelse 1;
            if (s.state.len > 0) x.paused = std.ascii.eqlIgnoreCase(pick(s.state, it.i, true).?, "paused");
            it.i += 1;
            return x;
        }
    };

    pub fn animations(m: *const Moves) Iterator {
        return .{ .set = m.animation };
    }

    /// `all`, where only times are given.
    pub fn transitions(m: *const Moves) Iterator {
        var s = m.transition;
        if (s.all.len + s.name.len == 0) s.name = "all";
        return .{ .set = s };
    }

    /// The transition of a longhand: the last in the list that names it. Its name is the
    /// longhand's, or that of the part of the transform it means.
    pub fn transitionOf(m: *const Moves, longhand: []const u8) ?One {
        var it = m.transitions();
        var found: ?One = null;
        while (it.next()) |x| {
            var own = x;
            const name = if (std.mem.startsWith(u8, x.name, "-webkit-")) x.name[8..] else x.name;
            own.name = if (std.mem.eql(u8, longhand, "transform")) (for ([_][]const u8{ "translate", "scale", "rotate" }) |y| {
                if (std.ascii.eqlIgnoreCase(name, y)) break y;
            } else longhand) else longhand;
            if (own.name.ptr != longhand.ptr or name.len == 0 or covers(name, longhand)) found = own;
        }
        return found;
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

    /// The `i`th of a list with commas, from the start again after its end when it `repeats`.
    fn pick(list: []const u8, i: usize, repeats: bool) ?[]const u8 {
        var n: usize = 0;
        while (true) {
            var from: usize = 0;
            var depth: usize = 0;
            for (list, 0..) |c, k| {
                if (c == '(') depth += 1;
                if (c == ')') depth -|= 1;
                if (c != ',' or depth > 0) continue;
                if (n == i) return std.mem.trim(u8, list[from..k], " \t\r\n");
                n += 1;
                from = k + 1;
            }
            if (n == i) return std.mem.trim(u8, list[from..], " \t\r\n");
            n += 1;
            if (!repeats) return null;
            if (i >= n) return pick(list, i % n, false);
        }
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
        return if (ms) n else n * 1000;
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

test "transitions and animations are read from shorthands, longhands and lists" {
    var m: Moves = .{};
    m.set("transition", "opacity .3s ease-in, transform 200ms cubic-bezier(0, 1, .5, 1) 1s");
    try std.testing.expectEqual(@as(f64, 300), m.transitionOf("opacity").?.length);
    try std.testing.expectEqual(@as(f64, 1000), m.transitionOf("transform").?.delay);
    try std.testing.expect(m.transitionOf("color") == null);
    m.set("transition-duration", "1s");
    try std.testing.expectEqual(@as(f64, 1000), m.transitionOf("transform").?.length);
    m.set("transition", "border-color 1s, all 2s, margin 3s");
    try std.testing.expectEqual(@as(f64, 2000), m.transitionOf("border-top-color").?.length);
    try std.testing.expectEqual(@as(f64, 3000), m.transitionOf("margin-left").?.length);
    m.set("transition", "translate 1s");
    try std.testing.expectEqualStrings("translate", m.transitionOf("transform").?.name);
    m.set("transition", "none");
    try std.testing.expect(!((m.transitionOf("opacity") orelse Moves.One{ .name = "" }).length > 0));
    m = .{};
    m.set("transition-duration", "50ms");
    try std.testing.expectEqual(@as(f64, 50), m.transitionOf("left").?.length);

    m.set("animation", "2s spin infinite linear, fade 100ms 3 ease-out 50ms both");
    var it = m.animations();
    const a = it.next().?;
    try std.testing.expectEqualStrings("spin", a.name);
    try std.testing.expect(std.math.isInf(a.rounds));
    const b = it.next().?;
    try std.testing.expectEqualStrings("fade", b.name);
    try std.testing.expectEqual([3]f64{ 100, 50, 3 }, [3]f64{ b.length, b.delay, b.rounds });
    try std.testing.expect(it.next() == null);
}

/// Custom properties an element sets, on top of those it inherits.
pub const Vars = struct {
    parent: ?*const Vars,
    map: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    pub fn get(v: ?*const Vars, name: []const u8) ?[]const u8 {
        var at = v;
        while (at) |x| : (at = x.parent) if (x.map.get(name)) |r| return r;
        return null;
    }
};

pub const Styles = struct {
    /// By node; null for nodes that are not elements.
    of: []?*const Style,
    before: std.AutoHashMapUnmanaged(NodeId, *const Style) = .empty,
    after: std.AutoHashMapUnmanaged(NodeId, *const Style) = .empty,
    marker: std.AutoHashMapUnmanaged(NodeId, *const Style) = .empty,
    /// Elements inside pictures, by the `use` that shows them; instance 0 is where they stand.
    svg: std.AutoHashMapUnmanaged(SvgKey, *const Style) = .empty,
    /// What each `use` shows, as an instance of its own with its styles inherited from there.
    uses: std.AutoHashMapUnmanaged(SvgKey, Shown) = .empty,
    /// Elements by id, the first of each. Filled in when the document has pictures.
    ids: std.StringHashMapUnmanaged(NodeId) = .empty,
    /// Declarations that applied to something here and that this engine does not act on.
    gaps: std.StringArrayHashMapUnmanaged(Gap) = .empty,
    /// A `style` attribute may use shares of a container, as `50cqw` is.
    container_units: bool = false,
    /// Some rule sets a transition, whether it applies or not.
    may_move: bool = false,
    /// Names of the page's `@keyframes`.
    keyframes: std.StringHashMapUnmanaged(void) = .empty,
    /// The work of matching.
    steps: u64 = 0,
    /// The tree that was styled.
    flat: Flat,

    pub const SvgKey = struct { instance: u32, node: NodeId };
    pub const Shown = struct { instance: u32, node: NodeId };

    pub const Gap = struct { value: []const u8, node: NodeId, count: u32 = 0 };

    pub fn get(s: *const Styles, id: NodeId) ?*const Style {
        return s.of[id];
    }

    fn noteMotion(s: *Styles, arena: Allocator, rules: *const sheet.Rules) Allocator.Error!void {
        var it = rules.keyframes.keyIterator();
        while (it.next()) |k| try s.keyframes.put(arena, k.*, {});
        if (!s.may_move) for (rules.list.items) |r| for (r.decls) |d| {
            if (d.kind == .gap and std.mem.indexOf(u8, d.name, "transition") != null) s.may_move = true;
        };
    }

    pub fn hasFrames(s: *const Styles, name: []const u8) bool {
        return s.keyframes.contains(name);
    }
};

pub const limits = struct {
    /// Longest value after var() substitution, and the total for a page.
    pub const max_value = 64 * 1024;
    pub const max_substituted = 128 << 20;
    pub const max_var_depth = 32;
    /// Elements nested deeper than this are not styled or shown.
    pub const max_depth = 1024;
    /// Elements of pictures, each showing by a `use` counted, and how deep they may nest.
    pub const max_svg = 100_000;
    pub const max_svg_depth = 100;
    pub const max_uses = 5_000;
};

/// Finds fonts for the families, weights and styles a page asks for.
pub const Chooser = struct {
    ctx: *anyopaque,
    pick: *const fn (ctx: *anyopaque, families: []const []const u8, weight: u16, italic: bool) typefaces.FontId,
    units: *const fn (ctx: *anyopaque, font: typefaces.FontId) ?typefaces.Units,
};

fn bundledFace(s: *const Style) typefaces.FontId {
    return typefaces.fontId(typefaces.familyOf(s.families), s.weight >= 600, s.italic);
}

const ua_text = @embedFile("ua.css");

const Origin = enum(u8) { ua, author };

const Matched = struct {
    rule: *const sheet.Rule,
    origin: Origin,
    /// How the tree the rule is from lies to that of the element: 0 is its own, more is further
    /// out. Among normal declarations the outer tree wins, among important ones the inner.
    out: i16 = 0,

    fn before(_: void, a: Matched, b: Matched) bool {
        if (a.origin != b.origin) return @intFromEnum(a.origin) < @intFromEnum(b.origin);
        if (a.out != b.out) return a.out < b.out;
        if (a.rule.layer != b.rule.layer) return a.rule.layer < b.rule.layer;
        return tie(a, b);
    }

    /// The order among `!important` declarations: earlier layers win.
    fn beforeImportant(_: void, a: Matched, b: Matched) bool {
        if (a.origin != b.origin) return @intFromEnum(a.origin) > @intFromEnum(b.origin);
        if (a.out != b.out) return a.out > b.out;
        if (a.rule.layer != b.rule.layer) return a.rule.layer > b.rule.layer;
        return tie(a, b);
    }

    fn tie(a: Matched, b: Matched) bool {
        if (a.rule.selector.specificity != b.rule.selector.specificity) return a.rule.selector.specificity < b.rule.selector.specificity;
        return a.rule.order < b.rule.order;
    }
};

/// Rules filed under what their last compound requires, so an element is tested against few.
const Index = struct {
    by_id: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    by_class: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    by_tag: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    rest: std.ArrayList(u32) = .empty,
    /// Rules for the element whose shadow tree the sheets are in, for what is assigned to its
    /// slots, and for parts of the shadow trees of elements in it.
    host: std.ArrayList(u32) = .empty,
    slotted: std.ArrayList(u32) = .empty,
    /// The last by the first name they ask for.
    part: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    rules: []const sheet.Rule,

    fn build(a: Allocator, rules: []const sheet.Rule, quirks: bool) Allocator.Error!Index {
        var ix: Index = .{ .rules = rules };
        for (rules, 0..) |*r, i| {
            if (r.selector.across) |x| {
                try (if (x.kind == .part) (if (x.names.len == 0) continue else try slot(a, &ix.part, x.names[0])) else &ix.slotted).append(a, @intCast(i));
                continue;
            }
            const c = r.selector.compounds[r.selector.compounds.len - 1];
            if (r.selector.compounds.len == 1 and forHost(c.simples)) try ix.host.append(a, @intCast(i));
            var id: ?[]const u8 = null;
            var class: ?[]const u8 = null;
            var tag: ?[]const u8 = null;
            for (c.simples) |s| switch (s) {
                .id => |x| id = x,
                .class => |x| class = x,
                .tag => |x| tag = x.name,
                else => {},
            };
            // Quirks mode ignores case in ids and classes, which these maps do not.
            if (quirks) {
                id = null;
                class = null;
            }
            const list = if (id) |x|
                try slot(a, &ix.by_id, x)
            else if (class) |x|
                try slot(a, &ix.by_class, x)
            else if (tag) |x|
                try slot(a, &ix.by_tag, x)
            else
                &ix.rest;
            try list.append(a, @intCast(i));
        }
        return ix;
    }

    fn forHost(simples: []const selector.Simple) bool {
        for (simples) |s| switch (s) {
            .host, .host_context => return true,
            .is => |l| for (l) |c| if (c.compounds.len == 1 and forHost(c.compounds[0].simples)) return true,
            else => {},
        };
        return false;
    }

    fn slot(a: Allocator, m: *std.StringHashMapUnmanaged(std.ArrayList(u32)), key: []const u8) Allocator.Error!*std.ArrayList(u32) {
        const e = try m.getOrPut(a, key);
        if (!e.found_existing) e.value_ptr.* = .empty;
        return e.value_ptr;
    }
};

const ShareKey = struct { parent: *const Style, around: NodeId, rules: []const *const sheet.Rule };

const ShareContext = struct {
    pub fn hash(_: ShareContext, k: ShareKey) u64 {
        var h = std.hash.Wyhash.init(@intFromPtr(k.parent) ^ (@as(u64, k.around) << 32));
        h.update(std.mem.sliceAsBytes(k.rules));
        return h.final();
    }
    pub fn eql(_: ShareContext, a: ShareKey, b: ShareKey) bool {
        return a.parent == b.parent and a.around == b.around and std.mem.eql(*const sheet.Rule, a.rules, b.rules);
    }
};

const Engine = struct {
    arena: Allocator,
    gpa: Allocator,
    doc: *const Document,
    env: sheet.Env,
    ua: Index,
    author: Index,
    m: selector.Matcher,
    out: Styles,
    root: *const Style,
    shared: std.HashMapUnmanaged(ShareKey, *const Style, ShareContext, 80) = .empty,
    matched: [4]std.ArrayList(Matched) = @splat(.empty),
    chooser: ?Chooser,
    registered: *const std.StringHashMapUnmanaged(sheet.Rules.Registered),
    /// Custom properties set on the element itself.
    own: ?*const Vars = null,
    substituted: usize = 0,
    /// What the `use` elements being expanded show, outermost first.
    using: [32]NodeId = undefined,
    using_depth: usize = 0,
    /// The element being styled.
    node: NodeId = 0,
    /// The nearest container around it, and around each element styled so far.
    around: NodeId = dom.none,
    within: []NodeId,
    sizes: *const Sizes,
    has_queries: bool,
    /// The sheets of each shadow tree that has any, by its root.
    inner: std.AutoHashMapUnmanaged(NodeId, *const Index) = .empty,
    /// The top of the tree each node styled so far is in. Empty without shadow trees.
    tops: []NodeId = &.{},

    fn deinit(e: *Engine) void {
        for (&e.matched) |*l| l.deinit(e.gpa);
        e.shared.deinit(e.gpa);
    }

    /// The page's rules for an element, those of other trees included.
    fn collectAuthor(e: *Engine, id: NodeId) Allocator.Error!void {
        const d = e.doc;
        if (!e.out.flat.active) return e.collect(&e.author, .author, id);
        defer e.m.host = dom.none;
        const parent = d.get(id).parent;
        const top = if (parent == dom.none) dom.Document.root else if (d.get(parent).kind == .element) e.tops[parent] else parent;
        e.tops[id] = top;
        if (e.sheetsOf(top)) |ix| {
            e.m.host = d.hostOf(top);
            try e.collect(ix, .author, id);
        }
        const own = d.shadowOf(id);
        if (own != dom.none) if (e.inner.get(own)) |ix| {
            e.m.host = id;
            for (ix.host.items) |i| if (e.m.matches(&ix.rules[i].selector, id)) try e.took(&ix.rules[i], ix.rules[i].selector.pseudo, .author, std.math.minInt(i16));
        };
        var out: i16 = 0;
        // A slot stands for what it shows, and is not itself assigned.
        var at = if (d.isHtml(id, .slot) and d.hostOf(top) != dom.none) null else e.out.flat.slot_of.get(id);
        while (at) |s| : (at = e.out.flat.slot_of.get(s)) {
            out -|= 1;
            const ix = e.sheetsOf(e.tops[s]) orelse continue;
            e.m.host = d.hostOf(e.tops[s]);
            try e.reach(ix, ix.slotted.items, id, s, out);
        }
        try e.collectParts(id);
    }

    fn sheetsOf(e: *const Engine, top: NodeId) ?*const Index {
        return if (top == dom.Document.root) &e.author else e.inner.get(top);
    }

    fn reach(e: *Engine, ix: *const Index, list: []const u32, id: NodeId, via: NodeId, out: i16) Allocator.Error!void {
        for (list) |i| {
            const r = &ix.rules[i];
            if (e.m.reaches(&r.selector, id, via)) try e.took(r, r.selector.across.?.pseudo, .author, out);
        }
    }

    /// Rules for `::part()`, from the tree around the element's own and, where `exportparts`
    /// passes the names on, from those further out.
    fn collectParts(e: *Engine, id: NodeId) Allocator.Error!void {
        const d = e.doc;
        var buf: [16][]const u8 = undefined;
        var names = words(d.attr(id, "part") orelse return, &buf);
        var top = e.tops[id];
        var out: i16 = 0;
        // `:host::part()` is written in the tree of the part itself.
        const first = d.hostOf(top);
        if (first != dom.none) if (e.inner.get(top)) |ix| {
            e.m.host = first;
            try e.partsNamed(ix, names, id, first, 0);
        };
        while (names.len > 0) {
            const host = d.hostOf(top);
            if (host == dom.none) return;
            top = e.tops[host];
            out +|= 1;
            if (e.sheetsOf(top)) |ix| {
                e.m.host = d.hostOf(top);
                try e.partsNamed(ix, names, id, host, out);
            }
            var next: [16][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, d.attr(host, "exportparts") orelse return, ',');
            while (it.next()) |x| {
                const colon = std.mem.indexOfScalar(u8, x, ':') orelse x.len;
                const inner = std.mem.trim(u8, x[0..colon], " \t\n\x0c\r");
                const outer = if (colon == x.len) inner else std.mem.trim(u8, x[colon + 1 ..], " \t\n\x0c\r");
                for (names) |k| if (n < next.len and outer.len > 0 and std.mem.eql(u8, k, inner)) {
                    next[n] = outer;
                    n += 1;
                    break;
                };
            }
            @memcpy(buf[0..n], next[0..n]);
            names = buf[0..n];
        }
    }

    fn partsNamed(e: *Engine, ix: *const Index, names: []const []const u8, id: NodeId, via: NodeId, out: i16) Allocator.Error!void {
        for (names, 0..) |n, k| {
            if (hasAll(&.{n}, names[0..k])) continue;
            const list = ix.part.get(n) orelse continue;
            for (list.items) |i| {
                e.m.steps += 1;
                if (e.m.steps > e.m.max_steps) return;
                if (hasAll(ix.rules[i].selector.across.?.names, names)) try e.reach(ix, &.{i}, id, via, out);
            }
        }
    }

    fn hasAll(want: []const []const u8, names: []const []const u8) bool {
        for (want) |x| {
            for (names) |n| {
                if (std.mem.eql(u8, n, x)) break;
            } else return false;
        }
        return true;
    }

    fn words(s: []const u8, buf: *[16][]const u8) []const []const u8 {
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, s, " \t\n\x0c\r");
        while (it.next()) |x| if (n < buf.len) {
            buf[n] = x;
            n += 1;
        };
        return buf[0..n];
    }

    fn collect(e: *Engine, ix: *const Index, origin: Origin, id: NodeId) Allocator.Error!void {
        const info = &e.m.info.?[id];
        if (info.id.len > 0) if (ix.by_id.get(info.id)) |l| try e.test_(ix, l.items, origin, id);
        for (info.classes, 0..) |c, i| {
            // A class written twice must not be tested twice.
            const dup = for (info.classes[0..i]) |d| {
                if (std.mem.eql(u8, c, d)) break true;
            } else false;
            if (!dup) if (ix.by_class.get(c)) |l| try e.test_(ix, l.items, origin, id);
        }
        const n = e.doc.get(id);
        if (ix.by_tag.get(n.data)) |l| try e.test_(ix, l.items, origin, id);
        try e.test_(ix, ix.rest.items, origin, id);
    }

    fn test_(e: *Engine, ix: *const Index, list: []const u32, origin: Origin, id: NodeId) Allocator.Error!void {
        for (list) |i| {
            const r = &ix.rules[i];
            if (e.m.matches(&r.selector, id)) try e.took(r, r.selector.pseudo, origin, 0);
        }
    }

    fn took(e: *Engine, r: *const sheet.Rule, pseudo: selector.PseudoElement, origin: Origin, out: i16) Allocator.Error!void {
        const which: usize = switch (pseudo) {
            .none => 0,
            .before => 1,
            .after => 2,
            .marker => 3,
            else => return,
        };
        if (r.container) |q| {
            // Whether an element is its own `::before`'s container is known once it has a
            // style, so those rules wait.
            if (which == 0 and !e.answers(q, e.around)) return;
        }
        try e.matched[which].append(e.gpa, .{ .rule = r, .origin = origin, .out = out });
    }

    // ---- containers ------------------------------------------------------------------------------

    /// The nearest container around the children of `id`: itself or one further out.
    fn containerFrom(e: *const Engine, id: NodeId) NodeId {
        if (id == dom.none) return dom.none;
        if (e.out.of[id]) |s| if (s.container != .none or s.container_names.len > 0) return id;
        return e.within[id];
    }

    const Need = enum { width, both };

    fn nearest(e: *const Engine, need: Need) ?NodeId {
        var c = e.around;
        while (c != dom.none) : (c = e.within[c]) {
            const s = e.out.of[c] orelse continue;
            if (s.container == .both or (need == .width and s.container == .width)) return c;
        }
        return null;
    }

    /// Its content box as last laid out. The first time round the window's size stands in.
    fn sizeOf(e: *const Engine, c: NodeId) [2]f32 {
        return e.sizes.get(c) orelse .{ e.env.width, e.env.height };
    }

    /// Whether the containers from `around` outwards satisfy `query` and those it stands in.
    fn answers(e: *const Engine, query: *const sheet.Query, around: NodeId) bool {
        var q: ?*const sheet.Query = query;
        while (q) |x| : (q = x.outer) {
            var c = around;
            const found = while (c != dom.none) : (c = e.within[c]) {
                const s = e.out.of[c] orelse continue;
                if (x.toks.len > 0 and (s.container == .none or (x.tall and s.container != .both))) continue;
                if (x.name.len > 0) {
                    var it = std.mem.tokenizeAny(u8, s.container_names, " \t\n");
                    const named = while (it.next()) |n| {
                        if (std.mem.eql(u8, n, x.name)) break true;
                    } else false;
                    if (!named) continue;
                }
                break s;
            } else return false;
            var env = e.env;
            const size = e.sizeOf(c);
            env.width = size[0];
            env.height = size[1];
            env.em = found.font_size;
            if (!x.holds(env)) return false;
        }
        return true;
    }

    fn element(e: *Engine, id: NodeId, parent: *const Style) Allocator.Error!*const Style {
        for (&e.matched) |*l| l.clearRetainingCapacity();
        e.node = id;
        e.around = e.containerFrom(e.out.flat.parent(id));
        e.within[id] = e.around;
        try e.collect(&e.ua, .ua, id);
        try e.collectAuthor(id);
        const n = e.doc.get(id);

        var hints: std.ArrayList(Decl) = .empty;
        if (n.ns != .math and n.attrs.len > 0 or n.tag == .table or n.tag == .td or n.tag == .th) try addHints(e.arena, e.doc, id, &hints);
        const inline_decls: []const Decl = if (e.doc.attr(id, "style")) |s|
            try sheet.parseInline(e.arena, s, e.env, e.doc.quirks == .quirks)
        else
            &.{};
        if (inline_decls.len > 0 and !e.out.container_units) e.out.container_units = std.mem.indexOf(u8, e.doc.attr(id, "style").?, "cq") != null or std.mem.indexOf(u8, e.doc.attr(id, "style").?, "CQ") != null;

        const list = e.matched[0].items;
        std.mem.sort(Matched, list, {}, Matched.before);
        const can_share = hints.items.len == 0 and inline_decls.len == 0;
        var key: ShareKey = undefined;
        if (can_share) {
            const ptrs = try e.gpa.alloc(*const sheet.Rule, list.len);
            defer e.gpa.free(ptrs);
            for (list, ptrs) |x, *p| p.* = x.rule;
            key = .{ .parent = parent, .around = e.around, .rules = ptrs };
            if (e.shared.get(key)) |s| {
                try e.pseudos(id, s);
                return s;
            }
            key.rules = try e.arena.dupe(*const sheet.Rule, ptrs);
        }
        const s = try e.arena.create(Style);
        s.* = try e.compute(id, parent, list, hints.items, inline_decls);
        fixDisplay(s);
        if (can_share) try e.shared.put(e.gpa, key, s);
        try e.pseudos(id, s);
        return s;
    }

    /// Style everything inside a picture. Parts shown by `use` are styled again for each, as
    /// they inherit from it: an icon in a sprite takes the colour of the place it is used.
    fn svgTree(e: *Engine, top: NodeId, parent: *const Style, instance: u32, depth: usize) Allocator.Error!void {
        var c = e.doc.get(top).first;
        while (c != dom.none) : (c = e.doc.get(c).next) {
            const n = e.doc.get(c);
            if (n.kind == .element and n.ns == .svg) try e.svgNode(c, parent, instance, depth);
        }
    }

    fn svgNode(e: *Engine, node: NodeId, parent: *const Style, instance: u32, depth: usize) Allocator.Error!void {
        if (depth > limits.max_svg_depth or e.out.svg.count() >= limits.max_svg) return;
        const s = try e.element(node, parent);
        try e.out.svg.put(e.arena, .{ .instance = instance, .node = node }, s);
        // Things that only others refer to are there whatever their display.
        const referred = for ([_][]const u8{ "defs", "linearGradient", "radialGradient", "pattern", "clipPath", "mask", "marker" }) |n| {
            if (std.mem.eql(u8, n, e.doc.get(node).data)) break true;
        } else false;
        if (s.display == .none and !referred) return;
        if (!std.mem.eql(u8, e.doc.get(node).data, "use")) return e.svgTree(node, s, instance, depth + 1);
        if (e.out.uses.count() >= limits.max_uses or e.using_depth == e.using.len) return;
        const to = e.out.ids.get(localHref(e.doc, node) orelse return) orelse return;
        if (e.doc.get(to).ns != .svg) return;
        // Something that would show itself shows nothing.
        var up = node;
        while (up != dom.none) : (up = e.doc.get(up).parent) if (up == to) return;
        for (e.using[0..e.using_depth]) |u| if (u == to) return;
        const shown: Styles.Shown = .{ .instance = @intCast(e.out.uses.count() + 1), .node = to };
        try e.out.uses.put(e.arena, .{ .instance = instance, .node = node }, shown);
        e.using[e.using_depth] = to;
        e.using_depth += 1;
        defer e.using_depth -= 1;
        try e.svgNode(to, s, shown.instance, depth + 1);
    }

    fn pseudos(e: *Engine, id: NodeId, s: *const Style) Allocator.Error!void {
        // What an element generates lies in it, so it may be the container.
        const outside = e.around;
        if (s.container != .none or s.container_names.len > 0) {
            e.out.of[id] = s;
            e.around = id;
        }
        defer e.around = outside;
        if (e.has_queries) for (e.matched[1..]) |*l| {
            var n: usize = 0;
            for (l.items) |x| if (x.rule.container == null or e.answers(x.rule.container.?, e.around)) {
                l.items[n] = x;
                n += 1;
            };
            l.shrinkRetainingCapacity(n);
        };
        if (s.display == .list_item and e.matched[3].items.len > 0) {
            const list = e.matched[3].items;
            std.mem.sort(Matched, list, {}, Matched.before);
            const p = try e.arena.create(Style);
            p.* = try e.compute(id, s, list, &.{}, &.{});
            try e.out.marker.put(e.arena, id, p);
        }
        for ([_]usize{ 1, 2 }) |k| {
            const list = e.matched[k].items;
            if (list.len == 0) continue;
            std.mem.sort(Matched, list, {}, Matched.before);
            const p = try e.arena.create(Style);
            p.* = try e.compute(id, s, list, &.{}, &.{});
            if (p.content == null or p.display == .none) continue;
            if (p.float != .none or p.outOfFlow()) p.display = blockOf(p.display);
            try (if (k == 1) &e.out.before else &e.out.after).put(e.arena, id, p);
        }
    }

    fn fixDisplay(s: *Style) void {
        if (s.position == .absolute or s.position == .fixed) s.float = .none;
        if (s.float != .none or s.outOfFlow()) s.display = blockOf(s.display);
    }

    fn compute(e: *Engine, id: NodeId, parent: *const Style, list: []Matched, hints: []const Decl, inline_decls: []const Decl) Allocator.Error!Style {
        var s = parent.inherit();
        var important = false;
        var customs = false;
        for (list) |x| for (x.rule.decls) |d| {
            important = important or d.important;
            customs = customs or d.kind == .custom;
        };
        for (inline_decls) |d| {
            important = important or d.important;
            customs = customs or d.kind == .custom;
        }

        // The cascade, lowest first: browser, HTML attributes, page, style attribute; then the
        // important ones in their own order.
        var w: Winners = .{};
        if (customs) s.vars = try e.customProperties(parent.vars, list, inline_decls, important);
        e.own = if (customs) s.vars else null;
        var ua_done = false;
        for (list) |x| {
            if (x.origin == .author and !ua_done) {
                ua_done = true;
                for (hints) |*d| try e.offer(&w, d, s.vars);
            }
            if (x.out <= 0) for (x.rule.decls) |*d| if (!d.important) try e.offer(&w, d, s.vars);
        }
        if (!ua_done) for (hints) |*d| try e.offer(&w, d, s.vars);
        for (inline_decls) |*d| if (!d.important) try e.offer(&w, d, s.vars);
        for (list) |x| if (x.out > 0) for (x.rule.decls) |*d| if (!d.important) try e.offer(&w, d, s.vars);
        if (important) {
            const copy = try e.gpa.dupe(Matched, list);
            defer e.gpa.free(copy);
            std.mem.sort(Matched, copy, {}, Matched.beforeImportant);
            // The browser's own come last of all, those of inner trees after the style attribute.
            for (copy) |x| if (x.origin == .author and x.out >= 0) for (x.rule.decls) |*d| if (d.important) try e.offer(&w, d, s.vars);
            for (inline_decls) |*d| if (d.important) try e.offer(&w, d, s.vars);
            for (copy) |x| if (x.origin == .ua or x.out < 0) for (x.rule.decls) |*d| if (d.important) try e.offer(&w, d, s.vars);
        }

        s.animated = w.animated;
        if (w.moves.any()) {
            const x = try e.arena.create(Moves);
            x.* = w.moves;
            s.moves = x;
        }
        s.container = w.container;
        s.container_names = w.container_names;
        var ctx: values.LengthContext = .{ .em = parent.font_size, .rem = e.root.font_size, .vw = e.env.width, .vh = e.env.height };
        if (e.nearest(.width)) |c| ctx.cqw = e.sizeOf(c)[0];
        if (e.nearest(.both)) |c| ctx.cqh = e.sizeOf(c)[1];
        if (id == rootElement(e.doc)) ctx.rem = Style.initial.font_size;
        if (w.of[@intFromEnum(Prop.font_size)] == null) {
            // Every browser's default for `font-family: monospace` alone is 13 px beside 16.
            const mono = if (w.of[@intFromEnum(Prop.font_family)]) |v| (if (v.* == .families) justMonospace(v.families) else false) else justMonospace(parent.families);
            const was = justMonospace(parent.families);
            if (mono and !was) s.font_size *= 13.0 / 16.0;
            if (was and !mono) s.font_size *= 16.0 / 13.0;
        }
        // The font first: other values are measured in it.
        for ([_]Prop{ .font_family, .font_weight, .font_style }) |p| if (w.of[@intFromEnum(p)]) |v| apply(&s, parent, p, v, ctx);
        s.face = if (e.chooser) |c| c.pick(c.ctx, s.families, s.weight, s.italic) else bundledFace(&s);
        const own = if (e.chooser) |c| c.units(c.ctx, s.face) else null;
        const fam = own orelse typefaces.unitsOf(typefaces.familyOf(s.families));
        ctx.zero = fam.zero;
        ctx.x_height = fam.x;
        for (std.enums.values(Prop)) |p| {
            const v = w.of[@intFromEnum(p)] orelse {
                if (p == .color or p == .font_size) after(&ctx, p, &s);
                continue;
            };
            apply(&s, parent, p, v, ctx);
            if (v.* == .shadows) {
                const out = try e.shadowsOf(v.shadows, ctx);
                if (p == .box_shadow) s.shadows = out else s.text_shadows = out;
            }
            after(&ctx, p, &s);
        }
        try e.layers(&w, &s, parent, ctx);
        try e.transforms(&w, &s, parent);
        try e.inks(&w, &s, parent, ctx);
        // Decorations reach through inline descendants but not into boxes of their own.
        const lines = if (w.of[@intFromEnum(Prop.text_decoration_line)]) |v| (if (v.* == .decoration) v.decoration else 0) else 0;
        const cut = s.display == .inline_block or s.display == .inline_table or s.display == .inline_flex or s.display == .inline_grid or s.float != .none or s.outOfFlow();
        s.decoration = lines | (if (cut) 0 else parent.decoration);
        if (lines != 0 and w.of[@intFromEnum(Prop.text_decoration_color)] == null) s.decoration_color = s.color;
        if (lines != 0 and s.decoration_color == null) s.decoration_color = s.color;
        if (lines != 0) {
            // The rest belongs to whoever draws the line.
            const get = struct {
                fn f(v: *const Winners, p: Prop) ?*const props.Value {
                    return v.of[@intFromEnum(p)];
                }
            }.f;
            s.decoration_style = if (get(&w, .text_decoration_style)) |v| kwOf(v, .solid) else .solid;
            s.decoration_thick = if (get(&w, .text_decoration_thickness)) |v| (if (v.* == .kw or v.* == .global) null else pxOf(v, ctx, s.font_size)) else null;
        }
        return s;
    }

    fn shadowsOf(e: *Engine, from: []const props.Shadow, ctx: values.LengthContext) Allocator.Error![]const Shadow {
        const out = try e.arena.alloc(Shadow, from.len);
        for (from, out) |x, *o| o.* = .{
            .x = values.dimToPx(x.x, ctx),
            .y = values.dimToPx(x.y, ctx),
            .blur = values.dimToPx(x.blur, ctx),
            .spread = values.dimToPx(x.spread, ctx),
            .inset = x.inset,
            .color = switch (x.color) {
                .rgba => |c| c,
                .current => null,
            },
        };
        return out;
    }

    /// Put the separate background and mask properties together, layer by layer.
    fn layers(e: *Engine, w: *const Winners, s: *Style, parent: *const Style, ctx: values.LengthContext) Allocator.Error!void {
        const of = struct {
            fn f(v: *const Winners, p: Prop) ?*const props.Value {
                return v.of[@intFromEnum(p)];
            }
        }.f;
        const groups = [2][8]?Prop{
            .{ .background_image, .background_repeat, .background_size, .background_position_x, .background_position_y, .background_clip, .background_origin, null },
            .{ .mask_image, .mask_repeat, .mask_size, .mask_position_x, .mask_position_y, .mask_clip, .mask_origin, .mask_composite },
        };
        for (groups, 0..) |g, k| {
            if (of(w, g[5].?)) |v| if (k == 0) {
                // A colour is painted in the bottom layer's box.
                const last = if (v.* == .list) v.list[v.list.len - 1] else v.*;
                s.background_clip = if (last == .kw) last.kw else .border_box;
            };
            const images = of(w, g[0].?) orelse continue;
            const to = if (k == 0) &s.background_layers else &s.masks;
            if (images.* == .global) {
                if (images.global == .inherit) to.* = if (k == 0) parent.background_layers else parent.masks;
                continue;
            }
            const n = if (images.* == .list) images.list.len else 1;
            const out = try e.arena.alloc(Layer, n);
            var drawn: usize = 0;
            for (0..n) |i| {
                const img = layerAt(images, i);
                if (img != .image or img.image == .none) continue;
                var l: Layer = .{ .image = img.image, .origin = if (k == 0) .padding_box else .border_box };
                if (of(w, g[1].?)) |v| l.repeat = kwOf(&layerAt(v, i), .repeat);
                if (of(w, g[2].?)) |v| switch (layerAt(v, i)) {
                    .kw => |x| l.fit = x,
                    .place => |x| l.size = x,
                    else => {},
                };
                if (of(w, g[3].?)) |v| l.pos[0] = lengthOf(&layerAt(v, i), ctx) orelse .zero;
                if (of(w, g[4].?)) |v| l.pos[1] = lengthOf(&layerAt(v, i), ctx) orelse .zero;
                if (of(w, g[5].?)) |v| l.clip = kwOf(&layerAt(v, i), .border_box);
                if (of(w, g[6].?)) |v| l.origin = kwOf(&layerAt(v, i), l.origin);
                if (g[7]) |p| if (of(w, p)) |v| {
                    l.composite = switch (kwOf(&layerAt(v, i), .add)) {
                        .source_in => .intersect,
                        .xor => .exclude,
                        .source_over => .add,
                        else => |x| x,
                    };
                };
                out[drawn] = l;
                drawn += 1;
            }
            to.* = out[0..drawn];
        }
    }

    /// Lists shorter than the pictures start again from their first entry.
    fn layerAt(v: *const props.Value, i: usize) props.Value {
        return if (v.* == .list) v.list[i % v.list.len] else v.*;
    }

    fn inks(e: *Engine, w: *const Winners, s: *Style, parent: *const Style, ctx: values.LengthContext) Allocator.Error!void {
        const first = @intFromEnum(Prop.fill);
        const last = @intFromEnum(Prop.vector_effect);
        const any = for (w.of[first .. last + 1]) |v| {
            if (v != null) break true;
        } else false;
        if (!any and parent.ink.isDefaultHere()) return;
        const o = try e.arena.create(Ink);
        o.* = parent.ink.*;
        inline for (.{ "baseline", "fixed_width", "stop_color", "stop_opacity" }) |n| @field(o, n) = @field(Ink.initial, n);
        s.ink = o;
        for (first..last + 1) |i| {
            const v = w.of[i] orelse continue;
            const p: Prop = @enumFromInt(i);
            if (v.* == .global) {
                const from = if (v.global == .initial or v.global == .unset and !inkInherits(p)) &Ink.initial else parent.ink;
                switch (p) {
                    .fill => o.fill = from.fill,
                    .stroke => o.stroke = from.stroke,
                    .stroke_width => o.width = from.width,
                    .stroke_dasharray => o.dash = from.dash,
                    .fill_opacity => o.fill_opacity = from.fill_opacity,
                    .stroke_opacity => o.stroke_opacity = from.stroke_opacity,
                    .stop_color => o.stop_color = from.stop_color,
                    else => {},
                }
                continue;
            }
            const n: f32 = if (v.* == .num) v.num else 1;
            switch (p) {
                .fill => o.fill = try e.inkPaint(v),
                .stroke => o.stroke = try e.inkPaint(v),
                .stroke_width => o.width = lengthOf(v, ctx) orelse .zero,
                .marker_start, .marker_mid, .marker_end => o.markers[i - @intFromEnum(Prop.marker_start)] = if (v.* == .paint and v.paint == .server) v.paint.server.id else null,
                .paint_order => o.stroke_first = n == 1,
                .stroke_dashoffset => o.dash_offset = lengthOf(v, ctx) orelse .zero,
                .stroke_linecap => o.cap = switch (kwOf(v, .butt)) {
                    .round => .round,
                    .square => .square,
                    else => .butt,
                },
                .stroke_linejoin => o.join = switch (kwOf(v, .miter)) {
                    .round => .round,
                    .bevel => .bevel,
                    else => .miter,
                },
                .stroke_miterlimit => o.miter_limit = n,
                .stroke_dasharray => if (v.* == .dims) {
                    const d = try e.arena.alloc(Length, v.dims.len);
                    for (d, v.dims) |*x, y| x.* = values.dimToLength(y, ctx);
                    o.dash = d;
                },
                .fill_rule => o.fill_rule = if (kwOf(v, .nonzero) == .evenodd) .even_odd else .non_zero,
                .clip_rule => o.clip_rule = if (kwOf(v, .nonzero) == .evenodd) .even_odd else .non_zero,
                .fill_opacity => o.fill_opacity = std.math.clamp(n, 0, 1),
                .stroke_opacity => o.stroke_opacity = std.math.clamp(n, 0, 1),
                .stop_color => o.stop_color = colorOf(v),
                .stop_opacity => o.stop_opacity = std.math.clamp(n, 0, 1),
                .text_anchor => o.anchor = kwOf(v, .start),
                .dominant_baseline => o.baseline = kwOf(v, .auto),
                .vector_effect => o.fixed_width = kwOf(v, .none) == .non_scaling_stroke,
                else => {},
            }
        }
    }

    fn inkInherits(p: Prop) bool {
        return switch (p) {
            .stop_color, .stop_opacity, .dominant_baseline, .vector_effect => false,
            else => true,
        };
    }

    fn inkPaint(e: *Engine, v: *const props.Value) Allocator.Error!Ink.Paint {
        if (v.* != .paint) return .none;
        return e.inkOf(v.paint);
    }

    fn inkOf(e: *Engine, p: props.Paint) Allocator.Error!Ink.Paint {
        switch (p) {
            .none => return .none,
            .context_fill => return .context_fill,
            .context_stroke => return .context_stroke,
            .color => |c| return .{ .color = switch (c) {
                .rgba => |x| x,
                .current => null,
            } },
            .server => |x| {
                const other = try e.arena.create(Ink.Paint);
                other.* = if (x.fallback.* == .server) .none else try e.inkOf(x.fallback.*);
                return .{ .server = .{ .id = x.id, .fallback = other } };
            },
        }
    }

    /// `translate`, `rotate`, `scale` and `transform` apply in that order.
    fn transforms(e: *Engine, w: *const Winners, s: *Style, parent: *const Style) Allocator.Error!void {
        const at = w.of[@intFromEnum(Prop.transform_origin)];
        if (at) |v| if (v.* == .place) {
            s.origin = v.place;
        };
        var ops: std.ArrayList(effects.Op) = .empty;
        var only_moves = true;
        for ([_]Prop{ .translate, .rotate, .scale, .transform }) |p| {
            const v = w.of[@intFromEnum(p)] orelse continue;
            if (v.* == .global and v.global == .inherit) {
                s.move = parent.move;
                s.transform = parent.transform;
                return;
            }
            if (v.* != .ops) continue;
            for (v.ops) |op| {
                switch (op) {
                    .move => |m| if (m[0].px == 0 and m[0].pct == 0 and m[1].px == 0 and m[1].pct == 0) continue,
                    .matrix => |m| {
                        if (std.meta.eql(m, effects.identity)) continue;
                        only_moves = false;
                    },
                }
                try ops.append(e.arena, op);
            }
        }
        if (ops.items.len == 0) return;
        if (only_moves and ops.items.len == 1) {
            s.move = ops.items[0].move;
            return;
        }
        const t = try e.arena.create(Transform);
        t.* = .{ .ops = ops.items, .origin = s.origin orelse .{ .{ .pct = 0.5 }, .{ .pct = 0.5 } } };
        s.transform = t;
    }

    /// Later properties measure in this element's own font size and line height.
    fn after(ctx: *values.LengthContext, p: Prop, s: *const Style) void {
        if (p == .font_size) ctx.em = s.font_size;
        if (p == .line_height) ctx.line_height = switch (s.line_height) {
            .normal => s.font_size * 1.2,
            .factor => |f| s.font_size * f,
            .px => |v| v,
        };
    }

    const Winners = struct {
        of: [std.enums.values(Prop).len]?*const props.Value = @splat(null),
        animated: bool = false,
        moves: Moves = .{},
        container: Container = .none,
        container_names: []const u8 = "",
    };

    const unset: props.Value = .{ .global = .unset };

    fn offer(e: *Engine, w: *Winners, d: *const Decl, vars: ?*const Vars) Allocator.Error!void {
        switch (d.kind) {
            .custom => {},
            .gap => {
                try e.gap(d);
                unsure(w, d);
            },
            .value => w.of[@intFromEnum(d.prop)] = &d.value,
            .unresolved => {
                var out: std.ArrayList(Decl) = .empty;
                const ok = blk: {
                    const text = try e.substitute(d.raw, vars, null, 0) orelse break :blk false;
                    const toks = try tk.tokenize(e.arena, text);
                    // Every part turned out empty: the property is unset, and nothing is lost.
                    const empty = for (toks) |t| {
                        if (t.kind != .whitespace) break false;
                    } else true;
                    if (empty) return e.unsetAll(w, d, &out);
                    break :blk try props.parse(.{ .arena = e.arena, .dark = e.env.dark, .lengths = .{ .rem = e.root.font_size, .vw = e.env.width, .vh = e.env.height } }, d.name, toks, d.important, &out);
                };
                if (ok) {
                    for (out.items) |*x| w.of[@intFromEnum(x.prop)] = &x.value;
                    return;
                }
                try e.gap(d);
                // Invalid once substituted: the property is unset, not left to a weaker rule.
                try e.unsetAll(w, d, &out);
            },
        }
    }

    fn unsetAll(e: *Engine, w: *Winners, d: *const Decl, out: *std.ArrayList(Decl)) Allocator.Error!void {
        const word = try tk.tokenize(e.arena, "unset");
        if (try props.parse(.{ .arena = e.arena }, d.name, word, d.important, out)) {
            for (out.items) |x| w.of[@intFromEnum(x.prop)] = &unset;
        }
    }

    fn unsure(w: *Winners, d: *const Decl) void {
        const raw = std.mem.trim(u8, d.raw, " \t\n");
        w.moves.set(d.name, raw);
        if (std.mem.eql(u8, d.name, "animation") or std.mem.eql(u8, d.name, "animation-name")) {
            w.animated = !std.ascii.eqlIgnoreCase(raw, "none");
        } else if (std.mem.eql(u8, d.name, "container-type")) {
            w.container = Container.of(raw);
        } else if (std.mem.eql(u8, d.name, "container-name")) {
            w.container_names = if (std.ascii.eqlIgnoreCase(raw, "none")) "" else raw;
        } else if (std.mem.eql(u8, d.name, "container")) {
            const slash = std.mem.indexOfScalar(u8, raw, '/');
            const names = std.mem.trim(u8, raw[0 .. slash orelse raw.len], " \t\n");
            w.container_names = if (std.ascii.eqlIgnoreCase(names, "none")) "" else names;
            w.container = if (slash) |i| Container.of(raw[i + 1 ..]) else .none;
        }
    }

    fn gap(e: *Engine, d: *const Decl) Allocator.Error!void {
        const g = try e.out.gaps.getOrPut(e.arena, d.name);
        if (!g.found_existing) g.value_ptr.* = .{ .value = d.raw, .node = e.node };
        g.value_ptr.count += 1;
    }

    // ---- custom properties --------------------------------------------------------------------

    const Pending = struct {
        raw: std.StringHashMapUnmanaged([]const u8) = .empty,
        vars: *Vars,
    };

    fn customProperties(e: *Engine, parent: ?*const Vars, list: []const Matched, inline_decls: []const Decl, important: bool) Allocator.Error!*const Vars {
        const v = try e.arena.create(Vars);
        v.* = .{ .parent = parent };
        var p: Pending = .{ .vars = v };
        for (list) |x| for (x.rule.decls) |d| if (d.kind == .custom and !d.important) try p.raw.put(e.arena, d.name, d.raw);
        for (inline_decls) |d| if (d.kind == .custom and !d.important) try p.raw.put(e.arena, d.name, d.raw);
        if (important) {
            for (list) |x| for (x.rule.decls) |d| if (d.kind == .custom and d.important) try p.raw.put(e.arena, d.name, d.raw);
            for (inline_decls) |d| if (d.kind == .custom and d.important) try p.raw.put(e.arena, d.name, d.raw);
        }
        var it = p.raw.iterator();
        while (it.next()) |kv| _ = try e.resolveVar(kv.key_ptr.*, &p, 0);
        return v;
    }

    /// What a custom property is on an element that does not set it.
    fn inherited(e: *const Engine, parent: ?*const Vars, name: []const u8) ?[]const u8 {
        const x = e.registered.get(name) orelse return Vars.get(parent, name);
        return if (x.inherits) Vars.get(parent, name) orelse x.initial else x.initial;
    }

    /// The value of a custom property on the element being styled.
    fn lookup(e: *const Engine, vars: ?*const Vars, name: []const u8) ?[]const u8 {
        if (e.own) |o| if (o.map.get(name)) |v| return v orelse if (e.registered.get(name)) |x| x.initial else null;
        return e.inherited(vars, name);
    }

    fn resolveVar(e: *Engine, name: []const u8, p: *Pending, depth: usize) Allocator.Error!?[]const u8 {
        if (p.vars.map.get(name)) |done| return done;
        const raw = p.raw.get(name) orelse return e.inherited(p.vars.parent, name);
        // Marked before it is resolved, so a cycle finds it invalid.
        try p.vars.map.put(e.arena, name, null);
        const global = std.mem.trim(u8, raw, " \t\n");
        const text: ?[]const u8 = if (std.ascii.eqlIgnoreCase(global, "initial"))
            (if (e.registered.get(name)) |x| x.initial else null)
        else if (std.ascii.eqlIgnoreCase(global, "inherit"))
            Vars.get(p.vars.parent, name)
        else if (std.ascii.eqlIgnoreCase(global, "unset"))
            e.inherited(p.vars.parent, name)
        else
            try e.substitute(raw, null, p, depth + 1);
        try p.vars.map.put(e.arena, name, text);
        return text;
    }

    /// Replace every var() and env() in `raw`. Null when one has no value and no fallback, or
    /// the result grows too long.
    fn substitute(e: *Engine, raw: []const u8, vars: ?*const Vars, pending: ?*Pending, depth: usize) Allocator.Error!?[]const u8 {
        if (std.ascii.findIgnoreCase(raw, "var(") == null and std.ascii.findIgnoreCase(raw, "env(") == null) return raw;
        if (depth > limits.max_var_depth) return null;
        const toks = try tk.tokenize(e.arena, raw);
        var out: std.ArrayList(u8) = .empty;
        var r: values.Reader = .{ .toks = toks };
        while (r.i < toks.len) {
            const t = toks[r.i];
            r.i += 1;
            const is_var = t.kind == .function and std.ascii.eqlIgnoreCase(t.text, "var");
            const is_env = t.kind == .function and std.ascii.eqlIgnoreCase(t.text, "env");
            if (!is_var and !is_env) {
                try out.appendSlice(e.arena, raw[t.start..t.end]);
            } else {
                var in: values.Reader = .{ .toks = r.args() };
                const n = in.next() orelse return null;
                if (n.kind != .ident) return null;
                const has_fallback = in.eat(.comma);
                var v: ?[]const u8 = null;
                if (is_var) v = if (pending) |p| try e.resolveVar(n.text, p, depth) else e.lookup(vars, n.text);
                if (v == null and has_fallback) {
                    const rest = in.toks[in.i..];
                    const text = if (rest.len > 0) raw[rest[0].start..rest[rest.len - 1].end] else "";
                    v = try e.substitute(text, vars, pending, depth + 1);
                }
                if (v == null and is_env) v = "0px";
                // A space on each side keeps the pieces separate tokens.
                try out.append(e.arena, ' ');
                try out.appendSlice(e.arena, v orelse return null);
                try out.append(e.arena, ' ');
            }
            if (out.items.len > limits.max_value) return null;
        }
        e.substituted += out.items.len;
        return if (e.substituted > limits.max_substituted) null else out.items;
    }
};

/// The `#name` an element's `href` gives, in either spelling.
pub fn localHref(doc: *const Document, node: NodeId) ?[]const u8 {
    for (doc.get(node).attrs) |a| {
        if (a.ns != .none and a.ns != .xlink) continue;
        if (!std.mem.eql(u8, a.name, "href") and !std.mem.eql(u8, a.name, "xlink:href")) continue;
        const v = std.mem.trim(u8, a.value, " \t\n");
        return if (v.len > 1 and v[0] == '#') v[1..] else null;
    }
    return null;
}

fn justMonospace(f: []const []const u8) bool {
    return f.len == 1 and std.mem.eql(u8, f[0], "monospace");
}

fn blockOf(d: Kw) Kw {
    return switch (d) {
        .@"inline", .inline_block, .table_row, .table_row_group, .table_header_group, .table_footer_group, .table_cell, .table_caption, .table_column, .table_column_group => .block,
        .inline_table => .table,
        .inline_flex => .flex,
        .inline_grid => .grid,
        else => d,
    };
}

pub fn blockified(d: Kw) Kw {
    return blockOf(d);
}

fn rootElement(doc: *const Document) NodeId {
    var c = doc.get(Document.root).first;
    while (c != dom.none) : (c = doc.get(c).next) if (doc.get(c).kind == .element) return c;
    return dom.none;
}

/// The sheets of a shadow tree. Trees with the same sheets share their rules.
pub const Scope = struct { root: NodeId, rules: *const sheet.Rules };

fn indexOf(arena: Allocator, rules: *const sheet.Rules, quirks: bool) Allocator.Error!Index {
    const own = try arena.dupe(sheet.Rule, rules.list.items);
    const ranks = try rules.layerRanks(arena);
    for (own) |*x| if (x.layer != sheet.unlayered) {
        x.layer = ranks[x.layer];
    };
    return Index.build(arena, own, quirks);
}

/// Compute the style of every element. `rules` are the page's own, `scopes` those of its shadow
/// trees; `ua_dark` gives the browser's default colours their dark values.
pub fn compute(arena: Allocator, gpa: Allocator, doc: *const Document, rules: *const sheet.Rules, scopes: []const Scope, ua_dark: bool, chooser: ?Chooser, sizes: *const Sizes) Allocator.Error!Styles {
    var env = rules.env;
    env.dark = ua_dark;
    var ua = sheet.Rules.init(arena, gpa, env);
    defer ua.list.deinit(gpa);
    try ua.add(ua_text, sheet.unlayered, false);
    const ua_rules = try arena.dupe(sheet.Rule, ua.list.items);
    const of = try arena.alloc(?*const Style, doc.nodes.items.len);
    @memset(of, null);
    const within = try arena.alloc(NodeId, doc.nodes.items.len);
    @memset(within, dom.none);
    const quirks = doc.quirks == .quirks;
    var e: Engine = .{
        .arena = arena,
        .gpa = gpa,
        .doc = doc,
        .env = rules.env,
        .ua = try Index.build(arena, ua_rules, false),
        .author = try indexOf(arena, rules, quirks),
        .m = try selector.Matcher.init(arena, doc),
        .registered = &rules.registered,
        .chooser = chooser,
        .sizes = sizes,
        .within = within,
        .has_queries = rules.uses_container,
        .out = .{ .of = of, .flat = try Flat.build(arena, doc) },
        .root = &Style.initial,
    };
    defer e.deinit();
    if (e.out.flat.active) {
        e.tops = try arena.alloc(NodeId, doc.nodes.items.len);
        @memset(e.tops, Document.root);
        var made: std.AutoHashMapUnmanaged(*const sheet.Rules, *const Index) = .empty;
        for (scopes) |s| {
            const g = try made.getOrPut(arena, s.rules);
            if (!g.found_existing) {
                const ix = try arena.create(Index);
                ix.* = try indexOf(arena, s.rules, quirks);
                g.value_ptr.* = ix;
            }
            try e.inner.put(arena, s.root, g.value_ptr.*);
            e.has_queries = e.has_queries or s.rules.uses_container;
        }
    }
    const flat = &e.out.flat;
    e.m.flat = flat;
    try e.out.noteMotion(arena, rules);
    if (flat.active) for (scopes) |s| try e.out.noteMotion(arena, s.rules);

    const root = rootElement(doc);
    if (root == dom.none) return e.out;
    var id = root;
    var depth: usize = 0;
    while (id != dom.none) {
        const n = doc.get(id);
        var descend = false;
        if (n.kind == .element) {
            const parent: *const Style = if (id == root) &Style.initial else e.out.of[flat.parent(id)].?;
            const s = try e.element(id, parent);
            e.out.of[id] = s;
            if (id == root) e.root = s;
            // Nothing inside a hidden element is shown, so nothing inside it needs a style.
            descend = s.display != .none and depth < limits.max_depth;
            if (n.ns == .svg and descend) {
                if (e.out.ids.count() == 0) for (doc.nodes.items, 0..) |*x, i| if (x.kind == .element) {
                    const name = doc.attr(@intCast(i), "id") orelse continue;
                    const g = try e.out.ids.getOrPut(arena, name);
                    if (!g.found_existing) g.value_ptr.* = @intCast(i);
                };
                try e.svgTree(id, s, 0, 0);
                descend = false;
            }
        }
        if (descend and flat.first(id) != dom.none) {
            id = flat.first(id);
            depth += 1;
            continue;
        }
        while (id != root and flat.next(id) == dom.none) {
            id = flat.parent(id);
            depth -= 1;
        }
        id = if (id == root) dom.none else flat.next(id);
    }
    e.out.steps = e.m.steps;
    return e.out;
}

// ---- applying values --------------------------------------------------------------------------------

fn lengthOf(v: *const props.Value, ctx: values.LengthContext) ?Length {
    return switch (v.*) {
        .dim => |d| values.dimToLength(d, ctx),
        .expr => |x| values.evalLength(x, ctx),
        .kw => |k| switch (k) {
            .auto => Length.auto,
            .none => Length.none,
            .min_content => .{ .kind = .min_content },
            .max_content => .{ .kind = .max_content },
            .fit_content => .{ .kind = .fit_content },
            .normal => Length.zero,
            else => null,
        },
        else => null,
    };
}

fn pxOf(v: *const props.Value, ctx: values.LengthContext, base: f32) f32 {
    const l = lengthOf(v, ctx) orelse return 0;
    return l.resolve(base);
}

fn colorOf(v: *const props.Value) ?Color {
    return switch (v.*) {
        .color => |c| switch (c) {
            .rgba => |x| x,
            .current => null,
        },
        else => null,
    };
}

fn borderWidth(v: *const props.Value, ctx: values.LengthContext) f32 {
    return switch (v.*) {
        .kw => |k| switch (k) {
            .thin => 1,
            .thick => 5,
            else => 3,
        },
        else => @max(0, pxOf(v, ctx, 0)),
    };
}

fn fontSize(v: *const props.Value, parent: f32, ctx: values.LengthContext) f32 {
    const px = switch (v.*) {
        .kw => |k| switch (k) {
            .xx_small => 9,
            .x_small => 10,
            .small => 13,
            .large => 18,
            .x_large => 24,
            .xx_large => 32,
            .xxx_large => 48,
            .smaller => parent / 1.2,
            .larger => parent * 1.2,
            else => @as(f32, 16),
        },
        else => pxOf(v, ctx, parent),
    };
    return std.math.clamp(px, 0, 2000);
}

fn weightOf(v: *const props.Value, parent: u16) u16 {
    return switch (v.*) {
        .num => |n| @intFromFloat(std.math.clamp(n, 1, 1000)),
        .kw => |k| switch (k) {
            .bold => 700,
            .bolder => if (parent < 350) 400 else if (parent < 550) 700 else 900,
            .lighter => if (parent < 550) 100 else if (parent < 750) 400 else 700,
            else => 400,
        },
        else => 400,
    };
}

fn intOf(v: *const props.Value) i32 {
    return switch (v.*) {
        .num => |n| @intFromFloat(std.math.clamp(n, -1e9, 1e9)),
        else => 0,
    };
}

fn kwOf(v: *const props.Value, otherwise: Kw) Kw {
    return if (v.* == .kw) v.kw else otherwise;
}

/// The `Style` fields a property sets, which `inherit` and `initial` copy.
fn copyFrom(s: *Style, from: *const Style, p: Prop) void {
    switch (p) {
        .font_size => s.font_size = from.font_size,
        .color => s.color = from.color,
        .line_height => s.line_height = from.line_height,
        .display => s.display = from.display,
        .position => s.position = from.position,
        .float => s.float = from.float,
        .clear => s.clear = from.clear,
        .box_sizing => s.border_box = from.border_box,
        .visibility => s.visibility = from.visibility,
        .pointer_events => s.pointer_events = from.pointer_events,
        .opacity => s.opacity = from.opacity,
        .overflow_x => s.overflow_x = from.overflow_x,
        .overflow_y => s.overflow_y = from.overflow_y,
        .z_index => s.z_index = from.z_index,
        .clip_hidden => s.clip_hidden = from.clip_hidden,
        .width => s.width = from.width,
        .height => s.height = from.height,
        .min_width => s.min_width = from.min_width,
        .min_height => s.min_height = from.min_height,
        .max_width => s.max_width = from.max_width,
        .max_height => s.max_height = from.max_height,
        .aspect_ratio => s.aspect_ratio = from.aspect_ratio,
        .margin_top, .margin_right, .margin_bottom, .margin_left => s.margin[side(p, .margin_top)] = from.margin[side(p, .margin_top)],
        .padding_top, .padding_right, .padding_bottom, .padding_left => s.padding[side(p, .padding_top)] = from.padding[side(p, .padding_top)],
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => s.border[side(p, .border_top_width)].width = from.border[side(p, .border_top_width)].width,
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => s.border[side(p, .border_top_style)].style = from.border[side(p, .border_top_style)].style,
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => s.border[side(p, .border_top_color)].color = from.border[side(p, .border_top_color)].color,
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => s.radius[side(p, .border_top_left_radius)] = from.radius[side(p, .border_top_left_radius)],
        .top, .right, .bottom, .left => s.inset[side(p, .top)] = from.inset[side(p, .top)],
        .background_color => s.background_color = from.background_color,
        // Read together by `Engine.layers` and `Engine.transforms`.
        .background_image, .background_repeat, .background_size, .background_position_x, .background_position_y, .background_clip, .background_origin => {},
        .mask_image, .mask_repeat, .mask_size, .mask_position_x, .mask_position_y, .mask_clip, .mask_origin, .mask_composite => {},
        .translate, .rotate, .scale, .transform, .transform_origin => {},
        .fill, .stroke, .stroke_width, .stroke_linecap, .stroke_linejoin, .stroke_miterlimit, .stroke_dasharray, .stroke_dashoffset => {},
        .fill_rule, .clip_rule, .fill_opacity, .stroke_opacity, .stop_color, .stop_opacity, .text_anchor, .dominant_baseline, .vector_effect => {},
        .marker_start, .marker_mid, .marker_end, .paint_order => {},
        .font_family => s.families = from.families,
        .font_weight => s.weight = from.weight,
        .font_style => s.italic = from.italic,
        .font_variant => s.small_caps = from.small_caps,
        .text_align => s.text_align = from.text_align,
        .text_decoration_line => {},
        .text_decoration_color => s.decoration_color = null,
        .text_decoration_style, .text_decoration_thickness => {},
        .text_underline_offset => s.underline_offset = from.underline_offset,
        .text_transform => s.text_transform = from.text_transform,
        .text_indent => s.text_indent = from.text_indent,
        .letter_spacing => s.letter_spacing = from.letter_spacing,
        .word_spacing => s.word_spacing = from.word_spacing,
        .white_space => s.white_space = from.white_space,
        .overflow_wrap => s.break_words = from.break_words,
        .word_break => s.break_all = from.break_all,
        .vertical_align => {
            s.vertical_align = from.vertical_align;
            s.vertical_shift = from.vertical_shift;
        },
        .list_style_type => {
            s.list_type = from.list_type;
            s.list_string = from.list_string;
        },
        .list_style_position => s.list_inside = from.list_inside,
        .list_style_image => {},
        .content => s.content = from.content,
        .counter_reset => s.counter_reset = from.counter_reset,
        .counter_increment => s.counter_increment = from.counter_increment,
        .quotes => s.quotes = from.quotes,
        .table_layout => s.table_fixed = from.table_fixed,
        .border_collapse => s.collapse = from.collapse,
        .border_spacing_x => s.spacing_x = from.spacing_x,
        .border_spacing_y => s.spacing_y = from.spacing_y,
        .caption_side => s.caption_bottom = from.caption_bottom,
        .flex_direction => s.flex_direction = from.flex_direction,
        .flex_wrap => s.flex_wrap = from.flex_wrap,
        .flex_grow => s.flex_grow = from.flex_grow,
        .flex_shrink => s.flex_shrink = from.flex_shrink,
        .flex_basis => s.flex_basis = from.flex_basis,
        .justify_content => s.justify_content = from.justify_content,
        .align_items => s.align_items = from.align_items,
        .align_self => s.align_self = from.align_self,
        .align_content => s.align_content = from.align_content,
        .justify_items => s.justify_items = from.justify_items,
        .justify_self => s.justify_self = from.justify_self,
        .order => s.order = from.order,
        .row_gap => s.row_gap = from.row_gap,
        .column_gap => s.column_gap = from.column_gap,
        .grid_template_columns => s.grid_columns = from.grid_columns,
        .grid_template_rows => s.grid_rows = from.grid_rows,
        .grid_auto_rows => s.grid_auto_rows = from.grid_auto_rows,
        .grid_auto_columns => s.grid_auto_columns = from.grid_auto_columns,
        .grid_template_areas => s.grid_areas = from.grid_areas,
        .grid_auto_flow => s.grid_column_flow = from.grid_column_flow,
        .grid_row_start => s.grid_row[0] = from.grid_row[0],
        .grid_row_end => s.grid_row[1] = from.grid_row[1],
        .grid_column_start => s.grid_column[0] = from.grid_column[0],
        .grid_column_end => s.grid_column[1] = from.grid_column[1],
        .object_fit => s.object_fit = from.object_fit,
        .object_position => s.object_pos = from.object_pos,
        .outline_width => s.outline.width = from.outline.width,
        .outline_style => s.outline.style = from.outline.style,
        .outline_color => s.outline.color = from.outline.color,
        .outline_offset => s.outline.offset = from.outline.offset,
        .appearance => s.native = from.native,
        .accent_color => s.accent = from.accent,
        .box_shadow => s.shadows = from.shadows,
        .text_shadow => s.text_shadows = from.text_shadows,
        .filter => s.filters = from.filters,
        .backdrop_filter => s.backdrop = from.backdrop,
        .clip_path => s.shape = from.shape,
        .mix_blend_mode => s.blend = from.blend,
        .isolation => s.isolated = from.isolated,
        .line_clamp => s.clamp = from.clamp,
        .text_overflow => s.ellipsis = from.ellipsis,
    }
}

fn side(p: Prop, first: Prop) usize {
    return @intFromEnum(p) - @intFromEnum(first);
}

fn apply(s: *Style, parent: *const Style, p: Prop, v: *const props.Value, ctx: values.LengthContext) void {
    if (v.* == .global) {
        const from = switch (v.global) {
            .inherit => parent,
            .initial => &Style.initial,
            .unset => if (p.inherited()) parent else &Style.initial,
        };
        return copyFrom(s, from, p);
    }
    switch (p) {
        .font_size => s.font_size = fontSize(v, parent.font_size, ctx),
        .color => s.color = colorOf(v) orelse parent.color,
        .line_height => s.line_height = switch (v.*) {
            .num => |n| .{ .factor = n },
            .kw => .normal,
            else => .{ .px = pxOf(v, ctx, s.font_size) },
        },
        .display => s.display = kwOf(v, .@"inline"),
        .position => s.position = kwOf(v, .static),
        .float => s.float = kwOf(v, .none),
        .clear => s.clear = kwOf(v, .none),
        .box_sizing => s.border_box = kwOf(v, .content_box) == .border_box,
        .visibility => s.visibility = kwOf(v, .visible),
        .pointer_events => s.pointer_events = kwOf(v, .auto),
        .opacity => s.opacity = std.math.clamp(if (v.* == .num) v.num else 1, 0, 1),
        .overflow_x => s.overflow_x = kwOf(v, .visible),
        .overflow_y => s.overflow_y = kwOf(v, .visible),
        .z_index => s.z_index = if (v.* == .num) intOf(v) else null,
        .clip_hidden => s.clip_hidden = v.* == .num and v.num == 1,
        .width => s.width = lengthOf(v, ctx) orelse .auto,
        .height => s.height = lengthOf(v, ctx) orelse .auto,
        .min_width => s.min_width = lengthOf(v, ctx) orelse .auto,
        .min_height => s.min_height = lengthOf(v, ctx) orelse .auto,
        .max_width => s.max_width = lengthOf(v, ctx) orelse .none,
        .max_height => s.max_height = lengthOf(v, ctx) orelse .none,
        .aspect_ratio => s.aspect_ratio = if (v.* == .num) v.num else 0,
        .margin_top, .margin_right, .margin_bottom, .margin_left => s.margin[side(p, .margin_top)] = lengthOf(v, ctx) orelse .zero,
        .padding_top, .padding_right, .padding_bottom, .padding_left => s.padding[side(p, .padding_top)] = lengthOf(v, ctx) orelse .zero,
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => s.border[side(p, .border_top_width)].width = borderWidth(v, ctx),
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => s.border[side(p, .border_top_style)].style = kwOf(v, .none),
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => s.border[side(p, .border_top_color)].color = colorOf(v),
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => s.radius[side(p, .border_top_left_radius)] = lengthOf(v, ctx) orelse .zero,
        .top, .right, .bottom, .left => s.inset[side(p, .top)] = lengthOf(v, ctx) orelse .auto,
        .background_color => s.background_color = colorOf(v) orelse s.color,
        // Read together by `Engine.layers` and `Engine.transforms`.
        .background_image, .background_repeat, .background_size, .background_position_x, .background_position_y, .background_clip, .background_origin => {},
        .mask_image, .mask_repeat, .mask_size, .mask_position_x, .mask_position_y, .mask_clip, .mask_origin, .mask_composite => {},
        .translate, .rotate, .scale, .transform, .transform_origin => {},
        .fill, .stroke, .stroke_width, .stroke_linecap, .stroke_linejoin, .stroke_miterlimit, .stroke_dasharray, .stroke_dashoffset => {},
        .fill_rule, .clip_rule, .fill_opacity, .stroke_opacity, .stop_color, .stop_opacity, .text_anchor, .dominant_baseline, .vector_effect => {},
        .marker_start, .marker_mid, .marker_end, .paint_order => {},
        .font_family => s.families = if (v.* == .families) v.families else parent.families,
        .font_weight => s.weight = weightOf(v, parent.weight),
        .font_style => s.italic = kwOf(v, .normal) != .normal,
        .font_variant => s.small_caps = kwOf(v, .normal) == .small_caps,
        .text_align => s.text_align = kwOf(v, .start),
        .text_decoration_line => {},
        .text_decoration_color => s.decoration_color = colorOf(v) orelse s.color,
        .text_decoration_style, .text_decoration_thickness => {},
        .text_underline_offset => s.underline_offset = if (v.* == .kw) null else pxOf(v, ctx, s.font_size),
        .text_transform => s.text_transform = kwOf(v, .none),
        .text_indent => s.text_indent = lengthOf(v, ctx) orelse .zero,
        .letter_spacing => s.letter_spacing = pxOf(v, ctx, 0),
        .word_spacing => s.word_spacing = pxOf(v, ctx, 0),
        .white_space => switch (kwOf(v, .normal)) {
            // `text-wrap` shares this slot: `wrap` undoes `nowrap`, the rest is taste.
            .wrap => if (s.white_space == .nowrap) {
                s.white_space = .normal;
            },
            .balance, .pretty, .stable => {},
            else => |k| s.white_space = k,
        },
        .overflow_wrap => s.break_words = kwOf(v, .normal) != .normal,
        .word_break => {
            s.break_all = kwOf(v, .normal) == .break_all;
            if (kwOf(v, .normal) == .break_word) s.break_words = true;
        },
        .vertical_align => {
            s.vertical_align = kwOf(v, .baseline);
            s.vertical_shift = if (v.* == .kw) .zero else lengthOf(v, ctx) orelse .zero;
        },
        .list_style_type => {
            s.list_string = if (v.* == .string) v.string else null;
            s.list_type = kwOf(v, .none);
        },
        .list_style_position => s.list_inside = kwOf(v, .outside) == .inside,
        .list_style_image => {},
        .content => s.content = if (v.* == .content) v.content else null,
        .counter_reset => s.counter_reset = if (v.* == .counters) v.counters else &.{},
        .counter_increment => s.counter_increment = if (v.* == .counters) v.counters else &.{},
        .quotes => s.quotes = switch (v.*) {
            .quotes => |q| q,
            .kw => |k| if (k == .none) &.{} else Style.initial.quotes,
            else => Style.initial.quotes,
        },
        .table_layout => s.table_fixed = kwOf(v, .auto) == .fixed,
        .border_collapse => s.collapse = kwOf(v, .separate) == .collapse,
        .border_spacing_x => s.spacing_x = pxOf(v, ctx, 0),
        .border_spacing_y => s.spacing_y = pxOf(v, ctx, 0),
        .caption_side => s.caption_bottom = kwOf(v, .top) == .bottom,
        .flex_direction => s.flex_direction = kwOf(v, .row),
        .flex_wrap => s.flex_wrap = kwOf(v, .nowrap),
        .flex_grow => s.flex_grow = if (v.* == .num) v.num else 0,
        .flex_shrink => s.flex_shrink = if (v.* == .num) v.num else 1,
        .flex_basis => s.flex_basis = lengthOf(v, ctx) orelse .auto,
        .justify_content => s.justify_content = kwOf(v, .normal),
        .align_items => s.align_items = kwOf(v, .normal),
        .align_self => s.align_self = kwOf(v, .auto),
        .align_content => s.align_content = kwOf(v, .normal),
        .justify_items => s.justify_items = kwOf(v, .normal),
        .justify_self => s.justify_self = kwOf(v, .auto),
        .order => s.order = intOf(v),
        .row_gap => s.row_gap = lengthOf(v, ctx) orelse .zero,
        .column_gap => s.column_gap = lengthOf(v, ctx) orelse .zero,
        .grid_template_columns => s.grid_columns = if (v.* == .tracks) v.tracks else &.{},
        .grid_template_rows => s.grid_rows = if (v.* == .tracks) v.tracks else &.{},
        .grid_auto_columns => s.grid_auto_columns = if (v.* == .tracks) v.tracks else &.{},
        .grid_auto_rows => s.grid_auto_rows = if (v.* == .tracks) v.tracks else &.{},
        .grid_template_areas => s.grid_areas = if (v.* == .areas) v.areas else .{ .cols = 0, .cells = &.{} },
        .grid_auto_flow => s.grid_column_flow = kwOf(v, .row) == .column,
        .grid_row_start => s.grid_row[0] = if (v.* == .line) v.line else .auto,
        .grid_row_end => s.grid_row[1] = if (v.* == .line) v.line else .auto,
        .grid_column_start => s.grid_column[0] = if (v.* == .line) v.line else .auto,
        .grid_column_end => s.grid_column[1] = if (v.* == .line) v.line else .auto,
        .object_fit => s.object_fit = kwOf(v, .fill),
        .object_position => if (v.* == .place) {
            s.object_pos = v.place;
        },
        .outline_width => s.outline.width = borderWidth(v, ctx),
        .outline_style => s.outline.style = kwOf(v, .none),
        .outline_color => s.outline.color = if (v.* == .color) colorOf(v) orelse s.color else null,
        .outline_offset => s.outline.offset = pxOf(v, ctx, 0),
        .appearance => s.native = kwOf(v, .auto) != .none,
        .accent_color => s.accent = if (v.* == .color) colorOf(v) orelse s.color else null,
        // Need memory of their own; `Engine.compute` fills them in.
        .box_shadow, .text_shadow => {},
        .filter => s.filters = if (v.* == .filters) v.filters else &.{},
        .backdrop_filter => s.backdrop = if (v.* == .filters) v.filters else &.{},
        .isolation => s.isolated = kwOf(v, .auto) == .isolate,
        .mix_blend_mode => s.blend = if (v.* == .blend) v.blend else .normal,
        .clip_path => s.shape = if (v.* == .shape) v.shape else null,
        .line_clamp => s.clamp = if (v.* == .num) @intFromFloat(@min(v.num, 10000)) else 0,
        .text_overflow => s.ellipsis = kwOf(v, .clip) == .ellipsis,
    }
}

// ---- HTML attributes that carry style ------------------------------------------------------------------

/// `100`, `100px` or `50%`, by the HTML rules for dimension values.
fn dimensionAttr(s_in: []const u8) ?props.Value {
    const s = std.mem.trimStart(u8, s_in, " \t\n\x0c\r");
    var n: usize = 0;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.')) n += 1;
    if (n == 0 or n > 20) return null;
    const v = std.fmt.parseFloat(f32, s[0..n]) catch return null;
    return .{ .dim = .{ .v = @min(v, 1e6), .unit = if (n < s.len and s[n] == '%') .pct else .px } };
}

/// The HTML rules for legacy colour values, reduced to names and the hexadecimal forms,
/// with or without the `#`.
fn colorAttr(s_in: []const u8) ?props.Value {
    const s = std.mem.trim(u8, s_in, " \t\n\x0c\r");
    if (s.len == 0) return null;
    const c = values.namedColor(s) orelse values.hexColor(if (s[0] == '#') s[1..] else s) orelse return null;
    return .{ .color = .{ .rgba = c } };
}

/// SVG attributes that are CSS properties by another way of writing them.
fn addInkHints(a: Allocator, doc: *const Document, id: NodeId, out: *std.ArrayList(Decl)) Allocator.Error!void {
    const known = std.StaticStringMap(void).initComptime(.{
        .{"fill"},          .{"stroke"},       .{"stroke-width"},   .{"stroke-linecap"},   .{"stroke-linejoin"}, .{"stroke-miterlimit"},
        .{"stroke-dasharray"}, .{"stroke-dashoffset"}, .{"fill-rule"}, .{"clip-rule"},     .{"fill-opacity"},    .{"stroke-opacity"},
        .{"stop-color"},    .{"stop-opacity"}, .{"text-anchor"},    .{"dominant-baseline"}, .{"vector-effect"},  .{"opacity"},
        .{"color"},         .{"display"},      .{"visibility"},     .{"font-size"},        .{"font-family"},     .{"font-weight"},
        .{"font-style"},    .{"letter-spacing"}, .{"overflow"},      .{"marker-start"},     .{"marker-mid"},      .{"marker-end"},
        .{"paint-order"},   .{"transform-origin"},
    });
    const outer = std.mem.eql(u8, doc.get(id).data, "svg");
    for (doc.get(id).attrs) |x| {
        const sized = outer and (std.mem.eql(u8, x.name, "width") or std.mem.eql(u8, x.name, "height"));
        if (x.ns != .none or !(sized or known.has(x.name)) or x.value.len > 4096) continue;
        const toks = try tk.tokenize(a, x.value);
        const waits = for (toks) |t| {
            if (t.kind == .function and std.ascii.eqlIgnoreCase(t.text, "var")) break true;
        } else false;
        if (waits) try out.append(a, .{ .kind = .unresolved, .name = x.name, .raw = x.value }) else _ = try props.parse(.{ .arena = a, .unitless = true }, x.name, toks, false, out);
    }
}

fn addHints(a: Allocator, doc: *const Document, id: NodeId, out: *std.ArrayList(Decl)) Allocator.Error!void {
    const n = doc.get(id);
    if (n.ns == .svg) return addInkHints(a, doc, id, out);
    if (n.ns != .html) return;
    const put = struct {
        fn f(al: Allocator, o: *std.ArrayList(Decl), p: Prop, v: ?props.Value) Allocator.Error!void {
            if (v) |x| try o.append(al, .{ .prop = p, .value = x });
        }
    }.f;
    const attr = struct {
        fn f(d: *const Document, i: NodeId, name: []const u8) ?[]const u8 {
            return d.attr(i, name);
        }
    }.f;
    const eq = std.ascii.eqlIgnoreCase;
    const auto: props.Value = .{ .kw = .auto };

    switch (n.tag) {
        .body, .table, .thead, .tbody, .tfoot, .tr, .td, .th => {
            if (attr(doc, id, "bgcolor")) |v| try put(a, out, .background_color, colorAttr(v));
            if (attr(doc, id, "background")) |v| if (v.len > 0) try put(a, out, .background_image, .{ .image = .{ .url = v } });
        },
        else => {},
    }
    switch (n.tag) {
        .img, .table, .td, .th, .col, .colgroup, .hr, .iframe, .video, .embed, .object, .canvas, .input, .svg => {
            const applies = n.tag != .input or eq(attr(doc, id, "type") orelse "", "image");
            if (applies) {
                if (attr(doc, id, "width")) |v| try put(a, out, .width, dimensionAttr(v));
                if (n.tag != .hr) if (attr(doc, id, "height")) |v| try put(a, out, .height, dimensionAttr(v));
            }
        },
        else => {},
    }
    if (attr(doc, id, "align")) |v| switch (n.tag) {
        .img, .iframe, .embed, .object => {
            if (eq(v, "left") or eq(v, "right")) try put(a, out, .float, .{ .kw = if (eq(v, "left")) .left else .right });
            if (eq(v, "middle") or eq(v, "absmiddle") or eq(v, "center")) try put(a, out, .vertical_align, .{ .kw = .middle });
            if (eq(v, "top")) try put(a, out, .vertical_align, .{ .kw = .top });
        },
        .table, .hr => {
            if (eq(v, "center")) {
                try put(a, out, .margin_left, auto);
                try put(a, out, .margin_right, auto);
            } else if (n.tag == .table and (eq(v, "left") or eq(v, "right"))) {
                try put(a, out, .float, .{ .kw = if (eq(v, "left")) .left else .right });
            } else if (eq(v, "left")) {
                try put(a, out, .margin_left, .{ .dim = .{ .v = 0 } });
            } else if (eq(v, "right")) try put(a, out, .margin_right, .{ .dim = .{ .v = 0 } });
        },
        else => {
            const k: ?Kw = if (eq(v, "left")) .left else if (eq(v, "right")) .right else if (eq(v, "center") or eq(v, "middle")) .center else if (eq(v, "justify")) .justify else null;
            if (k) |x| try put(a, out, .text_align, .{ .kw = x });
        },
    };
    if (attr(doc, id, "valign")) |v| {
        const k: ?Kw = if (eq(v, "top")) .top else if (eq(v, "middle")) .middle else if (eq(v, "bottom")) .bottom else if (eq(v, "baseline")) .baseline else null;
        if (k) |x| try put(a, out, .vertical_align, .{ .kw = x });
    }
    switch (n.tag) {
        .body => if (attr(doc, id, "text")) |v| try put(a, out, .color, colorAttr(v)),
        .a => if (attr(doc, id, "href") != null) {
            const body = doc.find(.body);
            if (body != dom.none) if (doc.attr(body, "link")) |v| try put(a, out, .color, colorAttr(v));
        },
        .font, .basefont => {
            if (attr(doc, id, "color")) |v| try put(a, out, .color, colorAttr(v));
            if (attr(doc, id, "face")) |v| {
                var one: std.ArrayList(Decl) = .empty;
                if (try props.parse(.{ .arena = a }, "font-family", try tk.tokenize(a, v), false, &one)) try out.appendSlice(a, one.items);
            }
            if (attr(doc, id, "size")) |v_in| {
                const v = std.mem.trim(u8, v_in, " \t\n");
                if (std.fmt.parseInt(i32, v, 10)) |x| {
                    const relative = v[0] == '+' or v[0] == '-';
                    const size = std.math.clamp(if (relative) 3 +| x else x, 1, 7);
                    const kws = [_]Kw{ .x_small, .small, .medium, .large, .x_large, .xx_large, .xxx_large };
                    try put(a, out, .font_size, .{ .kw = kws[@intCast(size - 1)] });
                } else |_| {}
            }
        },
        .img => {
            if (attr(doc, id, "border")) |v| if (dimensionAttr(v)) |w| try borderAll(a, out, w, .solid);
            if (attr(doc, id, "hspace")) |v| {
                try put(a, out, .margin_left, dimensionAttr(v));
                try put(a, out, .margin_right, dimensionAttr(v));
            }
            if (attr(doc, id, "vspace")) |v| {
                try put(a, out, .margin_top, dimensionAttr(v));
                try put(a, out, .margin_bottom, dimensionAttr(v));
            }
        },
        .hr => {
            if (attr(doc, id, "color")) |v| if (colorAttr(v)) |c| {
                try put(a, out, .background_color, c);
                for ([_]Prop{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color }) |p| try put(a, out, p, c);
            };
            if (attr(doc, id, "size")) |v| if (dimensionAttr(v)) |d| {
                if (d.dim.v >= 2) try put(a, out, .height, .{ .dim = .{ .v = d.dim.v - 2 } });
            };
        },
        .table => {
            if (attr(doc, id, "cellspacing")) |v| if (dimensionAttr(v)) |d| if (d.dim.unit == .px) {
                try put(a, out, .border_spacing_x, d);
                try put(a, out, .border_spacing_y, d);
            };
            if (attr(doc, id, "border")) |v| {
                const w = dimensionAttr(v) orelse props.Value{ .dim = .{ .v = 1 } };
                if (w.dim.v > 0) try borderAll(a, out, w, .outset);
            }
            // Inside `<center>` a table is centred as a box, not only its text.
            if (n.parent != dom.none and doc.isHtml(n.parent, .center) and attr(doc, id, "align") == null) {
                try put(a, out, .margin_left, auto);
                try put(a, out, .margin_right, auto);
            }
            if (doc.quirks == .quirks) {
                try put(a, out, .font_size, .{ .kw = .medium });
                try put(a, out, .font_weight, .{ .kw = .normal });
                try put(a, out, .font_style, .{ .kw = .normal });
                try put(a, out, .text_align, .{ .kw = .start });
            }
        },
        .td, .th => {
            var t = n.parent;
            var up: usize = 0;
            while (t != dom.none and up < 4 and !doc.isHtml(t, .table)) : (up += 1) t = doc.get(t).parent;
            if (t != dom.none and doc.isHtml(t, .table)) {
                if (doc.attr(t, "cellpadding")) |v| if (dimensionAttr(v)) |d| {
                    for ([_]Prop{ .padding_top, .padding_right, .padding_bottom, .padding_left }) |p| try put(a, out, p, d);
                };
                if (doc.attr(t, "border")) |v| {
                    const w = dimensionAttr(v) orelse props.Value{ .dim = .{ .v = 1 } };
                    if (w.dim.v > 0) try borderAll(a, out, .{ .dim = .{ .v = 1 } }, .inset);
                }
            }
        },
        else => {},
    }
}

fn borderAll(a: Allocator, out: *std.ArrayList(Decl), w: props.Value, style: Kw) Allocator.Error!void {
    for ([_]Prop{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width }) |p| try out.append(a, .{ .prop = p, .value = w });
    for ([_]Prop{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style }) |p| try out.append(a, .{ .prop = p, .value = .{ .kw = style } });
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

const Tester = struct {
    arena: std.heap.ArenaAllocator,
    doc: Document = undefined,
    styles: Styles = undefined,

    fn init(html: []const u8, css: []const u8) !*Tester {
        const t = try testing.allocator.create(Tester);
        t.* = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
        const a = t.arena.allocator();
        t.doc = try @import("../html/parser.zig").parse(a, testing.allocator, html, .{});
        var rules = sheet.Rules.init(a, testing.allocator, .{});
        defer rules.deinit();
        try rules.add(css, sheet.unlayered, false);
        t.styles = try compute(a, testing.allocator, &t.doc, &rules, &.{}, false, null, &no_sizes);
        return t;
    }

    fn deinit(t: *Tester) void {
        t.arena.deinit();
        testing.allocator.destroy(t);
    }

    fn get(t: *Tester, tag: dom.Tag) *const Style {
        return t.styles.get(t.doc.find(tag)).?;
    }
};

test "cascade order: specificity, order, layers, importance, style attribute" {
    const t = try Tester.init("<!doctype html><p id=x class=c style='top: 5px; left: 1px'><i>",
        \\@layer low { #x { color: #010101; right: 9px !important } }
        \\p { color: #020202; right: 8px !important; left: 2px !important }
        \\.c { color: #030303; width: 1px } p { width: 2px } i { color: inherit; margin: 1em; font-size: 2em }
    );
    defer t.deinit();
    const p = t.get(.p);
    try testing.expectEqual(@as(u8, 3), p.color.r);
    try testing.expectEqual(@as(f32, 1), p.width.px);
    try testing.expectEqual(@as(f32, 5), p.inset[0].px);
    try testing.expectEqual(@as(f32, 9), p.inset[1].px);
    try testing.expectEqual(@as(f32, 2), p.inset[3].px);
    const i = t.get(.i);
    try testing.expectEqual(@as(u8, 3), i.color.r);
    try testing.expectEqual(@as(f32, 32), i.font_size);
    try testing.expectEqual(@as(f32, 32), i.margin[0].px);
    try testing.expect(i.italic);
}

test "container queries go by the containers around each element" {
    var sizes: Sizes = .empty;
    defer sizes.deinit(testing.allocator);
    const css =
        \\body { container: page / inline-size } p { container-type: inline-size; font-size: 20px } b { container-name: tag; container-type: size }
        \\@container (min-width: 300px) { p { width: 1px } b { width: 1px } i { width: 1px } }
        \\@container page (width > 400px) { i { height: 2px } } @container none-such { i { height: 9px } }
        \\@container tag { i { left: 3px } } @container (width >= 10em) { b { left: 4px } } @container (height < 60px) { i { top: 5px } }
        \\@container page (width > 400px) { @container (height < 40px) { i { top: 9px } } }
        \\b { right: 50cqw } i { right: 50cqw; bottom: 10cqh; @container (width < 200px) { margin-left: 6px } }
    ;
    const t = try Tester.init("<!doctype html><body><p><b><i>", css);
    defer t.deinit();
    const body = t.doc.find(.body);
    const p = t.doc.nextInTree(body, dom.none);
    const b = t.doc.nextInTree(p, dom.none);
    try sizes.put(testing.allocator, body, .{ 500, 900 });
    try sizes.put(testing.allocator, p, .{ 220, 0 });
    try sizes.put(testing.allocator, b, .{ 100, 50 });
    var rules = sheet.Rules.init(t.arena.allocator(), testing.allocator, .{});
    defer rules.deinit();
    try rules.add(css, sheet.unlayered, false);
    t.styles = try compute(t.arena.allocator(), testing.allocator, &t.doc, &rules, &.{}, false, null, &sizes);
    // 500 px of body, 220 of p, 100 by 50 of b.
    try testing.expectEqual(@as(f32, 1), t.get(.p).width.px);
    try testing.expect(t.get(.b).width.isAuto() and t.get(.i).width.isAuto());
    try testing.expectEqual(@as(f32, 2), t.get(.i).height.px);
    try testing.expectEqual(@as(f32, 3), t.get(.i).inset[3].px);
    // Ten of the container's own ems of 20 px are 200.
    try testing.expectEqual(@as(f32, 4), t.get(.b).inset[3].px);
    try testing.expectEqual(@as(f32, 5), t.get(.i).inset[0].px);
    try testing.expectEqual(@as(f32, 110), t.get(.b).inset[1].px);
    try testing.expectEqual(@as(f32, 50), t.get(.i).inset[1].px);
    try testing.expectEqual(@as(f32, 5), t.get(.i).inset[2].px);
    try testing.expectEqual(@as(f32, 6), t.get(.i).margin[3].px);
}

test "layers within layers rank below the rules around them" {
    // CSS Cascade 5, section 6.4.2: framework, its own rules last; then `late`; then none.
    const t = try Tester.init("<!doctype html><p><b><i>",
        \\@layer first, late;
        \\@layer first { p { width: 1px } b { width: 1px } @layer deep.er { p { width: 2px } b { height: 2px } i { width: 2px } } @layer deep { b { height: 3px } i { width: 3px } } }
        \\@layer late.inner { b { width: 4px } } @layer other.x { i { height: 5px } } @layer other { i { height: 6px } }
        \\@layer first { @layer deep.er { p { height: 7px !important } } p { height: 8px !important } }
    );
    defer t.deinit();
    try testing.expectEqual(@as(f32, 1), t.get(.p).width.px);
    // Among important ones the order turns round.
    try testing.expectEqual(@as(f32, 7), t.get(.p).height.px);
    try testing.expectEqual(@as(f32, 4), t.get(.b).width.px);
    try testing.expectEqual(@as(f32, 3), t.get(.b).height.px);
    try testing.expectEqual(@as(f32, 3), t.get(.i).width.px);
    try testing.expectEqual(@as(f32, 6), t.get(.i).height.px);
}

test "custom properties: inheritance, fallback, cycles, invalid values" {
    const t = try Tester.init("<!doctype html><body><p><b>",
        \\:root { --a: 3px; --b: calc(var(--a) * 2); --loop: var(--pool); --pool: var(--loop); --junk: 12deg }
        \\p { --a: 5px; width: var(--b); height: var(--none, 7px); left: var(--loop, 8px); margin: 1px var(--a); color: #111; top: 1px }
        \\p { top: var(--junk) }
        \\b { width: var(--a); color: var(--junk) }
    );
    defer t.deinit();
    const p = t.get(.p);
    // --b was resolved on the root, where --a is 3px.
    try testing.expectEqual(@as(f32, 6), p.width.px);
    try testing.expectEqual(@as(f32, 7), p.height.px);
    try testing.expectEqual(@as(f32, 8), p.inset[3].px);
    try testing.expectEqual(@as(f32, 5), p.margin[1].px);
    try testing.expect(p.inset[0].isAuto());
    const b = t.get(.b);
    try testing.expectEqual(@as(f32, 5), b.width.px);
    try testing.expectEqual(@as(u8, 0x11), b.color.r);
}

test "exponential custom properties stay bounded" {
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(testing.allocator);
    try css.appendSlice(testing.allocator, ":root { --x0: lollollol;");
    for (1..40) |i| {
        var b: [200]u8 = undefined;
        try css.appendSlice(testing.allocator, try std.fmt.bufPrint(&b, "--x{d}: var(--x{d}) var(--x{d}) var(--x{d}) var(--x{d});", .{ i, i - 1, i - 1, i - 1, i - 1 }));
    }
    try css.appendSlice(testing.allocator, "color: var(--x39, red) }");
    const t = try Tester.init("<!doctype html>", css.items);
    defer t.deinit();
    try testing.expectEqual(@as(u8, 255), t.get(.html).color.r);
}

test "HTML attributes sit between the browser's and the page's rules" {
    const t = try Tester.init("<!doctype html><table border=2 cellpadding=4 width='50%' bgcolor=abc><tr><td align=right><font size=+1 color=#ff0000>x", "td { padding-left: 1px }");
    defer t.deinit();
    const table = t.get(.table);
    try testing.expectEqual(@as(f32, 0.5), table.width.pct);
    try testing.expectEqual(@as(f32, 2), table.border[0].width);
    try testing.expectEqual(@as(u8, 0xaa), table.background_color.r);
    const td = t.get(.td);
    try testing.expectEqual(@as(f32, 4), td.padding[0].px);
    try testing.expectEqual(@as(f32, 1), td.padding[3].px);
    try testing.expectEqual(Kw.right, td.text_align);
    try testing.expectEqual(@as(f32, 18), t.get(.font).font_size);
}

test "like elements share one style" {
    const t = try Tester.init("<!doctype html><ul><li class=a>1<li class=a>2<li>3</ul>", ".a { color: red }");
    defer t.deinit();
    const ul = t.doc.find(.ul);
    const one = t.doc.get(ul).first;
    const two = t.doc.get(one).next;
    try testing.expectEqual(t.styles.get(one), t.styles.get(two));
    try testing.expect(t.styles.get(two) != t.styles.get(t.doc.get(two).next));
}
