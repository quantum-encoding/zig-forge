const std = @import("std");

/// Run `f` on a thread with room for the deepest page the parser lets through.
pub fn run(comptime f: anytype, args: anytype) @TypeOf(@call(.auto, f, args)) {
    const R = @TypeOf(@call(.auto, f, args));
    const Job = struct {
        args: @TypeOf(args),
        result: R = undefined,
        fn go(j: *@This()) void {
            j.result = @call(.auto, f, j.args);
        }
    };
    var j: Job = .{ .args = args };
    const t = std.Thread.spawn(.{ .stack_size = 64 << 20 }, Job.go, .{&j}) catch return error.OutOfMemory;
    t.join();
    return j.result;
}
