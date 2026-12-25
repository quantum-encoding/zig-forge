//! How text looks on the screen: which cells a grapheme cluster takes and what they show.
//!
//! Nothing from a file reaches the terminal as anything but a printable character. Controls
//! show as `^X`, C1 controls and invisible or direction-changing characters as `<202E>`, a byte
//! that is not UTF-8 as one marked U+FFFD. Joiners and variation selectors inside a cluster
//! are the only characters not shown; the status line has them.
//!
//! Terminals disagree on the width of flags and of emoji with a skin tone, which would shift
//! the rest of the line. So flags show as their two letters and a skin tone as a marked `+`.

const std = @import("std");
const tui = @import("zig_tui");
const core = @import("core.zig");

const Text = core.Text;
const Reader = core.text.Reader;
const width = tui.core.width;

/// Bytes of one line looked at to find a column. Past this, a line scrolls by bytes.
pub const max_scan = 1 << 16;

pub const Cell = struct {
    cp: u21,
    wide: bool = false,
    marks: [2]u21 = .{ 0, 0 },
    /// Stands for something that is not itself printable.
    special: bool = false,
};

pub const Cluster = struct {
    start: u64,
    end: u64,
    /// Columns taken.
    cols: u16 = 0,
    n: u8 = 0,
    cells: [16]Cell = undefined,

    fn add(c: *Cluster, cell: Cell) void {
        if (c.n == c.cells.len) return;
        c.cells[c.n] = cell;
        c.n += 1;
        c.cols += if (cell.wide) 2 else 1;
    }

    fn addText(c: *Cluster, s: []const u8) void {
        for (s) |b| c.add(.{ .cp = b, .special = true });
    }

    fn addUnit(c: *Cluster, u: core.utf8.Unit) void {
        const first = c.n == 0;
        if (!u.valid) return c.add(.{ .cp = 0xFFFD, .special = true });
        const cp = u.cp;
        var buf: [12]u8 = undefined;
        if (cp < 0x20 or cp == 0x7F) {
            return c.addText(&.{ '^', @as(u8, @intCast(cp)) ^ 0x40 });
        }
        if (cp == 0xAD) return c.add(.{ .cp = '-', .special = true });
        if (width.isFormat(cp)) {
            const joins = cp == 0x200C or cp == 0x200D or (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0x180B and cp <= 0x180F) or cp >= 0xE0100;
            if (joins and !first) return;
            return c.addText(std.fmt.bufPrint(&buf, "<{X:0>4}>", .{cp}) catch "<?>");
        }
        if ((cp >= 0x80 and cp < 0xA0) or cp == 0x2028 or cp == 0x2029) {
            return c.addText(std.fmt.bufPrint(&buf, "<{X:0>2}>", .{cp}) catch "<?>");
        }
        if (cp >= 0x1F1E6 and cp <= 0x1F1FF) return c.add(.{ .cp = 'A' + (cp - 0x1F1E6), .special = true });
        if (cp >= 0x1F3FB and cp <= 0x1F3FF and !first) return c.add(.{ .cp = '+', .special = true });
        switch (width.charWidth(cp)) {
            0 => {
                if (first) c.add(.{ .cp = 0x25CC, .special = true });
                const last = &c.cells[c.n - 1];
                if (last.marks[0] == 0) last.marks[0] = cp else if (last.marks[1] == 0) last.marks[1] = cp;
            },
            2 => c.add(.{ .cp = cp, .wide = true }),
            else => c.add(.{ .cp = cp }),
        }
    }
};

/// The cluster at `r`, which moves past it, shown at column `col` of its line.
pub fn next(r: *Reader, col: u64, tab: u8) ?Cluster {
    var c: Cluster = .{ .start = r.off, .end = r.off };
    const first = r.peek() orelse return null;
    if (first.is('\t')) {
        r.off += 1;
        c.end = r.off;
        const n = tab - @as(u8, @intCast(col % tab));
        // Room for the widest tab.
        for (0..n) |_| c.add(.{ .cp = ' ' });
        return c;
    }
    var b: core.unicode.Breaker = .{};
    _ = b.step(core.text.props(first));
    r.off += first.len;
    c.addUnit(first);
    for (1..core.text.max_cluster) |_| {
        const u = r.peek() orelse break;
        if (b.step(core.text.props(u))) break;
        r.off += u.len;
        c.addUnit(u);
    }
    c.end = r.off;
    return c;
}

/// Runs of plain ASCII are a column a byte; skip up to `cols` of them, and stay before `end`.
fn skipPlain(r: *Reader, cols: u64, end: u64) u64 {
    const s = r.slice();
    const most: usize = @intCast(@min(s.len, cols, end - r.off));
    var n: usize = 0;
    while (n < most and s[n] >= 0x20 and s[n] < 0x7F) n += 1;
    // The last one may carry marks that follow it.
    if (n > 0) n -= 1;
    r.off += n;
    return n;
}

pub const Place = struct { off: u64, col: u64 };

/// The column of `off` on the line that starts at `start`; null when too far along to count.
pub fn columnOf(t: *const Text, start: u64, off: u64, tab: u8) ?u64 {
    if (off - start > max_scan) return null;
    var r = t.reader(start);
    var col: u64 = 0;
    while (r.off < off) {
        col += skipPlain(&r, std.math.maxInt(u64), off);
        if (r.off >= off) break;
        const c = next(&r, col, tab) orelse break;
        if (c.end > off) break;
        col += c.cols;
    }
    return col;
}

/// The last cluster boundary at or before column `want`, on a line from `from` (which is at
/// column `from_col`) to `end`.
pub fn seek(t: *const Text, from: u64, from_col: u64, end: u64, want: u64, tab: u8) Place {
    var r = t.reader(from);
    var col = from_col;
    const stop = @min(end, from +| max_scan);
    while (r.off < stop and col < want) {
        col += skipPlain(&r, want - col, stop);
        const at = r.off;
        const c = next(&r, col, tab) orelse break;
        if (col + c.cols > want) return .{ .off = at, .col = col };
        col += c.cols;
    }
    return .{ .off = @min(r.off, end), .col = col };
}

/// Whether `off` shows on a row of `cols` columns that begins at `from`.
pub fn within(t: *const Text, from: u64, off: u64, cols: u64, tab: u8) bool {
    if (off < from) return false;
    var r = t.reader(from);
    var col: u64 = 0;
    while (r.off < off) {
        const c = next(&r, col, tab) orelse return false;
        col += c.cols;
        if (col > cols) return false;
    }
    return true;
}

/// Where a row has to begin so that `off` shows with `room` columns before it.
pub fn backFrom(t: *const Text, start: u64, off: u64, room: u64, tab: u8) u64 {
    var at = off;
    var used: u64 = 0;
    while (at > start) {
        const p = t.prevBoundary(at);
        var r = t.reader(p);
        const c = next(&r, 0, tab) orelse break;
        used += c.cols;
        if (used > room) break;
        at = p;
    }
    return at;
}

/// `s` with everything a terminal could act on, or that would not be seen, spelled out. For
/// file names and messages.
pub fn printable(a: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const u = core.utf8.decode(s[i..]);
        if (!u.valid or width.isControl(u.cp)) {
            for (s[i..][0..u.len]) |b| try out.print(a, "\\x{X:0>2}", .{b});
        } else if (width.isFormat(u.cp) or u.cp == 0xAD or u.cp == 0x2028 or u.cp == 0x2029) {
            try out.print(a, "<{X:0>4}>", .{u.cp});
        } else try out.appendSlice(a, s[i..][0..u.len]);
        i += u.len;
    }
    return out.toOwnedSlice(a);
}
