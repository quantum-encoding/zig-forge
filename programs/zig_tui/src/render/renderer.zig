//! Terminal renderer with differential output
//!
//! The application draws a frame into a `Buffer`; `frame` returns the bytes that turn the
//! terminal's current contents (the previous frame) into it, and `render` writes them.
//!
//! - Only cells that changed are written. The cursor moves only when the next changed cell
//!   is not where the last write left it, SGR is sent only when the style changes, and a
//!   changed tail of blanks is one erase-to-end-of-line.
//! - A frame identical to the last, with the cursor where it was, is zero bytes.
//! - The screen is cleared only on the first frame, after `invalidate`, and after a size
//!   change; ordinary frames never clear.
//! - Wide characters are written from their left cell and occupy two columns; a changed
//!   half of a pair repaints the pair, so a terminal that erases the whole wide character
//!   when either half is overwritten ends up with exactly the buffer's cells.
//! - Nothing the terminal would act on leaves the renderer from a cell: C0/C1 controls,
//!   DEL and format characters are written as `?`, and a cell whose character does not
//!   have the width its slot claims is written as `?` too, so the cursor never drifts.
//! - With `sync_output` the frame is wrapped in DEC mode 2026 (synchronized output) so
//!   the terminal shows it at once.

const std = @import("std");
const core = @import("../core/core.zig");
const platform = @import("../platform/platform.zig");

pub const Buffer = core.Buffer;
pub const Cell = core.Cell;
pub const Color = core.Color;
pub const Style = core.Style;
pub const Attrs = core.Attrs;
pub const Position = core.Position;

const width = core.width;

/// Terminal renderer
pub const Renderer = struct {
    /// Bytes of the frame being built (the last frame's after `frame` returns).
    output: std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    /// What the terminal shows now, as far as this renderer knows.
    prev_buffer: ?Buffer,
    /// Terminal cursor after the last byte sent; `cursor_valid` false when unknown
    /// (start, after writing the last column, which leaves a wrap pending).
    cursor_x: u16,
    cursor_y: u16,
    cursor_valid: bool = false,
    /// SGR state the terminal is in.
    current_style: Style,
    /// Where `render` writes.
    term_fd: i32,
    /// Use true color (24-bit) or 256-color
    true_color: bool,
    /// Wrap frames in synchronized-output mode 2026 (set once the terminal says it has it).
    sync_output: bool = false,
    /// Clear the screen before the next full repaint.
    clear_next: bool = true,
    /// Where the application wants the visible cursor after a frame; null hides it.
    app_cursor: ?Position = null,
    /// Cursor visibility the terminal is in (unknown at start: assume visible).
    cursor_shown: bool = true,
    /// Number of full repaints so far (first frame, invalidate, resize).
    full_repaints: u32 = 0,

    const Self = @This();

    /// Create a new renderer
    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .output = .empty,
            .allocator = allocator,
            .prev_buffer = null,
            .cursor_x = 0,
            .cursor_y = 0,
            .current_style = .{},
            .term_fd = platform.stdout_fd,
            .true_color = true,
        };
    }

    /// Clean up resources
    pub fn deinit(self: *Self) void {
        self.output.deinit(self.allocator);
        if (self.prev_buffer) |*buf| {
            buf.deinit();
        }
    }

    /// Render a buffer to the terminal
    pub fn render(self: *Self, buffer: *const Buffer) !void {
        const bytes = try self.frame(buffer);
        if (bytes.len > 0) try platform.writeAll(self.term_fd, bytes);
    }

    /// Build the bytes that turn the terminal into `buffer` and remember `buffer` as what
    /// the terminal now shows. The slice is valid until the next call.
    pub fn frame(self: *Self, buffer: *const Buffer) ![]const u8 {
        self.output.clearRetainingCapacity();

        const full = if (self.prev_buffer) |*prev|
            prev.width != buffer.width or prev.height != buffer.height
        else
            true;

        if (self.sync_output) try self.out("\x1b[?2026h");
        const body_start = self.output.items.len;

        if (full) {
            try self.renderFull(buffer);
            if (self.prev_buffer) |*p| p.deinit();
            self.prev_buffer = try Buffer.init(self.allocator, buffer.width, buffer.height);
        } else {
            try self.renderDiff(buffer, &self.prev_buffer.?);
        }
        @memcpy(self.prev_buffer.?.cells, buffer.cells);

        // Hide the cursor while cells are painted, so it is not seen jumping around.
        if (self.output.items.len != body_start and self.cursor_shown) {
            try self.output.insertSlice(self.allocator, body_start, "\x1b[?25l");
            self.cursor_shown = false;
        }
        try self.placeCursor(buffer.width, buffer.height);

        if (self.output.items.len == body_start) {
            // Nothing changed: send nothing, not even the sync brackets.
            self.output.clearRetainingCapacity();
            return self.output.items;
        }
        if (self.sync_output) try self.out("\x1b[?2026l");
        return self.output.items;
    }

    /// Set where the visible cursor goes after each frame; null hides it.
    pub fn setCursor(self: *Self, pos: ?Position) void {
        self.app_cursor = pos;
    }

    /// Force full redraw on next render
    pub fn invalidate(self: *Self) void {
        if (self.prev_buffer) |*buf| {
            buf.deinit();
            self.prev_buffer = null;
        }
        self.clear_next = true;
        self.cursor_valid = false;
    }

    /// The terminal changed size: its contents are unknown, so the next frame is a full
    /// repaint over a cleared screen.
    pub fn handleResize(self: *Self, w: u16, h: u16) !void {
        _ = w;
        _ = h;
        self.invalidate();
    }

    fn out(self: *Self, bytes: []const u8) !void {
        try self.output.appendSlice(self.allocator, bytes);
    }

    fn renderFull(self: *Self, buffer: *const Buffer) !void {
        self.full_repaints += 1;
        try self.out("\x1b[0m");
        self.current_style = .{};
        // A size change (or a first frame) leaves the screen holding whatever the terminal
        // made of the old contents; start from blank.
        try self.out("\x1b[H\x1b[2J");
        self.cursor_x = 0;
        self.cursor_y = 0;
        self.cursor_valid = true;
        self.clear_next = false;

        var y: u16 = 0;
        while (y < buffer.height) : (y += 1) {
            var x: u16 = 0;
            while (x < buffer.width) {
                const cell = buffer.cells[@as(usize, y) * buffer.width + x];
                if (cell.wide == .wide_spacer) {
                    x += 1;
                    continue;
                }
                // The screen is blank: skip blank default cells instead of writing them.
                if (isBlankDefault(cell)) {
                    x += 1;
                    continue;
                }
                try self.moveTo(x, y, buffer.width);
                x += try self.emitCell(buffer, x, y);
            }
        }
    }

    fn renderDiff(self: *Self, current: *const Buffer, previous: *const Buffer) !void {
        const w = current.width;
        var y: u16 = 0;
        while (y < current.height) : (y += 1) {
            const row = @as(usize, y) * w;
            const cur = current.cells[row .. row + w];
            const prv = previous.cells[row .. row + w];
            var x: u16 = 0;
            while (x < w) {
                const changed = blk: {
                    if (!cur[x].eql(prv[x])) break :blk true;
                    // A head whose spacer changed (or the reverse) repaints the pair.
                    if (cur[x].wide == .wide and x + 1 < w and !cur[x + 1].eql(prv[x + 1])) break :blk true;
                    break :blk false;
                };
                if (!changed) {
                    x += 1;
                    continue;
                }
                if (cur[x].wide == .wide_spacer) {
                    // Its head is unchanged but the spacer differs: repaint from the head.
                    if (x > 0 and cur[x - 1].wide == .wide) {
                        try self.moveTo(x - 1, y, w);
                        x = x - 1 + try self.emitCell(current, x - 1, y);
                    } else {
                        x += 1;
                    }
                    continue;
                }
                // A tail of blanks to the end of the row is one erase.
                if (try self.eraseTail(cur, prv, x, y, w)) break;
                try self.bridgeGap(current, cur, x, y);
                try self.moveTo(x, y, w);
                x += try self.emitCell(current, x, y);
            }
        }
    }

    /// Short run of unchanged cells between the cursor and the next change, in the style
    /// the terminal is already in: writing them again is shorter than a cursor move.
    fn bridgeGap(self: *Self, buffer: *const Buffer, cur: []const Cell, x: u16, y: u16) !void {
        if (!self.cursor_valid or self.cursor_y != y or x <= self.cursor_x or x - self.cursor_x > 3) return;
        var i = self.cursor_x;
        while (i < x) : (i += 1) {
            const c = cur[i];
            if (c.wide != .narrow or !c.style.eql(self.current_style) or c.marks[0] != 0) return;
            if (glyphWidth(c.char) != 1 and c.char != ' ' and c.char != 0) return;
        }
        i = self.cursor_x;
        while (i < x) : (i += 1) _ = try self.emitCell(buffer, i, y);
    }

    /// From `x` to the end of the row every cell is a blank with the default style and at
    /// least a few of them changed: erase to end of line instead of writing them.
    fn eraseTail(self: *Self, cur: []const Cell, prv: []const Cell, x: u16, y: u16, w: u16) !bool {
        var changed: u16 = 0;
        var i = x;
        while (i < w) : (i += 1) {
            if (!isBlankDefault(cur[i])) return false;
            if (!cur[i].eql(prv[i])) changed += 1;
        }
        if (changed < 4) return false;
        try self.moveTo(x, y, w);
        try self.applyStyle(.{});
        try self.out("\x1b[K");
        return true;
    }

    fn isBlankDefault(cell: Cell) bool {
        return cell.wide == .narrow and (cell.char == ' ' or cell.char == 0) and
            cell.marks[0] == 0 and cell.style.eql(.{});
    }

    /// Write the cell at (x, y) with the cursor already there; returns the columns it took.
    fn emitCell(self: *Self, buffer: *const Buffer, x: u16, y: u16) !u16 {
        const w = buffer.width;
        const cell = buffer.cells[@as(usize, y) * w + x];
        try self.applyStyle(cell.style);

        var cols: u16 = 1;
        if (cell.wide == .wide and x + 1 < w) {
            cols = 2;
            const cw = glyphWidth(cell.char);
            if (cw == 2) {
                try self.putCodepoint(cell.char);
                try self.putMarks(cell);
            } else if (cw == 1) {
                // A narrow character in a wide slot: pad so the pair is still two columns.
                try self.putCodepoint(cell.char);
                try self.putMarks(cell);
                try self.out(" ");
            } else {
                try self.out("? ");
            }
        } else {
            const cw = glyphWidth(cell.char);
            if (cell.wide == .wide_spacer or cell.char == 0 or cell.char == ' ') {
                try self.out(" ");
            } else if (cw == 1) {
                try self.putCodepoint(cell.char);
                try self.putMarks(cell);
            } else {
                try self.out("?");
            }
        }

        if (x + cols >= w) {
            // The last column leaves a wrap pending: the next write needs an explicit move.
            self.cursor_valid = false;
        } else {
            self.cursor_x = x + cols;
            self.cursor_y = y;
        }
        return cols;
    }

    /// Width of a printable character, 0 for anything that must not be sent as itself.
    fn glyphWidth(cp: u21) u8 {
        if (width.isControl(cp) or width.isFormat(cp) or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return 0;
        const cw = width.charWidth(cp);
        return cw;
    }

    fn putMarks(self: *Self, cell: Cell) !void {
        for (cell.markSlice()) |m| {
            if (width.isControl(m) or width.isFormat(m)) continue;
            if (width.charWidth(m) != 0) continue;
            try self.putCodepoint(m);
        }
    }

    fn putCodepoint(self: *Self, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch {
            try self.out("?");
            return;
        };
        try self.out(buf[0..len]);
    }

    /// Move the terminal cursor to (x, y) with the shortest sequence that is safe.
    fn moveTo(self: *Self, x: u16, y: u16, w: u16) !void {
        _ = w;
        if (self.cursor_valid and self.cursor_y == y) {
            if (self.cursor_x == x) return;
            if (x > self.cursor_x) {
                const n = x - self.cursor_x;
                if (n == 1) {
                    try self.out("\x1b[C");
                } else {
                    try self.out("\x1b[");
                    try self.appendNumber(n);
                    try self.out("C");
                }
                self.cursor_x = x;
                return;
            }
            if (x == 0) {
                try self.out("\r");
                self.cursor_x = 0;
                return;
            }
        }
        try self.out("\x1b[");
        try self.appendNumber(@as(u32, y) + 1);
        try self.output.append(self.allocator, ';');
        try self.appendNumber(@as(u32, x) + 1);
        try self.output.append(self.allocator, 'H');
        self.cursor_x = x;
        self.cursor_y = y;
        self.cursor_valid = true;
    }

    /// Leave the cursor where the application wants it, shown; or hidden.
    fn placeCursor(self: *Self, w: u16, h: u16) !void {
        if (self.app_cursor) |pos| {
            if (pos.x < w and pos.y < h) {
                try self.moveTo(pos.x, pos.y, w);
                if (!self.cursor_shown) {
                    try self.out("\x1b[?25h");
                    self.cursor_shown = true;
                }
                return;
            }
        }
        if (self.cursor_shown) {
            try self.out("\x1b[?25l");
            self.cursor_shown = false;
        }
    }

    fn applyStyle(self: *Self, style: Style) !void {
        if (self.current_style.eql(style)) return;

        // Turning any attribute off needs a reset (SGR has no portable per-attribute off
        // for all of them); a reset also returns both colors to default.
        const need_reset = (self.current_style.attrs.toU8() & ~style.attrs.toU8()) != 0;
        if (need_reset) {
            try self.out("\x1b[0m");
            self.current_style = .{};
        }

        try self.applyAttrs(style.attrs);
        if (!self.current_style.fg.eql(style.fg)) try self.applyColor(style.fg, false);
        if (!self.current_style.bg.eql(style.bg)) try self.applyColor(style.bg, true);
        self.current_style = style;
    }

    fn applyAttrs(self: *Self, attrs: Attrs) !void {
        const cur = self.current_style.attrs;
        if (attrs.bold and !cur.bold) try self.out("\x1b[1m");
        if (attrs.dim and !cur.dim) try self.out("\x1b[2m");
        if (attrs.italic and !cur.italic) try self.out("\x1b[3m");
        if (attrs.underline and !cur.underline) try self.out("\x1b[4m");
        if (attrs.blink and !cur.blink) try self.out("\x1b[5m");
        if (attrs.reverse and !cur.reverse) try self.out("\x1b[7m");
        if (attrs.hidden and !cur.hidden) try self.out("\x1b[8m");
        if (attrs.strikethrough and !cur.strikethrough) try self.out("\x1b[9m");
    }

    fn applyColor(self: *Self, col: Color, bg: bool) !void {
        switch (col) {
            .default => try self.out(if (bg) "\x1b[49m" else "\x1b[39m"),
            .ansi => |n| {
                const base: u32 = if (n < 8) (if (bg) 40 else 30) else (if (bg) 100 else 90);
                try self.out("\x1b[");
                try self.appendNumber(base + (n & 7));
                try self.out("m");
            },
            .palette => |n| {
                try self.out(if (bg) "\x1b[48;5;" else "\x1b[38;5;");
                try self.appendNumber(n);
                try self.out("m");
            },
            .rgb => |rgb| {
                if (self.true_color) {
                    try self.out(if (bg) "\x1b[48;2;" else "\x1b[38;2;");
                    try self.appendNumber(rgb.r);
                    try self.out(";");
                    try self.appendNumber(rgb.g);
                    try self.out(";");
                    try self.appendNumber(rgb.b);
                    try self.out("m");
                } else {
                    try self.out(if (bg) "\x1b[48;5;" else "\x1b[38;5;");
                    try self.appendNumber(col.to256());
                    try self.out("m");
                }
            },
        }
    }

    fn appendNumber(self: *Self, n: anytype) !void {
        var buf: [10]u8 = undefined;
        var val: u32 = @intCast(n);
        var len: usize = 0;
        if (val == 0) {
            try self.output.append(self.allocator, '0');
            return;
        }
        while (val > 0) {
            buf[len] = @intCast('0' + val % 10);
            val /= 10;
            len += 1;
        }
        var i: usize = 0;
        while (i < len) : (i += 1) {
            try self.output.append(self.allocator, buf[len - 1 - i]);
        }
    }
};

/// Terminal mode management for the controlling terminal (stdin/stdout).
pub const TerminalMode = struct {
    raw: ?platform.RawMode = null,
    fd: i32,

    const Self = @This();

    pub fn init() Self {
        return .{ .fd = platform.stdin_fd };
    }

    /// Enter raw mode (no-op when stdin is not a terminal)
    pub fn enterRaw(self: *Self) !void {
        self.raw = platform.RawMode.enter(self.fd);
    }

    /// Exit raw mode
    pub fn exitRaw(self: *Self) void {
        if (self.raw) |*r| r.restore();
        self.raw = null;
    }

    pub fn enterAltScreen(self: *Self) void {
        _ = self;
        send("\x1b[?1049h");
    }

    pub fn exitAltScreen(self: *Self) void {
        _ = self;
        send("\x1b[?1049l");
    }

    /// Enable mouse tracking (SGR mode)
    pub fn enableMouse(self: *Self) void {
        _ = self;
        send("\x1b[?1000h\x1b[?1002h\x1b[?1006h");
    }

    pub fn disableMouse(self: *Self) void {
        _ = self;
        send("\x1b[?1006l\x1b[?1002l\x1b[?1000l");
    }

    pub fn enableFocus(self: *Self) void {
        _ = self;
        send("\x1b[?1004h");
    }

    pub fn disableFocus(self: *Self) void {
        _ = self;
        send("\x1b[?1004l");
    }

    pub fn enableBracketedPaste(self: *Self) void {
        _ = self;
        send("\x1b[?2004h");
    }

    pub fn disableBracketedPaste(self: *Self) void {
        _ = self;
        send("\x1b[?2004l");
    }

    pub fn clearScreen(self: *Self) void {
        _ = self;
        send("\x1b[2J\x1b[H");
    }

    fn send(seq: []const u8) void {
        platform.writeAll(platform.stdout_fd, seq) catch {};
    }
};

test "Renderer basic" {
    var renderer = Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    var buf = try Buffer.init(std.testing.allocator, 10, 5);
    defer buf.deinit();
    _ = buf.writeStr(0, 0, "Hello", Style.default);
    const bytes = try renderer.frame(&buf);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "Hello") != null);
}

test "audit: control characters in a cell never reach the terminal" {
    var renderer = Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    var buf = try Buffer.init(std.testing.allocator, 3, 1);
    defer buf.deinit();
    buf.set(0, 0, Cell.init(0x07));
    buf.set(1, 0, Cell.init(0x9B));
    try renderer.renderFull(&buf);
    try std.testing.expect(std.mem.indexOfScalar(u8, renderer.output.items, 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, renderer.output.items, "\xC2\x9B") == null);
}

test "an unchanged frame is zero bytes" {
    var renderer = Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    var buf = try Buffer.init(std.testing.allocator, 10, 3);
    defer buf.deinit();
    _ = buf.writeStr(0, 1, "abc", Style.default);
    renderer.setCursor(.{ .x = 3, .y = 1 });
    _ = try renderer.frame(&buf);
    try std.testing.expectEqual(@as(usize, 0), (try renderer.frame(&buf)).len);
    renderer.sync_output = true;
    try std.testing.expectEqual(@as(usize, 0), (try renderer.frame(&buf)).len);
}

test "an ordinary frame never clears the screen; a resize does" {
    var renderer = Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    var a = try Buffer.init(std.testing.allocator, 10, 3);
    defer a.deinit();
    _ = try renderer.frame(&a);
    _ = a.writeStr(0, 0, "x", Style.default);
    const diff = try renderer.frame(&a);
    try std.testing.expect(std.mem.indexOf(u8, diff, "\x1b[2J") == null);
    var b = try Buffer.init(std.testing.allocator, 12, 3);
    defer b.deinit();
    const resized = try renderer.frame(&b);
    try std.testing.expect(std.mem.indexOf(u8, resized, "\x1b[2J") != null);
}

test "synchronized output brackets a frame that has changes" {
    var renderer = Renderer.init(std.testing.allocator);
    defer renderer.deinit();
    renderer.sync_output = true;
    var a = try Buffer.init(std.testing.allocator, 4, 1);
    defer a.deinit();
    _ = a.writeStr(0, 0, "hi", Style.default);
    const bytes = try renderer.frame(&a);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x1b[?2026h"));
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[?2026l"));
}
