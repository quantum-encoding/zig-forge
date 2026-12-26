// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

const std = @import("std");
const builtin = @import("builtin");

/// argv[0] is looked up in PATH.
pub extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub extern "c" fn setsid() std.c.pid_t;

/// Keeps this process's environment, with the providers' keys in it, from other processes of the
/// same user, which the commands that it runs are too. The system shows them the place where a
/// process got it, so that is emptied and `getenv` finds copies, which stay for good.
pub fn hideEnvironment(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const old = std.mem.span(entry);
        const copy = try allocator.dupeSentinel(u8, old, 0);
        std.c.environ[i] = copy.ptr;
        std.crypto.secureZero(u8, old);
    }
    // Nor may they look into its memory.
    if (builtin.os.tag == .linux) _ = std.c.prctl(@intFromEnum(std.os.linux.PR.SET_DUMPABLE), @as(c_ulong, 0));
}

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

test "the environment is for this process alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // In a child, for it lasts.
    const pid = std.c.fork();
    if (pid == 0) std.c._exit(if (hidden()) 0 else 1);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(0, status);
}

fn hidden() bool {
    // Opened before, as it can't be afterwards.
    const early = std.c.open("/proc/self/environ", .{});
    const path = std.c.getenv("PATH") orelse return false;
    const first = path[0];
    hideEnvironment(std.heap.c_allocator) catch return false;
    var buf: [4096]u8 = undefined;
    const n = std.c.read(early, &buf, buf.len);
    if (n > 0 and !std.mem.allEqual(u8, buf[0..@intCast(n)], 0)) return false;
    if (std.c.prctl(@intFromEnum(std.os.linux.PR.GET_DUMPABLE)) != 0) return false;
    return std.c.getenv("PATH").?[0] == first;
}
