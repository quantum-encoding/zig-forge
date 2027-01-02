//! What the widget does with keys, wheel, output and a new size.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const tu = @import("zterm_ui");
const testing = std.testing;
const expect = testing.expect;
const sym = zui.event.sym;

const T = struct {
    win: tu.Window,
    running: bool = false,
    s: zr.Surface,

    fn init(t: *T, cols: u32, rows: u32) !void {
        t.running = false;
        try t.win.init(testing.allocator, t, busy);
        const z = tu.view.sizeFor(cols, rows);
        t.win.ui.resize(z.w, z.h);
        t.s = try zr.Surface.init(testing.allocator, z.w, z.h);
        t.paint();
        _ = t.sent();
    }
    fn deinit(t: *T) void {
        t.win.deinit();
        t.s.deinit(testing.allocator);
    }
    fn busy(ctx: *anyopaque) bool {
        const t: *T = @ptrCast(@alignCast(ctx));
        return t.running;
    }
    fn paint(t: *T) void {
        _ = t.win.ui.paint(t.s);
    }
    /// What went to the program since last asked.
    var kept: [4096]u8 = undefined;
    fn sent(t: *T) []const u8 {
        const o = t.win.view.out.items;
        const n = @min(o.len, kept.len);
        @memcpy(kept[0..n], o[0..n]);
        t.win.view.sent(o.len);
        return kept[0..n];
    }
    fn key(t: *T, k: zui.event.Key) void {
        t.win.ui.dispatch(.{ .key = k });
    }
    fn wheel(t: *T, dy: f32) void {
        t.win.ui.dispatch(.{ .scroll = .{ .x = 30, .y = 30, .dy = dy } });
    }
    /// The window is what it would be painted from nothing.
    fn expectWhole(t: *T) !void {
        t.paint();
        var full = try zr.Surface.init(testing.allocator, t.s.width, t.s.height);
        defer full.deinit(testing.allocator);
        t.win.ui.paintAll(full);
        if (t.s.eql(full)) return;
        for (0..full.height) |y| for (0..full.width) |x| if (t.s.get(@intCast(x), @intCast(y)) != full.get(@intCast(x), @intCast(y))) {
            const m = &t.win.view.term;
            std.debug.print("stale at column {d}, row {d}; cursor {d},{d} visible {}, back {d}, alt {}\n", .{ (x -| 6) / 8, (y -| 6) / 18, m.cursor.col, m.cursor.row, m.modes.cursor_visible, t.win.view.offset(), m.modes.alt_screen });
            return error.StalePixels;
        };
    }
    fn lines(t: *T, from: usize, to: usize) !void {
        var b: [32]u8 = undefined;
        for (from..to) |i| t.win.view.feed(try std.fmt.bufPrint(&b, "line {d}\r\n", .{i}));
    }
};

test "describe: the lines that can be read, and neither what is hidden nor what has scrolled away" {
    var t: T = undefined;
    try t.init(20, 4);
    defer t.deinit();
    const S = struct {
        var memory: [zui.elements.size]u8 align(8) = @splat(0);
    };
    try t.lines(0, 6);
    // Hidden, and black on black.
    t.win.view.feed("a\x1b[8mxyzzy\x1b[0mb\x1b[38;2;1;2;3;48;2;1;2;3mplugh\x1b[0mc \u{4e2d}d");
    zui.describe.window(&t.win.ui, &S.memory);
    const r = try zui.elements.Reader.init(&S.memory);
    try testing.expectEqual(5, r.count);
    try expect((try r.get(0, t.s.width, t.s.height)).role == .terminal);
    for ([_][]const u8{ "line 3", "line 4", "line 5", "a     b     c \u{4e2d}d" }, 1..) |want, i| {
        const e = try r.get(@intCast(i), t.s.width, t.s.height);
        try expect(e.role == .line and e.parent.? == 0);
        try testing.expectEqualStrings(want, e.value);
    }
    for ([_][]const u8{ "xyzzy", "plugh", "line 2" }) |no| try expect(std.mem.indexOf(u8, &S.memory, no) == null);
}

test "keys reach the program, Tab too, and the terminal's answers do" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    t.key(.{ .sym = 'l', .text = "l" });
    t.key(.{ .sym = sym.tab, .text = "\t" });
    t.key(.{ .sym = sym.escape, .text = "\x1b" });
    t.key(.{ .sym = sym.up });
    try testing.expectEqualStrings("l\t\x1b\x1b[A", t.sent());
    t.win.view.feed("\x1b[?1h");
    t.key(.{ .sym = sym.up });
    try testing.expectEqualStrings("\x1bOA", t.sent());
    // "Where is the cursor?"
    t.win.view.feed("\x1b[3;5H\x1b[6n");
    try testing.expectEqualStrings("\x1b[3;5R", t.sent());
    // Nobody asked: the focus is not told.
    t.win.view.setActive(true);
    t.win.view.setActive(false);
    try testing.expectEqualStrings("", t.sent());
    // Asked for, it is, once.
    t.win.view.feed("\x1b[?1004h");
    t.win.view.setActive(true);
    t.win.view.setActive(true);
    t.win.view.setActive(false);
    try testing.expectEqualStrings("\x1b[I\x1b[O", t.sent());
}

test "scrolling back stays where it is while lines are added, and typing returns" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    const v = &t.win.view;
    try t.lines(0, 50);
    try t.expectWhole();
    t.wheel(-1);
    try testing.expectEqual(@as(usize, 3), v.offset());
    try t.expectWhole();
    var before = try zr.Surface.init(testing.allocator, t.s.width, t.s.height);
    defer before.deinit(testing.allocator);
    zr.ops.blit(.simd, before, 0, 0, t.s, t.s.bounds(), t.s.bounds(), .src);
    try t.lines(50, 60);
    t.paint();
    try testing.expectEqual(@as(usize, 13), v.offset());
    // The top line is the same line; nothing below it moved.
    try expect(before.eql(t.s));
    try t.expectWhole();
    t.key(.{ .sym = sym.page_up, .mods = .{ .shift = true } });
    try testing.expectEqual(@as(usize, 22), v.offset());
    try testing.expectEqualStrings("", t.sent());
    t.key(.{ .sym = 'x', .text = "x" });
    try testing.expectEqual(@as(usize, 0), v.offset());
    try testing.expectEqualStrings("x", t.sent());
    // Past either end there is nothing.
    for (0..100) |_| t.wheel(-5);
    try testing.expectEqual(v.term.scrollback.len, v.offset());
    try t.expectWhole();
    for (0..100) |_| t.wheel(5);
    try testing.expectEqual(@as(usize, 0), v.offset());
    try t.expectWhole();
}

test "the oldest lines go, and one who reads them is not left with others' pictures" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    try t.lines(0, tu.view.scrollback_lines + 100);
    for (0..2000) |_| t.wheel(-5);
    try t.expectWhole();
    for (0..50) |i| {
        try t.lines(i, i + 1);
        try t.expectWhole();
    }
    // Half way up, while it is full.
    for (0..100) |_| t.wheel(5);
    const at = t.win.view.offset();
    try t.lines(0, 7);
    try testing.expectEqual(at + 7, t.win.view.offset());
    try t.expectWhole();
}

test "the wheel is the program's when it asked for the mouse, and arrows on its own screen" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    t.win.view.feed("\x1b[?1049h");
    t.wheel(-1);
    try testing.expectEqualStrings("\x1b[A\x1b[A\x1b[A", t.sent());
    t.win.view.feed("\x1b[?1000h\x1b[?1006h");
    t.wheel(1);
    try testing.expectEqualStrings("\x1b[<65;4;2M\x1b[<65;4;2M\x1b[<65;4;2M", t.sent());
    t.win.ui.dispatch(.{ .button = .{ .x = 6 + 8 * 4 + 1, .y = 6 + 18 * 2 + 1, .pressed = true } });
    t.win.ui.dispatch(.{ .button = .{ .x = 6 + 8 * 4 + 1, .y = 6 + 18 * 2 + 1, .pressed = false } });
    try testing.expectEqualStrings("\x1b[<0;5;3M\x1b[<0;5;3m", t.sent());
    // Far outside is the nearest cell, not a cell that is not there.
    t.win.ui.dispatch(.{ .button = .{ .x = 0, .y = 0, .pressed = true } });
    t.win.ui.dispatch(.{ .button = .{ .x = 9999, .y = 9999, .pressed = false } });
    try testing.expectEqualStrings("\x1b[<0;1;1M\x1b[<0;40;10m", t.sent());
}

test "a new size is told once, and keeps the text" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    const v = &t.win.view;
    try expect(v.resized and v.term.grid.cols == 40 and v.term.grid.rows == 10);
    v.resized = false;
    v.feed("hello");
    // A pixel more is no column more.
    t.win.ui.resize(tu.view.sizeFor(40, 10).w + 7, tu.view.sizeFor(40, 10).h + 17);
    try expect(!v.resized);
    const z = tu.view.sizeFor(60, 12);
    t.win.ui.resize(z.w, z.h);
    try expect(v.resized and v.term.grid.cols == 60 and v.term.grid.rows == 12);
    try testing.expectEqual(@as(u21, 'h'), v.term.grid.getCellConst(0, 0).char);
    // As small as nothing, and as large as there is.
    for ([_][2]u32{ .{ 1, 1 }, .{ 16384, 16384 }, .{ 0, 0 }, .{ 300, 200 } }) |s| {
        t.win.ui.resize(s[0], s[1]);
        v.feed("\x1b[2J\x1b[999;999Hx\r\nmore");
        t.win.ui.dispatch(.{ .motion = .{ .x = 5000, .y = -20 } });
    }
}

test "long lines are wrapped again at a new width, also those scrolled away, and the prompt follows" {
    var t: T = undefined;
    try t.init(40, 4);
    defer t.deinit();
    const v = &t.win.view;
    const long = "01234567890123456789012345678901234567890123456789";
    v.feed(long ++ "\r\n" ++ long ++ "\r\n$ ls");
    const Look = struct {
        fn at(x: anytype, row: i64, col: usize) u21 {
            const g = &x.term.grid;
            if (row >= 0) return g.getCellConst(@intCast(row), @intCast(col)).char;
            const h = &x.term.scrollback;
            return h.line(@intCast(@as(i64, @intCast(h.len)) + row))[col].char;
        }
    };
    const narrow = tu.view.sizeFor(20, 4);
    t.win.ui.resize(narrow.w, narrow.h);
    // Three rows for each, and the prompt at the bottom.
    try testing.expectEqual(@as(usize, 3), v.term.scrollback.len);
    try expect(Look.at(v, -3, 0) == '0' and Look.at(v, -1, 9) == '9' and Look.at(v, -1, 10) == ' ');
    try expect(Look.at(v, 3, 0) == '$' and v.term.cursor.row == 3 and v.term.cursor.col == 4);
    const wide = tu.view.sizeFor(60, 4);
    t.win.ui.resize(wide.w, wide.h);
    try testing.expectEqual(@as(usize, 0), v.term.scrollback.len);
    try expect(Look.at(v, 0, 49) == '9' and Look.at(v, 1, 49) == '9' and Look.at(v, 2, 0) == '$');
    // What is typed next is behind the prompt.
    v.feed("!");
    try expect(Look.at(v, 2, 4) == '!');
}

test "a picture held back is not shown half done, nor for ever" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    const v = &t.win.view;
    t.paint();
    v.feed("\x1b[?2026h\x1b[2Jhalf");
    try expect(t.win.ui.dirty.isEmpty());
    try expect(v.wait().? > 0);
    v.feed("\x1b[?2026l");
    try expect(!t.win.ui.dirty.isEmpty() and v.wait() == null);
    t.paint();
    v.feed("\x1b[?2026hnever closed");
    v.term.sync_began_ms -= 10_000;
    try testing.expectEqual(@as(u64, 0), v.wait().?);
    v.refresh();
    try expect(!t.win.ui.dirty.isEmpty());
}

test "a program can neither read the clipboard nor leave something for it, nor pictures" {
    var t: T = undefined;
    try t.init(40, 10);
    defer t.deinit();
    t.win.view.feed("\x1b]52;c;aGVsbG8=\x07\x1b]52;c;?\x07");
    // Asked, the answer is an empty clipboard: nothing of it, but an answer to go on with.
    try testing.expectEqualStrings("\x1b]52;c;\x1b\\", t.sent());
    try expect(t.win.view.term.clipboard_pending.items.len == 0);
    t.win.view.feed("\x1b_Ga=T,f=24,s=1,v=1;AAAA\x1b\\");
    try testing.expectEqual(@as(usize, 0), t.win.view.term.graphics.images.items.len);
}

test "braille: each bit is its dot, where Unicode's chart has it" {
    var t: T = undefined;
    try t.init(20, 4);
    defer t.deinit();
    // Dots 1, 2, 3 and 7 are the left column from the top, 4, 5, 6 and 8 the right.
    const chart = [8]u4{ 1, 2, 3, 7, 4, 5, 6, 8 };
    for (chart, 0..) |dot, i| {
        var b: [16]u8 = undefined;
        t.win.view.feed(try std.fmt.bufPrint(&b, "\x1b[H{u}\x1b[9G", .{@as(u21, 0x2800) + (@as(u21, 1) << (dot - 1))}));
        t.paint();
        var n: usize = 0;
        for (0..18) |y| for (0..8) |x| if (t.s.get(@intCast(6 + x), @intCast(6 + y)) != t.s.get(200, 60)) {
            n += 1;
            try testing.expectEqual(i / 4, x / 4);
            try testing.expectEqual(i % 4, (y - 1) / 4);
        };
        try testing.expectEqual(@as(usize, 4), n);
    }
}

test "closing asks while a program runs in it" {
    var t: T = undefined;
    try t.init(80, 24);
    defer t.deinit();
    const o = t.win.options();
    t.running = true;
    o.on_close.?(o.ctx);
    try expect(!t.win.quit and t.win.ui.isOpen(t.win.ask.widget()));
    const state = t.win.options().close_state.?;
    try testing.expectEqual(.asking, state(&t.win));
    // Enter keeps it, and neither it nor what follows reaches the program meanwhile.
    t.key(.{ .sym = 'a', .text = "a" });
    t.key(.{ .sym = sym.@"return", .text = "\r" });
    try expect(!t.win.quit and !t.win.ui.isOpen(t.win.ask.widget()));
    try testing.expectEqual(.kept, state(&t.win));
    try testing.expectEqualStrings("", t.sent());
    t.key(.{ .sym = 'b', .text = "b" });
    try testing.expectEqualStrings("b", t.sent());
    t.running = false;
    o.on_close.?(o.ctx);
    try expect(t.win.quit);
}

test "a folder the shell could not begin in is told of, and its name does nothing" {
    const Row = struct { []const u8, []const u8 };
    for ([_]Row{
        .{ "/home/u/two words", "/home/u/two words" },
        .{ "/a/it's \"q\" $(x)", "/a/it's \"q\" $(x)" },
        .{ "-rf", "-rf" },
        .{ "/a/line\nbreak", "/a/line\\x0Abreak" },
        .{ "/a/\x1b[2J\x1b]0;title\x07", "/a/\\x1B[2J\\x1B]0;title\\x07" },
        .{ "/a/\xff\u{202e}", "/a/\\xFF\\u{202E}" },
    }) |row| {
        var t: T = undefined;
        try t.init(100, 6);
        defer t.deinit();
        t.win.notOpened(row[0], "permission denied", "/home/u");
        var want: [100]u8 = undefined;
        const line = try std.fmt.bufPrint(&want, "zterm: cannot open {s}: permission denied. Using /home/u", .{row[1]});
        for (0..100) |col| try testing.expectEqual(if (col < line.len) @as(u21, line[col]) else ' ', t.win.view.term.grid.getCellConst(0, @intCast(col)).char);
        // The prompt comes at the start of the next line; nothing went to the shell.
        try expect(t.win.view.term.cursor.row == 1 and t.win.view.term.cursor.col == 0);
        try expect(t.win.newTitle() == null and t.sent().len == 0);
    }
}

test "the folder a shell begins in instead is told of, and its name does nothing" {
    var t: T = undefined;
    try t.init(100, 6);
    defer t.deinit();
    t.win.notOpened("/x", "not there", "/a/\x1b[2J");
    const line = "zterm: cannot open /x: not there. Using /a/\\x1B[2J";
    for (0..100) |col| try testing.expectEqual(if (col < line.len) @as(u21, line[col]) else ' ', t.win.view.term.grid.getCellConst(0, @intCast(col)).char);
}

test "a title is told once, clean" {
    var t: T = undefined;
    try t.init(80, 24);
    defer t.deinit();
    try expect(t.win.newTitle() == null);
    t.win.view.feed("\x1b]0;edit\x1b\\");
    try testing.expectEqualStrings("edit", t.win.newTitle().?);
    try expect(t.win.newTitle() == null);
    t.win.view.feed("\x1b]0;\x07");
    try testing.expectEqualStrings("Terminal", t.win.newTitle().?);
    // However long or broken, it is one the compositor takes: UTF-8, 256 bytes at most.
    t.win.view.feed("\x1b]0;");
    for (0..300) |_| t.win.view.feed("\u{65e5}");
    t.win.view.feed("\x07");
    const long = t.win.newTitle().?;
    try expect(long.len <= 256 and std.unicode.utf8ValidateSlice(long));
    @memcpy(t.win.view.term.title[0..3], "ab\xff");
    t.win.view.term.title_len = 3;
    try expect(t.win.newTitle() == null);
}

test "hostile: random and broken output, sizes, wheel and keys; every picture is whole" {
    var t: T = undefined;
    try t.init(30, 8);
    defer t.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    const pieces = [_][]const u8{
        "\x1b[31;1m",                    "\x1b[0m",        "\x1b[2J",          "\x1b[H",   "\x1b[5;7H",                                                 "\x1b[K",      "\x1b[3A",               "\r\n",            "\n",         "\t",
        "\u{65e5}\u{672c}",              "\u{e9}",         "\x1b[2;5r",        "\x1bM",    "\x1b[?1049h",                                               "\x1b[?1049l", "\x1b[7m",               "\x1b(0lqk\x1b(B", "\x1b[?25l",  "\x1b[?25h",
        "\u{2588}\u{2502}",              "\x1b[38;5;200m", "\x1b[48;2;1;2;3m", "\x1b[4 q", "\x1b[6 q",                                                  "\x1b[0 q",    "\x1b[9999999999999;1H", "\x1b[1000L",      "\x1b[1000@", "\x1b]52;c;AAAA\x07",
        "\x1b_Gf=32,s=9,v=9;AAAA\x1b\\", "\x1b[?2026h",    "\x1b[?2026l",      "\x1b[6n",  "some longer text that wraps around the edge of the window", "\x1bc",       "\xff\xfe\xc3",          "\x9b",            "\x1b[2;9m",
    };
    for (0..3000) |i| {
        switch (r.uintLessThan(u8, 24)) {
            0 => t.wheel(@as(f32, @floatFromInt(r.intRangeAtMost(i8, -9, 9)))),
            1 => t.key(.{ .sym = sym.page_up, .mods = .{ .shift = true } }),
            2 => t.win.view.setActive(r.boolean()),
            3 => {
                var b: [40]u8 = undefined;
                r.bytes(&b);
                t.win.view.feed(&b);
            },
            4 => if (i % 5 == 0) {
                const z = tu.view.sizeFor(r.intRangeAtMost(u32, 2, 50), r.intRangeAtMost(u32, 1, 14));
                t.s.deinit(testing.allocator);
                t.s = try zr.Surface.init(testing.allocator, z.w, z.h);
                t.win.ui.resize(z.w, z.h);
            },
            else => t.win.view.feed(pieces[r.uintLessThan(usize, pieces.len)]),
        }
        if (t.win.view.wait() != null) {
            t.win.view.term.sync_began_ms -= 10_000;
            t.win.view.refresh();
        }
        try t.expectWhole();
        _ = t.sent();
    }
}
