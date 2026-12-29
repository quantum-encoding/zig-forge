//! `zig build screen -- [PAGE [CPUS [COLUMNS ROWS [uncounted]]]]`: a page of a made-up machine, once,
//! without taking the terminal over.

const std = @import("std");
const tui = @import("zig_tui");
const State = @import("state.zig").State;
const pages = @import("pages.zig");
const made = @import("testing.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    const a = std.heap.smp_allocator;
    var args = init.args.iterate();
    _ = args.next();
    var n = [_]u16{ 1, 16, 160, 45 };
    for (&n) |*x| x.* = std.fmt.parseInt(u16, args.next() orelse break, 10) catch return error.Usage;
    const kind: made.Kind = if (args.next() != null) .uncounted else .full;
    var s: State = .init(a);
    s.pid = 77;
    for (100..260) |t| try s.add(try made.sample(a, n[1], t, kind));
    _ = s.key(.char('0' + @as(u21, n[0])));
    var b = try tui.Buffer.init(a, n[2], n[3]);
    pages.render(&b, &s);
    var r = tui.Renderer.init(a);
    try r.render(&b);
    tui.platform.writeAll(1, "\x1b[0m\n") catch {};
}
