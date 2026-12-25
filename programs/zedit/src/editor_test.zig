//! The editor driven by events, without a terminal: what the file ends up holding and what the
//! screen shows. `tools/e2e.py` does the same through a real terminal.

const std = @import("std");
const tui = @import("zig_tui");
const core = @import("core.zig");
const memfs = @import("memfs.zig");
const editor = @import("editor.zig");
const view = @import("view.zig");

const testing = std.testing;
const Editor = editor.Editor;
const MemFs = memfs.MemFs;

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    mem: MemFs,
    e: Editor,
    buf: tui.Buffer,
    parser: tui.Parser = .{},
    renderer: tui.Renderer,
    cursor: ?tui.Position = null,
    now: u64 = 1000,

    fn init(r: *Rig, w: u16, h: u16) !void {
        r.* = .{ .arena = .init(testing.allocator), .mem = undefined, .e = undefined, .buf = undefined, .renderer = .init(testing.allocator) };
        r.mem = .{ .a = r.arena.allocator() };
        _ = try r.mem.put("/w", .{ .kind = .dir });
        r.e = Editor.init(testing.allocator, .{ .fs = r.mem.fs(), .state_dir = "/state", .cwd = "/w", .seed = 5, .line_numbers = false });
        r.buf = try tui.Buffer.init(testing.allocator, w, h);
        r.e.size = r.buf.size();
    }

    fn deinit(r: *Rig) void {
        r.e.deinit();
        r.buf.deinit();
        r.renderer.deinit();
        r.arena.deinit();
    }

    fn open(r: *Rig, name: []const u8, bytes: []const u8) !void {
        const path = try std.fmt.allocPrint(r.arena.allocator(), "/w/{s}", .{name});
        _ = try r.mem.put(path, .{ .data = bytes });
        try r.e.openFile(name);
        try r.settle();
    }

    fn settle(r: *Rig) !void {
        while (r.e.busy()) try r.e.work();
        if (r.e.tabs.items.len == 0) return;
        r.cursor = try r.e.draw(&r.buf);
        // Drawing may find that the colours here are not worked out yet.
        while (r.e.busy()) {
            try r.e.work();
            r.cursor = try r.e.draw(&r.buf);
        }
        // Whatever is drawn must be fit to send.
        const bytes = try r.renderer.frame(&r.buf);
        for (bytes) |b| try testing.expect(b >= 0x20 and b != 0x7F or b == 0x1B or b == '\r');
        try testing.expect(r.buf.pairsAreWhole());
    }

    /// Bytes as a terminal sends them.
    fn keys(r: *Rig, bytes: []const u8) !void {
        for (bytes) |b| if (r.parser.feed(b)) |ev| try r.send(ev);
        if (r.parser.pending()) if (r.parser.timeout()) |ev| try r.send(ev);
    }

    fn send(r: *Rig, ev: tui.Event) !void {
        r.now += 10;
        try r.e.handle(ev, r.now);
        try r.settle();
    }

    fn text(r: *Rig) ![]const u8 {
        const d = &r.e.tab().doc;
        return d.text.dupeRange(r.arena.allocator(), 0, d.len());
    }

    fn row(r: *Rig, y: u16) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        const a = r.arena.allocator();
        for (0..r.buf.width) |x| {
            const c = r.buf.get(@intCast(x), y).?;
            if (c.wide == .wide_spacer) continue;
            var b: [4]u8 = undefined;
            try out.appendSlice(a, core.utf8.encode(c.char, &b));
            for (c.markSlice()) |m| try out.appendSlice(a, core.utf8.encode(m, &b));
        }
        return std.mem.trimEnd(u8, out.items, " ");
    }

    fn expectText(r: *Rig, want: []const u8) !void {
        try testing.expectEqualStrings(want, try r.text());
    }

    fn expectRow(r: *Rig, y: u16, want: []const u8) !void {
        try testing.expectEqualStrings(want, try r.row(y));
    }

    fn message(r: *Rig, part: []const u8) !void {
        const last = try r.row(r.buf.height - 1);
        if (std.mem.indexOf(u8, last, part) == null) {
            std.debug.print("message is \"{s}\", wanted \"{s}\"\n", .{ last, part });
            return error.WrongMessage;
        }
    }
};

const ctrl = struct {
    const q = "\x11";
    const s = "\x13";
    const z = "\x1a";
    const y = "\x19";
    const f = "\x06";
    const r = "\x12";
    const g = "\x07";
    const c = "\x03";
    const x = "\x18";
    const v = "\x16";
    const a = "\x01";
    const k = "\x0b";
    const w = "\x17";
    const n = "\x0e";
    const o = "\x0f";
};
const left = "\x1b[D";
const right = "\x1b[C";
const up = "\x1b[A";
const down = "\x1b[B";
const home = "\x1b[H";
const end = "\x1b[F";
const shift_right = "\x1b[1;2C";
const shift_down = "\x1b[1;2B";
const esc = "\x1b";

test "type, move, erase, undo, save: the file holds exactly that" {
    var r: Rig = undefined;
    try r.init(40, 8);
    defer r.deinit();
    try r.open("a.txt", "one\ntwo");
    try r.keys("X" ++ end ++ "!" ++ down ++ down ++ "\r  y");
    try r.expectText("Xone!\ntwo\n  y");
    try r.keys("\rz");
    try r.expectText("Xone!\ntwo\n  y\n  z");
    try r.keys(ctrl.z ++ ctrl.z ++ ctrl.y);
    try r.expectText("Xone!\ntwo\n  y\n  ");
    try r.keys("\x7f\x7f\x7f" ++ ctrl.s);
    try testing.expectEqualStrings("Xone!\ntwo\n  y", r.mem.content("/w/a.txt").?);
    try r.message("Saved 3 lines");
    try r.keys(ctrl.q);
    try testing.expect(r.e.quit);
    // No journal, nothing beside the file.
    try testing.expectEqual(@as(usize, 2), r.mem.names.count());
}

test "clusters are moved over and erased whole" {
    var r: Rig = undefined;
    try r.init(40, 6);
    defer r.deinit();
    try r.open("a", "e\u{301}\u{1F469}\u{200D}\u{1F680}\u{1F1EC}\u{1F1E7}\xFFz");
    try r.keys(right ++ "|" ++ right ++ "|" ++ right ++ "|" ++ right ++ "|");
    try r.expectText("e\u{301}|\u{1F469}\u{200D}\u{1F680}|\u{1F1EC}\u{1F1E7}|\xFF|z");
    try r.keys("\x7f\x7f\x7f\x7f\x7f\x7f");
    try r.expectText("e\u{301}|z");
}

test "nothing in a file or its name reaches the screen as a control" {
    var r: Rig = undefined;
    try r.init(76, 12);
    defer r.deinit();
    const nasty = "a\x1b[31mb\x07\x00\x7f\n\u{9B}31m\u{202E}abc\u{FEFF}\u{2028}\n\xC3(\xF0\x9F\n\u{1F44D}\u{1F3FD}.\u{1F1EC}\u{1F1E7}.x\u{200D}y\u{AD}\n\u{301}a\u{E0041}\r.\r\n\t|";
    try r.open("n\x1b]0;x\x07\u{202E}.txt", nasty);
    try r.expectRow(0, "a^[[31mb^G^@^?");
    try r.expectRow(1, "<9B>31m<202E>abc<FEFF><2028>");
    try r.expectRow(2, "\u{FFFD}(\u{FFFD}\u{FFFD}");
    try r.expectRow(3, "\u{1F44D}+.GB.xy-");
    try r.expectRow(4, "\u{25CC}\u{301}a<E0041>^M.^M");
    try r.expectRow(5, "        |");
    try testing.expect(std.mem.indexOf(u8, try r.row(10), "n\\x1B]0;x\\x07<202E>.txt") != null);
    // And it is all still there.
    try r.keys("k" ++ ctrl.z);
    try r.expectText(nasty);
    // Every byte value, every C1 control, on their own and combined.
    var all: [256 * 3]u8 = undefined;
    for (0..256) |i| all[i * 3 ..][0..3].* = .{ @intCast(i), @intCast(255 - i), '\n' };
    try r.open("all", &all);
    for (0..40) |_| try r.keys("\x1b[6~");
}

test "CRLF files stay CRLF; a line that differs is marked" {
    var r: Rig = undefined;
    try r.init(40, 9);
    defer r.deinit();
    try r.open("dos", "a\r\nb\nc\r\n");
    try r.expectRow(0, "a");
    try r.expectRow(1, "b$");
    try r.keys(end ++ "\rnew");
    // Pasted text comes with whatever the terminal sends: CR, LF or both.
    try r.keys("\x1b[200~1\r2\n3\r\n4\x1b[201~");
    try r.expectText("a\r\nnew1\r\n2\r\n3\r\n4\r\nb\nc\r\n");
    try r.keys(ctrl.z);
    try r.expectText("a\r\nnew\r\nb\nc\r\n");
    // Backspace at the start of a line takes the whole ending.
    try r.keys(home ++ "\x7f");
    try r.expectText("anew\r\nb\nc\r\n");
}

test "a long paste is one undo step, its pieces and split CRLFs joined" {
    var r: Rig = undefined;
    try r.init(40, 9);
    defer r.deinit();
    try r.open("p", "");
    var big: std.ArrayListUnmanaged(u8) = .empty;
    const a = r.arena.allocator();
    try big.appendSlice(a, "\x1b[200~");
    for (0..3000) |i| try big.print(a, "line {d}\r\n", .{i});
    try big.appendSlice(a, "\x1b[201~");
    try r.keys(big.items);
    try testing.expectEqual(@as(u64, 3001), r.e.tab().doc.text.lineCount());
    try testing.expect(std.mem.indexOfScalar(u8, try r.text(), '\r') == null);
    try r.keys(ctrl.z);
    try r.expectText("");
}

test "copy, cut, paste; the terminal's clipboard gets base64" {
    var r: Rig = undefined;
    try r.init(70, 9);
    defer r.deinit();
    try r.open("c", "hello world\nsecond\n");
    try r.keys(shift_right ++ shift_right ++ shift_right ++ shift_right ++ shift_right ++ ctrl.c);
    // printf hello | base64
    try testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", r.e.out.items);
    r.e.out.clearRetainingCapacity();
    try r.keys(end ++ ctrl.v);
    try r.expectText("hello worldhello\nsecond\n");
    try r.keys(ctrl.k ++ ctrl.v ++ ctrl.v);
    try r.expectText("hello worldhello\nhello worldhello\nsecond\n");
    try r.keys(ctrl.a ++ ctrl.x);
    try r.expectText("");
    try r.keys(ctrl.z);
    try r.expectText("hello worldhello\nhello worldhello\nsecond\n");
    // Alt+A selects without Shift.
    try r.keys("\x1b[1;5H" ++ "\x1ba" ++ down ++ ctrl.x);
    try r.expectText("hello worldhello\nsecond\n");
    // Too long for the terminal: kept here only.
    r.e.out.clearRetainingCapacity();
    try r.e.insert(try r.arena.allocator().dupe(u8, &@as([80_000]u8, @splat('x'))), .other);
    try r.keys(ctrl.a ++ ctrl.c);
    try testing.expectEqual(@as(usize, 0), r.e.out.items.len);
    try r.message("too long for the terminal");
    // Between files with other line endings.
    try r.open("c2", "q\r\n");
    r.e.clip.clearRetainingCapacity();
    try r.e.clip.appendSlice(testing.allocator, "1\n2\n");
    try r.keys(ctrl.v);
    try r.expectText("1\r\n2\r\nq\r\n");
}

test "find, find again both ways, regular expressions, ignoring case" {
    var r: Rig = undefined;
    try r.init(60, 9);
    defer r.deinit();
    try r.open("f", "foo a.b\nFoo axb\nfoo\n");
    try r.keys(ctrl.f ++ "foo\r");
    try testing.expectEqual(core.Selection{ .anchor = 0, .head = 3 }, r.e.tab().sel);
    try r.keys("\x1bn");
    try testing.expectEqual(@as(u64, 16), r.e.tab().sel.anchor);
    try r.keys("\x1bn");
    try testing.expectEqual(@as(u64, 0), r.e.tab().sel.anchor);
    try r.message("Went round");
    try r.keys("\x1bp");
    try testing.expectEqual(@as(u64, 16), r.e.tab().sel.anchor);
    // Alt+C: any case. The prompt offers what is selected.
    try r.keys(ctrl.f ++ "\x1bc\r\x1bn");
    try testing.expectEqual(@as(u64, 8), r.e.tab().sel.anchor);
    // Plain text: the dot is a dot.
    try r.keys("\x1b[1;5H" ++ ctrl.f ++ "\x15a.b\r");
    try testing.expectEqual(@as(u64, 4), r.e.tab().sel.anchor);
    try r.keys("\x1bn");
    try testing.expectEqual(@as(u64, 4), r.e.tab().sel.anchor);
    try r.keys(ctrl.f ++ "\x1br\x15a.b\r");
    try testing.expectEqual(@as(u64, 12), r.e.tab().sel.anchor);
    try r.keys(ctrl.f ++ "\x15nope\r");
    try r.message("Not found");
    // A bad pattern goes back to the prompt with the reason.
    try r.keys(ctrl.f ++ "\x15(a\r");
    try r.message("unmatched (");
    try r.message("Find (regex");
}

test "replace one by one, skip, then all; one undo each" {
    var r: Rig = undefined;
    try r.init(60, 9);
    defer r.deinit();
    try r.open("r", "a1 a2 a3 a4\n");
    try r.keys(ctrl.r ++ "\x1br" ++ "a([0-9])\r" ++ "<\\1>\r");
    try r.message("Replace this one?");
    try r.keys("y");
    try r.expectText("<1> a2 a3 a4\n");
    try r.keys("n");
    try r.keys("a");
    // "All" takes the skipped one too: it is every match in the text.
    try r.expectText("<1> <2> <3> <4>\n");
    try r.message("4 replaced");
    try r.keys(ctrl.z);
    try r.expectText("<1> a2 a3 a4\n");
    try r.keys(ctrl.z);
    try r.expectText("a1 a2 a3 a4\n");
    // Empty matches move on, and the end is the end.
    try r.keys("\x1b[1;5H" ++ ctrl.r ++ "\x15$\r" ++ "\x15;\r" ++ "yy");
    try r.expectText("a1 a2 a3 a4;\n;");
    try r.keys(ctrl.r ++ "\x15x\r\x15\\2\r");
    try r.message("no such group");
}

test "go to a line and column; the view follows; line numbers" {
    var r: Rig = undefined;
    try r.init(40, 12);
    defer r.deinit();
    var s: std.ArrayListUnmanaged(u8) = .empty;
    for (1..5001) |i| try s.print(r.arena.allocator(), "line {d}\n", .{i});
    try r.open("l", s.items);
    try r.keys(ctrl.g ++ "2500:6\r");
    r.e.env.line_numbers = true;
    try r.settle();
    const c = r.cursor.?;
    try testing.expect(std.mem.startsWith(u8, try r.row(c.y), "2500 line 2500"));
    try testing.expectEqual(@as(u16, 10), c.x);
    try r.keys(ctrl.g ++ "99999\r");
    try testing.expectEqual(@as(u64, 5000), r.e.tab().doc.text.lineOf(r.e.tab().sel.head));
    try r.keys("\x1b[5~\x1b[5~");
    try testing.expectEqual(@as(u64, 5000 - 18), r.e.tab().doc.text.lineOf(r.e.tab().sel.head));
    try r.keys(ctrl.g ++ "junk\r");
    try r.message("Not a line number");
}

test "up and down keep the column through short lines, tabs and wide characters" {
    var r: Rig = undefined;
    try r.init(60, 9);
    defer r.deinit();
    try r.open("c", "0123456789\nab\n\tx\n\u{65E5}\u{672C}\u{8A9E}\u{65E5}\u{672C}\u{8A9E}\n0123456789\n");
    try r.keys(right ++ right ++ right ++ right ++ right ++ right ++ right ++ right ++ right);
    var cols: [5]u16 = undefined;
    for (&cols) |*c| {
        c.* = r.cursor.?.x;
        try r.keys(down);
    }
    // Column 9 falls inside the fifth wide character, which starts at 8.
    try testing.expectEqualSlices(u16, &.{ 9, 2, 9, 8, 9 }, &cols);
}

test "a tab reaches to the next stop, wherever it begins" {
    var r: Rig = undefined;
    try r.init(40, 6);
    defer r.deinit();
    try r.open("t", "ab\tc\n\u{65E5}\td\n1234567\te\n");
    try r.expectRow(0, "ab      c");
    try r.expectRow(1, "\u{65E5}      d");
    try r.expectRow(2, "1234567 e");
    r.e.env.tab_width = 4;
    try r.settle();
    try r.expectRow(0, "ab  c");
    try r.expectRow(2, "1234567 e");
}

test "long lines scroll sideways; past 64 KiB they still show and edit at the cursor" {
    var r: Rig = undefined;
    try r.init(40, 6);
    defer r.deinit();
    const long = try r.arena.allocator().alloc(u8, 3_000_000);
    for (long, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    try r.open("long", long);
    try r.keys(ctrl.g ++ "1:201\r");
    try testing.expectEqual(@as(u21, long[200]), r.buf.get(r.cursor.?.x, 0).?.char);
    try testing.expectEqual(@as(u21, long[199]), r.buf.get(r.cursor.?.x - 1, 0).?.char);
    try r.keys(end ++ left ++ left ++ "\u{65E5}");
    try testing.expectEqual(@as(u21, 0x65E5), r.buf.get(r.cursor.?.x - 2, 0).?.char);
    try testing.expectEqual(@as(u21, long[long.len - 2]), r.buf.get(r.cursor.?.x, 0).?.char);
    // A click lands on the character under it.
    const x = r.cursor.?.x - 5;
    const want = r.buf.get(x, 0).?.char;
    try r.send(.{ .mouse = .{ .x = x, .y = 0, .button = .left, .kind = .press, .modifiers = .{} } });
    try testing.expectEqual(want, r.e.tab().doc.text.byteAt(r.e.tab().sel.head).?);
    try testing.expectEqual(x, r.cursor.?.x);
}

fn mouse(x: u16, y: u16, kind: tui.input.event.MouseEventKind) tui.Event {
    return .{ .mouse = .{ .x = x, .y = y, .button = .left, .kind = kind, .modifiers = .{} } };
}

test "mouse: click, drag, double click, wheel, the row of texts" {
    var r: Rig = undefined;
    try r.init(40, 9);
    defer r.deinit();
    try r.open("m", "first line\nsecond line\n3\n4\n5\n6\n7\n8\n9\n10\n");
    try r.send(mouse(3, 1, .press));
    try testing.expectEqual(@as(u64, 14), r.e.tab().sel.head);
    try r.send(mouse(6, 1, .drag));
    try r.send(mouse(6, 1, .release));
    try testing.expectEqual(core.Selection{ .anchor = 14, .head = 17 }, r.e.tab().sel);
    try testing.expect(r.buf.get(3, 1).?.style.attrs.reverse and !r.buf.get(6, 1).?.style.attrs.reverse);
    r.now += 1000;
    try r.send(mouse(8, 0, .press));
    try r.send(mouse(8, 0, .release));
    try r.send(mouse(8, 0, .press));
    try testing.expectEqual(core.Selection{ .anchor = 6, .head = 10 }, r.e.tab().sel);
    try r.send(mouse(0, 0, .scroll_down));
    try r.expectRow(0, "4");
    // Past the end of the text: the last row.
    r.now += 1000;
    try r.send(mouse(30, 6, .press));
    try testing.expectEqual(@as(?tui.Position, .{ .x = 2, .y = 6 }), r.cursor);
    try r.open("other", "x");
    try testing.expectEqual(@as(usize, 1), r.e.active);
    try r.send(mouse(2, 0, .press));
    try testing.expectEqual(@as(usize, 0), r.e.active);
}

test "several texts: open twice is once, unsaved ones are asked about" {
    var r: Rig = undefined;
    try r.init(60, 9);
    defer r.deinit();
    try r.open("one", "1");
    try r.open("two", "2");
    try r.e.openFile("/w/one");
    try testing.expectEqual(@as(usize, 2), r.e.tabs.items.len);
    try testing.expectEqual(@as(usize, 0), r.e.active);
    try r.keys("a\x1b.b\x1b,");
    try r.expectText("a1");
    try r.keys(ctrl.q);
    try r.message("Save the changes first?");
    try r.keys("y");
    try testing.expectEqualStrings("a1", r.mem.content("/w/one").?);
    try r.message("Save the changes first?");
    try r.keys(esc);
    try testing.expect(!r.e.quit);
    try r.expectText("b2");
    try r.keys(ctrl.w ++ "n");
    try testing.expect(r.e.quit);
    try testing.expectEqualStrings("2", r.mem.content("/w/two").?);
}

test "save as, new files, names that cannot be opened" {
    var r: Rig = undefined;
    try r.init(70, 9);
    defer r.deinit();
    _ = try r.mem.put("/w/there", .{ .data = "keep" });
    _ = try r.mem.put("/w/dev", .{ .kind = .other });
    try r.e.newText();
    try r.settle();
    try r.keys("text" ++ ctrl.s ++ "there\r");
    try r.message("exists");
    try r.keys("n");
    try testing.expectEqualStrings("keep", r.mem.content("/w/there").?);
    try r.keys(ctrl.s ++ "fresh\r");
    try testing.expectEqualStrings("text", r.mem.content("/w/fresh").?);
    try testing.expectEqual(@as(u16, 0o644), r.mem.inodes.items[r.mem.names.get("/w/fresh").?].mode);
    try r.keys("!" ++ ctrl.s);
    try testing.expectEqualStrings("text!", r.mem.content("/w/fresh").?);
    try r.keys(ctrl.o ++ "/w\r");
    try r.message("it is a directory");
    try r.keys(ctrl.o ++ "dev\r");
    try r.message("not an ordinary file");
    try r.keys(ctrl.o ++ "no/such/dir\r");
    try r.message("directory does not exist");
    try testing.expectEqual(@as(usize, 1), r.e.tabs.items.len);
    // A file marked read-only is asked about.
    _ = try r.mem.put("/w/ro", .{ .data = "ro", .mode = 0o444 });
    try r.e.openFile("ro");
    try r.settle();
    try r.keys("x" ++ ctrl.s);
    try r.message("read-only");
    try r.keys("y");
    try testing.expectEqualStrings("xro", r.mem.content("/w/ro").?);
    try testing.expectEqual(@as(u16, 0o444), r.mem.inodes.items[r.mem.names.get("/w/ro").?].mode);
}

test "a file changed by another program: noticed, not overwritten unasked, reloaded undoably" {
    var r: Rig = undefined;
    try r.init(70, 9);
    defer r.deinit();
    try r.open("x", "mine\n");
    try r.keys("my ");
    const node = &r.mem.inodes.items[r.mem.names.get("/w/x").?];
    node.data = "theirs\n";
    node.mtime += 50;
    r.now += 3000;
    r.e.tick(r.now);
    try r.settle();
    try r.message("Changed on disk");
    try r.keys(ctrl.s);
    try r.message("Write over it?");
    try r.keys("n");
    try testing.expectEqualStrings("theirs\n", r.mem.content("/w/x").?);
    try r.keys("\x1b[15~");
    try r.expectText("theirs\n");
    try testing.expect(!r.e.tab().doc.modified());
    try r.keys(ctrl.z);
    try r.expectText("my mine\n");
    try r.keys(ctrl.s);
    try testing.expectEqualStrings("my mine\n", r.mem.content("/w/x").?);
}

test "after a crash the text is offered: used, deleted, or left for later" {
    for ([_][]const u8{ "y", "n", esc }) |answer| {
        var r: Rig = undefined;
        try r.init(80, 9);
        defer r.deinit();
        try r.open("x", "start\n");
        try r.keys("typed ");
        r.e.tick(r.now);
        r.now += 1500;
        r.e.tick(r.now);
        // The program is gone; its locks go with it.
        r.e.deinit();
        for (r.mem.inodes.items) |*n| n.lock = null;
        r.e = Editor.init(testing.allocator, .{ .fs = r.mem.fs(), .state_dir = "/state", .cwd = "/w", .seed = 6, .line_numbers = false });
        try r.e.openFile("x");
        try r.settle();
        try r.message("Unsaved text from a crash");
        try r.keys(answer);
        if (answer[0] == 'y') {
            try r.expectText("typed start\n");
            try testing.expect(r.e.tab().doc.modified());
            try r.keys(ctrl.s);
            try testing.expectEqualStrings("typed start\n", r.mem.content("/w/x").?);
        } else try r.expectText("start\n");
        const left_over = for (r.mem.names.keys()) |k| {
            if (std.mem.endsWith(u8, k, ".journal")) break true;
        } else false;
        try testing.expectEqual(answer[0] == esc[0], left_over);
    }
}

test "a text without a name survives a crash too" {
    var r: Rig = undefined;
    try r.init(80, 9);
    defer r.deinit();
    try r.e.newText();
    try r.settle();
    try r.keys("nameless");
    r.e.recordAll();
    const path = for (r.mem.names.keys()) |k| {
        if (std.mem.endsWith(u8, k, ".journal")) break k;
    } else return error.NoJournal;
    r.e.deinit();
    for (r.mem.inodes.items) |*n| n.lock = null;
    r.e = Editor.init(testing.allocator, .{ .fs = r.mem.fs(), .state_dir = "/state", .cwd = "/w", .seed = 6 });
    try r.e.newText();
    try testing.expect(try r.e.recoverUntitled(path["/state/".len..][0..32].*));
    try r.keys("y");
    try r.expectText("nameless");
}

test "out of memory anywhere in an action: nothing is lost and the editor goes on" {
    var fail: usize = 0;
    var failed: usize = 0;
    while (fail < 400) : (fail += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var mem: MemFs = .{ .a = arena.allocator() };
        _ = try mem.put("/w", .{ .kind = .dir });
        _ = try mem.put("/w/f", .{ .data = "alpha beta\ngamma\n" });
        var fa = testing.FailingAllocator.init(testing.allocator, .{});
        var e = Editor.init(fa.allocator(), .{ .fs = mem.fs(), .state_dir = "/state", .cwd = "/w", .seed = 5 });
        defer e.deinit();
        try e.openFile("f");
        while (e.busy()) try e.work();
        fa.fail_index = fa.alloc_index + fail;
        fa.resize_fail_index = fa.resize_index + fail;
        var p: tui.Parser = .{};
        var hit = false;
        // Type, find, replace all, cut, paste.
        for ("xy" ++ ctrl.r ++ "a\rAA\ra" ++ ctrl.a ++ ctrl.x ++ ctrl.v ++ ctrl.z) |b| {
            if (p.feed(b)) |ev| e.handle(ev, 1) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                hit = true;
                break;
            };
            if (e.busy()) e.work() catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                hit = true;
                break;
            };
        }
        fa.fail_index = std.math.maxInt(usize);
        fa.resize_fail_index = std.math.maxInt(usize);
        failed += @intFromBool(hit);
        // Undo everything: the file's text is there.
        while (e.busy()) e.work() catch {};
        while (try e.tab().doc.undo() != null) {}
        const t = try e.tab().doc.text.dupeRange(testing.allocator, 0, e.tab().doc.len());
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("alpha beta\ngamma\n", t);
        if (!hit and !fa.has_induced_failure) break;
    }
    try testing.expect(failed > 15);
}

fn shows(r: *Rig, x: u16, y: u16, colour: tui.Color) !void {
    const c = r.buf.get(x, y).?;
    if (!c.style.fg.eql(colour)) {
        std.debug.print("({}, {}) '{u}' is {any}, wanted {any}\n", .{ x, y, c.char, c.style.fg, colour });
        return error.WrongColour;
    }
}

test "colours: on screen, after edits above, and deep in a file" {
    var r: Rig = undefined;
    try r.init(60, 9);
    defer r.deinit();
    var s: std.ArrayListUnmanaged(u8) = .empty;
    const a = r.arena.allocator();
    try s.appendSlice(a, "int a;\n");
    for (0..30_000) |_| try s.appendSlice(a, "return 1;\n");
    try r.open("c.c", s.items);
    try shows(&r, 0, 0, tui.Color.cyan);
    try shows(&r, 0, 1, tui.Color.magenta);
    try shows(&r, 7, 1, tui.Color.yellow);
    try testing.expect(std.mem.indexOf(u8, try r.row(7), " C 1:1/") != null);
    // A comment opened at the top reaches everything below, however far.
    try r.keys("/*");
    try shows(&r, 0, 1, tui.Color.bright_black);
    try r.keys(ctrl.g ++ "25000\r");
    try shows(&r, 0, 3, tui.Color.bright_black);
    try r.keys(ctrl.z);
    try shows(&r, 0, 3, tui.Color.magenta);
    try r.keys("\x1b[1;5H");
    try shows(&r, 0, 1, tui.Color.magenta);
    // Saved under another name, it is another language.
    try r.keys("\x1bs\x15/w/t.md\r");
    try testing.expect(std.mem.indexOf(u8, try r.row(7), "Markdown") != null);
}

test "indentation: found in the file, repeated, one more after a bracket, one less before it" {
    var r: Rig = undefined;
    try r.init(60, 12);
    defer r.deinit();
    try r.open("i.zig", "fn f() void {\n  a;\n}\n");
    try r.keys(end ++ "\rif (x) {\ry;\r}\rz;");
    try r.expectText("fn f() void {\n  if (x) {\n    y;\n  }\n  z;\n  a;\n}\n");
    // Undo takes the new line and its blanks together.
    try r.keys("\r" ++ ctrl.z);
    try r.expectText("fn f() void {\n  if (x) {\n    y;\n  }\n  z;\n  a;\n}\n");
    // Tab goes to the next stop; whole lines move with a selection, and back.
    try r.keys("\tq\t");
    try r.expectText("fn f() void {\n  if (x) {\n    y;\n  }\n  z;  q \n  a;\n}\n");
    try r.keys("\x7f\x7f\x7f\x7f");
    try r.keys("\x1b[1;5H" ++ shift_down ++ shift_down ++ "\t");
    try r.expectText("  fn f() void {\n    if (x) {\n    y;\n  }\n  z;\n  a;\n}\n");
    try r.keys("\x1b[Z\x1b[Z");
    try r.expectText("fn f() void {\nif (x) {\n    y;\n  }\n  z;\n  a;\n}\n");
    try r.keys(ctrl.z ++ ctrl.z ++ ctrl.z);
    try r.expectText("fn f() void {\n  if (x) {\n    y;\n  }\n  z;\n  a;\n}\n");
    // Tabs where the file has tabs; nothing clever in plain text.
    try r.open("m", "all: {\n\tcc");
    try r.keys(end ++ "\r}" ++ down ++ end ++ "\r}");
    try r.expectText("all: {\n}\n\tcc\n\t}");
    try r.open("t.c", "\tif {");
    try r.keys(end ++ "\r\r}");
    try r.expectText("\tif {\n\t\t\n\t}");
}

test "fuzz: random keys, mouse and pastes on hostile text, on screens of any size" {
    var prng = std.Random.DefaultPrng.init(0xED17);
    const rand = prng.random();
    const some = [_][]const u8{
        left,           right,           up,              down,    home,      end,                 shift_right, shift_down,  "\x1b[1;5C",                         "\x1b[1;5D", "\x1b[5~",      "\x1b[6~",
        ctrl.z,         ctrl.y,          ctrl.c,          ctrl.x,  ctrl.v,    ctrl.k,              ctrl.a,      ctrl.f,      ctrl.r,                              ctrl.g,      "\r",           "\t",
        "\x7f",         esc,             "\x1bn",         "\x1bp", "\x1ba",   "\x1b[3~",           "\x1b[1;5F", "\x1b[1;5H", "\x1b[200~p\xFF\r\n\x1b[2\x1b[201~", "\x1bl",     "\x1br",        "\x1bc",
        "y",            "n",             "a",             ".",     "\u{301}", "\u{1F469}\u{200D}", "\u{65E5}",  "(",         "*",                                 "$",         "\x1b[<0;5;3M", "\x1b[<32;9;5M",
        "\x1b[<0;9;5m", "\x1b[<64;1;1M", "\x1b[<65;1;1M", ctrl.n,  "\x1b.",   ctrl.w,              "\x1b[15~",  "\x1b\x7f",  "\x1b[3;5~",
    };
    for (0..60) |round| {
        var r: Rig = undefined;
        try r.init(1 + rand.uintLessThan(u16, 50), 1 + rand.uintLessThan(u16, 15));
        defer r.deinit();
        var s: [600]u8 = undefined;
        for (&s) |*b| b.* = if (rand.uintLessThan(u8, 8) == 0) '\n' else if (rand.boolean()) rand.int(u8) else 'a' + rand.uintLessThan(u8, 4);
        try r.open(([_][]const u8{ "f", "f.c", "f.md", "f.sh", "f.toml", "f.zig" })[round % 6], s[0..rand.uintLessThan(usize, s.len)]);
        for (0..400) |i| {
            try r.keys(some[rand.uintLessThan(usize, some.len)]);
            if (r.e.quit) break;
            if (i % 50 == 0) {
                try r.buf.resize(1 + rand.uintLessThan(u16, 90), 1 + rand.uintLessThan(u16, 30));
                try r.send(.{ .resize = .{ .width = r.buf.width, .height = r.buf.height } });
            }
            r.now += 700;
            r.e.tick(r.now);
            const t = r.e.tab();
            try testing.expect(t.sel.head <= t.doc.len() and t.sel.anchor <= t.doc.len());
            if (round < 4) _ = try t.doc.text.verify();
        }
    }
}
