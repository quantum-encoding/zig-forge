//! From styled elements to boxes: what CSS calls box generation. Inserts the anonymous boxes
//! block, table and flex layout need, turns generated content and list markers into text, and
//! stands in for form controls, which this version shows but does not run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const css = @import("../css/style.zig");
const props = @import("../css/props.zig");
const Style = css.Style;
const NodeId = dom.NodeId;
const Document = dom.Document;
const Kw = props.Kw;

pub const BoxId = u32;
pub const none: BoxId = std.math.maxInt(BoxId);

/// Room before and behind the words of a drop-down list, the arrow's included.
pub const menu_room = [2]f32{ 4, 20 };

pub const Kind = enum(u8) {
    /// A block container: holds either block-level boxes or inline content, never both.
    block,
    @"inline",
    text,
    /// A forced line break.
    br,
    /// An image, or another box whose content is drawn as one piece.
    replaced,
    table,
    row_group,
    row,
    cell,
    caption,
    /// A `col`: it only lends its width to a table's column.
    column,
    flex,
    grid,
};

pub const Box = struct {
    kind: Kind,
    style: *const Style,
    /// The element this box came from; `dom.none` for anonymous boxes.
    node: NodeId = dom.none,
    parent: BoxId = none,
    next: BoxId = none,
    first: BoxId = none,
    last: BoxId = none,
    /// Laid out within a line of its parent.
    inline_level: bool = false,
    /// Created by the engine rather than an element.
    anonymous: bool = false,
    /// Text of a `text` box, as in the document; the marker of a list item.
    text: []const u8 = "",
    /// The list marker is drawn outside, left of the first line.
    has_marker: bool = false,
    /// The `legend` that stands on the border of its `fieldset`, in a box that holds it.
    legend: bool = false,
    /// A `::before` or `::after` box; `node` is the element it belongs to.
    pseudo: bool = false,
    /// What `::marker` rules give it.
    marker_style: ?*const Style = null,
    /// Column and row span of a cell; span of a column.
    colspan: u16 = 1,
    rowspan: u16 = 1,

    // ---- set by layout, in CSS pixels ----
    /// Border box, relative to the parent's border box.
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    margin: [4]f32 = @splat(0),
    border: [4]f32 = @splat(0),
    padding: [4]f32 = @splat(0),
    /// Lines of a block with inline content: a range of `Tree.lines`.
    lines: u32 = 0,
    line_count: u32 = 0,
    /// Border-box width when every break is taken and when none is; negative until measured.
    min_content: f32 = -1,
    max_content: f32 = -1,
    /// Size of the content when it overflows the box, for scrolling.
    scroll_w: f32 = 0,
    scroll_h: f32 = 0,
    /// Where an absolutely positioned box would have gone, relative to its parent.
    static_x: f32 = 0,
    static_y: f32 = 0,
    /// Baseline of the first and last line, from the top of the border box; negative if none.
    first_baseline: f32 = -1,
    last_baseline: f32 = -1,
    laid_out: bool = false,
    /// Lines of a flex container.
    flex_lines: u32 = 0,
    /// Room a table's captions take above and below its own border box.
    caption_top: f32 = 0,
    caption_bottom: f32 = 0,

    pub fn isFloat(b: *const Box) bool {
        return b.kind != .text and !b.anonymous and b.style.float != .none;
    }

    pub fn isAbsolute(b: *const Box) bool {
        return b.kind != .text and !b.anonymous and b.style.outOfFlow();
    }

    pub fn inFlow(b: *const Box) bool {
        return !b.isFloat() and !b.isAbsolute();
    }
};

/// What a line holds, in visual order.
pub const Frag = struct {
    pub const Kind = enum(u8) {
        text,
        /// An inline-level box laid out as a unit.
        atomic,
        /// The part of an inline element on this line: background, border.
        inline_box,
    };

    kind: Frag.Kind,
    /// The text box, the atomic box or the inline box.
    box: BoxId,
    text: []const u8 = "",
    /// Relative to the block's border box.
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    /// Baseline, from the block's top.
    baseline: f32 = 0,
    /// Extra room after each space, for justified lines.
    space_extra: f32 = 0,
    /// An inline box that starts, or ends, on this line.
    starts: bool = false,
    ends: bool = false,
    /// A space was collapsed or wrapped away after this text, which copying puts back.
    space_after: bool = false,
};

pub const Line = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    baseline: f32 = 0,
    first: u32 = 0,
    count: u32 = 0,
    /// The line ends in a forced break.
    hard: bool = false,
    /// More lines follow that are not shown.
    cut: bool = false,
};

pub const Tree = struct {
    arena: Allocator,
    boxes: std.ArrayList(Box) = .empty,
    lines: std.ArrayList(Line) = .empty,
    frags: std.ArrayList(Frag) = .empty,
    root: BoxId = none,

    pub fn get(t: *const Tree, id: BoxId) *Box {
        return &t.boxes.items[id];
    }

    pub fn linesOf(t: *const Tree, id: BoxId) []Line {
        const b = t.get(id);
        return t.lines.items[b.lines..][0..b.line_count];
    }

    pub fn fragsOf(t: *const Tree, l: *const Line) []Frag {
        return t.frags.items[l.first..][0..l.count];
    }

    fn append(t: *Tree, parent: BoxId, b: Box) Allocator.Error!BoxId {
        const id: BoxId = @intCast(t.boxes.items.len);
        try t.boxes.append(t.arena, b);
        const n = t.get(id);
        n.parent = parent;
        if (parent != none) {
            const p = t.get(parent);
            if (p.last != none) t.get(p.last).next = id else p.first = id;
            p.last = id;
        }
        return id;
    }
};

pub const limits = struct {
    pub const max_boxes = 1_000_000;
    pub const max_depth = 512;
    pub const max_span = 200;
};

/// Sizes of images the page has, by node.
pub const Images = struct {
    ctx: *const anyopaque,
    /// Natural size in CSS pixels, or null while (or because) there is no picture.
    size: *const fn (ctx: *const anyopaque, node: NodeId) ?[2]f32,

    pub fn get(i: Images, node: NodeId) ?[2]f32 {
        return i.size(i.ctx, node);
    }

    fn noSize(_: *const anyopaque, _: NodeId) ?[2]f32 {
        return null;
    }

    pub const empty: Images = .{ .ctx = undefined, .size = noSize };
};

const Counter = struct { name: []const u8, value: i32, depth: usize };

const Builder = struct {
    t: *Tree,
    doc: *const Document,
    styles: *const css.Styles,
    images: Images,
    counters: std.ArrayList(Counter) = .empty,
    /// Current item number of the innermost list, from `start` and `value` attributes.
    list_item: i32 = 0,
    quote_depth: usize = 0,
    /// The legend being put on its border.
    legend: NodeId = dom.none,

    fn anon(b: *Builder, parent_style: *const Style, display: Kw) Allocator.Error!*const Style {
        const s = try b.t.arena.create(Style);
        s.* = parent_style.inherit();
        s.display = display;
        return s;
    }

    fn children(b: *Builder, node: NodeId, parent: BoxId, depth: usize) Allocator.Error!void {
        if (b.styles.before.get(node)) |s| try b.generated(s, node, parent, depth);
        const flat = &b.styles.flat;
        var c = flat.first(node);
        // Of a closed `details` only the summary shows, whatever the page says of the rest.
        const closed = b.doc.isHtml(node, .details) and b.doc.attr(node, "open") == null;
        const legend = if (b.doc.isHtml(node, .fieldset)) b.legendOf(node) else dom.none;
        if (legend != dom.none) try b.onBorder(legend, node, parent, depth);
        while (c != dom.none) : (c = flat.next(c)) {
            if (c == legend or closed and !b.doc.isHtml(c, .summary)) continue;
            try b.one(c, node, parent, depth);
            if (closed) break;
        }
        if (b.styles.after.get(node)) |s| try b.generated(s, node, parent, depth);
    }

    /// The rendered legend (HTML §15.3.13) of a `fieldset`.
    fn legendOf(b: *const Builder, id: NodeId) NodeId {
        if (kindOf((b.styles.get(id) orelse return dom.none).display) != .block) return dom.none;
        var c = b.doc.get(id).first;
        while (c != dom.none) : (c = b.doc.get(c).next) if (b.doc.isHtml(c, .legend)) {
            const s = b.styles.get(c) orelse continue;
            if (s.display != .none and s.display != .contents and s.float == .none and !s.outOfFlow()) return c;
        };
        return dom.none;
    }

    /// The legend goes to the very top of the fieldset, over its border and padding, and the
    /// padding follows it.
    fn onBorder(b: *Builder, id: NodeId, fieldset: NodeId, parent: BoxId, depth: usize) Allocator.Error!void {
        const f = b.styles.get(fieldset).?;
        const edge = f.border[0];
        const border = if (edge.style == .none or edge.style == .hidden) 0 else edge.width;
        const padding = @max(0, f.padding[0].resolve(0));
        const s = try b.t.arena.create(Style);
        s.* = f.inherit();
        s.display = .flow_root;
        s.margin = .{ .fromPx(-border - padding), .zero, .zero, .zero };
        s.padding = .{ .zero, .zero, .fromPx(padding), .zero };
        const holder = try b.t.append(parent, .{ .kind = .block, .style = s, .legend = true });
        const outer = b.legend;
        b.legend = id;
        defer b.legend = outer;
        try b.one(id, fieldset, holder, depth);
        try b.fix(holder);
    }

    fn one(b: *Builder, id: NodeId, parent_node: NodeId, parent: BoxId, depth: usize) Allocator.Error!void {
        if (b.t.boxes.items.len >= limits.max_boxes) return;
        const n = b.doc.get(id);
        switch (n.kind) {
            .text => if (n.data.len > 0) {
                // Text belongs to the style of the element around it, which `contents` boxes
                // do not provide.
                const s = b.styles.get(parent_node) orelse return;
                _ = try b.t.append(parent, .{ .kind = .text, .style = s, .node = id, .text = n.data, .inline_level = true });
            },
            .element => try b.element(id, parent, depth),
            else => {},
        }
    }

    fn kindOf(d: Kw) Kind {
        return switch (d) {
            .@"inline" => .@"inline",
            .table, .inline_table => .table,
            .table_row_group, .table_header_group, .table_footer_group => .row_group,
            .table_row => .row,
            .table_cell => .cell,
            .table_caption => .caption,
            .flex, .inline_flex => .flex,
            .grid, .inline_grid => .grid,
            else => .block,
        };
    }

    fn inlineLevel(d: Kw) bool {
        return switch (d) {
            .@"inline", .inline_block, .inline_table, .inline_flex, .inline_grid => true,
            else => false,
        };
    }

    fn element(b: *Builder, id: NodeId, parent: BoxId, depth: usize) Allocator.Error!void {
        var s = b.styles.get(id) orelse return;
        if (s.display == .none or depth >= limits.max_depth) return;
        if (id == b.legend) {
            // As wide as its words, which a float is.
            const narrow = try b.t.arena.create(Style);
            narrow.* = s.*;
            narrow.float = .left;
            s = narrow;
        }
        const n = b.doc.get(id);

        const counters_before = b.counters.items.len;
        try b.countersFor(s, depth);
        defer b.dropCounters(counters_before, depth);

        if (s.display == .contents) return b.children(id, parent, depth + 1);

        var box: Box = .{ .kind = kindOf(s.display), .style = s, .node = id, .inline_level = inlineLevel(s.display) };
        if (s.outOfFlow() or s.float != .none) box.inline_level = false;

        if (n.ns == .html) switch (n.tag) {
            .br => {
                _ = try b.t.append(parent, .{ .kind = .br, .style = s, .node = id, .inline_level = true });
                return;
            },
            .wbr => {
                _ = try b.t.append(parent, .{ .kind = .text, .style = s, .node = id, .text = "\u{200B}", .inline_level = true });
                return;
            },
            .img => return b.image(id, s, box, parent),
            .video, .canvas, .embed, .object, .iframe, .audio => return b.media(id, s, box, parent, depth),
            .input, .select, .textarea => return b.control(id, s, box, parent, depth),
            .td, .th => {
                box.colspan = span(b.doc.attr(id, "colspan"));
                box.rowspan = span(b.doc.attr(id, "rowspan"));
            },
            else => {},
        };
        if (n.ns == .svg) {
            box.kind = .replaced;
            _ = try b.t.append(parent, box);
            return;
        }
        if (s.display == .table_column or s.display == .table_column_group) {
            var has_col = false;
            var c = n.first;
            while (c != dom.none) : (c = b.doc.get(c).next) if (b.styles.get(c)) |x| if (x.display == .table_column) {
                has_col = true;
                try b.element(c, parent, depth + 1);
            };
            if (has_col) return;
            box.kind = .column;
            box.colspan = span(b.doc.attr(id, "span"));
            _ = try b.t.append(parent, box);
            return;
        }

        // List numbering: an item takes the next number of the list around it.
        const saved_item = b.list_item;
        const is_list = n.tag == .ol or n.tag == .ul or n.tag == .menu or n.tag == .dir;
        if (is_list and n.ns == .html) {
            b.list_item = (intAttr(b.doc.attr(id, "start")) orelse 1) -| 1;
            if (b.doc.attr(id, "reversed") != null and b.doc.attr(id, "start") == null) b.list_item = b.countItems(id) +| 1;
        }
        const reversed = n.parent != dom.none and b.doc.get(n.parent).kind == .element and b.doc.attr(n.parent, "reversed") != null;
        if (n.tag == .li and n.ns == .html) {
            b.list_item = intAttr(b.doc.attr(id, "value")) orelse if (reversed) b.list_item -| 1 else b.list_item +| 1;
        }
        const self = try b.t.append(parent, box);
        if (s.display == .list_item) {
            const own = b.styles.marker.get(id);
            const text = if (own != null and own.?.content != null and own.?.content.?.len > 0 and own.?.content.?[0] == .text) own.?.content.?[0].text else try b.marker(s);
            if (text.len > 0) {
                if (s.list_inside) {
                    _ = try b.t.append(self, .{ .kind = .text, .style = own orelse s, .text = text, .inline_level = true });
                } else {
                    b.t.get(self).marker_style = own;
                    b.t.get(self).text = text;
                    b.t.get(self).has_marker = true;
                }
            }
        }
        const item = b.list_item;
        if (n.tag == .li) b.list_item = 0;
        const quotes = b.quote_depth;
        try b.children(id, self, depth + 1);
        b.quote_depth = quotes;
        b.list_item = if (is_list) saved_item else if (n.tag == .li) item else b.list_item;
        try b.fix(self);
    }

    fn countItems(b: *const Builder, list: NodeId) i32 {
        var k: i32 = 0;
        var c = b.doc.get(list).first;
        while (c != dom.none) : (c = b.doc.get(c).next) k += @intFromBool(b.doc.isHtml(c, .li));
        return k;
    }

    fn span(v: ?[]const u8) u16 {
        const s = std.mem.trim(u8, v orelse return 1, " \t\n");
        const x = std.fmt.parseInt(u32, s, 10) catch return 1;
        return @intCast(std.math.clamp(x, 1, limits.max_span));
    }

    // ---- generated content --------------------------------------------------------------------

    fn generated(b: *Builder, s: *const Style, node: NodeId, parent: BoxId, depth: usize) Allocator.Error!void {
        const before = b.counters.items.len;
        try b.countersFor(s, depth + 1);
        defer b.dropCounters(before, depth + 1);
        var text: std.ArrayList(u8) = .empty;
        const a = b.t.arena;
        for (s.content orelse return) |item| switch (item) {
            .text => |x| try text.appendSlice(a, x),
            .attr => |name| try text.appendSlice(a, b.doc.attr(node, name) orelse ""),
            .counter => |c| {
                var any = false;
                if (c.all) {
                    for (b.counters.items) |x| if (std.mem.eql(u8, x.name, c.name)) {
                        if (any) try text.appendSlice(a, c.sep);
                        try formatCounter(a, &text, x.value, c.style);
                        any = true;
                    };
                } else if (b.counter(c.name)) |x| {
                    try formatCounter(a, &text, x.value, c.style);
                    any = true;
                }
                if (!any) try formatCounter(a, &text, if (std.mem.eql(u8, c.name, "list-item")) b.list_item else 0, c.style);
            },
            .open_quote => {
                try text.appendSlice(a, quote(s, b.quote_depth, 0));
                b.quote_depth += 1;
            },
            .close_quote => {
                b.quote_depth -|= 1;
                try text.appendSlice(a, quote(s, b.quote_depth, 1));
            },
            .url => {},
        };
        const box = try b.t.append(parent, .{
            .kind = kindOf(s.display),
            .style = s,
            .node = node,
            .pseudo = true,
            .inline_level = inlineLevel(s.display) and s.float == .none and !s.outOfFlow(),
        });
        if (text.items.len > 0) _ = try b.t.append(box, .{ .kind = .text, .style = s, .text = text.items, .inline_level = true });
        try b.fix(box);
    }

    fn quote(s: *const Style, depth: usize, which: usize) []const u8 {
        if (s.quotes.len < 2) return "";
        return s.quotes[@min(depth * 2, s.quotes.len - 2) + which];
    }

    fn counter(b: *Builder, name: []const u8) ?*Counter {
        var i = b.counters.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, b.counters.items[i].name, name)) return &b.counters.items[i];
        }
        return null;
    }

    fn countersFor(b: *Builder, s: *const Style, depth: usize) Allocator.Error!void {
        for (s.counter_reset) |c| {
            // A reset replaces a sibling's counter of the same name and scope.
            const have = b.counter(c.name);
            if (have != null and have.?.depth == depth) have.?.value = c.value else if (b.counters.items.len < 256) try b.counters.append(b.t.arena, .{ .name = c.name, .value = c.value, .depth = depth });
        }
        for (s.counter_increment) |c| {
            if (b.counter(c.name)) |x| x.value +|= c.value else if (b.counters.items.len < 256) try b.counters.append(b.t.arena, .{ .name = c.name, .value = c.value, .depth = depth });
        }
    }

    /// Leaving an element ends the counters its children made; its own stay for its siblings.
    fn dropCounters(b: *Builder, _: usize, depth: usize) void {
        while (b.counters.items.len > 0 and b.counters.items[b.counters.items.len - 1].depth > depth) b.counters.items.len -= 1;
    }

    fn marker(b: *Builder, s: *const Style) Allocator.Error![]const u8 {
        if (s.list_string) |x| return x;
        if (s.list_type == .none) return "";
        var out: std.ArrayList(u8) = .empty;
        try formatCounter(b.t.arena, &out, b.list_item, s.list_type);
        switch (s.list_type) {
            .disc, .circle, .square, .disclosure_open, .disclosure_closed => {},
            else => try out.append(b.t.arena, '.'),
        }
        if (s.list_inside) try out.append(b.t.arena, ' ');
        return out.items;
    }

    // ---- replaced elements and controls ----------------------------------------------------------

    fn image(b: *Builder, id: NodeId, s: *const Style, box_in: Box, parent: BoxId) Allocator.Error!void {
        var box = box_in;
        const loaded = b.images.get(id) != null;
        const alt = b.doc.attr(id, "alt");
        // Both sizes known, from the page's styles or the element's attributes.
        const sized = (!s.width.isAuto() and !s.height.isAuto()) or
            (intAttr(b.doc.attr(id, "width")) != null and intAttr(b.doc.attr(id, "height")) != null);
        if (!loaded and !sized) {
            // No picture and no room set aside: the alternative text stands in its place.
            const text = std.mem.trim(u8, alt orelse "", " \t\n");
            if (text.len == 0) return;
            box.kind = if (box.inline_level) .@"inline" else .block;
            const self = try b.t.append(parent, box);
            _ = try b.t.append(self, .{ .kind = .text, .style = s, .text = text, .inline_level = true });
            return;
        }
        box.kind = .replaced;
        box.text = if (loaded) "" else alt orelse "";
        _ = try b.t.append(parent, box);
    }

    fn media(b: *Builder, id: NodeId, s: *const Style, box: Box, parent: BoxId, depth: usize) Allocator.Error!void {
        const n = b.doc.get(id);
        if (n.tag == .object or n.tag == .audio or n.tag == .canvas) {
            // The fallback content, which is what a browser without the feature shows.
            var plain = box;
            plain.kind = if (box.inline_level) .@"inline" else .block;
            const self = try b.t.append(parent, plain);
            try b.children(id, self, depth + 1);
            return b.fix(self);
        }
        const label = switch (n.tag) {
            .iframe => "Embedded page not shown",
            .video => "Video not supported",
            else => "Embedded content not shown",
        };
        try b.labelled(s, box, parent, label);
    }

    /// A box with a line of text in it that is not part of the page.
    fn labelled(b: *Builder, s: *const Style, box_in: Box, parent: BoxId, label: []const u8) Allocator.Error!void {
        var box = box_in;
        box.kind = .block;
        box.style = s;
        const self = try b.t.append(parent, box);
        if (label.len > 0) _ = try b.t.append(self, .{ .kind = .text, .style = s, .text = label, .inline_level = true });
    }

    fn control(b: *Builder, id: NodeId, s: *const Style, box_in: Box, parent: BoxId, depth: usize) Allocator.Error!void {
        const n = b.doc.get(id);
        const eq = std.ascii.eqlIgnoreCase;
        const kind = b.doc.attr(id, "type") orelse "text";
        var text: []const u8 = "";
        switch (n.tag) {
            .input => {
                if (eq(kind, "image")) return b.image(id, s, box_in, parent);
                if (eq(kind, "checkbox") or eq(kind, "radio")) {
                    var box = box_in;
                    if (!s.native) {
                        // An empty box for the page's rules, with what they put in front and behind.
                        if (box.kind == .@"inline") box.kind = .block;
                        const self = try b.t.append(parent, box);
                        try b.children(id, self, depth + 1);
                        return b.fix(self);
                    }
                    box.kind = .replaced;
                    box.style = try b.mark(s, eq(kind, "radio"));
                    _ = try b.t.append(parent, box);
                    return;
                }
                if (eq(kind, "submit")) {
                    text = b.doc.attr(id, "value") orelse "Submit";
                } else if (eq(kind, "reset")) {
                    text = b.doc.attr(id, "value") orelse "Reset";
                } else if (eq(kind, "button")) {
                    text = b.doc.attr(id, "value") orelse "";
                } else if (eq(kind, "file")) {
                    text = "Choose file";
                } else {
                    text = b.doc.liveValue(id) orelse b.doc.attr(id, "value") orelse "";
                    if (text.len == 0) {
                        text = b.doc.attr(id, "placeholder") orelse "";
                    } else if (eq(kind, "password")) text = try b.dots(text);
                }
            },
            .textarea => {
                text = b.doc.liveValue(id) orelse try b.doc.textContent(id, b.t.arena);
                if (text.len == 0) text = b.doc.attr(id, "placeholder") orelse "";
            },
            .select => text = try b.selected(id),
            else => {},
        }
        if (n.tag == .select and s.native) return b.menu(s, box_in, parent, text);
        // An empty control still has a line's height.
        try b.labelled(try b.controlStyle(id, s), box_in, parent, if (text.len == 0) "\u{200B}" else text);
    }

    /// The box of a checkbox or radio button, which takes its size and margins from the page but
    /// neither border, padding nor background.
    fn mark(b: *Builder, s: *const Style, round: bool) Allocator.Error!*const Style {
        const out = try b.t.arena.create(Style);
        out.* = s.*;
        out.border = @splat(.{});
        out.padding = @splat(.zero);
        out.background_color = .transparent;
        out.background_layers = &.{};
        out.radius = @splat(if (round) .{ .pct = 0.5 } else .fromPx(2));
        if (s.width.isAuto()) out.width = .fromPx(13);
        if (s.height.isAuto()) out.height = .fromPx(13);
        return out;
    }

    /// A drop-down list: the chosen option, and room for the arrow that the page's own padding
    /// does not count.
    fn menu(b: *Builder, s: *const Style, box_in: Box, parent: BoxId, label: []const u8) Allocator.Error!void {
        var box = box_in;
        box.kind = .block;
        const self = try b.t.append(parent, box);
        const room = try b.t.arena.create(Style);
        room.* = s.inherit();
        room.display = .block;
        room.margin = .{ .zero, .fromPx(menu_room[1]), .zero, .fromPx(menu_room[0]) };
        room.overflow_x = .hidden;
        // The page's line height is for text; browsers leave it out of a list.
        room.line_height = .normal;
        const inner = try b.t.append(self, .{ .kind = .block, .style = room });
        _ = try b.t.append(inner, .{ .kind = .text, .style = room, .text = if (label.len == 0) "\u{200B}" else label, .inline_level = true });
    }

    /// Default widths of text fields come from their `size`, `cols` and `rows`.
    fn controlStyle(b: *Builder, id: NodeId, s: *const Style) Allocator.Error!*const Style {
        const n = b.doc.get(id);
        const kind = b.doc.attr(id, "type") orelse "text";
        const eq = std.ascii.eqlIgnoreCase;
        const button = n.tag == .input and (eq(kind, "submit") or eq(kind, "reset") or eq(kind, "button") or eq(kind, "file"));
        if (button or n.tag == .select) return s;
        const out = try b.t.arena.create(Style);
        out.* = s.*;
        // Half an em is close to the average character of a sans-serif font.
        if (s.width.isAuto()) {
            const cols = intAttr(b.doc.attr(id, if (n.tag == .textarea) "cols" else "size")) orelse 20;
            const em: f32 = if (n.tag == .textarea) 0.6 else 0.55;
            out.width = .fromPx(@as(f32, @floatFromInt(std.math.clamp(cols, 1, 500))) * s.font_size * em + frame(s, 3, 1));
        }
        if (n.tag == .textarea and s.height.isAuto()) {
            const rows = intAttr(b.doc.attr(id, "rows")) orelse 2;
            out.height = .fromPx(@as(f32, @floatFromInt(std.math.clamp(rows, 1, 200))) * s.font_size * 1.35 + frame(s, 0, 2));
        }
        out.overflow_x = .hidden;
        out.overflow_y = .hidden;
        return out;
    }

    /// Border and padding of two sides, where the width or height is to hold them.
    fn frame(s: *const Style, one_side: usize, other: usize) f32 {
        if (!s.border_box) return 0;
        var sum: f32 = 0;
        for ([_]usize{ one_side, other }) |i| {
            if (s.border[i].style != .none and s.border[i].style != .hidden) sum += s.border[i].width;
            sum += @max(0, s.padding[i].resolve(0));
        }
        return sum;
    }

    fn dots(b: *Builder, s: []const u8) Allocator.Error![]const u8 {
        const n = std.unicode.utf8CountCodepoints(s) catch s.len;
        const out = try b.t.arena.alloc(u8, n * "\u{2022}".len);
        for (0..n) |i| out[i * 3 ..][0..3].* = "\u{2022}".*;
        return out;
    }

    fn selected(b: *Builder, id: NodeId) Allocator.Error![]const u8 {
        var first: NodeId = dom.none;
        var pick: NodeId = dom.none;
        var c = b.doc.nextInTree(id, id);
        while (c != dom.none) : (c = b.doc.nextInTree(c, id)) if (b.doc.isHtml(c, .option)) {
            if (first == dom.none) first = c;
            if (b.doc.isChecked(c)) pick = c;
            if (b.doc.controls.get(c)) |x| if (x.indeterminate) return "";
        };
        if (pick == dom.none) pick = first;
        if (pick == dom.none) return "";
        return std.mem.trim(u8, try b.doc.textContent(pick, b.t.arena), " \t\n");
    }

    // ---- anonymous boxes -------------------------------------------------------------------------

    fn blank(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        if (x.kind != .text) return false;
        switch (x.style.white_space) {
            .pre, .pre_wrap, .break_spaces => return false,
            else => {},
        }
        return std.mem.indexOfNone(u8, x.text, " \t\n\x0c\r") == null;
    }

    /// Make the children of `id` fit its kind.
    fn fix(b: *Builder, id: BoxId) Allocator.Error!void {
        const kind = b.t.get(id).kind;
        switch (kind) {
            .@"inline" => {
                // An inline element around a block becomes a block itself. Splitting it into
                // two inline halves, as the standard does, differs only when text shares a
                // line with it.
                var c = b.t.get(id).first;
                while (c != none) : (c = b.t.get(c).next) if (!b.t.get(c).inline_level and b.t.get(c).inFlow()) {
                    b.t.get(id).kind = .block;
                    b.t.get(id).inline_level = false;
                    return b.wrapInline(id);
                };
            },
            .block, .cell, .caption => try b.wrapInline(id),
            .flex, .grid => try b.wrapItems(id),
            .table => try b.wrapTable(id, .row_group),
            .row_group => try b.wrapTable(id, .row),
            .row => try b.wrapTable(id, .cell),
            .text, .br, .replaced, .column => {},
        }
    }

    /// In a box with block-level children, gather each run of inline ones into an anonymous
    /// block. Runs of nothing but spaces vanish.
    fn wrapInline(b: *Builder, id: BoxId) Allocator.Error!void {
        var has_block = false;
        var c = b.t.get(id).first;
        while (c != none) : (c = b.t.get(c).next) {
            const x = b.t.get(c);
            if (!x.inline_level and x.inFlow()) has_block = true;
        }
        if (!has_block) return;
        var list = Relink{ .t = b.t, .parent = id };
        c = b.t.get(id).first;
        while (c != none) {
            const x = b.t.get(c);
            if (!x.inline_level and x.inFlow()) {
                const next = x.next;
                list.add(c);
                c = next;
                continue;
            }
            // The run: inline boxes, and floats and absolute boxes among them.
            const start = c;
            var solid = false;
            var end = c;
            while (end != none) : (end = b.t.get(end).next) {
                const y = b.t.get(end);
                if (!y.inline_level and y.inFlow()) break;
                if (y.inline_level and !b.blank(end)) solid = true;
            }
            if (solid) {
                const wrap = try b.wrapper(id, .block, .block);
                var inner = Relink{ .t = b.t, .parent = wrap };
                while (c != end) {
                    const next = b.t.get(c).next;
                    inner.add(c);
                    c = next;
                }
                inner.finish();
                list.add(wrap);
            } else {
                c = start;
                while (c != end) {
                    const next = b.t.get(c).next;
                    if (!b.t.get(c).inline_level) list.add(c);
                    c = next;
                }
            }
        }
        list.finish();
    }

    fn wrapper(b: *Builder, id: BoxId, kind: Kind, display: Kw) Allocator.Error!BoxId {
        const style = try b.anon(b.t.get(id).style, display);
        const w: BoxId = @intCast(b.t.boxes.items.len);
        try b.t.boxes.append(b.t.arena, .{ .kind = kind, .style = style, .anonymous = true });
        return w;
    }

    /// Children of a flex or grid container are all blocks; loose text gets one of its own.
    fn wrapItems(b: *Builder, id: BoxId) Allocator.Error!void {
        var list = Relink{ .t = b.t, .parent = id };
        var c = b.t.get(id).first;
        while (c != none) {
            const next = b.t.get(c).next;
            const x = b.t.get(c);
            if (x.kind == .text or x.kind == .br) {
                if (!b.blank(c) and x.kind == .text) {
                    const wrap = try b.wrapper(id, .block, .block);
                    var inner = Relink{ .t = b.t, .parent = wrap };
                    inner.add(c);
                    inner.finish();
                    list.add(wrap);
                }
            } else {
                x.inline_level = false;
                if (x.kind == .@"inline" or x.kind == .cell or x.kind == .row or x.kind == .row_group or x.kind == .caption) x.kind = .block;
                list.add(c);
            }
            c = next;
        }
        list.finish();
    }

    /// Give a table box only children of the right kind, wrapping strays.
    fn wrapTable(b: *Builder, id: BoxId, want: Kind) Allocator.Error!void {
        var list = Relink{ .t = b.t, .parent = id };
        var c = b.t.get(id).first;
        var wrap: BoxId = none;
        var inner: Relink = undefined;
        while (c != none) {
            const next = b.t.get(c).next;
            const k = b.t.get(c).kind;
            const fits = k == want or (want == .row_group and (k == .caption or k == .column));
            if (fits or b.t.get(c).isAbsolute()) {
                if (wrap != none) {
                    inner.finish();
                    try b.fix(wrap);
                    wrap = none;
                }
                list.add(c);
            } else if (wrap != none or !b.blank(c)) {
                if (wrap == none) {
                    wrap = try b.wrapper(id, want, switch (want) {
                        .row_group => .table_row_group,
                        .row => .table_row,
                        else => .table_cell,
                    });
                    inner = .{ .t = b.t, .parent = wrap };
                    list.add(wrap);
                }
                inner.add(c);
            }
            c = next;
        }
        if (wrap != none) {
            inner.finish();
            try b.fix(wrap);
        }
        list.finish();
    }
};

/// Rebuilds a parent's child list from boxes that are already in the tree.
const Relink = struct {
    t: *Tree,
    parent: BoxId,
    first: BoxId = none,
    last: BoxId = none,

    fn add(r: *Relink, id: BoxId) void {
        const b = r.t.get(id);
        b.parent = r.parent;
        b.next = none;
        if (r.last != none) r.t.get(r.last).next = id else r.first = id;
        r.last = id;
    }

    fn finish(r: *Relink) void {
        const p = r.t.get(r.parent);
        p.first = r.first;
        p.last = r.last;
    }
};

fn intAttr(v: ?[]const u8) ?i32 {
    const s = std.mem.trim(u8, v orelse return null, " \t\n");
    var n: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return std.fmt.parseInt(i32, s[0..n], 10) catch null;
}

pub fn formatCounter(a: Allocator, out: *std.ArrayList(u8), v: i32, style: Kw) Allocator.Error!void {
    var buf: [64]u8 = undefined;
    const s: []const u8 = switch (style) {
        .disc => "•",
        .circle => "◦",
        .square => "▪",
        .disclosure_open => "▾",
        .disclosure_closed => "▸",
        .none => "",
        .lower_alpha, .lower_latin => alphabetic(&buf, v, 'a', 26),
        .upper_alpha, .upper_latin => alphabetic(&buf, v, 'A', 26),
        .lower_roman, .upper_roman => roman(&buf, v, style == .upper_roman),
        .lower_greek => blk: {
            if (v < 1 or v > 24) break :blk decimal(&buf, v);
            // Final sigma is not used for counting.
            const cp: u21 = 0x3B1 + @as(u21, @intCast(v)) - 1 + @as(u21, if (v >= 18) 1 else 0);
            const n = std.unicode.utf8Encode(cp, &buf) catch break :blk decimal(&buf, v);
            break :blk buf[0..n];
        },
        .decimal_leading_zero => std.fmt.bufPrint(&buf, "{s}{s}{d}", .{ if (v < 0) "-" else "", if (@abs(v) < 10) "0" else "", @abs(v) }) catch "",
        else => decimal(&buf, v),
    };
    try out.appendSlice(a, s);
}

fn decimal(buf: []u8, v: i32) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "";
}

fn alphabetic(buf: []u8, v: i32, first: u8, base: u32) []const u8 {
    if (v < 1) return decimal(buf, v);
    var n: u32 = @intCast(v);
    var i = buf.len;
    while (n > 0) {
        n -= 1;
        i -= 1;
        buf[i] = first + @as(u8, @intCast(n % base));
        n /= base;
    }
    return buf[i..];
}

fn roman(buf: []u8, v: i32, upper: bool) []const u8 {
    if (v < 1 or v > 3999) return decimal(buf, v);
    const parts = [_]struct { i32, []const u8 }{
        .{ 1000, "m" }, .{ 900, "cm" }, .{ 500, "d" }, .{ 400, "cd" }, .{ 100, "c" }, .{ 90, "xc" },
        .{ 50, "l" },   .{ 40, "xl" },  .{ 10, "x" },  .{ 9, "ix" },   .{ 5, "v" },   .{ 4, "iv" },
        .{ 1, "i" },
    };
    var n = v;
    var i: usize = 0;
    for (parts) |p| while (n >= p[0]) : (n -= p[0]) {
        for (p[1]) |c| {
            buf[i] = if (upper) std.ascii.toUpper(c) else c;
            i += 1;
        }
    };
    return buf[0..i];
}

/// Generate the boxes of a document. The root is a block as wide as the viewport.
pub fn build(arena: Allocator, doc: *const Document, styles: *const css.Styles, images: Images) Allocator.Error!Tree {
    var t: Tree = .{ .arena = arena };
    var b: Builder = .{ .t = &t, .doc = doc, .styles = styles, .images = images };
    t.root = try t.append(none, .{ .kind = .block, .style = &Style.initial, .anonymous = true });
    var c = doc.get(Document.root).first;
    while (c != dom.none) : (c = doc.get(c).next) if (doc.get(c).kind == .element) {
        try b.one(c, Document.root, t.root, 0);
    };
    try b.fix(t.root);
    return t;
}

test "counter styles" {
    const a = std.testing.allocator;
    const cases = .{ .{ 4, Kw.lower_roman, "iv" }, .{ 1994, Kw.upper_roman, "MCMXCIV" }, .{ 28, Kw.lower_alpha, "ab" }, .{ 703, Kw.upper_alpha, "AAA" }, .{ -3, Kw.decimal, "-3" }, .{ 7, Kw.decimal_leading_zero, "07" }, .{ 18, Kw.lower_greek, "σ" } };
    inline for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try formatCounter(a, &out, c[0], c[1]);
        try std.testing.expectEqualStrings(c[2], out.items);
    }
}
