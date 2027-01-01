//! How long a key takes, with what has to be drawn for it, in texts of several sizes and kinds.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const Desk = @import("desk.zig").Desk;
const home = @import("desk.zig").home;
const sym = zui.event.sym;

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const Kind = enum { lines, one_line, empty_lines };

pub fn main() !void {
    std.debug.print("microseconds, middle and worst of 200, window 1280x800\n{s:<24}{s:>9}{s:>14}{s:>14}{s:>14}{s:>14}{s:>14}\n", .{ "", "open", "typing", "Enter", "Page Down", "Ctrl+End/Home", "undo" });
    for ([_]Kind{ .lines, .one_line, .empty_lines }) |kind| for ([_]usize{ 10 << 10, 1 << 20, 64 << 20 }) |size| {
        var d: Desk = undefined;
        try d.init(std.heap.smp_allocator);
        defer d.deinit();
        const s = try d.arena.allocator().alloc(u8, size - 1000);
        for (s, 0..) |*c, i| c.* = switch (kind) {
            .lines => if (i % 61 == 60) '\n' else if (i % 7 == 6) ' ' else 'e',
            .one_line => if (i % 7 == 6) ' ' else 'e',
            .empty_lines => '\n',
        };
        try d.put(home ++ "/a", s);
        d.win.ui.resize(1280, 800);
        var surface = try zr.Surface.init(std.heap.smp_allocator, 1280, 800);
        defer surface.deinit(std.heap.smp_allocator);
        const t = now();
        d.win.open(home ++ "/a");
        _ = d.win.ui.paint(surface);
        std.debug.print("{s:<12}{d:>7} kB  {d:>9}", .{ @tagName(kind), size >> 10, (now() - t) / 1000 });
        // In the middle of the text, where most is on either side.
        d.win.area.select(.at(size / 2));
        const Key = struct { u32, zui.event.Mods, []const u8 };
        for ([_][2]Key{
            .{ .{ 'x', .{}, "x" }, .{ 'y', .{}, "y" } },
            .{ .{ sym.@"return", .{}, "\r" }, .{ sym.@"return", .{}, "\r" } },
            .{ .{ sym.page_down, .{}, "" }, .{ sym.page_down, .{}, "" } },
            .{ .{ sym.end, .{ .ctrl = true }, "" }, .{ sym.home, .{ .ctrl = true }, "" } },
            .{ .{ 'z', .{ .ctrl = true }, "" }, .{ 'z', .{ .ctrl = true }, "" } },
        }) |keys| {
            var took: [200]u64 = undefined;
            for (&took, 0..) |*x, i| {
                const k = keys[i % 2];
                const from = now();
                d.key(k[0], k[1], k[2]);
                _ = d.win.ui.paint(surface);
                x.* = now() - from;
            }
            std.mem.sort(u64, &took, {}, std.sort.asc(u64));
            std.debug.print("{d:>7}{d:>7}", .{ took[100] / 1000, took[199] / 1000 });
        }
        std.debug.print("\n", .{});
    };
}
