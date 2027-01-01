//! Editing by keys and mouse, against a plain list of bytes.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const core = @import("zedit").core;
const e = @import("zedit_ui");
const Desk = @import("desk.zig").Desk;
const home = @import("desk.zig").home;
const sym = zui.event.sym;
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const eq = testing.expectEqualStrings;
const gpa = testing.allocator;

const path = home ++ "/a.txt";

fn times(comptime s: []const u8, comptime n: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    var out: [s.len * n]u8 = undefined;
    for (0..n) |i| out[i * s.len ..][0..s.len].* = s[0..s.len].*;
    const all = out;
    return &all;
}

fn opened(d: *Desk, text: []const u8) !void {
    try d.init(gpa);
    try d.put(path, text);
    d.win.open(path);
}

test "typing, erasing and undoing go by whole steps" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    d.typed("one two");
    d.press(sym.backspace);
    d.press(sym.backspace);
    try eq("one t", d.text());
    d.ctrl('z');
    try eq("one two", d.text());
    d.ctrl('z');
    try eq("", d.text());
    try expect(!d.win.file.unsaved());
    d.ctrlShift('Z');
    d.ctrl('y');
    try eq("one t", d.text());
    d.ctrl(sym.backspace);
    d.ctrl(sym.backspace);
    try eq("", d.text());
    // What the layout made of dead keys and levels comes as text.
    d.typed("\u{e9}\u{20ac}@");
    d.press(sym.left);
    d.press(sym.left);
    d.press(sym.delete);
    try eq("\u{e9}@", d.text());
}

test "moving: by characters, words, rows and lines; Shift takes along" {
    var d: Desk = undefined;
    try opened(&d, "alpha beta\nx\ngamma delta e\u{301}psilon\n");
    defer d.deinit();
    d.ctrl(sym.right);
    d.key(sym.right, .{ .ctrl = true, .shift = true }, "");
    try eq(" beta", d.picked());
    d.press(sym.left);
    try equal(5, d.win.area.sel.head);
    d.press(sym.down); // a shorter line,
    try equal(12, d.win.area.sel.head);
    d.press(sym.down); // and the cell is remembered
    try equal(13 + 5, d.win.area.sel.head);
    d.press(sym.end);
    d.press(sym.left);
    d.shift(sym.home);
    try eq("gamma delta e\u{301}psilo", d.picked());
    d.ctrl(sym.home);
    d.press(sym.up);
    try equal(0, d.win.area.sel.head);
    d.key(sym.end, .{ .ctrl = true, .shift = true }, "");
    try eq(d.text(), d.picked());
    d.press(sym.right);
    d.press(sym.down);
    try equal(d.win.file.doc.len(), d.win.area.sel.head);
    try expect(d.win.area.sel.isEmpty());
    // The mark goes with its letter.
    d.win.area.goTo(3);
    d.ctrl(sym.right);
    d.ctrl(sym.right);
    d.press(sym.right);
    d.press(sym.right);
    d.shift(sym.left);
    try eq("e\u{301}", d.picked());
    // The keypad's keys.
    d.key(0xff95, .{}, "");
    try equal(13, d.win.area.sel.head);
}

test "in a wrapped line Home, End, Up and Down go by rows first" {
    var d: Desk = undefined;
    try opened(&d, comptime times("word ", 60));
    defer d.deinit();
    const a = &d.win.area;
    d.press(sym.end);
    const end = a.sel.head;
    try expect(end > 50 and end < 100);
    d.press(sym.down);
    d.press(sym.up);
    try equal(end, a.sel.head);
    d.press(sym.end);
    try equal(300, a.sel.head);
    d.press(sym.up);
    d.press(sym.home);
    try expect(a.sel.head > 0);
    d.press(sym.home);
    try equal(0, a.sel.head);
}

test "Enter keeps the blanks of the line and the file's ends of lines; Tab indents as the file does" {
    var d: Desk = undefined;
    try opened(&d, "if:\r\n    one\r\n        two\r\n    three\r\n");
    defer d.deinit();
    d.win.area.goTo(2);
    d.press(sym.end);
    d.press(sym.@"return");
    d.typed("new");
    try eq("if:\r\n    one\r\n    new\r\n        two\r\n    three\r\n", d.text());
    d.ctrl('z');
    d.ctrl('z');
    try expect(!d.win.file.unsaved());
    d.win.area.goTo(2);
    d.press(sym.tab);
    try eq("if:\r\n        one\r\n        two\r\n    three\r\n", d.text());
    d.ctrl('z');
    // Lines that are selected, the last one only reached.
    d.shift(sym.down);
    d.shift(sym.down);
    d.press(sym.tab);
    try eq("if:\r\n        one\r\n            two\r\n    three\r\n", d.text());
    d.shift(sym.tab);
    d.key(sym.iso_left_tab, .{ .shift = true }, "");
    d.key(sym.iso_left_tab, .{ .shift = true }, "");
    d.key(sym.iso_left_tab, .{ .shift = true }, "");
    try eq("if:\r\none\r\ntwo\r\n    three\r\n", d.text());
    for (0..4) |_| d.ctrl('z');
    try eq("if:\r\n    one\r\n        two\r\n    three\r\n", d.text());
}

test "copying, cutting and pasting; what is pasted gets this file's ends of lines" {
    var d: Desk = undefined;
    try opened(&d, "one\r\ntwo\r\n");
    defer d.deinit();
    const a = &d.win.area;
    d.ctrl('c');
    try expect(!a.did_copy); // nothing is selected
    d.shift(sym.down);
    d.ctrl('x');
    try expect(a.did_copy);
    try eq("one\r\n", a.copied.items);
    try eq("two\r\n", d.text());
    d.ctrl('v');
    try expect(a.want_paste);
    d.win.pasted("a\nb\r\nc\rd");
    try eq("a\r\nb\r\nc\r\ndtwo\r\n", d.text());
    d.ctrl('z');
    try eq("two\r\n", d.text());
    d.win.pasted("no\x00");
    d.win.pasted("no\xff");
    try eq("two\r\n", d.text());
    d.ctrl('a');
    try eq(d.text(), d.picked());
    d.key(0xff63, .{ .ctrl = true }, "");
    try eq("two\r\n", a.copied.items);
}

test "a text does not grow past the limit, and can still be made shorter" {
    var d: Desk = undefined;
    try opened(&d, "12345678");
    defer d.deinit();
    d.win.area.limit = 9;
    d.typed("ab");
    try eq("a12345678", d.text());
    try expect(std.mem.startsWith(u8, d.win.status.text, "The text would be too large"));
    d.win.pasted("xy");
    d.press(sym.tab);
    d.shift(sym.right);
    d.typed("z");
    try eq("az2345678", d.text());
    d.press(sym.backspace);
    try eq("a2345678", d.text());
    d.ctrl('a');
    d.win.pasted("0123456789");
    d.win.pasted("012345678");
    try eq("012345678", d.text());
}

test "a byte order mark stays, whatever is done" {
    var d: Desk = undefined;
    try opened(&d, "\u{feff}one");
    defer d.deinit();
    try equal(3, d.win.area.sel.head);
    d.press(sym.left);
    d.press(sym.backspace);
    d.ctrl(sym.backspace);
    d.ctrl(sym.home);
    d.press(sym.up);
    d.press(sym.home);
    d.typed("x");
    try eq("\u{feff}xone", d.text());
    d.ctrl('a');
    try eq("xone", d.picked());
    d.press(sym.delete);
    try eq("\u{feff}", d.text());
    d.ctrl('z');
    d.ctrl('z');
    try eq("\u{feff}one", d.text());
    const at = d.cell(0, 0);
    d.click(at[0], at[1]);
    try equal(3, d.win.area.sel.head);
}

test "the mouse: a click, a word, a line, dragging, and with Shift" {
    var d: Desk = undefined;
    try opened(&d, "alpha beta gamma\nsecond line\nthird\n");
    defer d.deinit();
    const a = &d.win.area;
    const p = d.cell(0, 7);
    d.click(p[0], p[1]);
    try equal(7, a.sel.head);
    d.click(p[0], p[1]);
    try eq("beta", d.picked());
    d.click(p[0], p[1]);
    try eq("alpha beta gamma\n", d.picked());
    d.ms += 1000;
    d.click(p[0], p[1]);
    try expect(a.sel.isEmpty());
    const q = d.cell(1, 6);
    d.mouse(q[0], q[1], zui.event.button_left, true, .{ .shift = true });
    d.mouse(q[0], q[1], zui.event.button_left, false, .{});
    try eq("eta gamma\nsecond", d.picked());
    // By words, backwards.
    d.ms += 1000;
    const g = d.cell(0, 12);
    d.click(g[0], g[1]);
    d.mouse(g[0], g[1], zui.event.button_left, true, .{});
    const z = d.cell(0, 2);
    d.move(z[0], z[1]);
    d.mouse(z[0], z[1], zui.event.button_left, false, .{});
    try eq("alpha beta gamma", d.picked());
    // A click of the other button in what is selected leaves it.
    d.mouse(p[0], p[1], zui.event.button_right, true, .{});
    try eq("alpha beta gamma", d.picked());
    try expect(d.win.ui.isOpen(d.win.menu.widget()));
    try d.choose("Copy");
    try eq("alpha beta gamma", a.copied.items);
}

test "held beyond the edge the view goes on by itself, and stops when let go" {
    var d: Desk = undefined;
    try opened(&d, comptime times("line\n", 500));
    defer d.deinit();
    const a = &d.win.area;
    const p = d.cell(2, 2);
    d.mouse(p[0], p[1], zui.event.button_left, true, .{});
    d.move(p[0], 515);
    const top = a.top;
    d.wait(400);
    try expect(a.top >= top + 9 * 5);
    try expect(a.sel.to() > a.top);
    d.mouse(p[0], 515, zui.event.button_left, false, .{});
    try equal(null, d.win.wait(d.ms));
}

test "the wheel and the bar scroll, the cursor stays, and a key brings it back" {
    var d: Desk = undefined;
    try opened(&d, comptime times("line\n", 5000));
    defer d.deinit();
    const a = &d.win.area;
    d.win.ui.dispatch(.{ .scroll = .{ .x = 100, .y = 100, .dy = 2 } });
    try equal(6 * 5, a.top);
    try equal(0, a.sel.head);
    const b = a.node.bounds;
    const x: i32 = @as(i32, @intCast(b.right())) - 6;
    // The thumb to the lower end: the last row is the lowest.
    d.mouse(x, b.y + 5, zui.event.button_left, true, .{});
    d.move(x, 2000);
    try equal(5000 + 1 - a.rowsShown(), d.win.file.doc.text.lineOf(a.top));
    d.move(x, @divTrunc(b.h, 2) + b.y);
    const line = d.win.file.doc.text.lineOf(a.top);
    try expect(line > 2200 and line < 2800);
    d.move(x, -50);
    try equal(0, a.top);
    d.mouse(x, 0, zui.event.button_left, false, .{});
    // Beside the thumb: a page.
    d.click(x, @as(i32, @intCast(b.bottom())) - 20);
    try equal(a.rowsShown(), d.win.file.doc.text.lineOf(a.top));
    d.typed("x");
    try equal(0, a.top);
}

test "one line of a megabyte: every key is at its place" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const big = try d.arena.allocator().alloc(u8, 1 << 20);
    @memset(big, 'x');
    try d.put(path, big);
    d.win.open(path);
    for ([_]bool{ true, false }) |wrap| {
        const a = &d.win.area;
        a.wrap = wrap;
        a.relaid();
        d.ctrl(sym.end);
        try equal(1 << 20, a.sel.head);
        try expect(a.top > (1 << 20) - 200_000 and a.top < 1 << 20);
        d.press(sym.up);
        try expect(a.sel.head < 1 << 20 and a.sel.head > (1 << 20) - 2 * e.lines.segment);
        d.press(sym.page_up);
        d.typed("y");
        d.press(sym.backspace);
        d.ctrl(sym.home);
        try equal(0, a.top);
        try equal(0, a.left);
    }
    try expect(std.mem.eql(u8, big, d.text()));
}

test "describe: rows as they are drawn, and the row of the cursor as the value" {
    var d: Desk = undefined;
    try opened(&d, "one\n\ttwo\x1b[2J\n\nlast");
    defer d.deinit();
    d.press(sym.down);
    var memory: [zui.elements.size]u8 align(8) = undefined;
    zui.describe.window(&d.win.ui, &memory);
    const r = try zui.elements.Reader.init(&memory);
    var seen: std.ArrayList(u8) = .empty;
    for (0..r.count) |i| {
        const x = try r.get(@intCast(i), 720, 520);
        if (x.role == .line) try seen.print(d.arena.allocator(), "{s}|", .{x.value});
        if (x.role == .field) {
            try expect(x.flags.focused);
            try eq("        two\\x1B[2J", x.value);
        }
    }
    try eq("one|        two\\x1B[2J|last|", seen.items);
}

test "random keys and clicks: the text is that of a plain list, and what is drawn again is enough" {
    var prng = std.Random.DefaultPrng.init(0x7e87);
    const r = prng.random();
    const words = [_][]const u8{ "a", "z", " ", "\u{e9}", "\u{6f22}", "-", "\t", "\n" };
    for (0..8) |round| {
        var d: Desk = undefined;
        try d.init(gpa);
        defer d.deinit();
        const A = d.arena.allocator();
        var model: std.ArrayList(u8) = .empty;
        const nl: []const u8 = if (round % 2 == 0) "\n" else "\r\n";
        for (0..round * 9) |i| try model.print(A, "{s}line {d} {s}{s}", .{ if (i % 3 == 0) "  " else "", i, if (i % 5 == 0) comptime times("goes on and on and on ", 9) else "\x1b", nl });
        try d.put(path, try A.dupe(u8, model.items));
        d.win.open(path);
        const scale: u16 = if (round % 4 == 3) 2 else 1;
        d.win.ui.scale = scale;
        d.win.ui.resize(460, 300);
        var s = try zr.Surface.init(gpa, 460 * @as(u32, scale), 300 * @as(u32, scale));
        defer s.deinit(gpa);
        var full = try zr.Surface.init(gpa, 460 * @as(u32, scale), 300 * @as(u32, scale));
        defer full.deinit(gpa);
        _ = d.win.ui.paint(s);
        const a = &d.win.area;
        var steps: std.ArrayList([]const u8) = .empty;
        for (0..120) |_| {
            const sel = a.sel;
            const mods: zui.event.Mods = .{ .shift = r.uintLessThan(u8, 3) == 0, .ctrl = r.uintLessThan(u8, 5) == 0 };
            const was = try A.dupe(u8, model.items);
            switch (r.uintLessThan(u8, 22)) {
                0...5 => {
                    const word = words[r.uintLessThan(usize, words.len)];
                    // Tab with lines selected, and the blanks that Enter brings, have tests of their own.
                    if (word[0] == '\t' and !sel.isEmpty()) continue;
                    if (word[0] == '\n' or word[0] == '\t') {
                        d.typed(word);
                        model.clearRetainingCapacity();
                        try model.appendSlice(A, d.text());
                        try expect(std.mem.startsWith(u8, model.items, was[0..@intCast(sel.from())]) and std.mem.endsWith(u8, model.items, was[@intCast(sel.to())..]));
                    } else {
                        d.typed(word);
                        try model.replaceRange(A, @intCast(sel.from()), @intCast(sel.to() - sel.from()), word);
                    }
                },
                6, 7 => {
                    const back = r.boolean();
                    d.press(if (back) sym.backspace else sym.delete);
                    if (!sel.isEmpty()) {
                        try model.replaceRange(A, @intCast(sel.from()), @intCast(sel.to() - sel.from()), "");
                    } else {
                        const n = was.len - @as(usize, @intCast(d.win.file.doc.len()));
                        try expect(n <= 4);
                        try model.replaceRange(A, @as(usize, @intCast(sel.head)) - if (back) n else 0, n, "");
                    }
                },
                8 => {
                    // Runs of typing are one step: back to some text that was there, the latest such.
                    if (steps.items.len == 0) continue;
                    d.ctrl('z');
                    while (!std.mem.eql(u8, d.text(), steps.pop() orelse return error.NeverThere)) {}
                    model.clearRetainingCapacity();
                    try model.appendSlice(A, d.text());
                    continue;
                },
                9...16 => |k| d.key(([_]u32{ sym.left, sym.right, sym.up, sym.down, sym.home, sym.end, sym.page_up, sym.page_down })[k - 9], mods, ""),
                17 => d.click(r.intRangeAtMost(i32, 9, 450), r.intRangeAtMost(i32, 50, 250)),
                18 => {
                    d.mouse(r.intRangeAtMost(i32, 9, 430), r.intRangeAtMost(i32, 50, 250), zui.event.button_left, true, .{});
                    d.move(r.intRangeAtMost(i32, 9, 430), r.intRangeAtMost(i32, 30, 290));
                    d.mouse(0, 0, zui.event.button_left, false, .{});
                },
                19 => d.win.ui.dispatch(.{ .scroll = .{ .x = 100, .y = 100, .dy = @floatFromInt(r.intRangeAtMost(i32, -4, 4)) } }),
                20 => {
                    a.wrap = r.boolean();
                    a.numbers = r.boolean();
                    a.relaid();
                },
                else => {
                    d.ms += 1000;
                    d.focus(r.boolean());
                },
            }
            if (!std.mem.eql(u8, was, model.items)) try steps.append(A, was);
            try testing.expectEqualSlices(u8, model.items, d.text());
            try expect(a.sel.to() <= model.items.len);
            _ = d.win.ui.paint(s);
            d.win.ui.paintAll(full);
            try expect(s.eql(full));
        }
        while (d.win.file.doc.canUndo()) d.ctrl('z');
        try expect(!d.win.file.unsaved());
        d.win.ui.scale = 1;
    }
}
