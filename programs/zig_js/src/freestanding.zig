//! Compiled for freestanding targets so that any use of an operating system, libc or
//! `std.Io` in the engine fails the build.
const js = @import("root.zig");

export fn zig_js_check(rt: *js.Runtime, src: [*]const u8, len: usize) bool {
    rt.enter();
    defer rt.leave();
    _ = js.evalScript(rt, src[0..len]) catch return false;
    rt.runJobs() catch return false;
    return true;
}
