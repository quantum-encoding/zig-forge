//! Notice ^C and its kin instead of ending at once: a set of files half written, or a
//! terminal left without echo, must be put right first.

const std = @import("std");
const builtin = @import("builtin");

/// Between `start` and `stop`, a signal to end only sets a flag. One at a time.
pub const Watch = struct {
    before: if (posix) [signals.len]std.c.Sigaction else void,

    pub fn start() Watch {
        flag.store(false, .monotonic);
        var watch: Watch = undefined;
        if (builtin.os.tag == .windows) {
            _ = SetConsoleCtrlHandler(&onWindows, 1);
        } else if (posix) {
            // Without SA_RESTART, so that a read that waits comes back.
            const act: std.c.Sigaction = .{ .handler = .{ .handler = &onPosix }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
            for (signals, &watch.before) |signal, *before| _ = std.c.sigaction(signal, &act, before);
            // One that was ignored, as under nohup, stays ignored.
            for (signals, &watch.before) |signal, *before| {
                if (before.handler.handler == std.c.SIG.IGN) _ = std.c.sigaction(signal, before, null);
            }
        }
        return watch;
    }

    pub fn stop(watch: *const Watch) void {
        if (builtin.os.tag == .windows) {
            _ = SetConsoleCtrlHandler(&onWindows, 0);
        } else if (posix) {
            for (signals, &watch.before) |signal, *before| _ = std.c.sigaction(signal, before, null);
        }
    }

    pub fn seen(_: *const Watch) bool {
        return flag.load(.monotonic);
    }
};

const posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;
const signals = if (posix) [_]std.c.SIG{ .INT, .TERM, .HUP } else [_]u8{};

var flag: std.atomic.Value(bool) = .init(false);

fn onPosix(_: std.c.SIG) callconv(.c) void {
    flag.store(true, .monotonic);
}

extern "kernel32" fn SetConsoleCtrlHandler(?*const fn (u32) callconv(.winapi) i32, i32) callconv(.winapi) i32;

fn onWindows(_: u32) callconv(.winapi) i32 {
    flag.store(true, .monotonic);
    return 1;
}

test "a signal to end is noticed, and the way it was handled comes back" {
    if (!posix) return error.SkipZigTest;
    const outer = Watch.start();
    defer outer.stop();
    {
        const watch = Watch.start();
        defer watch.stop();
        try std.testing.expect(!watch.seen());
        _ = std.c.raise(.TERM);
        try std.testing.expect(watch.seen());
    }
    _ = std.c.raise(.TERM);
    try std.testing.expect(outer.seen());
}
