//! The line editor against a terminal: before every key the screen must show the prompt and
//! the line, and the cursor stand at its place, whatever the keys and the width.
const std = @import("std");
const zsh = @import("zigix-shell");
const edit = zsh.edit;
const gpa = std.testing.allocator;

const rows = 200;

/// As much of a VT100 as the editor uses; an unknown sequence fails the test. A cell holds
/// a character; the right half of a wide one holds 0.
const Screen = struct {
    cols: usize,
    cells: [rows][100]u21 = @splat(@splat(' ')),
    row: usize = 0,
    col: usize = 0,
    /// Something was written in the last column: the next character wraps first.
    hanging: bool = false,
    bad: bool = false,

    fn put(s: *Screen, cp: u21) void {
        const w: usize = if (cp >= 0x4E00 and cp <= 0x9FFF) 2 else if (cp >= 0x300 and cp <= 0x36F) 0 else 1;
        if (w == 0) return;
        if (s.hanging or s.col + w > s.cols) {
            s.hanging = false;
            s.col = 0;
            s.row += 1;
        }
        if (s.row >= rows) {
            s.bad = true;
            s.row = 0;
        }
        s.cells[s.row][s.col] = cp;
        if (w == 2) s.cells[s.row][s.col + 1] = 0;
        if (s.col + w == s.cols) {
            s.col = s.cols - 1;
            s.hanging = true;
        } else s.col += w;
    }

    fn write(s: *Screen, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            switch (bytes[i]) {
                '\r' => {
                    s.col = 0;
                    s.hanging = false;
                },
                '\n' => {
                    s.row += 1;
                    s.hanging = false;
                },
                7 => {},
                0x1b => {
                    if (bytes[i + 1] != '[') {
                        s.bad = true;
                        return;
                    }
                    i += 2;
                    const private = bytes[i] == '?';
                    if (private) i += 1;
                    var n: usize = 0;
                    while (std.ascii.isDigit(bytes[i])) : (i += 1) n = n * 10 + bytes[i] - '0';
                    s.sequence(bytes[i], @max(n, 1), private);
                },
                0...6, 8, 9, 11, 12, 14...26, 28...31, 0x7F => s.bad = true,
                else => {
                    const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
                        s.bad = true;
                        return;
                    };
                    if (i + n > bytes.len) {
                        s.bad = true;
                        return;
                    }
                    s.put(std.unicode.utf8Decode(bytes[i..][0..n]) catch {
                        s.bad = true;
                        return;
                    });
                    i += n;
                    continue;
                },
            }
            i += 1;
        }
    }

    fn sequence(s: *Screen, c: u8, n: usize, private: bool) void {
        if (private) return;
        s.hanging = false;
        switch (c) {
            'A' => s.row -|= n,
            'C' => s.col = @min(s.col + n, s.cols - 1),
            'H' => {
                s.row = 0;
                s.col = 0;
            },
            'J' => {
                const from = if (n == 2) 0 else s.row;
                for (s.cells[from..], from..) |*r, k| for (r, 0..) |*x, j| {
                    if (n == 2 or k > s.row or j >= s.col) x.* = ' ';
                };
            },
            else => s.bad = true,
        }
    }
};

const World = struct {
    screen: Screen,
    editor: *edit.Editor,
    keys: []const u8,
    i: usize = 0,
    prompt: []const u8,
    failed: bool = false,
    old: []const []const u8 = &.{},
    searching: bool = false,

    fn of(ctx: *anyopaque) *World {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, ms: i32) edit.Error!?u8 {
        const w = of(ctx);
        if (ms < 0) w.check();
        if (w.i == w.keys.len) return error.Failed;
        w.i += 1;
        return w.keys[w.i - 1];
    }
    fn write(ctx: *anyopaque, b: []const u8) void {
        const w = of(ctx);
        w.screen.write(b);
        // The rows above belong to no one: begin at the top again when room runs out.
        if (w.screen.row > rows - 60) w.screen.bad = true;
    }
    fn columns(ctx: *anyopaque) u16 {
        return @intCast(of(ctx).screen.cols);
    }
    fn raw(_: *anyopaque, _: bool) void {}
    fn history(ctx: *anyopaque, back: usize) ?[]const u8 {
        const o = of(ctx).old;
        return if (back < o.len) o[o.len - 1 - back] else null;
    }
    fn complete(_: *anyopaque, a: std.mem.Allocator, line: []const u8, at: usize) edit.Error!edit.Completions {
        const from = if (std.mem.lastIndexOfScalar(u8, line[0..at], ' ')) |n| n + 1 else 0;
        const all = [_][]const u8{ "alpha ", "alphabet ", "beta\\ x ", "日本 " };
        var l: std.ArrayList([]const u8) = .empty;
        for (all) |s| if (std.mem.startsWith(u8, s, line[from..at])) try l.append(a, s);
        return .{ .from = from, .list = l.items };
    }

    /// Lay prompt and line out afresh and compare.
    fn check(w: *World) void {
        if (w.searching) return;
        var want: Screen = .{ .cols = w.screen.cols };
        want.row = 0;
        for (w.prompt) |c| want.put(c);
        const e = w.editor;
        var cursor: [2]usize = .{ 0, 0 };
        var i: usize = 0;
        while (true) {
            if (i == e.at) cursor = if (want.hanging) .{ want.row + 1, 0 } else .{ want.row, want.col };
            if (i >= e.line.items.len) break;
            const c = e.line.items[i];
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (c < ' ' or c == 0x7F) {
                want.put('^');
                want.put(c ^ 0x40);
            } else if (i + n <= e.line.items.len) {
                want.put(std.unicode.utf8Decode(e.line.items[i..][0..n]) catch '?');
            }
            i += n;
        }
        const top = w.screen.row -% cursor[0];
        var ok = !w.screen.bad and !want.bad and top < rows and w.screen.col == cursor[1];
        if (ok) for (top..rows) |r| {
            const line = if (r - top < rows) want.cells[r - top] else @as([100]u21, @splat(' '));
            if (!std.mem.eql(u21, &line, &w.screen.cells[r])) ok = false;
        };
        if (!ok) w.failed = true;
    }
};

fn play(keys: []const u8, cols: usize, prompt: []const u8, old: []const []const u8) !edit.Error!?[]u8 {
    var e: edit.Editor = undefined;
    var w: World = .{ .screen = .{ .cols = cols }, .editor = &e, .keys = keys, .prompt = prompt, .old = old };
    e = .{ .gpa = gpa, .utf8 = true, .paste = true, .host = .{
        .ctx = &w,
        .read = World.read,
        .write = World.write,
        .columns = World.columns,
        .rawMode = World.raw,
        .history = World.history,
        .complete = World.complete,
    } };
    defer e.deinit();
    const r = e.readLine(prompt);
    if (w.failed) {
        std.debug.print("the screen is wrong: {d} columns, keys {f}\n", .{ cols, std.ascii.hexEscape(keys[0..w.i], .lower) });
        return error.TestUnexpectedResult;
    }
    const line = r catch |x| return @as(edit.Error!?[]u8, x);
    return if (line) |l| try gpa.dupe(u8, l) else null;
}

fn expectLine(want: []const u8, keys: []const u8) !void {
    for ([_]usize{ 2, 7, 10, 80 }) |cols| {
        const got = (try (try play(keys, cols, "$ ", &.{ "older one", "echo last word" }))).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "keys" {
    try expectLine("abc", "ac\x1b[Db\r");
    try expectLine("xaby", "ab\x01x\x05y\r");
    try expectLine("one three", "one two\x17three\r");
    try expectLine("two", "one\x15two\r");
    try expectLine("aa b b", "a b\x01\x0b\x19\x01a\x05 b\r");
    try expectLine("ba", "ab\x14\r");
    try expectLine("echo last word", "\x10\r");
    try expectLine("older one", "\x10\x10\x10\r");
    try expectLine("new", "new\x10\x10\x0e\x0e\r");
    try expectLine("x word", "x \x1b.\r");
    try expectLine("alph ", "al\t\x7f \r");
    try expectLine("beta\\ x ", "b\t\r");
    try expectLine("日x", "日本\x7fx\r");
    try expectLine("本", "日本\x01\x1b[3~\r");
    try expectLine("e", "ee\u{301}\x7f\r");
    try expectLine("a\nb", "\x1b[200~a\rb\x1b[201~\r");
    try expectLine("a b", "a b c\x1bb\x7f\x0b\r");
    try expectLine("foo-  ", "foo-bar  \x1bb\x1bd\x05\r");
}

test "ends" {
    try std.testing.expectEqual(null, try (try play("\x04", 80, "$ ", &.{})));
    try std.testing.expectError(error.Interrupted, try play("abc\x03", 80, "$ ", &.{}));
    try std.testing.expectError(error.Failed, try play("abc", 80, "$ ", &.{}));
}

test "search" {
    const old = [_][]const u8{ "make all", "ls", "make test" };
    for ([_][2][]const u8{ .{ "\x12mak\r", "make test" }, .{ "\x12mak\x12\r", "make all" }, .{ "x\x12ls\x07\r", "x" } }) |c| {
        var e: edit.Editor = undefined;
        var w: World = .{ .screen = .{ .cols = 80 }, .editor = &e, .keys = c[0], .prompt = "$ ", .old = &old, .searching = true };
        e = .{ .gpa = gpa, .host = .{ .ctx = &w, .read = World.read, .write = World.write, .columns = World.columns, .rawMode = World.raw, .history = World.history, .complete = World.complete } };
        defer e.deinit();
        try std.testing.expectEqualStrings(c[1], (try e.readLine("$ ")).?);
    }
}

test "random keys at every width" {
    const keys = [_][]const u8{
        "a",         "b",        " ",
        "日",
        "本",
        "é",
        "\x1b[A",    "\x1b[B",   "\x1b[C",
        "\x1b[D",    "\x1b[D",   "\x1b[D",
        "\x1b[H",    "\x1b[F",   "\x1b[3~",
        "\x01",      "\x05",     "\x02",
        "\x06",      "\x7f",     "\x7f",
        "\x0b",      "\x15",     "\x17",
        "\x19",      "\x14",     "\x1bb",
        "\x1bf",     "\x1bd",    "\x1b\x7f",
        "\x1b.",     "\x16\x03", "\x1b[200~x\ry\x1b[201~",
        "xyz",       "abcdefg",  "\x1b[1;5C",
        "\x1b[1;5D", "\x04",     "e\u{301}",
    };
    for (0..600) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(gpa);
        // Ctrl-D on an empty line would end it.
        try s.append(gpa, 'q');
        for (0..r.uintLessThan(usize, 60)) |_| try s.appendSlice(gpa, keys[r.uintLessThan(usize, keys.len)]);
        const got = (try play(s.items, 2 + r.uintLessThan(usize, 30), "p> "[0..r.uintLessThan(usize, 4)], &.{ "one 日本語 entry that is long", "two" })) catch continue;
        if (got) |g| gpa.free(g);
    }
}

test "noise" {
    for (0..2000) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        var buf: [80]u8 = undefined;
        prng.random().bytes(&buf);
        var e: edit.Editor = undefined;
        var w: World = .{ .screen = .{ .cols = seed % 60 + 1 }, .editor = &e, .keys = &buf, .prompt = "", .searching = true, .old = &.{"\xff\xfe old"} };
        e = .{ .gpa = gpa, .utf8 = seed % 2 == 0, .host = .{ .ctx = &w, .read = World.read, .write = World.write, .columns = World.columns, .rawMode = World.raw, .history = World.history, .complete = World.complete } };
        defer e.deinit();
        _ = e.readLine("\x1b[1mbold\x1b[0m") catch {};
    }
}
