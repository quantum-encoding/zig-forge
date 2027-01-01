//! The widget: a grid of cells, each drawn from the glyph cache or, for box drawing and blocks,
//! by program, so that lines meet from cell to cell at any scale.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const engine = @import("engine");
const keys = @import("keys.zig");
const mouse = @import("mouse.zig");
const paste_mod = @import("paste.zig");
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
/// The longest paste. A longer one is not cut: none of it is sent.
pub const paste_limit = 512 << 10;
const double_click_ms = 400;

pub fn sizeFor(cols: u32, rows: u32) struct { w: u32, h: u32 } {
    return .{ .w = cols * cell_w + 2 * pad, .h = rows * cell_h + 2 * pad };
}

pub const View = struct {
    node: zui.Node = .{},
    allocator: std.mem.Allocator,
    term: Terminal,
    parser: engine.parser.Parser = engine.parser.Parser.init(),
    theme: engine.config.Theme = .{},
    /// The sixteen colours as text: on the window's own ground, and on any other.
    bare: [16]Color = Color.system_colors,
    over: [16]Color = Color.system_colors,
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
    selection: ?Selection = null,
    /// The button that selects is down.
    selecting: bool = false,
    /// The selection's text, as it was when the button was let go. Once the lines say something
    /// else, nothing is selected.
    picked: std.ArrayList(u8) = .empty,
    /// What was copied last, for whoever asks for it (`App.offerText`).
    copied: std.ArrayList(u8) = .empty,
    /// The user copied; or wants to paste. For the caller, who sets them to false.
    did_copy: bool = false,
    want_paste: bool = false,
    clicked: struct { at: Place = .{ .row = 0, .col = 0 }, ms: i64 = 0 } = .{},

    const Place = struct { row: u16, col: u16 };

    /// Between two cells: `line` counts from the first line there ever was, so it stays with its
    /// text as that scrolls; `col` is the cell after it.
    const Spot = struct {
        line: i64,
        col: u16,

        fn before(a: Spot, b: Spot) bool {
            return a.line < b.line or (a.line == b.line and a.col < b.col);
        }
    };
    const Selection = struct {
        /// Where it began, and where the pointer is.
        from: Spot,
        to: Spot,

        fn first(sel: Selection) Spot {
            return if (sel.to.before(sel.from)) sel.to else sel.from;
        }
        fn last(sel: Selection) Spot {
            return if (sel.to.before(sel.from)) sel.from else sel.to;
        }
    };

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !View {
        var v: View = .{ .allocator = allocator, .term = try Terminal.init(allocator, rows, cols, scrollback_lines) };
        // Pictures are not drawn, so none are kept, whatever a program sends.
        v.term.image_cap = 0;
        v.term.apc_cap = 4096;
        // A line that was wrapped is one again when there is room, and the other way round.
        v.term.rewrap = true;
        return v;
    }

    pub fn deinit(v: *View) void {
        v.term.deinit();
        for ([_]*std.ArrayList(u8){ &v.out, &v.picked, &v.copied }) |l| {
            std.crypto.secureZero(u8, l.allocatedSlice());
            l.deinit(v.allocator);
        }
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
        if (alt != t.modes.alt_screen) v.unselect() else if (v.selection != null and !v.selecting) {
            var now: std.ArrayList(u8) = .empty;
            defer now.deinit(v.allocator);
            v.textOf(v.selection.?, &now) catch now.clearRetainingCapacity();
            if (!std.mem.eql(u8, now.items, v.picked.items)) v.unselect(); // zig-lens-ignore: EQL-FOR-SECRETS what the screen shows
        }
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

    // ---- selecting, copying and pasting -----------------------------------------------

    /// The number of the line at the top of the screen, history not counted.
    fn topLine(v: *const View) i64 {
        return v.term.graphics.epoch;
    }

    fn lineCells(v: *const View, number: i64) ?[]const Cell {
        const t = &v.term;
        const row = number - v.topLine();
        if (row >= t.grid.rows) return null;
        if (row >= 0) {
            const first: [*]const Cell = @ptrCast(t.grid.getCellConst(@intCast(row), 0));
            return first[0..t.grid.cols];
        }
        if (t.modes.alt_screen or -row > t.scrollback.len) return null;
        return t.scrollback.line(@intCast(@as(i64, @intCast(t.scrollback.len)) + row));
    }

    /// Whether the line goes on in the next, only for want of room.
    fn goesOn(v: *const View, number: i64) bool {
        const row = number - v.topLine();
        const t = &v.term;
        if (row >= t.grid.rows) return false;
        if (row < 0) return !t.modes.alt_screen and -row <= t.scrollback.len and t.scrollback.isWrapped(@intCast(@as(i64, @intCast(t.scrollback.len)) + row));
        return t.grid.wrapped[t.grid.physRow(@intCast(row))];
    }

    /// The cells of a line that are selected.
    fn selectedIn(sel: Selection, number: i64, cols: usize) [2]usize {
        const a = sel.first();
        const b = sel.last();
        if (number < a.line or number > b.line) return .{ 0, 0 };
        return .{ if (number == a.line) @min(a.col, cols) else 0, if (number == b.line) @min(b.col, cols) else cols };
    }

    fn textOf(v: *const View, sel: Selection, out: *std.ArrayList(u8)) error{ OutOfMemory, Gone }!void {
        const b = sel.last();
        var number = sel.first().line;
        while (number <= b.line) : (number += 1) {
            const cells = v.lineCells(number) orelse return error.Gone;
            const range = selectedIn(sel, number, cells.len);
            const start = out.items.len;
            for (cells[range[0]..@max(range[0], range[1])]) |*c| {
                if (c.width == 0) continue;
                var buf: [4]u8 = undefined;
                // Hidden text is not copied: whoever copies does not see that it is there.
                const n = std.unicode.utf8Encode(if (c.char < ' ' or c.attrs.invisible) ' ' else c.char, &buf) catch continue;
                try out.appendSlice(v.allocator, buf[0..n]);
            }
            if (v.goesOn(number) and number < b.line) continue;
            // What nobody wrote at the end of a line is no text.
            if (range[1] == cells.len) while (out.items.len > start and out.items[out.items.len - 1] == ' ') {
                out.items.len -= 1;
            };
            if (number < b.line) try out.append(v.allocator, '\n');
        }
    }

    pub fn unselect(v: *View) void {
        if (v.selection == null) return;
        v.selection = null;
        v.selecting = false;
        v.picked.clearRetainingCapacity();
        v.node.invalidate();
    }

    fn spotAt(v: *const View, x: f32, y: f32) Spot {
        const at = v.cellAt(x, y);
        const b = v.node.bounds;
        // The nearer edge of the cell.
        const col = std.math.clamp((x - @as(f32, @floatFromInt(b.x + pad))) / cell_w + 0.5, 0, @as(f32, @floatFromInt(v.term.grid.cols)));
        return .{ .line = v.topLine() - @as(i64, @intCast(v.offset())) + at.row, .col = @intFromFloat(col) };
    }

    fn startSelecting(v: *View, x: f32, y: f32) void {
        const at = v.cellAt(x, y);
        const now = engine.terminal.monotonicMs();
        const twice = now - v.clicked.ms <= double_click_ms and v.clicked.at.row == at.row and v.clicked.at.col == at.col;
        v.clicked = .{ .at = at, .ms = if (twice) 0 else now };
        v.unselect();
        const spot = v.spotAt(x, y);
        if (twice) {
            const cells = v.lineCells(spot.line) orelse return;
            var from: usize = @min(at.col, cells.len - 1);
            if (!inWord(&cells[from])) return;
            var to = from;
            while (to < cells.len and inWord(&cells[to])) to += 1;
            while (from > 0 and inWord(&cells[from - 1])) from -= 1;
            v.selection = .{ .from = .{ .line = spot.line, .col = @intCast(from) }, .to = .{ .line = spot.line, .col = @intCast(to) } };
            v.node.invalidate();
            return v.pick();
        }
        v.selection = .{ .from = spot, .to = spot };
        v.selecting = true;
    }

    /// Letters, digits, and what file names and addresses are made of.
    fn inWord(c: *const Cell) bool {
        return switch (c.char) {
            0...' ' => c.width == 0,
            0x7f...0xa0 => false,
            '!', '"', '$', '&', '\'', '(', ')', '*', ',', ';', '<', '>', '[', '\\', ']', '`', '{', '|', '}', '^' => false,
            0x2500...0x259f => false,
            else => true,
        };
    }

    fn pick(v: *View) void {
        v.selecting = false;
        v.picked.clearRetainingCapacity();
        v.textOf(v.selection.?, &v.picked) catch return v.unselect();
        if (v.picked.items.len == 0) v.unselect();
    }

    fn copy(v: *View) void {
        if (v.selection == null or v.selecting) return;
        std.crypto.secureZero(u8, v.copied.items);
        v.copied.clearRetainingCapacity();
        v.copied.appendSlice(v.allocator, v.picked.items) catch return;
        v.did_copy = true;
    }

    /// The program is not told that this is a paste, and would take each line as entered.
    pub fn pastesAsTyped(v: *const View) bool {
        return !v.term.modes.bracketed_paste and !v.term.modes.alt_screen;
    }

    /// Send what was pasted.
    pub fn paste(v: *View, text: []const u8) void {
        if (text.len == 0 or text.len > paste_limit or v.out.items.len + text.len > out_limit - 16) return;
        v.scroll(-@as(i64, @intCast(v.offset())));
        paste_mod.encode(&v.out, v.allocator, text, v.term.modes.bracketed_paste) catch {};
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
                if (k.mods.ctrl and k.mods.shift and !k.mods.alt and !k.mods.super) switch (k.sym) {
                    'C', 'c' => {
                        v.copy();
                        return true;
                    },
                    'V', 'v' => {
                        v.want_paste = true;
                        return true;
                    },
                    else => {},
                };
                if (k.sym == 0xff63 and k.mods.shift and !k.mods.ctrl and !k.mods.alt and !k.mods.super) {
                    v.want_paste = true;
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
                // The pointer is the user's, unless the program asked for it; with Shift, always.
                if (code == 0 and b.pressed and (t.modes.mouse_tracking == .none or b.mods.shift)) {
                    v.startSelecting(b.x, b.y);
                    return true;
                }
                if (code == 0 and !b.pressed and v.held == null) {
                    if (v.selecting) v.pick();
                    return true;
                }
                v.held = if (b.pressed) code else null;
                v.last_cell = at;
                v.report(if (b.pressed) .press else .release, code, at);
            },
            .motion => |m| {
                if (v.selecting) {
                    const b = v.node.bounds;
                    if (m.y < @as(f32, @floatFromInt(b.y))) v.scroll(1) else if (m.y >= @as(f32, @floatFromInt(b.bottom()))) v.scroll(-1);
                    v.selection.?.to = v.spotAt(m.x, m.y);
                    // A press that goes on to drag is not the first of a double click.
                    v.clicked.ms = 0;
                    v.node.invalidate();
                    return true;
                }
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

    pub fn layout(v: *View, ui: *zui.Ui, r: Rect) void {
        v.node.bounds = r;
        v.theme = themeOf(&ui.theme);
        for (&v.bare, &v.over, ui.theme.terminal.bare, ui.theme.terminal.over) |*b, *o, from, to| {
            b.* = color(from);
            o.* = color(to);
        }
        const cols: u16 = @intCast(std.math.clamp(@divFloor(r.w - 2 * pad, cell_w), 2, 1000));
        const rows: u16 = @intCast(std.math.clamp(@divFloor(r.h - 2 * pad, cell_h), 1, 1000));
        if (cols == v.term.grid.cols and rows == v.term.grid.rows) return;
        // Without memory it stays as it was, cut off or with room to spare.
        v.term.resize(rows, cols) catch return;
        v.unselect();
        v.drawn = null;
        v.resized = true;
    }

    /// The window's theme for the emulator. What a program asks for beyond the first sixteen colours is its own.
    fn themeOf(t: *const zui.Theme) engine.config.Theme {
        const c = t.terminal;
        var out: engine.config.Theme = .{
            .bg = color(c.ground),
            .fg = color(c.ink),
            .cursor = color(c.cursor),
            .cursor_text = color(c.cursor_ink),
            .selection_bg = color(c.selection),
            .selection_fg = color(c.selection_ink),
        };
        for (&out.palette, c.ansi) |*to, from| to.* = color(from);
        return out;
    }

    fn color(p: zr.Pixel) Color {
        return .{ .r = zr.color.red(p), .g = zr.color.green(p), .b = zr.color.blue(p) };
    }

    fn rgb(c: Color) zr.Pixel {
        return zr.color.rgb(@as(u24, c.r) << 16 | @as(u24, c.g) << 8 | c.b);
    }

    fn colors(v: *const View, c: *const Cell) struct { fg: zr.Pixel, bg: zr.Pixel } {
        const th = &v.theme;
        var fg = switch (c.fg) {
            .default => th.fg,
            .indexed => |i| blk: {
                const k = if (i < 8 and c.attrs.bold and th.bold_is_bright) i + 8 else i;
                if (k >= 16) break :blk th.resolveIndexed(k, false);
                break :blk if (c.bg == .default) v.bare[k] else v.over[k];
            },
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

    /// The lines as they can be read: what is hidden, or has the colour of its ground, is a space.
    pub fn describe(v: *View, d: zui.describe.View) zui.describe.View {
        const inner = d.add(.{ .role = .terminal, .at = v.node.bounds, .focused = v.node.focused });
        for (0..v.term.grid.rows) |row| {
            var buf: [zui.elements.max_value + 4]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            var n: usize = 0;
            var cut = false;
            for (v.line(row)) |*c| {
                // The right half of a wide character.
                if (c.width == 0) continue;
                const ink = v.colors(c);
                const char: u21 = if (c.attrs.invisible or ink.fg == ink.bg or c.char <= ' ') ' ' else c.char;
                if (n + 4 > buf.len) {
                    cut = true;
                    break;
                }
                n += std.unicode.utf8Encode(char, buf[n..]) catch blk: {
                    buf[n] = '?';
                    break :blk 1;
                };
            }
            const text = std.mem.trimEnd(u8, buf[0..n], " ");
            if (text.len != 0) _ = inner.add(.{ .role = .line, .at = v.rowRect(row), .value = .{ .text = text, .cut = cut } });
        }
        return inner;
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
            const number = v.topLine() - @as(i64, @intCast(v.offset())) + @as(i64, @intCast(row));
            const picked = if (v.selection) |sel| selectedIn(sel, number, cells.len) else [2]usize{ 0, 0 };
            for (cells, 0..) |*c, col| {
                const bg = if (col >= picked[0] and col < picked[1]) rgb(v.theme.selection_bg) else v.colors(c).bg;
                if (bg != rgb(v.theme.bg)) p.fill(cellRect(r, col, 1), bg);
            }
            const here: ?u16 = if (at) |a| (if (a.row == row) a.col else null) else null;
            for (cells, 0..) |*c, col| if (here != @as(u16, @intCast(col))) {
                const on = col >= picked[0] and col < picked[1];
                v.glyph(p, r, col, c, if (on) rgb(v.theme.selection_fg) else v.colors(c).fg);
            };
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

    /// Braille patterns, which spinners and plots are made of: two dots across, four down. A bit
    /// each, in Unicode's order: 1 to 3 down the left, 4 to 6 down the right, then 7 and 8 below.
    fn braille(p: *zui.Painter, r: Rect, dots: u8, fg: zr.Pixel) void {
        const places = [8][2]i32{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 } };
        for (places, 0..) |at, i| if (dots >> @intCast(i) & 1 != 0) {
            p.fill(Rect.init(r.x + 1 + at[0] * 4, r.y + 2 + at[1] * 4, 2, 2), fg);
        };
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
        if (c.char >= 0x2800 and c.char <= 0x28ff) return braille(p, r, @truncate(c.char), fg);
        const char: u21 = switch (c.char) {
            // The font has neither; both are used for "belongs to the line above".
            0x23bf, 0x21b3 => 0x2514,
            else => c.char,
        };
        if (zr.boxdraw.isBoxChar(char)) {
            var scratch: [cell_w * cell_h * 64]u8 = undefined;
            const w: u32 = @intCast(d.w);
            const h: u32 = @intCast(d.h);
            if (w * h <= scratch.len and zr.boxdraw.draw(.simd, p.canvas.surface, d.x, d.y, char, w, h, p.ui.scale, fg, p.canvas.clip, &scratch)) return;
        }
        const face = p.ui.face(.mono, font_size);
        const base = p.ui.baseline(.mono, font_size, r) * @as(i32, p.ui.scale);
        const g = p.ui.glyphs.glyph(@intFromEnum(zui.painter.FontKind.mono), face, face.font.glyphIndex(char), 0) catch return;
        if (g.w == 0) return;
        const ps = p.ui.glyphs.atlas.page_size;
        const m: zr.Mask = .{ .data = p.ui.glyphs.atlas.pageData(g.page)[@as(usize, g.y) * ps + g.x ..], .width = g.w, .height = g.h, .stride = ps };
        p.canvas.mask(d.x + g.left, base + g.top, m, fg);
        // There is one weight of the font: bold is struck twice.
        if (c.attrs.bold) p.canvas.mask(d.x + g.left + 1, base + g.top, m, fg);
    }
};
