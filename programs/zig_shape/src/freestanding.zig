//! Root for `zig build freestanding`: every public operation is called with runtime values from
//! an exported function, so its code is generated for freestanding targets and an OS call, libc
//! or `std.fs` use in the core fails the build.
const std = @import("std");
const shape = @import("zig_shape");

const Args = struct {
    gpa: std.mem.Allocator,
    cps: []const u32,
    levels: []u8,
    order: []u32,
    sink: usize,
};

export fn zig_shape_freestanding_unicode(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    inline for (.{ shape.segment.Graphemes, shape.segment.Words, shape.segment.Lines, shape.script.Runs }) |Iterator| {
        var it: Iterator = .{ .text = a.cps };
        while (it.next()) |_| a.sink += 1;
    }
    a.sink += shape.bidi.paragraphEnd(a.cps, 0);
    a.sink += shape.bidi.resolve(a.gpa, a.cps, .auto_ltr, a.levels) catch 0;
    shape.bidi.visualOrder(a.levels, a.order);
    const runs = shape.bidi.visualRuns(a.gpa, a.levels) catch return;
    a.sink += runs.len + (shape.bidi.mirror(a.order[0]) orelse 0);
    a.gpa.free(runs);
}
