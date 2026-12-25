//! What the process may still do once the guest runs (Linux, seccomp-bpf): a short list of
//! system calls, each only with the descriptors and requests it needs. Anything else ends
//! the process. The filter is made from the descriptors of this very machine.

const std = @import("std");
const linux = std.os.linux;

pub const Want = struct { arg: u3, value: u32 };

/// A system call that is allowed if all of `wants` hold. Descriptors and ioctl requests are
/// 32 bits wide in the kernel, so the low half of an argument is what counts.
pub const Rule = struct { call: linux.SYS, wants: [2]?Want = .{ null, null } };

pub const max_rules = 96;
const Instruction = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const max_program = 8 + max_rules * 6;

const load_word = 0x20;
const jump_equal = 0x15;
const return_constant = 0x06;
const kill_process = 0x8000_0000;
const allow = 0x7fff_0000;

pub const Program = struct {
    code: [max_program]Instruction = undefined,
    len: usize = 0,

    fn add(p: *Program, code: u16, k: u32, jt: u8, jf: u8) void {
        p.code[p.len] = .{ .code = code, .jt = jt, .jf = jf, .k = k };
        p.len += 1;
    }
};

const arch_x86_64 = 0xc000_003e;

pub fn compile(rules: []const Rule) Program {
    std.debug.assert(rules.len <= max_rules);
    var p: Program = .{};
    p.add(load_word, 4, 0, 0); // seccomp_data.arch
    p.add(jump_equal, arch_x86_64, 1, 0);
    p.add(return_constant, kill_process, 0, 0);
    for (rules) |r| {
        var steps: u8 = 1; // the return
        for (r.wants) |w| {
            if (w != null) steps += 2;
        }
        // A number with the x32 bit set equals none of these.
        p.add(load_word, 0, 0, 0);
        p.add(jump_equal, @intCast(@intFromEnum(r.call)), 0, steps);
        for (r.wants) |maybe| {
            const w = maybe orelse continue;
            steps -= 2;
            p.add(load_word, 16 + 8 * @as(u32, w.arg), 0, 0);
            p.add(jump_equal, w.value, 0, steps);
        }
        p.add(return_constant, allow, 0, 0);
    }
    p.add(return_constant, kill_process, 0, 0);
    return p;
}

pub const Error = error{SandboxFailed};

fn must(rc: usize) Error!void {
    if (linux.errno(rc) != .SUCCESS) return error.SandboxFailed;
}

/// Close every descriptor that is not in `keep`, which is sorted here.
pub fn closeOthers(keep: []linux.fd_t) Error!void {
    std.mem.sort(linux.fd_t, keep, {}, std.sort.asc(linux.fd_t));
    var from: linux.fd_t = 0;
    for (keep) |fd| {
        if (fd > from) try must(linux.close_range(from, fd - 1, .{ .UNSHARE = false, .CLOEXEC = false }));
        if (fd >= from) from = fd + 1;
    }
    try must(linux.close_range(from, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false }));
}

const Capabilities = extern struct { effective: u32 = 0, permitted: u32 = 0, inheritable: u32 = 0 };

/// For good, for every thread of the process.
pub fn enter(p: *const Program) Error!void {
    // Neither other processes of the user nor a core dump get to see the guest's memory.
    try must(linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0));
    try must(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
    const header = extern struct { version: u32, pid: i32 }{ .version = 0x2008_0522, .pid = 0 };
    const none: [2]Capabilities = @splat(.{});
    try must(linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&none)));
    const program = extern struct { len: u16, code: [*]const Instruction }{ .len = @intCast(p.len), .code = &p.code };
    // SECCOMP_SET_MODE_FILTER for all threads (TSYNC); a positive answer is a thread that could not.
    if (linux.seccomp(1, 1, &program) != 0) return error.SandboxFailed;
}

const testing = std.testing;

/// What the kernel would answer, for the few instructions used here.
fn judge(p: *const Program, arch: u32, call: u32, args: [6]u64) u32 {
    var data: [64]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], call, .little);
    std.mem.writeInt(u32, data[4..8], arch, .little);
    for (args, 0..) |a, i| std.mem.writeInt(u64, data[16 + 8 * i ..][0..8], a, .little);
    var a: u32 = 0;
    var pc: usize = 0;
    while (true) {
        const i = p.code[pc];
        pc += 1;
        switch (i.code) {
            load_word => a = std.mem.readInt(u32, data[i.k..][0..4], .little),
            jump_equal => pc += if (a == i.k) i.jt else i.jf,
            return_constant => return i.k,
            else => unreachable,
        }
    }
}

test "only the listed calls with the listed arguments pass" {
    const p = compile(&.{
        .{ .call = .futex },
        .{ .call = .ioctl, .wants = .{ .{ .arg = 0, .value = 7 }, .{ .arg = 1, .value = 0xae80 } } },
        .{ .call = .write, .wants = .{ .{ .arg = 0, .value = 1 }, null } },
    });
    const none: [6]u64 = @splat(0);
    try testing.expectEqual(allow, judge(&p, arch_x86_64, 202, none));
    try testing.expectEqual(allow, judge(&p, arch_x86_64, 16, .{ 7, 0xae80, 0, 0, 0, 0 }));
    try testing.expectEqual(allow, judge(&p, arch_x86_64, 1, .{ 1, 99, 0, 0, 0, 0 }));
    try testing.expectEqual(kill_process, judge(&p, arch_x86_64, 16, .{ 7, 0xae81, 0, 0, 0, 0 }));
    try testing.expectEqual(kill_process, judge(&p, arch_x86_64, 16, .{ 8, 0xae80, 0, 0, 0, 0 }));
    try testing.expectEqual(kill_process, judge(&p, arch_x86_64, 1, .{ 2, 0, 0, 0, 0, 0 }));
    try testing.expectEqual(kill_process, judge(&p, arch_x86_64, 59, none)); // execve
    try testing.expectEqual(kill_process, judge(&p, arch_x86_64, 202 | 0x4000_0000, none)); // x32
    try testing.expectEqual(kill_process, judge(&p, 0x4000_0003, 202, none)); // i386
}

/// In a child process: enter the sandbox, then make one system call. Returns the wait status.
fn live(call: linux.SYS, a: usize, b: usize) !i32 {
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return error.ForkFailed;
    if (pid == 0) {
        const p = compile(&.{
            .{ .call = .exit_group },
            .{ .call = .getppid },
            .{ .call = .dup, .wants = .{ .{ .arg = 0, .value = 2 }, null } },
        });
        enter(&p) catch linux.exit_group(99);
        _ = linux.syscall2(call, a, b);
        linux.exit_group(7);
    }
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(@intCast(pid), &status, 0)) == .INTR) {}
    return status;
}

test "the kernel holds the process to it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const exited_7: i32 = 7 << 8;
    const killed: i32 = @intFromEnum(linux.SIG.SYS); // by SIGSYS; the core-dump bit is 0x80
    try testing.expectEqual(exited_7, try live(.getppid, 0, 0));
    try testing.expectEqual(exited_7, try live(.dup, 2, 0));
    try testing.expectEqual(killed, (try live(.dup, 1, 0)) & 0x7f);
    try testing.expectEqual(killed, (try live(.getpid, 0, 0)) & 0x7f);
    try testing.expectEqual(killed, (try live(.open, @intFromPtr("/etc/passwd"), 0)) & 0x7f);
    try testing.expectEqual(killed, (try live(.socket, 2, 1)) & 0x7f);
}
