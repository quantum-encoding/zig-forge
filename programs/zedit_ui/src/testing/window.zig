//! The window: what it asks before anything is lost, and what happens by each answer.

const std = @import("std");
const zui = @import("zui");
const e = @import("zedit_ui");
const Desk = @import("desk.zig").Desk;
const desk = @import("desk.zig");
const sym = zui.event.sym;
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const eq = testing.expectEqualStrings;
const gpa = testing.allocator;

const path = desk.home ++ "/a.txt";

fn opened(d: *Desk, text: []const u8) !void {
    try d.init(gpa);
    try d.put(path, text);
    d.win.open(path);
}

test "closing: nothing to ask about, or Save, Don't save and Cancel" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    d.typed("x");
    d.press(sym.backspace);
    d.close();
    // Other bytes were there in between, and the same are now.
    try d.answer("Cancel");
    d.ctrl('z');
    d.ctrl('z');
    d.close();
    try expect(d.win.quit);
    d.win.quit = false;

    d.typed("x");
    d.ctrl('w');
    try expect(d.asks("Save before closing?") and !d.win.quit);
    d.press(sym.escape);
    try expect(!d.win.quit);
    try eq("xone\n", d.text());
    d.close();
    d.press(sym.@"return"); // Save is what Enter does
    try expect(d.win.quit);
    try eq("xone\n", d.fs.content(path).?);
    d.win.quit = false;
    d.typed("y");
    d.wait(6000);
    try expect(d.left().len == 1);
    d.close();
    try d.answer("Don't save");
    try expect(d.win.quit);
    try eq("xone\n", d.fs.content(path).?);
    // It was not wanted: it is not offered again.
    try equal(0, d.left().len);
}

test "closing with Save when it cannot be saved keeps the window" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    d.typed("x");
    d.close();
    d.fs.fail_at = d.fs.ops;
    d.fs.fail_on = true;
    d.fs.fail_with = error.NoSpace;
    try d.answer("Save");
    try expect(d.asks("Not saved") and !d.win.quit);
    try expect(std.mem.indexOf(u8, d.win.dialog.message, "The disk is full.") != null);
    d.press(sym.@"return");
    try expect(!d.win.quit);
    try eq("one\n", d.fs.content(path).?);
    try eq("Not saved", d.win.state.text);
    d.fs.fail_at = null;
    d.ctrl('s');
    try eq("xone\n", d.fs.content(path).?);
    try expect(!d.win.quit);
    try eq("Saved", d.win.state.text);
}

test "a new text asks where it goes, and asks before it takes the place of another" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    try d.put(path, "old\n");
    d.typed("new\n");
    d.ctrl('s');
    try eq(desk.home ++ "/.txt", d.win.field.text());
    try equal(0, d.win.field.scroll);
    d.press(sym.@"return");
    try expect(d.asks("That name will not do"));
    d.press(sym.@"return");
    d.typed("a");
    d.press(sym.@"return");
    try expect(d.asks("Replace the file?"));
    d.press(sym.@"return"); // Enter replaces nothing
    try eq("old\n", d.fs.content(path).?);
    try expect(d.win.file.path == null and d.win.file.unsaved());
    d.ctrl('s');
    d.typed("b");
    d.press(sym.@"return");
    try eq("new\n", d.fs.content(desk.home ++ "/b.txt").?);
    try eq("b.txt", d.win.newTitle().?);
    try equal(null, d.win.newTitle());
    // From there on it is that file.
    d.typed("x");
    try eq("b.txt (not saved)", d.win.newTitle().?);
    d.ctrl('s');
    try eq("new\nx", d.fs.content(desk.home ++ "/b.txt").?);
    d.ctrlShift('S');
    d.ctrl('a');
    d.typed("~/a.txt");
    d.press(sym.@"return");
    try d.answer("Replace");
    try eq("new\nx", d.fs.content(path).?);
    d.ctrlShift('S');
    d.press(sym.escape);
    d.typed("y");
    try eq("new\nxy", d.text());
}

test "closing a new text with Save goes on once it has a name" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    d.typed("x");
    d.close();
    d.press(sym.@"return");
    d.press(sym.escape);
    d.ctrl('s');
    d.typed("a");
    d.press(sym.@"return");
    try expect(!d.win.quit); // given up, it does not close by a later saving
    d.typed("y");
    d.win.file.deinit();
    try d.win.file.init(gpa, d.win.file.env);
    d.win.area.reset();
    d.typed("z");
    d.close();
    d.press(sym.@"return");
    d.typed("b");
    d.press(sym.@"return");
    try expect(d.win.quit);
    try eq("z", d.fs.content(desk.home ++ "/b.txt").?);
}

test "asked to close, it says whether the user has still to answer, or keeps it" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const state = d.win.options().close_state.?;
    d.typed("x");
    // A menu is no answer: it goes, and the question comes.
    d.press(0xff67);
    d.close();
    try expect(d.asks("Save before closing?"));
    try equal(.asking, state(&d.win));
    try d.answer("Cancel");
    try equal(.kept, state(&d.win));
    // To be saved first it needs a name.
    d.close();
    try d.answer("Save");
    try expect(d.win.asks_for == .place);
    try equal(.asking, state(&d.win));
    d.press(sym.escape);
    try equal(.kept, state(&d.win));
    d.close();
    try d.answer("Save");
    d.typed("a");
    d.fs.fail_at = d.fs.ops;
    d.fs.fail_on = true;
    d.press(sym.@"return");
    try expect(d.asks("Not saved"));
    try equal(.asking, state(&d.win));
    d.press(sym.@"return");
    try equal(.kept, state(&d.win));
    d.close();
    try d.answer("Don't save");
    try equal(.going, state(&d.win));
}

test "changed by somebody else: asked at saving; mine, theirs or neither" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    d.typed("x");
    try d.rewrite(path, "theirs\n");
    try eq("Not saved", d.win.state.text);
    d.focus(false);
    d.focus(true);
    try eq("Changed on the disk", d.win.state.text);
    d.ctrl('s');
    try expect(d.asks("Changed by somebody else"));
    d.press(sym.@"return"); // Cancel
    try eq("theirs\n", d.fs.content(path).?);
    try eq("xone\n", d.text());
    d.ctrl('s');
    try d.answer("Load theirs");
    try eq("theirs\n", d.text());
    try expect(!d.win.file.unsaved());
    d.ctrl('z');
    try eq("xone\n", d.text());
    try expect(d.win.file.unsaved());
    try d.rewrite(path, "again\n");
    d.ctrl('s');
    try d.answer("Keep mine");
    try eq("xone\n", d.fs.content(path).?);
    try eq("Saved", d.win.state.text);
    // One that is gone is written again.
    try expect(d.fs.names.orderedRemove(path));
    d.typed("y");
    d.focus(true);
    try eq("Gone from the disk", d.win.state.text);
    d.ctrl('s');
    try eq("xyone\n", d.fs.content(path) orelse "");
}

test "after a crash unsaved text is offered: by the file, and by an empty window" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    d.typed("x");
    d.wait(6000);
    try equal(1, d.left().len);
    try d.die(gpa);
    d.win.open(path);
    try expect(d.asks("Restore unsaved text?"));
    try eq("one\n", d.text());
    d.press(sym.escape); // later
    try eq("one\n", d.text());
    try d.die(gpa);
    try d.win.openLeft(d.left());
    try eq(path, d.win.file.path.?);
    d.press(sym.@"return");
    try eq("xone\n", d.text());
    try eq("Not saved", d.win.state.text);
    try eq("one\n", d.fs.content(path).?);
    d.ctrl('s');
    try eq("xone\n", d.fs.content(path).?);
    try equal(0, d.left().len);

    // One that had no name, twice.
    try d.die(gpa);
    d.typed("no name");
    d.wait(6000);
    try d.die(gpa);
    try d.win.openLeft(d.left());
    try d.answer("Throw away");
    try eq("", d.text());
    try equal(0, d.left().len);
    d.typed("told to end");
    d.win.stopping();
    try d.die(gpa);
    try d.win.openLeft(d.left());
    try d.answer("Restore");
    try eq("told to end", d.text());
    // Nothing is left: an empty text.
    try d.die(gpa);
    for (d.left()) |l| try expect(d.fs.names.orderedRemove(try std.fmt.allocPrint(d.arena.allocator(), "{s}/{s}", .{ desk.state, l })));
    try d.win.openLeft(d.left());
    try expect(!d.win.ui.isOpen(d.win.dialog.widget()));
}

test "what another window is changing is said, and not offered" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    d.typed("x");
    d.wait(6000);
    var other: e.Window = undefined;
    try other.init(gpa, d.win.host, d.win.file.env, desk.home);
    defer other.deinit();
    other.ui.resize(720, 520);
    other.open(path);
    try expect(!other.ui.isOpen(other.dialog.widget()));
    try eq("This file is being changed in another window, too.", other.status.text);
}

test "how long unsaved text waits: a second of quiet, five at the most; nothing waits in an idle window" {
    var d: Desk = undefined;
    try opened(&d, "one\n");
    defer d.deinit();
    try equal(null, d.win.wait(d.ms));
    d.typed("x");
    d.wait(900);
    try equal(0, d.left().len);
    d.wait(200);
    try equal(1, d.left().len);
    try equal(null, d.win.wait(d.ms));
    const size = d.win.file.journal.size;
    for (0..12) |_| {
        d.typed("y");
        d.wait(500);
    }
    try expect(d.win.file.journal.size > size);
    // A folder that cannot be written to is said, and tried again.
    d.fs.fail_at = d.fs.ops;
    d.fs.fail_on = true;
    d.fs.fail_with = error.NoSpace;
    d.typed("z");
    d.wait(1500);
    try eq("What is unsaved cannot be kept. The disk is full.", d.win.status.text);
    d.fs.fail_at = null;
    d.wait(1500);
    try expect(d.win.file.journal.failure == null);
}

test "a file one may not write to is read only, in so many words, and can be saved as another" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    try d.put(path, "one\n");
    d.fs.fail_at = d.fs.ops;
    d.fs.fail_with = error.AccessDenied;
    d.win.open(path);
    try eq("Read only", d.win.state.text);
    d.typed("x");
    d.press(sym.@"return");
    d.press(sym.tab);
    d.press(sym.delete);
    d.win.pasted("x");
    d.ctrl('a');
    d.ctrl('x');
    d.ctrl('z');
    try eq("one\n", d.text());
    try expect(std.mem.startsWith(u8, d.win.status.text, "You may not write to this file."));
    try testing.expectError(error.NotOffered, d.choose("Save"));
    d.press(sym.escape);
    d.ctrl('s');
    d.ctrl('a');
    d.typed("b.txt");
    d.press(sym.@"return");
    try eq("one\n", d.fs.content(desk.home ++ "/b.txt").?);
    d.ctrl(sym.home);
    d.typed("x");
    try eq("xone\n", d.text());
    d.close();
    try expect(d.asks("Save before closing?"));
}

test "finding: as it is typed, on, back and round; in any case of the letters" {
    var d: Desk = undefined;
    try opened(&d, "one Two\ntwo one\n\u{c9}t\u{e9} TWO\n");
    defer d.deinit();
    d.ctrl('f');
    d.typed("two");
    try eq("Two", d.picked());
    d.press(sym.@"return");
    try equal(8, d.win.area.sel.from());
    d.key(0xffc0, .{}, "");
    try eq("TWO", d.picked());
    d.press(sym.@"return");
    try eq("Two", d.picked());
    try eq("From the beginning again.", d.win.status.text);
    d.key(sym.@"return", .{ .shift = true }, "");
    try eq("TWO", d.picked());
    d.typed("x");
    try eq("Not found.", d.win.status.text);
    d.press(sym.backspace);
    d.ctrl('a');
    d.typed("\u{e9}t\u{c9}");
    try eq("\u{c9}t\u{e9}", d.picked());
    try eq("one Two\ntwo one\n\u{c9}t\u{e9} TWO\n", d.text());
    d.press(sym.escape);
    try expect(!d.win.find_open and d.win.area.node.focused);
    d.typed("z");
    try eq("one Two\ntwo one\nz TWO\n", d.text());
    // The buttons, and a pasted word of several lines.
    d.on(&d.win.find_button.node);
    d.win.query.setText("");
    d.win.pasted("one\nand more");
    try eq("one", d.win.query.text());
    d.on(&d.win.next.node);
    try equal(12, d.win.area.sel.from());
    d.on(&d.win.previous.node);
    try equal(0, d.win.area.sel.from());
}

test "replacing: one by one, all as one step, as it is typed, and not in what is read only" {
    var d: Desk = undefined;
    try opened(&d, "one Two\ntwo two\n");
    defer d.deinit();
    d.ctrl('r');
    d.typed("two");
    d.press(sym.tab);
    d.press(sym.tab);
    d.press(sym.tab);
    d.typed("$1\\&");
    try eq("$1\\&", d.win.with.text());
    d.press(sym.@"return");
    try eq("one $1\\&\ntwo two\n", d.text());
    try eq("two", d.picked());
    // What was selected by hand is not what was found.
    d.press(sym.escape);
    d.ctrl(sym.home);
    d.shift(sym.right);
    d.ctrl('r');
    d.win.query.setText("two");
    d.on(&d.win.one.node);
    try eq("one $1\\&\ntwo two\n", d.text());
    try eq("two", d.picked());
    d.on(&d.win.every.node);
    d.wait(100);
    try eq("one $1\\&\n$1\\& $1\\&\n", d.text());
    try eq("2 replaced.", d.win.status.text);
    d.ctrl('a'); // of the field that has the keys, or the text
    d.press(sym.escape);
    d.ctrl('z');
    try eq("one $1\\&\ntwo two\n", d.text());
    d.ctrl('z');
    try eq("one Two\ntwo two\n", d.text());
    try expect(!d.win.file.unsaved());
    d.ctrl('r');
    d.win.query.setText("three");
    d.on(&d.win.every.node);
    try eq("Not found.", d.win.status.text);
    try expect(!d.win.file.unsaved());
    d.win.file.read_only = true;
    d.win.query.setText("two");
    d.on(&d.win.every.node);
    d.on(&d.win.one.node);
    try eq("one Two\ntwo two\n", d.text());
}

test "replacing in a large text can be stopped, and leaves it as it was; nor does it grow past the limit" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const big = try d.arena.allocator().alloc(u8, 12 << 20);
    @memset(big[0 .. big.len / 2], 'x');
    @memset(big[big.len / 2 ..], 'q');
    for (0..big.len / 256) |i| big[i * 256] = 'y';
    try d.put(path, big);
    d.win.open(path);
    d.ctrl('r');
    d.win.query.setText("y");
    d.win.with.setText("z");
    var partly = false;
    for (0..40) |steps| {
        d.on(&d.win.every.node);
        for (0..steps) |_| if (d.win.replacer != null) d.win.tick(d.ms);
        const done = d.win.replacer == null;
        if (!done and d.win.file.unsaved()) partly = true;
        d.press(sym.escape);
        if (done) break;
        try expect(!d.win.file.unsaved());
        try expect(std.mem.eql(u8, big, d.text()));
        try expect(d.win.find_open);
    } else return error.NeverDone;
    try expect(partly and d.win.file.unsaved());
    d.ctrl('z');
    try expect(std.mem.eql(u8, big, d.text()));
    // Too much by itself, and only with what stays.
    var long: [4000]u8 = undefined;
    @memset(&long, 'w');
    for ([_]usize{ 4000, 165 }) |n| {
        d.ctrl('r');
        d.win.query.setText("xxxxxxxxxxxxxxxx");
        d.win.with.setText(long[0..n]);
        d.on(&d.win.every.node);
        d.wait(1000);
        try expect(std.mem.eql(u8, big, d.text()));
        try expect(std.mem.startsWith(u8, d.win.status.text, "The text would be too large"));
        try expect(!d.win.file.unsaved());
        d.press(sym.escape);
    }
    for ([_]usize{ 1, 100, 4000 }) |with| try expect(e.Window.replaceSlice(1, with) * with <= e.file.largest + with);
}

test "a long search goes by parts, and Esc ends it" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const big = try d.arena.allocator().alloc(u8, 12 << 20);
    @memset(big, 'x');
    big[big.len - 1] = 'y';
    try d.put(path, big);
    d.win.open(path);
    d.ctrl('f');
    d.typed("y");
    try eq("Searching\u{2026} Esc stops.", d.win.status.text);
    try equal(0, d.win.wait(d.ms));
    d.press(sym.escape);
    try equal(null, d.win.wait(d.ms));
    try expect(d.win.area.sel.isEmpty());
    // So does a change of the text, which the search goes through.
    d.press(sym.@"return");
    try equal(0, d.win.wait(d.ms));
    const at = d.cell(2, 2);
    d.click(at[0], at[1]);
    try equal(null, d.win.wait(d.ms));
    d.ctrl('f');
    d.press(sym.@"return");
    d.wait(100);
    try eq("y", d.picked());
}

test "going to a line, other windows, sizes, and the menus by keys" {
    var d: Desk = undefined;
    try opened(&d, "one\ntwo\nthree\n");
    defer d.deinit();
    d.ctrl('g');
    d.typed("3");
    d.press(sym.@"return");
    try eq("Line 3, character 1", d.win.status.text);
    d.ctrl('g');
    d.typed("9999");
    d.press(sym.@"return");
    try eq("Line 4, character 1", d.win.status.text);
    d.ctrl('g');
    d.typed("x");
    d.press(sym.@"return");
    d.press(sym.escape);
    d.ctrl('n');
    try equal(1, d.others);
    d.ctrl('+');
    d.ctrl('=');
    try equal(12, d.win.area.cellW());
    d.ctrl('-');
    d.ctrl('0');
    try equal(8, d.win.area.cellW());
    d.press(0xffc7); // F10
    try expect(d.win.menu.items.len == 10);
    d.press(sym.escape);
    // In the smallest window all of the menu is seen.
    const o = d.win.options();
    d.win.ui.resize(o.min_width, o.min_height);
    d.on(&d.win.actions.node);
    const menu = d.win.menu.node.bounds;
    try expect(menu.y >= 0 and menu.bottom() <= o.min_height);
    d.press(sym.escape);
    d.win.ui.resize(720, 520);
    d.press(0xff67);
    try expect(d.win.menu.items.len == 8);
    try d.choose("Select all");
    try eq("one\ntwo\nthree\n", d.picked());
    try d.choose("Show line numbers");
    try expect(d.win.area.numbers);
    try eq("one\ntwo\nthree\n", d.text());
}

test "how a text is shown is remembered for the next window; a damaged file is as none" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const a = &d.win.area;
    try expect(a.wrap and !a.numbers and a.size == 2);
    d.conf = "# mine\nother = 1\n";
    try d.choose("Show line numbers");
    try d.choose("Don't wrap");
    d.ctrl('+');
    d.ctrl('+');
    try eq("# mine\nother = 1\nwrap-lines = no\nline-numbers = yes\ntext-size = 5\n", d.conf);
    try d.die(gpa);
    try expect(!a.wrap and a.numbers and a.size == 4);
    d.ctrl('0');
    try expect(std.mem.endsWith(u8, d.conf, "text-size = 3\n"));
    for ([_][]const u8{ "wrap-lines = perhaps\nline-numbers =\ntext-size = 9\n", "text-size = 33", "text-size = 0\nwrap-lines\n", "\xff\x00=\n\n=\n" }) |text| {
        d.conf = text;
        try d.die(gpa);
        try expect(a.wrap and !a.numbers and a.size == 2);
    }
    d.conf_fails = true;
    d.ctrl('+');
    try equal(3, a.size);
    try expect(std.mem.startsWith(u8, d.win.status.text, "This choice cannot be remembered"));
}

test "a name with what does not show is shown spelled out, and kept as it is" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    const odd = desk.home ++ "/a\x1b[2J\u{202e}.txt";
    try d.put(odd, "one\n");
    d.win.open(odd);
    try eq(desk.home ++ "/a\\x1B[2J\\u{202E}.txt", d.win.name.text);
    try eq("a\\x1B[2J\\u{202E}.txt", d.win.newTitle().?);
    d.typed("x");
    d.ctrl('s');
    try eq("xone\n", d.fs.content(odd).?);
    // Saved under its own name, that is read back as it was spelled.
    d.typed("y");
    d.ctrlShift('S');
    d.press(sym.@"return");
    try eq("xyone\n", d.fs.content(odd).?);
}

test "a file that cannot be opened is told of, and the window closes" {
    var d: Desk = undefined;
    try d.init(gpa);
    defer d.deinit();
    d.win.open(desk.home);
    try expect(d.asks("This file cannot be opened"));
    d.press(sym.@"return");
    try expect(d.win.quit);
}
