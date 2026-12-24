//! Random bytes for keys, nonces and codes: from the system, or an error. There is no fallback,
//! and a system this file does not know is refused when compiling.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Error = error{EntropyUnavailable};

/// Fill all of `buf`. After an error nothing in it may be used.
pub fn fill(buf: []u8) Error!void {
    if (builtin.os.tag == .linux) {
        // Asked of the kernel: the C library's arc4random_buf cannot report a failure.
        var rest = buf;
        while (rest.len > 0) {
            const rc = linux.getrandom(rest.ptr, rest.len, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0 or rc > rest.len) return error.EntropyUnavailable,
                .INTR => continue,
                else => return error.EntropyUnavailable,
            }
            rest = rest[rc..];
        }
    } else if (builtin.os.tag == .windows) {
        const system_preferred = 2;
        var rest = buf;
        while (rest.len > 0) {
            const n: u32 = @intCast(@min(rest.len, 1 << 30));
            if (bcrypt.BCryptGenRandom(null, rest.ptr, n, system_preferred) != 0) return error.EntropyUnavailable;
            rest = rest[n..];
        }
    } else if (@TypeOf(std.c.arc4random_buf) != void) {
        // macOS and the BSDs, where it is fed by the kernel and does not fail.
        if (buf.len > 0) std.c.arc4random_buf(buf.ptr, buf.len);
    } else @compileError("no source of random bytes is known for " ++ @tagName(builtin.os.tag));
}

const bcrypt = struct {
    extern "bcrypt" fn BCryptGenRandom(algorithm: ?*anyopaque, buf: [*]u8, len: u32, flags: u32) callconv(.winapi) i32;
};

/// For tests: run `f` in a process of its own whose kernel refuses random bytes, and expect it to
/// fail with `EntropyUnavailable`. Linux only.
pub fn expectRefusal(comptime f: fn () anyerror!void) !void {
    if (!builtin.is_test) @compileError("for tests only");
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        refuseHere() catch std.c._exit(3);
        // The refusal itself is checked first, or the test would prove nothing.
        var byte: [1]u8 = undefined;
        if (linux.errno(linux.getrandom(&byte, 1, 0)) != .PERM) std.c._exit(3);
        f() catch |e| std.c._exit(if (e == error.EntropyUnavailable) 0 else 2);
        std.c._exit(1);
    }
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    switch (status) {
        0 => {},
        1 << 8 => return error.WentOnWithoutRandomness,
        2 << 8 => return error.AnotherError,
        3 << 8 => return error.CouldNotRefuseRandomness,
        else => return error.Crashed,
    }
}

fn refuseHere() !void {
    const Step = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const steps = [_]Step{
        .{ .code = 0x20, .k = 0 }, // the call's number
        .{ .code = 0x15, .jf = 1, .k = @intCast(@intFromEnum(linux.SYS.getrandom)) },
        .{ .code = 0x06, .k = 0x00050000 | 1 }, // EPERM
        .{ .code = 0x06, .k = 0x7fff0000 }, // allowed
    };
    const program: extern struct { len: c_ushort, steps: [*]const Step } = .{ .len = steps.len, .steps = &steps };
    const no_new_privs = 38;
    if (linux.prctl(no_new_privs, 1, 0, 0, 0) != 0) return error.Refused;
    if (linux.syscall3(.seccomp, 1, 0, @intFromPtr(&program)) != 0) return error.Refused;
}

test "random bytes differ, and there are none without the system" {
    var a: [300]u8 = @splat(0);
    var b: [300]u8 = @splat(0);
    try fill(&a);
    try fill(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try std.testing.expect(!std.mem.allEqual(u8, a[268..], 0));
    try fill(&.{});
    try expectRefusal(struct {
        fn f() !void {
            var c: [32]u8 = undefined;
            try fill(&c);
        }
    }.f);
}
