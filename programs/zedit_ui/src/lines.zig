//! Where the characters of a text stand: its lines cut into rows, and each character's cells in
//! its row. Nothing is kept: a row is worked out from the text whenever it is needed, and no row
//! costs more than `segment` bytes to find, however long the line is that it is of.

const std = @import("std");
const core = @import("zedit").core;
const names = @import("zfiles_ui").names;
const cellWidth = @import("zfont").text.cellWidth;

const Text = core.Text;
const Unit = core.utf8.Unit;

/// A new row begins at every so many bytes of a line, also where lines are not wrapped.
pub const segment = 8 << 10;
pub const tab = 8;

pub const Row = struct {
    /// Of its line: the number from 0, where it begins, where its text ends and the next one begins.
    line: u64,
    line_start: u64,
    line_end: u64,
    next_line: ?u64,
    start: u64,
    end: u64,

    pub fn first(r: Row) bool {
        return r.start == r.line_start;
    }
    /// Whether the line ends here, and not only the room for it.
    pub fn last(r: Row) bool {
        return r.end == r.line_end;
    }
};

pub const Char = struct {
    off: u64,
    unit: Unit,
    col: u32,
    /// Cells it takes: none for a mark that goes on the character before it.
    cols: u32,

    /// It is shown spelled out.
    pub fn spelled(c: Char) bool {
        return !c.unit.valid or (c.unit.cp != '\t' and names.hidden(c.unit.cp));
    }
    pub fn spell(c: Char, buf: *[names.max_spelled]u8) []const u8 {
        return if (c.unit.valid) names.spell(buf, c.unit.cp) else std.fmt.bufPrint(buf, "\\x{X:0>2}", .{c.unit.cp}) catch "?";
    }
};

pub const Chars = struct {
    r: core.text.Reader,
    end: u64,
    col: u32 = 0,

    pub fn next(c: *Chars) ?Char {
        if (c.r.off >= c.end) return null;
        const off = c.r.off;
        const u = c.r.next() orelse return null;
        var x: Char = .{ .off = off, .unit = u, .col = c.col, .cols = 1 };
        if (!u.valid or u.cp < 0x20 or u.cp >= 0x7f) {
            var b: [names.max_spelled]u8 = undefined;
            x.cols = if (u.is('\t')) tab - c.col % tab else if (x.spelled()) @intCast(x.spell(&b).len) else cellWidth(u.cp);
        }
        c.col += x.cols;
        return x;
    }
};

pub const Lines = struct {
    text: *const Text,
    /// Cells in a row; 0: lines are not wrapped.
    cols: u32 = 0,
    /// Where the text begins: behind a byte order mark, which is neither shown nor edited.
    origin: u64 = 0,

    pub fn chars(l: Lines, row: Row) Chars {
        return .{ .r = l.text.reader(row.start), .end = row.end };
    }

    /// The row that `off` is in. What is between two rows of a line is in the later one.
    pub fn rowOf(l: Lines, off: u64) Row {
        const at = std.math.clamp(off, l.origin, l.text.len());
        var row = l.lineRow(l.text.lineOf(at), null);
        var k = (at - row.line_start) / segment;
        row.start = l.cut(row, k);
        // No row begins at the end of a line that has something in it.
        while (k > 0 and (row.start > at or row.start == row.line_end)) {
            k -= 1;
            row.start = l.cut(row, k);
        }
        row.end = l.endOf(row);
        while (row.end <= at and !row.last()) {
            row.start = row.end;
            row.end = l.endOf(row);
        }
        return row;
    }

    /// The first row of a line; `start`: where that begins, if it is known.
    fn lineRow(l: Lines, line: u64, start: ?u64) Row {
        const from = if (line == 0) l.origin else start orelse l.text.lineStart(line).?;
        const next_line = l.lineAfter(line, from);
        var end = if (next_line) |n| n - 1 else l.text.len();
        if (next_line != null and end > from and l.text.byteAt(end - 1) == '\r') end -= 1;
        return .{ .line = line, .line_start = from, .line_end = end, .next_line = next_line, .start = from, .end = end };
    }

    /// Most lines are short, and looked through faster than they are looked up.
    fn lineAfter(l: Lines, line: u64, start: u64) ?u64 {
        var r = l.text.reader(start);
        while (r.off - start < 512) {
            const s = r.slice();
            if (s.len == 0) return null;
            const part = s[0..@min(s.len, 512)];
            if (std.mem.indexOfScalar(u8, part, '\n')) |i| return r.off + i + 1;
            r.off += part.len;
        }
        return l.text.lineStart(line + 1);
    }

    pub fn after(l: Lines, row: Row) ?Row {
        var r = row;
        if (row.last()) r = l.lineRow(row.line + 1, row.next_line orelse return null) else r.start = row.end;
        r.end = l.endOf(r);
        return r;
    }

    pub fn before(l: Lines, row: Row) ?Row {
        if (!row.first()) return l.rowOf(row.start - 1);
        if (row.line == 0) return null;
        return l.rowOf(l.lineRow(row.line - 1, null).line_end);
    }

    /// Where the `k`th segment of the row's line begins: never inside a character.
    fn cut(l: Lines, row: Row, k: u64) u64 {
        if (k == 0) return row.line_start;
        var at = row.line_start +| k *| segment;
        if (at >= row.line_end) return row.line_end;
        for (0..3) |_| if (l.text.byteAt(at)) |b| {
            if (b & 0xc0 != 0x80) break;
            at += 1;
        };
        return @min(at, row.line_end);
    }

    fn endOf(l: Lines, row: Row) u64 {
        const end = l.cut(row, (row.start - row.line_start) / segment + 1);
        if (l.cols == 0) return end;
        var it: Chars = .{ .r = l.text.reader(row.start), .end = end };
        var fits: ?u64 = null;
        while (it.next()) |c| {
            const blank = c.unit.is(' ') or c.unit.is('\t');
            // Blanks stay with the word before them, past the edge if need be.
            if (!blank and c.cols > 0 and c.col + c.cols > l.cols and c.off > row.start) return fits orelse c.off;
            // Scripts of wide characters have no blanks between words.
            if (blank or c.cols == 2) fits = it.r.off;
        }
        return end;
    }

    /// The cell that `off` begins at, in its row.
    pub fn colOf(l: Lines, row: Row, off: u64) u32 {
        var it = l.chars(row);
        while (it.next()) |c| if (c.off >= off) return c.col;
        return it.col;
    }

    /// Cells of the whole row.
    pub fn width(l: Lines, row: Row) u32 {
        return l.colOf(row, row.end);
    }

    /// The place between characters that is nearest to `x`, in cells from the row's beginning.
    pub fn offAt(l: Lines, row: Row, x: f32) u64 {
        var it = l.chars(row);
        const off = while (it.next()) |c| {
            if (c.cols > 0 and x < @as(f32, @floatFromInt(c.col)) + @as(f32, @floatFromInt(c.cols)) / 2) break c.off;
        } else row.end;
        return l.inRow(row, l.whole(off, row));
    }

    /// The end of a row that its line goes on after is where the next row begins: for the cursor to
    /// be in this one, it goes before the last character.
    pub fn inRow(l: Lines, row: Row, off: u64) u64 {
        if (off < row.end or row.last()) return off;
        return @max(row.start, l.text.prevBoundary(row.end));
    }

    /// `off`, or the beginning of the characters that belong together around it.
    fn whole(l: Lines, off: u64, row: Row) u64 {
        if (off <= row.start or off >= row.line_end) return off;
        const from = l.text.prevBoundary(off);
        return if (l.text.nextBoundary(from) <= off) off else @max(from, row.start);
    }
};
