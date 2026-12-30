//! CSS properties: which exist, what values each takes, and shorthands split into longhands.
//! A declaration this file does not understand is dropped, as the standard asks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tk = @import("tokenizer.zig");
const values = @import("values.zig");
const effects = @import("effects.zig");
const Token = tk.Token;
const Reader = values.Reader;
const Color = values.Color;

/// Every keyword the engine acts on; `_` stands for `-`.
pub const Kw = enum(u8) {
    none, auto, normal, hidden, visible, scroll, clip, collapse, separate, both, all,
    // display
    block, @"inline", inline_block, list_item, table, inline_table, table_row, table_row_group,
    table_header_group, table_footer_group, table_cell, table_caption, table_column,
    table_column_group, flex, inline_flex, grid, inline_grid, contents, flow_root,
    // positions and sides
    static, relative, absolute, fixed, sticky, left, right, top, bottom, center, middle, baseline,
    start, end, flex_start, flex_end, space_between, space_around, space_evenly, stretch, self_start, self_end,
    sub, super, text_top, text_bottom,
    // boxes
    content_box, border_box, min_content, max_content, fit_content,
    // borders
    solid, dashed, dotted, double, wavy, from_font, groove, ridge, inset, outset, thin, medium, thick,
    // text
    bold, bolder, lighter, italic, oblique, small_caps, justify, underline, overline, line_through,
    uppercase, lowercase, capitalize, nowrap, pre, pre_wrap, pre_line, break_spaces, break_word, anywhere,
    break_all, keep_all, wrap, balance, pretty, stable,
    larger, smaller, xx_small, x_small, small, large, x_large, xx_large, xxx_large,
    // lists
    disc, circle, square, decimal, decimal_leading_zero, lower_alpha, upper_alpha, lower_latin, upper_latin,
    lower_roman, upper_roman, lower_greek, disclosure_open, disclosure_closed, inside, outside,
    // flex and grid
    row, row_reverse, column, column_reverse, wrap_reverse, dense,
    // backgrounds and images
    ellipsis, repeat, repeat_x, repeat_y, no_repeat, cover, contain, fill, scale_down,
    nonzero, evenodd, isolate, butt, miter, bevel, central, hanging, alphabetic, mathematical, ideographic,
    text_before_edge, text_after_edge, non_scaling_stroke,
    round, space, local, text, padding_box, add, subtract, intersect, exclude, @"source_in", source_over, xor,

    const by_name = blk: {
        @setEvalBranchQuota(60000);
        const all_values = std.enums.values(Kw);
        var kvs: [all_values.len]struct { []const u8, Kw } = undefined;
        for (all_values, 0..) |k, i| {
            const t = @tagName(k);
            var buf: [t.len]u8 = undefined;
            for (t, 0..) |c, j| buf[j] = if (c == '_') '-' else c;
            const final = buf;
            kvs[i] = .{ &final, k };
        }
        const final = kvs;
        break :blk std.StaticStringMap(Kw).initComptime(final);
    };

    pub fn of(name: []const u8) ?Kw {
        var b: [24]u8 = undefined;
        if (name.len > b.len) return null;
        return by_name.get(std.ascii.lowerString(&b, name));
    }
};

pub const Prop = enum(u8) {
    // Resolved before the rest, because other values depend on them.
    font_size, color, line_height,
    display, position, float, clear, box_sizing, visibility, pointer_events, opacity, overflow_x, overflow_y, z_index, clip_hidden,
    width, height, min_width, min_height, max_width, max_height, aspect_ratio,
    margin_top, margin_right, margin_bottom, margin_left,
    padding_top, padding_right, padding_bottom, padding_left,
    border_top_width, border_right_width, border_bottom_width, border_left_width,
    border_top_style, border_right_style, border_bottom_style, border_left_style,
    border_top_color, border_right_color, border_bottom_color, border_left_color,
    border_top_left_radius, border_top_right_radius, border_bottom_right_radius, border_bottom_left_radius,
    top, right, bottom, left,
    background_color, background_image, background_repeat, background_size, background_position_x, background_position_y,
    background_clip, background_origin,
    font_family, font_weight, font_style, font_variant,
    text_align, text_decoration_line, text_decoration_color, text_decoration_style, text_decoration_thickness, text_underline_offset, text_transform, text_indent, letter_spacing, word_spacing,
    white_space, overflow_wrap, word_break, vertical_align,
    list_style_type, list_style_position, list_style_image, content, counter_reset, counter_increment, quotes,
    table_layout, border_collapse, border_spacing_x, border_spacing_y, caption_side,
    flex_direction, flex_wrap, flex_grow, flex_shrink, flex_basis,
    justify_content, align_items, align_self, align_content, justify_items, justify_self, order, row_gap, column_gap,
    grid_template_columns, grid_template_rows, grid_template_areas, grid_auto_flow, grid_auto_rows, grid_auto_columns,
    grid_row_start, grid_row_end, grid_column_start, grid_column_end,
    object_fit, object_position, outline_width, outline_style, outline_color, outline_offset, appearance, accent_color, box_shadow, text_shadow, text_overflow, line_clamp,
    mask_image, mask_repeat, mask_size, mask_position_x, mask_position_y, mask_clip, mask_origin, mask_composite,
    fill, stroke, stroke_width, stroke_linecap, stroke_linejoin, stroke_miterlimit, stroke_dasharray, stroke_dashoffset,
    fill_rule, clip_rule, fill_opacity, stroke_opacity, stop_color, stop_opacity, text_anchor, dominant_baseline,
    marker_start, marker_mid, marker_end, paint_order, vector_effect,
    translate, rotate, scale, transform, transform_origin, filter, backdrop_filter, clip_path, mix_blend_mode, isolation,

    pub fn inherited(p: Prop) bool {
        return switch (p) {
            .font_size, .color, .line_height, .visibility, .pointer_events, .font_family, .font_weight, .font_style, .font_variant, .text_shadow, .accent_color => true,
            .text_align, .text_transform, .text_indent, .letter_spacing, .word_spacing, .white_space, .overflow_wrap, .word_break => true,
            .list_style_type, .list_style_position, .list_style_image, .quotes, .text_underline_offset => true,
            .border_collapse, .border_spacing_x, .border_spacing_y, .caption_side => true,
            else => false,
        };
    }
};

pub const Global = enum { inherit, initial, unset };

pub const Image = union(enum) {
    none,
    url: []const u8,
    gradient: *const effects.Gradient,
};

/// What an SVG shape is painted with.
pub const Paint = union(enum) {
    none,
    /// The fill, or the stroke, of what a marker or `use` belongs to.
    context_fill,
    context_stroke,
    color: values.ColorValue,
    /// A gradient or pattern in the document, and what to use when it is missing.
    server: struct { id: []const u8, fallback: *const Paint },
};

pub const ContentItem = union(enum) {
    text: []const u8,
    attr: []const u8,
    counter: struct { name: []const u8, style: Kw, all: bool = false, sep: []const u8 = "" },
    open_quote,
    close_quote,
    url: []const u8,
};

/// One `box-shadow` or `text-shadow`.
pub const Shadow = struct { inset: bool = false, x: values.Dim, y: values.Dim, blur: values.Dim = .{ .v = 0 }, spread: values.Dim = .{ .v = 0 }, color: values.ColorValue = .current };

pub const CounterOp = struct { name: []const u8, value: i32 };

pub const Track = struct {
    pub const Size = union(enum) { auto, min_content, max_content, fr: f32, len: values.Dim, expr: *const values.Expr };
    min: Size,
    max: Size,
    /// A line name before this track, which `grid-column: name` can refer to.
    repeat_auto: bool = false,
};

pub const Areas = struct { cols: usize, cells: []const []const u8 };

pub const Line = union(enum) { auto, line: i32, span: u16, name: []const u8 };

pub const Value = union(enum) {
    global: Global,
    kw: Kw,
    dim: values.Dim,
    expr: *const values.Expr,
    num: f32,
    color: values.ColorValue,
    /// Font families, first choice first; generic names in lower case.
    families: []const []const u8,
    image: Image,
    content: []const ContentItem,
    counters: []const CounterOp,
    quotes: []const []const u8,
    tracks: []const Track,
    areas: Areas,
    line: Line,
    /// Bits of `Decoration`.
    decoration: u8,
    string: []const u8,
    shadows: []const Shadow,
    /// Transform functions in the order written, and filters likewise.
    ops: []const effects.Op,
    filters: []const effects.Filter,
    place: [2]values.Length,
    shape: ?effects.Shape,
    paint: Paint,
    blend: effects.Blend,
    dims: []const values.Dim,
    /// One value for each layer of a background or mask.
    list: []const Value,
};

pub const decoration = struct {
    pub const underline: u8 = 1;
    pub const overline: u8 = 2;
    pub const line_through: u8 = 4;
};

pub const Decl = struct {
    /// `gap`: a declaration this engine does not act on, kept so that it can be reported.
    pub const Kind = enum { value, custom, unresolved, gap };

    kind: Kind = .value,
    important: bool = false,
    prop: Prop = .display,
    value: Value = .{ .kw = .none },
    /// Custom property name, or the name of a property whose value holds var().
    name: []const u8 = "",
    /// The value as written, for `custom` and `unresolved`.
    raw: []const u8 = "",
};

pub const Context = struct {
    arena: Allocator,
    dark: bool = false,
    /// Numbers without a unit are pixels, as in quirks mode and HTML attributes.
    unitless: bool = false,
    /// What the lengths inside gradients, transforms and filters resolve against.
    lengths: values.LengthContext = .{},
};

pub const limits = struct {
    pub const max_tracks = 64;
    pub const max_list = 256;
    pub const max_layers = 16;
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const Out = struct {
    c: Context,
    list: *std.ArrayList(Decl),
    important: bool,

    fn put(o: *Out, p: Prop, v: Value) Allocator.Error!void {
        try o.list.append(o.c.arena, .{ .prop = p, .value = v, .important = o.important });
    }
};

/// Parse `name: toks` and append the longhands it sets. False when the declaration is not
/// understood, in which case nothing is appended.
pub fn parse(c: Context, name: []const u8, toks_in: []const Token, important: bool, list: *std.ArrayList(Decl)) Allocator.Error!bool {
    var toks = toks_in;
    while (toks.len > 0 and toks[0].kind == .whitespace) toks = toks[1..];
    while (toks.len > 0 and toks[toks.len - 1].kind == .whitespace) toks = toks[0 .. toks.len - 1];
    if (toks.len == 0) return false;
    const before = list.items.len;
    var o: Out = .{ .c = c, .list = list, .important = important };
    const ok = try parseInner(&o, name, toks);
    if (!ok) list.items.len = before;
    return ok;
}

fn globalOf(toks: []const Token) ?Global {
    if (toks.len != 1 or toks[0].kind != .ident) return null;
    const t = toks[0].text;
    if (eq(t, "inherit")) return .inherit;
    if (eq(t, "initial")) return .initial;
    if (eq(t, "unset") or eq(t, "revert") or eq(t, "revert-layer")) return .unset;
    return null;
}

const sides = struct {
    const margin = [4]Prop{ .margin_top, .margin_right, .margin_bottom, .margin_left };
    const padding = [4]Prop{ .padding_top, .padding_right, .padding_bottom, .padding_left };
    const inset = [4]Prop{ .top, .right, .bottom, .left };
    const width = [4]Prop{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width };
    const style = [4]Prop{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style };
    const color = [4]Prop{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color };
    const radius = [4]Prop{ .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius };
};

/// Names that set one longhand, under their own name or an older or logical one. The logical
/// sides are mapped for left-to-right text.
const singles = std.StaticStringMap(Prop).initComptime(.{
    .{ "margin-inline-start", .margin_left },            .{ "margin-inline-end", .margin_right },
    .{ "margin-block-start", .margin_top },              .{ "margin-block-end", .margin_bottom },
    .{ "padding-inline-start", .padding_left },          .{ "padding-inline-end", .padding_right },
    .{ "padding-block-start", .padding_top },            .{ "padding-block-end", .padding_bottom },
    .{ "inset-inline-start", .left },                    .{ "inset-inline-end", .right },
    .{ "inset-block-start", .top },                      .{ "inset-block-end", .bottom },
    .{ "inline-size", .width },                          .{ "block-size", .height },
    .{ "min-inline-size", .min_width },                  .{ "min-block-size", .min_height },
    .{ "max-inline-size", .max_width },                  .{ "max-block-size", .max_height },
    .{ "border-inline-start-width", .border_left_width }, .{ "border-inline-end-width", .border_right_width },
    .{ "border-inline-start-color", .border_left_color }, .{ "border-inline-end-color", .border_right_color },
    .{ "border-inline-start-style", .border_left_style }, .{ "border-inline-end-style", .border_right_style },
    .{ "border-block-start-width", .border_top_width },  .{ "border-block-end-width", .border_bottom_width },
    .{ "border-block-start-color", .border_top_color },  .{ "border-block-end-color", .border_bottom_color },
    .{ "border-block-start-style", .border_top_style },  .{ "border-block-end-style", .border_bottom_style },
    .{ "border-start-start-radius", .border_top_left_radius }, .{ "border-start-end-radius", .border_top_right_radius },
    .{ "border-end-end-radius", .border_bottom_right_radius }, .{ "border-end-start-radius", .border_bottom_left_radius },
    .{ "-webkit-appearance", .appearance },              .{ "-moz-appearance", .appearance },
    .{ "word-wrap", .overflow_wrap },                    .{ "grid-row-gap", .row_gap },
    .{ "grid-column-gap", .column_gap },                 .{ "font-variant-caps", .font_variant },
    .{ "text-wrap", .white_space },                      .{ "text-wrap-mode", .white_space },
    .{ "-webkit-transform", .transform },                .{ "-webkit-transform-origin", .transform_origin },
    .{ "-webkit-filter", .filter },                      .{ "-webkit-backdrop-filter", .backdrop_filter },
    .{ "-webkit-background-clip", .background_clip },    .{ "-webkit-background-size", .background_size },
    .{ "-webkit-mask-size", .mask_size },                .{ "-webkit-mask-repeat", .mask_repeat },
    .{ "-webkit-mask-clip", .mask_clip },                .{ "-webkit-mask-origin", .mask_origin },
    .{ "-webkit-mask-composite", .mask_composite },      .{ "-webkit-line-clamp", .line_clamp },
    .{ "-webkit-box-shadow", .box_shadow },              .{ "-webkit-mask-image", .mask_image }, .{ "-webkit-box-sizing", .box_sizing },              .{ "-moz-box-sizing", .box_sizing },
});

const own_names = blk: {
    @setEvalBranchQuota(60000);
    const all = std.enums.values(Prop);
    var kvs: [all.len]struct { []const u8, Prop } = undefined;
    for (all, 0..) |p, i| {
        const t = @tagName(p);
        var buf: [t.len]u8 = undefined;
        for (t, 0..) |c, j| buf[j] = if (c == '_') '-' else c;
        const final = buf;
        kvs[i] = .{ &final, p };
    }
    const final = kvs;
    break :blk std.StaticStringMap(Prop).initComptime(final);
};

fn propOf(name: []const u8) ?Prop {
    const p = own_names.get(name) orelse return singles.get(name);
    return switch (p) {
        // Internal names, set only through `clip`, `overflow` and friends.
        .clip_hidden, .clip_path, .background_position_x, .background_position_y, .mask_position_x, .mask_position_y, .border_spacing_x, .border_spacing_y => null,
        else => p,
    };
}

fn parseInner(o: *Out, name_in: []const u8, toks: []const Token) Allocator.Error!bool {
    var b: [40]u8 = undefined;
    if (name_in.len > b.len) return false;
    const name = std.ascii.lowerString(&b, name_in);

    if (propOf(name)) |p| {
        if (globalOf(toks)) |g| {
            try o.put(p, .{ .global = g });
            return true;
        }
        var r: Reader = .{ .toks = toks };
        const v = try longhand(o.c, p, &r) orelse return false;
        if (!r.done()) return false;
        try o.put(p, v);
        return true;
    }
    return shorthand(o, name, toks);
}

/// Whether some value of this property is acted on.
pub fn isKnown(name: []const u8) bool {
    return propOf(name) != null or std.meta.stringToEnum(Short, name) != null;
}

/// Keywords a property accepts, beside what its type allows.
fn keywords(p: Prop) []const Kw {
    return switch (p) {
        .display => &.{ .none, .block, .@"inline", .inline_block, .list_item, .table, .inline_table, .table_row, .table_row_group, .table_header_group, .table_footer_group, .table_cell, .table_caption, .table_column, .table_column_group, .flex, .inline_flex, .grid, .inline_grid, .contents, .flow_root },
        .position => &.{ .static, .relative, .absolute, .fixed, .sticky },
        .float => &.{ .none, .left, .right },
        .clear => &.{ .none, .left, .right, .both },
        .box_sizing => &.{ .content_box, .border_box },
        .visibility => &.{ .visible, .hidden, .collapse },
        .pointer_events => &.{ .auto, .none },
        .overflow_x, .overflow_y => &.{ .visible, .hidden, .scroll, .auto, .clip },
        .z_index, .aspect_ratio => &.{.auto},
        .width, .height, .min_width, .min_height, .flex_basis => &.{ .auto, .min_content, .max_content, .fit_content },
        .max_width, .max_height => &.{ .none, .min_content, .max_content, .fit_content },
        .margin_top, .margin_right, .margin_bottom, .margin_left, .top, .right, .bottom, .left => &.{.auto},
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .outline_width => &.{ .thin, .medium, .thick },
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => &.{ .none, .hidden, .solid, .dashed, .dotted, .double, .groove, .ridge, .inset, .outset },
        .outline_style => &.{ .auto, .none, .solid, .dashed, .dotted, .double, .groove, .ridge, .inset, .outset },
        .background_repeat, .mask_repeat => &.{ .repeat, .repeat_x, .repeat_y, .no_repeat, .round, .space },
        .background_clip, .mask_clip => &.{ .border_box, .padding_box, .content_box, .text },
        .background_origin, .mask_origin => &.{ .border_box, .padding_box, .content_box },
        .mask_composite => &.{ .add, .subtract, .intersect, .exclude, .source_over, .source_in, .xor },
        .line_clamp => &.{.none},
        .text_decoration_style => &.{ .solid, .double, .dotted, .dashed, .wavy },
        .text_decoration_thickness => &.{ .auto, .from_font },
        .text_underline_offset => &.{.auto},
        .isolation => &.{ .auto, .isolate },
        .stroke_linecap => &.{ .butt, .round, .square },
        .stroke_linejoin => &.{ .miter, .round, .bevel },
        .fill_rule, .clip_rule => &.{ .nonzero, .evenodd },
        .text_anchor => &.{ .start, .middle, .end },
        .dominant_baseline => &.{ .auto, .middle, .central, .hanging, .alphabetic, .mathematical, .ideographic, .text_before_edge, .text_after_edge },
        .vector_effect => &.{ .none, .non_scaling_stroke },
        .font_size => &.{ .xx_small, .x_small, .small, .medium, .large, .x_large, .xx_large, .xxx_large, .smaller, .larger },
        .font_weight => &.{ .normal, .bold, .bolder, .lighter },
        .font_style => &.{ .normal, .italic, .oblique },
        .font_variant => &.{ .normal, .small_caps, .none },
        .line_height, .letter_spacing, .word_spacing, .row_gap, .column_gap => &.{.normal},
        .text_align => &.{ .left, .right, .center, .justify, .start, .end },
        .text_transform => &.{ .none, .uppercase, .lowercase, .capitalize },
        .white_space => &.{ .normal, .nowrap, .pre, .pre_wrap, .pre_line, .break_spaces, .wrap, .balance, .pretty, .stable },
        .overflow_wrap => &.{ .normal, .break_word, .anywhere },
        .word_break => &.{ .normal, .break_all, .keep_all, .break_word },
        .vertical_align => &.{ .baseline, .sub, .super, .top, .text_top, .middle, .bottom, .text_bottom },
        .list_style_type => &.{ .none, .disc, .circle, .square, .decimal, .decimal_leading_zero, .lower_alpha, .upper_alpha, .lower_latin, .upper_latin, .lower_roman, .upper_roman, .lower_greek, .disclosure_open, .disclosure_closed },
        .list_style_position => &.{ .inside, .outside },
        .table_layout => &.{ .auto, .fixed },
        .border_collapse => &.{ .separate, .collapse },
        .caption_side => &.{ .top, .bottom },
        .flex_direction => &.{ .row, .row_reverse, .column, .column_reverse },
        .flex_wrap => &.{ .nowrap, .wrap, .wrap_reverse },
        .justify_content, .align_content => &.{ .normal, .start, .end, .flex_start, .flex_end, .left, .right, .center, .space_between, .space_around, .space_evenly, .stretch, .baseline },
        .align_items, .justify_items => &.{ .normal, .start, .end, .flex_start, .flex_end, .self_start, .self_end, .left, .right, .center, .baseline, .stretch },
        .align_self, .justify_self => &.{ .auto, .normal, .start, .end, .flex_start, .flex_end, .self_start, .self_end, .left, .right, .center, .baseline, .stretch },
        .text_overflow => &.{ .clip, .ellipsis },
        .object_fit => &.{ .fill, .contain, .cover, .none, .scale_down },
        else => &.{},
    };
}

pub const LenRule = struct { neg: bool = false, pct: bool = true };

fn lengthRule(p: Prop) ?LenRule {
    return switch (p) {
        .margin_top, .margin_right, .margin_bottom, .margin_left, .top, .right, .bottom, .left => .{ .neg = true },
        .text_indent, .vertical_align, .background_position_x, .background_position_y, .mask_position_x, .mask_position_y => .{ .neg = true },
        .letter_spacing, .word_spacing => .{ .neg = true, .pct = false },
        .text_underline_offset => .{ .neg = true },
        .text_decoration_thickness => .{},
        .width, .height, .min_width, .min_height, .max_width, .max_height, .flex_basis => .{},
        .padding_top, .padding_right, .padding_bottom, .padding_left, .font_size, .line_height, .row_gap, .column_gap => .{},
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => .{},
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .border_spacing_x, .border_spacing_y, .outline_width => .{ .pct = false },
        .outline_offset => .{ .neg = true, .pct = false },
        else => null,
    };
}

/// Read a length, a percentage or a math function.
pub fn length(c: Context, r: *Reader, rule: LenRule) Allocator.Error!?Value {
    const start = r.i;
    const t = r.next() orelse return null;
    const v: ?Value = switch (t.kind) {
        .number => if (t.num == 0 or c.unitless) .{ .dim = .{ .v = @floatCast(t.num) } } else null,
        .percentage => if (rule.pct) .{ .dim = .{ .v = @floatCast(t.num), .unit = .pct } } else null,
        .dimension => if (values.unitOf(t.text)) |u| .{ .dim = .{ .v = @as(f32, @floatCast(t.num)) * u[1], .unit = u[0] } } else null,
        .function => if (values.isMathFunction(t.text))
            (if (try values.parseMath(c.arena, t.text, r.args(), 0)) |e| Value{ .expr = e } else null)
        else if (eq(t.text, "fit-content")) blk: {
            _ = r.args();
            break :blk Value{ .kw = .fit_content };
        } else null,
        else => null,
    };
    const ok = v != null and (rule.neg or v.? != .dim or v.?.dim.v >= 0);
    if (!ok) {
        r.i = start;
        return null;
    }
    return v;
}

fn keyword(r: *Reader, allowed: []const Kw) ?Kw {
    const t = r.peek() orelse return null;
    if (t.kind != .ident) return null;
    var text = t.text;
    if (std.ascii.startsWithIgnoreCase(text, "-webkit-") or std.ascii.startsWithIgnoreCase(text, "-moz-")) {
        text = text[std.mem.indexOfScalarPos(u8, text, 1, '-').? + 1 ..];
    }
    const k = Kw.of(text) orelse return null;
    if (std.mem.indexOfScalar(Kw, allowed, k) == null) return null;
    r.i += 1;
    return k;
}

fn numberValue(c: Context, r: *Reader) Allocator.Error!?f32 {
    const start = r.i;
    const t = r.next() orelse return null;
    if (t.kind == .number) return @floatCast(t.num);
    if (t.kind == .function and values.isMathFunction(t.text)) {
        if (try values.parseMath(c.arena, t.text, r.args(), 0)) |e| return values.evalNumber(e);
    }
    r.i = start;
    return null;
}

/// Read the value of one longhand, leaving anything after it in `r`.
fn longhand(c: Context, p: Prop, r: *Reader) Allocator.Error!?Value {
    switch (p) {
        .display => {
            // Two-value forms: `block flow-root`, `inline flex`.
            const first = r.peek() orelse return null;
            if (r.toks.len > 1 and first.kind == .ident) {
                var outer: Kw = .block;
                var inner: ?Kw = null;
                while (r.next()) |t| {
                    if (t.kind != .ident) return null;
                    if (eq(t.text, "flow")) continue;
                    const k = Kw.of(t.text) orelse return null;
                    switch (k) {
                        .block, .@"inline" => outer = k,
                        .flex, .grid, .table, .flow_root, .list_item => inner = k,
                        else => return null,
                    }
                }
                if (outer == .block) return .{ .kw = inner orelse .block };
                return .{ .kw = switch (inner orelse .@"inline") {
                    .flex => .inline_flex,
                    .grid => .inline_grid,
                    .table => .inline_table,
                    .flow_root => .inline_block,
                    else => .@"inline",
                } };
            }
            if (first.isIdent("-ms-flexbox")) return null;
            // Used today only to hold a clamped block of lines.
            if (first.isIdent("-webkit-box")) {
                r.i += 1;
                return .{ .kw = .flow_root };
            }
        },
        .color, .background_color, .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .text_decoration_color => {
            return .{ .color = values.parseColor(r, c.dark, 0) orelse return null };
        },
        .outline_color => {
            if (keyword(r, &.{.auto})) |k| return .{ .kw = k };
            // The colour of the ring the browser itself draws.
            if (r.peek()) |t| if (t.isIdent("-webkit-focus-ring-color")) {
                r.i += 1;
                return .{ .kw = .auto };
            };
            return .{ .color = values.parseColor(r, c.dark, 0) orelse return null };
        },
        .accent_color => {
            if (keyword(r, &.{.auto})) |k| return .{ .kw = k };
            return .{ .color = values.parseColor(r, c.dark, 0) orelse return null };
        },
        .appearance => {
            const t = r.next() orelse return null;
            if (t.kind != .ident) return null;
            if (eq(t.text, "none")) return .{ .kw = .none };
            // The rest name the control an element is anyway (CSS UI 4, `<compat-auto>`).
            for ([_][]const u8{ "auto", "base-select", "searchfield", "textarea", "checkbox", "radio", "menulist", "listbox", "meter", "progress-bar", "button", "textfield", "menulist-button", "push-button", "square-button", "slider-horizontal" }) |x| if (eq(t.text, x)) return .{ .kw = .auto };
            return null;
        },
        .font_family => return families(c, r),
        .font_weight => {
            if (keyword(r, keywords(p))) |k| return .{ .kw = k };
            const n = try numberValue(c, r) orelse return null;
            return if (n >= 1 and n <= 1000) .{ .num = n } else null;
        },
        .font_style => {
            const k = keyword(r, keywords(p)) orelse return null;
            // `oblique 14deg`: the angle is accepted and not used.
            if (r.peek()) |t| if (k == .oblique and t.kind == .dimension) {
                r.i += 1;
            };
            return .{ .kw = k };
        },
        .opacity, .flex_grow, .flex_shrink => {
            if (r.peek()) |t| if (t.kind == .percentage and p == .opacity) {
                r.i += 1;
                return .{ .num = @floatCast(t.num / 100) };
            };
            const n = try numberValue(c, r) orelse return null;
            return if (n >= 0 or p == .opacity) .{ .num = n } else null;
        },
        .z_index, .order => {
            if (keyword(r, keywords(p))) |k| return .{ .kw = k };
            return .{ .num = try numberValue(c, r) orelse return null };
        },
        .line_height => {
            if (keyword(r, keywords(p))) |k| return .{ .kw = k };
            if (r.peek()) |t| if (t.kind == .number) {
                r.i += 1;
                return if (t.num >= 0) .{ .num = @floatCast(t.num) } else null;
            };
            const v = try length(c, r, .{}) orelse return null;
            // A calc() of plain numbers is a factor, as a plain number is.
            if (v == .expr) if (values.numberOf(v.expr)) |n| return if (n >= 0) .{ .num = n } else null;
            return v;
        },
        .aspect_ratio => {
            const auto = keyword(r, &.{.auto}) != null;
            const w = try numberValue(c, r) orelse return if (auto) .{ .kw = .auto } else null;
            const h = if (r.eatDelim('/')) try numberValue(c, r) orelse return null else 1;
            _ = keyword(r, &.{.auto});
            return if (w > 0 and h > 0) .{ .num = w / h } else .{ .kw = .auto };
        },
        .text_decoration_line => {
            if (keyword(r, &.{.none}) != null) return .{ .decoration = 0 };
            var bits: u8 = 0;
            while (keyword(r, &.{ .underline, .overline, .line_through })) |k| bits |= switch (k) {
                .underline => decoration.underline,
                .overline => decoration.overline,
                else => decoration.line_through,
            };
            return if (bits != 0) .{ .decoration = bits } else null;
        },
        .background_image, .mask_image => return listed(c, p, r),
        .background_repeat, .background_size, .background_clip, .background_origin => return listed(c, p, r),
        .mask_repeat, .mask_size, .mask_clip, .mask_origin, .mask_composite => return listed(c, p, r),
        .list_style_image => return .{ .image = try image(c, r) orelse return null },
        .content => return content(c, r),
        .box_shadow, .text_shadow => return shadows(c, r, p == .text_shadow),
        .translate => return .{ .ops = try effects.moveProperty(c, r) orelse return null },
        .rotate => return .{ .ops = try effects.rotateProperty(c, r) orelse return null },
        .scale => return .{ .ops = try effects.scaleProperty(c, r) orelse return null },
        .transform => return .{ .ops = try effects.transform(c, r) orelse return null },
        .transform_origin, .object_position => {
            const v = try position(c, r) orelse return null;
            // The depth is of no use in two dimensions.
            if (!r.done()) _ = try length(c, r, .{ .neg = true });
            var out: [2]values.Length = undefined;
            for (&out, v) |*o, x| o.* = switch (x) {
                .dim => |d| values.dimToLength(d, c.lengths),
                .expr => |e| values.evalLength(e, c.lengths),
                else => return null,
            };
            return .{ .place = out };
        },
        .filter, .backdrop_filter => return .{ .filters = try effects.filters(c, r) orelse return null },
        .mix_blend_mode => {
            const t = r.next() orelse return null;
            return if (t.kind == .ident) .{ .blend = effects.Blend.of(t.text) orelse return null } else null;
        },
        .marker_start, .marker_mid, .marker_end => {
            const v = try paint(c, r) orelse return null;
            return if (v == .color) null else .{ .paint = v };
        },
        .paint_order => {
            // Only which of fill and stroke comes first matters here.
            var first: ?f32 = null;
            while (r.next()) |t| {
                if (t.isIdent("normal") or t.isIdent("fill")) first = first orelse 0 else if (t.isIdent("stroke")) first = first orelse 1 else if (!t.isIdent("markers")) return null;
            }
            return .{ .num = first orelse 0 };
        },
        .fill, .stroke => return .{ .paint = try paint(c, r) orelse return null },
        .stop_color => return .{ .color = values.parseColor(r, c.dark, 0) orelse return null },
        .stroke_width, .stroke_dashoffset => {
            var free = c;
            free.unitless = true;
            return length(free, r, .{ .neg = p == .stroke_dashoffset });
        },
        .stroke_dasharray => {
            if (keyword(r, &.{.none}) != null) return .{ .dims = &.{} };
            var free = c;
            free.unitless = true;
            var out: std.ArrayList(values.Dim) = .empty;
            while (!r.done()) {
                if (out.items.len >= 32) return null;
                const v = try length(free, r, .{}) orelse return null;
                try out.append(c.arena, if (v == .dim) v.dim else return null);
                _ = r.eat(.comma);
            }
            return .{ .dims = out.items };
        },
        .stroke_miterlimit => {
            const n = try numberValue(c, r) orelse return null;
            return if (n >= 1) .{ .num = n } else null;
        },
        .fill_opacity, .stroke_opacity, .stop_opacity => {
            if (r.peek()) |t| if (t.kind == .percentage) {
                r.i += 1;
                return .{ .num = @floatCast(t.num / 100) };
            };
            return .{ .num = try numberValue(c, r) orelse return null };
        },
        .line_clamp => {
            if (keyword(r, &.{.none})) |k| return .{ .kw = k };
            const n = try numberValue(c, r) orelse return null;
            return if (n >= 1) .{ .num = n } else null;
        },
        .counter_reset, .counter_increment => {
            var ops: std.ArrayList(CounterOp) = .empty;
            if (keyword(r, &.{.none}) != null) return .{ .counters = &.{} };
            while (r.peek()) |t| {
                if (t.kind != .ident or ops.items.len >= 16) return null;
                r.i += 1;
                var v: i32 = if (p == .counter_reset) 0 else 1;
                if (r.peek()) |n| if (n.kind == .number and n.is_int) {
                    r.i += 1;
                    v = @intFromFloat(std.math.clamp(n.num, -1e6, 1e6));
                };
                try ops.append(c.arena, .{ .name = t.text, .value = v });
            }
            return .{ .counters = ops.items };
        },
        .quotes => {
            if (keyword(r, &.{ .none, .auto })) |k| return .{ .kw = k };
            var q: std.ArrayList([]const u8) = .empty;
            while (r.peek()) |t| {
                if (t.kind != .string or q.items.len >= 8) return null;
                r.i += 1;
                try q.append(c.arena, t.text);
            }
            return if (q.items.len >= 2 and q.items.len % 2 == 0) .{ .quotes = q.items } else null;
        },
        .list_style_type => {
            if (keyword(r, keywords(p))) |k| return .{ .kw = k };
            const t = r.next() orelse return null;
            if (t.kind == .string) return .{ .string = t.text };
            // A counter style this engine does not know counts in decimals.
            return if (t.kind == .ident) .{ .kw = .decimal } else null;
        },
        .grid_template_columns, .grid_template_rows, .grid_auto_rows, .grid_auto_columns => {
            if (keyword(r, &.{.none}) != null) return .{ .tracks = &.{} };
            return .{ .tracks = try trackList(c, r, 0) orelse return null };
        },
        .grid_template_areas => return areas(c, r),
        .grid_auto_flow => {
            const k = keyword(r, &.{ .row, .column, .dense }) orelse return null;
            _ = keyword(r, &.{.dense});
            return .{ .kw = if (k == .dense) .row else k };
        },
        .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => return .{ .line = gridLine(r) orelse return null },
        .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius => {
            const v = try length(c, r, .{}) orelse return null;
            _ = try length(c, r, .{});
            return v;
        },
        .justify_content, .align_content, .align_items, .align_self, .justify_items, .justify_self => {
            if (r.peek()) |t| if (t.isIdent("safe") or t.isIdent("unsafe") or t.isIdent("first") or t.isIdent("last")) {
                r.i += 1;
            };
        },
        else => {},
    }
    if (keyword(r, keywords(p))) |k| return .{ .kw = k };
    if (lengthRule(p)) |rule| return length(c, r, rule);
    return null;
}

fn paint(c: Context, r: *Reader) Allocator.Error!?Paint {
    const t = r.peek() orelse return null;
    if (t.isIdent("none")) {
        r.i += 1;
        return .none;
    }
    if (t.isIdent("context-fill") or t.isIdent("context-stroke")) {
        r.i += 1;
        return if (t.isIdent("context-fill")) .context_fill else .context_stroke;
    }
    const at = r.i;
    const found = if (t.kind == .url or t.isFunction("url")) try image(c, r) else null;
    if (found == null) r.i = at;
    const url = switch (found orelse Image{ .none = {} }) {
        .url => |u| u,
        else => return .{ .color = values.parseColor(r, c.dark, 0) orelse return null },
    };
    const hash = std.mem.indexOfScalar(u8, url, '#') orelse return null;
    const other = try c.arena.create(Paint);
    other.* = if (r.done()) .none else try paint(c, r) orelse return null;
    if (other.* == .server) return null;
    return .{ .server = .{ .id = url[hash + 1 ..], .fallback = other } };
}

/// A comma-separated value with one entry for each layer. A single entry stands alone.
fn listed(c: Context, p: Prop, r: *Reader) Allocator.Error!?Value {
    var out: std.ArrayList(Value) = .empty;
    while (r.untilComma()) |piece| {
        if (out.items.len >= limits.max_layers) return null;
        var one: Reader = .{ .toks = piece };
        try out.append(c.arena, try layerValue(c, p, &one) orelse return null);
        if (!one.done()) return null;
    }
    return switch (out.items.len) {
        0 => null,
        1 => out.items[0],
        else => .{ .list = out.items },
    };
}

fn layerValue(c: Context, p: Prop, r: *Reader) Allocator.Error!?Value {
    switch (p) {
        .background_image, .mask_image => return .{ .image = try image(c, r) orelse return null },
        .background_size, .mask_size => {
            if (keyword(r, &.{ .cover, .contain })) |k| return .{ .kw = k };
            const auto: Value = .{ .kw = .auto };
            const w = if (keyword(r, &.{.auto}) != null) auto else try length(c, r, .{}) orelse return null;
            const h = if (keyword(r, &.{.auto}) != null) auto else try length(c, r, .{}) orelse auto;
            if (w == .kw and h == .kw) return auto;
            return .{ .place = .{ sizeOf(c, w), sizeOf(c, h) } };
        },
        .background_repeat, .mask_repeat => {
            const x = keyword(r, keywords(p)) orelse return null;
            const y = keyword(r, keywords(p)) orelse return .{ .kw = x };
            const across = x != .no_repeat;
            const down = y != .no_repeat;
            return .{ .kw = if (across and down) .repeat else if (across) .repeat_x else if (down) .repeat_y else .no_repeat };
        },
        else => return .{ .kw = keyword(r, keywords(p)) orelse return null },
    }
}

fn sizeOf(c: Context, v: Value) values.Length {
    return switch (v) {
        .dim => |d| values.dimToLength(d, c.lengths),
        .expr => |e| values.evalLength(e, c.lengths),
        else => .auto,
    };
}

fn families(c: Context, r: *Reader) Allocator.Error!?Value {
    var out: std.ArrayList([]const u8) = .empty;
    while (r.untilComma()) |piece| {
        if (out.items.len >= 32) break;
        var p: Reader = .{ .toks = piece };
        const t = p.next() orelse return null;
        if (t.kind == .string) {
            if (!p.done()) return null;
            try out.append(c.arena, try std.ascii.allocLowerString(c.arena, t.text));
            continue;
        }
        if (t.kind != .ident) return null;
        var name: std.ArrayList(u8) = .empty;
        try name.appendSlice(c.arena, t.text);
        while (p.next()) |n| {
            if (n.kind != .ident) return null;
            try name.append(c.arena, ' ');
            try name.appendSlice(c.arena, n.text);
        }
        for (name.items) |*x| x.* = std.ascii.toLower(x.*);
        try out.append(c.arena, name.items);
    }
    return if (out.items.len > 0) .{ .families = out.items } else null;
}

fn image(c: Context, r: *Reader) Allocator.Error!?Image {
    const t = r.peek() orelse return null;
    switch (t.kind) {
        .ident => {
            if (!eq(t.text, "none")) return null;
            r.i += 1;
            return .none;
        },
        .url => {
            r.i += 1;
            return .{ .url = t.text };
        },
        .function => {
            r.i += 1;
            const args = r.args();
            if (eq(t.text, "url") or eq(t.text, "src")) {
                var in: Reader = .{ .toks = args };
                const s = in.next() orelse return null;
                return if (s.kind == .string) .{ .url = s.text } else null;
            }
            if (std.ascii.endsWithIgnoreCase(t.text, "image-set")) {
                // The first candidate; it is the lowest density and always enough here.
                var in: Reader = .{ .toks = args };
                var first: Reader = .{ .toks = in.untilComma() orelse return null };
                const s = first.peek() orelse return null;
                return if (s.kind == .string) .{ .url = s.text } else image(c, &first);
            }
            if (std.ascii.endsWithIgnoreCase(t.text, "gradient")) return .{ .gradient = try effects.gradient(c, t.text, args) orelse return null };
            return null;
        },
        else => return null,
    }
}

fn content(c: Context, r: *Reader) Allocator.Error!?Value {
    if (keyword(r, &.{ .none, .normal })) |k| return .{ .kw = k };
    var out: std.ArrayList(ContentItem) = .empty;
    while (r.next()) |t| {
        if (out.items.len >= 32) return null;
        switch (t.kind) {
            .string => try out.append(c.arena, .{ .text = t.text }),
            .url => try out.append(c.arena, .{ .url = t.text }),
            .ident => if (eq(t.text, "open-quote")) {
                try out.append(c.arena, .open_quote);
            } else if (eq(t.text, "close-quote")) {
                try out.append(c.arena, .close_quote);
            } else if (!eq(t.text, "no-open-quote") and !eq(t.text, "no-close-quote")) return null,
            .function => {
                var in: Reader = .{ .toks = r.args() };
                const n = in.next() orelse return null;
                if (eq(t.text, "attr") and n.kind == .ident) {
                    try out.append(c.arena, .{ .attr = try std.ascii.allocLowerString(c.arena, n.text) });
                } else if ((eq(t.text, "counter") or eq(t.text, "counters")) and n.kind == .ident) {
                    const all = eq(t.text, "counters");
                    var sep: []const u8 = "";
                    if (all) {
                        if (!in.eat(.comma)) return null;
                        const s = in.next() orelse return null;
                        if (s.kind != .string) return null;
                        sep = s.text;
                    }
                    var style: Kw = .decimal;
                    if (in.eat(.comma)) style = keyword(&in, keywords(.list_style_type)) orelse .decimal;
                    try out.append(c.arena, .{ .counter = .{ .name = n.text, .style = style, .all = all, .sep = sep } });
                } else if (eq(t.text, "url") and n.kind == .string) {
                    try out.append(c.arena, .{ .url = n.text });
                } else return null;
            },
            // `content: "x" / "alternative text"`.
            .delim => if (t.isDelim('/')) {
                r.i = r.toks.len;
            } else return null,
            else => return null,
        }
    }
    return .{ .content = out.items };
}

fn shadows(c: Context, r: *Reader, of_text: bool) Allocator.Error!?Value {
    if (keyword(r, &.{.none}) != null) return .{ .shadows = &.{} };
    var out: std.ArrayList(Shadow) = .empty;
    while (r.untilComma()) |piece| {
        if (out.items.len >= 8) return null;
        var p: Reader = .{ .toks = piece };
        var d: [4]values.Dim = @splat(.{ .v = 0 });
        var n: usize = 0;
        var s: Shadow = undefined;
        s.color = .current;
        s.inset = false;
        while (p.peek()) |t| {
            if (t.isIdent("inset") and !of_text) {
                s.inset = true;
                p.i += 1;
            } else if (n < 4) {
                if (try length(c, &p, .{ .neg = true, .pct = false })) |v| {
                    d[n] = if (v == .dim) v.dim else .{ .v = values.evalLength(v.expr, c.lengths).resolve(0) };
                    n += 1;
                } else s.color = values.parseColor(&p, c.dark, 0) orelse return null;
            } else s.color = values.parseColor(&p, c.dark, 0) orelse return null;
        }
        if (n < 2 or d[2].v < 0) return null;
        s.x = d[0];
        s.y = d[1];
        s.blur = d[2];
        s.spread = d[3];
        try out.append(c.arena, s);
    }
    return .{ .shadows = out.items };
}

fn trackSize(c: Context, r: *Reader) Allocator.Error!?Track.Size {
    const t = r.peek() orelse return null;
    if (t.kind == .dimension and eq(t.text, "fr")) {
        r.i += 1;
        return if (t.num >= 0) .{ .fr = @floatCast(t.num) } else null;
    }
    if (keyword(r, &.{ .auto, .min_content, .max_content })) |k| return switch (k) {
        .min_content => .min_content,
        .max_content => .max_content,
        else => .auto,
    };
    return switch (try length(c, r, .{}) orelse return null) {
        .dim => |d| .{ .len = d },
        .expr => |e| .{ .expr = e },
        else => .auto,
    };
}

fn trackList(c: Context, r: *Reader, depth: usize) Allocator.Error!?[]const Track {
    var out: std.ArrayList(Track) = .empty;
    while (r.peek()) |t| {
        if (t.kind == .open_square) {
            // Line names are skipped; placement by name works through areas.
            r.i += 1;
            _ = r.args();
            continue;
        }
        if (out.items.len >= limits.max_tracks) return null;
        if (t.kind == .function and eq(t.text, "repeat")) {
            if (depth > 0) return null;
            r.i += 1;
            var in: Reader = .{ .toks = r.args() };
            const n = in.next() orelse return null;
            if (!in.eat(.comma)) return null;
            const inner = try trackList(c, &in, depth + 1) orelse return null;
            if (n.kind == .number and n.num >= 1) {
                const count: usize = @intFromFloat(@min(n.num, limits.max_tracks));
                for (0..count) |_| for (inner) |x| {
                    if (out.items.len < limits.max_tracks) try out.append(c.arena, x);
                };
            } else if (n.isIdent("auto-fill") or n.isIdent("auto-fit")) {
                for (inner) |x| {
                    var y = x;
                    y.repeat_auto = true;
                    try out.append(c.arena, y);
                }
            } else return null;
            continue;
        }
        if (t.kind == .function and eq(t.text, "minmax")) {
            r.i += 1;
            var in: Reader = .{ .toks = r.args() };
            const lo = try trackSize(c, &in) orelse return null;
            if (!in.eat(.comma)) return null;
            const hi = try trackSize(c, &in) orelse return null;
            try out.append(c.arena, .{ .min = lo, .max = hi });
            continue;
        }
        if (t.isDelim('/')) break;
        const s = try trackSize(c, r) orelse return null;
        try out.append(c.arena, .{ .min = if (s == .fr) .auto else s, .max = s });
    }
    return if (out.items.len > 0) out.items else null;
}

fn areas(c: Context, r: *Reader) Allocator.Error!?Value {
    if (keyword(r, &.{.none}) != null) return .{ .areas = .{ .cols = 0, .cells = &.{} } };
    var cells: std.ArrayList([]const u8) = .empty;
    var cols: usize = 0;
    while (r.peek()) |t| {
        if (t.kind != .string) break;
        r.i += 1;
        var it = std.mem.tokenizeAny(u8, t.text, " \t\n");
        var n: usize = 0;
        while (it.next()) |name| : (n += 1) try cells.append(c.arena, name);
        if (cols == 0) cols = n;
        if (n != cols or n == 0 or cells.items.len > limits.max_tracks * limits.max_tracks) return null;
    }
    return if (cols > 0) .{ .areas = .{ .cols = cols, .cells = cells.items } } else null;
}

fn gridLine(r: *Reader) ?Line {
    const t = r.next() orelse return null;
    if (t.isIdent("auto")) return .auto;
    if (t.isIdent("span")) {
        const n = r.next() orelse return null;
        return if (n.kind == .number and n.num >= 1) .{ .span = @intFromFloat(@min(n.num, limits.max_tracks)) } else .{ .span = 1 };
    }
    if (t.kind == .number and t.is_int and t.num != 0) return .{ .line = @intFromFloat(std.math.clamp(t.num, -1000, 1000)) };
    return if (t.kind == .ident) .{ .name = t.text } else null;
}

// ---- shorthands ----------------------------------------------------------------------------------------

/// Set one to four values around a box, the missing ones copied from the opposite side.
fn four(o: *Out, props: [4]Prop, toks: []const Token) Allocator.Error!bool {
    if (globalOf(toks)) |g| {
        for (props) |p| try o.put(p, .{ .global = g });
        return true;
    }
    var r: Reader = .{ .toks = toks };
    var v: [4]Value = undefined;
    var n: usize = 0;
    while (!r.done()) : (n += 1) {
        if (n == 4) return false;
        v[n] = try longhand(o.c, props[n], &r) orelse return false;
    }
    if (n == 0) return false;
    if (n < 2) v[1] = v[0];
    if (n < 3) v[2] = v[0];
    if (n < 4) v[3] = v[1];
    for (props, v) |p, x| try o.put(p, x);
    return true;
}

fn two(o: *Out, a: Prop, b: Prop, toks: []const Token) Allocator.Error!bool {
    if (globalOf(toks)) |g| {
        try o.put(a, .{ .global = g });
        try o.put(b, .{ .global = g });
        return true;
    }
    var r: Reader = .{ .toks = toks };
    const x = try longhand(o.c, a, &r) orelse return false;
    const y = if (r.done()) x else try longhand(o.c, b, &r) orelse return false;
    if (!r.done()) return false;
    try o.put(a, x);
    try o.put(b, y);
    return true;
}

/// `border`-style shorthands: width, style and colour in any order, on the sides given.
fn borderSides(o: *Out, toks: []const Token, which: []const usize) Allocator.Error!bool {
    if (globalOf(toks)) |g| {
        for (which) |i| for ([_]Prop{ sides.width[i], sides.style[i], sides.color[i] }) |p| try o.put(p, .{ .global = g });
        return true;
    }
    var r: Reader = .{ .toks = toks };
    var w: ?Value = null;
    var s: ?Value = null;
    var c: ?Value = null;
    while (!r.done()) {
        if (w == null) if (try longhand(o.c, .border_top_width, &r)) |v| {
            w = v;
            continue;
        };
        if (s == null) if (keyword(&r, keywords(.border_top_style))) |k| {
            s = .{ .kw = k };
            continue;
        };
        if (c == null) if (values.parseColor(&r, o.c.dark, 0)) |v| {
            c = .{ .color = v };
            continue;
        };
        return false;
    }
    for (which) |i| {
        try o.put(sides.width[i], w orelse .{ .kw = .medium });
        try o.put(sides.style[i], s orelse .{ .kw = .none });
        try o.put(sides.color[i], c orelse .{ .color = .current });
    }
    return true;
}

fn resetTo(o: *Out, props: []const Prop, g: Global) Allocator.Error!bool {
    for (props) |p| try o.put(p, .{ .global = g });
    return true;
}

const Short = enum { margin, padding, inset, border, @"border-width", @"border-style", @"border-color", @"border-radius", @"border-top", @"border-right", @"border-bottom", @"border-left", @"border-inline", @"border-block", @"border-inline-width", @"border-inline-style", @"border-inline-color", @"border-block-width", @"border-block-style", @"border-block-color", @"border-inline-start", @"border-inline-end", @"border-block-start", @"border-block-end", @"margin-inline", @"margin-block", @"padding-inline", @"padding-block", @"inset-inline", @"inset-block", @"border-spacing", overflow, background, @"background-position", @"mask-position", @"-webkit-mask-position", font, @"list-style", @"text-decoration", flex, @"flex-flow", gap, @"grid-gap", @"place-items", @"place-content", @"place-self", @"grid-template", grid, @"grid-area", @"grid-row", @"grid-column", clip, @"clip-path", mask, @"-webkit-mask", marker, outline, all, @"white-space-collapse" };

fn shorthand(o: *Out, name: []const u8, toks: []const Token) Allocator.Error!bool {
    const s = std.meta.stringToEnum(Short, name) orelse return false;
    var r: Reader = .{ .toks = toks };
    const g = globalOf(toks);
    switch (s) {
        .margin => return four(o, sides.margin, toks),
        .padding => return four(o, sides.padding, toks),
        .inset => return four(o, sides.inset, toks),
        .@"border-width" => return four(o, sides.width, toks),
        .@"border-style" => return four(o, sides.style, toks),
        .@"border-color" => return four(o, sides.color, toks),
        .@"border-radius" => {
            // Elliptical corners take the horizontal radius for both axes.
            const slash = for (toks, 0..) |t, i| {
                if (t.isDelim('/')) break i;
            } else toks.len;
            if (g != null) return four(o, sides.radius, toks);
            var v: [4]Value = undefined;
            var n: usize = 0;
            r.toks = toks[0..slash];
            while (!r.done()) : (n += 1) {
                if (n == 4) return false;
                v[n] = try length(o.c, &r, .{}) orelse return false;
            }
            if (n == 0) return false;
            if (n < 2) v[1] = v[0];
            if (n < 3) v[2] = v[0];
            if (n < 4) v[3] = v[1];
            for (sides.radius, v) |p, x| try o.put(p, x);
            return true;
        },
        .border => return borderSides(o, toks, &.{ 0, 1, 2, 3 }),
        .@"border-top", .@"border-block-start" => return borderSides(o, toks, &.{0}),
        .@"border-right", .@"border-inline-end" => return borderSides(o, toks, &.{1}),
        .@"border-bottom", .@"border-block-end" => return borderSides(o, toks, &.{2}),
        .@"border-left", .@"border-inline-start" => return borderSides(o, toks, &.{3}),
        .@"border-inline" => return borderSides(o, toks, &.{ 1, 3 }),
        .@"border-block" => return borderSides(o, toks, &.{ 0, 2 }),
        .@"border-inline-width" => return two(o, .border_left_width, .border_right_width, toks),
        .@"border-inline-style" => return two(o, .border_left_style, .border_right_style, toks),
        .@"border-inline-color" => return two(o, .border_left_color, .border_right_color, toks),
        .@"border-block-width" => return two(o, .border_top_width, .border_bottom_width, toks),
        .@"border-block-style" => return two(o, .border_top_style, .border_bottom_style, toks),
        .@"border-block-color" => return two(o, .border_top_color, .border_bottom_color, toks),
        .@"margin-inline" => return two(o, .margin_left, .margin_right, toks),
        .@"margin-block" => return two(o, .margin_top, .margin_bottom, toks),
        .@"padding-inline" => return two(o, .padding_left, .padding_right, toks),
        .@"padding-block" => return two(o, .padding_top, .padding_bottom, toks),
        .@"inset-inline" => return two(o, .left, .right, toks),
        .@"inset-block" => return two(o, .top, .bottom, toks),
        .@"border-spacing" => return two(o, .border_spacing_x, .border_spacing_y, toks),
        .overflow => return two(o, .overflow_x, .overflow_y, toks),
        .gap, .@"grid-gap" => return two(o, .row_gap, .column_gap, toks),
        .@"place-items" => return two(o, .align_items, .justify_items, toks),
        .@"place-content" => return two(o, .align_content, .justify_content, toks),
        .@"place-self" => return two(o, .align_self, .justify_self, toks),
        .background => return background(o, toks, false),
        .@"background-position", .@"mask-position", .@"-webkit-mask-position" => {
            const to: [2]Prop = if (s == .@"background-position") .{ .background_position_x, .background_position_y } else .{ .mask_position_x, .mask_position_y };
            if (g) |x| return resetTo(o, &to, x);
            var axes: [2]std.ArrayList(Value) = .{ .empty, .empty };
            while (r.untilComma()) |piece| {
                if (axes[0].items.len >= limits.max_layers) return false;
                var in: Reader = .{ .toks = piece };
                const p = try position(o.c, &in) orelse return false;
                if (!in.done()) return false;
                for (&axes, p) |*l, v| try l.append(o.c.arena, v);
            }
            if (axes[0].items.len == 0) return false;
            for (to, axes) |p, l| try o.put(p, if (l.items.len == 1) l.items[0] else .{ .list = l.items });
            return true;
        },
        .font => return font(o, toks),
        .@"list-style" => {
            if (g) |x| return resetTo(o, &.{ .list_style_type, .list_style_position, .list_style_image }, x);
            var kind: ?Value = null;
            var pos: ?Kw = null;
            var img: Image = .none;
            while (r.peek()) |t| {
                if (pos == null) if (keyword(&r, &.{ .inside, .outside })) |k| {
                    pos = k;
                    continue;
                };
                if (t.kind == .url or t.kind == .function) {
                    img = try image(o.c, &r) orelse return false;
                    continue;
                }
                if (kind != null) {
                    // `none none`: one for the type, one for the image.
                    if (!t.isIdent("none")) return false;
                    r.i += 1;
                    continue;
                }
                kind = try longhand(o.c, .list_style_type, &r) orelse return false;
            }
            try o.put(.list_style_type, kind orelse .{ .kw = .disc });
            try o.put(.list_style_position, .{ .kw = pos orelse .outside });
            try o.put(.list_style_image, .{ .image = img });
            return true;
        },
        .@"text-decoration" => {
            if (g) |x| return resetTo(o, &.{ .text_decoration_line, .text_decoration_color, .text_decoration_style, .text_decoration_thickness }, x);
            var line: ?Value = null;
            var kind: Kw = .solid;
            var thick: Value = .{ .kw = .auto };
            var color: values.ColorValue = .current;
            while (r.peek()) |t| {
                if (line == null) if (try longhand(o.c, .text_decoration_line, &r)) |v| {
                    line = v;
                    continue;
                };
                if (keyword(&r, keywords(.text_decoration_style))) |k| {
                    kind = k;
                    continue;
                }
                if (try longhand(o.c, .text_decoration_thickness, &r)) |v| {
                    thick = v;
                    continue;
                }
                if (t.kind == .number) return false;
                color = values.parseColor(&r, o.c.dark, 0) orelse return false;
            }
            try o.put(.text_decoration_line, line orelse .{ .decoration = 0 });
            try o.put(.text_decoration_color, .{ .color = color });
            try o.put(.text_decoration_style, .{ .kw = kind });
            try o.put(.text_decoration_thickness, thick);
            return true;
        },
        .flex => {
            if (g) |x| return resetTo(o, &.{ .flex_grow, .flex_shrink, .flex_basis }, x);
            var grow: f32 = 1;
            var shrink: f32 = 1;
            var basis: Value = .{ .dim = .{ .v = 0 } };
            if (keyword(&r, &.{.none}) != null) {
                grow = 0;
                shrink = 0;
                basis = .{ .kw = .auto };
            } else if (toks.len == 1 and toks[0].isIdent("auto")) {
                r.i = 1;
                basis = .{ .kw = .auto };
            } else {
                var have_grow = false;
                var have_basis = false;
                while (!r.done()) {
                    if (!have_grow) if (try numberValue(o.c, &r)) |n| {
                        if (n < 0) return false;
                        grow = n;
                        have_grow = true;
                        if (try numberValue(o.c, &r)) |m| {
                            if (m < 0) return false;
                            shrink = m;
                        }
                        continue;
                    };
                    if (have_basis) return false;
                    if (r.peek()) |t| if (t.isIdent("content")) {
                        r.i += 1;
                        basis = .{ .kw = .auto };
                        have_basis = true;
                        continue;
                    };
                    basis = try longhand(o.c, .flex_basis, &r) orelse return false;
                    have_basis = true;
                }
            }
            if (!r.done()) return false;
            try o.put(.flex_grow, .{ .num = grow });
            try o.put(.flex_shrink, .{ .num = shrink });
            try o.put(.flex_basis, basis);
            return true;
        },
        .@"flex-flow" => {
            if (g) |x| return resetTo(o, &.{ .flex_direction, .flex_wrap }, x);
            var d: Kw = .row;
            var w: Kw = .nowrap;
            while (!r.done()) {
                if (keyword(&r, keywords(.flex_direction))) |k| d = k else if (keyword(&r, keywords(.flex_wrap))) |k| w = k else return false;
            }
            try o.put(.flex_direction, .{ .kw = d });
            try o.put(.flex_wrap, .{ .kw = w });
            return true;
        },
        .@"grid-template", .grid => return gridTemplate(o, toks),
        .@"grid-area", .@"grid-row", .@"grid-column" => {
            var parts: [4]?Line = .{ null, null, null, null };
            var n: usize = 0;
            while (!r.done()) {
                if (n == 4) return false;
                parts[n] = gridLine(&r) orelse return false;
                n += 1;
                if (!r.done() and !r.eatDelim('/')) return false;
            }
            if (n == 0) return false;
            const follow = struct {
                fn f(x: Line) Line {
                    return if (x == .name) x else .auto;
                }
            }.f;
            if (s == .@"grid-area") {
                const row = parts[0].?;
                const col = parts[1] orelse follow(row);
                try o.put(.grid_row_start, .{ .line = row });
                try o.put(.grid_column_start, .{ .line = col });
                try o.put(.grid_row_end, .{ .line = parts[2] orelse follow(row) });
                try o.put(.grid_column_end, .{ .line = parts[3] orelse follow(col) });
                return true;
            }
            if (n > 2) return false;
            try o.put(if (s == .@"grid-row") .grid_row_start else .grid_column_start, .{ .line = parts[0].? });
            try o.put(if (s == .@"grid-row") .grid_row_end else .grid_column_end, .{ .line = parts[1] orelse follow(parts[0].?) });
            return true;
        },
        .clip => {
            // Only an empty rectangle, the old way to hide text from sight.
            const hides = clipsAway(toks);
            if (!hides and g == null and !(toks.len == 1 and toks[0].isIdent("auto"))) return false;
            try o.put(.clip_hidden, .{ .num = if (hides) 1 else 0 });
            return true;
        },
        .@"clip-path" => {
            if (g) |x| return resetTo(o, &.{ .clip_hidden, .clip_path }, x);
            const hides = clipsAway(toks);
            const none = toks.len == 1 and toks[0].isIdent("none");
            var found: ?effects.Shape = null;
            if (!hides and !none) {
                found = try effects.shape(o.c, &r) orelse return false;
                if (!r.done()) return false;
            }
            try o.put(.clip_hidden, .{ .num = if (hides) 1 else 0 });
            try o.put(.clip_path, .{ .shape = found });
            return true;
        },
        .marker => {
            for ([_]Prop{ .marker_start, .marker_mid, .marker_end }) |p| {
                r.i = 0;
                try o.put(p, if (g) |x| .{ .global = x } else try longhand(o.c, p, &r) orelse return false);
            }
            return g != null or r.done();
        },
        .mask, .@"-webkit-mask" => return background(o, toks, true),
        .outline => {
            const parts = [_]Prop{ .outline_width, .outline_style, .outline_color };
            if (g) |x| return resetTo(o, &parts, x);
            var found: [parts.len]?Value = @splat(null);
            read: while (!r.done()) {
                // `auto` alone means the style, so the colour is asked last.
                for (parts, &found) |p, *f| if (f.* == null) {
                    const at = r.i;
                    if (try longhand(o.c, p, &r)) |v| {
                        f.* = v;
                        continue :read;
                    }
                    r.i = at;
                };
                return false;
            }
            try o.put(.outline_width, found[0] orelse .{ .kw = .medium });
            try o.put(.outline_style, found[1] orelse .{ .kw = .none });
            try o.put(.outline_color, found[2] orelse .{ .kw = .auto });
            return true;
        },
        .@"white-space-collapse" => return true,
        .all => {
            const x = g orelse return false;
            for (std.enums.values(Prop)) |p| try o.put(p, .{ .global = x });
            return true;
        },
    }
}

fn clipsAway(toks: []const Token) bool {
    if (toks.len == 0 or toks[0].kind != .function) return false;
    const f = toks[0].text;
    var max: f64 = 0;
    for (toks[1..]) |t| switch (t.kind) {
        .number, .dimension, .percentage => max = @max(max, @abs(t.num)),
        .ident => return false,
        else => {},
    };
    if (eq(f, "rect")) return max <= 1;
    if (eq(f, "inset")) return toks[1].kind == .percentage and toks[1].num >= 50;
    return false;
}

/// Two background-position values; keywords become percentages.
pub fn position(c: Context, r: *Reader) Allocator.Error!?[2]Value {
    var out: [2]?Value = .{ null, null };
    var n: usize = 0;
    while (n < 2) : (n += 1) {
        const t = r.peek() orelse break;
        if (t.kind == .ident) {
            const k = Kw.of(t.text) orelse break;
            const pct: f32 = switch (k) {
                .left, .top => 0,
                .right, .bottom => 100,
                .center => 50,
                else => break,
            };
            r.i += 1;
            const axis: usize = switch (k) {
                .left, .right => 0,
                .top, .bottom => 1,
                else => if (out[0] == null) 0 else 1,
            };
            if (out[axis] != null) {
                // `center left`: the first value belonged to the other axis.
                if (out[1 - axis] != null) return null;
                out[1 - axis] = out[axis];
            }
            out[axis] = .{ .dim = .{ .v = pct, .unit = .pct } };
        } else {
            const v = try length(c, r, .{ .neg = true }) orelse break;
            out[if (out[0] == null) 0 else 1] = v;
        }
    }
    if (out[0] == null and out[1] == null) return null;
    const middle: Value = .{ .dim = .{ .v = 50, .unit = .pct } };
    return .{ out[0] orelse middle, out[1] orelse middle };
}

/// `background`, or `mask`, which is written the same way but has no colour.
fn background(o: *Out, toks: []const Token, mask: bool) Allocator.Error!bool {
    const all: []const Prop = if (mask)
        &.{ .mask_image, .mask_repeat, .mask_size, .mask_position_x, .mask_position_y, .mask_clip, .mask_origin, .mask_composite }
    else
        &.{ .background_image, .background_repeat, .background_size, .background_position_x, .background_position_y, .background_clip, .background_origin };
    if (globalOf(toks)) |g| {
        if (!mask) try o.put(.background_color, .{ .global = g });
        return resetTo(o, all, g);
    }
    var layers: Reader = .{ .toks = toks };
    var color: values.ColorValue = .{ .rgba = Color.transparent };
    var lists: [8]std.ArrayList(Value) = @splat(.empty);
    while (layers.untilComma()) |layer| {
        if (lists[0].items.len >= limits.max_layers) return false;
        const zero: Value = .{ .dim = .{ .v = 0 } };
        const border: Value = .{ .kw = .border_box };
        var v: [8]Value = .{ .{ .image = .none }, .{ .kw = .repeat }, .{ .kw = .auto }, zero, zero, border, if (mask) border else .{ .kw = .padding_box }, .{ .kw = .add } };
        var boxes: usize = 0;
        var r: Reader = .{ .toks = layer };
        while (r.peek()) |t| {
            const at = r.i;
            if (t.isIdent("none")) {
                r.i += 1;
                continue;
            }
            if (t.kind == .url or t.kind == .function) {
                if (try image(o.c, &r)) |x| {
                    v[0] = .{ .image = x };
                    continue;
                }
                r.i = at;
            }
            if (t.kind == .ident) {
                if (try layerValue(o.c, .background_repeat, &r)) |k| {
                    v[1] = k;
                    continue;
                }
                if (keyword(&r, &.{ .border_box, .padding_box, .content_box, .text })) |k| {
                    // One box sets both; of two, the first is where the picture starts.
                    if (boxes == 0 and k != .text) v[6] = .{ .kw = k };
                    v[5] = .{ .kw = k };
                    boxes += 1;
                    continue;
                }
                if (mask) if (keyword(&r, &.{ .add, .subtract, .intersect, .exclude })) |k| {
                    v[7] = .{ .kw = k };
                    continue;
                };
                if (keyword(&r, &.{ .scroll, .fixed, .local }) != null) continue;
                if (mask and (t.isIdent("alpha") or t.isIdent("luminance") or t.isIdent("match-source"))) {
                    r.i += 1;
                    continue;
                }
            }
            if (try position(o.c, &r)) |p| {
                v[3] = p[0];
                v[4] = p[1];
                if (r.eatDelim('/')) v[2] = try layerValue(o.c, .background_size, &r) orelse return false;
                continue;
            }
            r.i = at;
            if (mask) return false;
            color = values.parseColor(&r, o.c.dark, 0) orelse return false;
        }
        for (&lists, v) |*l, x| try l.append(o.c.arena, x);
    }
    if (lists[0].items.len == 0) return false;
    if (!mask) try o.put(.background_color, .{ .color = color });
    for (all, lists[0..all.len]) |p, l| try o.put(p, if (l.items.len == 1) l.items[0] else .{ .list = l.items });
    return true;
}

fn font(o: *Out, toks: []const Token) Allocator.Error!bool {
    const all = [_]Prop{ .font_style, .font_variant, .font_weight, .font_size, .line_height, .font_family };
    if (globalOf(toks)) |g| return resetTo(o, &all, g);
    if (toks.len == 1 and toks[0].kind == .ident) {
        // System fonts: `font: menu`.
        inline for (.{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" }) |n| if (eq(toks[0].text, n)) {
            try o.put(.font_size, .{ .dim = .{ .v = 13 } });
            try o.put(.font_family, .{ .families = &.{"system-ui"} });
            return true;
        };
        return false;
    }
    var r: Reader = .{ .toks = toks };
    var style: Kw = .normal;
    var variant: Kw = .normal;
    var weight: Value = .{ .kw = .normal };
    while (r.peek()) |t| {
        if (keyword(&r, &.{.normal}) != null) continue;
        if (keyword(&r, &.{ .italic, .oblique })) |k| {
            style = k;
            continue;
        }
        if (keyword(&r, &.{.small_caps})) |k| {
            variant = k;
            continue;
        }
        if (keyword(&r, &.{ .bold, .bolder, .lighter })) |k| {
            weight = .{ .kw = k };
            continue;
        }
        if (t.kind == .number and t.num >= 1 and t.num <= 1000) {
            weight = .{ .num = @floatCast(t.num) };
            r.i += 1;
            continue;
        }
        break;
    }
    const size = try longhand(o.c, .font_size, &r) orelse return false;
    var lh: Value = .{ .kw = .normal };
    if (r.eatDelim('/')) lh = try longhand(o.c, .line_height, &r) orelse return false;
    const fam = try families(o.c, &r) orelse return false;
    try o.put(.font_style, .{ .kw = style });
    try o.put(.font_variant, .{ .kw = variant });
    try o.put(.font_weight, weight);
    try o.put(.font_size, size);
    try o.put(.line_height, lh);
    try o.put(.font_family, fam);
    return true;
}

/// `grid-template`, and `grid` where it means the same.
fn gridTemplate(o: *Out, toks: []const Token) Allocator.Error!bool {
    const all = [_]Prop{ .grid_template_rows, .grid_template_columns, .grid_template_areas };
    if (globalOf(toks)) |g| return resetTo(o, &all, g);
    var r: Reader = .{ .toks = toks };
    if (toks.len == 1 and toks[0].isIdent("none")) return resetTo(o, &all, .initial);
    const has_areas = for (toks) |t| {
        if (t.kind == .string) break true;
    } else false;
    if (!has_areas) {
        const rows = try longhand(o.c, .grid_template_rows, &r) orelse return false;
        if (!r.eatDelim('/')) return false;
        const cols = try longhand(o.c, .grid_template_columns, &r) orelse return false;
        if (!r.done()) return false;
        try o.put(.grid_template_rows, rows);
        try o.put(.grid_template_columns, cols);
        try o.put(.grid_template_areas, .{ .areas = .{ .cols = 0, .cells = &.{} } });
        return true;
    }
    // Rows written as `"a b" 40px`, then `/ columns`.
    var cells: std.ArrayList([]const u8) = .empty;
    var rows: std.ArrayList(Track) = .empty;
    var cols: usize = 0;
    var columns: []const Track = &.{};
    while (r.peek()) |t| {
        if (t.kind == .open_square) {
            r.i += 1;
            _ = r.args();
            continue;
        }
        if (r.eatDelim('/')) {
            columns = try trackList(o.c, &r, 0) orelse return false;
            break;
        }
        if (t.kind != .string or rows.items.len >= limits.max_tracks) return false;
        r.i += 1;
        var it = std.mem.tokenizeAny(u8, t.text, " \t\n");
        var n: usize = 0;
        while (it.next()) |name| : (n += 1) try cells.append(o.c.arena, name);
        if (cols == 0) cols = n;
        if (n == 0 or n != cols or n > limits.max_tracks) return false;
        var size: Track = .{ .min = .auto, .max = .auto };
        if (r.peek()) |x| if (x.kind != .string and x.kind != .open_square and !x.isDelim('/')) {
            if (x.kind == .function and eq(x.text, "minmax")) {
                r.i += 1;
                var in: Reader = .{ .toks = r.args() };
                size.min = try trackSize(o.c, &in) orelse return false;
                if (!in.eat(.comma)) return false;
                size.max = try trackSize(o.c, &in) orelse return false;
            } else {
                const v = try trackSize(o.c, &r) orelse return false;
                size = .{ .min = if (v == .fr) .auto else v, .max = v };
            }
        };
        try rows.append(o.c.arena, size);
    }
    if (!r.done()) return false;
    try o.put(.grid_template_rows, .{ .tracks = rows.items });
    try o.put(.grid_template_columns, .{ .tracks = columns });
    try o.put(.grid_template_areas, .{ .areas = .{ .cols = cols, .cells = cells.items } });
    return true;
}

// ---- tests -----------------------------------------------------------------------------------------------

const testing = std.testing;

fn parseText(a: Allocator, name: []const u8, text: []const u8) !?[]const Decl {
    var list: std.ArrayList(Decl) = .empty;
    const ok = try parse(.{ .arena = a }, name, try tk.tokenize(a, text), false, &list);
    return if (ok) list.items else null;
}

test "shorthands expand; anything not understood is dropped whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = (try parseText(a, "margin", "1px 2em 3%")).?;
    try testing.expectEqual(@as(usize, 4), m.len);
    try testing.expectEqual(values.Unit.em, m[3].value.dim.unit);
    const b = (try parseText(a, "border", "solid #f00 2px")).?;
    try testing.expectEqual(@as(usize, 12), b.len);
    try testing.expectEqual(@as(f32, 2), b[0].value.dim.v);
    const f = (try parseText(a, "font", "italic bold 12px/1.5 'Noto Sans', serif")).?;
    try testing.expectEqualStrings("noto sans", f[5].value.families[0]);
    const x = (try parseText(a, "flex", "1")).?;
    try testing.expectEqual(@as(f32, 0), x[2].value.dim.v);
    try testing.expectEqual(Kw.auto, (try parseText(a, "flex", "auto")).?[2].value.kw);
    const bg = (try parseText(a, "background", "#fff url(a.png) no-repeat center / cover")).?;
    try testing.expectEqualStrings("a.png", bg[1].value.image.url);
    try testing.expectEqual(Kw.cover, bg[3].value.kw);
    try testing.expectEqual(@as(usize, 14), (try parseText(a, "grid-template-columns", "repeat(12, minmax(0, 1fr)) 10px auto")).?[0].value.tracks.len);
    const g = (try parseText(a, "grid-template", "'a b' 40px 'c c' 1fr / 200px 1fr")).?;
    try testing.expectEqual(@as(usize, 2), g[2].value.areas.cols);
    const two_layers = (try parseText(a, "background", "url(a.png) left / 10px, linear-gradient(red, blue) #123")).?;
    try testing.expectEqual(@as(usize, 2), two_layers[1].value.list.len);
    try testing.expectEqual(@as(u8, 0x33), two_layers[0].value.color.rgba.b);
    try testing.expectEqual(@as(f32, 1.25), (try parseText(a, "line-height", "calc(1.25)")).?[0].value.num);
    const bad = .{ .{ "margin", "1px 2" }, .{ "color", "12px" }, .{ "width", "-3px" }, .{ "display", "sideways" }, .{ "no-such", "1px" }, .{ "border", "solid solid" }, .{ "padding", "auto" }, .{ "font", "12px" }, .{ "clip-hidden", "1" } };
    inline for (bad) |c| try testing.expectEqual(@as(?[]const Decl, null), try parseText(a, c[0], c[1]));
}
