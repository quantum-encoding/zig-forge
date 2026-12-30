//! Inline layout: text and inline boxes into lines, around floats.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("box.zig");
const flow = @import("flow.zig");
const fonts_mod = @import("../text.zig");
const css = @import("../css/style.zig");
const unicode = @import("unicode.zig");
const Style = css.Style;
const BoxId = box.BoxId;
const none = box.none;
const Flow = flow.Flow;

/// Inline content of a block, flattened: text with its white space already collapsed.
const Item = union(enum) {
    text: struct { id: BoxId, s: []const u8 },
    open: BoxId,
    close: BoxId,
    atomic: BoxId,
    br: BoxId,
    float: BoxId,
    absolute: BoxId,
};

pub fn fontOf(s: *const Style) fonts_mod.FontId {
    return s.face;
}

/// How far an inline box reaches above and below its baseline, whatever it holds.
pub fn reachOf(fonts: *const fonts_mod.Fonts, s: *const Style) [2]f32 {
    const m = fonts.metrics(fontOf(s), s.font_size);
    return .{ m.ascent, m.descent };
}

pub fn lineHeight(f: *Flow, s: *const Style) f32 {
    return switch (s.line_height) {
        .normal => blk: {
            const m = f.fonts.metrics(fontOf(s), s.font_size);
            break :blk m.ascent + m.descent + m.gap;
        },
        .factor => |k| k * s.font_size,
        .px => |v| v,
    };
}

fn wraps(s: *const Style) bool {
    return switch (s.white_space) {
        .nowrap, .pre => false,
        else => true,
    };
}

fn preserves(s: *const Style) bool {
    return switch (s.white_space) {
        .pre, .pre_wrap, .break_spaces => true,
        else => false,
    };
}

const Collector = struct {
    f: *Flow,
    items: std.ArrayList(Item) = .empty,
    /// The last character collected was a collapsible space.
    space: bool = true,
    column: usize = 0,

    fn run(c: *Collector, parent: BoxId) Allocator.Error!void {
        const t = c.f.t;
        const a = c.f.scratch.allocator();
        var id = t.get(parent).first;
        while (id != none) : (id = t.get(id).next) {
            const b = t.get(id);
            if (b.isAbsolute()) {
                try c.items.append(a, .{ .absolute = id });
                continue;
            }
            if (b.isFloat()) {
                try c.items.append(a, .{ .float = id });
                continue;
            }
            switch (b.kind) {
                .text => {
                    const s = try c.collapse(b.style, b.text);
                    if (s.len > 0) try c.items.append(a, .{ .text = .{ .id = id, .s = s } });
                },
                .br => {
                    try c.items.append(a, .{ .br = id });
                    c.space = true;
                    c.column = 0;
                },
                .@"inline" => {
                    try c.items.append(a, .{ .open = id });
                    try c.run(id);
                    try c.items.append(a, .{ .close = id });
                },
                else => {
                    try c.items.append(a, .{ .atomic = id });
                    c.space = false;
                },
            }
        }
    }

    /// Apply `white-space` and `text-transform` to `s`.
    fn collapse(c: *Collector, style: *const Style, s: []const u8) Allocator.Error![]const u8 {
        const arena = c.f.t.arena;
        const keep = preserves(style);
        const keep_newline = keep or style.white_space == .pre_line;
        if (!keep and style.text_transform == .none and !c.needsWork(s)) {
            if (s.len > 0) c.space = s[s.len - 1] == ' ';
            return s;
        }
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(arena, s.len);
        var i: usize = 0;
        var word_start = c.space;
        while (i < s.len) {
            const ch = s[i];
            switch (ch) {
                ' ', '\t', '\n', 0x0C, '\r' => {
                    word_start = true;
                    i += 1;
                    if (keep_newline and ch == '\n') {
                        // A space before a kept line break goes.
                        if (!keep) while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
                            out.items.len -= 1;
                        };
                        try out.append(arena, '\n');
                        c.space = true;
                        c.column = 0;
                    } else if (keep) {
                        const n: usize = if (ch == '\t') 8 - c.column % 8 else 1;
                        try out.appendNTimes(arena, ' ', n);
                        c.column += n;
                        c.space = false;
                    } else if (!c.space) {
                        try out.append(arena, ' ');
                        c.space = true;
                    }
                },
                else => {
                    const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
                    const end = @min(i + n, s.len);
                    c.space = false;
                    c.column += 1;
                    if (style.text_transform == .none) {
                        try out.appendSlice(arena, s[i..end]);
                    } else {
                        const cp = std.unicode.utf8Decode(s[i..end]) catch 0xFFFD;
                        const up = switch (style.text_transform) {
                            .uppercase => true,
                            .capitalize => word_start,
                            else => false,
                        };
                        const m = if (up) unicode.toUpper(cp) else if (style.text_transform == .lowercase) unicode.toLower(cp) else cp;
                        var b: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(m, &b) catch 0;
                        if (up and cp == 0xDF) try out.appendSlice(arena, "SS") else try out.appendSlice(arena, b[0..len]);
                        if (unicode.isLetter(cp)) word_start = false;
                    }
                    i = end;
                },
            }
        }
        return out.items;
    }

    fn needsWork(c: *const Collector, s: []const u8) bool {
        var space = c.space;
        for (s) |ch| switch (ch) {
            ' ' => {
                if (space) return true;
                space = true;
            },
            '\t', '\n', 0x0C, '\r' => return true,
            else => space = false,
        };
        return false;
    }
};

/// Cuts text at the places a line may end.
const Segments = struct {
    s: []const u8,
    i: usize = 0,
    wrap: bool,
    break_all: bool,

    const Kind = enum { word, space, newline };
    const Segment = struct { kind: Kind, text: []const u8, break_after: bool };

    fn next(g: *Segments) ?Segment {
        if (g.i >= g.s.len) return null;
        const b = g.i;
        if (g.s[b] == '\n') {
            g.i += 1;
            return .{ .kind = .newline, .text = g.s[b..g.i], .break_after = true };
        }
        if (g.s[b] == ' ' and g.wrap) {
            while (g.i < g.s.len and g.s[g.i] == ' ') g.i += 1;
            return .{ .kind = .space, .text = g.s[b..g.i], .break_after = true };
        }
        var prev: u21 = 0;
        var before: u21 = 0;
        while (g.i < g.s.len) {
            const ch = g.s[g.i];
            if (ch == '\n' or (ch == ' ' and g.wrap)) return .{ .kind = .word, .text = g.s[b..g.i], .break_after = false };
            const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            const end = @min(g.i + n, g.s.len);
            const cp = if (ch < 0x80) ch else std.unicode.utf8Decode(g.s[g.i..end]) catch 0xFFFD;
            // The hyphens of `--option` hold on to their word.
            const may = unicode.breakBetween(prev, cp) and (prev != '-' or unicode.isLetter(before));
            if (g.wrap and g.i > b and (may or (g.break_all and !unicode.isMark(cp))))
                return .{ .kind = .word, .text = g.s[b..g.i], .break_after = true };
            before = prev;
            prev = cp;
            g.i = end;
        }
        // Whether the line may break here depends on what follows in the next box; a trailing
        // hyphen or ideograph already allows it.
        return .{ .kind = .word, .text = g.s[b..g.i], .break_after = g.wrap and unicode.breakAfter(prev) };
    }
};

const Piece = struct {
    kind: enum { text, space, open, close, atomic },
    id: BoxId,
    text: []const u8 = "",
    w: f32 = 0,
};

const eps = 0.02;

const Builder = struct {
    f: *Flow,
    /// The block these lines belong to.
    id: BoxId,
    style: *const Style,
    /// Content box: left and top edge from the border box, and width.
    left: f32,
    top: f32,
    width: f32,
    bfc: *flow.Floats,
    /// Border box of the block in its formatting context.
    ox: f32,
    oy: f32,

    y: f32 = 0,
    line: std.ArrayList(Piece) = .empty,
    line_w: f32 = 0,
    /// The line holds something other than spaces and box edges.
    solid: bool = false,
    group: std.ArrayList(Piece) = .empty,
    group_w: f32 = 0,
    /// Space between floats at the line's top, from the content box's left.
    lo: f32 = 0,
    hi: f32 = 0,
    first_line: bool = true,
    pending_floats: std.ArrayList(BoxId) = .empty,
    /// Open inline boxes that paint something, outermost first.
    decorated: std.ArrayList(BoxId) = .empty,
    /// The last line is being finished: it is not justified.
    finishing: bool = false,

    fn alloc(b: *Builder) Allocator {
        return b.f.scratch.allocator();
    }

    fn indent(b: *const Builder) f32 {
        return if (b.first_line) b.style.text_indent.resolve(b.width) else 0;
    }

    fn avail(b: *const Builder) f32 {
        return b.hi - b.lo - b.indent();
    }

    /// Find the room beside the floats at the current height.
    fn measureRoom(b: *Builder) void {
        const h = @max(1, lineHeight(b.f, b.style));
        const r = b.bfc.bounds(b.oy + b.top + b.y, b.oy + b.top + b.y + h, b.ox + b.left, b.ox + b.left + b.width);
        b.lo = r[0] - b.ox - b.left;
        b.hi = r[1] - b.ox - b.left;
    }

    fn push(b: *Builder, p: Piece) Allocator.Error!void {
        try b.group.append(b.alloc(), p);
        b.group_w += p.w;
    }

    fn append(b: *Builder, p: Piece) Allocator.Error!void {
        try b.line.append(b.alloc(), p);
        b.line_w += p.w;
        if (p.kind == .text or p.kind == .atomic) b.solid = true;
    }

    /// Move the group, which must not be split, onto the line, or onto the next one.
    fn flush(b: *Builder) Allocator.Error!void {
        if (b.group.items.len == 0) return;
        if (b.solid and b.line_w + b.group_w > b.avail() + eps) try b.end(false);
        if (!b.solid) while (b.line_w + b.group_w > b.avail() + eps) {
            // Nothing on the line yet: look for more room below the floats.
            const next = b.bfc.nextBottom(b.oy + b.top + b.y) orelse break;
            if (b.lo <= 0 and b.hi >= b.width) break;
            b.y = next - b.oy - b.top;
            b.measureRoom();
        };
        const too_wide = b.line_w + b.group_w > b.avail() + eps;
        for (b.group.items) |p| {
            const s = b.f.t.get(p.id).style;
            if (too_wide and p.kind == .text and (s.break_words or s.break_all)) try b.split(p) else try b.append(p);
        }
        b.group.clearRetainingCapacity();
        b.group_w = 0;
    }

    /// Break a word wherever the line runs out.
    fn split(b: *Builder, p: Piece) Allocator.Error!void {
        const s = b.f.t.get(p.id).style;
        const font = fontOf(s);
        var rest = p.text;
        while (rest.len > 0) {
            var it = fonts_mod.Iterator.init(b.f.fonts, font, s.font_size, rest, s.letter_spacing);
            const room = b.avail() - b.line_w;
            var cut: usize = rest.len;
            var w: f32 = 0;
            while (it.next()) |g| {
                if (it.x > room + eps and (g.at > 0 or b.solid)) {
                    cut = g.at;
                    break;
                }
                w = it.x;
            }
            b.f.work += cut + 1;
            if (cut == 0) {
                try b.end(false);
                continue;
            }
            try b.append(.{ .kind = .text, .id = p.id, .text = rest[0..cut], .w = w });
            rest = rest[cut..];
            if (rest.len > 0) try b.end(false);
        }
    }

    fn text(b: *Builder, id: BoxId, s: []const u8) Allocator.Error!void {
        const style = b.f.t.get(id).style;
        const font = fontOf(style);
        const wrap = wraps(style);
        const keep = preserves(style);
        var g: Segments = .{ .s = s, .wrap = wrap, .break_all = style.break_all };
        b.f.work += s.len;
        while (g.next()) |seg| switch (seg.kind) {
            .newline => {
                try b.flush();
                try b.end(true);
            },
            .space => {
                try b.flush();
                if (!keep and !b.solid) continue;
                const w = b.f.fonts.width(font, style.font_size, seg.text, style.letter_spacing + style.word_spacing);
                if (keep) {
                    try b.append(.{ .kind = .text, .id = id, .text = seg.text, .w = w });
                } else {
                    try b.append(.{ .kind = .space, .id = id, .text = seg.text, .w = w });
                }
            },
            .word => {
                var w = b.f.fonts.width(font, style.font_size, seg.text, style.letter_spacing);
                if (style.word_spacing != 0 and !wrap) w += style.word_spacing * @as(f32, @floatFromInt(std.mem.count(u8, seg.text, " ")));
                try b.push(.{ .kind = .text, .id = id, .text = seg.text, .w = w });
                if (seg.break_after) try b.flush();
            },
        };
    }

    fn open(b: *Builder, id: BoxId) Allocator.Error!void {
        const x = b.f.t.get(id);
        b.f.edges(id, b.width);
        x.y = b.baselineShift(id);
        try b.push(.{ .kind = .open, .id = id, .w = x.margin[3] + x.border[3] + x.padding[3] });
    }

    fn close(b: *Builder, id: BoxId) Allocator.Error!void {
        const x = b.f.t.get(id);
        const p: Piece = .{ .kind = .close, .id = id, .w = x.margin[1] + x.border[1] + x.padding[1] };
        // A closing edge belongs with what came before it.
        if (b.group.items.len > 0) try b.push(p) else try b.append(p);
    }

    /// How far an inline box's baseline sits below its block's; kept in the box's `y`.
    fn baselineShift(b: *const Builder, id: BoxId) f32 {
        const x = b.f.t.get(id);
        const p = b.f.t.get(x.parent);
        const base: f32 = if (p.kind == .@"inline") p.y else 0;
        return base + ownShift(b.f, x.style, p.style);
    }

    fn ownShift(f: *Flow, s: *const Style, parent: *const Style) f32 {
        const lh = lineHeight(f, s);
        const up = s.vertical_shift.resolve(lh);
        return switch (s.vertical_align) {
            .sub => parent.font_size * 0.2,
            .super => -parent.font_size * 0.34,
            else => -up,
        };
    }

    fn atomic(b: *Builder, id: BoxId) Allocator.Error!void {
        const f = b.f;
        f.edges(id, b.width);
        const w = try f.shrinkWidth(id, b.width);
        _ = try f.place(id, w, null, null, null, 0, 0);
        const x = f.t.get(id);
        const wrap = wraps(f.t.get(f.t.get(id).parent).style);
        if (wrap) try b.flush();
        try b.push(.{ .kind = .atomic, .id = id, .w = x.margin[3] + x.w + x.margin[1] });
        if (wrap) try b.flush();
    }

    fn float(b: *Builder, id: BoxId) Allocator.Error!void {
        const f = b.f;
        // Beside the line being built when it fits there, below it otherwise.
        const w = try f.floatWidth(id, b.width);
        const x = f.t.get(id);
        const outer = w + x.margin[1] + x.margin[3];
        const used = b.line_w + b.group_w;
        if (b.solid and used + outer > b.avail() + eps) {
            try b.pending_floats.append(b.alloc(), id);
            return;
        }
        try f.placeFloat(id, w, b.top + b.y, b.left, b.width, b.bfc, b.ox, b.oy);
        b.measureRoom();
    }

    /// Finish the line and start the next.
    fn end(b: *Builder, hard: bool) Allocator.Error!void {
        try b.finish(hard);
        b.line.clearRetainingCapacity();
        b.line_w = 0;
        b.solid = false;
        b.first_line = false;
        for (b.pending_floats.items) |id| {
            const w = try b.f.floatWidth(id, b.width);
            try b.f.placeFloat(id, w, b.top + b.y, b.left, b.width, b.bfc, b.ox, b.oy);
        }
        b.pending_floats.clearRetainingCapacity();
        b.measureRoom();
    }

    const Extent = struct { up: f32, down: f32 };

    /// Room a run of text needs above and below its baseline, line spacing included.
    fn textExtent(b: *Builder, s: *const Style) Extent {
        const m = b.f.fonts.metrics(fontOf(s), s.font_size);
        const lead = (lineHeight(b.f, s) - m.ascent - m.descent) / 2;
        return .{ .up = m.ascent + lead, .down = m.descent + lead };
    }

    fn paints(s: *const Style) bool {
        if (s.background_color.a != 0 or s.background_layers.len > 0) return true;
        for (s.border) |x| if (x.style != .none and x.style != .hidden and x.width > 0) return true;
        return false;
    }

    fn finish(b: *Builder, hard: bool) Allocator.Error!void {
        const f = b.f;
        const t = f.t;
        // Spaces at the end of the line hang off it.
        var n = b.line.items.len;
        var trimmed = false;
        var k = n;
        while (k > 0) {
            k -= 1;
            switch (b.line.items[k].kind) {
                .space => {
                    b.line_w -= b.line.items[k].w;
                    b.line.items[k].w = 0;
                    b.line.items[k].text = "";
                    trimmed = true;
                },
                .open, .close => {},
                else => break,
            }
        }
        while (n > 0 and b.line.items[n - 1].kind == .space) n -= 1;
        const pieces = b.line.items[0..n];

        var visible = b.solid or hard;
        for (pieces) |p| if (p.kind == .open or p.kind == .close) {
            if (p.w != 0) visible = true;
        };
        if (!visible) {
            // A line of nothing but collapsed spaces takes no room, but its boxes still open
            // and close.
            for (pieces) |p| try b.track(p);
            return;
        }
        f.work += pieces.len + b.decorated.items.len + 4;
        if (f.over()) return;

        // Vertical extent.
        const strut = b.textExtent(b.style);
        var up = strut.up;
        var down = strut.down;
        var tallest: f32 = 0;
        var last_id: BoxId = none;
        for (pieces) |p| switch (p.kind) {
            .text => {
                if (p.id == last_id) continue;
                last_id = p.id;
                const x = t.get(p.id);
                const e = b.textExtent(x.style);
                const shift = b.shiftOf(p.id);
                up = @max(up, e.up - shift);
                down = @max(down, e.down + shift);
            },
            .atomic => {
                const x = t.get(p.id);
                const h = x.margin[0] + x.h + x.margin[2];
                switch (x.style.vertical_align) {
                    .top, .bottom => tallest = @max(tallest, h),
                    else => {
                        const e = b.atomicExtent(p.id);
                        up = @max(up, e.up);
                        down = @max(down, e.down);
                    },
                }
            },
            else => {},
        };
        if (tallest > up + down) down = tallest - up;
        const height = up + down;
        const base = b.top + b.y + up;

        // Horizontal position.
        const room = b.avail() - b.line_w;
        var x_at = b.left + b.lo + b.indent();
        var extra: f32 = 0;
        const last = hard or b.finishing;
        switch (b.style.text_align) {
            .right, .end => x_at += @max(0, room),
            .center => x_at += @max(0, room / 2),
            .justify => if (!last and room > 0) {
                var spaces: usize = 0;
                for (pieces) |p| if (p.kind == .space and p.text.len > 0) {
                    spaces += 1;
                };
                if (spaces > 0) extra = room / @as(f32, @floatFromInt(spaces));
            },
            else => {},
        }

        const first_frag: u32 = @intCast(t.frags.items.len);
        const start_x = x_at;
        // Boxes still open from the line before start at its left edge.
        const Open = struct { id: BoxId, frag: u32 };
        var opened: std.ArrayList(Open) = .empty;
        for (b.decorated.items) |id| {
            try opened.append(b.alloc(), .{ .id = id, .frag = @intCast(t.frags.items.len) });
            try t.frags.append(t.arena, b.boxFrag(id, base, x_at, false));
        }
        var run: ?u32 = null;
        for (pieces) |p| {
            switch (p.kind) {
                .text, .space => {
                    if (p.text.len > 0) {
                        const wide = p.w + if (p.kind == .space) extra else 0;
                        // Neighbouring pieces of one text box become a single run.
                        const prev = if (run) |r| &t.frags.items[r] else null;
                        if (prev != null and prev.?.box == p.id and prev.?.text.ptr + prev.?.text.len == p.text.ptr) {
                            prev.?.text = prev.?.text.ptr[0 .. prev.?.text.len + p.text.len];
                            prev.?.w += wide;
                        } else {
                            const s = t.get(p.id).style;
                            const m = f.fonts.metrics(fontOf(s), s.font_size);
                            const bl = base + b.shiftOf(p.id);
                            run = @intCast(t.frags.items.len);
                            try t.frags.append(t.arena, .{ .kind = .text, .box = p.id, .text = p.text, .x = x_at, .y = bl - m.ascent, .w = wide, .h = m.ascent + m.descent, .baseline = bl, .space_extra = extra });
                        }
                        x_at += wide;
                    }
                },
                .atomic => {
                    run = null;
                    const x = t.get(p.id);
                    const h = x.margin[0] + x.h + x.margin[2];
                    const top = switch (x.style.vertical_align) {
                        .top => b.top + b.y,
                        .bottom => b.top + b.y + height - h,
                        else => base - b.atomicExtent(p.id).up,
                    };
                    x.x = x_at + x.margin[3];
                    x.y = top + x.margin[0];
                    try t.frags.append(t.arena, .{ .kind = .atomic, .box = p.id, .x = x.x, .y = x.y, .w = x.w, .h = x.h, .baseline = base });
                    x_at += p.w;
                },
                .open => {
                    const x = t.get(p.id);
                    if (paints(x.style) or x.style.isPositioned()) {
                        try opened.append(b.alloc(), .{ .id = p.id, .frag = @intCast(t.frags.items.len) });
                        try t.frags.append(t.arena, b.boxFrag(p.id, base, x_at + x.margin[3], true));
                        run = null;
                    }
                    x_at += p.w;
                },
                .close => {
                    const x = t.get(p.id);
                    if (opened.items.len > 0 and opened.items[opened.items.len - 1].id == p.id) {
                        const o = opened.pop().?;
                        const fr = &t.frags.items[o.frag];
                        fr.w = x_at + x.padding[1] + x.border[1] - fr.x;
                        fr.ends = true;
                    }
                    x_at += p.w;
                },
            }
            try b.track(p);
        }
        for (opened.items) |o| {
            const fr = &t.frags.items[o.frag];
            fr.w = x_at - fr.x;
        }
        if (trimmed and !hard) if (run) |r| {
            t.frags.items[r].space_after = true;
        };
        try b.f.lines.append(b.alloc(), .{
            .x = start_x,
            .y = b.top + b.y,
            .w = x_at - start_x,
            .h = height,
            .baseline = base,
            .first = first_frag,
            .count = @intCast(t.frags.items.len - first_frag),
            .hard = hard,
        });
        b.y += height;
    }

    fn track(b: *Builder, p: Piece) Allocator.Error!void {
        // Absolute boxes inside a positioned one are placed by where it falls on the line.
        if (p.kind == .open and (paints(b.f.t.get(p.id).style) or b.f.t.get(p.id).style.isPositioned())) try b.decorated.append(b.alloc(), p.id);
        if (p.kind == .close and b.decorated.items.len > 0 and b.decorated.items[b.decorated.items.len - 1] == p.id) b.decorated.items.len -= 1;
    }

    fn shiftOf(b: *const Builder, id: BoxId) f32 {
        const p = b.f.t.get(b.f.t.get(id).parent);
        return if (p.kind == .@"inline") p.y else 0;
    }

    fn boxFrag(b: *Builder, id: BoxId, base: f32, x: f32, starts: bool) box.Frag {
        const n = b.f.t.get(id);
        const m = b.f.fonts.metrics(fontOf(n.style), n.style.font_size);
        const top = base + n.y - m.ascent - n.padding[0] - n.border[0];
        return .{
            .kind = .inline_box,
            .box = id,
            .x = x,
            .y = top,
            .h = m.ascent + m.descent + n.padding[0] + n.border[0] + n.padding[2] + n.border[2],
            .baseline = base + n.y,
            .starts = starts,
        };
    }

    fn atomicExtent(b: *Builder, id: BoxId) Extent {
        const x = b.f.t.get(id);
        const p = b.f.t.get(x.parent);
        const h = x.margin[0] + x.h + x.margin[2];
        const outer = b.shiftOf(id);
        const m = b.f.fonts.metrics(fontOf(p.style), p.style.font_size);
        const up: f32 = switch (x.style.vertical_align) {
            .middle => h / 2 + p.style.font_size * 0.25,
            .text_top => m.ascent,
            .text_bottom => h - m.descent,
            else => blk: {
                // An inline block sits on its last line, unless it clips.
                const has = x.last_baseline >= 0 and x.kind != .replaced and !(x.style.clips() and x.style.overflow_y != .clip and !b.isControl(id));
                const above = if (has) x.margin[0] + x.last_baseline else h;
                // A checkbox or radio button stands on the line, its margin below it.
                const on_line = x.kind == .replaced and x.node != @import("../html/dom.zig").none and b.f.doc.isToggle(x.node);
                break :blk (if (on_line) h - x.margin[2] else above) - ownShift(b.f, x.style, p.style);
            },
        };
        return .{ .up = up - outer, .down = h - up + outer };
    }

    /// Form controls clip their text but still align by it.
    fn isControl(b: *const Builder, id: BoxId) bool {
        const n = b.f.t.get(id).node;
        if (n == @import("../html/dom.zig").none) return false;
        return switch (b.f.doc.get(n).tag) {
            .input, .select, .button => true,
            else => false,
        };
    }
};

/// Lay out the inline content of `id` in a content box at (`left`, `top`) of width `width`.
/// Returns the height of the lines.
pub fn layout(f: *Flow, id: BoxId, left: f32, top: f32, width: f32, bfc: *flow.Floats, ox: f32, oy: f32) Allocator.Error!f32 {
    const t = f.t;
    var c: Collector = .{ .f = f };
    try c.run(id);
    var b: Builder = .{ .f = f, .id = id, .style = t.get(id).style, .left = left, .top = top, .width = width, .bfc = bfc, .ox = ox, .oy = oy };
    const outer_lines = f.lines;
    f.lines = .empty;
    b.measureRoom();
    for (c.items.items) |item| {
        f.work += 1;
        if (f.over()) break;
        switch (item) {
            .text => |x| try b.text(x.id, x.s),
            .open => |x| try b.open(x),
            .close => |x| try b.close(x),
            .atomic => |x| try b.atomic(x),
            .br => |x| {
                try b.flush();
                try b.end(true);
                const clear = t.get(x).style.clear;
                if (clear != .none) if (bfc.clearance(clear)) |y| {
                    b.y = @max(b.y, y - oy - top);
                    b.measureRoom();
                };
            },
            .float => |x| try b.float(x),
            .absolute => |x| {
                const n = t.get(x);
                n.static_x = left + b.lo + if (n.style.display == .block and b.solid) 0 else b.line_w + b.group_w;
                n.static_y = top + b.y;
                try f.absolutes.append(f.t.arena, x);
            },
        }
    }
    try b.flush();
    b.finishing = true;
    if (b.line.items.len > 0) try b.end(false);
    for (b.pending_floats.items) |x| {
        const w = try f.floatWidth(x, width);
        try f.placeFloat(x, w, top + b.y, left, width, bfc, ox, oy);
    }

    const n = t.get(id);
    n.lines = @intCast(t.lines.items.len);
    n.line_count = @intCast(f.lines.items.len);
    try t.lines.appendSlice(t.arena, f.lines.items);
    if (f.lines.items.len > 0) {
        n.first_baseline = f.lines.items[0].baseline;
        n.last_baseline = f.lines.items[f.lines.items.len - 1].baseline;
    }
    f.lines = outer_lines;
    const clamp = n.style.clamp;
    if (clamp > 0 and !n.anonymous and n.line_count > clamp) {
        n.line_count = clamp;
        const last = &t.lines.items[n.lines + clamp - 1];
        last.cut = true;
        n.last_baseline = last.baseline;
        return last.y + last.h - top;
    }
    return b.y;
}

/// Widths of the inline content of `id` with every break taken and with none.
pub fn intrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
    const t = f.t;
    var c: Collector = .{ .f = f };
    try c.run(id);
    var min: f32 = 0;
    var max: f32 = 0;
    var line: f32 = 0;
    var trailing: f32 = 0;
    var word: f32 = 0;
    var floats: f32 = 0;
    const Local = struct {
        fn add(l: *f32, tr: *f32, w: *f32, v: f32) void {
            l.* += v;
            tr.* = 0;
            w.* += v;
        }
    };
    for (c.items.items) |item| {
        f.work += 1;
        if (f.over()) break;
        switch (item) {
            .text => |x| {
                const s = t.get(x.id).style;
                const font = fontOf(s);
                f.work += x.s.len;
                var g: Segments = .{ .s = x.s, .wrap = wraps(s), .break_all = s.break_all };
                while (g.next()) |seg| switch (seg.kind) {
                    .newline => {
                        min = @max(min, word);
                        max = @max(max, line - trailing);
                        line = 0;
                        word = 0;
                        trailing = 0;
                    },
                    .space => {
                        min = @max(min, word);
                        word = 0;
                        const w = f.fonts.width(font, s.font_size, seg.text, s.letter_spacing + s.word_spacing);
                        if (line > 0 or preserves(s)) {
                            line += w;
                            trailing = if (preserves(s)) 0 else w;
                        }
                    },
                    .word => {
                        const w = f.fonts.width(font, s.font_size, seg.text, s.letter_spacing);
                        Local.add(&line, &trailing, &word, w);
                        if (seg.break_after) {
                            min = @max(min, word);
                            word = 0;
                        }
                    },
                };
            },
            .open, .close => |x| {
                f.edges(x, 0);
                const n = t.get(x);
                const i: usize = if (item == .open) 3 else 1;
                line += n.margin[i] + n.border[i] + n.padding[i];
                word += n.margin[i] + n.border[i] + n.padding[i];
            },
            .atomic => |x| {
                const w = try f.outerIntrinsic(x);
                const wrap = wraps(t.get(t.get(x).parent).style);
                if (wrap) {
                    min = @max(min, word);
                    word = 0;
                }
                word += w[0];
                line += w[1];
                trailing = 0;
                if (wrap) {
                    min = @max(min, word);
                    word = 0;
                }
            },
            .br => {
                min = @max(min, word);
                max = @max(max, line - trailing);
                line = 0;
                word = 0;
                trailing = 0;
            },
            .float => |x| {
                const w = try f.outerIntrinsic(x);
                min = @max(min, w[0]);
                floats += w[1];
            },
            .absolute => {},
        }
    }
    min = @max(min, word);
    max = @max(max, line - trailing) + floats;
    return .{ min, @max(min, max) };
}
