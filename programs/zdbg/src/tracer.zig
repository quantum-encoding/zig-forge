//! Linux's ptrace: starting or attaching to processes, waiting for what they do, and reading
//! and changing them. Used by ztrace and zdbg; the library does not need it.
//!
//! Every process is attached with PTRACE_SEIZE, where a stop by job control can be told from
//! a signal. A process may be killed at any moment, so that each request can fail with
//! `error.Gone`; `wait` then reports its end.

const std = @import("std");
const zdbg = @import("zdbg");
const linux = std.os.linux;
const PTRACE = linux.PTRACE;
const Call = zdbg.trace.Call;
const Return = zdbg.trace.Return;

pub const Pid = i32;

pub const Error = error{ Gone, NotPermitted, Unexpected };

const EINTR = 4;
const ESRCH = 3;

/// The result, or null and the error number.
fn checked(r: usize, number: *u32) ?usize {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) {
        number.* = @intCast(-s);
        return null;
    }
    return r;
}

fn request(op: u32, pid: Pid, addr: usize, data: usize) Error!usize {
    var n: u32 = 0;
    return checked(linux.ptrace(op, pid, addr, data, 0), &n) orelse switch (n) {
        ESRCH => error.Gone,
        1, 13 => error.NotPermitted,
        else => error.Unexpected,
    };
}

pub const Options = struct {
    /// Also trace the processes and threads that a traced one starts.
    follow: bool = true,
    /// Report also when a child of vfork no longer uses the memory of its parent.
    vfork_done: bool = false,
    /// Kill the processes when the tracer ends.
    kill: bool = true,

    fn bits(o: Options) usize {
        var x: usize = PTRACE.O.TRACESYSGOOD | PTRACE.O.TRACEEXEC;
        if (o.follow) x |= PTRACE.O.TRACEFORK | PTRACE.O.TRACEVFORK | PTRACE.O.TRACECLONE;
        if (o.vfork_done) x |= PTRACE.O.TRACEVFORKDONE;
        if (o.kill) x |= PTRACE.O.EXITKILL;
        return x;
    }
};

pub const Child = struct {
    pid: Pid,
    /// The child writes the error number of execve here; closed when that worked.
    failure: i32,

    /// Why the program could not be started, once the child has ended.
    pub fn execError(c: Child) ?u32 {
        var x: [4]u8 = undefined;
        const n = linux.read(c.failure, &x, x.len);
        _ = linux.close(c.failure);
        return if (n == 4) std.mem.readInt(u32, &x, .little) else null;
    }
};

/// Starts a program, which is traced from before its execve on. The first event is
/// `.stopped`.
pub fn start(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, o: Options, fixed: bool) Error!Child {
    var ready: [2]i32 = undefined;
    var failure: [2]i32 = undefined;
    var n: u32 = 0;
    if (checked(linux.pipe2(&ready, .{ .CLOEXEC = true }), &n) == null) return error.Unexpected;
    if (checked(linux.pipe2(&failure, .{ .CLOEXEC = true }), &n) == null) return error.Unexpected;
    const r = checked(linux.fork(), &n) orelse return error.Unexpected;
    if (r == 0) {
        // Without the writing end, the end of the tracer ends the wait below.
        _ = linux.close(ready[1]);
        const no_randomize = 0x0040000;
        if (fixed) _ = linux.syscall1(.personality, no_randomize);
        var b: [1]u8 = undefined;
        while (true) {
            var e: u32 = 0;
            const got = checked(linux.read(ready[0], &b, 1), &e) orelse if (e == EINTR) continue else linux.exit(127);
            if (got == 0) linux.exit(127);
            break;
        }
        const e = linux.execve(path, argv, envp);
        var x: [4]u8 = undefined;
        std.mem.writeInt(u32, &x, @intCast(-@as(isize, @bitCast(e))), .little);
        _ = linux.write(failure[1], &x, x.len);
        linux.exit(127);
    }
    const pid: Pid = @intCast(r);
    _ = linux.close(ready[0]);
    _ = linux.close(failure[1]);
    errdefer {
        _ = linux.kill(pid, .KILL);
        var s: i32 = 0;
        _ = linux.wait4(pid, &s, 0x40000000, null);
    }
    _ = try request(PTRACE.SEIZE, pid, 0, o.bits());
    _ = try request(PTRACE.INTERRUPT, pid, 0, 0);
    _ = linux.write(ready[1], "x", 1);
    _ = linux.close(ready[1]);
    return .{ .pid = pid, .failure = failure[0] };
}

pub fn attach(pid: Pid, o: Options) Error!void {
    _ = try request(PTRACE.SEIZE, pid, 0, o.bits());
    _ = try request(PTRACE.INTERRUPT, pid, 0, 0);
}

pub fn interrupt(pid: Pid) Error!void {
    _ = try request(PTRACE.INTERRUPT, pid, 0, 0);
}

/// Whether the kernel has a SIGTRAP for a stopped thread that it has not reported: a stop
/// that was asked for comes first when the thread has just run into a breakpoint.
pub fn trapWaits(pid: Pid) bool {
    var b: [16][128]u8 align(8) = undefined;
    var args: extern struct { off: u64, flags: u32 = 0, nr: i32 } = .{ .off = 0, .nr = b.len };
    // Anybody can send more signals meanwhile.
    while (args.off < 1 << 20) {
        const n = request(PTRACE.PEEKSIGINFO, pid, @intFromPtr(&args), @intFromPtr(&b)) catch return false;
        // siginfo: number, errno, code. Those of the kernel have a code above 0.
        for (b[0..n]) |*x| if (std.mem.readInt(u32, x[0..4], .little) == 5 and std.mem.readInt(i32, x[8..12], .little) > 0) return true;
        if (n < b.len) return false;
        args.off += n;
    }
    return false;
}

/// The process has to be stopped. `signal` is delivered to it, 0 for none.
pub fn detach(pid: Pid, signal: u32) Error!void {
    _ = try request(PTRACE.DETACH, pid, 0, signal);
}

pub const How = enum(u32) {
    cont = PTRACE.CONT,
    /// Until the next start or end of a system call.
    calls = PTRACE.SYSCALL,
    step = PTRACE.SINGLESTEP,
    /// Stay stopped, as job control wants, but notice when that ends.
    listen = PTRACE.LISTEN,
};

pub fn go(pid: Pid, how: How, signal: u32) Error!void {
    _ = try request(@backingInt(how), pid, 0, signal);
}

pub const What = union(enum) {
    /// The stop after start, attach or interrupt, and the first one of a new process.
    stopped,
    /// Stopped by job control. Go on with `.listen`.
    group_stop: u32,
    enter: struct { arch: zdbg.machine.Arch, call: Call },
    leave: Return,
    /// About to get a signal, which `go` passes on. Breakpoints and steps arrive as SIGTRAP.
    signal: struct { number: u32, info: [128]u8 },
    /// Started a process or thread.
    child: Pid,
    /// Started one that runs in the memory of this one, which waits for it.
    vfork: Pid,
    /// The child of vfork has its own memory or is gone.
    vfork_done,
    /// Runs another program. Other threads are gone; the number is what this one had.
    exec: Pid,
    exited: u8,
    killed: struct { signal: u32, core: bool },
};

pub const Event = struct { pid: Pid, what: What };

/// For a signal handler: ends a `wait` with `error.Interrupted`.
pub var interrupted: std.atomic.Value(bool) = .init(false);

/// The next event of any traced process, or null when there are none left. With `poll` it
/// also returns null when nothing has happened.
pub fn wait(pid: Pid, poll: bool) (Error || error{Interrupted})!?Event {
    while (true) {
        if (!poll and interrupted.swap(false, .acquire)) return error.Interrupted;
        var s: i32 = 0;
        var n: u32 = 0;
        const all = 0x40000000; // __WALL: threads too
        const r = checked(linux.wait4(pid, &s, @as(u32, all) | @intFromBool(poll), null), &n) orelse switch (n) {
            EINTR => continue,
            10 => return null,
            else => return error.Unexpected,
        };
        if (r == 0) return null;
        const what = decode(@intCast(r), @bitCast(s)) catch |e| switch (e) {
            error.Gone => continue,
            else => return e,
        } orelse {
            go(@intCast(r), .cont, 0) catch {};
            continue;
        };
        return .{ .pid = @intCast(r), .what = what };
    }
}

fn decode(pid: Pid, s: u32) Error!?What {
    if (s & 0x7f == 0) return .{ .exited = @truncate(s >> 8) };
    if (s & 0xff != 0x7f) return .{ .killed = .{ .signal = s & 0x7f, .core = s & 0x80 != 0 } };
    const signal = s >> 8 & 0xff;
    switch (s >> 16) {
        0 => {},
        PTRACE.EVENT.STOP => return switch (signal) {
            19, 20, 21, 22 => .{ .group_stop = signal },
            else => .stopped,
        },
        PTRACE.EVENT.VFORK => return .{ .vfork = try message(pid) },
        PTRACE.EVENT.VFORK_DONE => return .vfork_done,
        PTRACE.EVENT.FORK, PTRACE.EVENT.CLONE => return .{ .child = try message(pid) },
        PTRACE.EVENT.EXEC => return .{ .exec = try message(pid) },
        else => return null,
    }
    if (signal != 0x85) {
        var info: [128]u8 = undefined;
        _ = try request(PTRACE.GETSIGINFO, pid, 0, @intFromPtr(&info));
        return .{ .signal = .{ .number = signal, .info = info } };
    }
    // struct ptrace_syscall_info: op, architecture, pc, sp, and then the number and the
    // arguments, or the result and whether it is an error.
    var b: [88]u8 align(8) = @splat(0);
    _ = try request(PTRACE.GET_SYSCALL_INFO, pid, b.len, @intFromPtr(&b));
    switch (b[0]) {
        1 => {
            var c: Call = .{ .number = std.mem.readInt(u64, b[24..32], .little), .args = undefined, .sp = std.mem.readInt(u64, b[16..24], .little) };
            for (&c.args, 0..) |*a, i| a.* = std.mem.readInt(u64, b[32 + i * 8 ..][0..8], .little);
            return .{ .enter = .{
                .arch = switch (std.mem.readInt(u32, b[4..8], .little)) {
                    0xc000003e => .x86_64,
                    0xc00000b7 => .aarch64,
                    else => .other,
                },
                .call = c,
            } };
        },
        2 => return .{ .leave = .{ .value = std.mem.readInt(i64, b[24..32], .little), .failed = b[32] != 0 } },
        else => return .stopped,
    }
}

fn message(pid: Pid) Error!Pid {
    var x: u64 = 0;
    _ = try request(PTRACE.GETEVENTMSG, pid, 0, @intFromPtr(&x));
    return @bitCast(@as(u32, @truncate(x)));
}

/// The registers as the kernel has them, to be given back by `setRegisters`.
pub const Raw = struct {
    b: [272]u8 align(8) = undefined,
    len: usize = 0,

    pub fn registers(r: *const Raw) zdbg.machine.Registers {
        return zdbg.machine.fromLinux(native, r.b[0..r.len]).?;
    }

    pub fn setPc(r: *Raw, pc: u64) void {
        std.mem.writeInt(u64, r.b[if (native == .aarch64) 256 else 128..][0..8], pc, .little);
    }
};

pub const native: zdbg.machine.Arch = switch (@import("builtin").cpu.arch) {
    .x86_64 => .x86_64,
    .aarch64 => .aarch64,
    else => @compileError("no support for this processor"),
};

const NT_PRSTATUS = 1;

pub fn rawRegisters(pid: Pid) Error!Raw {
    var r: Raw = .{};
    var v: std.posix.iovec = .{ .base = &r.b, .len = r.b.len };
    _ = try request(PTRACE.GETREGSET, pid, NT_PRSTATUS, @intFromPtr(&v));
    // A 32-bit program has others.
    if (zdbg.machine.fromLinux(native, r.b[0..v.len]) == null) return error.Unexpected;
    r.len = v.len;
    return r;
}

pub fn setRegisters(pid: Pid, r: *const Raw) Error!void {
    var v: std.posix.iovec_const = .{ .base = &r.b, .len = r.len };
    _ = try request(PTRACE.SETREGSET, pid, NT_PRSTATUS, @intFromPtr(&v));
}

pub fn vectors(pid: Pid) ?[32][16]u8 {
    const NT_PRFPREG = 2;
    var b: [544]u8 align(16) = undefined;
    var v: std.posix.iovec = .{ .base = &b, .len = b.len };
    _ = request(PTRACE.GETREGSET, pid, NT_PRFPREG, @intFromPtr(&v)) catch return null;
    return zdbg.machine.vectorsFromLinux(native, b[0..v.len]);
}

/// Where the thread's own variables are.
pub fn threadPointer(pid: Pid, raw: *const Raw) ?u64 {
    if (native == .x86_64) return std.mem.readInt(u64, raw.b[21 * 8 ..][0..8], .little);
    const NT_ARM_TLS = 0x401;
    var x: [2]u64 = undefined;
    var v: std.posix.iovec = .{ .base = @ptrCast(&x), .len = 16 };
    _ = request(PTRACE.GETREGSET, pid, NT_ARM_TLS, @intFromPtr(&v)) catch return null;
    return if (v.len >= 8) x[0] else null;
}

/// The memory of a process. `pid` has to stay where it is.
pub fn memory(pid: *const Pid) zdbg.machine.Memory {
    return .{
        .ctx = @constCast(pid),
        .readFn = struct {
            fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
                const p: *const Pid = @ptrCast(@alignCast(ctx));
                const local = [_]std.posix.iovec{.{ .base = out.ptr, .len = out.len }};
                // The address is the other process's and may be zero, which the type of std's
                // function does not allow.
                const remote = [2]u64{ addr, out.len };
                return linux.syscall6(.process_vm_readv, @as(u32, @bitCast(p.*)), @intFromPtr(&local), 1, @intFromPtr(&remote), 1, 0) == out.len;
            }
        }.read,
    };
}

/// Writes also where the process may not, as for a breakpoint.
pub fn write(pid: Pid, addr: u64, data: []const u8) Error!void {
    var name: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&name, "/proc/{d}/mem", .{pid}, 0) catch return error.Unexpected;
    var n: u32 = 0;
    const fd: i32 = @intCast(checked(linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0), &n) orelse return if (n == 2) error.Gone else error.NotPermitted);
    defer _ = linux.close(fd);
    const at = std.math.cast(i64, addr) orelse return error.Unexpected;
    const r = checked(linux.pwrite(fd, data.ptr, data.len, at), &n) orelse return if (n == ESRCH) error.Gone else error.Unexpected;
    if (r != data.len) return error.Unexpected;
}

test "a program from its start to its end" {
    const argv = [_:null]?[*:0]const u8{ "test", "-n", "" };
    const envp = [_:null]?[*:0]const u8{};
    const c = try start("/usr/bin/test", &argv, &envp, .{}, true);
    var execs: usize = 0;
    var code: ?u8 = null;
    var inside = false;
    while (try wait(c.pid, false)) |e| {
        switch (e.what) {
            .enter => |x| {
                try std.testing.expect(!inside);
                inside = true;
                try std.testing.expectEqual(native, x.arch);
            },
            .leave => inside = false,
            .exec => {
                execs += 1;
                const raw = try rawRegisters(e.pid);
                const r = raw.registers();
                // The first instruction of the dynamic linker, and argc on the stack.
                try std.testing.expectEqual(3, memory(&c.pid).int(r.sp(), 8).?);
                var code_bytes: [4]u8 = undefined;
                try std.testing.expect(memory(&c.pid).read(r.pc(), &code_bytes));
                // Code is read-only for the program and not for its tracer.
                try write(c.pid, r.pc(), "\x01\x02\x03\x04");
                var again: [4]u8 = undefined;
                try std.testing.expect(memory(&c.pid).read(r.pc(), &again));
                try std.testing.expectEqualSlices(u8, "\x01\x02\x03\x04", &again);
                try write(c.pid, r.pc(), &code_bytes);
                try std.testing.expect(!memory(&c.pid).read(0, &again));
                try setRegisters(e.pid, &raw);
            },
            .exited => |x| {
                code = x;
                break;
            },
            else => {},
        }
        try go(e.pid, .calls, 0);
    }
    try std.testing.expectEqual(1, execs);
    try std.testing.expectEqual(1, code.?);
    try std.testing.expectEqual(null, c.execError());
    try std.testing.expectError(error.Gone, rawRegisters(c.pid));
}

test "a program that is not there" {
    const argv = [_:null]?[*:0]const u8{"x"};
    const envp = [_:null]?[*:0]const u8{};
    const c = try start("/nonexistent/x", &argv, &envp, .{}, false);
    while (try wait(c.pid, false)) |e| switch (e.what) {
        .exited => |x| {
            try std.testing.expectEqual(127, x);
            break;
        },
        else => try go(e.pid, .cont, 0),
    };
    try std.testing.expectEqual(2, c.execError().?);
}
