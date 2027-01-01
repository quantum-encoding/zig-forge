//! What a frame of the moving Z costs when it is drawn live, on one core, into memory:
//!
//!     logo-cost [SIDE]           times for each idea, waiting and answered
//!     logo-cost SIDE frames      a round of `clockwork` as raw pixels, to see what stored frames would weigh

const std = @import("std");
const zr = @import("zraster");
const mo = @import("motion.zig");
const Flat = @import("flat.zig").Flat;

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var args = init.args.iterate();
    _ = args.skip();
    const side: u32 = if (args.next()) |a| try std.fmt.parseInt(u32, a, 10) else 460;
    var f = try Flat.init(gpa, side, 0.35 * @as(f32, @floatFromInt(side)) / 460);
    const ground = try zr.Surface.init(gpa, side, side);
    @memset(ground.pixels, 0xff111d33);
    const out = try zr.Surface.init(gpa, side, side);
    if (args.next() != null) {
        for (0..55) |i| {
            f.draw(mo.pose(.clockwork, @as(f32, @floatFromInt(i)) / 55, 1), ground, out);
            const b = std.mem.sliceAsBytes(f.layer.pixels);
            var n: usize = 0;
            while (n < b.len) n += @intCast(std.c.write(1, b[n..].ptr, b.len - n));
        }
        return;
    }
    for (std.enums.values(mo.Idea)) |idea| {
        var all: [180]u64 = undefined;
        const m = mo.Motion{ .idea = idea, .began = 0, .answered = .{ .at = 3.5, .what = .right } };
        for (&all, 0..) |*t, i| {
            const p = m.at(@as(f32, @floatFromInt(i)) / 30);
            const a = now();
            f.draw(p, ground, out);
            t.* = now() - a;
        }
        std.mem.sort(u64, &all, {}, std.sort.asc(u64));
        std.debug.print("{s}: middle {d} us, 95 of 100 under {d} us, most {d} us\n", .{ @tagName(idea), all[90] / 1000, all[171] / 1000, all[179] / 1000 });
    }
}
