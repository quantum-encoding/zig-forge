//! The window over a pretend system of folders: what it asks, what it hands over to be done, and
//! that nothing which cannot be taken back happens without a yes.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const f = @import("zfiles_ui");
const jobs = f.jobs;
const names = f.names;
const Window = f.Window;
const Listing = f.window.Listing;
const testing = std.testing;
const expect = testing.expect;
const eq = testing.expectEqualStrings;
const sym = zui.event.sym;

const trash_of_u = "/home/u/.local/share/Trash/files";

pub const Disk = struct {
    win: Window = undefined,
    ms: u64 = 1000,
    /// "path|kind|size", kind one of d f l L(ink to a folder) o.
    files: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator,
    /// The job last begun, as "kind from>to! ...": "!" where the old one is to go.
    job: std.ArrayList(u8) = .empty,
    started: usize = 0,
    stopped: usize = 0,
    /// Where terminals were opened, each in its brackets.
    terminals: std.ArrayList(u8) = .empty,
    /// What the editor opened, each in its brackets, and what it answers.
    edited: std.ArrayList(u8) = .empty,
    editing: f.window.Editing = .read_only,
    refuses: ?jobs.Fault = null,
    text: []const u8 = "hello\n",

    pub fn init(d: *Disk, entries: []const []const u8) !void {
        return d.initIn(testing.allocator, "/home/u", trash_of_u, entries);
    }
    pub fn initIn(d: *Disk, gpa: std.mem.Allocator, home_dir: []const u8, trash: []const u8, entries: []const []const u8) !void {
        d.* = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        for (entries) |e| try d.files.append(d.arena.allocator(), e);
        try d.win.init(gpa, .{ .ctx = d, .vt = &.{ .list = list, .read = read, .start = start, .stop = stop, .terminal = terminal, .edit = edit, .now = now } }, home_dir, trash);
        d.win.ui.resize(720, 480);
    }
    pub fn deinit(d: *Disk) void {
        d.win.deinit();
        d.arena.deinit();
    }
    fn of(ctx: *anyopaque) *Disk {
        return @ptrCast(@alignCast(ctx));
    }
    fn list(ctx: *anyopaque, path: []const u8, l: *Listing) jobs.Fault!void {
        const d = of(ctx);
        if (d.refuses) |r| return r;
        var any = std.mem.eql(u8, path, "/");
        for (d.files.items) |line| {
            var it = std.mem.splitScalar(u8, line, '|');
            const p = it.first();
            const kind = it.next().?[0];
            const size = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
            if (std.mem.eql(u8, p, path) and (kind == 'd' or kind == 'L')) any = true;
            if (!std.mem.eql(u8, f.names.parent(p), path) or std.mem.eql(u8, p, "/")) continue;
            try l.add(.{ .name = f.names.base(p), .kind = switch (kind) {
                'd' => .folder,
                'f' => .file,
                'l', 'L' => .link,
                else => .other,
            }, .enters = kind == 'L', .size = size, .when = "2026-12-25 10:04".* });
        }
        if (!any) return error.NotThere;
    }
    fn read(ctx: *anyopaque, _: []const u8, buf: []u8) jobs.Fault![]const u8 {
        const d = of(ctx);
        const n = @min(buf.len, d.text.len);
        @memcpy(buf[0..n], d.text[0..n]);
        return buf[0..n];
    }
    fn start(ctx: *anyopaque, job: jobs.Job) jobs.Fault!void {
        const d = of(ctx);
        if (d.refuses) |r| return r;
        d.started += 1;
        d.job.clearRetainingCapacity();
        const a = d.arena.allocator();
        try d.job.print(a, "{s}", .{@tagName(job.kind)});
        for (job.items) |i| try d.job.print(a, " {s}>{s}{s}", .{ i.from, i.to, if (i.replace) "!" else "" });
    }
    fn stop(ctx: *anyopaque) void {
        const d = of(ctx);
        d.stopped += 1;
        d.win.finished(true);
    }
    fn terminal(ctx: *anyopaque, path: []const u8) jobs.Fault!void {
        const d = of(ctx);
        if (d.refuses) |r| return r;
        try d.terminals.print(d.arena.allocator(), "[{s}]", .{path});
    }
    fn edit(ctx: *anyopaque, path: []const u8) f.window.Editing {
        const d = of(ctx);
        if (d.editing == .opened) d.edited.print(d.arena.allocator(), "[{s}]", .{path}) catch @panic("OOM");
        return d.editing;
    }
    fn now(ctx: *anyopaque) u64 {
        return of(ctx).ms;
    }

    pub fn key(d: *Disk, s: u32, mods: zui.event.Mods, text: []const u8) void {
        const k: zui.event.Key = .{ .sym = s, .mods = mods, .text = text };
        const o = d.win.options();
        if (!o.on_key.?(o.ctx, k)) d.win.ui.dispatch(.{ .key = k });
    }
    pub fn press(d: *Disk, s: u32) void {
        d.key(s, .{}, if (s == sym.@"return") "\r" else "");
    }
    pub fn ctrl(d: *Disk, c: u8) void {
        d.key(c, .{ .ctrl = true }, "");
    }
    pub fn typed(d: *Disk, s: []const u8) void {
        for (s) |c| d.key(c, .{}, &.{c});
    }
    pub fn click(d: *Disk, row: usize, mods: zui.event.Mods, button: u16) void {
        const b = d.win.list.node.bounds;
        const x: f32 = @floatFromInt(b.x + 60);
        const y: f32 = @floatFromInt(b.y + 10 + @as(i32, @intCast(row)) * 24);
        d.win.ui.dispatch(.{ .button = .{ .x = x, .y = y, .button = button, .pressed = true, .mods = mods } });
        d.win.ui.dispatch(.{ .button = .{ .x = x, .y = y, .button = button, .pressed = false, .mods = mods } });
        d.ms += 1000;
    }
    fn at(d: *Disk, path: []const u8) !void {
        try eq(path, d.win.path.items);
    }
    fn asks(d: *Disk) bool {
        return d.win.ui.isOpen(d.win.dialog.widget());
    }
    fn shown(d: *Disk) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (d.win.list.entries) |e| out.print(d.arena.allocator(), "{s}{s} ", .{ if (e.selected) "*" else "", e.name }) catch @panic("OOM");
        return out.items;
    }
    pub fn choose(d: *Disk, label: []const u8) !void {
        return d.chooseOn(0, label);
    }
    fn chooseOn(d: *Disk, row: usize, label: []const u8) !void {
        d.click(row, .{}, zui.event.button_right);
        try d.pick(label);
    }
    fn pick(d: *Disk, label: []const u8) !void {
        if (!d.win.ui.isOpen(d.win.menu.widget())) return error.NoMenu;
        const i = for (d.win.menu.items, 0..) |m, i| {
            if (std.mem.startsWith(u8, m.label, label)) break i;
        } else return error.NoSuchChoice;
        try expect(d.win.menu.items[i].enabled);
        while (d.win.menu.highlight.? != i) d.press(sym.down);
        d.press(sym.@"return");
    }
};

pub const home = [_][]const u8{
    "/home|d",        "/home/u|d",                      "/home/u/.profile|f|120", "/home/u/b.txt|f|1500", "/home/u/A.txt|f|12",
    "/home/u/pics|d", "/home/u/pics/cat.png|f|2000000", "/home/u/pics/b.txt|f|7", "/home/u/dev|L",        "/home/u/pipe|o",
    "/home/u/Zeta|d", "/home/u/old\x1b[2J|f|5",         "/home/u/pics/Zeta|d",    "/home/u/pics/new|d",
};

test "where: folders first, in order; into one and up again, with the keys where they were" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    try eq("*pics Zeta A.txt b.txt dev old\x1b[2J pipe ", d.shown());
    d.press(sym.@"return");
    try d.at("/home/u/pics");
    try eq("*new Zeta b.txt cat.png ", d.shown());
    d.press(sym.backspace);
    try d.at("/home/u");
    try eq("*pics Zeta A.txt b.txt dev old\x1b[2J pipe ", d.shown());
    d.press(sym.end);
    d.press(sym.backspace);
    d.press(sym.backspace);
    d.press(sym.backspace);
    try d.at("/");
    d.typed("H");
    d.press(sym.@"return");
    try d.at("/home");
    d.press(sym.@"return");
    d.ctrl('h');
    try eq("*pics Zeta .profile A.txt b.txt dev old\x1b[2J pipe ", d.shown());
    // A folder that cannot be read is told of, and one stays.
    d.refuses = error.NotAllowed;
    d.press(sym.@"return");
    try expect(d.asks());
    try expect(std.mem.indexOf(u8, d.win.dialog.message, "You are not allowed") != null);
    try d.at("/home/u");
}

test "describe: a name is told as it is drawn, with what would not show spelled out" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    var memory: [zui.elements.size]u8 align(8) = undefined;
    zui.describe.window(&d.win.ui, &memory);
    try expect(std.mem.indexOf(u8, &memory, "old\\x1B[2J") != null);
    try expect(std.mem.indexOf(u8, &memory, "\x1b[2J") == null);
}

test "a file is looked at if it is text, and what is in it does nothing" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.typed("b");
    d.text = "one\n\x1b[31mtwo\tx\r\n\u{202e}three";
    d.press(sym.@"return");
    try expect(d.win.reading and d.win.reader.lines == 3);
    try eq("Close", d.win.actions.label);
    var s = try zr.Surface.init(testing.allocator, 720, 480);
    defer s.deinit(testing.allocator);
    d.win.ui.paintAll(s);
    var memory: [zui.elements.size]u8 align(8) = @splat(0);
    zui.describe.window(&d.win.ui, &memory);
    try expect(std.mem.indexOf(u8, &memory, "\\x1B[31mtwo") != null and std.mem.indexOf(u8, &memory, "\\u{202E}three") != null);
    try expect(std.mem.indexOf(u8, &memory, "\x1b[31m") == null and std.mem.indexOf(u8, &memory, "\u{202e}") == null);
    // Keys that change files do nothing here.
    d.press(sym.delete);
    d.ctrl('x');
    d.press(sym.escape);
    try expect(!d.win.reading and d.started == 0 and d.win.held.items.len == 0);
    for ([_][]const u8{ "a\x00b", "\xff\xfe\x00" }) |t| {
        d.text = t;
        d.press(sym.@"return");
        try expect(!d.win.reading and d.asks());
        d.press(sym.escape);
    }
    // A device is not read: that could wait for ever.
    d.text = "hello";
    d.typed("pi");
    d.press(sym.end);
    d.press(sym.@"return");
    try expect(d.asks());
}

test "a text file goes to the editor, and is read here if it cannot be edited, with the reason" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.editing = .opened;
    d.typed("b");
    d.press(sym.@"return");
    // A double click.
    d.click(2, .{}, zui.event.button_left);
    d.ms -= 1000;
    d.click(2, .{}, zui.event.button_left);
    try d.choose("Open");
    try eq("[/home/u/b.txt][/home/u/A.txt]", d.edited.items);
    try expect(!d.win.reading and !d.asks());
    try d.at("/home/u/pics");
    d.press(sym.backspace);
    d.text = "a\x00b";
    d.typed("b");
    d.press(sym.@"return");
    try expect(d.asks() and d.edited.items.len == "[/home/u/b.txt][/home/u/A.txt]".len);
    d.press(sym.escape);
    d.text = "one\n";
    for ([_]f.window.Editing{ .read_only, .too_large, .no_editor }, [_][]const u8{ "may not write", "too large", "did not open" }) |how, words| {
        d.editing = how;
        d.press(sym.@"return");
        try expect(d.win.reading and std.mem.indexOf(u8, d.win.status.text, words) != null);
        d.press(sym.escape);
    }
}

test "selecting: with Shift, with Control, all, and the other button" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.click(1, .{}, zui.event.button_left);
    d.click(3, .{ .shift = true }, zui.event.button_left);
    try eq("pics *Zeta *A.txt *b.txt dev old\x1b[2J pipe ", d.shown());
    d.click(2, .{ .ctrl = true }, zui.event.button_left);
    d.click(5, .{ .ctrl = true }, zui.event.button_left);
    try eq("pics *Zeta A.txt *b.txt dev *old\x1b[2J pipe ", d.shown());
    // On one that is selected the menu is for all of them; on another, for that one.
    d.click(3, .{}, zui.event.button_right);
    try expect(d.win.ui.isOpen(d.win.menu.widget()) and d.win.list.count() == 3);
    d.press(sym.escape);
    d.click(0, .{}, zui.event.button_right);
    try eq("*pics Zeta A.txt b.txt dev old\x1b[2J pipe ", d.shown());
    d.press(sym.escape);
    d.press(sym.home);
    d.key(sym.down, .{ .shift = true }, "");
    d.key(sym.down, .{ .shift = true }, "");
    d.key(sym.up, .{ .shift = true }, "");
    try eq("*pics *Zeta A.txt b.txt dev old\x1b[2J pipe ", d.shown());
    d.ctrl('a');
    try testing.expectEqual(@as(usize, 7), d.win.list.count());
    // Two quick clicks open; two slow ones, or on two rows, do not.
    d.click(0, .{}, zui.event.button_left);
    d.click(0, .{}, zui.event.button_left);
    try d.at("/home/u");
    d.ms += 1000;
    d.click(1, .{}, zui.event.button_left);
    d.ms -= 1000;
    d.click(0, .{}, zui.event.button_left);
    d.ms -= 1000;
    try d.at("/home/u");
    d.click(0, .{}, zui.event.button_left);
    try d.at("/home/u/pics");
}

test "deleting goes to the trash; for good only from there, and only after a yes" {
    var d: Disk = undefined;
    try d.init(&(home ++ [_][]const u8{ "/home/u/.local/share/Trash/files|d", "/home/u/.local/share/Trash/files/x|f|1", "/home/u/.local/share/Trash/files/y|d", "/home/u/.local/share/Trash/files/y/z|f" }));
    defer d.deinit();
    d.typed("b");
    d.press(sym.delete);
    try expect(!d.asks());
    try eq("trash /home/u/b.txt>", d.job.items);
    d.win.finished(false);
    // Once more while one is under way: nothing.
    d.press(sym.delete);
    d.press(sym.delete);
    try testing.expectEqual(@as(usize, 2), d.started);
    d.win.finished(false);

    try d.choose("Trash");
    try d.at("/home/u/.local/share/Trash/files");
    d.press(sym.end);
    for ([_]u32{ sym.@"return", sym.escape }) |no| {
        d.press(sym.delete);
        try expect(d.asks());
        try eq("Delete for good?", d.win.dialog.title);
        try expect(std.mem.indexOf(u8, d.win.dialog.message, "cannot be brought back") != null);
        d.press(no);
        try testing.expectEqual(@as(usize, 2), d.started);
    }
    d.press(sym.delete);
    d.press(sym.tab);
    d.press(sym.@"return");
    try eq("erase /home/u/.local/share/Trash/files/x>", d.job.items);
    d.win.finished(false);
    try d.choose("Empty the trash");
    try expect(d.asks() and d.started == 3);
    d.press(sym.tab);
    d.press(sym.@"return");
    try eq("erase /home/u/.local/share/Trash/files/y> /home/u/.local/share/Trash/files/x>", d.job.items);
    d.win.finished(false);
    try d.choose("Put back");
    try eq("restore /home/u/.local/share/Trash/files/y>", d.job.items);
    d.win.finished(false);
    // Deeper in the trash nothing is changed; and up from it is home.
    d.press(sym.home);
    d.press(sym.@"return");
    d.press(sym.delete);
    d.ctrl('x');
    d.ctrl('n');
    try expect(d.started == 5 and d.win.held.items.len == 0 and d.win.naming == .none);
    d.press(sym.backspace);
    d.press(sym.backspace);
    try d.at("/home/u");
}

test "pasting: a name that is taken is asked about, one by one, and nothing begins before the last answer" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    // Zeta (a folder), A.txt and b.txt; in pics there are a folder Zeta and a file b.txt.
    d.click(1, .{}, zui.event.button_left);
    d.click(3, .{ .shift = true }, zui.event.button_left);
    d.ctrl('c');
    d.press(sym.home);
    d.press(sym.@"return");
    d.ctrl('v');
    // The folder: never replaced.
    try eq("There is a folder of that name", d.win.dialog.title);
    try testing.expectEqual(@as(usize, 2), d.win.dialog.buttons.len);
    d.press(sym.tab);
    d.press(sym.@"return"); // Keep both
    try eq("There is a file of that name", d.win.dialog.title);
    try expect(d.started == 0);
    d.press(sym.left);
    d.press(sym.@"return"); // Replace
    try eq("copy /home/u/Zeta>/home/u/pics/Zeta (2) /home/u/A.txt>/home/u/pics/A.txt /home/u/b.txt>/home/u/pics/b.txt!", d.job.items);
    d.win.finished(false);
    // Again: Enter is to skip.
    d.ctrl('v');
    d.press(sym.@"return");
    d.press(sym.escape);
    try eq("copy /home/u/A.txt>/home/u/pics/A.txt", d.job.items);
    d.win.finished(false);
    // Where it came from: another name, without a question.
    d.press(sym.backspace);
    d.ctrl('v');
    try expect(!d.asks());
    try eq("copy /home/u/Zeta>/home/u/Zeta (2) /home/u/A.txt>/home/u/A (2).txt /home/u/b.txt>/home/u/b (2).txt", d.job.items);
    d.win.finished(false);
    // Cut, and pasted in the same place: there is nothing to do.
    const n = d.started;
    d.typed("b");
    d.ctrl('x');
    d.ctrl('v');
    try expect(d.started == n and !d.asks());
    // Elsewhere it is moved, and there is no second time.
    d.press(sym.home);
    d.press(sym.@"return");
    d.press(sym.@"return");
    try d.at("/home/u/pics/new");
    d.ctrl('v');
    try eq("move /home/u/b.txt>/home/u/pics/new/b.txt", d.job.items);
    d.win.finished(false);
    d.ctrl('v');
    try testing.expectEqual(n + 1, d.started);
}

test "a hidden name is taken too, and the trash hides nothing" {
    var d: Disk = undefined;
    try d.init(&(home ++ [_][]const u8{ "/home/u/pics/.profile|f|3", trash_of_u ++ "|d", trash_of_u ++ "/.old|f", trash_of_u ++ "/x|f" }));
    defer d.deinit();
    d.ctrl('h');
    d.typed(".");
    d.ctrl('c');
    d.ctrl('h');
    d.press(sym.home);
    d.press(sym.@"return");
    d.ctrl('v');
    try eq("There is a file of that name", d.win.dialog.title);
    try expect(d.started == 0 and !d.win.show_hidden);
    d.press(sym.escape);
    try d.choose("Trash");
    try d.choose("Empty the trash");
    d.press(sym.tab);
    d.press(sym.@"return");
    try eq("erase " ++ trash_of_u ++ "/.old> " ++ trash_of_u ++ "/x>", d.job.items);
}

test "a click on a button leaves the keys with the files, and what goes leaves the next in its place" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    for ([_]*zui.widgets.Button{ &d.win.actions, &d.win.up }) |button| {
        const b = button.node.bounds;
        for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
        d.press(sym.escape);
        d.typed(if (button == &d.win.actions) "b" else "u");
        d.press(sym.delete);
        try eq(if (button == &d.win.actions) "trash /home/u/b.txt>" else "trash /home/u>", d.job.items);
        if (button == &d.win.actions) {
            // It is gone: what comes after it is where it was.
            d.files.items[3] = "/gone/b.txt|f|1500";
            d.win.finished(false);
            try eq("pics Zeta A.txt *dev old\x1b[2J pipe ", d.shown());
        }
    }
}

test "a terminal: in the folder it was asked for on, else in the one that is shown" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    const t = "Open in Terminal";
    const said = struct {
        fn f(x: *Disk, want: []const u8) !void {
            try eq(want, x.terminals.items);
            x.terminals.clearRetainingCapacity();
        }
    }.f;
    // A folder, and a link to one.
    try d.chooseOn(1, t);
    try said(&d, "[/home/u/Zeta]");
    try d.chooseOn(4, t);
    try said(&d, "[/home/u/dev]");
    // Below the last: nothing is selected then, and it is this folder.
    try d.chooseOn(12, t);
    try said(&d, "[/home/u]");
    try testing.expectEqual(@as(usize, 0), d.win.list.count());
    // By the button and by the keys too, whatever is selected.
    d.press(sym.home);
    const b = d.win.actions.node.bounds;
    for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
    try d.pick(t);
    try said(&d, "[/home/u]");
    d.key('t', .{ .ctrl = true, .alt = true }, "");
    try said(&d, "[/home/u]");
    // Neither Ctrl+T nor Alt+T is that.
    d.key('t', .{ .ctrl = true }, "");
    d.key('t', .{ .alt = true }, "");
    try said(&d, "");
    // Not on a file, nor on several.
    try testing.expectError(error.NoSuchChoice, d.chooseOn(3, t));
    d.press(sym.escape);
    d.ctrl('a');
    try testing.expectError(error.NoSuchChoice, d.chooseOn(0, t));
    d.press(sym.escape);
    // While a job runs it opens all the same.
    d.press(sym.home);
    d.press(sym.delete);
    try d.chooseOn(0, t);
    try said(&d, "[/home/u/pics]");
    d.win.finished(false);
    // One that does not open is told of.
    d.refuses = error.NoTools;
    d.key('t', .{ .ctrl = true, .alt = true }, "");
    try expect(d.asks());
    try eq("Terminal did not open", d.win.dialog.title);
    try eq("/home/u\nThe terminal program is missing.", d.win.dialog.message);
}

test "a terminal gets the folder's name as it is, whatever is in it; the trash has none" {
    const hostile = [_][]const u8{ "two words", "it's \"quoted\" $(x) `x` ;", "line\nbreak", "-rf", "--dir", "\x1b[2J", "\xff\xfe", " ", "~", "*" };
    for (hostile) |name| {
        var d: Disk = undefined;
        var line: [64]u8 = undefined;
        try d.init(&.{ "/home/u|d", try std.fmt.bufPrint(&line, "/home/u/{s}|d", .{name}) });
        defer d.deinit();
        var want: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&want, "[/home/u/{s}]", .{name});
        try d.choose("Open in Terminal");
        try eq(path, d.terminals.items);
        // Inside it, too.
        d.terminals.clearRetainingCapacity();
        d.press(sym.@"return");
        d.key('t', .{ .ctrl = true, .alt = true }, "");
        try eq(path, d.terminals.items);
    }
    var d: Disk = undefined;
    try d.init(&(home ++ [_][]const u8{ trash_of_u ++ "|d", trash_of_u ++ "/x|d" }));
    defer d.deinit();
    try d.choose("Trash");
    for (0..2) |_| {
        try testing.expectError(error.NoSuchChoice, d.choose("Open in Terminal"));
        d.press(sym.escape);
        d.key('t', .{ .ctrl = true, .alt = true }, "");
        d.press(sym.@"return");
    }
    try eq("", d.terminals.items);
}

fn clickAt(d: *Disk, x: i32, y: i32) void {
    for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .pressed = down } });
}

test "the address: a folder's name is drawn and told with what would not show spelled out" {
    var pictures: [2]zr.Surface = undefined;
    // Two that look the same unless they are spelled out.
    for ([_][]const u8{ "/a\x16b", "/a\x19b" }, &pictures, 0..) |p, *s, i| {
        errdefer for (pictures[0..i]) |*x| x.deinit(testing.allocator);
        var d: Disk = undefined;
        var line: [16]u8 = undefined;
        try d.init(&.{ "/home/u|d", try std.fmt.bufPrint(&line, "{s}|d", .{p}) });
        defer d.deinit();
        d.win.enter(p, null);
        try d.at(p);
        s.* = try zr.Surface.init(testing.allocator, 720, 480);
        errdefer s.deinit(testing.allocator);
        d.win.ui.paintAll(s.*);
        var memory: [zui.elements.size]u8 align(8) = @splat(0);
        zui.describe.window(&d.win.ui, &memory);
        try expect(std.mem.indexOf(u8, &memory, if (i == 0) "a\\x16b" else "a\\x19b") != null);
        try expect(std.mem.indexOf(u8, &memory, p[1..]) == null);
    }
    defer for (&pictures) |*x| x.deinit(testing.allocator);
    try expect(!pictures[0].eql(pictures[1]));
}

/// Click the button of the address that says `label`.
fn goBy(d: *Disk, label: []const u8) !void {
    var it = d.win.address.buttons(&d.win.ui);
    while (it.next()) |b| if (std.mem.eql(u8, b.name, label)) return clickAt(d, b.r.x + 3, b.r.y + 3);
    return error.NoSuchFolder;
}

fn addressShown(d: *Disk) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = d.win.address.buttons(&d.win.ui);
    while (it.next()) |b| out.print(d.arena.allocator(), "[{s}]", .{b.name}) catch @panic("OOM");
    return out.items;
}

const deep = "/home/u/first folder/second folder/third folder/fourth folder";

test "the address: each folder is a button, and what does not fit is in the first" {
    var d: Disk = undefined;
    try d.init(&(home ++ [_][]const u8{ "/home/u/first folder|d", "/home/u/first folder/second folder|d", "/home/u/first folder/second folder/third folder|d", deep ++ "|d", trash_of_u ++ "|d", trash_of_u ++ "/kept|d", "/|d" }));
    defer d.deinit();
    try eq("[/][home][u]", addressShown(&d));
    d.win.enter(deep, null);
    try eq("[/][home][u][first folder][second folder][third folder][fourth folder]", addressShown(&d));
    // One goes there, with the keys on the folder one was in.
    try goBy(&d, "second folder");
    try d.at("/home/u/first folder/second folder");
    try eq("*third folder ", d.shown());
    d.press(sym.@"return");
    try d.at("/home/u/first folder/second folder/third folder");
    try goBy(&d, "/");
    try d.at("/");
    // Whatever the width, the last is there, and all of it is inside.
    d.win.enter(deep, null);
    var w: u32 = 720;
    while (w >= 240) : (w -= 7) {
        d.win.ui.resize(w, 300);
        var it = d.win.address.buttons(&d.win.ui);
        var last: []const u8 = "";
        while (it.next()) |b| {
            last = b.name;
            try expect(b.r.x > d.win.address.node.bounds.x and b.r.right() < d.win.address.node.bounds.right() - 20);
        }
        try eq("fourth folder", last);
    }
    d.win.ui.resize(420, 300);
    const n = d.win.address.folded(&d.win.ui);
    try expect(n >= 3 and n < 6);
    try goBy(&d, "\u{2026}");
    try expect(d.win.ui.isOpen(d.win.folds.widget()) and d.win.folds.items.len == n);
    try eq("/", d.win.folds.items[0].label);
    try eq("u", d.win.folds.items[2].label);
    while (d.win.folds.highlight.? != 2) d.press(sym.down);
    d.press(sym.@"return");
    try d.at("/home/u");
    // Pressed on one and let go on another is neither.
    d.win.ui.resize(720, 480);
    var it = d.win.address.buttons(&d.win.ui);
    const a = it.next().?.r;
    const b = it.next().?.r;
    d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(a.x + 3), .y = @floatFromInt(a.y + 3), .pressed = true } });
    d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 3), .y = @floatFromInt(b.y + 3), .pressed = false } });
    try d.at("/home/u");
    // The trash is one place, not the folders it is kept in.
    d.win.enter(trash_of_u ++ "/kept", null);
    try eq("[Trash][kept]", addressShown(&d));
    try goBy(&d, "Trash");
    try d.at(trash_of_u);
}

test "the address: of a text that is open, too; its folder closes it" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.typed("b");
    d.press(sym.@"return");
    try expect(d.win.reading);
    try eq("[/][home][u][b.txt]", addressShown(&d));
    try goBy(&d, "b.txt");
    try expect(d.win.reading);
    try goBy(&d, "u");
    try expect(!d.win.reading);
    try d.at("/home/u");
    try eq("pics Zeta A.txt *b.txt dev old\x1b[2J pipe ", d.shown());
}

test "the address, typed: Enter goes there, Escape leaves, and what is wrong stays to be put right" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.ctrl('l');
    try expect(d.win.typing_address);
    try eq("/home/u", d.win.address_field.text());
    // All of it is selected.
    d.typed("/home/u/pics");
    try eq("/home/u/pics", d.win.address_field.text());
    d.press(sym.@"return");
    try d.at("/home/u/pics");
    try expect(!d.win.typing_address);
    // The keys are with the files again.
    d.press(sym.end);
    try eq("new Zeta b.txt *cat.png ", d.shown());
    // By a click behind the last one.
    const b = d.win.address.node.bounds;
    clickAt(&d, @as(i32, @intCast(b.right())) - 6, b.y + 8);
    try expect(d.win.typing_address);
    d.typed("x");
    d.press(sym.escape);
    try expect(!d.win.typing_address);
    try d.at("/home/u/pics");
    for ([_][2][]const u8{ .{ "..", "/home/u" }, .{ "pics//new/", "/home/u/pics/new" }, .{ "~", "/home/u" }, .{ "~/pics/./new/..", "/home/u/pics" }, .{ "/../..", "/" }, .{ "  /home", "/home" } }) |go| {
        d.ctrl('l');
        d.typed(go[0]);
        d.press(sym.@"return");
        try d.at(go[1]);
    }
    d.ctrl('l');
    d.typed("/nowhere");
    d.press(sym.@"return");
    try expect(d.asks());
    d.press(sym.@"return");
    try expect(d.win.typing_address and !d.asks());
    try eq("/nowhere", d.win.address_field.text());
    try d.at("/home");
    // Neither Delete nor a letter gets to the files.
    d.press(sym.delete);
    d.ctrl('a');
    d.press(sym.tab);
    try expect(d.win.typing_address and d.started == 0);
    // A click on the files does what it does, and the field is gone.
    d.click(0, .{}, zui.event.button_left);
    try expect(!d.win.typing_address);
    d.press(sym.@"return");
    try d.at("/home/u");
}

test "the address, copied and pasted: hostile names come back as they are" {
    for ([_][]const u8{ "/two words", "/ends in one ", "/a'b\"c", "/-rf", "/li\nne", "/a\\b", "/a\\x0Ab", "/\x1b[2J", "/\xff\xfe\u{202e}", "/~" }) |p| {
        var d: Disk = undefined;
        var line: [64]u8 = undefined;
        try d.init(&(home ++ [_][]const u8{try std.fmt.bufPrint(&line, "{s}|d", .{p})}));
        defer d.deinit();
        d.win.enter(p, null);
        // As it is shown, Enter goes to the same.
        d.ctrl('l');
        d.ctrl('c');
        try expect(d.win.did_copy and d.win.held.items.len == 0);
        d.press(sym.@"return");
        try expect(!d.asks());
        try d.at(p);
        try expect(names.plain(d.win.copied.items));
        // Copied from here, and copied as it is by another program, with the end of its line.
        const raw = try std.fmt.allocPrint(d.arena.allocator(), "{s}\n", .{p});
        for ([_][]const u8{ d.win.copied.items, raw }) |text| {
            // Those very letters are what is shown for a line's end.
            if (text.ptr == raw.ptr and std.mem.eql(u8, p, "/a\\x0Ab")) continue;
            d.win.enter("/home/u", null);
            d.ctrl('l');
            d.ctrl('v');
            try expect(d.win.want_paste);
            d.win.want_paste = false;
            d.win.pasted(text);
            d.press(sym.@"return");
            try expect(!d.asks());
            try d.at(p);
        }
    }
    // What comes when no field is there any more goes nowhere.
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.win.pasted("/home");
    d.press(sym.@"return");
    try d.at("/home/u/pics");
    d.ctrl('n');
    d.key(0xff63, .{ .shift = true }, "");
    try expect(d.win.want_paste);
    d.win.pasted("letters");
    d.press(sym.@"return");
    try eq("make_dir >/home/u/pics/letters", d.job.items);
}

test "an address: what is typed means, and what is too long" {
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "/", "/" },
        .{ "//a///b/", "/a/b" },
        .{ "a", "/here/a" },
        .{ "./a/../b", "/here/b" },
        .{ "../../../..", "/" },
        .{ "~", "/home/u" },
        .{ "~/a", "/home/u/a" },
        .{ "~a", "/here/~a" },
        .{ "./~", "/here/~" },
        .{ " a", "/here/ a" },
        .{ "/a ", "/a " },
        .{ "...", "/here/..." },
        .{ "", null },
        .{ "  ", null },
        .{ "/a\\x00", null },
    }) |c| {
        var b: [f.address.max]u8 = undefined;
        const got = f.address.resolve(&b, c[0], "/here", "/home/u");
        if (c[1]) |want| try eq(want, got.?) else try expect(got == null);
    }
    var b: [f.address.max]u8 = undefined;
    const most: [f.address.max]u8 = @splat('/');
    var full = most;
    for (0..16) |i| @memset(full[i * 256 + 1 ..][0..255], 'x');
    try expect(f.address.resolve(&b, full[0 .. f.address.max - 1], "/", "/").?.len == f.address.max - 1);
    try expect(f.address.resolve(&b, &full, "/", "/") == null);
    try expect(f.address.resolve(&b, full[1 .. f.address.max - 1], "/here", "/") == null);
}

test "a new file: typed before the ending, another ending, and none at all" {
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "shopping", false, "make_file >/home/u/shopping.txt" },
        .{ "", false, "make_file >/home/u/New file.txt" },
        // The ending goes as the rest does.
        .{ "run.sh", true, "make_file >/home/u/run.sh" },
    }) |c| {
        var d: Disk = undefined;
        try d.init(&home);
        defer d.deinit();
        d.key('N', .{ .ctrl = true, .shift = true }, "");
        try eq(".txt", d.win.field.text());
        try testing.expectEqual(0, d.win.field.edit.cursorChars());
        if (c[1]) d.ctrl('u');
        d.typed(c[0]);
        d.press(sym.@"return");
        try eq(c[2], d.job.items);
        try testing.expectEqual(f.jobs.Kind.make_file, d.win.kind);
    }
    // The name given to one without is the next that is free; one that was typed is not changed.
    var d: Disk = undefined;
    try d.init(&(home ++ .{"/home/u/New file.txt|f|0"}));
    defer d.deinit();
    d.key('N', .{ .ctrl = true, .shift = true }, "");
    d.press(sym.@"return");
    try eq("make_file >/home/u/New file (2).txt", d.job.items);
    d.win.finished(false);
    d.key('N', .{ .ctrl = true, .shift = true }, "");
    d.typed("b");
    d.press(sym.@"return");
    try eq("make_file >/home/u/b.txt", d.job.items);
}

test "names: a new folder, another name, and names that will not do" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.ctrl('n');
    d.typed("a/b");
    d.press(sym.@"return");
    try expect(d.asks() and d.started == 0);
    d.press(sym.@"return");
    d.ctrl('u');
    d.typed("work");
    d.press(sym.@"return");
    try eq("make_dir >/home/u/work", d.job.items);
    d.win.finished(false);
    d.typed("b");
    d.press(0xffbf);
    try eq("b.txt", d.win.field.text());
    // The same name is no work; Escape neither.
    d.press(sym.@"return");
    d.press(0xffbf);
    d.typed("x");
    d.press(sym.escape);
    try testing.expectEqual(@as(usize, 1), d.started);
    d.press(0xffbf);
    d.ctrl('u');
    d.typed("c.txt");
    // Keys are the field's: Delete there deletes a character, no file.
    d.press(sym.home);
    d.press(sym.delete);
    d.press(sym.@"return");
    try eq("rename /home/u/b.txt>/home/u/.txt", d.job.items);
    d.win.finished(false);
    // One with control characters is not offered as it is, but can get another.
    d.typed("o");
    d.press(0xffbf);
    try eq("", d.win.field.text());
    d.typed("fine");
    d.press(sym.@"return");
    try eq("rename /home/u/old\x1b[2J>/home/u/fine", d.job.items);
}

test "a name being typed is given up when something else is done: it is never for another folder" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.typed("b");
    d.press(0xffbf);
    d.typed("x");
    d.click(0, .{}, zui.event.button_left);
    d.ms -= 1000;
    d.click(0, .{}, zui.event.button_left);
    try d.at("/home/u/pics");
    try expect(d.win.naming == .none);
    d.press(sym.@"return");
    try expect(d.started == 0);
    try d.at("/home/u/pics/new");
    // By the button, too.
    d.ctrl('n');
    const b = d.win.up.node.bounds;
    for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
    try d.at("/home/u/pics");
    try expect(d.win.naming == .none);
    d.ctrl('n');
    try d.choose("Home");
    try expect(d.win.naming == .none and d.started == 0);
}

test "what goes wrong is told, with the name made safe; Stop stops" {
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    d.typed("o");
    d.key(sym.down, .{ .shift = true }, "");
    d.press(sym.delete);
    d.win.begun(1);
    try expect(std.mem.indexOf(u8, d.win.status.text, "pipe (2 of 2)") != null);
    d.win.failed(0, "The disk is full.");
    d.win.failed(1, "It is no longer there.");
    d.win.finished(false);
    try expect(d.asks());
    try eq("old\\x1B[2J\nThe disk is full.\nAnd 1 more.", d.win.dialog.message);
    d.press(sym.@"return");
    // The button is Stop while there is something to stop.
    d.press(sym.delete);
    try eq("Stop", d.win.actions.label);
    const b = d.win.actions.node.bounds;
    for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
    try expect(d.stopped == 1 and !d.win.busy);
    try eq("Actions", d.win.actions.label);
    // Closing the window with a job under way stops it too.
    d.press(sym.delete);
    const o = d.win.options();
    o.on_close.?(o.ctx);
    try expect(d.stopped == 2 and d.win.quit);
}

test "sizes, and names cut to fit" {
    const Case = struct { u64, []const u8 };
    for ([_]Case{ .{ 0, "0 B" }, .{ 999, "999 B" }, .{ 1000, "1.0 kB" }, .{ 1949, "1.9 kB" }, .{ 1950, "2.0 kB" }, .{ 12_345, "12 kB" }, .{ 999_499, "999 kB" }, .{ 2_000_000, "2.0 MB" }, .{ 999_999, "1.0 MB" }, .{ std.math.maxInt(u64), "18 EB" } }) |c| {
        var b: [16]u8 = undefined;
        try eq(c[1], f.rows.size(&b, c[0]));
    }
    var d: Disk = undefined;
    try d.init(&home);
    defer d.deinit();
    var buf: [f.names.max_shown + 3]u8 = undefined;
    var room: f32 = 0;
    while (room < 300) : (room += 1) {
        const s = f.rows.fit(&d.win.ui, "caf\u{e9} \u{416}\u{449}\u{44f} long enough", room, &buf);
        try expect(std.unicode.utf8ValidateSlice(s) and d.win.ui.textWidth(.ui, d.win.ui.theme.font_size, s) <= room);
    }
}

/// A name of the full length, wider than any window.
const long: *const [255]u8 = blk: {
    var b: [255]u8 = undefined;
    for (0..85) |i| b[3 * i ..][0..3].* = "\u{65e5}".*;
    const done = b;
    break :blk &done;
};

test "hostile: keys, clicks and names at random; nothing is done for good unasked, and every picture is whole" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var d: Disk = undefined;
    try d.init(&(home ++ [_][]const u8{ "/home/u/.local/share/Trash/files|d", "/home/u/.local/share/Trash/files/x|f|1", "/home/u/" ++ long ++ "|f|1", "/home/u/\xff\xfe\u{202e}|d" }));
    defer d.deinit();
    var s = try zr.Surface.init(testing.allocator, 720, 480);
    defer s.deinit(testing.allocator);
    var full = try zr.Surface.init(testing.allocator, 720, 480);
    defer full.deinit(testing.allocator);
    d.win.ui.paintAll(s);
    const keys = [_]u32{ sym.up, sym.down, sym.home, sym.end, sym.@"return", sym.escape, sym.tab, sym.left, sym.delete, sym.backspace, 0xffbf, 0xffc2, sym.page_down };
    var erased: usize = 0;
    for (0..4000) |i| {
        if (i % 100 == 0) d.key(sym.home, .{ .alt = true }, "");
        if (i % 100 == 50 and !d.win.busy and d.win.ui.n_overlays == 0) d.choose("Trash") catch {};
        const erasing = d.win.asking == .erase;
        const before = d.started;
        var yes = false;
        switch (r.uintLessThan(u8, 12)) {
            0...4 => {
                const k = keys[r.uintLessThan(usize, keys.len)];
                yes = erasing and k == sym.@"return" and d.win.dialog.focused_button == 0;
                d.key(k, .{ .shift = r.uintLessThan(u8, 4) == 0 }, if (k == sym.@"return") "\r" else "");
            },
            5 => {
                d.ctrl("acxvhnl"[r.uintLessThan(usize, 7)]);
                if (d.win.want_paste) d.win.pasted(if (r.boolean()) "/home/u/pics\n" else "\x1b\xff");
                d.win.want_paste = false;
            },
            6 => d.typed("abpz/."[r.uintLessThan(usize, 6)..][0..1]),
            7, 8 => {
                const x: f32 = @floatFromInt(r.uintLessThan(u32, 720));
                const y: f32 = @floatFromInt(r.uintLessThan(u32, 480));
                const b: u16 = if (r.boolean()) zui.event.button_left else zui.event.button_right;
                for ([_]bool{ true, false }) |down| d.win.ui.dispatch(.{ .button = .{ .x = x, .y = y, .button = b, .pressed = down } });
                yes = erasing;
                d.ms += r.uintLessThan(u64, 600);
            },
            9 => d.win.ui.dispatch(.{ .scroll = .{ .x = 300, .y = 200, .dy = @floatFromInt(r.intRangeAtMost(i8, -5, 5)) } }),
            10 => if (d.win.busy) {
                if (r.boolean()) d.win.failed(0, "The disk is full.");
                d.win.finished(false);
            },
            else => if (erasing) d.press(sym.tab) else if (i % 40 == 0) d.win.ui.resize(720, 480),
        }
        if (d.started > before and std.mem.startsWith(u8, d.job.items, "erase")) {
            try expect(yes);
            erased += 1;
        }
        // The damage of a few steps adds up.
        if (i % 4 == 0) _ = d.win.ui.paint(s);
        if (i % 20 == 0) {
            d.win.ui.paintAll(full);
            if (!s.eql(full)) for (0..480) |y| for (0..720) |x| if (s.get(@intCast(x), @intCast(y)) != full.get(@intCast(x), @intCast(y))) {
                std.debug.print("stale at {d},{d}: asking {s}, naming {s}, reading {}, busy {}, overlays {d}; reader focused {} list focused {}\n", .{ x, y, @tagName(d.win.asking), @tagName(d.win.naming), d.win.reading, d.win.busy, d.win.ui.n_overlays, d.win.reader.node.focused, d.win.list.node.focused });
                return error.StalePixels;
            };
        }
    }
    // It got round to all of it.
    errdefer std.debug.print("walk: {d} jobs, {d} for good\n", .{ d.started, erased });
    try expect(d.started > 30 and erased > 0);
}
