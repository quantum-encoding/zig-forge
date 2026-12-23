//! Draw with the mouse; every event is printed. Escape clears, Command-Q closes.

const std = @import("std");
const zwin = @import("zwin");
const zr = @import("zraster");

const Paint = struct {
    points: [4096][2]f32 = undefined,
    n: usize = 0,
    down: bool = false,

    pub fn event(p: *Paint, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .motion => |m| if (p.down) p.add(m.x, m.y),
            .button => |b| {
                std.debug.print("button {d} {s} {d:.1},{d:.1} clicks {d}\n", .{ b.button, if (b.pressed) "down" else "up", b.x, b.y, b.clicks });
                p.down = b.pressed;
                if (b.pressed) p.add(b.x, b.y);
            },
            .key => |k| {
                std.debug.print("key {x} '{s}' {s}\n", .{ k.sym, k.text, if (k.pressed) "down" else "up" });
                if (k.sym == zwin.sym.escape) p.n = 0;
            },
            .close => w.close(),
            else => std.debug.print("{any}\n", .{e}),
        }
        w.requestFrame();
    }

    fn add(p: *Paint, x: f32, y: f32) void {
        p.points[p.n % p.points.len] = .{ x, y };
        p.n += 1;
    }

    pub fn draw(p: *Paint, _: zwin.Window, f: zwin.Frame) !void {
        @memset(f.surface.pixels, 0xff14161a);
        for (p.points[0..@min(p.n, p.points.len)], 0..) |q, i| {
            const r: i32 = @intFromFloat(6 * f.scale);
            const x: i32 = @intFromFloat(q[0] * f.scale);
            const y: i32 = @intFromFloat(q[1] * f.scale);
            const box = zr.Rect.init(x - r, y - r, 2 * r, 2 * r).intersect(f.surface.bounds());
            if (box.isEmpty()) continue;
            for (@intCast(box.y)..@intCast(box.y + box.h)) |yy| {
                for (@intCast(box.x)..@intCast(box.x + box.w)) |xx| {
                    const dx = @as(i32, @intCast(xx)) - x;
                    const dy = @as(i32, @intCast(yy)) - y;
                    if (dx * dx + dy * dy < r * r) f.surface.set(@intCast(xx), @intCast(yy), 0xffff9040 -% @as(u32, @intCast(i % 128)));
                }
            }
        }
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.skip();
    const background = if (args.next()) |a| std.mem.eql(u8, a, "--background") else false;
    var paint = Paint{};
    try zwin.run(std.heap.c_allocator, .{ .title = "zwin paint", .width = 720, .height = 480, .background = background }, .from(&paint));
}
