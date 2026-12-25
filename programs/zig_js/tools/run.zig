//! Run a script file and print its completion value or exception.
const std = @import("std");
const js = @import("zig_js");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const src = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.gpa, .limited(1 << 28));
    defer init.gpa.free(src);
    const rt = try js.Runtime.create(init.gpa, .{ .native_stack = 4 << 20 });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    const r = js.evalScript(rt, src) catch |e| {
        std.debug.print("{t}: {f}\n", .{ e, rt.fmtValue(rt.exception) });
        if (rt.exception == .object) if (rt.exception.object.privateGet(rt.key(.message))) |p| std.debug.print("  {f}\n", .{rt.fmtValue(p.value)});
        return;
    };
    if (r == .string) {
        const text = try js.string.toUtf8(init.gpa, try r.string.view(rt));
        defer init.gpa.free(text);
        std.debug.print("{s}\n", .{text});
    } else std.debug.print("{f}\n", .{rt.fmtValue(r)});
    try rt.runJobs();
}
