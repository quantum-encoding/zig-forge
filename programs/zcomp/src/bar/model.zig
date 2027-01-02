//! What there is in the bar of a session: the programs one can start, the windows that are open, the time,
//! and the ways out. No drawing and no places: each style (`style.zig`) shows this same list its own way,
//! and what a click on a thing in it does is said here, once for all of them.

const std = @import("std");
const zui = @import("zui");
const p = @import("zwp").protocol;

pub const Launcher = struct {
    name: []const u8,
    icon: zui.Icon = .window,
    /// For whoever starts it.
    command: []const [:0]const u8 = &.{},
    /// What the program calls itself to the compositor: its windows belong to this launcher.
    program: []const u8 = "",
    /// It has a place in the bar also while it has no window. The menu has them all.
    pinned: bool = true,
};

pub const End = enum { log_out, restart, shut_down };

/// The ways out, in the order of `End`.
pub const ways = [_]struct { label: []const u8, title: []const u8, buttons: []const []const u8, again: []const []const u8 }{
    .{ .label = "Log out", .title = "Log out?", .buttons = &.{ "Log out", "Cancel" }, .again = &.{ "Log out", "End all", "Cancel" } },
    .{ .label = "Restart", .title = "Restart?", .buttons = &.{ "Restart", "Cancel" }, .again = &.{ "Restart", "End all", "Cancel" } },
    .{ .label = "Shut down", .title = "Shut down?", .buttons = &.{ "Shut down", "Cancel" }, .again = &.{ "Shut down", "End all", "Cancel" } },
};

pub const Window = struct {
    number: u32,
    focused: bool = false,
    minimised: bool = false,
    /// By its place in `launchers`. Null: no program of theirs.
    launcher: ?usize = null,
    /// Larger than that of any window that had the keyboard before it.
    used: u64 = 0,
    title_buf: [p.max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    program_buf: [p.max_name_bytes]u8 = undefined,
    program_len: usize = 0,

    pub fn title(w: *const Window) []const u8 {
        return if (w.title_len == 0) "Untitled" else w.title_buf[0..w.title_len];
    }
    pub fn program(w: *const Window) []const u8 {
        return w.program_buf[0..w.program_len];
    }
};

/// Something in the bar that can be clicked.
pub const Item = union(enum) {
    menu,
    /// By its place in `launchers`.
    launcher: usize,
    /// A program that is none of the launchers, by the number of its first window.
    program: u32,
    /// By its number.
    window: u32,

    pub fn eql(a: Item, b: ?Item) bool {
        return std.meta.eql(@as(?Item, a), b);
    }
};

pub const Action = union(enum) {
    menu,
    start: usize,
    activate: u32,
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    launchers: []const Launcher,
    /// In the order they appeared.
    windows: std.ArrayList(Window) = .empty,
    uses: u64 = 0,
    clock_buf: [16]u8 = undefined,
    clock_len: usize = 0,

    pub fn deinit(m: *Model) void {
        m.windows.deinit(m.allocator);
    }

    pub fn clock(m: *const Model) []const u8 {
        return m.clock_buf[0..m.clock_len];
    }

    /// At most 16 bytes. False: it is what there was.
    pub fn setClock(m: *Model, text: []const u8) bool {
        const n = @min(text.len, m.clock_buf.len);
        if (std.mem.eql(u8, m.clock(), text[0..n])) return false;
        @memcpy(m.clock_buf[0..n], text[0..n]);
        m.clock_len = n;
        return true;
    }

    pub fn find(m: *const Model, number: u32) ?usize {
        for (m.windows.items, 0..) |w, i| if (w.number == number) return i;
        return null;
    }

    fn take(m: *Model, number: u32) ?*Window {
        if (m.find(number)) |i| return &m.windows.items[i];
        const w = m.windows.addOne(m.allocator) catch return null;
        w.* = .{ .number = number };
        return w;
    }

    /// What the program of a window calls itself. It is told before the window's title, so this makes the window.
    pub fn setProgram(m: *Model, number: u32, program: []const u8) void {
        const w = m.take(number) orelse return;
        w.program_len = @min(program.len, w.program_buf.len);
        @memcpy(w.program_buf[0..w.program_len], program[0..w.program_len]);
        w.launcher = for (m.launchers, 0..) |l, i| {
            if (l.program.len > 0 and std.mem.eql(u8, l.program, program)) break i;
        } else null;
    }

    pub fn setWindow(m: *Model, number: u32, flags: p.PanelFlags, title: []const u8) void {
        const w = m.take(number) orelse return;
        w.title_len = @min(title.len, w.title_buf.len);
        @memcpy(w.title_buf[0..w.title_len], title[0..w.title_len]);
        if (flags.focused and !w.focused) {
            m.uses += 1;
            w.used = m.uses;
        }
        w.focused = flags.focused;
        w.minimised = flags.minimised;
    }

    pub fn removeWindow(m: *Model, number: u32) void {
        _ = m.windows.orderedRemove(m.find(number) orelse return);
    }

    /// Whether the window is one of those that `item` stands for.
    pub fn has(m: *const Model, item: Item, w: *const Window) bool {
        return switch (item) {
            .menu => false,
            .launcher => |i| w.launcher == i,
            .program => |n| w.launcher == null and std.mem.eql(u8, w.program(), m.windows.items[m.find(n) orelse return false].program()),
            .window => |n| w.number == n,
        };
    }

    /// The programs with a place in the bar: the launchers that are pinned or have a window, in their order, and
    /// then the others that have one, in the order they came.
    pub fn programs(m: *const Model) Programs {
        return .{ .m = m };
    }

    pub const Programs = struct {
        m: *const Model,
        i: usize = 0,

        pub fn next(it: *Programs) ?Item {
            const m = it.m;
            while (it.i < m.launchers.len) {
                const item: Item = .{ .launcher = it.i };
                it.i += 1;
                if (m.launchers[it.i - 1].pinned or m.count(item) > 0) return item;
            }
            while (it.i - m.launchers.len < m.windows.items.len) {
                const at = it.i - m.launchers.len;
                it.i += 1;
                const w = &m.windows.items[at];
                if (w.launcher != null) continue;
                // Only at its first window.
                for (m.windows.items[0..at]) |*o| {
                    if (o.launcher == null and std.mem.eql(u8, o.program(), w.program())) break;
                } else return .{ .program = w.number };
            }
            return null;
        }
    };

    pub fn count(m: *const Model, item: Item) usize {
        var n: usize = 0;
        for (m.windows.items) |*w| n += @intFromBool(m.has(item, w));
        return n;
    }

    /// One of its windows has the keyboard.
    pub fn focused(m: *const Model, item: Item) bool {
        for (m.windows.items) |*w| if (w.focused and m.has(item, w)) return true;
        return false;
    }

    pub fn name(m: *const Model, item: Item) []const u8 {
        return switch (item) {
            .menu => "Menu",
            .launcher => |i| m.launchers[i].name,
            .program => |n| if (m.find(n)) |i| (if (m.windows.items[i].program_len > 0) m.windows.items[i].program() else m.windows.items[i].title()) else "",
            .window => |n| if (m.find(n)) |i| m.windows.items[i].title() else "",
        };
    }

    pub fn icon(m: *const Model, item: Item) zui.Icon {
        return switch (item) {
            .menu => .zigix,
            .launcher => |i| m.launchers[i].icon,
            .program => .window,
            .window => |n| if (m.find(n)) |i| (if (m.windows.items[i].launcher) |l| m.launchers[l].icon else .window) else .window,
        };
    }

    /// What a click on it does. A program that has windows is brought forward, not started again (the menu
    /// does that): the window of it that was used last, or the next one if one of them is in use already.
    pub fn click(m: *const Model, item: Item) ?Action {
        switch (item) {
            .menu => return .menu,
            .window => |n| return if (m.find(n) != null) .{ .activate = n } else null,
            .launcher, .program => {},
        }
        const all = m.windows.items;
        const now = for (all, 0..) |*w, i| {
            if (w.focused and m.has(item, w)) break i;
        } else {
            var last: ?*const Window = null;
            for (all) |*w| if (m.has(item, w) and (last == null or w.used > last.?.used)) {
                last = w;
            };
            if (last) |w| return .{ .activate = w.number };
            return if (item == .launcher) .{ .start = item.launcher } else null;
        };
        for (1..all.len + 1) |k| {
            const w = &all[(now + k) % all.len];
            if (m.has(item, w)) return .{ .activate = w.number };
        }
        unreachable;
    }

    /// What the question for `end` says.
    pub fn warning(m: *const Model, end: End, buf: *[128]u8) []const u8 {
        const n = m.windows.items.len;
        if (end == .log_out) return if (n == 1) "One program is open and will be closed." else std.fmt.bufPrint(buf, "{d} windows are open and will be closed.", .{n}) catch "Open programs will be closed.";
        // The machine may have others on it, who are not to be seen from here.
        const all = "Everything running on this computer will be ended, for everyone who uses it.";
        return switch (n) {
            0 => all,
            1 => all ++ " One program is open here.",
            else => std.fmt.bufPrint(buf, all ++ " {d} windows are open here.", .{n}) catch all,
        };
    }
};

// ---- tests ----------------------------------------------------------------------------------

const testing = std.testing;

const some = [_]Launcher{
    .{ .name = "Terminal", .icon = .terminal, .program = "terminal" },
    .{ .name = "Files", .icon = .files, .program = "files" },
    .{ .name = "Notes", .icon = .notes, .program = "notes", .pinned = false },
};

fn expectPrograms(m: *const Model, want: []const Item) !void {
    var it = m.programs();
    for (want) |w| try testing.expectEqualDeep(@as(?Item, w), it.next());
    try testing.expectEqual(@as(?Item, null), it.next());
}

test "model: a window is its program's, and a program that is not pinned is there while it has one" {
    var m: Model = .{ .allocator = testing.allocator, .launchers = &some };
    defer m.deinit();
    try expectPrograms(&m, &.{ .{ .launcher = 0 }, .{ .launcher = 1 } });
    m.setProgram(7, "notes");
    m.setWindow(7, .{}, "My notes");
    m.setProgram(8, "other");
    m.setWindow(8, .{}, "");
    m.setProgram(9, "other");
    m.setWindow(9, .{}, "Second");
    // Of a compositor that does not say whose it is.
    m.setWindow(10, .{}, "Nameless");
    try expectPrograms(&m, &.{ .{ .launcher = 0 }, .{ .launcher = 1 }, .{ .launcher = 2 }, .{ .program = 8 }, .{ .program = 10 } });
    try testing.expectEqual(@as(usize, 2), m.count(.{ .program = 8 }));
    try testing.expectEqualStrings("other", m.name(.{ .program = 8 }));
    try testing.expectEqualStrings("Nameless", m.name(.{ .program = 10 }));
    try testing.expectEqualStrings("Untitled", m.name(.{ .window = 8 }));
    try testing.expectEqual(zui.Icon.notes, m.icon(.{ .window = 7 }));
    // The first window of a program goes: the program is there by its next.
    m.removeWindow(8);
    m.removeWindow(7);
    m.removeWindow(1234);
    try expectPrograms(&m, &.{ .{ .launcher = 0 }, .{ .launcher = 1 }, .{ .program = 9 }, .{ .program = 10 } });
    // What is gone answers nothing.
    try testing.expectEqual(@as(usize, 0), m.count(.{ .program = 8 }));
    try testing.expectEqual(@as(?Action, null), m.click(.{ .program = 8 }));
    try testing.expectEqual(@as(?Action, null), m.click(.{ .window = 8 }));
    try testing.expectEqualStrings("", m.name(.{ .window = 8 }));
}

test "model: a click starts a program, brings its last window forward, and then goes round them" {
    var m: Model = .{ .allocator = testing.allocator, .launchers = &some };
    defer m.deinit();
    const terminal: Item = .{ .launcher = 0 };
    try testing.expectEqualDeep(@as(?Action, .{ .start = 0 }), m.click(terminal));
    for ([_]u32{ 3, 4, 5 }) |n| {
        m.setProgram(n, "terminal");
        m.setWindow(n, .{}, "x");
    }
    m.setProgram(6, "files");
    for ([_]u32{ 5, 4, 6 }) |n| {
        for (m.windows.items) |w| m.setWindow(w.number, .{ .focused = w.number == n }, "x");
    }
    // Files has the keyboard: the terminal used last comes.
    try testing.expectEqualDeep(@as(?Action, .{ .activate = 4 }), m.click(terminal));
    try testing.expect(!m.focused(terminal) and m.focused(.{ .launcher = 1 }));
    for ([_][2]u32{ .{ 4, 5 }, .{ 5, 3 }, .{ 3, 4 } }) |x| {
        for (m.windows.items) |w| m.setWindow(w.number, .{ .focused = w.number == x[0] }, "x");
        try testing.expectEqualDeep(@as(?Action, .{ .activate = x[1] }), m.click(terminal));
    }
    // The only window of a program, in use already.
    m.setWindow(3, .{}, "x");
    m.setWindow(6, .{ .focused = true }, "x");
    try testing.expectEqualDeep(@as(?Action, .{ .activate = 6 }), m.click(.{ .launcher = 1 }));
}

test "model: the clock keeps what it has room for, and says when it changed" {
    var m: Model = .{ .allocator = testing.allocator, .launchers = &.{} };
    defer m.deinit();
    try testing.expect(m.setClock("09:41"));
    try testing.expect(!m.setClock("09:41"));
    try testing.expect(m.setClock("a time longer than any"));
    try testing.expectEqualStrings("a time longer th", m.clock());
}
