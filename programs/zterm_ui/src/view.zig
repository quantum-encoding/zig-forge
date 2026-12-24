//! The widget: a grid of cells, each drawn from the glyph cache or, for box drawing and blocks,
//! by program, so that lines meet from cell to cell at any scale.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const engine = @import("engine");
const keys = @import("keys.zig");
const mouse = @import("mouse.zig");
const Rect = zr.Rect;
const Terminal = engine.terminal.Terminal;
const Cell = engine.terminal.Cell;
const Color = engine.config.Color;
const sym = zui.event.sym;

/// Logical pixels. JetBrains Mono is 0.6 em wide: 40/3 makes a column exactly 8.
pub const font_size: f32 = 40.0 / 3.0;
pub const cell_w = 8;
pub const cell_h = 18;
pub const pad = 6;

pub const scrollback_lines = 5000;
/// Lines the wheel moves the view by, a click.
const wheel_lines = 3;
/// Longest a program may hold the picture back (DEC 2026).
const sync_limit_ms = 200;
/// Most bytes kept for a program that does not read what is typed.
const out_limit = 1 << 20;

pub fn sizeFor(cols: u32, rows: u32) struct { w: u32, h: u32 } {
    return .{ .w = cols * cell_w + 2 * pad, .h = rows * cell_h + 2 * pad };
}

pub const View = struct {
    node: zui.Node = .{},
    allocator: std.mem.Allocator,
    term: Terminal,
    parser: engine.parser.Parser = engine.parser.Parser.init(),
    theme: engine.config.Theme = .{},
    /// For the program: keys, mouse, and the terminal's answers. The caller sends it.
    out: std.ArrayList(u8) = .empty,
    /// The grid has a new size, which the pseudo-terminal must be told.
    resized: bool = true,
    /// The window has the keyboard.
    active: bool = false,
    /// The cursor as it was drawn last, to repaint what it leaves.
    drawn: ?struct { at: Place, shape: u8 } = null,
    /// Wheel clicks not yet worth a line.
    wheel: f32 = 0,
    held: ?u16 = null,
    last_cell: ?Place = null,

    const Place = struct { row: u16, col: u16 };

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !View {
        var v: View = .{ .allocator = allocator, .term = try Terminal.init(allocator, rows, cols, scrollback_lines) };
        // Pictures are not drawn, so none are kept, whatever a program sends.
        v.term.image_cap = 0;
        v.term.apc_cap = 4096;
        return v;
    }

    pub fn deinit(v: *View) void {
        v.term.deinit();
        std.crypto.secureZero(u8, v.out.allocatedSlice());
        v.out.deinit(v.allocator);
    }

    pub fn widget(v: *View) zui.Widget {
        return zui.widget.make(View, v);
    }

    pub fn focusable(_: *View) bool {
        return true;
    }

    // ---- what the program prints ------------------------------------------------------

    pub fn feed(v: *View, bytes: []const u8) void {
        const t = &v.term;
        const top = t.graphics.epoch;
        const alt = t.modes.alt_screen;
        const back = v.offset();
        var i: usize = 0;
        while (i < bytes.len) {
            if (v.parser.state == .ground and t.asciiPassThrough()) {
                var end = i;
                while (end < bytes.len and bytes[end] >= 0x20 and bytes[end] < 0x7f) end += 1;
                if (end > i) {
                    t.putPrintableRun(bytes[i..end]);
                    i = end;
                    continue;
                }
            }
            engine.parser.applyAction(t, v.parser.feed(bytes[i]));
            i += 1;
        }
        // Who is reading further up stays there while lines are added below.
        if (alt != t.modes.alt_screen) {
            v.node.invalidate();
        } else if (back > 0) {
            const added: usize = @intCast(@max(0, t.graphics.epoch - top));
            t.scrollback_offset = @min(back + added, t.scrollback.len);
            // The oldest line there is may have gone from under them.
            if (t.scrollback_offset != back + added) v.node.invalidate();
        }
        if (t.resp_len > 0) {
            v.send(t.resp_pending[0..t.resp_len]);
            t.resp_len = 0;
        }
        // Not taken: a program in here must not set the clipboard unasked.
        t.clearClipboard();
        t.graphics_freed.clearRetainingCapacity();
        v.refresh();
    }

    /// Milliseconds until a picture a program holds back is shown anyway; null: none is.
    pub fn wait(v: *const View) ?u64 {
        const t = &v.term;
        if (!t.modes.synchronized) return null;
        return @intCast(@max(0, sync_limit_ms - (engine.terminal.monotonicMs() - t.sync_began_ms)));
    }

    /// Damage what changed since it was last drawn.
    pub fn refresh(v: *View) void {
        const t = &v.term;
        if (v.wait()) |ms| if (ms > 0) return;
        const back = v.offset();
        var row: u16 = 0;
        while (row < t.grid.rows) : (row += 1) if (t.isDirty(row)) v.damageRow(@as(usize, row) + back);
        t.clearDirty();
        const at = v.cursor();
        const same = if (v.drawn) |d| (if (at) |a| d.at.row == a.row and d.at.col == a.col and d.shape == t.cursor_shape else false) else at == null;
        if (!same) {
            if (v.drawn) |d| v.damageRow(d.at.row);
            if (at) |a| v.damageRow(a.row);
        }
    }

    fn damageRow(v: *View, row: usize) void {
        if (row >= v.term.grid.rows) return;
        if (v.node.ui) |u| u.damage(v.rowRect(row));
    }

    fn rowRect(v: *const View, row: usize) Rect {
        const b = v.node.bounds;
        return Rect.init(b.x, b.y + pad + @as(i32, @intCast(row * cell_h)), b.w, cell_h);
    }

    /// Lines the view is scrolled back by.
    pub fn offset(v: *const View) usize {
        const t = &v.term;
        return if (t.modes.alt_screen) 0 else @min(t.scrollback_offset, t.scrollback.len);
    }

    fn cursor(v: *const View) ?Place {
        const t = &v.term;
        if (!t.modes.cursor_visible) return null;
        const row = @as(usize, t.cursor.row) + v.offset();
        if (row >= t.grid.rows) return null;
        return .{ .row = @intCast(row), .col = @min(t.cursor.col, t.grid.cols - 1) };
    }

    pub fn setActive(v: *View, on: bool) void {
        if (v.active == on) return;
        v.active = on;
        if (v.term.modes.focus_events) v.send(if (on) "\x1b[I" else "\x1b[O");
        if (v.drawn) |d| v.damageRow(d.at.row);
    }

    // ---- what the user does -----------------------------------------------------------

    fn send(v: *View, bytes: []const u8) void {
        if (v.out.items.len + bytes.len > out_limit) return;
        v.out.appendSlice(v.allocator, bytes) catch {};
    }

    /// `n` bytes of `out` were sent.
    pub fn sent(v: *View, n: usize) void {
        const left = v.out.items.len - n;
        std.mem.copyForwards(u8, v.out.items[0..left], v.out.items[n..]);
        // What was typed may be a password.
        std.crypto.secureZero(u8, v.out.items[left..]);
        v.out.items.len = left;
    }

    /// Scroll the view, up (back in time) with a positive number of lines.
    pub fn scroll(v: *View, lines: i64) void {
        const t = &v.term;
        if (t.modes.alt_screen) return;
        const now: i64 = @intCast(v.offset());
        const to: usize = @intCast(std.math.clamp(now + lines, 0, @as(i64, @intCast(t.scrollback.len))));
        if (to == t.scrollback_offset) return;
        t.scrollback_offset = to;
        v.node.invalidate();
    }

    fn cellAt(v: *const View, x: f32, y: f32) Place {
        const b = v.node.bounds;
        const col = (@as(i64, @intFromFloat(@floor(x))) - b.x - pad);
        const row = (@as(i64, @intFromFloat(@floor(y))) - b.y - pad);
        return .{
            .col = @intCast(std.math.clamp(@divFloor(col, cell_w), 0, @as(i64, v.term.grid.cols) - 1)),
            .row = @intCast(std.math.clamp(@divFloor(row, cell_h), 0, @as(i64, v.term.grid.rows) - 1)),
        };
    }

    fn report(v: *View, kind: mouse.Kind, button: u8, at: Place) void {
        var b: [mouse.max]u8 = undefined;
        v.send(mouse.encode(&b, &v.term.modes, .{ .kind = kind, .button = button, .row = at.row, .col = at.col }));
    }

    pub fn event(v: *View, _: *zui.Ui, e: zui.Event) bool {
        const t = &v.term;
        switch (e) {
            .key => |k| {
                const page: i64 = @max(1, @as(i64, t.grid.rows) - 1);
                if (k.mods.shift and !t.modes.alt_screen and (k.sym == sym.page_up or k.sym == sym.page_down)) {
                    v.scroll(if (k.sym == sym.page_up) page else -page);
                    return true;
                }
                var b: [keys.max]u8 = undefined;
                defer std.crypto.secureZero(u8, &b);
                const s = keys.encode(&b, k, .{ .app_cursor = t.modes.app_cursor });
                if (s.len == 0) return true;
                // Typing is about what is at the bottom.
                v.scroll(-@as(i64, @intCast(v.offset())));
                v.send(s);
            },
            .button => |b| {
                const code: u8 = switch (b.button) {
                    zui.event.button_left => 0,
                    zui.event.button_right => 2,
                    0x112 => 1,
                    else => return true,
                };
                const at = v.cellAt(b.x, b.y);
                v.held = if (b.pressed) code else null;
                v.last_cell = at;
                v.report(if (b.pressed) .press else .release, code, at);
            },
            .motion => |m| {
                const at = v.cellAt(m.x, m.y);
                if (v.last_cell) |l| if (l.row == at.row and l.col == at.col) return true;
                v.last_cell = at;
                v.report(.move, if (v.held) |h| @intCast(h) else 3, at);
            },
            .scroll => |s| {
                v.wheel += s.dy * wheel_lines;
                const lines: i64 = @intFromFloat(@trunc(v.wheel));
                v.wheel -= @floatFromInt(lines);
                const up = lines < 0;
                const n = @min(@abs(lines), 64);
                if (t.modes.mouse_tracking != .none) {
                    for (0..n) |_| v.report(.press, if (up) 64 else 65, v.cellAt(s.x, s.y));
                } else if (t.modes.alt_screen) {
                    // A program that shows pages of its own, and asked for no mouse.
                    const key: zui.event.Key = .{ .sym = if (up) sym.up else sym.down };
                    var b: [keys.max]u8 = undefined;
                    for (0..n) |_| v.send(keys.encode(&b, key, .{ .app_cursor = t.modes.app_cursor }));
                } else v.scroll(-lines);
            },
            .leave => {},
        }
        return true;
    }

    // ---- drawing ----------------------------------------------------------------------

    pub fn measure(v: *View, _: *zui.Ui) zui.widget.Size {
        const s = sizeFor(v.term.grid.cols, v.term.grid.rows);
        return .{ .w = s.w, .h = s.h };
    }

    pub fn layout(v: *View, _: *zui.Ui, r: Rect) void {
        v.node.bounds = r;
        const cols: u16 = @intCast(std.math.clamp(@divFloor(r.w - 2 * pad, cell_w), 2, 1000));
        const rows: u16 = @intCast(std.math.clamp(@divFloor(r.h - 2 * pad, cell_h), 1, 1000));
        if (cols == v.term.grid.cols and rows == v.term.grid.rows) return;
        // Without memory it stays as it was, cut off or with room to spare.
        v.term.resize(rows, cols) catch return;
        v.drawn = null;
        v.resized = true;
    }

    fn rgb(c: Color) zr.Pixel {
        return zr.color.rgb(@as(u24, c.r) << 16 | @as(u24, c.g) << 8 | c.b);
    }

    fn colors(v: *const View, c: *const Cell) struct { fg: zr.Pixel, bg: zr.Pixel } {
        const th = &v.theme;
        var fg = switch (c.fg) {
            .default => th.fg,
            .indexed => |i| th.resolveIndexed(i, c.attrs.bold),
            .rgb => |x| x,
        };
        var bg = switch (c.bg) {
            .default => th.bg,
            .indexed => |i| th.resolveIndexed(i, false),
            .rgb => |x| x,
        };
        if (c.attrs.inverse) std.mem.swap(Color, &fg, &bg);
        if (c.attrs.dim) fg = .{ .r = mix(fg.r, bg.r), .g = mix(fg.g, bg.g), .b = mix(fg.b, bg.b) };
        return .{ .fg = rgb(fg), .bg = rgb(bg) };
    }

    fn mix(a: u8, b: u8) u8 {
        return @intCast((@as(u16, a) * 3 + @as(u16, b) * 2) / 5);
    }

    /// The cells of a row of the view: history above, the screen below.
    fn line(v: *const View, row: usize) []const Cell {
        const t = &v.term;
        const back = v.offset();
        if (row < back) return t.scrollback.line(t.scrollback.len - back + row);
        const r: u16 = @intCast(row - back);
        const first: [*]const Cell = @ptrCast(t.grid.getCellConst(r, 0));
        return first[0..t.grid.cols];
    }

    pub fn paint(v: *View, p: *zui.Painter) void {
        const b = v.node.bounds;
        p.fill(b, rgb(v.theme.bg));
        const at = v.cursor();
        for (0..v.term.grid.rows) |row| {
            const r = v.rowRect(row);
            if (!p.visible(r)) continue;
            const cells = v.line(row);
            // Grounds first: a glyph may reach into the next cell.
            for (cells, 0..) |*c, col| {
                const bg = v.colors(c).bg;
                if (bg != rgb(v.theme.bg)) p.fill(cellRect(r, col, 1), bg);
            }
            const here: ?u16 = if (at) |a| (if (a.row == row) a.col else null) else null;
            for (cells, 0..) |*c, col| if (here != @as(u16, @intCast(col))) v.glyph(p, r, col, c, v.colors(c).fg);
            if (here) |col| v.paintCursor(p, r, col, &cells[col]);
        }
        v.drawn = if (at) |a| .{ .at = a, .shape = v.term.cursor_shape } else null;
    }

    fn cellRect(row: Rect, col: usize, wide: i32) Rect {
        return Rect.init(row.x + pad + @as(i32, @intCast(col * cell_w)), row.y, cell_w * wide, cell_h);
    }

    fn paintCursor(v: *View, p: *zui.Painter, row: Rect, col: u16, c: *const Cell) void {
        const r = cellRect(row, col, @max(1, c.width));
        const ink = rgb(v.theme.cursor);
        if (!v.active) {
            v.glyph(p, row, col, c, v.colors(c).fg);
            return p.border(r, 0, 1, ink);
        }
        switch (v.term.cursor_shape) {
            0 => {
                p.fill(r, ink);
                v.glyph(p, row, col, c, rgb(v.theme.cursor_text));
            },
            1 => {
                v.glyph(p, row, col, c, v.colors(c).fg);
                p.fill(Rect.init(r.x, @intCast(r.bottom() - 2), r.w, 2), ink);
            },
            else => {
                v.glyph(p, row, col, c, v.colors(c).fg);
                p.fill(Rect.init(r.x, r.y, 2, r.h), ink);
            },
        }
    }

    fn glyph(v: *View, p: *zui.Painter, row: Rect, col: usize, c: *const Cell, fg: zr.Pixel) void {
        _ = v;
        if (c.attrs.invisible) return;
        const r = cellRect(row, col, @max(1, c.width));
        if (c.attrs.underline) p.fill(Rect.init(r.x, @intCast(r.bottom() - 2), r.w, 1), fg);
        if (c.attrs.strikethrough) p.fill(Rect.init(r.x, r.y + cell_h / 2, r.w, 1), fg);
        if (c.char <= ' ') return;
        const d = p.dev(r);
        if (d.intersect(p.canvas.clip).isEmpty()) return;
        if (zr.boxdraw.isBoxChar(c.char)) {
            var scratch: [cell_w * cell_h * 64]u8 = undefined;
            const w: u32 = @intCast(d.w);
            const h: u32 = @intCast(d.h);
            if (w * h <= scratch.len and zr.boxdraw.draw(.simd, p.canvas.surface, d.x, d.y, c.char, w, h, p.ui.scale, fg, p.canvas.clip, &scratch)) return;
        }
        const face = p.ui.face(.mono, font_size);
        const base = p.ui.baseline(.mono, font_size, r) * @as(i32, p.ui.scale);
        const g = p.ui.glyphs.glyph(@intFromEnum(zui.painter.FontKind.mono), face, face.font.glyphIndex(c.char), 0) catch return;
        if (g.w == 0) return;
        const ps = p.ui.glyphs.atlas.page_size;
        const m: zr.Mask = .{ .data = p.ui.glyphs.atlas.pageData(g.page)[@as(usize, g.y) * ps + g.x ..], .width = g.w, .height = g.h, .stride = ps };
        p.canvas.mask(d.x + g.left, base + g.top, m, fg);
        // There is one weight of the font: bold is struck twice.
        if (c.attrs.bold) p.canvas.mask(d.x + g.left + 1, base + g.top, m, fg);
    }
};
