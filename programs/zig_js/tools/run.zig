//! Run a script file and print its completion value or exception.
//! `zig-js-run [--stress] <file>`: --stress collects garbage at every allocation and poisons freed memory.
const std = @import("std");
const js = @import("zig_js");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const stress = args.len > 2 and std.mem.eql(u8, args[1], "--stress");
    const src = try std.Io.Dir.cwd().readFileAlloc(init.io, args[if (stress) 2 else 1], init.gpa, .limited(1 << 28));
    defer init.gpa.free(src);
    var poison: js.testing.Poison = .{ .child = init.gpa };
    defer poison.deinit();
    const rt = try js.Runtime.create(if (stress) poison.allocator() else init.gpa, .{ .native_stack = 4 << 20, .memory_limit = 2 << 30 });
    defer rt.destroy();
    rt.heap.stress = stress;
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
