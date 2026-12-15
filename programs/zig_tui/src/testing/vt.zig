//! A small, strict VT interpreter for tests: applies bytes a program writes to a terminal to
//! a grid of cells, the way xterm does for the subset below, and records anything else as
//! an error instead of guessing.
//!
//! Printing follows xterm: deferred autowrap (writing the last column leaves the wrap
//! pending until the next printable), a two-column character never splits across rows,
//! overwriting either half of a two-column character blanks the whole character, and
//! combining characters attach to the character before the cursor. Widths come straight
//! from the generated Unicode table (`width_table.zig`), not from the renderer's width
//! policy, so a renderer that disagrees with Unicode about a width shows up as a moved
//! character.
//!
//! Understood: C0 CR LF BS HT BEL; ESC 7/8; CSI CUP/HVP, CUU/CUD/CUF/CUB, CHA, VPA, EL, ED,
//! SGR (0-9, 21-29, 30-49, 38/48 with 5 or 2, 90-107), DECSET/DECRST 25, 1000, 1002,
//! 1004, 1006, 1049, 2004, 2026, DECRQM, DSR 6.

const std = @import("std");
const core = @import("../core/core.zig");
const table = @import("../core/width_table.zig");

const Style = core.Style;
const Color = core.Color;
const Cell = core.Cell;
const Buffer = core.Buffer;

pub const VCell = struct {
    char: u21 = ' ',
    marks: [Cell.max_marks]u21 = .{ 0, 0 },
    wide: Cell.Wide = .narrow,
    style: Style = .{},
};

pub const Vt = struct {
    allocator: std.mem.Allocator,
    w: u16,
    h: u16,
    cells: []VCell,
    cx: u16 = 0,
    cy: u16 = 0,
    pending_wrap: bool = false,
    style: Style = .{},
    saved: struct { x: u16 = 0, y: u16 = 0, style: Style = .{} } = .{},
    cursor_visible: bool = true,
    sync_depth: u8 = 0,
    /// Times an unwanted thing happened: an autowrap, a scroll.
    wraps: u32 = 0,
    scrolls: u32 = 0,
    errors: std.ArrayListUnmanaged(u8) = .empty,

    // parser
    state: enum { ground, esc, csi, osc, utf8 } = .ground,
    params: [16]u32 = @splat(0),
    nparams: u8 = 0,
    private: u8 = 0,
    inter: u8 = 0,
    utf8_buf: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,

    pub fn init(allocator: std.mem.Allocator, w: u16, h: u16) !Vt {
        const cells = try allocator.alloc(VCell, @as(usize, w) * h);
        @memset(cells, .{});
        return .{ .allocator = allocator, .w = w, .h = h, .cells = cells };
    }

    pub fn deinit(self: *Vt) void {
        self.allocator.free(self.cells);
        self.errors.deinit(self.allocator);
    }

    /// The terminal window changed size: content keeps its top-left, the rest is blank
    /// (the renderer clears after a resize, so reflow behaviour does not matter).
    pub fn resize(self: *Vt, w: u16, h: u16) !void {
        const cells = try self.allocator.alloc(VCell, @as(usize, w) * h);
        @memset(cells, .{});
        var y: u16 = 0;
        while (y < @min(h, self.h)) : (y += 1) {
            var x: u16 = 0;
            while (x < @min(w, self.w)) : (x += 1) cells[@as(usize, y) * w + x] = self.cells[@as(usize, y) * self.w + x];
        }
        self.allocator.free(self.cells);
        self.cells = cells;
        self.w = w;
        self.h = h;
        self.cx = @min(self.cx, w - 1);
        self.cy = @min(self.cy, h - 1);
        self.pending_wrap = false;
    }

    pub fn at(self: *const Vt, x: u16, y: u16) VCell {
        return self.cells[@as(usize, y) * self.w + x];
    }

    fn ref(self: *Vt, x: u16, y: u16) *VCell {
        return &self.cells[@as(usize, y) * self.w + x];
    }

    fn fail(self: *Vt, comptime fmt: []const u8, args: anytype) void {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "error";
        self.errors.appendSlice(self.allocator, msg) catch {};
        self.errors.append(self.allocator, '\n') catch {};
    }

    pub fn feed(self: *Vt, bytes: []const u8) void {
        for (bytes) |b| self.byte(b);
    }

    fn byte(self: *Vt, b: u8) void {
        switch (self.state) {
            .ground => {
                if (b == 0x1B) {
                    self.state = .esc;
                } else if (b < 0x20 or b == 0x7F) {
                    self.control(b);
                } else if (b < 0x80) {
                    self.print(b);
                } else {
                    const n = std.unicode.utf8ByteSequenceLength(b) catch {
                        self.fail("invalid UTF-8 lead byte 0x{x}", .{b});
                        return;
                    };
                    self.utf8_buf[0] = b;
                    self.utf8_len = 1;
                    self.utf8_need = n;
                    self.state = .utf8;
                }
            },
            .utf8 => {
                self.utf8_buf[self.utf8_len] = b;
                self.utf8_len += 1;
                if (self.utf8_len == self.utf8_need) {
                    self.state = .ground;
                    const cp = std.unicode.utf8Decode(self.utf8_buf[0..self.utf8_len]) catch {
                        self.fail("invalid UTF-8 sequence", .{});
                        return;
                    };
                    if (cp >= 0x80 and cp < 0xA0) {
                        self.fail("C1 control U+{X:0>4} written as UTF-8", .{cp});
                        return;
                    }
                    self.print(cp);
                }
            },
            .esc => {
                self.state = .ground;
                switch (b) {
                    '[' => {
                        self.state = .csi;
                        self.nparams = 0;
                        self.params = @splat(0);
                        self.private = 0;
                        self.inter = 0;
                    },
                    ']' => self.state = .osc,
                    '7' => self.saved = .{ .x = self.cx, .y = self.cy, .style = self.style },
                    '8' => {
                        self.cx = self.saved.x;
                        self.cy = self.saved.y;
                        self.style = self.saved.style;
                        self.pending_wrap = false;
                    },
                    else => self.fail("unknown ESC {c}", .{b}),
                }
            },
            .osc => {
                if (b == 0x07) self.state = .ground;
                if (b == 0x1B) self.state = .esc;
                self.fail("OSC sequence", .{});
            },
            .csi => {
                if (b >= '0' and b <= '9') {
                    if (self.nparams == 0) self.nparams = 1;
                    const i = self.nparams - 1;
                    if (i < self.params.len) self.params[i] = self.params[i] * 10 + (b - '0');
                } else if (b == ';') {
                    if (self.nparams == 0) self.nparams = 1;
                    if (self.nparams < self.params.len) self.nparams += 1;
                } else if (b == '?' or b == '<' or b == '>' or b == '=') {
                    self.private = b;
                } else if (b >= 0x20 and b < 0x30) {
                    self.inter = b;
                } else if (b >= 0x40 and b <= 0x7E) {
                    self.state = .ground;
                    self.csi(b);
                } else {
                    self.state = .ground;
                    self.fail("bad byte 0x{x} in CSI", .{b});
                }
            },
        }
    }

    fn param(self: *const Vt, i: usize, default: u32) u32 {
        if (i >= self.nparams) return default;
        return if (self.params[i] == 0) default else self.params[i];
    }

    fn control(self: *Vt, b: u8) void {
        switch (b) {
            '\r' => {
                self.cx = 0;
                self.pending_wrap = false;
            },
            '\n' => {
                self.pending_wrap = false;
                self.lineFeed();
            },
            0x08 => {
                self.pending_wrap = false;
                if (self.cx > 0) self.cx -= 1;
            },
            '\t' => {
                self.pending_wrap = false;
                self.cx = @min(self.w - 1, (self.cx / 8 + 1) * 8);
            },
            0x07 => {},
            else => self.fail("control byte 0x{x}", .{b}),
        }
    }

    fn lineFeed(self: *Vt) void {
        if (self.cy + 1 < self.h) {
            self.cy += 1;
            return;
        }
        self.scrolls += 1;
        std.mem.copyForwards(VCell, self.cells[0 .. self.cells.len - self.w], self.cells[self.w..]);
        @memset(self.cells[self.cells.len - self.w ..], .{});
    }

    /// Blank the whole two-column character that covers column x (if any).
    fn breakWide(self: *Vt, x: u16, y: u16) void {
        const c = self.at(x, y);
        switch (c.wide) {
            .narrow => {},
            .wide => {
                self.ref(x, y).* = .{ .style = c.style };
                if (x + 1 < self.w) self.ref(x + 1, y).* = .{ .style = c.style };
            },
            .wide_spacer => {
                self.ref(x, y).* = .{ .style = c.style };
                if (x > 0) self.ref(x - 1, y).* = .{ .style = self.at(x - 1, y).style };
            },
        }
    }

    fn print(self: *Vt, cp: u21) void {
        const w = table.lookup(cp);
        if (w == 0) {
            if (table.isFormat(cp)) {
                self.fail("format character U+{X:0>4} written", .{cp});
                return;
            }
            // Combining: onto the character before the cursor.
            var x = if (self.pending_wrap) self.cx else if (self.cx > 0) self.cx - 1 else {
                self.fail("combining U+{X:0>4} with nothing before it", .{cp});
                return;
            };
            if (self.at(x, self.cy).wide == .wide_spacer and x > 0) x -= 1;
            const c = self.ref(x, self.cy);
            for (&c.marks) |*m| {
                if (m.* == 0) {
                    m.* = cp;
                    return;
                }
            }
            return;
        }
        if (self.pending_wrap) {
            self.wraps += 1;
            self.pending_wrap = false;
            self.cx = 0;
            self.lineFeed();
        }
        if (w == 2 and self.cx + 1 >= self.w) {
            // xterm: a wide character never splits; blank the last column and wrap.
            self.wraps += 1;
            self.breakWide(self.cx, self.cy);
            self.ref(self.cx, self.cy).* = .{ .style = self.style };
            self.cx = 0;
            self.lineFeed();
        }
        self.breakWide(self.cx, self.cy);
        if (w == 2) self.breakWide(self.cx + 1, self.cy);
        self.ref(self.cx, self.cy).* = .{ .char = cp, .style = self.style, .wide = if (w == 2) .wide else .narrow };
        if (w == 2) self.ref(self.cx + 1, self.cy).* = .{ .char = 0, .style = self.style, .wide = .wide_spacer };
        if (self.cx + w >= self.w) {
            self.cx = self.w - 1;
            self.pending_wrap = true;
        } else {
            self.cx += w;
        }
    }

    fn erase(self: *Vt, x0: u16, x1: u16, y: u16) void {
        if (x0 >= x1) return;
        self.breakWide(x0, y);
        self.breakWide(x1 - 1, y);
        var x = x0;
        while (x < x1) : (x += 1) self.ref(x, y).* = .{ .style = .{ .bg = self.style.bg } };
    }

    fn csi(self: *Vt, final: u8) void {
        if (self.private == '?') {
            switch (final) {
                'h', 'l' => {
                    const on = final == 'h';
                    var i: usize = 0;
                    while (i < @max(self.nparams, 1)) : (i += 1) {
                        switch (self.params[i]) {
                            25 => self.cursor_visible = on,
                            2026 => {
                                if (on) {
                                    if (self.sync_depth != 0) self.fail("nested synchronized update", .{});
                                    self.sync_depth = 1;
                                } else {
                                    if (self.sync_depth != 1) self.fail("synchronized update ended twice", .{});
                                    self.sync_depth = 0;
                                }
                            },
                            1000, 1002, 1004, 1006, 1049, 2004 => {},
                            else => self.fail("unknown DEC mode {d}", .{self.params[i]}),
                        }
                    }
                },
                'p' => if (self.inter != '$') self.fail("unknown CSI ? p", .{}),
                else => self.fail("unknown CSI ? {c}", .{final}),
            }
            return;
        }
        if (self.private != 0 or self.inter != 0) {
            self.fail("unknown CSI {c} (private {c} inter {c})", .{ final, self.private, self.inter });
            return;
        }
        switch (final) {
            'H', 'f' => {
                self.cy = @intCast(@min(self.param(0, 1), self.h) - 1);
                self.cx = @intCast(@min(self.param(1, 1), self.w) - 1);
                self.pending_wrap = false;
            },
            'A' => {
                self.cy -|= @intCast(@min(self.param(0, 1), self.h));
                self.pending_wrap = false;
            },
            'B' => {
                self.cy = @intCast(@min(@as(u32, self.cy) + self.param(0, 1), self.h - 1));
                self.pending_wrap = false;
            },
            'C' => {
                self.cx = @intCast(@min(@as(u32, self.cx) + self.param(0, 1), self.w - 1));
                self.pending_wrap = false;
            },
            'D' => {
                self.cx -|= @intCast(@min(self.param(0, 1), self.w));
                self.pending_wrap = false;
            },
            'G' => {
                self.cx = @intCast(@min(self.param(0, 1), self.w) - 1);
                self.pending_wrap = false;
            },
            'd' => {
                self.cy = @intCast(@min(self.param(0, 1), self.h) - 1);
                self.pending_wrap = false;
            },
            'K' => {
                switch (self.param(0, 0)) {
                    0 => self.erase(self.cx, self.w, self.cy),
                    1 => self.erase(0, self.cx + 1, self.cy),
                    2 => self.erase(0, self.w, self.cy),
                    else => self.fail("EL {d}", .{self.params[0]}),
                }
            },
            'J' => {
                const mode = self.param(0, 0);
                var y: u16 = 0;
                while (y < self.h) : (y += 1) {
                    const all = mode == 2 or mode == 3 or (mode == 0 and y > self.cy) or (mode == 1 and y < self.cy);
                    if (all) {
                        self.erase(0, self.w, y);
                    } else if (y == self.cy and mode == 0) {
                        self.erase(self.cx, self.w, y);
                    } else if (y == self.cy and mode == 1) {
                        self.erase(0, self.cx + 1, y);
                    }
                }
            },
            'm' => self.sgr(),
            'n' => if (self.param(0, 0) != 6) self.fail("DSR {d}", .{self.params[0]}),
            else => self.fail("unknown CSI {c}", .{final}),
        }
    }

    fn sgr(self: *Vt) void {
        var i: usize = 0;
        const n = @max(self.nparams, 1);
        while (i < n) : (i += 1) {
            const p = self.params[i];
            switch (p) {
                0 => self.style = .{},
                1 => self.style.attrs.bold = true,
                2 => self.style.attrs.dim = true,
                3 => self.style.attrs.italic = true,
                4 => self.style.attrs.underline = true,
                5 => self.style.attrs.blink = true,
                7 => self.style.attrs.reverse = true,
                8 => self.style.attrs.hidden = true,
                9 => self.style.attrs.strikethrough = true,
                22 => {
                    self.style.attrs.bold = false;
                    self.style.attrs.dim = false;
                },
                23 => self.style.attrs.italic = false,
                24 => self.style.attrs.underline = false,
                25 => self.style.attrs.blink = false,
                27 => self.style.attrs.reverse = false,
                28 => self.style.attrs.hidden = false,
                29 => self.style.attrs.strikethrough = false,
                30...37 => self.style.fg = .{ .ansi = @intCast(p - 30) },
                39 => self.style.fg = .default,
                40...47 => self.style.bg = .{ .ansi = @intCast(p - 40) },
                49 => self.style.bg = .default,
                90...97 => self.style.fg = .{ .ansi = @intCast(p - 90 + 8) },
                100...107 => self.style.bg = .{ .ansi = @intCast(p - 100 + 8) },
                38, 48 => {
                    const col: Color = blk: {
                        if (i + 2 < n and self.params[i + 1] == 5) {
                            const v = self.params[i + 2];
                            i += 2;
                            break :blk .{ .palette = @intCast(v) };
                        }
                        if (i + 4 < n and self.params[i + 1] == 2) {
                            const r = self.params[i + 2];
                            const g = self.params[i + 3];
                            const b = self.params[i + 4];
                            i += 4;
                            break :blk .{ .rgb = .{ .r = @intCast(r), .g = @intCast(g), .b = @intCast(b) } };
                        }
                        self.fail("bad extended color", .{});
                        return;
                    };
                    if (p == 38) self.style.fg = col else self.style.bg = col;
                },
                else => self.fail("unknown SGR {d}", .{p}),
            }
        }
    }

    /// First cell where the screen differs from `buf`, or null when they hold the same
    /// characters, marks, widths and styles.
    pub fn diff(self: *const Vt, buf: *const Buffer) ?struct { x: u16, y: u16 } {
        if (buf.width != self.w or buf.height != self.h) return .{ .x = 0, .y = 0 };
        var y: u16 = 0;
        while (y < self.h) : (y += 1) {
            var x: u16 = 0;
            while (x < self.w) : (x += 1) {
                const v = self.at(x, y);
                const b = buf.get(x, y).?;
                const bchar: u21 = if (b.wide == .wide_spacer) 0 else if (b.char == 0) ' ' else b.char;
                if (v.char != bchar or v.wide != b.wide or !v.style.eql(b.style) or
                    !std.mem.eql(u21, &v.marks, &b.marks)) return .{ .x = x, .y = y };
            }
        }
        return null;
    }

    /// The screen as a golden: size and cursor, the text rows, one style letter per cell,
    /// and the legend of style letters in order of first use.
    pub fn dump(self: *const Vt, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var legend: std.ArrayListUnmanaged(Style) = .empty;
        defer legend.deinit(allocator);

        var line: [64]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&line, "screen {d}x{d} cursor {d},{d} {s}\n", .{
            self.w, self.h, self.cx, self.cy, if (self.cursor_visible) "shown" else "hidden",
        }));
        var y: u16 = 0;
        while (y < self.h) : (y += 1) {
            try out.append(allocator, '|');
            var x: u16 = 0;
            while (x < self.w) : (x += 1) {
                const c = self.at(x, y);
                if (c.wide == .wide_spacer) continue;
                try appendCp(&out, allocator, c.char);
                for (c.marks) |m| if (m != 0) try appendCp(&out, allocator, m);
            }
            try out.appendSlice(allocator, "|\n");
        }
        try out.appendSlice(allocator, "-- styles\n");
        y = 0;
        while (y < self.h) : (y += 1) {
            try out.append(allocator, '|');
            var x: u16 = 0;
            while (x < self.w) : (x += 1) {
                const st = self.at(x, y).style;
                var idx: usize = legend.items.len;
                for (legend.items, 0..) |l, i| {
                    if (l.eql(st)) {
                        idx = i;
                        break;
                    }
                }
                if (idx == legend.items.len) try legend.append(allocator, st);
                try out.append(allocator, letter(idx));
            }
            try out.appendSlice(allocator, "|\n");
        }
        try out.appendSlice(allocator, "-- legend\n");
        for (legend.items, 0..) |st, i| {
            try out.append(allocator, letter(i));
            try out.appendSlice(allocator, " = ");
            try describe(&out, allocator, st);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    /// Just the text rows, trailing blanks trimmed: for assertions that read a screen.
    pub fn text(self: *const Vt, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var y: u16 = 0;
        while (y < self.h) : (y += 1) {
            const start = out.items.len;
            var x: u16 = 0;
            while (x < self.w) : (x += 1) {
                const c = self.at(x, y);
                if (c.wide == .wide_spacer) continue;
                try appendCp(&out, allocator, c.char);
                for (c.marks) |m| if (m != 0) try appendCp(&out, allocator, m);
            }
            while (out.items.len > start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }
};

fn appendCp(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, cp: u21) !void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch {
        try out.append(allocator, '?');
        return;
    };
    try out.appendSlice(allocator, b[0..n]);
}

fn letter(i: usize) u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    return if (i < alphabet.len) alphabet[i] else '#';
}

fn describe(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, st: Style) !void {
    try describeColor(out, allocator, "fg", st.fg);
    try out.append(allocator, ' ');
    try describeColor(out, allocator, "bg", st.bg);
    const names = [_][]const u8{ "bold", "dim", "italic", "underline", "blink", "reverse", "hidden", "strike" };
    const bits = st.attrs.toU8();
    for (names, 0..) |name, i| {
        if (bits & (@as(u8, 1) << @intCast(i)) != 0) {
            try out.append(allocator, ' ');
            try out.appendSlice(allocator, name);
        }
    }
}

fn describeColor(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, name: []const u8, col: Color) !void {
    var buf: [32]u8 = undefined;
    const s = switch (col) {
        .default => try std.fmt.bufPrint(&buf, "{s}=default", .{name}),
        .ansi => |n| try std.fmt.bufPrint(&buf, "{s}=ansi({d})", .{ name, n }),
        .palette => |n| try std.fmt.bufPrint(&buf, "{s}=pal({d})", .{ name, n }),
        .rgb => |c| try std.fmt.bufPrint(&buf, "{s}=rgb({d},{d},{d})", .{ name, c.r, c.g, c.b }),
    };
    try out.appendSlice(allocator, s);
}

test "vt: deferred wrap and wide characters" {
    var vt = try Vt.init(std.testing.allocator, 4, 2);
    defer vt.deinit();
    vt.feed("abcd");
    try std.testing.expect(vt.pending_wrap);
    try std.testing.expectEqual(@as(u32, 0), vt.wraps);
    vt.feed("\x1b[1;2H\u{4E2D}");
    try std.testing.expectEqual(Cell.Wide.wide, vt.at(1, 0).wide);
    vt.feed("\x1b[1;3Hx"); // right half overwritten: the whole character goes
    try std.testing.expectEqual(@as(u21, ' '), vt.at(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'x'), vt.at(2, 0).char);
    try std.testing.expectEqual(@as(usize, 0), vt.errors.items.len);
}

test "vt: unknown sequences are errors, not guesses" {
    var vt = try Vt.init(std.testing.allocator, 4, 1);
    defer vt.deinit();
    vt.feed("\x1b[5n\x1b]0;title\x07");
    try std.testing.expect(vt.errors.items.len > 0);
}
