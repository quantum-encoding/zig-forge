// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

const std = @import("std");

/// argv[0] is looked up in PATH.
pub extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub extern "c" fn setsid() std.c.pid_t;

pub fn writeAll(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

/// Runs `prefix` and `rest` as one command without input and gives its exit code. What it
/// prints goes where this process's own messages go.
pub fn wait(allocator: std.mem.Allocator, prefix: []const [:0]const u8, rest: []const [:0]const u8, env: [:null]?[*:0]u8) !u8 {
    const argv = try allocator.allocSentinel(?[*:0]const u8, prefix.len + rest.len, null);
    defer allocator.free(argv);
    for (prefix, 0..) |x, i| argv[i] = x.ptr;
    for (rest, prefix.len..) |x, i| argv[i] = x.ptr;

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        const none = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        _ = std.c.dup2(none, 0);
        _ = std.c.dup2(2, 1);
        std.c.environ = env.ptr;
        _ = execvp(argv[0].?, argv.ptr);
        std.c._exit(127);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) != pid) {
        if (std.c.errno(-1) != .INTR) return error.WaitFailed;
    }
    const s: u32 = @bitCast(status);
    return if (s & 0x7f == 0) @intCast(s >> 8 & 0xff) else 128 + @as(u8, @intCast(s & 0x7f));
}
