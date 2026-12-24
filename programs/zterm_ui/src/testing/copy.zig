//! Selecting, copying and pasting. What a paste sends is read back by zig_tui's input parser,
//! which was written for terminals and not for this.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const tu = @import("zterm_ui");
const tui = @import("tui_input");
const testing = std.testing;
const expect = testing.expect;
const View = tu.View;

const T = struct {
    win: tu.Window,
    s: zr.Surface,

    fn init(t: *T, cols: u32, rows: u32) !void {
        try t.win.init(testing.allocator, t, never);
        const z = tu.view.sizeFor(cols, rows);
        t.win.ui.resize(z.w, z.h);
        t.s = try zr.Surface.init(testing.allocator, z.w, z.h);
        t.win.ui.paintAll(t.s);
    }
    fn deinit(t: *T) void {
        t.win.deinit();
        t.s.deinit(testing.allocator);
    }
    fn never(_: *anyopaque) bool {
        return false;
    }
    fn at(col: f32, row: f32) [2]f32 {
        return .{ 6 + col * 8 + 1, 6 + row * 18 + 5 };
    }
    fn button(t: *T, col: f32, row: f32, pressed: bool, mods: zui.event.Mods) void {
        const p = at(col, row);
        t.win.ui.dispatch(.{ .button = .{ .x = p[0], .y = p[1], .pressed = pressed, .mods = mods } });
    }
    fn move(t: *T, col: f32, row: f32) void {
        const p = at(col, row);
        t.win.ui.dispatch(.{ .motion = .{ .x = p[0], .y = p[1] } });
    }
    fn drag(t: *T, c0: f32, r0: f32, c1: f32, r1: f32) void {
        t.button(c0, r0, true, .{});
        if (c0 != c1 or r0 != r1) t.move(c1, r1);
        t.button(c1, r1, false, .{});
    }
    fn chord(t: *T, sym: u32) void {
        t.win.ui.dispatch(.{ .key = .{ .sym = sym, .mods = .{ .ctrl = true, .shift = true }, .text = "\x03" } });
    }
    /// What Ctrl+Shift+C copies; null if nothing.
    fn copies(t: *T) ?[]const u8 {
        t.win.view.did_copy = false;
        t.chord('C');
        return if (t.win.view.did_copy) t.win.view.copied.items else null;
    }
    fn expectSent(t: *T, want: []const u8) !void {
        try testing.expectEqualStrings(want, t.win.view.out.items);
        t.win.view.sent(t.win.view.out.items.len);
    }
    fn whole(t: *T) !void {
        _ = t.win.ui.paint(t.s);
        var full = try zr.Surface.init(testing.allocator, t.s.width, t.s.height);
        defer full.deinit(testing.allocator);
        t.win.ui.paintAll(full);
        try expect(t.s.eql(full));
    }
};

test "copy: what was dragged over, either way, line by line, without the empty ends" {
    var t: T = undefined;
    try t.init(20, 6);
    defer t.deinit();
    t.win.view.feed("first line\r\nsecond\r\n\r\nfourth  end\r\n");
    try expect(t.copies() == null);
    t.drag(6, 0, 6, 3);
    try testing.expectEqualStrings("line\nsecond\n\nfourth", t.copies().?);
    t.drag(6, 3, 6, 0);
    try testing.expectEqualStrings("line\nsecond\n\nfourth", t.copies().?);
    // Within a line spaces are text; past its end there is none.
    t.drag(6, 3, 9, 3);
    try testing.expectEqualStrings("  e", t.copies().?);
    t.drag(8, 3, 20, 3);
    try testing.expectEqualStrings("end", t.copies().?);
    // It is not the program's: neither the keys nor the pointer are told.
    try t.expectSent("");
    // A click selects nothing, and ends what was. What was copied stays.
    t.drag(3, 0, 3, 0);
    try expect(t.win.view.selection == null and t.copies() == null);
    try testing.expectEqualStrings("end", t.win.view.copied.items);
    try t.whole();
}

test "copy: a line that goes on in the next is one; wide and hidden characters" {
    var t: T = undefined;
    try t.init(10, 6);
    defer t.deinit();
    t.win.view.feed("0123456789abcdef\r\n\u{65e5}\u{672c} x\r\n\u{e9}\x1b[8msecret\x1b[0m!\r\n");
    t.drag(0, 0, 10, 1);
    try testing.expectEqualStrings("0123456789abcdef", t.copies().?);
    t.drag(0, 2, 10, 2);
    try testing.expectEqualStrings("\u{65e5}\u{672c} x", t.copies().?);
    t.drag(0, 3, 10, 3);
    try testing.expectEqualStrings("\u{e9}      !", t.copies().?);
}

test "copy: a double click takes the word" {
    var t: T = undefined;
    try t.init(40, 4);
    defer t.deinit();
    t.win.view.feed("see /usr/lib/a-b_1.txt, (or not)\r\n");
    const Case = struct { f32, ?[]const u8 };
    for ([_]Case{ .{ 8, "/usr/lib/a-b_1.txt" }, .{ 4, "/usr/lib/a-b_1.txt" }, .{ 21, "/usr/lib/a-b_1.txt" }, .{ 0, "see" }, .{ 25, "or" }, .{ 24, null }, .{ 3, null } }) |c| {
        t.win.view.clicked.ms = 0;
        t.drag(c[0], 0, c[0], 0);
        t.drag(c[0], 0, c[0], 0);
        const got = t.copies();
        if (c[1]) |want| try testing.expectEqualStrings(want, got.?) else try expect(got == null);
    }
    // Two clicks that are not one: elsewhere, or later.
    t.drag(0, 0, 0, 0);
    t.drag(5, 0, 5, 0);
    try expect(t.copies() == null);
    t.win.view.clicked.ms -= 401;
    t.drag(5, 0, 5, 0);
    try expect(t.copies() == null);
}

test "copy: it stays with its text as that scrolls, into the history, and goes when the text does" {
    var t: T = undefined;
    try t.init(20, 5);
    defer t.deinit();
    const v = &t.win.view;
    v.feed("one\r\ntwo\r\nthree\r\n");
    t.drag(0, 0, 3, 1);
    var b: [32]u8 = undefined;
    for (0..30) |i| {
        v.feed(try std.fmt.bufPrint(&b, "more {d}\r\n", .{i}));
        try testing.expectEqualStrings("one\ntwo", t.copies().?);
        try t.whole();
    }
    // From the history itself, the view scrolled back.
    v.scroll(1000);
    t.drag(0, 2, 5, 2);
    try testing.expectEqualStrings("three", t.copies().?);
    // Written over: nothing is selected, so nothing that was not seen can be copied.
    v.scroll(-1000);
    v.feed("\x1b[2;1Hharmless\x1b[4;1H");
    t.drag(0, 1, 8, 1);
    try testing.expectEqualStrings("harmless", t.copies().?);
    v.feed("\x1b[2;1Hrm -rf /\x1b[4;1H");
    try expect(v.selection == null and t.copies() == null);
    try t.whole();
    // So do another screen, another size and an emptied one.
    for ([_][]const u8{ "\x1b[?1049h", "\x1b[?1049l", "\x1b[2J" }) |s| {
        v.feed("\x1b[Hword");
        t.drag(0, 0, 4, 0);
        try expect(v.selection != null);
        v.feed(s);
        try expect(v.selection == null);
    }
    v.feed("\x1b[Hword");
    t.drag(0, 0, 4, 0);
    const z = tu.view.sizeFor(30, 5);
    t.win.ui.resize(z.w, z.h);
    try expect(v.selection == null);
}

test "copy: a program that asked for the mouse has it, but for Shift; pulling past the edge scrolls" {
    var t: T = undefined;
    try t.init(20, 5);
    defer t.deinit();
    const v = &t.win.view;
    v.feed("\x1b[?1000h\x1b[?1006hhello");
    t.drag(0, 0, 5, 0);
    try expect(v.selection == null);
    try t.expectSent("\x1b[<0;1;1M\x1b[<0;6;1m");
    t.button(0, 0, true, .{ .shift = true });
    t.move(5, 0);
    t.button(5, 0, false, .{});
    try testing.expectEqualStrings("hello", t.copies().?);
    try t.expectSent("");
    v.feed("\x1b[?1000l\r\n");
    for (0..9) |_| v.feed("line\r\n");
    t.button(4, 3, true, .{});
    for (0..20) |_| t.win.ui.dispatch(.{ .motion = .{ .x = 6, .y = -30 } });
    t.win.ui.dispatch(.{ .button = .{ .x = 6, .y = -30, .pressed = false } });
    try testing.expectEqualStrings("hello\nline\nline\nline\nline\nline\nline\nline\nline\nline", t.copies().?);
    try t.whole();
}

/// The text a program that reads pastes gets, and what else it gets.
fn readPaste(bytes: []const u8, out: *std.ArrayList(u8)) !usize {
    var p: tui.Parser = .{};
    var others: usize = 0;
    for (bytes) |c| if (p.feed(c)) |e| switch (e) {
        .paste => |s| try out.appendSlice(testing.allocator, s),
        else => others += 1,
    };
    return others;
}

test "paste: only text, whatever is in it, and a program that can tell is told" {
    const nasty = "a\x1b[201~\x1b]0;t\x07b\x03\x04\x08\x7f\u{9b}31m\u{85}c\x00\xff\xc3d\te\r\nf\ng\rh\u{20ac}";
    const clean = "a[201~]0;tb31mcd\te\rf\rg\rh\u{20ac}";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try tu.paste.encode(&out, testing.allocator, nasty, false);
    try testing.expectEqualStrings(clean, out.items);
    out.clearRetainingCapacity();
    try tu.paste.encode(&out, testing.allocator, nasty, true);
    try testing.expectEqualStrings("\x1b[200~" ++ clean ++ "\x1b[201~", out.items);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), try readPaste(out.items, &got));
    try testing.expectEqualStrings(clean, got.items);
    // Any bytes at all: one paste, nothing beside it, and no control character but three.
    var prng = std.Random.DefaultPrng.init(3);
    for (0..3000) |i| {
        var b: [40]u8 = undefined;
        prng.random().bytes(&b);
        // Half of them of what makes trouble.
        if (i % 2 == 0) for (&b) |*c| {
            c.* = "\x1b[201~\x9b\xc2\n\r"[c.* % 11];
        };
        out.clearRetainingCapacity();
        got.clearRetainingCapacity();
        try tu.paste.encode(&out, testing.allocator, &b, true);
        try testing.expectEqual(@as(usize, 0), try readPaste(out.items, &got));
        try expect(std.unicode.utf8ValidateSlice(got.items));
        for (got.items) |c| try expect((c >= 0x20 and c != 0x7f) or c == '\r' or c == '\t');
        try testing.expectEqualStrings(out.items[6 .. out.items.len - 6], got.items);
    }
}

test "paste: the keys ask for it, and the program is sent nothing until it comes" {
    var t: T = undefined;
    try t.init(20, 5);
    defer t.deinit();
    const v = &t.win.view;
    t.chord('V');
    try expect(v.want_paste);
    v.want_paste = false;
    t.win.ui.dispatch(.{ .key = .{ .sym = 0xff63, .mods = .{ .shift = true } } });
    try expect(v.want_paste);
    v.want_paste = false;
    try t.expectSent("");
    // Ctrl+V and Ctrl+C are the program's, as ever.
    t.win.ui.dispatch(.{ .key = .{ .sym = 'v', .mods = .{ .ctrl = true }, .text = "\x16" } });
    t.win.ui.dispatch(.{ .key = .{ .sym = 'c', .mods = .{ .ctrl = true }, .text = "\x03" } });
    try expect(!v.want_paste and !v.did_copy);
    try t.expectSent("\x16\x03");
    t.win.pasted("text");
    try t.expectSent("text");
    t.win.pasted("");
    try t.expectSent("");
    // Too long: none of it, rather than a part.
    const long = try testing.allocator.alloc(u8, tu.view.paste_limit + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    t.win.pasted(long);
    try t.expectSent("");
    t.win.pasted(long[1..]);
    try testing.expectEqual(tu.view.paste_limit, v.out.items.len);
}

test "paste: several lines into a shell are asked about, with no as the answer to Enter" {
    var t: T = undefined;
    try t.init(80, 24);
    defer t.deinit();
    const v = &t.win.view;
    const key = struct {
        fn f(q: *T, s: u32) void {
            q.win.ui.dispatch(.{ .key = .{ .sym = s, .text = if (s == 0xff0d) "\r" else "" } });
        }
    }.f;
    for ([_][]const u8{ "ls\n", "a\r\nb", "a\rb\n" }) |text| {
        t.win.pasted(text);
        try expect(t.win.ui.isOpen(t.win.ask_paste.widget()));
        // Another meanwhile does not take its place.
        t.win.pasted("other");
        key(&t, 0xff0d);
        try expect(!t.win.ui.isOpen(t.win.ask_paste.widget()) and t.win.held.len == 0);
        try t.expectSent("");
    }
    t.win.pasted("ls\nps\n");
    try expect(std.mem.indexOf(u8, t.win.ask_paste.message, " 2 line breaks") != null);
    key(&t, 0xff09);
    key(&t, 0xff0d);
    try t.expectSent("ls\rps\r");
    // A program that is told where a paste ends, and one with a screen of its own, are not asked for.
    v.feed("\x1b[?2004h");
    t.win.pasted("a\nb");
    try t.expectSent("\x1b[200~a\rb\x1b[201~");
    v.feed("\x1b[?2004l\x1b[?1049h");
    t.win.pasted("a\nb");
    try t.expectSent("a\rb");
}
