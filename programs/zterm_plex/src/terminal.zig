//! Terminal Emulator
//!
//! Virtual terminal implementation supporting VT100/ANSI escape sequences.
//! Each pane contains one of these to track terminal state.

const std = @import("std");
const config = @import("config.zig");
const Color = config.Color;
const gfx = @import("graphics.zig");

/// Cell attributes (packed for memory efficiency)
pub const CellAttrs = packed struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,

    pub const default: CellAttrs = .{};

    pub fn eql(self: CellAttrs, other: CellAttrs) bool {
        return @as(u8, @bitCast(self)) == @as(u8, @bitCast(other));
    }
};

/// Terminal cell
pub const Cell = struct {
    /// Unicode codepoint (21 bits, max 0x10FFFF)
    char: u21 = ' ',

    /// Foreground color (indexed or RGB)
    fg: CellColor = .{ .default = {} },

    /// Background color (indexed or RGB)
    bg: CellColor = .{ .default = {} },

    /// Text attributes
    attrs: CellAttrs = .{},

    /// Width (1 or 2 for wide characters)
    width: u2 = 1,

    pub const default: Cell = .{};

    pub fn eql(self: *const Cell, other: *const Cell) bool {
        return self.char == other.char and
            self.fg.eql(other.fg) and
            self.bg.eql(other.bg) and
            self.attrs.eql(other.attrs) and
            self.width == other.width;
    }
};

/// Cell color (can be default, indexed 256, or RGB)
pub const CellColor = union(enum) {
    default: void,
    indexed: u8,
    rgb: Color,

    pub fn eql(self: CellColor, other: CellColor) bool {
        return switch (self) {
            .default => other == .default,
            .indexed => |i| switch (other) {
                .indexed => |j| i == j,
                else => false,
            },
            .rgb => |c| switch (other) {
                .rgb => |d| c.r == d.r and c.g == d.g and c.b == d.b,
                else => false,
            },
        };
    }

    pub fn toColor(self: CellColor, default_color: Color) Color {
        return switch (self) {
            .default => default_color,
            .indexed => |i| Color.from256(i),
            .rgb => |c| c,
        };
    }
};

/// Cursor state
pub const Cursor = struct {
    row: u16 = 0,
    col: u16 = 0,
    visible: bool = true,
    style: Style = .block,

    pub const Style = enum {
        block,
        underline,
        bar,
    };
};

/// Longest working directory an OSC 7 report may set.
pub const CWD_CAP: usize = std.fs.max_path_bytes;

/// Most bytes of one OSC 52 payload ("Pc;Pd", Pd = base64): 128 KiB of
/// base64 is ~96 KiB of text. A longer payload is dropped whole, so an
/// application cannot make the emulator allocate without bound.
pub const CLIPBOARD_CAP: usize = 128 * 1024;

/// Reply-queue capacity. A CPR is ~10 bytes and a DA ~9, so 64 holds a burst
/// of several queries between host drains without ever reallocating.
pub const RESP_CAPACITY = 64;

/// Largest APC buffer a pane keeps between strings; a bigger one, grown for
/// one large image, is freed when that string ends.
const APC_KEEP_BYTES: usize = 256 * 1024;

/// Saved cursor state (for ESC 7 / ESC 8)
pub const SavedCursor = struct {
    row: u16,
    col: u16,
    attrs: CellAttrs,
    fg: CellColor,
    bg: CellColor,
    origin_mode: bool,
    autowrap: bool,
    /// DECSC saves the deferred-wrap state too (xterm: DECRC restores it).
    pending_wrap: bool = false,
    /// And the character sets: G0-G3 designations and which is in GL/GR
    /// (a TUI saves the cursor, draws a box in line drawing, restores).
    charsets: [4]Charset = .{ .ascii, .ascii, .ascii, .ascii },
    gl: CharsetSlot = .g0,
    gr: CharsetSlot = .g1,
};

/// Scroll region
pub const ScrollRegion = struct {
    top: u16,
    bottom: u16,
};

/// Monotonic milliseconds (std.time.milliTimestamp is gone in Zig 0.16; this
/// matches the clock_gettime pattern used across the repo). Monotonic on
/// purpose: the 2026 sync timeout must not jump with wall-clock changes.
pub fn monotonicMs() i64 {
    if (@import("builtin").os.tag == .windows) return @import("sys.zig").monotonicMs();
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(@as(i128, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000));
}

/// Terminal modes
pub const Modes = struct {
    /// Application cursor keys (DECCKM)
    app_cursor: bool = false,
    /// Application keypad (DECKPAM/DECKPNM)
    app_keypad: bool = false,
    /// Origin mode (DECOM)
    origin: bool = false,
    /// Auto wrap mode (DECAWM)
    autowrap: bool = true,
    /// Cursor visible (DECTCEM)
    cursor_visible: bool = true,
    /// Alternate screen buffer
    alt_screen: bool = false,
    /// Bracketed paste mode
    bracketed_paste: bool = false,
    /// Mouse tracking modes
    mouse_tracking: MouseMode = .none,
    /// SGR extended mouse encoding (DEC 1006) — how wheel/button events are
    /// serialized when mouse_tracking is on.
    mouse_sgr: bool = false,
    /// Focus events
    focus_events: bool = false,
    /// Synchronized output (DEC 2026): the app is mid-repaint and the host
    /// must not present the grid until the closing `?2026l` (or a timeout —
    /// see zterm_sync_suppressed). Claude Code wraps EVERY frame in a 2026
    /// pair; painting between them shows half-erased rows and duplicated
    /// composer blocks (goal 556D61CB defects #4/#5).
    synchronized: bool = false,

    pub const MouseMode = enum {
        none,
        x10, // Button press only
        normal, // Button press and release
        button, // Button events + motion while pressed
        any, // All motion events
    };
};

/// Character set designations
pub const CharsetSlot = enum(u2) {
    g0 = 0,
    g1 = 1,
    g2 = 2,
    g3 = 3,
};

pub const Charset = enum {
    ascii,
    dec_special, // DEC Special Graphics (line drawing)
    uk,

    /// The set a designation's final byte names (`ESC ( F` and friends):
    /// `B` US ASCII, `0` DEC Special Graphics, `A` UK. Null for any other
    /// (national sets, 96-character sets): the designation is ignored.
    pub fn fromFinal(final: u8) ?Charset {
        return switch (final) {
            'B' => .ascii,
            '0' => .dec_special,
            'A' => .uk,
            else => null,
        };
    }

    /// What `c` prints as in this set. Only 0x23 (UK) and 0x5F..0x7E (DEC
    /// Special Graphics) differ from ASCII.
    ///
    /// Anchor: the VT100 Special Graphics table as the `vte` crate maps it
    /// (vte 0.14.1 src/ansi.rs `StandardCharset::map`, Alacritty's parser);
    /// the Unicode names of the targets (HORIZONTAL SCAN LINE-1/3/7/9, SYMBOL
    /// FOR HORIZONTAL TABULATION, …) match the glyphs the VT100 draws.
    pub fn map(self: Charset, c: u21) u21 {
        return switch (self) {
            .ascii => c,
            .uk => if (c == '#') 0x00A3 else c, // £
            .dec_special => switch (c) {
                '_' => ' ',
                '`' => 0x25C6, // ◆
                'a' => 0x2592, // ▒
                'b' => 0x2409, // ␉
                'c' => 0x240C, // ␌
                'd' => 0x240D, // ␍
                'e' => 0x240A, // ␊
                'f' => 0x00B0, // °
                'g' => 0x00B1, // ±
                'h' => 0x2424, // ␤
                'i' => 0x240B, // ␋
                'j' => 0x2518, // ┘
                'k' => 0x2510, // ┐
                'l' => 0x250C, // ┌
                'm' => 0x2514, // └
                'n' => 0x253C, // ┼
                'o' => 0x23BA, // ⎺
                'p' => 0x23BB, // ⎻
                'q' => 0x2500, // ─
                'r' => 0x23BC, // ⎼
                's' => 0x23BD, // ⎽
                't' => 0x251C, // ├
                'u' => 0x2524, // ┤
                'v' => 0x2534, // ┴
                'w' => 0x252C, // ┬
                'x' => 0x2502, // │
                'y' => 0x2264, // ≤
                'z' => 0x2265, // ≥
                '{' => 0x03C0, // π
                '|' => 0x2260, // ≠
                '}' => 0x00A3, // £
                '~' => 0x00B7, // ·
                else => c,
            },
        };
    }
};

/// Ring buffer for scrollback
pub fn RingBuffer(comptime T: type) type {
    return struct {
        items: []T,
        head: usize,
        len: usize,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            return Self{
                .items = try allocator.alloc(T, capacity),
                .head = 0,
                .len = 0,
            };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
        }

        pub fn push(self: *Self, item: T) void {
            const idx = (self.head + self.len) % self.items.len;
            self.items[idx] = item;
            if (self.len < self.items.len) {
                self.len += 1;
            } else {
                self.head = (self.head + 1) % self.items.len;
            }
        }

        pub fn get(self: *const Self, index: usize) ?*const T {
            if (index >= self.len) return null;
            const actual_idx = (self.head + index) % self.items.len;
            return &self.items[actual_idx];
        }

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.len = 0;
        }
    };
}

/// Terminal grid.
///
/// Rows are stored in a circular buffer: logical row `r` lives at physical row
/// `(row_offset + r) mod rows`. Full-screen scrolling is then an O(1) offset
/// bump (rotate) instead of an O(rows*cols) memcpy. `cells` is still a single
/// flat allocation of `rows*cols`; each *physical* row is contiguous, so writes
/// within one logical row remain a contiguous span (the SIMD bulk path relies
/// on this).
pub const Grid = struct {
    allocator: std.mem.Allocator,
    cells: []Cell,
    /// Per-*physical*-row soft-wrap flag: `wrapped[physRow(r)]` is true when
    /// logical row `r` was continued onto row r+1 by DECAWM autowrap (a printable
    /// overflowed the last column), i.e. there was NO explicit CR/LF between them.
    /// Indexed by physRow (mirrors `cells`) so it rides the ring rotation on
    /// scroll exactly like the cells do. INTERNAL only — never exported over the
    /// C ABI (zterm_cell stays 16 bytes; this is Grid-level metadata, not per-cell).
    /// Renderers/URL detection use it to distinguish a real soft-wrap from a
    /// hard-terminated line that merely happens to fill the full width.
    wrapped: []bool,
    rows: u16,
    cols: u16,
    /// Physical index of logical row 0. Advanced on scroll; never memcpy.
    row_offset: usize = 0,
    /// A row of `blank_template` cells, so clearing a row (every scroll) is
    /// one memcpy. Allocated on first use; rebuilt when the template changes.
    blank: []Cell = &.{},
    blank_template: ?Cell = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, rows: u16, cols: u16) !Self {
        const size = @as(usize, rows) * @as(usize, cols);
        const cells = try allocator.alloc(Cell, size);
        errdefer allocator.free(cells);
        @memset(cells, Cell.default);

        const wrapped = try allocator.alloc(bool, rows);
        @memset(wrapped, false);

        return Self{
            .allocator = allocator,
            .cells = cells,
            .wrapped = wrapped,
            .rows = rows,
            .cols = cols,
            .row_offset = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.cells);
        self.allocator.free(self.wrapped);
        if (self.blank.len > 0) self.allocator.free(self.blank);
        self.blank = &.{};
    }

    /// `len` cells of `template`, from the cached blank row; null when the
    /// cache cannot be allocated (the caller fills directly).
    fn blankCells(self: *Self, template: Cell, len: usize) ?[]const Cell {
        if (self.blank.len < len) {
            const fresh = self.allocator.alloc(Cell, @max(len, self.cols)) catch return null;
            if (self.blank.len > 0) self.allocator.free(self.blank);
            self.blank = fresh;
            self.blank_template = null;
        }
        if (self.blank_template == null or !std.meta.eql(self.blank_template.?, template)) {
            fillCells(self.blank, template);
            self.blank_template = template;
        }
        return self.blank[0..len];
    }

    /// Whether logical row `row` was soft-wrapped (autowrap continuation follows).
    pub inline fn isRowWrapped(self: *const Self, row: u16) bool {
        if (row >= self.rows) return false;
        return self.wrapped[self.physRow(row)];
    }

    /// Record (or clear) the soft-wrap flag for logical row `row`.
    pub inline fn setRowWrapped(self: *Self, row: u16, value: bool) void {
        if (row >= self.rows) return;
        self.wrapped[self.physRow(row)] = value;
    }

    /// Map a logical row to its physical row. Single conditional subtract (both
    /// operands are < rows), so no division in the hot path.
    pub inline fn physRow(self: *const Self, row: u16) usize {
        var p = self.row_offset + @as(usize, row);
        if (p >= self.rows) p -= self.rows;
        return p;
    }

    /// Contiguous slice of one logical row (length == cols).
    pub inline fn rowSlice(self: *Self, row: u16) []Cell {
        const start = self.physRow(row) * @as(usize, self.cols);
        return self.cells[start .. start + self.cols];
    }

    pub fn getCell(self: *Self, row: u16, col: u16) *Cell {
        const idx = self.physRow(row) * @as(usize, self.cols) + @as(usize, col);
        return &self.cells[idx];
    }

    pub fn getCellConst(self: *const Self, row: u16, col: u16) *const Cell {
        const idx = self.physRow(row) * @as(usize, self.cols) + @as(usize, col);
        return &self.cells[idx];
    }

    /// Fill `dst` with `template`: one store, then doubling copies. A memset
    /// of a 16-byte struct compiles to a per-element store loop; memcpy of
    /// the growing prefix is vectorised.
    fn fillCells(dst: []Cell, template: Cell) void {
        if (dst.len == 0) return;
        dst[0] = template;
        var filled: usize = 1;
        while (filled < dst.len) {
            const n = @min(filled, dst.len - filled);
            @memcpy(dst[filled..][0..n], dst[0..n]);
            filled += n;
        }
    }

    pub fn clearRegion(self: *Self, top: u16, left: u16, bottom: u16, right: u16, template: Cell) void {
        // A row is contiguous in the ring, so each row's span is one memcpy
        // from the cached blank row rather than a per-cell store through
        // getCell's ring mapping. This runs for the new bottom row of EVERY
        // scroll: per-cell it was 55% of a short-line stream's time (callgrind).
        const last: usize = @min(@as(usize, right), @as(usize, self.cols) -| 1);
        var r = top;
        while (r <= bottom and r < self.rows) : (r += 1) {
            if (left <= last and left < self.cols) {
                const dst = self.rowSlice(r)[left .. last + 1];
                if (self.blankCells(template, dst.len)) |src| @memcpy(dst, src) else fillCells(dst, template);
            }
            // Clearing through the last column removes whatever filled it, so any
            // recorded soft-wrap for this row no longer holds — drop it.
            if (right >= self.cols - 1) self.setRowWrapped(r, false);
        }
    }

    pub fn scrollUp(self: *Self, top: u16, bottom: u16, count: u16, template: Cell) void {
        if (count == 0 or top > bottom) return;
        const region = bottom - top + 1;
        const n = @min(count, region);

        // Full-screen scroll: O(1) ring rotation. Logical row 0 advances; the
        // rows that scrolled off the top become the (now-cleared) bottom rows.
        if (top == 0 and bottom == self.rows - 1) {
            self.row_offset += n;
            while (self.row_offset >= self.rows) self.row_offset -= self.rows;
            self.clearRegion(self.rows - n, 0, self.rows - 1, self.cols - 1, template);
            return;
        }

        // Sub-region scroll: shift logical rows up via contiguous per-row copies
        // (rowSlice maps through the ring, so this stays correct).
        const lines_to_move = region - n;
        if (lines_to_move > 0) {
            var dst_row = top;
            var src_row = top + n;
            while (src_row <= bottom) : ({
                dst_row += 1;
                src_row += 1;
            }) {
                @memcpy(self.rowSlice(dst_row), self.rowSlice(src_row));
                self.setRowWrapped(dst_row, self.isRowWrapped(src_row));
            }
        }
        const clear_start = if (lines_to_move > 0) bottom - n + 1 else top;
        self.clearRegion(clear_start, 0, bottom, self.cols - 1, template);
    }

    pub fn scrollDown(self: *Self, top: u16, bottom: u16, count: u16, template: Cell) void {
        if (count == 0 or top > bottom) return;
        const region = bottom - top + 1;
        const n = @min(count, region);

        // Full-screen scroll: rotate the ring backwards; the top rows become the
        // (now-cleared) new content.
        if (top == 0 and bottom == self.rows - 1) {
            self.row_offset += self.rows - (@as(usize, n) % self.rows);
            while (self.row_offset >= self.rows) self.row_offset -= self.rows;
            self.clearRegion(0, 0, n - 1, self.cols - 1, template);
            return;
        }

        const lines_to_move = region - n;
        if (lines_to_move > 0) {
            var dst_row = bottom;
            var src_row = bottom - n;
            while (true) {
                @memcpy(self.rowSlice(dst_row), self.rowSlice(src_row));
                self.setRowWrapped(dst_row, self.isRowWrapped(src_row));
                if (src_row == top) break;
                dst_row -= 1;
                src_row -= 1;
            }
        }
        const clear_end = if (lines_to_move > 0) top + n - 1 else bottom;
        self.clearRegion(top, 0, clear_end, self.cols - 1, template);
    }

    /// A copy at another size, cut off or with room to spare.
    fn resized(self: *Self, rows: u16, cols: u16) !Self {
        var g = try init(self.allocator, rows, cols);
        const n = @min(self.cols, cols);
        for (0..@min(self.rows, rows)) |i| @memcpy(g.rowSlice(@intCast(i))[0..n], self.rowSlice(@intCast(i))[0..n]);
        return g;
    }

    pub fn resize(self: *Self, new_rows: u16, new_cols: u16) !void {
        const new_size = @as(usize, new_rows) * @as(usize, new_cols);
        const new_cells = try self.allocator.alloc(Cell, new_size);
        errdefer self.allocator.free(new_cells);
        @memset(new_cells, Cell.default);

        // Copy existing content in LOGICAL order, normalizing the ring back to
        // offset 0 (the new buffer is laid out logically).
        const copy_rows = @min(self.rows, new_rows);
        const copy_cols = @min(self.cols, new_cols);

        var r: u16 = 0;
        while (r < copy_rows) : (r += 1) {
            const old_start = self.physRow(r) * @as(usize, self.cols);
            const new_start = @as(usize, r) * @as(usize, new_cols);
            @memcpy(
                new_cells[new_start .. new_start + copy_cols],
                self.cells[old_start .. old_start + copy_cols],
            );
        }

        // A line cut to another width no longer runs on into the next one.
        const new_wrapped = try self.allocator.alloc(bool, new_rows);
        @memset(new_wrapped, false);
        if (new_cols == self.cols) {
            for (new_wrapped[0..copy_rows], 0..) |*w, i| w.* = self.isRowWrapped(@intCast(i));
        }

        self.allocator.free(self.cells);
        self.allocator.free(self.wrapped);
        self.cells = new_cells;
        self.wrapped = new_wrapped;
        self.rows = new_rows;
        self.cols = new_cols;
        self.row_offset = 0;
    }
};

/// Scrollback history, stored as a single preallocated flat ring of rows
/// (`capacity_lines * cols` cells). `push` copies a scrolled-off row into the
/// next slot with no heap allocation — so the PTY-ingest hot path never calls
/// the allocator. The buffer is sized once at init / resize.
///
/// The ring is reserved, not written: it comes from `rawAlloc`, because
/// `Allocator.alloc` fills a new block with `undefined` (0xAA in Debug and
/// ReleaseSafe), and that fill commits every page of the ring — ~19 MB per
/// pane at 10,000 lines × 120 columns, before the pane has printed a line.
/// A large block left untouched stays uncommitted until `push` writes into
/// it, so a pane costs memory in proportion to the history it has. Slots at
/// or past `len` are never read, and `push` writes a whole slot.
pub const Scrollback = struct {
    allocator: std.mem.Allocator,
    cells: []Cell,
    /// Whether the line in a slot runs on in the next, as `Grid.wrapped` has it.
    wrapped: []bool,
    cols: u16,
    capacity_lines: usize,
    head: usize, // index of the oldest retained line
    len: usize, // number of retained lines

    pub fn init(allocator: std.mem.Allocator, capacity_lines: usize, cols: u16) !Scrollback {
        const cells = try reserve(allocator, capacity_lines, cols);
        errdefer release(allocator, cells);
        // Not filled either: a slot's flag is written with it.
        const flags = if (capacity_lines == 0) null else allocator.rawAlloc(capacity_lines, .of(bool), @returnAddress()) orelse return error.OutOfMemory;
        const wrapped: []bool = if (flags) |f| @as([*]bool, @ptrCast(f))[0..capacity_lines] else &.{};
        return .{
            .allocator = allocator,
            .cells = cells,
            .wrapped = wrapped,
            .cols = cols,
            .capacity_lines = capacity_lines,
            .head = 0,
            .len = 0,
        };
    }

    pub fn deinit(self: *Scrollback) void {
        release(self.allocator, self.cells);
        if (self.wrapped.len > 0) self.allocator.rawFree(std.mem.sliceAsBytes(self.wrapped), .of(bool), @returnAddress());
    }

    /// `capacity_lines * cols` cells with no contents written.
    fn reserve(allocator: std.mem.Allocator, capacity_lines: usize, cols: u16) error{OutOfMemory}![]Cell {
        const n = std.math.mul(usize, capacity_lines, cols) catch return error.OutOfMemory;
        if (n == 0) return &.{};
        const bytes = std.math.mul(usize, n, @sizeOf(Cell)) catch return error.OutOfMemory;
        const ptr = allocator.rawAlloc(bytes, .of(Cell), @returnAddress()) orelse return error.OutOfMemory;
        const cells: [*]Cell = @ptrCast(@alignCast(ptr));
        return cells[0..n];
    }

    /// Frees a `reserve` block without `Allocator.free`'s `undefined` fill,
    /// which would commit the unused pages just to discard them.
    fn release(allocator: std.mem.Allocator, cells: []Cell) void {
        if (cells.len == 0) return;
        allocator.rawFree(std.mem.sliceAsBytes(cells), .of(Cell), @returnAddress());
    }

    /// Copy a row into the ring. Allocation-free; oldest line is evicted when
    /// full. `row` is the visible-width slice; up to `cols` cells are kept and
    /// a shorter row is padded with blanks, so every cell of the slot is set.
    pub fn push(self: *Scrollback, row: []const Cell) void {
        self.pushRow(row, false);
    }

    /// The same, of a row that runs on in the next one if `wrapped`.
    pub fn pushRow(self: *Scrollback, row: []const Cell, wrapped: bool) void {
        if (self.capacity_lines == 0) return;
        const slot = (self.head + self.len) % self.capacity_lines;
        self.wrapped[slot] = wrapped;
        const start = slot * @as(usize, self.cols);
        const n = @min(row.len, @as(usize, self.cols));
        @memcpy(self.cells[start .. start + n], row[0..n]);
        @memset(self.cells[start + n .. start + self.cols], Cell.default);
        if (self.len < self.capacity_lines) {
            self.len += 1;
        } else {
            self.head = (self.head + 1) % self.capacity_lines;
        }
    }

    pub fn clear(self: *Scrollback) void {
        self.head = 0;
        self.len = 0;
    }

    /// One retained line by history index: 0 = oldest, len-1 = newest.
    /// Caller must keep `index < len`.
    pub fn line(self: *const Scrollback, index: usize) []const Cell {
        const slot = (self.head + index) % self.capacity_lines;
        const start = slot * @as(usize, self.cols);
        return self.cells[start .. start + self.cols];
    }

    /// Whether that line runs on in the next.
    pub fn isWrapped(self: *const Scrollback, index: usize) bool {
        return self.wrapped[(self.head + index) % self.capacity_lines];
    }

    /// Reallocate for a new column width (rare; resize path only). History is
    /// PRESERVED: each line is truncated or blank-padded to the new width.
    /// (`Terminal.rewrap` wraps them again instead; without it a narrower
    /// window loses the clipped tails, not the lines.)
    pub fn resizeCols(self: *Scrollback, new_cols: u16) !void {
        if (new_cols == self.cols) return;
        const new_cells = try reserve(self.allocator, self.capacity_lines, new_cols);
        // Compact the ring into the new buffer starting at slot 0.
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const src = self.line(i);
            const dst = new_cells[i * @as(usize, new_cols) .. (i + 1) * @as(usize, new_cols)];
            const n = @min(src.len, dst.len);
            @memcpy(dst[0..n], src[0..n]);
            @memset(dst[n..], Cell.default);
        }
        release(self.allocator, self.cells);
        self.cells = new_cells;
        self.cols = new_cols;
        self.head = 0;
        @memset(self.wrapped[0..self.len], false);
        // len unchanged — the history survives the resize.
    }
};

/// Lines wrapped again at another width: the rows of a history and of the screen
/// after it, joined where one ran on into the next, and cut at `cols`.
const Rewrap = struct {
    history: *const Scrollback,
    grid: *Grid,
    /// How many of their rows there are to go through.
    count: usize = 0,
    cols: u16,
    line: []Cell = &.{},
    /// For each of the rows, the new one its first cell is in.
    map: []usize = &.{},
    /// Two places to follow, and where they are now. A column may be one past the last.
    points: [2]?Point = .{ null, null },
    found: [2]?Point = .{ null, null },
    /// The first new row that is on the screen.
    top: usize = 0,

    const Point = struct { row: usize, col: usize };
    const Into = struct { history: *Scrollback, grid: *Grid };

    fn row(self: *Rewrap, i: usize) []const Cell {
        return if (i < self.history.len) self.history.line(i) else self.grid.rowSlice(@intCast(i - self.history.len));
    }

    fn runsOn(self: *Rewrap, i: usize) bool {
        if (i + 1 >= self.count) return false;
        return if (i < self.history.len) self.history.isWrapped(i) else self.grid.isRowWrapped(@intCast(i - self.history.len));
    }

    /// The cells up to the last that shows something other than its background.
    fn contentOf(cells: []const Cell) usize {
        var n = cells.len;
        while (n > 0) : (n -= 1) {
            const c = &cells[n - 1];
            if ((c.char != ' ' and c.char != 0) or c.width != 1 or c.attrs.inverse or c.attrs.underline or c.attrs.strikethrough) break;
        }
        return n;
    }

    /// The number of new rows. Without `into` they are only counted, and `map` and `found` filled in.
    fn run(self: *Rewrap, into: ?Into) usize {
        var made: usize = 0;
        var at: usize = 0;
        for (0..self.count) |i| {
            const cells = self.row(i);
            const on = self.runsOn(i);
            var n = if (on) cells.len else contentOf(cells);
            if (on) {
                // The column left empty before a wide character that had no room in it. (A blank that was
                // written there looks the same, and goes too.)
                const next = self.row(i + 1);
                if (n > 1 and next.len > 0 and next[0].width == 2 and cells[n - 1].char == ' ' and cells[n - 1].width == 1) n -= 1;
            }
            // Blanks before the cursor were typed.
            for (self.points) |p| if (p) |x| if (x.row == i and !on) {
                n = @max(n, @min(x.col, cells.len));
            };
            var c: usize = 0;
            var first = true;
            while (c < n) {
                const wide = cells[c].width == 2 and c + 1 < cells.len and cells[c + 1].width == 0;
                const w: usize = if (wide and self.cols > 1) 2 else 1;
                if (at + w > self.cols) {
                    if (into) |t| {
                        @memset(self.line[at..], Cell.default);
                        self.put(t, made, true);
                    }
                    made += 1;
                    at = 0;
                }
                if (first) self.map[i] = made;
                first = false;
                self.follow(i, c, made, at);
                if (w == 2) self.follow(i, c + 1, made, at + 1);
                if (into != null) {
                    @memcpy(self.line[at..][0..w], cells[c..][0..w]);
                    // Half of a wide character, or one in a window of one column.
                    if (w == 1 and cells[c].width != 1) {
                        self.line[at].char = ' ';
                        self.line[at].width = 1;
                    }
                }
                at += w;
                c += if (wide) 2 else 1;
            }
            if (first) self.map[i] = made;
            // The cursor may be further right than anything.
            for (n..cells.len + 1) |x| self.follow(i, x, made, @min(at + (x - n), self.cols));
            if (on) continue;
            if (into) |t| {
                // Only a background: as much of it as there is room for.
                const rest = @min(cells.len - n, self.cols - at);
                @memcpy(self.line[at..][0..rest], cells[n..][0..rest]);
                @memset(self.line[at + rest ..], Cell.default);
                self.put(t, made, false);
            }
            made += 1;
            at = 0;
        }
        return made;
    }

    fn follow(self: *Rewrap, i: usize, c: usize, to: usize, col: usize) void {
        for (self.points, &self.found) |p, *f| if (p) |x| {
            if (x.row == i and x.col == c) f.* = .{ .row = to, .col = col };
        };
    }

    fn put(self: *Rewrap, into: Into, n: usize, on: bool) void {
        if (n < self.top) return into.history.pushRow(self.line, on);
        if (n - self.top >= into.grid.rows) return;
        const r: u16 = @intCast(n - self.top);
        @memcpy(into.grid.rowSlice(r), self.line);
        into.grid.setRowWrapped(r, on);
    }

    /// As a cursor on the screen has it: past the last column is on it, with the wrap to come.
    fn place(self: *const Rewrap, p: Point, rows: u16) struct { row: u16, col: u16, pending: bool } {
        return .{
            .row = @intCast(@min(p.row -| self.top, rows - 1)),
            .col = @intCast(@min(p.col, self.cols - 1)),
            .pending = p.col >= self.cols,
        };
    }
};

/// One OSC 133 semantic-prompt mark (shell integration): `A` a prompt starts,
/// `B` the command line starts (prompt ends), `C` the command's output
/// starts, `D[;exit]` the command finished. Recorded against the ABSOLUTE line
/// number of the cursor's row (`graphics.epoch + row`, the numbering
/// `view.lineRange` and the view protocol use), so a mark stays on its line as
/// output scrolls it into history.
pub const Mark = struct {
    line: i64,
    kind: Kind,
    /// `D` only: the exit status the shell reported, when it reported one.
    exit: ?i32 = null,

    pub const Kind = enum(u8) {
        prompt = 'A',
        input = 'B',
        output = 'C',
        done = 'D',

        pub fn letter(self: Kind) u8 {
            return @intFromEnum(self);
        }
    };
};

/// Marks a terminal keeps. A shell writes about three per command, so this
/// covers far more commands than scrollback holds lines for; the bound is for
/// an application that emits OSC 133 in a loop.
pub const MAX_MARKS: usize = 4096;

/// Main terminal emulator
pub const Terminal = struct {
    allocator: std.mem.Allocator,

    // Grid state
    grid: Grid,
    alt_grid: ?Grid, // Alternate screen buffer
    /// The alternate screen's contents while the primary is showing, kept by
    /// a mode-47 exit: xterm has one alternate buffer, and only 1047 (on
    /// exit) and 1049 (on entry) clear it. Null when there is none to keep.
    kept_alt: ?Grid = null,

    // Cursor
    cursor: Cursor,
    saved_cursor: ?SavedCursor,
    saved_cursor_alt: ?SavedCursor,
    /// xterm deferred autowrap: the last printable filled the final column and
    /// the cursor stays on it until the next printable forces the wrap. Any
    /// explicit cursor motion (CR, CUP, CUU/CUD/CUF/CUB, LF, BS, TAB) cancels.
    pending_wrap: bool = false,

    // Attributes for new characters
    current_attrs: CellAttrs,
    current_fg: CellColor,
    current_bg: CellColor,

    // Scroll region
    scroll_region: ScrollRegion,

    // Modes
    modes: Modes,

    // Character sets
    charsets: [4]Charset,
    gl: CharsetSlot, // G0-G3 in GL
    gr: CharsetSlot, // G0-G3 in GR
    /// SS2/SS3: the set the NEXT printable character is taken from, once.
    single_shift: ?CharsetSlot = null,

    // Scrollback
    scrollback: Scrollback,
    scrollback_offset: usize, // View offset into scrollback
    /// The offset the ANSI renderer last painted — lets it repaint history
    /// rows only when the view moves (renderer-side state, one renderer per
    /// terminal in the standalone).
    view_offset_rendered: usize = 0,

    // Dirty tracking for efficient rendering
    dirty_rows: std.DynamicBitSet,

    // Tab stops
    tab_stops: std.DynamicBitSet,

    // Terminal title (set via OSC)
    title: [256]u8,
    title_len: usize,

    /// The working directory the application last reported with OSC 7
    /// (`file://host/path`, percent-decoded; see `parser.parseOsc7`): an
    /// absolute path, or empty until one is reported. On the heap, so a
    /// terminal whose shell never reports one carries no PATH_MAX buffer.
    cwd: std.ArrayListUnmanaged(u8) = .empty,

    // DECSCUSR cursor style (CSI Ps SP q). Default = blinking block.
    cursor_shape: u8 = 0, // 0 block, 1 underline, 2 bar
    cursor_blink: bool = true,

    /// Wall-clock ms when the current DEC 2026 sync block opened — lets the
    /// host time out a block the app never closed (crash mid-repaint) instead
    /// of freezing the view forever.
    sync_began_ms: i64 = 0,

    // Host-side effect queues the parser can't perform itself: bell strokes
    // (BEL) and the last OSC 52 clipboard payload ("Pc;Pd", Pd = base64).
    // The C API's take_* calls read-and-clear these.
    bell_pending: u32 = 0,
    /// The last complete OSC 52 payload, waiting for the host; empty when
    /// none. See `pendingClipboard`.
    clipboard_pending: std.ArrayListUnmanaged(u8) = .empty,
    /// The OSC 52 payload being received, bounded by CLIPBOARD_CAP.
    clipboard_accum: std.ArrayListUnmanaged(u8) = .empty,
    /// The payload being received passed CLIPBOARD_CAP: it is dropped whole.
    clipboard_overflow: bool = false,

    /// Device-report replies the emulator owes the app: DA1/DA2 (`CSI c`),
    /// DSR-CPR (`CSI 6 n`), OSC 10/11 colour queries. The emulator must not
    /// write to the PTY — the host owns input — so replies queue here and the
    /// host drains them via `zterm_take_responses` and sends them back.
    /// Bounded on purpose: an app that spams queries while the host is not
    /// draining drops replies instead of growing the terminal without limit.
    resp_pending: [RESP_CAPACITY]u8 = undefined,
    resp_len: usize = 0,

    // ---- Inline graphics (Kitty protocol, Phase 1) ----
    // Per-screen graphics state (images + placements), riding the alt-screen
    // swap exactly like `grid`/`alt_grid`: `graphics` is always the ACTIVE
    // screen's state; `alt_graphics` holds the stashed PRIMARY while in alt.
    graphics: gfx.GraphicsState = .empty,
    alt_graphics: ?gfx.GraphicsState = null,
    /// Image ids freed since the host last drained (a=d, eviction, alt-exit,
    /// overwrite). Read-and-clear via zterm_take_freed_images — the VRAM guard.
    graphics_freed: std.ArrayListUnmanaged(u32) = .empty,
    /// Monotonic counter; bumps when placements/images change so the host only
    /// re-uploads textures when something actually moved.
    graphics_gen: u64 = 0,
    /// Streaming APC payload accumulator (heap-backed, size-bounded — distinct
    /// from the 2 KiB OSC control buffer). Holds one APC string's raw bytes.
    apc_accum: std.ArrayListUnmanaged(u8) = .empty,
    /// Set when the current APC payload exceeded the cap; the string is dropped.
    apc_overflow: bool = false,
    /// Most image bytes the pane's two screens hold together, and most bytes
    /// of one APC string or one chunked transmission.
    image_cap: usize = gfx.STORE_CAP_BYTES,
    apc_cap: usize = gfx.APC_ACCUM_CAP,
    /// In-flight chunked transmission (Kitty m=1 continuation).
    graphics_pending: ?GfxPending = null,

    /// OSC 133 marks on the primary screen, ascending by line (and, on one
    /// line, in the order they were written). Bounded by MAX_MARKS; pruned
    /// with the scrollback they point into. See `recordMark`.
    marks: std.ArrayListUnmanaged(Mark) = .empty,
    /// The lowest line whose marks changed since the host last took it
    /// (`takeMarksTouched`), or null. Lets a view send only the changed tail.
    marks_touched: ?i64 = null,

    /// Whether a new size wraps the primary screen's lines and its history
    /// again, so that a narrower window loses nothing and a wider one joins
    /// what was wrapped. Line numbers change with it: marks and images follow
    /// theirs, and a host that keeps numbers of its own has to ask again.
    rewrap: bool = false,

    pub const GfxPending = struct {
        id: u32,
        format: gfx.ImageFormat,
        width: u32,
        height: u32,
        action: gfx.Action,
        cols: u16,
        rows: u16,
        col: u16,
        row: u16,
        data: std.ArrayListUnmanaged(u8) = .empty, // accumulated base64
    };

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, rows: u16, cols: u16, scrollback_lines: u32) !Self {
        var grid = try Grid.init(allocator, rows, cols);
        errdefer grid.deinit();

        var scrollback = try Scrollback.init(allocator, scrollback_lines, cols);
        errdefer scrollback.deinit();

        var dirty_rows = try std.DynamicBitSet.initEmpty(allocator, rows);
        errdefer dirty_rows.deinit();
        dirty_rows.setRangeValue(.{ .start = 0, .end = rows }, true);

        var tab_stops = try std.DynamicBitSet.initEmpty(allocator, cols);
        errdefer tab_stops.deinit();
        // Default tab stops every 8 columns
        var col: usize = 8;
        while (col < cols) : (col += 8) {
            tab_stops.set(col);
        }

        return Self{
            .allocator = allocator,
            .grid = grid,
            .alt_grid = null,
            .cursor = .{},
            .saved_cursor = null,
            .saved_cursor_alt = null,
            .current_attrs = .{},
            .current_fg = .{ .default = {} },
            .current_bg = .{ .default = {} },
            .scroll_region = .{ .top = 0, .bottom = rows - 1 },
            .modes = .{},
            .charsets = .{ .ascii, .ascii, .ascii, .ascii },
            .gl = .g0,
            .gr = .g1,
            .scrollback = scrollback,
            .scrollback_offset = 0,
            .dirty_rows = dirty_rows,
            .tab_stops = tab_stops,
            .title = undefined,
            .title_len = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.grid.deinit();
        if (self.alt_grid) |*g| {
            g.deinit();
        }
        if (self.kept_alt) |*g| g.deinit();

        self.scrollback.deinit();

        self.dirty_rows.deinit();
        self.tab_stops.deinit();

        // Graphics: free both screens' image bytes + containers (no freed-id
        // signalling on teardown — the host is going away too).
        self.graphics.deinit(self.allocator, null);
        if (self.alt_graphics) |*g| g.deinit(self.allocator, null);
        self.graphics_freed.deinit(self.allocator);
        self.apc_accum.deinit(self.allocator);
        if (self.graphics_pending) |*p| p.data.deinit(self.allocator);
        self.marks.deinit(self.allocator);
        self.clipboard_pending.deinit(self.allocator);
        self.clipboard_accum.deinit(self.allocator);
        self.cwd.deinit(self.allocator);
    }

    /// The lowest code point in each table below; the fast paths depend on
    /// them, and a test holds each table to them.
    const WIDE_MIN: u21 = 0x1100;
    const ZERO_WIDTH_MIN: u21 = 0x0300;

    /// Check if a character is wide (occupies 2 columns).
    /// Anchor: Unicode 15 EastAsianWidth.txt `W`/`F` entries (UAX #11) — the
    /// same table libc wcwidth follows, so cursor math agrees with the shell.
    fn isWideChar(char: u21) bool {
        // Nothing below U+1100 is wide: ASCII and Latin skip the ranges below.
        // (Every character of plain output passes here: 21% of a short-line
        // stream's time went to this switch and isZeroWidth's before.)
        if (char < WIDE_MIN) return false;
        return wideTable(char);
    }

    fn wideTable(char: u21) bool {
        return switch (char) {
            // Emoji & pictographs outside the CJK blocks (EAW `W`):
            0x231A...0x231B => true, // watch, hourglass
            0x23E9...0x23EC => true, // fast-forward etc.
            0x23F0, 0x23F3 => true,
            0x25FD...0x25FE => true, // small squares
            0x2614...0x2615 => true, // umbrella, hot beverage
            0x2648...0x2653 => true, // zodiac
            0x267F, 0x2693, 0x26A1 => true,
            0x26AA...0x26AB => true,
            0x26BD...0x26BE => true,
            0x26C4...0x26C5 => true,
            0x26CE, 0x26D4, 0x26EA => true,
            0x26F2...0x26F3 => true,
            0x26F5, 0x26FA, 0x26FD => true,
            0x2705 => true,
            0x270A...0x270B => true,
            0x2728, 0x274C, 0x274E => true,
            0x2753...0x2755 => true,
            0x2757 => true,
            0x2795...0x2797 => true,
            0x27B0, 0x27BF => true,
            0x2B1B...0x2B1C => true,
            0x2B50, 0x2B55 => true,
            0x1F004, 0x1F0CF, 0x1F18E => true,
            0x1F191...0x1F19A => true,
            0x1F201...0x1F202 => true,
            0x1F21A, 0x1F22F => true,
            0x1F232...0x1F23A => true,
            0x1F250...0x1F251 => true,
            0x1F300...0x1F64F => true, // symbols & pictographs, emoticons
            0x1F680...0x1F6FF => true, // transport (🚀 …)
            0x1F7E0...0x1F7EB => true, // colored circles/squares
            0x1F90C...0x1F9FF => true, // supplemental symbols
            0x1FA70...0x1FAFF => true, // symbols extended-A
            // Hangul Jamo
            0x1100...0x115F => true,
            // CJK Radicals, Kangxi, Ideographic Description Characters
            0x2E80...0x303E => true,
            // Hiragana, Katakana, Bopomofo, CJK Compatibility
            0x3040...0x33FF => true,
            // CJK Unified Ideographs Extension A
            0x3400...0x4DBF => true,
            // CJK Unified Ideographs
            0x4E00...0x9FFF => true,
            // Hangul Syllables
            0xAC00...0xD7AF => true,
            // CJK Compatibility Ideographs
            0xF900...0xFAFF => true,
            // CJK Compatibility Forms, Small Form Variants
            0xFE10...0xFE6F => true,
            // Fullwidth Forms
            0xFF01...0xFF60 => true,
            0xFFE0...0xFFE6 => true,
            // CJK Unified Ideographs Extensions B, C, D, E, F, G, H, etc. (SMP and beyond)
            0x20000...0x2FFFF => true,
            0x30000...0x3FFFF => true,
            else => false,
        };
    }

    /// Zero-width codepoints (combining marks, joiners, variation selectors)
    /// occupy no cell. Full grapheme composition can't be represented by the
    /// single-codepoint Cell, so they are dropped — per esctest, the one thing
    /// they must never do is advance the cursor.
    fn isZeroWidth(char: u21) bool {
        if (char < ZERO_WIDTH_MIN) return false; // nothing below U+0300 is
        return zeroWidthTable(char);
    }

    fn zeroWidthTable(char: u21) bool {
        return switch (char) {
            0x0300...0x036F => true, // combining diacriticals
            0x0483...0x0489 => true, // Cyrillic combining
            0x0591...0x05BD, 0x05BF => true, // Hebrew points
            0x0610...0x061A, 0x064B...0x065F, 0x0670 => true, // Arabic marks
            0x200B...0x200F => true, // ZWSP ZWNJ ZWJ LRM RLM
            0x1AB0...0x1AFF => true, // combining diacriticals extended
            0x1DC0...0x1DFF => true, // combining diacriticals supplement
            0x20D0...0x20FF => true, // combining marks for symbols
            0xFE00...0xFE0F => true, // variation selectors (emoji/text)
            0xFE20...0xFE2F => true, // combining half marks
            0xFEFF => true, // ZWNBSP / BOM
            0xE0100...0xE01EF => true, // variation selectors supplement
            else => false,
        };
    }

    /// Resolve a pending autowrap: the previous printable filled the last
    /// column and the wrap was deferred until now (xterm DECAWM semantics).
    fn resolvePendingWrap(self: *Self) void {
        if (!self.pending_wrap) return;
        self.pending_wrap = false;
        // The row being left soft-wrapped (no explicit CR/LF).
        self.grid.setRowWrapped(self.cursor.row, true);
        self.newline();
        self.cursor.col = 0;
    }

    /// Designate `set` into G0-G3 (`ESC ( F`, `ESC ) F`, `ESC * F`, `ESC + F`).
    pub fn designate(self: *Self, slot: CharsetSlot, set: Charset) void {
        self.charsets[@intFromEnum(slot)] = set;
    }

    /// Whether printable ASCII prints as itself right now, so a run of it may
    /// take the bulk path (putPrintableRun) that does no charset mapping.
    pub fn asciiPassThrough(self: *const Self) bool {
        return self.single_shift == null and self.charsets[@intFromEnum(self.gl)] == .ascii;
    }

    /// Write a character at the current cursor position
    ///
    /// C1 controls (U+0080..U+009F) decoded from UTF-8 are ignored, as xterm
    /// does in UTF-8 mode. A cell must never hold one: whatever shows the cell
    /// may be a terminal that would act on it.
    pub fn putChar(self: *Self, raw: u21) void {
        if (raw >= 0x80 and raw < 0xA0) return;
        // The character set in effect maps it first: GL's, or a single
        // shift's for this one character. Only ASCII is ever remapped.
        var char = raw;
        if (raw >= 0x20 and raw < 0x7F) {
            const slot = self.single_shift orelse self.gl;
            char = self.charsets[@intFromEnum(slot)].map(raw);
        }
        self.single_shift = null;
        if (isZeroWidth(char)) return;

        const width: u2 = if (isWideChar(char)) 2 else 1;

        // Deferred autowrap (xterm "pending wrap" / esctest DECAWM cases):
        // printing the last column leaves the cursor ON it; the wrap happens
        // when the NEXT printable arrives. Anything else (CR, CUP, …) cancels.
        self.resolvePendingWrap();

        // A wide glyph never splits across rows: when only the last column is
        // left, blank it as a spacer and wrap first (autowrap on).
        if (width == 2 and self.cursor.col + 1 >= self.grid.cols and self.modes.autowrap) {
            self.grid.getCell(self.cursor.row, self.grid.cols - 1).* = .{
                .char = ' ',
                .fg = self.current_fg,
                .bg = self.current_bg,
                .attrs = self.current_attrs,
                .width = 1,
            };
            self.markDirty(self.cursor.row);
            self.grid.setRowWrapped(self.cursor.row, true);
            self.newline();
            self.cursor.col = 0;
        }

        const cell = self.grid.getCell(self.cursor.row, self.cursor.col);
        cell.* = .{
            .char = char,
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = self.current_attrs,
            .width = width,
        };

        // A wide glyph occupies two columns: blank the continuation cell
        // (width 0) so renderers see a defined placeholder instead of whatever
        // stale glyph was there — the ANSI renderer would otherwise repaint the
        // stale cell over the wide glyph's right half.
        if (width == 2 and self.cursor.col + 1 < self.grid.cols) {
            const cont = self.grid.getCell(self.cursor.row, self.cursor.col + 1);
            cont.* = .{
                .char = 0,
                .fg = self.current_fg,
                .bg = self.current_bg,
                .attrs = self.current_attrs,
                .width = 0,
            };
        }

        self.markDirty(self.cursor.row);
        if (@as(u17, self.cursor.col) + width >= self.grid.cols) {
            // Filled the last column: stay on it. With autowrap the wrap is
            // now pending; without, the next printable overwrites in place.
            self.cursor.col = self.grid.cols - 1;
            self.pending_wrap = self.modes.autowrap;
        } else {
            self.cursor.col += width;
        }
    }

    /// Bulk-write a run of printable, width-1 ASCII bytes at the cursor,
    /// honoring autowrap and scrolling. Semantically equivalent to calling
    /// putChar for each byte, but writes whole same-row spans at once and marks
    /// each touched row dirty only once. The SIMD fast path in processOutput
    /// calls this; `bytes` must contain only printable ASCII (0x20..0x7E),
    /// and only while `asciiPassThrough()` — it does no charset mapping.
    pub fn putPrintableRun(self: *Self, bytes: []const u8) void {
        const cols: usize = self.grid.cols;
        var idx: usize = 0;
        while (idx < bytes.len) {
            // Resolve a deferred wrap exactly as putChar does. Without
            // autowrap the cursor is already clamped to the last column and
            // every further chunk overwrites it (room == 1 below).
            self.resolvePendingWrap();

            const room: usize = cols - self.cursor.col; // always >= 1
            const n: usize = @min(bytes.len - idx, room);

            // Hoist style + the destination slice out of the loop: indexing `self.grid.cells[base+k]` and
            // reading `self.current_*` through the `self` pointer every iteration defeats hoisting (the
            // compiler can't prove the writes don't alias them). A local slice + local style → tight loop.
            const fg = self.current_fg;
            const bg = self.current_bg;
            const at = self.current_attrs;
            const base = self.grid.physRow(self.cursor.row) * cols + self.cursor.col;
            const dst = self.grid.cells[base .. base + n];
            for (dst, 0..) |*cell, k| {
                cell.* = .{ .char = bytes[idx + k], .fg = fg, .bg = bg, .attrs = at, .width = 1 };
            }
            self.markDirty(self.cursor.row);

            self.cursor.col += @intCast(n);
            idx += n;
            if (self.cursor.col >= cols) {
                // Filled the last column: cursor stays on it, wrap deferred.
                self.cursor.col = @intCast(cols - 1);
                self.pending_wrap = self.modes.autowrap;
            }
        }
    }

    /// Handle newline
    pub fn newline(self: *Self) void {
        self.pending_wrap = false;
        if (self.cursor.row == self.scroll_region.bottom) {
            self.scrollUp(1);
        } else if (self.cursor.row < self.grid.rows - 1) {
            self.cursor.row += 1;
        }
        self.markDirty(self.cursor.row);
    }

    /// Handle carriage return
    pub fn carriageReturn(self: *Self) void {
        // An explicit CR is a hard control of this row — it is not a soft-wrap
        // continuation, so drop any recorded wrap for it.
        self.pending_wrap = false;
        self.grid.setRowWrapped(self.cursor.row, false);
        self.cursor.col = 0;
    }

    /// Handle tab
    pub fn tab(self: *Self) void {
        self.pending_wrap = false;
        var col = self.cursor.col + 1;
        while (col < self.grid.cols) : (col += 1) {
            if (self.tab_stops.isSet(col)) {
                self.cursor.col = @intCast(col);
                return;
            }
        }
        self.cursor.col = self.grid.cols - 1;
    }

    /// Handle backspace
    pub fn backspace(self: *Self) void {
        self.pending_wrap = false;
        if (self.cursor.col > 0) {
            self.cursor.col -= 1;
        }
    }

    /// Scroll up by n lines
    pub fn scrollUp(self: *Self, n: u16) void {
        // Save scrolled-off lines to scrollback (main buffer only). Allocation-
        // free: push copies the row into the preallocated ring. Capture must
        // happen BEFORE grid.scrollUp rotates/clears these rows.
        if (!self.modes.alt_screen) {
            var i: u16 = 0;
            while (i < n and self.scroll_region.top + i <= self.scroll_region.bottom) : (i += 1) {
                const row = self.scroll_region.top + i;
                self.scrollback.pushRow(self.grid.rowSlice(row), self.grid.isRowWrapped(row));
            }
            // A view scrolled back into history stays on the lines it shows
            // while output streams in below: the offset grows with each line
            // pushed, so the person reading or selecting is not dragged along.
            // Clamped to what the ring still holds.
            if (self.scrollback_offset > 0) {
                self.scrollback_offset = @min(self.scrollback_offset + i, self.scrollback.len);
            }
        }

        const template = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };

        self.grid.scrollUp(self.scroll_region.top, self.scroll_region.bottom, n, template);
        self.markAllDirty();

        // Advance the graphics epoch (grid row 0's absolute line index) and evict
        // any placement that has scrolled entirely out of retained history.
        self.graphics.epoch += n;
        if (!self.modes.alt_screen) self.pruneMarks();
        const min_retained = self.graphicsMinRetainedAbs();
        if (self.graphics.prune(self.allocator, min_retained, &self.graphics_freed)) {
            self.graphics_gen +%= 1;
        }
    }

    /// Scroll down by n lines
    pub fn scrollDown(self: *Self, n: u16) void {
        const template = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };

        self.grid.scrollDown(self.scroll_region.top, self.scroll_region.bottom, n, template);
        self.markAllDirty();

        // Content moved down: grid row 0's absolute line index retreats.
        self.graphics.epoch -= n;
    }

    /// Insert blank lines at the cursor (IL): the cursor's line and those below
    /// it move down inside the scroll region, and lines pushed past its bottom
    /// are lost. Nothing happens with the cursor outside the region (DEC VT510
    /// manual, "IL"). The cursor goes to the left margin and a pending wrap is
    /// cancelled (xterm util.c InsertLine). Lines above the cursor do not move,
    /// so neither do history and its line numbers.
    pub fn insertLines(self: *Self, count: u16) void {
        const row = self.cursor.row;
        const bottom = self.scroll_region.bottom;
        if (row < self.scroll_region.top or row > bottom or count == 0) return;
        self.grid.scrollDown(row, bottom, count, self.eraseCell());
        self.lineEditDone(row, bottom);
    }

    /// Delete lines from the cursor down (DL): the lines below move up inside
    /// the scroll region and blanks fill its bottom. The rest is as for
    /// `insertLines`, except that lines deleted from the top row of the primary
    /// screen go to history, as in xterm (util.c DeleteLine).
    pub fn deleteLines(self: *Self, count: u16) void {
        const row = self.cursor.row;
        const bottom = self.scroll_region.bottom;
        if (row < self.scroll_region.top or row > bottom or count == 0) return;
        const n = @min(count, bottom - row + 1);
        if (row == 0) {
            self.scrollUp(n);
        } else {
            self.grid.scrollUp(row, bottom, n, self.eraseCell());
        }
        self.lineEditDone(row, bottom);
    }

    /// The end of an IL or DL at `row`: neither edge of the moved lines
    /// continues onto its neighbour any more, and the cursor is at column 0.
    fn lineEditDone(self: *Self, row: u16, bottom: u16) void {
        if (row > 0) self.grid.setRowWrapped(row - 1, false);
        self.grid.setRowWrapped(bottom, false);
        self.pending_wrap = false;
        self.cursor.col = 0;
        self.markAllDirty();
    }

    /// A blank cell in the current colours, as erasing leaves behind.
    fn eraseCell(self: *const Self) Cell {
        return .{ .char = ' ', .fg = self.current_fg, .bg = self.current_bg, .attrs = .{}, .width = 1 };
    }

    /// Erase display (ED)
    pub fn eraseDisplay(self: *Self, mode: u8) void {
        const template = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };

        switch (mode) {
            0 => {
                // Erase from cursor to end
                self.grid.clearRegion(self.cursor.row, self.cursor.col, self.cursor.row, self.grid.cols - 1, template);
                if (self.cursor.row + 1 < self.grid.rows) {
                    self.grid.clearRegion(self.cursor.row + 1, 0, self.grid.rows - 1, self.grid.cols - 1, template);
                }
            },
            1 => {
                // Erase from start to cursor
                self.grid.clearRegion(0, 0, self.cursor.row, self.cursor.col, template);
                if (self.cursor.row > 0) {
                    self.grid.clearRegion(0, 0, self.cursor.row - 1, self.grid.cols - 1, template);
                }
            },
            2, 3 => {
                // Erase entire display
                self.grid.clearRegion(0, 0, self.grid.rows - 1, self.grid.cols - 1, template);
                if (mode == 3) {
                    // Also clear scrollback
                    self.scrollback.clear();
                    if (!self.modes.alt_screen) self.pruneMarks();
                }
                // Clearing the whole display clears its image overlays too.
                self.graphicsClearScreen();
            },
            else => {},
        }
        self.markAllDirty();
    }

    /// Erase line (EL)
    pub fn eraseLine(self: *Self, mode: u8) void {
        const template = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };

        switch (mode) {
            0 => {
                // Erase from cursor to end of line
                self.grid.clearRegion(self.cursor.row, self.cursor.col, self.cursor.row, self.grid.cols - 1, template);
            },
            1 => {
                // Erase from start of line to cursor
                self.grid.clearRegion(self.cursor.row, 0, self.cursor.row, self.cursor.col, template);
            },
            2 => {
                // Erase entire line
                self.grid.clearRegion(self.cursor.row, 0, self.cursor.row, self.grid.cols - 1, template);
            },
            else => {},
        }
        self.markDirty(self.cursor.row);
    }

    /// Insert blank characters at cursor (ICH)
    pub fn insertChar(self: *Self, count: u16) void {
        self.pending_wrap = false;
        if (self.cursor.col >= self.grid.cols) return;

        const row = self.cursor.row;
        const start_col = self.cursor.col;
        // At most every cell from the cursor to the right margin.
        const n: u16 = @min(count, self.grid.cols - start_col);

        // Shift characters right, from the margin back to the cursor.
        var col: u16 = self.grid.cols;
        while (col > start_col + n) {
            col -= 1;
            self.grid.getCell(row, col).* = self.grid.getCell(row, col - n).*;
        }

        // Fill inserted positions with blanks
        const blank = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };

        var fill_col: u16 = start_col;
        while (fill_col < start_col + n) : (fill_col += 1) {
            self.grid.getCell(row, fill_col).* = blank;
        }

        self.markDirty(row);
    }

    /// Delete characters at cursor (DCH) — ECMA-48 §8.3.26: the tail of the
    /// row slides left over the deleted cells; the freed end fills with blanks.
    pub fn deleteChar(self: *Self, count: u16) void {
        self.pending_wrap = false;
        if (self.cursor.col >= self.grid.cols or count == 0) return;
        const row = self.cursor.row;
        const cols = self.grid.cols;
        const n: u16 = @min(count, cols - self.cursor.col);

        var col: u16 = self.cursor.col;
        while (col + n < cols) : (col += 1) {
            self.grid.getCell(row, col).* = self.grid.getCell(row, col + n).*;
        }
        const blank = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };
        while (col < cols) : (col += 1) {
            self.grid.getCell(row, col).* = blank;
        }
        self.markDirty(row);
    }

    /// Erase characters at cursor (ECH) — ECMA-48 §8.3.41: N cells blanked in
    /// place; unlike DCH nothing shifts.
    pub fn eraseChars(self: *Self, count: u16) void {
        self.pending_wrap = false;
        if (self.cursor.col >= self.grid.cols or count == 0) return;
        const n: u16 = @min(count, self.grid.cols - self.cursor.col);
        const blank = Cell{
            .char = ' ',
            .fg = self.current_fg,
            .bg = self.current_bg,
            .attrs = .{},
            .width = 1,
        };
        var col: u16 = self.cursor.col;
        const end = self.cursor.col + n;
        while (col < end) : (col += 1) {
            self.grid.getCell(self.cursor.row, col).* = blank;
        }
        self.markDirty(self.cursor.row);
    }

    /// Set cursor position (CUP)
    pub fn setCursorPos(self: *Self, row: u16, col: u16) void {
        self.pending_wrap = false;
        const base_row: u16 = if (self.modes.origin) self.scroll_region.top else 0;
        const max_row: u16 = if (self.modes.origin) self.scroll_region.bottom else self.grid.rows - 1;

        self.cursor.row = @min(base_row +| row, max_row);
        self.cursor.col = @min(col, self.grid.cols - 1);
        // Explicit cursor repositioning breaks any soft-wrap chain into this row.
        self.grid.setRowWrapped(self.cursor.row, false);
    }

    /// Move cursor up (CUU)
    pub fn cursorUp(self: *Self, n: u16) void {
        self.pending_wrap = false;
        const min_row: u16 = if (self.modes.origin) self.scroll_region.top else 0;
        if (self.cursor.row >= min_row +| n) {
            self.cursor.row -= n;
        } else {
            self.cursor.row = min_row;
        }
    }

    /// Move cursor down (CUD)
    pub fn cursorDown(self: *Self, n: u16) void {
        self.pending_wrap = false;
        const max_row: u16 = if (self.modes.origin) self.scroll_region.bottom else self.grid.rows - 1;
        if (self.cursor.row +| n <= max_row) {
            self.cursor.row += n;
        } else {
            self.cursor.row = max_row;
        }
    }

    /// Move cursor forward (CUF)
    pub fn cursorForward(self: *Self, n: u16) void {
        self.pending_wrap = false;
        if (self.cursor.col +| n < self.grid.cols) {
            self.cursor.col += n;
        } else {
            self.cursor.col = self.grid.cols - 1;
        }
    }

    /// Move cursor backward (CUB)
    pub fn cursorBackward(self: *Self, n: u16) void {
        self.pending_wrap = false;
        if (self.cursor.col >= n) {
            self.cursor.col -= n;
        } else {
            self.cursor.col = 0;
        }
    }

    /// Save cursor state (DECSC)
    pub fn saveCursor(self: *Self) void {
        const saved = SavedCursor{
            .row = self.cursor.row,
            .col = self.cursor.col,
            .attrs = self.current_attrs,
            .fg = self.current_fg,
            .bg = self.current_bg,
            .origin_mode = self.modes.origin,
            .autowrap = self.modes.autowrap,
            .pending_wrap = self.pending_wrap,
            .charsets = self.charsets,
            .gl = self.gl,
            .gr = self.gr,
        };

        if (self.modes.alt_screen) {
            self.saved_cursor_alt = saved;
        } else {
            self.saved_cursor = saved;
        }
    }

    /// Restore cursor state (DECRC)
    pub fn restoreCursor(self: *Self) void {
        const saved = if (self.modes.alt_screen) self.saved_cursor_alt else self.saved_cursor;

        if (saved) |s| {
            self.cursor.row = @min(s.row, self.grid.rows - 1);
            self.cursor.col = @min(s.col, self.grid.cols - 1);
            self.current_attrs = s.attrs;
            self.current_fg = s.fg;
            self.current_bg = s.bg;
            self.modes.origin = s.origin_mode;
            self.modes.autowrap = s.autowrap;
            self.pending_wrap = s.pending_wrap;
            self.charsets = s.charsets;
            self.gl = s.gl;
            self.gr = s.gr;
        } else {
            self.pending_wrap = false;
        }
    }

    /// What happens to the alternate screen's contents across a switch.
    pub const AltContents = enum {
        /// Entering: show what a `.keep` exit left there (blank if nothing).
        /// Exiting: keep the contents for the next `.keep` entry. Mode 47.
        keep,
        /// Entering: start blank. Exiting: discard. Modes 1047/1049.
        clear,
    };

    /// Switch to the alternate screen buffer — SWAP semantics: the primary
    /// grid is stashed aside untouched and `self.grid` becomes the alternate
    /// grid, so every write path (putChar, erases, scrolls — they all target
    /// `self.grid`) is alt-correct with no per-callsite dispatch. The old
    /// design kept writing to the primary while readers looked at an
    /// always-empty alt grid: vim rendered into your scrollback and quitting
    /// it never restored the screen.
    pub fn enterAltScreen(self: *Self, contents: AltContents) !void {
        if (self.modes.alt_screen) return;

        const alt = if (contents == .keep and self.kept_alt != null) blk: {
            const g = self.kept_alt.?;
            self.kept_alt = null;
            break :blk g;
        } else blk: {
            self.dropKeptAlt();
            break :blk try Grid.init(self.allocator, self.grid.rows, self.grid.cols);
        };
        self.alt_grid = self.grid; // stash the primary
        self.grid = alt;
        // Graphics ride the SAME swap: stash the primary placements/images and
        // give the alt screen a fresh empty set (DOOM's per-frame placements
        // must never leak back to the primary). Any in-flight transmission is
        // abandoned at the screen boundary.
        self.alt_graphics = self.graphics;
        self.graphics = .empty;
        self.abandonGraphicsTransmission();
        self.modes.alt_screen = true;
        self.pending_wrap = false;
        self.markAllDirty();
        self.graphics_gen +%= 1;
    }

    /// Return to the main screen buffer, restoring the stashed primary grid
    /// byte-exact (what `less`/vim quitting expects). The alternate screen's
    /// text is kept for the next `.keep` entry or discarded, per `contents`;
    /// its images are always discarded.
    pub fn exitAltScreen(self: *Self, contents: AltContents) void {
        if (!self.modes.alt_screen) return;

        if (self.alt_grid) |g| {
            self.dropKeptAlt();
            switch (contents) {
                .keep => self.kept_alt = self.grid,
                .clear => self.grid.deinit(), // the alt screen's contents die here
            }
            self.grid = g;
            self.alt_grid = null;
        }
        // Discard the alt screen's graphics (freeing every image and signalling
        // the freed ids so the host releases the textures) and restore the
        // stashed primary set byte-for-byte.
        if (self.alt_graphics) |primary| {
            self.graphics.deinit(self.allocator, &self.graphics_freed);
            self.graphics = primary;
            self.alt_graphics = null;
        }
        self.abandonGraphicsTransmission();
        self.modes.alt_screen = false;
        self.pending_wrap = false;
        self.markAllDirty();
        self.graphics_gen +%= 1;
    }

    fn dropKeptAlt(self: *Self) void {
        if (self.kept_alt) |*g| g.deinit();
        self.kept_alt = null;
    }

    /// Resize terminal
    pub fn resize(self: *Self, rows: u16, cols: u16) !void {
        if (self.rewrap and rows > 0 and cols > 0) return self.resizeRewrapped(rows, cols);
        // Losing rows below the cursor drops blank space; losing rows the
        // cursor sits on or above would drop the lines the application just
        // wrote (and the prompt). Like xterm, scroll the top of the primary
        // screen into scrollback instead, so the cursor's line stays on
        // screen. The alternate screen is the application's to redraw.
        if (rows > 0 and rows < self.grid.rows and self.cursor.row >= rows and !self.modes.alt_screen) {
            const excess: u16 = self.cursor.row - rows + 1;
            self.scroll_region = .{ .top = 0, .bottom = self.grid.rows - 1 };
            self.scrollUp(excess);
            self.cursor.row -= excess;
            if (self.saved_cursor) |*sc| sc.row -|= excess;
        }
        const old_cols = self.grid.cols;
        try self.grid.resize(rows, cols);
        if (self.alt_grid) |*g| {
            try g.resize(rows, cols);
        }
        if (self.kept_alt) |*g| try g.resize(rows, cols);
        try self.scrollback.resizeCols(cols);

        self.scroll_region = .{ .top = 0, .bottom = rows - 1 };

        // Ensure cursor is in bounds
        if (self.cursor.row >= rows) self.cursor.row = rows - 1;
        if (self.cursor.col >= cols) self.cursor.col = cols - 1;

        // A line that was full has room again: a deferred wrap no longer
        // applies, and the next character follows the last one.
        if (cols > old_cols) {
            if (self.pending_wrap) {
                self.pending_wrap = false;
                self.cursor.col += 1;
            }
            for ([_]*?SavedCursor{ &self.saved_cursor, &self.saved_cursor_alt }) |slot| {
                if (slot.*) |*sc| if (sc.pending_wrap) {
                    sc.pending_wrap = false;
                    sc.col += 1;
                };
            }
        }

        // Resize dirty tracking
        self.dirty_rows.deinit();
        self.dirty_rows = try std.DynamicBitSet.initFull(self.allocator, rows);

        // Resize tab stops
        self.tab_stops.deinit();
        self.tab_stops = try defaultTabStops(self.allocator, cols);
    }

    fn defaultTabStops(allocator: std.mem.Allocator, cols: u16) !std.DynamicBitSet {
        var stops = try std.DynamicBitSet.initEmpty(allocator, cols);
        var col: usize = 8;
        while (col < cols) : (col += 8) stops.set(col);
        return stops;
    }

    /// `resize` with `rewrap`. All memory is had before anything changes: on an
    /// error the terminal is as it was.
    fn resizeRewrapped(self: *Self, rows: u16, cols: u16) !void {
        const alt = self.modes.alt_screen;
        const primary: *Grid = if (alt and self.alt_grid != null) &self.alt_grid.? else &self.grid;
        const graphics: *gfx.GraphicsState = if (alt and self.alt_graphics != null) &self.alt_graphics.? else &self.graphics;
        // While the alternate screen shows, the cursor is that one's.
        const cursor_row: u16 = if (alt) (if (self.saved_cursor) |c| c.row else 0) else self.cursor.row;

        var r: Rewrap = .{ .history = &self.scrollback, .grid = primary, .cols = cols };
        var used: u16 = primary.rows;
        while (used > 1 and used - 1 > cursor_row and Rewrap.contentOf(primary.rowSlice(used - 1)) == 0) used -= 1;
        r.count = self.scrollback.len + used;
        const before: i64 = @intCast(self.scrollback.len);
        const oldest = graphics.epoch - before;

        const map = try self.allocator.alloc(usize, r.count);
        defer self.allocator.free(map);
        var history = try Scrollback.init(self.allocator, self.scrollback.capacity_lines, cols);
        errdefer history.deinit();
        var grid = try Grid.init(self.allocator, rows, cols);
        errdefer grid.deinit();
        var other: ?Grid = if (alt) try self.grid.resized(rows, cols) else null;
        errdefer if (other) |*g| g.deinit();
        var kept: ?Grid = if (self.kept_alt) |*g| try g.resized(rows, cols) else null;
        errdefer if (kept) |*g| g.deinit();
        const line = try self.allocator.alloc(Cell, cols);
        defer self.allocator.free(line);
        var dirty = try std.DynamicBitSet.initFull(self.allocator, rows);
        errdefer dirty.deinit();
        const stops = try defaultTabStops(self.allocator, cols);

        // Where everything goes, and then it goes there.
        r.line = line;
        r.map = map;
        if (!alt) r.points[0] = .{ .row = self.scrollback.len + self.cursor.row, .col = @as(usize, self.cursor.col) + @intFromBool(self.pending_wrap) };
        if (self.saved_cursor) |c| r.points[1] = .{ .row = self.scrollback.len + @min(c.row, used - 1), .col = @as(usize, c.col) + @intFromBool(c.pending_wrap) };
        const total = r.run(null);
        const main: Rewrap.Point = r.found[if (alt) 1 else 0] orelse .{ .row = map[r.count - 1], .col = 0 };
        // What was at the bottom stays there; else the first line on the screen
        // stays the first. The cursor's line is always on the screen.
        const anchor = map[self.scrollback.len];
        const least = total -| rows;
        const top = @min(if (used == primary.rows) least else @max(anchor, least), main.row);
        r.top = top;
        _ = r.run(.{ .history = &history, .grid = &grid });

        // The first line that was on the screen keeps its number.
        const epoch = graphics.epoch + @as(i64, @intCast(top)) - @as(i64, @intCast(anchor));
        const T = struct {
            fn lineOf(m: []const usize, first: i64, at: i64, new_top: usize, new_epoch: i64) i64 {
                // Older than what is held, or below what is used: as far from it as it was.
                const i = at - first;
                const known: usize = @intCast(std.math.clamp(i, 0, @as(i64, @intCast(m.len)) - 1));
                return new_epoch + @as(i64, @intCast(m[known])) - @as(i64, @intCast(new_top)) + (i - @as(i64, @intCast(known)));
            }
        };
        for (self.marks.items) |*m| m.line = T.lineOf(map, oldest, m.line, top, epoch);
        for (graphics.placements.items) |*p| p.anchor_line = T.lineOf(map, oldest, p.anchor_line, top, epoch);
        graphics.next_expiry = std.math.minInt(i64);
        graphics.epoch = epoch;
        self.graphics_gen +%= 1;
        // A view into the past goes on showing the line it had at its top.
        if (self.scrollback_offset > 0) {
            const shown = map[self.scrollback.len - @min(self.scrollback_offset, self.scrollback.len)];
            self.scrollback_offset = @intCast(@min(top -| shown, history.len));
        }

        self.scrollback.deinit();
        self.scrollback = history;
        primary.deinit();
        primary.* = grid;
        if (other) |g| {
            self.grid.deinit();
            self.grid = g;
        }
        if (kept) |g| {
            self.kept_alt.?.deinit();
            self.kept_alt = g;
        }
        self.dirty_rows.deinit();
        self.dirty_rows = dirty;
        self.tab_stops.deinit();
        self.tab_stops = stops;
        self.scroll_region = .{ .top = 0, .bottom = rows - 1 };

        if (alt) {
            self.cursor.row = @min(self.cursor.row, rows - 1);
            self.cursor.col = @min(self.cursor.col, cols - 1);
            self.pending_wrap = false;
        } else {
            const at = r.place(main, rows);
            self.cursor.row = at.row;
            self.cursor.col = at.col;
            self.pending_wrap = at.pending;
        }
        if (self.saved_cursor) |*c| {
            const at = r.place(r.found[1].?, rows);
            c.row = at.row;
            c.col = at.col;
            c.pending_wrap = at.pending;
        }
        if (self.saved_cursor_alt) |*c| {
            c.row = @min(c.row, rows - 1);
            c.col = @min(c.col, cols - 1);
            c.pending_wrap = false;
        }
        const marked: i64 = epoch - @as(i64, @intCast(self.scrollback.len));
        var k: usize = 0;
        while (k < self.marks.items.len and self.marks.items[k].line < marked) k += 1;
        std.mem.copyForwards(Mark, self.marks.items[0 .. self.marks.items.len - k], self.marks.items[k..]);
        self.marks.items.len -= k;
        if (self.marks.items.len > 0) self.marks_touched = marked;
        if (graphics.prune(self.allocator, marked, &self.graphics_freed)) self.graphics_gen +%= 1;
    }

    /// Mark a row as dirty (needs redraw)
    pub fn markDirty(self: *Self, row: u16) void {
        if (row < self.dirty_rows.capacity()) {
            self.dirty_rows.set(row);
        }
    }

    /// Mark all rows as dirty
    pub fn markAllDirty(self: *Self) void {
        self.dirty_rows.setRangeValue(.{ .start = 0, .end = self.grid.rows }, true);
    }

    /// Clear all dirty flags
    pub fn clearDirty(self: *Self) void {
        self.dirty_rows.setRangeValue(.{ .start = 0, .end = self.grid.rows }, false);
    }

    /// Check if a row is dirty
    pub fn isDirty(self: *const Self, row: u16) bool {
        if (row < self.dirty_rows.capacity()) {
            return self.dirty_rows.isSet(row);
        }
        return true;
    }

    /// Get current grid (main or alt)
    /// The grid being displayed AND written. With swap-based alt screen this
    /// is always `self.grid` — `alt_grid` only ever holds the stashed PRIMARY
    /// while alt mode is active (never render that one).
    pub fn getCurrentGrid(self: *Self) *Grid {
        return &self.grid;
    }

    /// Set the window title (OSC 0/2). A title is text that hosts write into
    /// title escapes of their own, so control characters (C0, DEL, C1) and
    /// bytes that are not UTF-8 are dropped, and one that does not fit is cut
    /// between characters.
    pub fn setTitle(self: *Self, text: []const u8) void {
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
                i += 1;
                continue;
            };
            const cp = if (i + len <= text.len) std.unicode.utf8Decode(text[i..][0..len]) catch null else null;
            if (cp == null) {
                i += 1;
                continue;
            }
            const control = cp.? < 0x20 or (cp.? >= 0x7F and cp.? < 0xA0);
            if (!control) {
                if (n + len > self.title.len) break;
                @memcpy(self.title[n..][0..len], text[i..][0..len]);
                n += len;
            }
            i += len;
        }
        self.title_len = n;
    }

    /// DECSCUSR (CSI Ps SP q): 0/1 blinking block, 2 steady block, 3/4 underline,
    /// 5/6 bar — odd numbers blink, even are steady.
    pub fn setCursorStyle(self: *Self, n: u16) void {
        switch (n) {
            0, 1 => { self.cursor_shape = 0; self.cursor_blink = true; },
            2 => { self.cursor_shape = 0; self.cursor_blink = false; },
            3 => { self.cursor_shape = 1; self.cursor_blink = true; },
            4 => { self.cursor_shape = 1; self.cursor_blink = false; },
            5 => { self.cursor_shape = 2; self.cursor_blink = true; },
            6 => { self.cursor_shape = 2; self.cursor_blink = false; },
            else => {},
        }
    }

    /// Queue a device-report reply for the host to write back to the PTY.
    /// Dropped whole when it does not fit: a truncated escape sequence on the
    /// wire is worse than no answer at all, because the app parses the
    /// fragment as literal keystrokes.
    pub fn queueResponse(self: *Self, bytes: []const u8) void {
        if (bytes.len > self.resp_pending.len - self.resp_len) return;
        @memcpy(self.resp_pending[self.resp_len..][0..bytes.len], bytes);
        self.resp_len += bytes.len;
    }

    /// The working directory last reported with OSC 7, or empty.
    pub fn reportedCwd(self: *const Self) []const u8 {
        return self.cwd.items;
    }

    /// Record an OSC 7 directory (at most CWD_CAP bytes). On allocation
    /// failure the previous one stands.
    pub fn setCwd(self: *Self, path: []const u8) void {
        if (path.len > CWD_CAP) return;
        var next: std.ArrayListUnmanaged(u8) = .empty;
        next.appendSlice(self.allocator, path) catch return;
        self.cwd.deinit(self.allocator);
        self.cwd = next;
    }

    // =========================================================================
    // OSC 52 clipboard writes
    // =========================================================================

    /// The OSC 52 payload ("Pc;Pd", Pd = base64) waiting for the host, or
    /// empty. Always a whole payload as the application wrote it.
    pub fn pendingClipboard(self: *const Self) []const u8 {
        return self.clipboard_pending.items;
    }

    /// The host has taken the pending payload.
    pub fn clearClipboard(self: *Self) void {
        self.clipboard_pending.clearAndFree(self.allocator);
    }

    pub fn clipboardStart(self: *Self) void {
        self.clipboard_accum.clearRetainingCapacity();
        self.clipboard_overflow = false;
    }

    pub fn clipboardPut(self: *Self, byte: u8) void {
        if (self.clipboard_overflow) return;
        if (self.clipboard_accum.items.len >= CLIPBOARD_CAP) {
            self.clipboard_overflow = true;
            return;
        }
        self.clipboard_accum.append(self.allocator, byte) catch {
            self.clipboard_overflow = true;
        };
    }

    /// The OSC 52 string ended. A payload over CLIPBOARD_CAP is dropped
    /// whole (never cut mid-base64, which the host would decode to garbage
    /// or a silent no-op); a well-formed one replaces the pending payload.
    /// `Pd` = "?" asks for the clipboard's contents: that is refused with an
    /// empty reply, so an application waiting for an answer gets one, and the
    /// host's clipboard never reaches the application.
    pub fn clipboardEnd(self: *Self) void {
        defer {
            self.clipboard_accum.clearAndFree(self.allocator);
            self.clipboard_overflow = false;
        }
        if (self.clipboard_overflow) return;
        const payload = self.clipboard_accum.items;
        const semi = std.mem.indexOfScalar(u8, payload, ';') orelse return;
        const pc = payload[0..semi];
        if (std.mem.eql(u8, payload[semi + 1 ..], "?")) {
            // Echo the selection only when it is one xterm defines.
            const valid = pc.len <= 16 and for (pc) |ch| {
                if (std.mem.indexOfScalar(u8, "cpqs01234567", ch) == null) break false;
            } else true;
            var buf: [32]u8 = undefined;
            const reply = std.fmt.bufPrint(&buf, "\x1b]52;{s};\x1b\\", .{if (valid) pc else "c"}) catch return;
            self.queueResponse(reply);
            return;
        }
        std.mem.swap(std.ArrayListUnmanaged(u8), &self.clipboard_pending, &self.clipboard_accum);
    }

    // =========================================================================
    // OSC 133 semantic-prompt marks
    // =========================================================================

    /// Record an OSC 133 mark at the cursor's line. Primary screen only: a
    /// full-screen application's alternate screen has no history and no
    /// shell prompt.
    ///
    /// The list stays ordered by line. A mark written ABOVE marks already
    /// held means the screen was rewritten there (`clear`, a redraw from the
    /// top), so everything after it is stale: marks on later lines are
    /// dropped, and so is an earlier mark of the same kind on this line
    /// together with whatever was recorded on this line after it.
    pub fn recordMark(self: *Self, kind: Mark.Kind, exit: ?i32) void {
        if (self.modes.alt_screen) return;
        const line = self.graphics.epoch + @as(i64, self.cursor.row);
        var end = self.marks.items.len;
        while (end > 0 and self.marks.items[end - 1].line > line) end -= 1;
        var j = end;
        while (j > 0 and self.marks.items[j - 1].line == line) : (j -= 1) {
            if (self.marks.items[j - 1].kind == kind) {
                end = j - 1;
                break;
            }
        }
        self.marks.items.len = end;
        if (self.marks.items.len >= MAX_MARKS) {
            const drop = self.marks.items.len - MAX_MARKS + 1;
            std.mem.copyForwards(Mark, self.marks.items[0 .. self.marks.items.len - drop], self.marks.items[drop..]);
            self.marks.items.len -= drop;
        }
        self.marks.append(self.allocator, .{ .line = line, .kind = kind, .exit = exit }) catch return;
        self.marks_touched = if (self.marks_touched) |t| @min(t, line) else line;
    }

    /// Absolute line number of the primary screen's row 0, also while the
    /// alternate screen is showing (its epoch is stashed with its graphics).
    pub fn primaryEpoch(self: *const Self) i64 {
        if (self.alt_graphics) |g| return g.epoch;
        return self.graphics.epoch;
    }

    /// Drop marks on lines no longer held (scrolled out of, or cleared from,
    /// the scrollback). Marks are ordered, so this is a prefix; it costs one
    /// comparison when there is nothing to drop (the scroll hot path).
    fn pruneMarks(self: *Self) void {
        const oldest = self.graphics.epoch - @as(i64, @intCast(self.scrollback.len));
        const items = self.marks.items;
        if (items.len == 0 or items[0].line >= oldest) return;
        var k: usize = 0;
        while (k < items.len and items[k].line < oldest) k += 1;
        std.mem.copyForwards(Mark, items[0 .. items.len - k], items[k..]);
        self.marks.items.len -= k;
    }

    /// Read-and-clear the lowest line whose marks changed.
    pub fn takeMarksTouched(self: *Self) ?i64 {
        const t = self.marks_touched;
        self.marks_touched = null;
        return t;
    }

    /// The marks on lines `[from, until)`, a slice of the ordered list.
    pub fn marksIn(self: *const Self, from: i64, until: i64) []const Mark {
        const items = self.marks.items;
        var a: usize = 0;
        while (a < items.len and items[a].line < from) a += 1;
        var b = a;
        while (b < items.len and items[b].line < until) b += 1;
        return items[a..b];
    }

    pub fn reset(self: *Self) void {
        // RIS returns to the primary screen: resetting `modes` alone would
        // leave the alternate grid showing as "primary" with the real primary
        // stashed, and the next alt-screen entry would overwrite (leak) it.
        self.exitAltScreen(.clear);
        self.dropKeptAlt();
        self.cursor = .{};
        self.pending_wrap = false;
        self.resp_len = 0; // RIS: replies owed to the pre-reset app are void
        self.current_attrs = .{};
        self.current_fg = .{ .default = {} };
        self.current_bg = .{ .default = {} };
        self.scroll_region = .{ .top = 0, .bottom = self.grid.rows - 1 };
        self.modes = .{};
        self.charsets = .{ .ascii, .ascii, .ascii, .ascii };
        self.gl = .g0;
        self.gr = .g1;
        self.single_shift = null;

        self.grid.clearRegion(0, 0, self.grid.rows - 1, self.grid.cols - 1, Cell.default);
        self.markAllDirty();

        self.graphicsClearScreen();
        self.abandonGraphicsTransmission();
    }

    // =========================================================================
    // Inline graphics (Kitty protocol, Phase 1)
    // =========================================================================

    /// Absolute line index of grid logical row 0 for the active screen, adjusted
    /// for the current scrollback view (the top visible line).
    pub fn graphicsViewportTopAbs(self: *const Self) i64 {
        const back: i64 = if (self.modes.alt_screen)
            0
        else
            @intCast(@min(self.scrollback_offset, self.scrollback.len));
        return self.graphics.epoch - back;
    }

    /// Oldest absolute line index still retained (in the grid or scrollback).
    /// A placement whose whole rect is above this has scrolled out of history.
    fn graphicsMinRetainedAbs(self: *const Self) i64 {
        if (self.modes.alt_screen) return self.graphics.epoch;
        return self.graphics.epoch - @as(i64, @intCast(self.scrollback.len));
    }

    /// Free every image/placement on the active screen (ED2/3, reset).
    fn graphicsClearScreen(self: *Self) void {
        if (self.graphics.placements.items.len == 0 and self.graphics.images.items.len == 0) return;
        self.graphics.clearAll(self.allocator, &self.graphics_freed);
        self.graphics_gen +%= 1;
    }

    /// Drop any in-flight chunked transmission + reset the APC accumulator.
    fn abandonGraphicsTransmission(self: *Self) void {
        if (self.graphics_pending) |*p| {
            p.data.deinit(self.allocator);
            self.graphics_pending = null;
        }
        self.apc_accum.clearRetainingCapacity();
        self.apc_overflow = false;
    }

    /// APC begin (ESC _): reset the payload accumulator.
    pub fn graphicsApcStart(self: *Self) void {
        self.apc_accum.clearRetainingCapacity();
        self.apc_overflow = false;
    }

    /// APC payload byte: append to the streaming accumulator (size-bounded).
    pub fn graphicsApcPut(self: *Self, byte: u8) void {
        if (self.apc_overflow) return;
        if (self.apc_accum.items.len >= self.apc_cap) {
            self.apc_overflow = true;
            return;
        }
        self.apc_accum.append(self.allocator, byte) catch {
            self.apc_overflow = true;
        };
    }

    /// APC terminated (ST): parse + dispatch the Kitty graphics command.
    pub fn graphicsApcEnd(self: *Self) void {
        defer if (self.apc_accum.capacity > APC_KEEP_BYTES)
            self.apc_accum.clearAndFree(self.allocator)
        else
            self.apc_accum.clearRetainingCapacity();
        if (self.apc_overflow) {
            self.abandonGraphicsTransmission();
            return;
        }
        const payload = self.apc_accum.items;
        // Kitty graphics commands begin with 'G'. Anything else is some other
        // APC string we don't handle — ignore it (never touches the grid).
        if (payload.len == 0 or payload[0] != 'G') return;

        const body = payload[1..];
        const semi = std.mem.indexOfScalar(u8, body, ';');
        const ctrl_s = if (semi) |s| body[0..s] else body;
        const data_s = if (semi) |s| body[s + 1 ..] else body[body.len..];
        const ctrl = gfx.Control.parse(ctrl_s);

        // Continuation of an in-flight chunked transmission.
        if (self.graphics_pending != null) {
            self.graphicsAppendChunk(data_s);
            if (!(ctrl.has_m and ctrl.m == 1)) self.graphicsFinalizePending();
            return;
        }

        switch (ctrl.a) {
            .place => {
                self.graphicsPlace(ctrl.i, @intCast(@min(ctrl.c, 65535)), @intCast(@min(ctrl.r, 65535)));
            },
            .delete => self.graphicsDelete(ctrl.d, ctrl.i),
            .transmit, .transmit_place => {
                // Whitelist: direct base64 only; RGB/RGBA/PNG only.
                if (ctrl.t != 'd') return;
                const fmt = gfx.ImageFormat.fromKitty(ctrl.f) orelse return;
                if (ctrl.has_m and ctrl.m == 1) {
                    // First frame of a chunked transmission — start accumulating.
                    var pend = GfxPending{
                        .id = ctrl.i,
                        .format = fmt,
                        .width = ctrl.s,
                        .height = ctrl.v,
                        .action = ctrl.a,
                        .cols = @intCast(@min(ctrl.c, 65535)),
                        .rows = @intCast(@min(ctrl.r, 65535)),
                        .col = self.cursor.col,
                        .row = self.cursor.row,
                    };
                    pend.data.appendSlice(self.allocator, data_s) catch {
                        pend.data.deinit(self.allocator);
                        return;
                    };
                    self.graphics_pending = pend;
                } else {
                    // Single-frame transmission — decode directly, no copy.
                    self.graphicsCommit(fmt, ctrl.i, ctrl.s, ctrl.v, ctrl.a, @intCast(@min(ctrl.c, 65535)), @intCast(@min(ctrl.r, 65535)), self.cursor.col, self.cursor.row, data_s);
                }
            },
            .unknown => {},
        }
    }

    fn graphicsAppendChunk(self: *Self, data_s: []const u8) void {
        const p = &self.graphics_pending.?;
        if (p.data.items.len + data_s.len > self.apc_cap) {
            // Over cap — abandon this transmission.
            p.data.deinit(self.allocator);
            self.graphics_pending = null;
            return;
        }
        p.data.appendSlice(self.allocator, data_s) catch {
            p.data.deinit(self.allocator);
            self.graphics_pending = null;
        };
    }

    fn graphicsFinalizePending(self: *Self) void {
        const p = self.graphics_pending orelse return;
        self.graphics_pending = null;
        var data = p.data;
        defer data.deinit(self.allocator);
        self.graphicsCommit(p.format, p.id, p.width, p.height, p.action, p.cols, p.rows, p.col, p.row, data.items);
    }

    /// Decode the base64 payload, store the image, and (for a=T) place it.
    fn graphicsCommit(
        self: *Self,
        fmt: gfx.ImageFormat,
        id: u32,
        width: u32,
        height: u32,
        action: gfx.Action,
        cols: u16,
        rows: u16,
        col: u16,
        row: u16,
        b64: []const u8,
    ) void {
        const decoded = decodeBase64(self.allocator, b64) orelse return;
        if (!gfx.validImage(fmt, width, height, decoded.len)) {
            self.allocator.free(decoded);
            return;
        }
        const img = gfx.Image{
            .id = id,
            .width = width,
            .height = height,
            .format = fmt,
            .bytes = decoded,
        };
        const other_screen = if (self.alt_graphics) |g| g.total_bytes else 0;
        if (!self.graphics.putImage(self.allocator, img, self.image_cap -| other_screen, &self.graphics_freed)) {
            // Over a per-pane cap — drop. An old image with this id is gone.
            self.allocator.free(decoded);
            self.graphics_gen +%= 1;
            return;
        }
        self.graphics_gen +%= 1;
        if (action == .transmit_place) {
            self.graphicsPlaceAt(id, cols, rows, col, row);
        }
    }

    /// Place an already-transmitted image (a=p) at the current cursor.
    fn graphicsPlace(self: *Self, id: u32, cols: u16, rows: u16) void {
        self.graphicsPlaceAt(id, cols, rows, self.cursor.col, self.cursor.row);
    }

    fn graphicsPlaceAt(self: *Self, id: u32, cols: u16, rows: u16, col: u16, row: u16) void {
        const placed = self.graphics.place(self.allocator, .{
            .image_id = id,
            .anchor_line = self.graphics.epoch + @as(i64, row),
            .col = col,
            .cell_w = cols,
            .cell_h = rows,
            .z = 0,
        }, &self.graphics_freed);
        if (placed) self.graphics_gen +%= 1;
    }

    /// Delete (a=d). d='i'/'I' → by image id; d='a'/'A' → all.
    fn graphicsDelete(self: *Self, d: u8, id: u32) void {
        switch (d) {
            'a', 'A' => self.graphics.clearAll(self.allocator, &self.graphics_freed),
            'i', 'I' => self.graphics.freeImage(self.allocator, id, &self.graphics_freed),
            else => self.graphics.freeImage(self.allocator, id, &self.graphics_freed),
        }
        self.graphics_gen +%= 1;
    }
};

/// Decode standard (padded) base64 into a freshly allocated buffer, or null on
/// malformed input.
fn decodeBase64(allocator: std.mem.Allocator, src: []const u8) ?[]u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(src) catch return null;
    const buf = allocator.alloc(u8, n) catch return null;
    dec.decode(buf, src) catch {
        allocator.free(buf);
        return null;
    };
    return buf;
}

// =============================================================================
// Tests
// =============================================================================

test "cell attrs packed size" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(CellAttrs));
}

test "clearRegion matches the per-cell definition (rotated ring, changing templates)" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_c1ea);
    const rnd = prng.random();
    var a = try Grid.init(allocator, 7, 11);
    defer a.deinit();
    var b = try Grid.init(allocator, 7, 11);
    defer b.deinit();
    // Templates change between rounds, as the erase colour does (SGR then
    // ED/EL, or a scroll after a colour change): the cached blank row must
    // follow, including a change of colour alone.
    const templates = [_]Cell{
        .{ .char = '.' },
        .{ .char = '.', .bg = .{ .indexed = 4 } },
        .{ .char = ',' },
    };
    for (0..2000) |round| {
        const blank = templates[rnd.uintLessThan(usize, templates.len)];
        // Same contents, same ring rotation and wrap flags in both grids.
        const off = rnd.uintLessThan(usize, 7);
        a.row_offset = off;
        b.row_offset = off;
        for (a.cells, b.cells, 0..) |*ca, *cb, i| {
            const ch: u21 = 'A' + @as(u21, @intCast((i + round) % 26));
            ca.* = .{ .char = ch };
            cb.* = ca.*;
        }
        for (a.wrapped, b.wrapped) |*wa, *wb| {
            wa.* = rnd.boolean();
            wb.* = wa.*;
        }
        // Regions include out-of-range and inverted bounds on purpose.
        const top = rnd.uintLessThan(u16, 9);
        const bottom = rnd.uintLessThan(u16, 9);
        const left = rnd.uintLessThan(u16, 13);
        const right = rnd.uintLessThan(u16, 13);
        a.clearRegion(top, left, bottom, right, blank);
        // The definition: every in-range cell of the rectangle, one by one.
        var r = top;
        while (r <= bottom and r < b.rows) : (r += 1) {
            var c = left;
            while (c <= right and c < b.cols) : (c += 1) b.getCell(r, c).* = blank;
            if (right >= b.cols - 1) b.setRowWrapped(r, false);
        }
        for (a.cells, b.cells) |ca, cb| try std.testing.expect(std.meta.eql(cb, ca));
        try std.testing.expectEqualSlices(bool, b.wrapped, a.wrapped);
    }
}

test "the width fast paths agree with the tables they skip" {
    // The TABLES (not the fast-pathed functions, which would agree with
    // themselves) have no entry below each threshold, and the threshold is
    // their first entry. A threshold set too high fails here.
    var cp: u21 = 0;
    while (cp < Terminal.WIDE_MIN) : (cp += 1) try std.testing.expect(!Terminal.wideTable(cp));
    cp = 0;
    while (cp < Terminal.ZERO_WIDTH_MIN) : (cp += 1) try std.testing.expect(!Terminal.zeroWidthTable(cp));
    try std.testing.expect(Terminal.wideTable(Terminal.WIDE_MIN));
    try std.testing.expect(Terminal.zeroWidthTable(Terminal.ZERO_WIDTH_MIN));
    // And the fast-pathed functions answer exactly as the tables do.
    cp = 0;
    while (cp < 0x20000) : (cp += 1) {
        try std.testing.expectEqual(Terminal.wideTable(cp), Terminal.isWideChar(cp));
        try std.testing.expectEqual(Terminal.zeroWidthTable(cp), Terminal.isZeroWidth(cp));
    }
}

test "grid basic operations" {
    const allocator = std.testing.allocator;

    var grid = try Grid.init(allocator, 24, 80);
    defer grid.deinit();

    try std.testing.expectEqual(@as(u16, 24), grid.rows);
    try std.testing.expectEqual(@as(u16, 80), grid.cols);

    // Write a character
    const cell = grid.getCell(0, 0);
    cell.char = 'A';

    try std.testing.expectEqual(@as(u21, 'A'), grid.getCellConst(0, 0).char);
}

test "terminal init and deinit" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, 24, 80, 1000);
    defer term.deinit();

    try std.testing.expectEqual(@as(u16, 24), term.grid.rows);
    try std.testing.expectEqual(@as(u16, 80), term.grid.cols);
}

/// Hands out blocks filled with `marker` and, at free, records whether any
/// byte past `kept_bytes` had been overwritten — i.e. whether the scrollback
/// wrote ring memory it never pushed a line into. Forwards to `child`.
const RingProbe = struct {
    child: std.mem.Allocator,
    kept_bytes: usize = 0,
    freed: usize = 0,
    written_past_kept: bool = false,

    const marker: u8 = 0x5C;

    fn allocator(self: *RingProbe) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *RingProbe = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, ra) orelse return null;
        @memset(p[0..len], marker);
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *RingProbe = @ptrCast(@alignCast(ctx));
        const from = @min(self.kept_bytes, mem.len);
        for (mem[from..]) |b| {
            if (b != marker) {
                self.written_past_kept = true;
                break;
            }
        }
        self.freed += 1;
        self.child.rawFree(mem, a, ra);
    }
};

test "scrollback ring is reserved, not written, until lines are pushed" {
    // Allocator.alloc/free fill with `undefined` (0xAA) in Debug, which is the
    // mode `zig build test` runs in; that fill is what commits the ring.
    var probe: RingProbe = .{ .child = std.testing.allocator };
    var sb = try Scrollback.init(probe.allocator(), 1000, 120);
    for (std.mem.sliceAsBytes(sb.cells)) |b| try std.testing.expectEqual(RingProbe.marker, b);

    var row: [120]Cell = @splat(Cell.default);
    row[0].char = 'x';
    sb.push(&row);
    sb.push(&row);
    probe.kept_bytes = 2 * 120 * @sizeOf(Cell);
    try std.testing.expectEqual(@as(u21, 'x'), sb.line(1)[0].char);

    sb.deinit();
    // The cells and the flags.
    try std.testing.expectEqual(@as(usize, 2), probe.freed);
    try std.testing.expect(!probe.written_past_kept);
}

test "scrollback resizeCols reserves the new ring and writes only retained lines" {
    var probe: RingProbe = .{ .child = std.testing.allocator };
    var sb = try Scrollback.init(probe.allocator(), 1000, 80);
    var row: [80]Cell = @splat(Cell.default);
    row[0].char = 'y';
    sb.push(&row);

    // The old ring held one line; its free must not fill the rest.
    probe.kept_bytes = 80 * @sizeOf(Cell);
    try sb.resizeCols(120);
    try std.testing.expect(!probe.written_past_kept);
    try std.testing.expectEqual(@as(usize, 1), probe.freed);
    try std.testing.expectEqual(@as(u21, 'y'), sb.line(0)[0].char);

    probe.kept_bytes = 120 * @sizeOf(Cell);
    sb.deinit();
    // The two rings of cells and the flags.
    try std.testing.expectEqual(@as(usize, 3), probe.freed);
    try std.testing.expect(!probe.written_past_kept);
}

test "scrollback push pads a row narrower than the ring with blanks" {
    var sb = try Scrollback.init(std.testing.allocator, 4, 8);
    defer sb.deinit();
    var wide: [8]Cell = @splat(Cell.default);
    for (&wide) |*c| c.char = 'w';
    // Fill every slot, wrap, then push a 3-cell row over the oldest.
    for (0..4) |_| sb.push(&wide);
    var short: [3]Cell = @splat(Cell.default);
    for (&short) |*c| c.char = 's';
    sb.push(&short);

    const newest = sb.line(sb.len - 1);
    for (newest[0..3]) |c| try std.testing.expectEqual(@as(u21, 's'), c.char);
    for (newest[3..]) |*c| try std.testing.expect(c.eql(&Cell.default));
}

test "scrollback with no capacity reserves nothing" {
    var probe: RingProbe = .{ .child = std.testing.allocator };
    var sb = try Scrollback.init(probe.allocator(), 0, 120);
    try std.testing.expectEqual(@as(usize, 0), sb.cells.len);
    sb.push(&[_]Cell{Cell.default});
    try sb.resizeCols(80);
    sb.deinit();
    try std.testing.expectEqual(@as(usize, 0), probe.freed);
}

test "terminal putChar" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, 24, 80, 100);
    defer term.deinit();

    term.putChar('H');
    term.putChar('i');

    try std.testing.expectEqual(@as(u21, 'H'), term.grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'i'), term.grid.getCellConst(0, 1).char);
    try std.testing.expectEqual(@as(u16, 2), term.cursor.col);
}

test "full-screen scroll rotates the ring and preserves logical order" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, 4, 8, 100);
    defer term.deinit();

    // One distinct char per row at column 0: '0' '1' '2' '3'.
    var r: u16 = 0;
    while (r < 4) : (r += 1) {
        term.setCursorPos(r, 0);
        term.putChar('0' + @as(u21, r));
    }

    term.scrollUp(1); // O(1) ring rotation on the full screen

    try std.testing.expectEqual(@as(u21, '1'), term.grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, '2'), term.grid.getCellConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, '3'), term.grid.getCellConst(2, 0).char);
    try std.testing.expectEqual(@as(u21, ' '), term.grid.getCellConst(3, 0).char); // new blank
    try std.testing.expect(term.grid.row_offset != 0); // rotated, not memcpy'd
    try std.testing.expectEqual(@as(usize, 1), term.scrollback.len); // '0' captured

    // scrollDown brings it back and re-blanks the top.
    term.scrollDown(1);
    try std.testing.expectEqual(@as(u21, ' '), term.grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, '1'), term.grid.getCellConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, '2'), term.grid.getCellConst(2, 0).char);
}

test "shrinking rows scrolls the top into history and keeps the cursor line" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, 6, 8, 100);
    defer term.deinit();

    // Rows '0'..'4', cursor on row 5 (a prompt) — the bottom of the screen.
    var r: u16 = 0;
    while (r < 5) : (r += 1) {
        term.setCursorPos(r, 0);
        term.putChar('0' + @as(u21, r));
    }
    term.setCursorPos(5, 0);
    term.putChar('$');
    const top_before = term.graphics.epoch;

    try term.resize(3, 8);

    // The last three lines survive, the first three are history.
    try std.testing.expectEqual(@as(u21, '3'), term.grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(u21, '4'), term.grid.getCellConst(1, 0).char);
    try std.testing.expectEqual(@as(u21, '$'), term.grid.getCellConst(2, 0).char);
    try std.testing.expectEqual(@as(u16, 2), term.cursor.row);
    try std.testing.expectEqual(@as(usize, 3), term.scrollback.len);
    try std.testing.expectEqual(top_before + 3, term.graphics.epoch);

    // Growing back adds blank rows below; nothing moves.
    try term.resize(6, 8);
    try std.testing.expectEqual(@as(u21, '$'), term.grid.getCellConst(2, 0).char);
    try std.testing.expectEqual(@as(u16, 2), term.cursor.row);
}

test "shrinking rows with the cursor high up only drops blank rows below" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, 6, 8, 100);
    defer term.deinit();
    term.putChar('a');
    try term.resize(3, 8);
    try std.testing.expectEqual(@as(u21, 'a'), term.grid.getCellConst(0, 0).char);
    try std.testing.expectEqual(@as(usize, 0), term.scrollback.len);
}

test "putPrintableRun matches byte-by-byte putChar (incl. autowrap)" {
    const allocator = std.testing.allocator;

    var a = try Terminal.init(allocator, 4, 10, 50);
    defer a.deinit();
    var b = try Terminal.init(allocator, 4, 10, 50);
    defer b.deinit();

    const text = "Hello, World! 123"; // 17 chars over 10 cols => wraps once

    for (text) |ch| a.putChar(ch);
    b.putPrintableRun(text);

    var i: u16 = 0;
    while (i < 4 * 10) : (i += 1) {
        const rr = i / 10;
        const cc = i % 10;
        try std.testing.expectEqual(a.grid.getCellConst(rr, cc).char, b.grid.getCellConst(rr, cc).char);
    }
    try std.testing.expectEqual(a.cursor.row, b.cursor.row);
    try std.testing.expectEqual(a.cursor.col, b.cursor.col);
}

test "ring buffer" {
    const allocator = std.testing.allocator;

    var rb = try RingBuffer(u32).init(allocator, 3);
    defer rb.deinit(allocator);

    rb.push(1);
    rb.push(2);
    rb.push(3);

    try std.testing.expectEqual(@as(u32, 1), rb.get(0).?.*);
    try std.testing.expectEqual(@as(u32, 2), rb.get(1).?.*);
    try std.testing.expectEqual(@as(u32, 3), rb.get(2).?.*);

    // Push more, oldest should be overwritten
    rb.push(4);
    try std.testing.expectEqual(@as(u32, 2), rb.get(0).?.*);
    try std.testing.expectEqual(@as(u32, 3), rb.get(1).?.*);
    try std.testing.expectEqual(@as(u32, 4), rb.get(2).?.*);
}

// ---- rewrap -------------------------------------------------------------------------------------

/// Feed `text` with `|` for a new line.
fn say(t: *Terminal, text: []const u8) void {
    var it = (std.unicode.Utf8View.init(text) catch @panic("not UTF-8")).iterator();
    while (it.nextCodepoint()) |c| {
        if (c == '|') {
            t.newline();
            t.carriageReturn();
        } else t.putChar(c);
    }
}

fn testTerminal(rows: u16, cols: u16, history: u32) !Terminal {
    var t = try Terminal.init(std.testing.allocator, rows, cols, history);
    t.rewrap = true;
    return t;
}

/// History and screen, a line each, without the blanks at the end; `>` after one that runs on, `/` before the
/// screen, `#` where the cursor is (`*` with a wrap to come).
fn showAll(t: *Terminal, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (0..t.scrollback.len + t.grid.rows) |i| {
        const h = t.scrollback.len;
        if (i == h) w.writeAll("/") catch @panic("room");
        const cells = if (i < h) t.scrollback.line(i) else t.grid.rowSlice(@intCast(i - h));
        const here = !t.modes.alt_screen and i >= h and i - h == t.cursor.row;
        const on = if (i < h) t.scrollback.isWrapped(i) else t.grid.isRowWrapped(@intCast(i - h));
        var n = if (on) cells.len else Rewrap.contentOf(cells);
        if (here) n = @max(n, t.cursor.col + 1);
        for (cells[0..n], 0..) |*c, x| {
            if (here and x == t.cursor.col) w.writeAll(if (t.pending_wrap) "*" else "#") catch @panic("room");
            if (c.width == 0) continue;
            if (!here or x != t.cursor.col or t.pending_wrap or c.char != ' ') w.print("{u}", .{c.char}) catch @panic("room");
        }
        w.writeAll(if (on) ">|" else "|") catch @panic("room");
    }
    return std.mem.trimEnd(u8, w.buffered(), "|");
}

fn expectAll(t: *Terminal, want: []const u8) !void {
    var b: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(want, showAll(t, &b));
}

test "rewrap: a narrower screen loses nothing, and the old size brings everything back" {
    var t = try testTerminal(4, 8, 100);
    defer t.deinit();
    say(&t, "abcdefgh12|short||$ x");
    try expectAll(&t, "abcdefgh>|/12|short||$ x#");
    try t.resize(4, 4);
    try expectAll(&t, "abcd>|efgh>|12|/shor>|t||$ x#");
    try t.resize(4, 5);
    try expectAll(&t, "abcde>|/fgh12|short||$ x#");
    try t.resize(4, 8);
    try expectAll(&t, "abcdefgh>|/12|short||$ x#");
    try t.resize(4, 10);
    try expectAll(&t, "/abcdefgh12|short||$ x#");
    // And taller, there are blanks below.
    try t.resize(6, 10);
    try expectAll(&t, "/abcdefgh12|short||$ x#");
}

test "rewrap: a screen that is not full keeps its first line first" {
    var t = try testTerminal(4, 8, 100);
    defer t.deinit();
    say(&t, "old1|old2|old3|old4|old5");
    // As `clear` does: what was on the screen is gone, history is not.
    t.grid.clearRegion(0, 0, 3, 7, Cell.default);
    t.cursor.row = 0;
    t.cursor.col = 0;
    say(&t, "abcdefgh");
    try expectAll(&t, "old1|/abcdefg*h");
    try t.resize(4, 10);
    try expectAll(&t, "old1|/abcdefgh#");
    try t.resize(4, 4);
    try expectAll(&t, "old1|/abcd>|efg*h");
    say(&t, "i");
    try t.resize(4, 20);
    try expectAll(&t, "old1|/abcdefghi#");
}

test "rewrap: the cursor stays at its character, and blanks before it were typed" {
    var t = try testTerminal(3, 10, 10);
    defer t.deinit();
    say(&t, "$ ab    ");
    try t.resize(3, 4);
    try expectAll(&t, "/$ ab>|   * ");
    say(&t, "c");
    try t.resize(3, 10);
    try expectAll(&t, "/$ ab    c#");
    t.cursor.col = 3;
    try t.resize(3, 3);
    try expectAll(&t, "/$ a>|#b  >|  c");
}

test "rewrap: wide characters are never cut in two" {
    var t = try testTerminal(6, 6, 20);
    defer t.deinit();
    say(&t, "a漢字漢字|x");
    try expectAll(&t, "/a漢字 >|漢字|x#");
    try t.resize(6, 5);
    try expectAll(&t, "/a漢字>|漢字|x#");
    try t.resize(6, 4);
    try expectAll(&t, "/a漢 >|字漢>|字|x#");
    try t.resize(6, 12);
    try expectAll(&t, "/a漢字漢字|x#");
    for (0..9) |c| try std.testing.expectEqual(@as(u2, if (c == 0) 1 else if (c % 2 == 1) 2 else 0), t.grid.getCell(0, @intCast(c)).width);
}

test "rewrap: under another screen the first one is wrapped, and its cursor comes back" {
    var t = try testTerminal(3, 8, 20);
    defer t.deinit();
    say(&t, "abcdefgh12|$ vi");
    t.saveCursor();
    try t.enterAltScreen(.clear);
    t.cursor.row = 0;
    t.cursor.col = 0;
    say(&t, "PAGEPAGE|x");
    try t.resize(3, 4);
    try std.testing.expectEqual(@as(u21, 'E'), t.grid.getCell(0, 3).char);
    try std.testing.expect(!t.grid.isRowWrapped(0));
    try t.resize(3, 6);
    t.exitAltScreen(.clear);
    t.restoreCursor();
    try expectAll(&t, "/abcdef>|gh12|$ vi#");
}

test "rewrap: marks and pictures stay with their lines, and what falls out of history is dropped" {
    var t = try testTerminal(3, 8, 4);
    defer t.deinit();
    t.recordMark(.prompt, null);
    say(&t, "abcdefgh1234|");
    t.recordMark(.output, null);
    say(&t, "zz|");
    t.recordMark(.prompt, null);
    say(&t, "$ ");
    const at = struct {
        fn f(x: *Terminal, line: i64) u21 {
            const i = line - x.graphics.epoch;
            return if (i < 0) x.scrollback.line(@intCast(@as(i64, @intCast(x.scrollback.len)) + i))[0].char else x.grid.getCell(@intCast(i), 0).char;
        }
    }.f;
    const want = [_]u21{ 'a', 'z', '$' };
    try t.graphics.placements.append(std.testing.allocator, .{ .image_id = 1, .anchor_line = t.marks.items[1].line, .col = 0, .cell_w = 1, .cell_h = 1 });
    for ([_]u16{ 8, 4, 5, 20, 3 }) |cols| {
        try t.resize(3, cols);
        try std.testing.expectEqual(@as(u21, 'z'), at(&t, t.graphics.placements.items[0].anchor_line));
        for (t.marks.items, want[want.len - t.marks.items.len ..]) |m, c| try std.testing.expectEqual(c, at(&t, m.line));
    }
    try std.testing.expectEqual(@as(usize, 3), t.marks.items.len);
    try t.resize(3, 2);
    // Eight rows and four in history: the first line has lost its beginning.
    try std.testing.expectEqual(@as(usize, 4), t.scrollback.len);
    try std.testing.expectEqual(@as(usize, 2), t.marks.items.len);
    for (t.marks.items, want[1..]) |m, c| try std.testing.expectEqual(c, at(&t, m.line));
}

test "rewrap: the line that was the first on the screen keeps its number" {
    for ([_]u16{ 4, 3, 8, 30 }) |cols| {
        var t = try testTerminal(3, 8, 40);
        defer t.deinit();
        say(&t, "aaaaaaaa|bbbbbbbb|cc|dd");
        try expectAll(&t, "aaaaaaaa|/bbbbbbbb|cc|dd#");
        const first = t.graphics.epoch;
        try t.resize(3, cols);
        const row = first - t.graphics.epoch;
        const h = &t.scrollback;
        const cells = if (row < 0) h.line(@intCast(@as(i64, @intCast(h.len)) + row)) else t.grid.rowSlice(@intCast(row));
        try std.testing.expectEqual(@as(u21, 'b'), cells[0].char);
    }
}

test "rewrap: a view into history keeps the line at its top" {
    var t = try testTerminal(2, 6, 50);
    defer t.deinit();
    say(&t, "one|twotwotwo|three|four|five");
    t.scrollback_offset = 2;
    const top = t.scrollback.line(t.scrollback.len - 2)[0].char;
    for ([_]u16{ 3, 9, 2, 6 }) |cols| {
        try t.resize(2, cols);
        try std.testing.expectEqual(top, t.scrollback.line(t.scrollback.len - t.scrollback_offset)[0].char);
    }
}

test "rewrap: without memory everything is as it was" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var t = try Terminal.init(failing.allocator(), 3, 8, 20);
    t.rewrap = true;
    defer t.deinit();
    say(&t, "abcdefgh12|more|$ x");
    try t.enterAltScreen(.keep);
    t.exitAltScreen(.keep);
    var b: [8192]u8 = undefined;
    var c: [8192]u8 = undefined;
    const before = showAll(&t, &b);
    var n: usize = 0;
    while (true) : (n += 1) {
        failing.fail_index = failing.alloc_index + n;
        const r = t.resize(5, 4);
        failing.fail_index = std.math.maxInt(usize);
        if (r) |_| break else |_| {}
        try std.testing.expectEqualStrings(before, showAll(&t, &c));
        try std.testing.expectEqual(@as(u16, 8), t.grid.cols);
        try std.testing.expectEqual(@as(u16, 8), t.kept_alt.?.cols);
    }
    try std.testing.expectEqual(@as(usize, 10), n);
}

test "rewrap: whatever is printed, no size loses or adds a character" {
    var rng = std.Random.DefaultPrng.init(0x7a77);
    const r = rng.random();
    for (0..300) |_| {
        var t = try testTerminal(r.intRangeAtMost(u16, 1, 9), r.intRangeAtMost(u16, 2, 14), 400);
        defer t.deinit();
        // The lines by themselves, without blanks at an end.
        var want: std.ArrayList(u21) = .empty;
        defer want.deinit(std.testing.allocator);
        for (0..r.uintLessThan(usize, 30)) |_| {
            for (0..r.uintLessThan(usize, 30)) |_| {
                const c: u21 = if (r.uintLessThan(u8, 5) == 0) 0x6f22 else 'a' + @as(u21, r.uintLessThan(u8, 26));
                t.putChar(c);
                try want.append(std.testing.allocator, c);
            }
            try want.append(std.testing.allocator, '\n');
            t.newline();
            t.carriageReturn();
        }
        for (0..8) |_| {
            if (r.uintLessThan(u8, 5) == 0) {
                if (t.modes.alt_screen) {
                    t.exitAltScreen(.keep);
                    t.restoreCursor();
                } else {
                    t.saveCursor();
                    try t.enterAltScreen(.keep);
                }
            }
            try t.resize(r.intRangeAtMost(u16, 1, 12), r.intRangeAtMost(u16, 2, 40));
            try std.testing.expect(t.cursor.row < t.grid.rows and t.cursor.col < t.grid.cols);
        }
        if (t.modes.alt_screen) {
            t.exitAltScreen(.clear);
            t.restoreCursor();
        }
        var got: std.ArrayList(u21) = .empty;
        defer got.deinit(std.testing.allocator);
        const total = t.scrollback.len + t.cursor.row;
        for (0..total) |i| {
            const h = t.scrollback.len;
            const cells = if (i < h) t.scrollback.line(i) else t.grid.rowSlice(@intCast(i - h));
            const on = if (i < h) t.scrollback.isWrapped(i) else t.grid.isRowWrapped(@intCast(i - h));
            for (cells, 0..) |c, x| {
                if (c.width == 2) try std.testing.expect(x + 1 < cells.len and cells[x + 1].width == 0);
                if (c.width != 0 and c.char != ' ') try got.append(std.testing.allocator, c.char);
            }
            if (!on) try got.append(std.testing.allocator, '\n');
        }
        try std.testing.expectEqualSlices(u21, want.items, got.items);
        try std.testing.expectEqual(@as(u16, 0), t.cursor.col);
    }
}
