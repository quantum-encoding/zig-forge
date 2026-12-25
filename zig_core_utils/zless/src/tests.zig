//! Recorded screens of less, answers from Unicode and the manual of less, and what must
//! hold for any text and any keys.

const std = @import("std");
const pager = @import("pager.zig");
const layout = pager.layout;
const testing = std.testing;

// ── A terminal, as far as the pager uses one ────────────────────────────────

const Screen = struct {
    a: std.mem.Allocator,
    rows: usize,
    cols: usize = 80,
    cells: []Cell,
    x: usize = 0,
    y: usize = 0,
    now: Attributes = .{},

    const Attributes = struct {
        bold: bool = false,
        under: bool = false,
        standout: bool = false,
        colours: [4]u8 = @splat(0),
        count: u8 = 0,

        fn eql(p: Attributes, q: Attributes) bool {
            return std.meta.eql(p, q);
        }
    };
    const Cell = struct { text: [8]u8 = @splat(0), len: u8 = 1, how: Attributes = .{} };
    const blank: Cell = .{ .text = .{ ' ', 0, 0, 0, 0, 0, 0, 0 } };

    fn init(a: std.mem.Allocator, rows: usize) !Screen {
        const cells = try a.alloc(Cell, rows * 80);
        @memset(cells, blank);
        return .{ .a = a, .rows = rows, .cells = cells };
    }

    /// Fails on any byte that a pager has no business to send.
    fn feed(s: *Screen, bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const c = bytes[i];
            if (c == 0x1b) {
                if (i + 1 >= bytes.len or bytes[i + 1] != '[') return error.StrangeSequence;
                const from = i + 2;
                i = from;
                while (i < bytes.len and (std.ascii.isDigit(bytes[i]) or bytes[i] == ';' or bytes[i] == ':')) i += 1;
                if (i == bytes.len) return error.StrangeSequence;
                const numbers = bytes[from..i];
                switch (bytes[i]) {
                    'H' => {
                        const k = std.mem.indexOfScalar(u8, numbers, ';') orelse return error.StrangeSequence;
                        s.y = try std.fmt.parseInt(usize, numbers[0..k], 10) - 1;
                        s.x = try std.fmt.parseInt(usize, numbers[k + 1 ..], 10) - 1;
                        if (s.y >= s.rows or s.x >= s.cols) return error.OffScreen;
                    },
                    'K' => @memset(s.cells[s.y * s.cols + s.x ..][0 .. s.cols - s.x], blank),
                    'm' => {
                        var it = std.mem.splitScalar(u8, numbers, ';');
                        while (it.next()) |n| {
                            const v = std.fmt.parseInt(u8, if (n.len == 0) "0" else n, 10) catch 255;
                            switch (v) {
                                0 => s.now = .{},
                                1 => s.now.bold = true,
                                4 => s.now.under = true,
                                7 => s.now.standout = true,
                                // As in test/screen.py, one colour takes the place of another.
                                30...49 => {
                                    s.now.colours = .{ v, 0, 0, 0 };
                                    s.now.count = 1;
                                },
                                else => {},
                            }
                        }
                    },
                    else => return error.StrangeSequence,
                }
                i += 1;
                continue;
            }
            if (c < 0x20 or c == 0x7f) return error.StrangeByte;
            const n = std.unicode.utf8ByteSequenceLength(c) catch return error.StrangeByte;
            const cp = std.unicode.utf8Decode(bytes[i..][0..n]) catch return error.StrangeByte;
            const w = columns(cp);
            if (w < 0) return error.StrangeByte;
            if (w == 0) {
                if (s.x == 0) {
                    i += n;
                    continue;
                }
                const cell = &s.cells[s.y * s.cols + s.x - 1];
                if (cell.len + n <= 8) {
                    @memcpy(cell.text[cell.len..][0..n], bytes[i..][0..n]);
                    cell.len += @intCast(n);
                }
            } else {
                if (s.x + @as(usize, @intCast(w)) > s.cols) return error.OffScreen;
                var cell: Cell = .{ .len = @intCast(n), .how = s.now };
                @memcpy(cell.text[0..n], bytes[i..][0..n]);
                s.cells[s.y * s.cols + s.x] = cell;
                if (w == 2) s.cells[s.y * s.cols + s.x + 1] = .{ .len = 0, .how = s.now };
                s.x += @intCast(w);
            }
            i += n;
        }
    }

    /// The rows as test/screen.py writes them, without those that say nothing.
    fn text(s: *Screen) ![][]const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        for (0..s.rows) |y| {
            var b: std.ArrayListUnmanaged(u8) = .empty;
            var now: Attributes = .{};
            for (s.cells[y * s.cols ..][0..s.cols]) |c| {
                if (!c.how.eql(now)) {
                    if (!now.eql(.{})) try b.appendSlice(s.a, "|}");
                    if (!c.how.eql(.{})) {
                        try b.append(s.a, '{');
                        if (c.how.bold) try b.append(s.a, 'b');
                        for (c.how.colours[0..c.how.count]) |v| try b.print(s.a, "c{d}", .{v});
                        if (c.how.standout) try b.append(s.a, 's');
                        if (c.how.under) try b.append(s.a, 'u');
                        try b.append(s.a, '|');
                    }
                    now = c.how;
                }
                try b.appendSlice(s.a, c.text[0..c.len]);
            }
            if (!now.eql(.{})) try b.appendSlice(s.a, "|}");
            try out.append(s.a, std.mem.trimEnd(u8, b.items, " "));
        }
        return level(s.a, out.items);
    }

    fn level(a: std.mem.Allocator, rows: []const []const u8) ![][]const u8 {
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        for (rows[0 .. rows.len - 1]) |r| {
            if (std.mem.eql(u8, r, "{b|~|}") or (r.len == 0 and out.items.len == 0)) continue;
            try out.append(a, r);
        }
        while (out.items.len > 0 and out.getLast().len == 0) _ = out.pop();
        try out.append(a, rows[rows.len - 1]);
        return out.items;
    }
};

/// Widths of the characters the tests use, from Unicode's EastAsianWidth.txt and
/// UnicodeData.txt.
fn columns(c: u21) i8 {
    return switch (c) {
        0...0x1f, 0x7f...0x9f => -1,
        0x300...0x36f, 0x200b => 0,
        0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xff00...0xff60 => 2,
        else => 1,
    };
}

// ── A text in memory ────────────────────────────────────────────────────────

const Memory = struct {
    bytes: []const u8,
    /// How much of it has come through the pipe; all, if it is a file.
    known: bool = true,
    reads: usize = 0,

    fn source(m: *Memory) pager.Source {
        return .{ .ctx = m, .read = read, .size = size };
    }
    fn size(ctx: *anyopaque) ?u64 {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        return if (m.known) m.bytes.len else null;
    }
    fn read(ctx: *anyopaque, offset: u64, buf: []u8, need: usize) pager.Error!usize {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.reads += 1;
        if (offset + need > m.bytes.len) m.known = true;
        const from: usize = @intCast(@min(offset, m.bytes.len));
        // A pipe gives little at a time.
        const n = @min(if (m.known) buf.len else @max(need, 7), m.bytes.len - from);
        @memcpy(buf[0..n], m.bytes[from..][0..n]);
        return n;
    }
};

/// Patterns of the tests: letters, "+" after one, and ".*" between two.
const Simple = struct {
    pattern: [16]u8 = undefined,
    len: usize = 0,
    fold: bool = false,

    fn compile(ctx: *anyopaque, pattern: []const u8, _: bool, fold: bool) @typeInfo(@typeInfo(@FieldType(pager.Host, "compile")).pointer.child).@"fn".return_type.? {
        const s: *Simple = @ptrCast(@alignCast(ctx));
        if (pattern.len > 16) return .{ .wrong = "too long" };
        @memcpy(s.pattern[0..pattern.len], pattern);
        s.len = pattern.len;
        s.fold = fold;
        return .{ .matcher = .{ .ctx = s, .find = find } };
    }

    fn find(ctx: *anyopaque, text: []const u8, from: usize) ?pager.Span {
        const s: *Simple = @ptrCast(@alignCast(ctx));
        const p = s.pattern[0..s.len];
        for (from..text.len + 1) |i| if (s.match(p, text, i)) |end| return .{ .start = i, .end = end };
        return null;
    }

    fn same(s: *const Simple, a: u8, b: u8) bool {
        return if (s.fold) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
    }

    fn match(s: *const Simple, p: []const u8, text: []const u8, i: usize) ?usize {
        if (p.len == 0) return i;
        if (std.mem.startsWith(u8, p, ".*")) {
            var k = text.len;
            while (k >= i) : (k -= 1) {
                if (s.match(p[2..], text, k)) |e| return e;
                if (k == 0) return null;
            }
            return null;
        }
        if (i >= text.len or !s.same(p[0], text[i])) return null;
        if (p.len > 1 and p[1] == '+') {
            var k = i + 1;
            while (k < text.len and s.same(p[0], text[k])) k += 1;
            while (k > i) : (k -= 1) if (s.match(p[2..], text, k)) |e| return e;
            return null;
        }
        return s.match(p[1..], text, i + 1);
    }

    fn never(_: *anyopaque) bool {
        return false;
    }

    fn host(s: *Simple) pager.Host {
        return .{ .ctx = s, .compile = compile, .stop = never };
    }
};

// ── Recorded sessions ───────────────────────────────────────────────────────

test "the screens of less 710 in 60 sessions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, @embedFile("testdata/less.txt"), '\n');
    _ = lines.next();
    var sessions: usize = 0;
    var line = lines.next().?;
    while (line.len > 0) : (sessions += 1) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        try testing.expectEqualStrings("SESSION", f.next().?);
        const rows = try std.fmt.parseInt(usize, f.next().?, 10);
        var set: pager.Settings = .{ .columns = columns };
        var it = std.mem.tokenizeAny(u8, f.next().?, ",-");
        while (it.next()) |o| switch (o[0]) {
            'N' => set.numbers = true,
            'S' => set.chop = true,
            'R' => set.colour = true,
            'i' => set.case = .smart,
            'I' => set.case = .ignore,
            'M' => set.prompt = .long,
            'x' => set.tab = 4,
            '~' => set.tildes = false,
            else => return error.UnknownOption,
        };
        const hex = lines.next().?;
        const bytes = try a.alloc(u8, hex.len / 2);
        _ = try std.fmt.hexToBytes(bytes, hex);

        var memory: Memory = .{ .bytes = bytes };
        var doc: pager.Doc = .init(testing.allocator, memory.source());
        defer doc.deinit();
        var simple: Simple = .{};
        var v: pager.View = .init(testing.allocator, &doc, simple.host(), set);
        defer v.deinit();
        v.height = rows - 1;
        v.name = "f0";
        try v.open();
        var screen: Screen = try .init(a, rows);
        var step: usize = 0;
        while (true) : (step += 1) {
            line = lines.next() orelse "";
            if (!std.mem.startsWith(u8, line, "KEY ")) break;
            f = std.mem.tokenizeScalar(u8, line[4..], ' ');
            const key = f.next().?;
            if (key[0] != '-') {
                var b: [64]u8 = undefined;
                for (try std.fmt.hexToBytes(&b, key)) |c| {
                    const did = try v.key(c);
                    // There is one file only.
                    if (did == .go_file and (did.go_file.by != .number or did.go_file.count != 1)) try v.say("{s}", .{switch (did.go_file.by) {
                        .next => "No next file",
                        .previous => "No previous file",
                        .number => "No such file",
                    }});
                }
            }
            var w: std.Io.Writer.Allocating = .init(a);
            try v.draw(&w.writer);
            try screen.feed(w.written());
            const got = try screen.text();
            const n = try std.fmt.parseInt(usize, f.next().?, 10);
            errdefer std.debug.print("session {d}, step {d}, key {s}\n", .{ sessions, step, key });
            for (0..n) |i| try testing.expectEqualStrings(lines.next().?, if (i < got.len) got[i] else "(no row)");
            try testing.expectEqual(n, got.len);
        }
    }
    try testing.expectEqual(60, sessions);
}

// ── Layout ──────────────────────────────────────────────────────────────────

/// What is shown of a line, with odd characters in brackets, "*" for bold, "_" for
/// underlined.
fn shown(a: std.mem.Allocator, line: []const u8, o: layout.Options) ![]const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    var cells: layout.Cells = .{ .line = line, .o = o };
    while (cells.next()) |c| {
        if (c.mark.bold) try b.append(a, '*');
        if (c.mark.under) try b.append(a, '_');
        if (c.mark.odd) try b.append(a, '[');
        if (c.text.len == 0) try b.appendNTimes(a, '.', c.width) else try b.appendSlice(a, c.text);
        if (c.mark.odd) try b.append(a, ']');
        try testing.expect(c.next > c.at);
    }
    return b.items;
}

// The forms are those the manual of less names under "-r" to "-U": ^X for control
// characters, ESC for escape; <U+XXXX> and <XX> are what less 710 shows.
test "characters that cannot be shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: layout.Options = .{ .width = 80, .columns = columns };
    const colour: layout.Options = .{ .width = 80, .columns = columns, .colour = true };
    const T = struct { []const u8, []const u8, layout.Options };
    for ([_]T{
        .{ "a\x00\x07\x1f\x7f", "a[^@][^G][^_][^?]", o },
        .{ "\x1b[31mred", "[ESC][31mred", o },
        .{ "\x1b[31mred\x1b[2J\x1b[m", "red", colour },
        .{ "\x1b]0;title\x07", "[ESC]]0;title[^G]", colour },
        .{ "\x1b]8;;http://x\x07link\x1b]8;;\x1b\\.", "link.", colour },
        .{ "\x1b[31", "[ESC][31", colour },
        .{ "\x1b[5nx\x1b[7Jy", "xy", colour },
        .{ "\xff\xc3(", "[<FF>][<C3>](", o },
        .{ "\xc2\x9b31m", "[<U+009B>]31m", o },
        .{ "\xe2\x80\xaeevil", "[<U+202E>]evil", o },
        .{ "a\tb", "a.......b", o },
        .{ "b\x08b_\x08xx\x08_x\x08y", "*b_x_xy", o },
        .{ "\x08a", "[^H]a", o },
        .{ "end\r", "end", o },
        .{ "a\rb", "a[^M]b", o },
        .{ "e\xcc\x81\xe6\xbc\xa2", "e\xcc\x81\xe6\xbc\xa2", o },
    }) |t| try testing.expectEqualStrings(t[1], try shown(a, t[0], t[2]));
}

test "colours are kept until they are reset, and carried to the next row" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: layout.Options = .{ .width = 4, .columns = columns, .colour = true };
    const r = try layout.rows(a, "\x1b[1;31mabcdef\x1b[0;38;5;0mghijk\x1b[0ml", o);
    try testing.expectEqual(3, r.len);
    try testing.expectEqualStrings("1;31", r[1].style.slice());
    try testing.expectEqualStrings("38;5;0", r[2].style.slice());
    // Only what ends in "m" is a colour.
    var cells: layout.Cells = .{ .line = "\x1b[5n\x1b[7Jx", .o = o };
    _ = cells.next();
    try testing.expectEqualStrings("", cells.style.slice());
}

// ── Searching ───────────────────────────────────────────────────────────────

const forty = blk: {
    var b: []const u8 = "";
    for (1..41) |i| b = b ++ std.fmt.comptimePrint("line {d}\n", .{i});
    break :blk b;
};

// Where less 710 goes with these keys in a file of forty lines, "line 1" to "line 40", on
// a screen of eight rows.
test "searches go where those of less go" {
    var memory: Memory = .{ .bytes = forty };
    var doc: pager.Doc = .init(testing.allocator, memory.source());
    defer doc.deinit();
    const T = struct { []const u8, u64 };
    for ([_][]const T{
        &.{ .{ "/line\r", 1 }, .{ "/\r", 2 }, .{ "/\r", 3 }, .{ "n", 4 }, .{ "/line\r", 4 } },
        &.{ .{ "/3\r", 3 }, .{ "/\r", 13 }, .{ "/\r", 23 }, .{ "/3\r", 23 }, .{ "?3\r", 23 }, .{ "?\r", 13 }, .{ "?3\r", 13 } },
        &.{ .{ "20g", 20 }, .{ "?line\r", 26 }, .{ "?\r", 25 }, .{ "n", 24 }, .{ "N", 25 } },
        &.{ .{ "20g", 20 }, .{ "/line\r", 20 }, .{ "n", 21 }, .{ "2n", 23 } },
        &.{ .{ "5g", 5 }, .{ "/!line 1\r", 5 }, .{ "9g", 9 }, .{ "/!line 1\r", 9 }, .{ "n", 20 } },
        &.{ .{ "20g", 20 }, .{ "G", 34 }, .{ "''", 20 }, .{ "50p", 21 }, .{ "d", 25 }, .{ "u", 21 } },
    }) |session| {
        var simple: Simple = .{};
        var v: pager.View = .init(testing.allocator, &doc, simple.host(), .{ .columns = columns });
        defer v.deinit();
        v.height = 7;
        try v.open();
        for (session) |t| {
            for (t[0]) |c| _ = try v.key(c);
            errdefer std.debug.print("after {s}\n", .{t[0]});
            try testing.expectEqual(t[1], try doc.linesBefore(v.top.line) + 1);
        }
    }
}

test "a resize keeps the text at the top" {
    var bytes: [1000]u8 = undefined;
    for (&bytes, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i / 50));
    var memory: Memory = .{ .bytes = &bytes };
    var doc: pager.Doc = .init(testing.allocator, memory.source());
    defer doc.deinit();
    var simple: Simple = .{};
    var v: pager.View = .init(testing.allocator, &doc, simple.host(), .{ .columns = columns });
    defer v.deinit();
    v.height = 3;
    v.width = 50;
    try v.open();
    // Byte 350 is at the top.
    for ("7j") |c| _ = try v.key(c);
    try v.resize(3, 100);
    try testing.expectEqual(3, v.top.row);
    try v.resize(3, 20);
    try testing.expectEqual(15, v.top.row);
}

test "after an interrupt the next key is taken for itself" {
    const Host = struct {
        fn always(_: *anyopaque) bool {
            return true;
        }
    };
    var bytes: [9000]u8 = undefined;
    for (&bytes, 0..) |*c, i| c.* = if (i % 2 == 1) '\n' else 'a';
    var memory: Memory = .{ .bytes = &bytes };
    var doc: pager.Doc = .init(testing.allocator, memory.source());
    defer doc.deinit();
    var simple: Simple = .{};
    var host = simple.host();
    host.stop = Host.always;
    var v: pager.View = .init(testing.allocator, &doc, host, .{ .columns = columns });
    defer v.deinit();
    v.height = 5;
    try v.open();
    for ("/b\r") |c| _ = try v.key(c);
    try testing.expectEqualStrings("Interrupted", v.message.items);
    for ("\r2000j") |c| _ = try v.key(c);
    try testing.expectEqualStrings("Interrupted", v.message.items);
    try testing.expect(!v.midway());
    for ("\rg") |c| _ = try v.key(c);
    try testing.expectEqual(0, v.top.line);
}

// ── Any text, any keys ──────────────────────────────────────────────────────

test "lines are the same from both sides, also where there is no newline for long" {
    const a = testing.allocator;
    const n = 3 * pager.doc.longest + 5000;
    const bytes = try a.alloc(u8, n);
    defer a.free(bytes);
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for ([_]usize{ 0, 1, 40, 3 }) |newlines| {
        @memset(bytes, 'x');
        for (0..newlines) |_| bytes[r.uintLessThan(usize, n)] = '\n';
        // Close to the edges as well.
        if (newlines == 3) for ([_]usize{ pager.doc.longest - 1, pager.doc.longest, 2 * pager.doc.longest + 1 }) |i| {
            bytes[i] = '\n';
        };
        var memory: Memory = .{ .bytes = bytes };
        var d: pager.Doc = .init(a, memory.source());
        defer d.deinit();
        var starts: std.ArrayListUnmanaged(u64) = .empty;
        defer starts.deinit(a);
        var at: ?u64 = 0;
        while (at) |x| : (at = try d.next(x)) {
            try starts.append(a, x);
            const end = try d.lineEnd(x);
            try testing.expect(end.next - x <= 2 * pager.doc.longest);
            try testing.expectEqual(x, try d.lineStart(x));
            try testing.expectEqual(x, try d.lineStart(end.next - 1));
            try testing.expectEqual(x, try d.lineStart(x + (end.next - 1 - x) / 2));
        }
        var i = starts.items.len;
        var back: ?u64 = try d.lastLine();
        while (back) |x| : (back = try d.previous(x)) {
            i -= 1;
            try testing.expectEqual(starts.items[i], x);
        }
        try testing.expectEqual(0, i);
        const m = std.mem.countScalar(u8, bytes[0 .. n / 2], '\n');
        try testing.expectEqual(m, try d.linesBefore(n / 2));
        if (try d.lineNumbered(m + 1)) |x| try testing.expectEqual(m, std.mem.countScalar(u8, bytes[0..@intCast(x)], '\n'));
        try testing.expectEqual(null, try d.lineNumbered(newlines + 9));
    }
}

test "any text and any keys draw within the screen, with harmless sequences only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    const pieces = [_][]const u8{
        "\n",           "\n\n",          "a",            "word ",    "\t",                                                 "\x1b[31m",    "\x1b[0m", "\x1b[38;2;0;0;0m", "\x1b[2J",   "\x1b",
        "\x08",         "x\x08x",        "\r\n",         "\r",       "\x00",                                               "\xff",        "\xc3",    "\xe6\xbc\xa2",     "e\xcc\x81", "\xcc\x81",
        "\x1b]0;t\x07", "\x1b]8;;u\x07", "\xe2\x80\xae", "\xc2\x9b", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "\x1b[1;4;7m",
    };
    const keys = " jkbdufyeGgn/?N\r\n\x1b[ABCDOHF():pnxqm'a-NSRisI%=123\x7f\x15\x17JKzwF!\x03\x0c";
    for (0..1500) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        for (0..r.uintLessThan(usize, 60)) |_| try bytes.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
        var memory: Memory = .{ .bytes = bytes.items, .known = r.boolean() };
        var doc: pager.Doc = .init(testing.allocator, memory.source());
        defer doc.deinit();
        doc.squeeze = r.boolean();
        var simple: Simple = .{};
        var v: pager.View = .init(testing.allocator, &doc, simple.host(), .{
            .columns = columns,
            .colour = r.boolean(),
            .chop = r.boolean(),
            .numbers = r.boolean(),
            .prompt = r.enumValue(@FieldType(pager.Settings, "prompt")),
        });
        defer v.deinit();
        var rows = r.intRangeAtMost(usize, 2, 9);
        v.height = rows - 1;
        v.width = r.intRangeAtMost(usize, 1, 30);
        v.name = "n\x1b[2J\x07";
        try v.open();
        for (0..25) |_| {
            if (r.uintLessThan(u8, 12) == 0) {
                rows = r.intRangeAtMost(usize, 2, 9);
                try v.resize(rows - 1, r.intRangeAtMost(usize, 1, 30));
            } else _ = try v.key(keys[r.uintLessThan(usize, keys.len)]);
            var w: std.Io.Writer.Allocating = .init(a);
            if (r.boolean()) v.redraw();
            try v.draw(&w.writer);
            var screen: Screen = try .init(a, rows);
            screen.cols = @max(v.width, 1);
            errdefer std.debug.print("round {d}: {d}x{d}, {x}\n", .{ round, rows, v.width, bytes.items });
            try screen.feed(w.written());
        }
    }
}

test "a pipe is read no further than the screen needs" {
    const text = "line\n";
    var bytes: [50000]u8 = undefined;
    for (&bytes, 0..) |*c, i| c.* = text[i % text.len];
    var memory: Memory = .{ .bytes = &bytes, .known = false };
    var doc: pager.Doc = .init(testing.allocator, memory.source());
    defer doc.deinit();
    var simple: Simple = .{};
    var v: pager.View = .init(testing.allocator, &doc, simple.host(), .{ .columns = columns });
    defer v.deinit();
    v.height = 10;
    try v.open();
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try v.draw(&w.writer);
    try testing.expect(!memory.known);
    _ = try v.key('G');
    try testing.expect(memory.known);
}
