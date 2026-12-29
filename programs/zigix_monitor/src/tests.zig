const std = @import("std");
const tui = @import("zig_tui");
const State = @import("state.zig").State;
const pages = @import("pages.zig");
const made = @import("testing.zig");
const state = @import("state.zig");
const testing = std.testing;
const a = testing.allocator;

fn after(cpus: usize, seconds: u64, kind: made.Kind) !State {
    var s: State = .init(a);
    errdefer s.deinit();
    s.pid = 77;
    for (100..100 + seconds) |t| try s.add(try made.sample(a, cpus, t, kind));
    return s;
}

/// The page as text, a line for each row.
fn text(b: *const tui.Buffer) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    errdefer w.deinit();
    for (0..b.height) |y| {
        for (0..b.width) |x| {
            const c = b.get(@intCast(x), @intCast(y)).?;
            if (!c.isSpacer()) try w.writer.print("{u}", .{c.char});
        }
        try w.writer.writeByte('\n');
    }
    return w.toOwnedSlice();
}

fn has(s: *State, w: u16, h: u16, want: []const []const u8, not: []const []const u8) !void {
    var b = try tui.Buffer.init(a, w, h);
    defer b.deinit();
    pages.render(&b, s);
    const t = try text(&b);
    defer a.free(t);
    for (want) |x| if (std.mem.indexOf(u8, t, x) == null) {
        std.debug.print("not there: {s}\n{s}", .{ x, t });
        return error.NotThere;
    };
    for (not) |x| if (std.mem.indexOf(u8, t, x) != null) {
        std.debug.print("there: {s}\n{s}", .{ x, t });
        return error.There;
    };
}

fn press(s: *State, k: anytype) bool {
    return s.key(if (@TypeOf(k) == tui.Key) .special(k) else .char(k));
}

test "all at one look in 80 by 24" {
    var s = try after(16, 30, .full);
    defer s.deinit();
    try has(&s, 80, 24, &.{ " 1 Overview ", "% of 16", "3.4 GHz", "3 waiting", "Memory  ", "Disks  ", "Network  ", "hottest CPU", "Busiest programs", "build", "94.0 %", "This monitor: 1.0 % of one CPU" }, &.{"Not counted"});
    try has(&s, 160, 45, &.{ "Waiting for a lock", "Read ", "Written ", "Received ", "Most memory", "910 MB", "Up 0:02:09", " 5 Network " }, &.{});
}

test "what is not counted is said, and no number is made up" {
    var s = try after(4, 3, .uncounted);
    defer s.deinit();
    try has(&s, 120, 40, &.{ "No sensor ", "Temperature  No sensor  " }, &.{"..."});
    try has(&s, 200, 40, &.{ "Load is not counted by this system", "No sensor is read by this system", "Not counted by this system" }, &.{ "0 %", "...", "Waiting for a lock", "GHz", "This monitor" });
    _ = press(&s, '6');
    try has(&s, 120, 40, &.{ " - ", "worker10" }, &.{" %"});
    _ = press(&s, '7');
    try has(&s, 120, 40, &.{"Open ports are not told by this system"}, &.{"Stopped"});
}

test "pages by numbers, arrows and Tab" {
    var s = try after(2, 3, .full);
    defer s.deinit();
    try testing.expect(press(&s, tui.Key.left) and s.page == .overview);
    for (state.pages, "12345678") |p, c| try testing.expect(press(&s, @as(u21, c)) and s.page == p);
    try testing.expect(press(&s, tui.Key.right) and s.page == .log);
    try testing.expect(press(&s, tui.Key.tab) and s.page == .overview);
    try testing.expect(press(&s, tui.Key.backtab) and s.page == .log);
    try testing.expect(!press(&s, @as(u21, 'q')) and !press(&s, tui.Key.escape));
}

test "programs in order, and no name moves the cursor" {
    var s = try after(2, 5, .full);
    defer s.deinit();
    _ = press(&s, '6');
    try has(&s, 100, 20, &.{ "CPU\u{2193}", "bell\\x07\\x1B[31m", "\u{6f22}\u{5b57} names", "nobody" }, &.{"\x1b"});
    const all = s.now.list.items;
    try testing.expect(all[0].pid == 412 and all[1].pid == 88);
    _ = press(&s, ' ');
    try testing.expect(all[all.len - 1].pid == 412);
    _ = press(&s, tui.Key.right);
    try testing.expect(s.by == .memory and all[0].pid == 412);
    for (0..9) |_| _ = press(&s, tui.Key.left);
    try testing.expect(s.by == .name and s.page == .programs);
    _ = press(&s, tui.Key.end);
    try testing.expectEqual(all.len - s.room, s.top);
    // As many as fit whole, and never past the end.
    try has(&s, 100, 20, &.{"zigix-monitor"}, &.{});
    for (0..99) |_| _ = press(&s, tui.Key.page_down);
    try testing.expectEqual(all.len - s.room, s.top);
}

test "every page at every size" {
    for ([_]usize{ 0, 1, 2, 12, 16, 200 }) |cpus| {
        var s = try after(cpus, 4, .full);
        defer s.deinit();
        for (state.pages) |p| {
            s.page = p;
            var w: u16 = 1;
            while (w < 260) : (w += if (w < 60) 1 else 13) {
                var h: u16 = 1;
                while (h < 90) : (h += if (h < 30) 1 else 7) {
                    var b = try tui.Buffer.init(a, w, h);
                    defer b.deinit();
                    pages.render(&b, &s);
                    try testing.expect(b.pairsAreWhole());
                }
            }
        }
    }
}
