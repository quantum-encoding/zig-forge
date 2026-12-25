//! How a line looks: which characters it shows, with which marks, and where it is broken
//! into rows. Nothing that could steer the terminal passes; colours do, if asked for.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Columns of a character; -1 for one that cannot be shown.
pub const Width = *const fn (u21) i8;

pub const Options = struct {
    /// Columns for the text.
    width: usize,
    utf8: bool = true,
    columns: Width,
    /// Let sequences that only set colours and the like through.
    colour: bool = false,
    chop: bool = false,
    /// First column shown of a chopped line.
    shift: usize = 0,
    tab: usize = 8,
};

pub const Mark = packed struct(u8) {
    bold: bool = false,
    under: bool = false,
    /// In place of a character that cannot be shown.
    odd: bool = false,
    _: u5 = 0,
};

/// Colours and the like as the text last set them, made of numbers only.
pub const Style = struct {
    text: [48]u8 = undefined,
    len: u8 = 0,

    pub fn slice(s: *const Style) []const u8 {
        return s.text[0..s.len];
    }

    /// Take in the numbers of ESC [ ... m.
    fn add(s: *Style, numbers: []const u8) void {
        // A reset clears what came before it.
        var from: usize = 0;
        var i: usize = 0;
        while (i <= numbers.len) {
            const end = std.mem.indexOfScalarPos(u8, numbers, i, ';') orelse numbers.len;
            if (std.mem.trim(u8, numbers[i..end], "0").len == 0) {
                s.len = 0;
                from = end + 1;
            }
            // 38 and 48 take numbers of their own, among them zeros.
            const n = numbers[i..end];
            i = end + 1;
            if (std.mem.eql(u8, n, "38") or std.mem.eql(u8, n, "48")) {
                const kind_end = std.mem.indexOfScalarPos(u8, numbers, @min(i, numbers.len), ';') orelse numbers.len;
                const kind = if (i <= numbers.len) numbers[i..kind_end] else "";
                var skip: usize = if (std.mem.eql(u8, kind, "2")) 4 else if (std.mem.eql(u8, kind, "5")) 2 else 0;
                while (skip > 0 and i <= numbers.len) : (skip -= 1) i = (std.mem.indexOfScalarPos(u8, numbers, i, ';') orelse numbers.len) + 1;
            }
        }
        if (from >= numbers.len) return;
        const more = numbers[from..];
        // Too much to keep is dropped as a whole: half a colour would be another one.
        if (s.len + 1 + more.len > s.text.len) {
            if (more.len > s.text.len) return;
            s.len = 0;
        }
        if (s.len > 0) {
            s.text[s.len] = ';';
            s.len += 1;
        }
        @memcpy(s.text[s.len..][0..more.len], more);
        s.len += @intCast(more.len);
    }
};

/// One character as shown.
pub const Cell = struct {
    /// The bytes to write.
    text: []const u8,
    width: usize,
    mark: Mark = .{},
    /// Bytes of the line it stands for.
    at: usize,
    next: usize,
    /// Where it is in the text that is searched.
    plain: usize,
    plain_len: usize,
};

pub const Cells = struct {
    line: []const u8,
    o: Options,
    i: usize = 0,
    plain: usize = 0,
    column: usize = 0,
    style: Style = .{},
    room: [16]u8 = undefined,

    const Char = struct { c: u21, len: usize, bad: bool = false };

    fn char(s: *const Cells, i: usize) ?Char {
        if (i >= s.line.len) return null;
        const b = s.line[i];
        if (b < 0x80) return .{ .c = b, .len = 1 };
        const wrong: Char = .{ .c = b, .len = 1, .bad = true };
        if (!s.o.utf8) return wrong;
        const n = std.unicode.utf8ByteSequenceLength(b) catch return wrong;
        if (n > s.line.len - i) return wrong;
        const c = std.unicode.utf8Decode(s.line[i..][0..n]) catch return wrong;
        return .{ .c = c, .len = n };
    }

    fn shown(s: *const Cells, c: Char) bool {
        return !c.bad and s.o.columns(c.c) >= 0;
    }

    pub fn next(s: *Cells) ?Cell {
        while (true) {
            const at = s.i;
            const c = s.char(at) orelse return null;
            if (c.c == 0x1b and s.o.colour) if (colourLength(s.line[at..])) |n| {
                s.style.add(s.line[at + 2 .. at + n - 1]);
                s.i += n;
                continue;
            } else if (otherLength(s.line[at..]) orelse linkLength(s.line[at..])) |n| {
                // Not passed on, and not worth showing: moves of the cursor and the like,
                // and the addresses of links.
                s.i += n;
                continue;
            };
            // A carriage return at the end of the line belongs to the newline.
            if (c.c == '\r' and at + 1 == s.line.len) {
                s.i += 1;
                return null;
            }
            var mark: Mark = .{};
            var use = c;
            var use_at = at;
            var end = at + c.len;
            // Characters struck over each other: the same one twice is bold, one with a
            // line below it is underlined; else the last one counts.
            if (c.c != 8 and s.shown(c)) while (s.char(end)) |b| {
                if (b.c != 8) break;
                const over = s.char(end + 1) orelse break;
                if (!s.shown(over)) break;
                if (over.c == use.c) {
                    if (use.c == '_' and (mark.bold or mark.under)) {} else mark.bold = true;
                } else if (use.c == '_') {
                    mark.under = true;
                    use = over;
                    use_at = end + 1;
                } else if (over.c == '_') {
                    mark.under = true;
                } else {
                    mark = .{};
                    use = over;
                    use_at = end + 1;
                }
                end += 1 + over.len;
            };
            // Marks that combine belong to the character before them.
            var text = s.line[use_at..][0..use.len];
            if (end == at + c.len and s.shown(c)) {
                while (s.char(end)) |m| {
                    if (m.bad or m.c < 0x300 or s.o.columns(m.c) != 0) break;
                    if (end + m.len - at > 64) break;
                    end += m.len;
                }
                text = s.line[at..end];
            }
            var cell: Cell = .{ .text = text, .width = 0, .mark = mark, .at = at, .next = end, .plain = s.plain, .plain_len = if (end == at + c.len or mark == Mark{}) text.len else use.len };
            if (use.c == '\t') {
                cell.width = s.o.tab - s.column % s.o.tab;
                cell.text = "";
            } else if (use.bad) {
                cell.text = std.fmt.bufPrint(&s.room, "<{X:0>2}>", .{s.line[use_at]}) catch "?";
                cell.mark.odd = true;
            } else if (use.c == 0x1b) {
                cell.text = "ESC";
                cell.mark.odd = true;
            } else if (use.c < 0x20 or use.c == 0x7f) {
                cell.text = std.fmt.bufPrint(&s.room, "^{c}", .{@as(u8, @intCast(use.c)) ^ 0x40}) catch "?";
                cell.mark.odd = true;
            } else if (!s.shown(use) or steers(use.c)) {
                cell.text = std.fmt.bufPrint(&s.room, "<U+{X:0>4}>", .{use.c}) catch "?";
                cell.mark.odd = true;
            } else cell.width = @intCast(s.o.columns(use.c));
            if (cell.mark.odd) cell.width = cell.text.len;
            s.i = end;
            s.plain += cell.plain_len;
            s.column += cell.width;
            return cell;
        }
    }
};

/// Characters that change the order in which others are shown, which can make text look
/// like what it is not.
fn steers(c: u21) bool {
    return switch (c) {
        0x200e, 0x200f, 0x061c, 0x202a...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

/// Length of ESC [ numbers m, if `s` begins with one.
fn colourLength(s: []const u8) ?usize {
    if (s.len < 3 or s[1] != '[') return null;
    var i: usize = 2;
    while (i < s.len and i < 256) : (i += 1) switch (s[i]) {
        '0'...'9', ';' => {},
        // Kinds of underline and the like are written "4:3".
        ':' => {},
        'm' => return i + 1,
        else => return null,
    };
    return null;
}

/// Length of any other sequence with ESC [, if it is a whole one.
fn otherLength(s: []const u8) ?usize {
    if (s.len < 3 or s[1] != '[') return null;
    for (s[2..@min(s.len, 256)], 2..) |c, i| switch (c) {
        0x20...0x3f => {},
        0x40...0x7e => return i + 1,
        else => return null,
    };
    return null;
}

/// Length of ESC ] 8 ; ... with its end, if `s` begins with one.
fn linkLength(s: []const u8) ?usize {
    if (!std.mem.startsWith(u8, s, "\x1b]8;")) return null;
    var i: usize = 4;
    while (i < s.len and i < 8192) : (i += 1) {
        if (s[i] == 7) return i + 1;
        if (s[i] == 0x1b) return if (i + 1 < s.len and s[i + 1] == '\\') i + 2 else null;
        if (s[i] < 0x20) return null;
    }
    return null;
}

pub const Row = struct {
    /// Where it begins in the line and in the searched text.
    at: u32,
    plain: u32,
    style: Style,
};

/// The rows of a line. Always at least one.
pub fn rows(a: Allocator, line: []const u8, o: Options) Allocator.Error![]Row {
    var out: std.ArrayListUnmanaged(Row) = .empty;
    try out.append(a, .{ .at = 0, .plain = 0, .style = .{} });
    if (o.chop) return out.items;
    var cells: Cells = .{ .line = line, .o = o };
    var used: usize = 0;
    while (true) {
        const style = cells.style;
        const c = cells.next() orelse break;
        var width = c.width;
        if (used + width > o.width and used > 0) {
            // Tab stops are counted from the beginning of the row.
            try out.append(a, .{ .at = @intCast(c.at), .plain = @intCast(c.plain), .style = style });
            used = 0;
            if (c.text.len == 0) width = o.tab;
            cells.column = width;
        }
        used += @min(width, o.width);
    }
    return out.items;
}

/// The text that is searched: without colours and overstriking.
pub fn plain(a: Allocator, line: []const u8, o: Options) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, line, "\x1b\x08\r") == null) return line;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var cells: Cells = .{ .line = line, .o = o };
    while (cells.next()) |c| {
        if (c.mark.odd or c.text.len == 0) {
            try out.appendSlice(a, line[c.next - c.plain_len .. c.next]);
        } else try out.appendSlice(a, c.text[0..@min(c.text.len, c.plain_len)]);
    }
    return out.items;
}
