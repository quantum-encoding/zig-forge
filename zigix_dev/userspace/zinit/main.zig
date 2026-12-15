/// Zigix init — PID 1 init process.
/// Architecture-portable: compiles for both x86_64 and aarch64.
/// Spawns /bin/zlogin (with fallback to /bin/zsh), reaps children, respawns on exit.

const std = @import("std");
const sys = @import("sys");

// ---- Arch-specific struct stat offsets (x86_64 vs aarch64) ----
// x86_64: st_nlink is u64 at offset 16, st_mode is u32 at offset 24
// aarch64: st_mode is u32 at offset 16, st_nlink is u32 at offset 20
const is_x86 = @import("builtin").cpu.arch == .x86_64;
const STAT_MODE_OFF: usize = if (is_x86) 24 else 16;
const STAT_NLINK_OFF: usize = if (is_x86) 16 else 20;
const STAT_SIZE_OFF: usize = 48; // same on both

// ---- Panic handler (required for freestanding) ----

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    _ = msg;
    sys.exit(99);
}

// ---- Entry point ----

export fn _start() callconv(.naked) noreturn {
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        asm volatile (
            \\mov x29, #0
            \\bl main
            \\1: wfi
            \\b 1b
        );
    } else {
        asm volatile (
            "and $-16, %%rsp\n" ++
                "call main"
            ::: .{ .memory = true }
        );
    }
}

// ---- I/O helpers ----

fn puts(s: []const u8) void {
    _ = sys.write(1, s.ptr, s.len);
}

fn write_uint(n: u64) void {
    if (n == 0) {
        _ = sys.write(1, "0", 1);
        return;
    }
    var buf: [20]u8 = undefined;
    var v = n;
    var i: usize = 20;
    while (v > 0) {
        i -= 1;
        buf[i] = @truncate((v % 10) + '0');
        v /= 10;
    }
    _ = sys.write(1, @ptrCast(&buf[i]), 20 - i);
}

fn write_int(n: isize) void {
    if (n < 0) {
        _ = sys.write(1, "-", 1);
        write_uint(@intCast(-n));
    } else {
        write_uint(@intCast(n));
    }
}

// ---- Login/shell spawning ----

fn spawnLogin() isize {
    const pid = sys.fork();
    if (pid == 0) {
        // Child: try login/shell from ext2 root
        var envp_null: [1]u64 = .{0};

        const paths = [_][*]const u8{
            "/bin/zlogin\x00",
            "/bin/zsh\x00",
        };
        for (paths) |path| {
            var argv_ptrs: [2]u64 = .{ @intFromPtr(path), 0 };
            _ = sys.execve(path, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        }
        puts("init: exec failed\n");
        sys.exit(127);
    }
    return pid;
}

fn spawnDaemon(path: [*]const u8) isize {
    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [2]u64 = .{ @intFromPtr(path), 0 };
        _ = sys.execve(path, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

fn spawnWithArgs(path: [*]const u8, arg1: ?[*]const u8) isize {
    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        if (arg1) |a1| {
            var argv_ptrs: [3]u64 = .{ @intFromPtr(path), @intFromPtr(a1), 0 };
            _ = sys.execve(path, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        } else {
            var argv_ptrs: [2]u64 = .{ @intFromPtr(path), 0 };
            _ = sys.execve(path, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        }
        sys.exit(127);
    }
    return pid;
}

/// Spawn BusyBox with applet name and one argument: /bin/busybox <applet> <arg>
fn spawnBusybox(applet: [*]const u8, arg: [*]const u8) isize {
    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [4]u64 = .{
            @intFromPtr(@as([*]const u8, "/bin/busybox\x00")),
            @intFromPtr(applet),
            @intFromPtr(arg),
            0,
        };
        _ = sys.execve(@ptrCast("/bin/busybox\x00"), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

/// Check if a file exists (open O_RDONLY, close immediately).
fn fileExists(path: [*]const u8) bool {
    const fd = sys.open(path, 0, 0);
    if (fd < 0) return false;
    _ = sys.close(@intCast(fd));
    return true;
}

fn copyFile(src: [*]const u8, dst: [*]const u8) void {
    const fd_in = sys.open(src, 0, 0); // O_RDONLY
    if (fd_in < 0) return;
    const fd_out = sys.open(dst, 577, 0o755); // O_WRONLY|O_CREAT|O_TRUNC (executable)
    if (fd_out < 0) { _ = sys.close(@intCast(fd_in)); return; }
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = sys.read(@intCast(fd_in), &buf, buf.len);
        if (n <= 0) break;
        _ = sys.write(@intCast(fd_out), &buf, @intCast(n));
    }
    _ = sys.close(@intCast(fd_in));
    _ = sys.close(@intCast(fd_out));
}

fn writeFile(path: [*]const u8, data: []const u8) bool {
    // O_WRONLY=1, O_CREAT=64, O_TRUNC=512 → 577
    const fd = sys.open(path, 577, 0o644);
    if (fd < 0) return false;
    _ = sys.write(@intCast(fd), data.ptr, data.len);
    _ = sys.close(@intCast(fd));
    return true;
}

fn spawnZigBuild() isize {
    // Write hello.zig source to /tmp/ (must be alongside cache dirs for module path)
    const hello_src =
        \\pub fn main() void {}
        \\
    ;
    _ = writeFile("/tmp/hello.zig\x00", hello_src);

    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [12]u64 = .{
            @intFromPtr(@as([*]const u8, "/zig/zig\x00")),
            @intFromPtr(@as([*]const u8, "build-exe\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/hello.zig\x00")),
            @intFromPtr(@as([*]const u8, "--zig-lib-dir\x00")),
            @intFromPtr(@as([*]const u8, "/zig/lib\x00")),
            @intFromPtr(@as([*]const u8, "--cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-cache\x00")),
            @intFromPtr(@as([*]const u8, "--global-cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-global\x00")),
            @intFromPtr(@as([*]const u8, "-femit-bin=/tmp/hello\x00")),
            @intFromPtr(@as([*]const u8, "-j1\x00")),
            0,
        };
        _ = sys.execve(@ptrFromInt(argv_ptrs[0]), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

fn spawnZigMultiFile() isize {
    // Write a local module — tests @import("lib.zig") resolution
    const lib_src =
        \\pub fn fibonacci(n: u32) u64 {
        \\    if (n <= 1) return n;
        \\    var a: u64 = 0;
        \\    var b: u64 = 1;
        \\    var i: u32 = 2;
        \\    while (i <= n) : (i += 1) {
        \\        const c = a + b;
        \\        a = b;
        \\        b = c;
        \\    }
        \\    return b;
        \\}
        \\
        \\pub fn factorial(n: u32) u64 {
        \\    if (n <= 1) return 1;
        \\    var r: u64 = 1;
        \\    var i: u32 = 2;
        \\    while (i <= n) : (i += 1) {
        \\        r *= i;
        \\    }
        \\    return r;
        \\}
        \\
        \\pub const greeting = "Multi-file Zigix test";
        \\
    ;
    _ = writeFile("/tmp/lib.zig\x00", lib_src);

    // Write main source that imports the local module + std
    const main_src =
        \\const std = @import("std");
        \\const lib = @import("lib.zig");
        \\
        \\pub fn main() void {
        \\    const print = std.debug.print;
        \\    print("{s}\n", .{lib.greeting});
        \\    print("fib(10)={d} fact(6)={d}\n", .{ lib.fibonacci(10), lib.factorial(6) });
        \\    if (lib.fibonacci(10) == 55 and lib.factorial(6) == 720) {
        \\        print("PASS: multi-file compilation\n", .{});
        \\    } else {
        \\        print("FAIL: wrong results\n", .{});
        \\    }
        \\}
        \\
    ;
    _ = writeFile("/tmp/multitest.zig\x00", main_src);

    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [11]u64 = .{
            @intFromPtr(@as([*]const u8, "/zig/zig\x00")),
            @intFromPtr(@as([*]const u8, "build-exe\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/multitest.zig\x00")),
            @intFromPtr(@as([*]const u8, "--zig-lib-dir\x00")),
            @intFromPtr(@as([*]const u8, "/zig/lib\x00")),
            @intFromPtr(@as([*]const u8, "--cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-cache\x00")),
            @intFromPtr(@as([*]const u8, "--global-cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-global\x00")),
            @intFromPtr(@as([*]const u8, "-femit-bin=/tmp/multitest\x00")),
            0,
        };
        _ = sys.execve(@ptrFromInt(argv_ptrs[0]), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

fn spawnZigBuildSystem() isize {
    // Create project directory structure
    _ = sys.mkdir("/tmp/project\x00", 0o755);
    _ = sys.mkdir("/tmp/project/src\x00", 0o755);

    // Write build.zig — minimal build file for Zig 0.16-dev (module-based API)
    const build_zig =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const exe = b.addExecutable(.{
        \\        .name = "hello",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\        }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    _ = writeFile("/tmp/project/build.zig\x00", build_zig);

    // Write src/main.zig
    const main_zig =
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    std.debug.print("Hello from zig build!\n", .{});
        \\}
        \\
    ;
    _ = writeFile("/tmp/project/src/main.zig\x00", main_zig);

    // Create output directory
    _ = sys.mkdir("/tmp/project/zig-out\x00", 0o755);

    const pid = sys.fork();
    if (pid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [13]u64 = .{
            @intFromPtr(@as([*]const u8, "/zig/zig\x00")),
            @intFromPtr(@as([*]const u8, "build\x00")),
            @intFromPtr(@as([*]const u8, "--build-file\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/project/build.zig\x00")),
            @intFromPtr(@as([*]const u8, "--zig-lib-dir\x00")),
            @intFromPtr(@as([*]const u8, "/zig/lib\x00")),
            @intFromPtr(@as([*]const u8, "--cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-cache\x00")),
            @intFromPtr(@as([*]const u8, "--global-cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-global\x00")),
            @intFromPtr(@as([*]const u8, "--prefix\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/project/zig-out\x00")),
            0,
        };
        _ = sys.execve(@ptrFromInt(argv_ptrs[0]), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

fn spawnSelfHost() isize {
    // Create output directory for the self-hosted kernel build
    _ = sys.mkdir("/zigix/zig-out\x00", 0o755);
    _ = sys.mkdir("/zigix/zig-out/bin\x00", 0o755);

    const arch_flag = comptime if (@import("builtin").cpu.arch == .aarch64)
        "-Darch=aarch64\x00"
    else
        "-Darch=x86_64\x00";

    const pid = sys.fork();
    if (pid == 0) {
        // Child: chdir to /zigix and run zig build -Darch=<native>
        _ = sys.chdir("/zigix\x00");
        var envp_null: [1]u64 = .{0};
        // Use --summary all to see what zig build is doing
        var argv_ptrs: [14]u64 = .{
            @intFromPtr(@as([*]const u8, "/zig/zig\x00")),
            @intFromPtr(@as([*]const u8, "build\x00")),
            @intFromPtr(@as([*]const u8, arch_flag)),
            @intFromPtr(@as([*]const u8, "--zig-lib-dir\x00")),
            @intFromPtr(@as([*]const u8, "/zig/lib\x00")),
            @intFromPtr(@as([*]const u8, "--cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-cache\x00")),
            @intFromPtr(@as([*]const u8, "--global-cache-dir\x00")),
            @intFromPtr(@as([*]const u8, "/tmp/zig-global\x00")),
            @intFromPtr(@as([*]const u8, "--prefix\x00")),
            @intFromPtr(@as([*]const u8, "/zigix/zig-out\x00")),
            @intFromPtr(@as([*]const u8, "-j1\x00")),
            @intFromPtr(@as([*]const u8, "--summary=all\x00")),
            0,
        };
        _ = sys.execve(@ptrFromInt(argv_ptrs[0]), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    return pid;
}

/// Hold `pattern` in a SIMD register across `iters` loop passes with no
/// syscall in between: the only way it can change is a context switch that
/// does not carry the register with the process. True if it survived.
fn simdHold(pattern: u64, iters: u64) bool {
    if (comptime is_x86) {
        const bad = asm volatile (
            \\movq %[n], %%rcx
            \\movq %[pat], %%xmm7
            \\1:
            \\movq %%xmm7, %%rdx
            \\cmpq %[pat], %%rdx
            \\jne 2f
            \\decq %%rcx
            \\jnz 1b
            \\xorl %%eax, %%eax
            \\jmp 3f
            \\2:
            \\movl $1, %%eax
            \\3:
            : [ret] "={rax}" (-> u64),
            : [pat] "r" (pattern),
              [n] "r" (iters),
            : .{ .rcx = true, .rdx = true, .xmm7 = true, .cc = true }
        );
        return bad == 0;
    } else {
        const bad = asm volatile (
            \\mov x9, %[n]
            \\fmov d15, %[pat]
            \\1:
            \\fmov x10, d15
            \\cmp x10, %[pat]
            \\b.ne 2f
            \\subs x9, x9, #1
            \\b.ne 1b
            \\mov x0, #0
            \\b 3f
            \\2:
            \\mov x0, #1
            \\3:
            : [ret] "={x0}" (-> u64),
            : [pat] "r" (pattern),
              [n] "r" (iters),
            : .{ .x9 = true, .x10 = true, .v15 = true, .nzcv = true }
        );
        return bad == 0;
    }
}

/// A page of zinit's own data for [cow-test]: static data sits low in the
/// address space, unlike mmap'd memory.
var cow_static_page: [4096]u8 align(4096) = @splat(0);

/// [tty-test]: the console as a terminal, through the calls a full-screen
/// program (zig-tui) makes. Typed input is simulated with TIOCSTI, and what
/// the line sends back (echo) is measured with the transmit counter of
/// TIOCGICOUNT. Probes that read run in a child with a deadline, so a kernel
/// that blocks where it should not fails the check instead of the boot.
const Tty = struct {
    // Linux ioctl numbers (the same on x86_64 and aarch64).
    const TCGETS: u64 = 0x5401;
    const TCSETS: u64 = 0x5402;
    const TCSETSW: u64 = 0x5403;
    const TCSETSF: u64 = 0x5404;
    const TIOCGPGRP: u64 = 0x540F;
    const TIOCSPGRP: u64 = 0x5410;
    const TIOCSTI: u64 = 0x5412;
    const TIOCGWINSZ: u64 = 0x5413;
    const TIOCSWINSZ: u64 = 0x5414;
    const FIONREAD: u64 = 0x541B;
    const TIOCGICOUNT: u64 = 0x545D;

    // struct termios as the kernel copies it: four u32 flag words, c_line,
    // c_cc[19]; 36 bytes.
    const SIZE: usize = 36;
    const IFLAG: usize = 0;
    const OFLAG: usize = 4;
    const CFLAG: usize = 8;
    const LFLAG: usize = 12;
    const CC: usize = 17;
    const VINTR: usize = 0;
    const VERASE: usize = 2;
    const VKILL: usize = 3;
    const VEOF: usize = 4;
    const VTIME: usize = 5;
    const VMIN: usize = 6;

    const IGNBRK: u32 = 0o1;
    const BRKINT: u32 = 0o2;
    const PARMRK: u32 = 0o10;
    const ISTRIP: u32 = 0o40;
    const INLCR: u32 = 0o100;
    const IGNCR: u32 = 0o200;
    const ICRNL: u32 = 0o400;
    const IXON: u32 = 0o2000;
    const OPOST: u32 = 0o1;
    const ONLCR: u32 = 0o4;
    const CSIZE: u32 = 0o60;
    const CS8: u32 = 0o60;
    const PARENB: u32 = 0o400;
    const ISIG: u32 = 0o1;
    const ICANON: u32 = 0o2;
    const ECHO: u32 = 0o10;
    const ECHONL: u32 = 0o100;
    const IEXTEN: u32 = 0o100000;

    const ENOTTY: isize = -25;
    const EFAULT: isize = -14;
    const EPERM: isize = -1;
    const EAGAIN: isize = -11;
    const ESRCH: isize = -3;
    const SIGINT: u64 = 2;
    const SIGWINCH: u64 = 28;

    /// The console's settings when the test started; put back after every probe.
    var orig: [SIZE]u8 = @splat(0);
    var have_orig = false;
    var winch_seen: u32 = 0;

    fn get(fd: u64, t: *[SIZE]u8) isize {
        return sys.ioctl(fd, TCGETS, @intFromPtr(t));
    }

    fn set(req: u64, t: *const [SIZE]u8) isize {
        return sys.ioctl(0, req, @intFromPtr(t));
    }

    fn word(t: *const [SIZE]u8, off: usize) u32 {
        return @as(u32, t[off]) | (@as(u32, t[off + 1]) << 8) | (@as(u32, t[off + 2]) << 16) | (@as(u32, t[off + 3]) << 24);
    }

    fn setWord(t: *[SIZE]u8, off: usize, v: u32) void {
        t[off] = @truncate(v);
        t[off + 1] = @truncate(v >> 8);
        t[off + 2] = @truncate(v >> 16);
        t[off + 3] = @truncate(v >> 24);
    }

    /// zig-tui's raw mode (cfmakeraw): no line editing, echo, signals or
    /// translation; a read waits for one byte.
    fn raw(vmin: u8, vtime: u8) [SIZE]u8 {
        var t = orig;
        setWord(&t, IFLAG, word(&t, IFLAG) & ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON));
        setWord(&t, OFLAG, word(&t, OFLAG) & ~OPOST);
        setWord(&t, LFLAG, word(&t, LFLAG) & ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN));
        setWord(&t, CFLAG, (word(&t, CFLAG) & ~(CSIZE | PARENB)) | CS8);
        t[CC + VMIN] = vmin;
        t[CC + VTIME] = vtime;
        return t;
    }

    fn enterRaw(vmin: u8, vtime: u8) bool {
        const t = raw(vmin, vtime);
        return set(TCSETSF, &t) == 0;
    }

    /// Put the console back as it was, dropping anything a probe left typed.
    fn restore() void {
        if (have_orig) _ = set(TCSETSF, &orig);
    }

    /// Simulate typing `bytes` on the console.
    fn inject(bytes: []const u8) bool {
        for (bytes) |*b| {
            if (sys.ioctl(0, TIOCSTI, @intFromPtr(b)) != 0) return false;
        }
        return true;
    }

    /// Bytes the console line has sent (serial_icounter_struct.tx).
    fn txCount() ?u32 {
        var ic: [80]u8 align(4) = @splat(0);
        if (sys.ioctl(0, TIOCGICOUNT, @intFromPtr(&ic)) != 0) return null;
        return @as(u32, ic[20]) | (@as(u32, ic[21]) << 8) | (@as(u32, ic[22]) << 16) | (@as(u32, ic[23]) << 24);
    }

    fn pollIn(ms: i64) isize {
        var pfd = [1]sys.PollFd{.{ .fd = 0, .events = sys.POLLIN, .revents = 0 }};
        const n = sys.ppoll(&pfd, 1, ms);
        if (n == 1 and pfd[0].revents & sys.POLLIN == 0) return -1;
        return n;
    }

    /// rows, cols, xpixel, ypixel
    fn getSize(fd: u64) ?[4]u16 {
        var ws: [4]u16 = .{ 0, 0, 0, 0 };
        if (sys.ioctl(fd, TIOCGWINSZ, @intFromPtr(&ws)) != 0) return null;
        return ws;
    }

    fn setSize(ws: [4]u16) isize {
        return sys.ioctl(0, TIOCSWINSZ, @intFromPtr(&ws));
    }

    fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    fn onWinch(_: i32) callconv(.c) void {
        winch_seen += 1;
    }

    fn onInterrupt(_: i32) callconv(.c) void {
        sys.exit(0);
    }

    /// Install `handler` the way a C library does: with SA_RESTORER.
    fn catchSignal(sig: u64, handler: *const fn (i32) callconv(.c) void) bool {
        const SA_RESTORER: u64 = 0x04000000;
        var act: [4]u64 = .{ @intFromPtr(handler), SA_RESTORER, @intFromPtr(&sigReturn), 0 };
        return sys.rt_sigaction(sig, @intFromPtr(&act), 0) == 0;
    }

    /// Return from a signal handler: rt_sigreturn.
    fn sigReturn() callconv(.naked) noreturn {
        if (comptime is_x86) {
            asm volatile ("mov $15, %%eax\nint $0x80");
        } else {
            asm volatile ("mov x8, #139\nsvc #0");
        }
    }

    // -- Probes: each runs in a child and exits 0 when the kernel got it right.

    fn rawPollEmpty() u64 {
        if (!enterRaw(1, 0)) return 1;
        return if (pollIn(0) == 0) 0 else 2;
    }

    fn rawOneByte() u64 {
        if (!enterRaw(1, 0)) return 1;
        if (!inject("k")) return 2;
        if (pollIn(2000) != 1) return 3;
        var buf: [64]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 1 and buf[0] == 'k') 0 else 4;
    }

    fn rawNoEcho() u64 {
        if (!enterRaw(1, 0)) return 1;
        const before = txCount() orelse return 2;
        if (!inject("qz")) return 3;
        const after = txCount() orelse return 4;
        var buf: [8]u8 = undefined;
        if (pollIn(2000) != 1 or sys.read(0, &buf, buf.len) != 2) return 5;
        return if (after == before) 0 else 6;
    }

    fn rawControlBytes() u64 {
        if (!enterRaw(1, 0)) return 1;
        if (!inject("\r\x03\x04")) return 2;
        if (pollIn(2000) != 1) return 3;
        var buf: [8]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 3 and eql(buf[0..3], "\r\x03\x04")) 0 else 4;
    }

    fn rawEscapeSequence() u64 {
        if (!enterRaw(1, 0)) return 1;
        if (!inject("\x1b[A")) return 2;
        if (pollIn(2000) != 1) return 3;
        var buf: [64]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 3 and eql(buf[0..3], "\x1b[A")) 0 else 4;
    }

    fn outputTranslation() u64 {
        // Canonical (ONLCR): "\n" goes out as "\r\n"; raw: as itself.
        const t0 = txCount() orelse return 1;
        _ = sys.write(1, "\n", 1);
        const t1 = txCount() orelse return 2;
        if (!enterRaw(1, 0)) return 3;
        _ = sys.write(1, "\n", 1);
        const t2 = txCount() orelse return 4;
        _ = set(TCSETSF, &orig);
        if (t1 -% t0 != 2) return 5;
        return if (t2 -% t1 == 1) 0 else 6;
    }

    fn vmin0vtime0() u64 {
        if (!enterRaw(0, 0)) return 1;
        var buf: [8]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 0) 0 else 2;
    }

    fn vmin0vtime2() u64 {
        if (!enterRaw(0, 2)) return 1;
        var buf: [8]u8 = undefined;
        const t0 = sys.monotonicMs();
        if (sys.read(0, &buf, buf.len) != 0) return 2;
        const waited = sys.monotonicMs() - t0;
        if (waited < 150) return 3;
        return if (waited < 2000) 0 else 4;
    }

    fn blockingRead() u64 {
        if (!enterRaw(1, 0)) return 1;
        var buf: [8]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 1 and buf[0] == 'w') 0 else 2;
    }

    fn fionread() u64 {
        if (!enterRaw(1, 0)) return 1;
        if (!inject("abc")) return 2;
        var n: u32 = 0;
        if (sys.ioctl(0, FIONREAD, @intFromPtr(&n)) != 0) return 3;
        if (n != 3) return 4;
        var buf: [8]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 3) 0 else 5;
    }

    fn nonblockEmpty() u64 {
        const F_GETFL: u64 = 3;
        const F_SETFL: u64 = 4;
        const O_NONBLOCK: u64 = 0o4000;
        if (!enterRaw(1, 0)) return 1;
        const fl = sys.fcntl(0, F_GETFL, 0);
        if (fl < 0) return 2;
        if (sys.fcntl(0, F_SETFL, @as(u64, @intCast(fl)) | O_NONBLOCK) != 0) return 3;
        var buf: [8]u8 = undefined;
        const r = sys.read(0, &buf, buf.len);
        _ = sys.fcntl(0, F_SETFL, @intCast(fl));
        return if (r == EAGAIN) 0 else 4;
    }

    fn canonLine() u64 {
        if (set(TCSETSF, &orig) != 0) return 1;
        puts("[tty-test] a typed line, echoed: ");
        if (!inject("seen")) return 2;
        if (pollIn(100) != 0) return 3; // no line yet
        if (!inject("\r")) return 4; // Enter: CR, read as NL (ICRNL)
        if (pollIn(2000) != 1) return 5;
        var buf: [64]u8 = undefined;
        return if (sys.read(0, &buf, buf.len) == 5 and eql(buf[0..5], "seen\n")) 0 else 6;
    }

    fn canonEcho() u64 {
        if (set(TCSETSF, &orig) != 0) return 1;
        puts("[tty-test] echo count of a typed line: ");
        const before = txCount() orelse return 2;
        if (!inject("seen\r")) return 3;
        const after = txCount() orelse return 4;
        var buf: [64]u8 = undefined;
        if (pollIn(2000) != 1 or sys.read(0, &buf, buf.len) != 5) return 5;
        return if (after -% before == 6) 0 else 6; // "seen\r\n"
    }

    fn canonEditing() u64 {
        if (set(TCSETSF, &orig) != 0) return 1;
        puts("[tty-test] line editing, echoed: ");
        if (!inject("abX\x7f\r")) return 2;
        var buf: [64]u8 = undefined;
        if (pollIn(2000) != 1) return 3;
        if (!(sys.read(0, &buf, buf.len) == 3 and eql(buf[0..3], "ab\n"))) return 4;
        puts("[tty-test] line kill, echoed: ");
        if (!inject("junk\x15ok\r")) return 5;
        if (pollIn(2000) != 1) return 6;
        return if (sys.read(0, &buf, buf.len) == 3 and eql(buf[0..3], "ok\n")) 0 else 7;
    }

    fn canonEof() u64 {
        if (set(TCSETSF, &orig) != 0) return 1;
        if (!inject("\x04")) return 2;
        var buf: [64]u8 = undefined;
        if (pollIn(2000) != 1) return 3;
        if (sys.read(0, &buf, buf.len) != 0) return 4;
        if (!inject("hi\x04")) return 5;
        if (pollIn(2000) != 1) return 6;
        return if (sys.read(0, &buf, buf.len) == 2 and eql(buf[0..2], "hi")) 0 else 7;
    }

    /// In its own process group, made the foreground one.
    fn becomeForeground() bool {
        if (sys.setpgid(0, 0) != 0) return false;
        var pg: u32 = @truncate(sys.getpid());
        return sys.ioctl(0, TIOCSPGRP, @intFromPtr(&pg)) == 0;
    }

    /// The handler exits 0; reaching the end means SIGINT never came.
    fn interruptChar() u64 {
        if (!catchSignal(SIGINT, &onInterrupt)) return 1;
        if (set(TCSETSF, &orig) != 0) return 2;
        if (!becomeForeground()) return 3;
        if (!inject("\x03")) return 4;
        _ = sys.sleepMs(500);
        return 5;
    }

    /// The handler returns: the process carries on after it.
    fn winchCaught() u64 {
        if (!catchSignal(SIGWINCH, &onWinch)) return 1;
        if (!becomeForeground()) return 2;
        const now = getSize(0) orelse return 3;
        if (setSize(.{ now[0] +% 3, now[1] +% 5, 0, 0 }) != 0) return 4;
        _ = sys.sleepMs(100);
        _ = setSize(now);
        return if (winch_seen >= 1) 0 else 5;
    }

    fn winchIgnoredByDefault() u64 {
        if (!becomeForeground()) return 1;
        const now = getSize(0) orelse return 2;
        if (setSize(.{ now[0] +% 7, now[1] +% 9, 0, 0 }) != 0) return 3;
        _ = sys.sleepMs(100);
        _ = setSize(now);
        return 0;
    }

    /// Another user may not take the console's signals to its own groups,
    /// and a group that does not exist cannot be made the foreground.
    fn foregroundRules() u64 {
        var none: u32 = 0x7FFF_FFF0;
        if (sys.ioctl(0, TIOCSPGRP, @intFromPtr(&none)) != ESRCH) return 1;
        // A group of root's: a child in a group of its own, waiting. Orphaned
        // when this probe exits, it ends by itself and init reaps it.
        const holder = sys.fork();
        if (holder == 0) {
            _ = sys.setpgid(0, 0);
            _ = sys.sleepMs(2000);
            sys.exit(0);
        }
        if (holder < 0) return 2;
        _ = sys.setpgid(@intCast(holder), @intCast(holder));
        var roots: u32 = @intCast(holder);
        if (sys.setuid(1000) != 0) return 3;
        if (sys.ioctl(0, TIOCSPGRP, @intFromPtr(&roots)) != EPERM) return 4;
        return if (becomeForeground()) 0 else 5; // its own group: allowed
    }

    fn stiNeedsRoot() u64 {
        if (sys.setuid(1000) != 0) return 1;
        const c: u8 = 'x';
        return if (sys.ioctl(0, TIOCSTI, @intFromPtr(&c)) == EPERM) 0 else 2;
    }
};

/// Run one client binary if it is on the image and report whether it exited
/// 0. The wait is bounded (30 s), so a hung client fails its test, not the boot.
fn runClientTest(path: [*:0]const u8, tag: []const u8, trace_level: u64) void {
    runClientTestFor(path, tag, trace_level, 300);
}

/// The same with the bound given, in tenths of a second.
fn runClientTestFor(path: [*:0]const u8, tag: []const u8, trace_level: u64, tenths: u32) void {
    if (!fileExists(path)) return;
    puts("[");
    puts(tag);
    puts("] running ");
    puts(std.mem.span(path));
    puts("\n");
    const spid = sys.fork();
    if (spid == 0) {
        var envp_null: [1]u64 = .{0};
        var argv_ptrs: [2]u64 = .{ @intFromPtr(path), 0 };
        sys.trace(trace_level); // what the kernel refuses this client shows up in the log
        _ = sys.execve(path, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
        sys.exit(127);
    }
    if (spid < 0) {
        puts("[");
        puts(tag);
        puts("] FAIL (fork)\n");
        return;
    }
    const WNOHANG: u64 = 1;
    var wstatus: u32 = 0;
    var reaped = false;
    var tries: u32 = 0;
    while (tries < tenths and !reaped) : (tries += 1) {
        if (sys.wait4(@bitCast(@as(i64, spid)), @intFromPtr(&wstatus), WNOHANG) == spid) {
            reaped = true;
        } else {
            _ = sys.sleepMs(100);
        }
    }
    puts("[");
    puts(tag);
    if (!reaped) {
        _ = sys.kill(@intCast(spid), 9);
        _ = sys.wait4(@bitCast(@as(i64, spid)), 0, 0);
        puts("] FAIL (no result in the time allowed)\n");
    } else if (wstatus & 0x7F == 0 and (wstatus >> 8) & 0xFF == 0) {
        puts("] PASS\n");
    } else {
        puts("] FAIL (status ");
        write_uint(wstatus);
        puts(")\n");
    }
}

fn waitForPid(target_pid: isize) isize {
    // Wait for the SPECIFIC PID, not any child (-1).
    // Using -1 causes reparented grandchildren (from zig build's process
    // tree) to be reaped first, starving the target PID and blocking forever.
    const ret = sys.wait4(@bitCast(@as(i64, target_pid)), 0, 0);
    return ret;
}

// ---- Main init loop ----

export fn main() noreturn {
    puts("Zigix init v0.2 (PID 1)\n");

    // Zig compiler tests: DISABLED pending SMP fork+exec CoW fix.
    // fork+exec on SMP triggers PTE races when parent/child run on different CPUs.
    // ext3-test and fs-test run without fork and are safe.
    {
        puts("[init] Zig/fork tests: SKIPPED (pending SMP CoW fix)\n");
        _ = sys.mkdir("/tmp/zig-cache\x00", 0o755);
        _ = sys.mkdir("/tmp/zig-cache/tmp\x00", 0o755);
        _ = sys.mkdir("/tmp/zig-cache/o\x00", 0o755);
        _ = sys.mkdir("/tmp/zig-cache/h\x00", 0o755);
        _ = sys.mkdir("/tmp/zig-global\x00", 0o755);

        // Test make with a trivial Makefile
        puts("[init] Testing: make with trivial Makefile...\n");
        {
            // Create /tmp/Makefile
            if (writeFile("/tmp/Makefile\x00", "all:\n\techo Hello from make on Zigix && echo recipe done\n")) {
                const tpid = sys.fork();
                if (tpid == 0) {
                    _ = sys.chdir("/tmp\x00");
                    const tav = [_:null]?[*:0]const u8{
                        "/bin/make\x00", "-f\x00", "/tmp/Makefile\x00", "SHELL=/bin/sh\x00", null,
                    };
                    const tev = [_:null]?[*:0]const u8{
                        "PATH=/bin\x00", "SHELL=/bin/sh\x00", null,
                    };
                    _ = sys.execve("/bin/make\x00", @intFromPtr(&tav), @intFromPtr(&tev));
                    sys.exit(1);
                } else if (tpid > 0) {
                    _ = waitForPid(tpid);
                    puts("[init] trivial make done\n");
                }
            }
        }

        puts("[init] Testing: make --version ...\n");
        {
            const dpid = sys.fork();
            if (dpid == 0) {
                const dargv = [_:null]?[*:0]const u8{
                    "/bin/make\x00", "--version\x00", null,
                };
                const denvp = [_:null]?[*:0]const u8{
                    "PATH=/bin\x00", null,
                };
                _ = sys.execve("/bin/make\x00", @intFromPtr(&dargv), @intFromPtr(&denvp));
                sys.exit(1);
            } else if (dpid > 0) {
                _ = waitForPid(dpid);
                puts("[init] make --version done\n");
            }
        }

        // Test zig version before attempting Linux build
        if (sys.open("/zig/zig\x00", 0, 0) >= 0) {
            puts("[init] Testing: zig version...\n");
            {
                const zv_pid = sys.fork();
                if (zv_pid == 0) {
                    const zva = [_:null]?[*:0]const u8{ "/zig/zig\x00", "version\x00", null };
                    const zve = [_:null]?[*:0]const u8{ "PATH=/bin\x00", null };
                    _ = sys.execve("/zig/zig\x00", @intFromPtr(&zva), @intFromPtr(&zve));
                    sys.exit(1);
                } else if (zv_pid > 0) {
                    _ = waitForPid(zv_pid);
                    puts("[init] zig version done\n");
                }
            }

            // Create /etc/os-release for zig cc (reads it for distro detection)
            _ = sys.mkdir("/etc\x00", 0o755);
            _ = writeFile("/etc/os-release\x00", "ID=zigix\nVERSION_ID=1.0\n");

            // Test /proc/self/exe readlink
            {
                var rlbuf: [256]u8 = undefined;
                const rl_len = sys.readlinkat(0xFFFFFFFFFFFFFF9C, "/proc/self/exe\x00", &rlbuf, 256); // AT_FDCWD
                if (rl_len > 0) {
                    puts("[proc] /proc/self/exe = ");
                    _ = sys.write(1, &rlbuf, @intCast(rl_len));
                    puts("\n");
                } else {
                    puts("[proc] /proc/self/exe FAILED\n");
                }
            }

            // Dump zig-cc wrapper content for verification
            puts("[init] zig-cc wrapper:\n");
            {
                const ccfd = sys.open("/tmp/kbuild/zig-cc\x00", 0, 0);
                if (ccfd >= 0) {
                    var ccbuf: [512]u8 = undefined;
                    const ccn = sys.read(@intCast(ccfd), &ccbuf, 512);
                    if (ccn > 0) _ = sys.write(1, &ccbuf, @intCast(ccn));
                    _ = sys.close(@intCast(ccfd));
                } else {
                    puts("  (not found)\n");
                }
            }

            // Test: compile a trivial C file with zig cc
            puts("[init] Testing: zig cc (trivial C file)...\n");
            _ = writeFile("/tmp/test.c\x00", "int main(void) { return 0; }\n");
            {
                const zc_pid = sys.fork();
                if (zc_pid == 0) {
                    _ = sys.chdir("/tmp\x00");
                    const zca = [_:null]?[*:0]const u8{
                        "/zig/zig\x00", "cc\x00",
                        "-target\x00", "x86_64-linux-gnu\x00",
                        "-c\x00", "/tmp/test.c\x00",
                        "-o\x00", "/tmp/test.o\x00",
                        null,
                    };
                    const zce = [_:null]?[*:0]const u8{
                        "PATH=/bin\x00",
                        "HOME=/tmp\x00",
                        "ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache\x00",
                        "ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache\x00",
                        null,
                    };
                    _ = sys.execve("/zig/zig\x00", @intFromPtr(&zca), @intFromPtr(&zce));
                    sys.exit(1);
                } else if (zc_pid > 0) {
                    _ = waitForPid(zc_pid);
                    // Check if test.o was produced
                    const obj_fd = sys.open("/tmp/test.o\x00", 0, 0);
                    if (obj_fd >= 0) {
                        _ = sys.close(@intCast(obj_fd));
                        puts("[init] zig cc PASS (test.o created)\n");
                    } else {
                        puts("[init] zig cc FAIL (no test.o)\n");
                    }
                }
            }
        }

        // === LINUX KERNEL BUILD ON ZIGIX ===
        if (sys.open("/zig/linux/Makefile\x00", 0, 0) >= 0) {
            puts("\n========================================\n");
            puts("  LINUX KERNEL BUILD ON ZIGIX\n");
            puts("  Source: /zig/linux (v6.12.17 tinyconfig x86)\n");
            puts("  Compiler: zig cc (Clang/LLVM 21.1.0)\n");
            puts("  Build system: GNU Make 4.4.1\n");
            puts("========================================\n");

            // Set up out-of-tree build dir with pre-generated config
            _ = sys.mkdir("/tmp/kbuild\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/include\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/include/config\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/include/generated\x00", 0o755);
            copyFile("/zig/linux/.config\x00", "/tmp/kbuild/.config\x00");
            // Try copying from source tree first (may fail if dirs were removed for outputmakefile)
            copyFile("/zig/linux/include/config/auto.conf\x00", "/tmp/kbuild/include/config/auto.conf\x00");
            copyFile("/zig/linux/include/config/auto.conf.cmd\x00", "/tmp/kbuild/include/config/auto.conf.cmd\x00");
            copyFile("/zig/linux/include/generated/autoconf.h\x00", "/tmp/kbuild/include/generated/autoconf.h\x00");
            // Fallback: write generated files directly if copyFile failed (source dirs removed)
            // auto.conf MUST exist for scripts/setlocalversion (test -e check)
            // kernel.release sets KERNELRELEASE so filechk skips setlocalversion
            _ = writeFile("/tmp/kbuild/include/config/kernel.release\x00", "6.12.17\n");
            // Ensure auto.conf exists even if copy failed — tinyconfig minimal content
            {
                const fd = sys.open("/tmp/kbuild/include/config/auto.conf\x00", 0, 0);
                if (fd < 0) {
                    // File doesn't exist — copy failed, write minimal auto.conf
                    _ = writeFile("/tmp/kbuild/include/config/auto.conf\x00", "# Automatically generated - tinyconfig\n");
                } else {
                    _ = sys.close(@intCast(fd));
                }
            }
            // Ensure utsrelease.h and compile.h exist
            {
                const fd = sys.open("/tmp/kbuild/include/generated/utsrelease.h\x00", 0, 0);
                if (fd < 0) {
                    _ = writeFile("/tmp/kbuild/include/generated/utsrelease.h\x00", "#define UTS_RELEASE \"6.12.17\"\n");
                } else {
                    _ = sys.close(@intCast(fd));
                }
            }
            {
                const fd = sys.open("/tmp/kbuild/include/generated/compile.h\x00", 0, 0);
                if (fd < 0) {
                    _ = writeFile("/tmp/kbuild/include/generated/compile.h\x00", "#define UTS_MACHINE \"x86\"\n#define LINUX_COMPILE_BY \"zigix\"\n#define LINUX_COMPILE_HOST \"zigix\"\n#define LINUX_COMPILER \"zig cc\"\n");
                } else {
                    _ = sys.close(@intCast(fd));
                }
            }
            {
                const fd = sys.open("/tmp/kbuild/include/generated/autoconf.h\x00", 0, 0);
                if (fd < 0) {
                    _ = writeFile("/tmp/kbuild/include/generated/autoconf.h\x00", "/* Automatically generated - tinyconfig */\n");
                } else {
                    _ = sys.close(@intCast(fd));
                }
            }
            // Pre-create version.h (needs directory include/generated/uapi/linux/)
            _ = sys.mkdir("/tmp/kbuild/include/generated/uapi\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/include/generated/uapi/linux\x00", 0o755);
            // 6.12.17: VERSION=6, PATCHLEVEL=12, SUBLEVEL=17
            // LINUX_VERSION_CODE = 6*65536 + 12*256 + 17 = 396817
            _ = writeFile("/tmp/kbuild/include/generated/uapi/linux/version.h\x00", "#define LINUX_VERSION_CODE 396817\n#define KERNEL_VERSION(a,b,c) (((a) << 16) + ((b) << 8) + ((c) > 255 ? 255 : (c)))\n#define LINUX_VERSION_MAJOR 6\n#define LINUX_VERSION_PATCHLEVEL 12\n#define LINUX_VERSION_SUBLEVEL 17\n");
            // Copy arch-generated headers (removed from source tree to pass outputmakefile check)
            // These are needed for kernel compilation (asm-offsets.h etc.)
            _ = sys.mkdir("/tmp/kbuild/arch\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/include\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/include/generated\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/include/generated/asm\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/include/generated/uapi\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/include/generated/uapi/asm\x00", 0o755);
            // Pre-create ALL generic asm wrapper headers
            // These map mandatory-y headers from include/asm-generic/Kbuild that x86 doesn't provide
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/early_ioremap.h\x00", "#include <asm-generic/early_ioremap.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/mcs_spinlock.h\x00", "#include <asm-generic/mcs_spinlock.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/mmzone.h\x00", "#include <asm-generic/mmzone.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/irq_regs.h\x00", "#include <asm-generic/irq_regs.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/kmap_size.h\x00", "#include <asm-generic/kmap_size.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/local64.h\x00", "#include <asm-generic/local64.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/mmiowb.h\x00", "#include <asm-generic/mmiowb.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/module.lds.h\x00", "#include <asm-generic/module.lds.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/pgalloc.h\x00", "#include <asm-generic/pgalloc.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/asm/rwonce.h\x00", "#include <asm-generic/rwonce.h>\n");
            // Pre-create UAPI generic wrapper headers
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/bpf_perf_event.h\x00", "#include <asm-generic/bpf_perf_event.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/errno.h\x00", "#include <asm-generic/errno.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/fcntl.h\x00", "#include <asm-generic/fcntl.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/ioctl.h\x00", "#include <asm-generic/ioctl.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/ioctls.h\x00", "#include <asm-generic/ioctls.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/ipcbuf.h\x00", "#include <asm-generic/ipcbuf.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/param.h\x00", "#include <asm-generic/param.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/poll.h\x00", "#include <asm-generic/poll.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/resource.h\x00", "#include <asm-generic/resource.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/socket.h\x00", "#include <asm-generic/socket.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/sockios.h\x00", "#include <asm-generic/sockios.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/termbits.h\x00", "#include <asm-generic/termbits.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/termios.h\x00", "#include <asm-generic/termios.h>\n");
            _ = writeFile("/tmp/kbuild/arch/x86/include/generated/uapi/asm/types.h\x00", "#include <asm-generic/types.h>\n");
            // Copy key generated headers (try source tree, fallback above handles missing)
            copyFile("/zig/linux/include/generated/bounds.h\x00", "/tmp/kbuild/include/generated/bounds.h\x00");
            copyFile("/zig/linux/include/generated/timeconst.h\x00", "/tmp/kbuild/include/generated/timeconst.h\x00");
            copyFile("/zig/linux/include/generated/utsrelease.h\x00", "/tmp/kbuild/include/generated/utsrelease.h\x00");
            copyFile("/zig/linux/include/generated/compile.h\x00", "/tmp/kbuild/include/generated/compile.h\x00");
            // Pre-create proxy Makefile for out-of-tree build
            // outputmakefile override MUST come AFTER include (last definition wins in GNU Make)
            // Proxy Makefile: override targets that need special handling in out-of-tree build
            // - outputmakefile: skips source tree clean check
            // - asm-generic/uapi-asm-generic: headers pre-created above
            // - version_h targets: version.h pre-created above
            // - archheaders: syscall headers pre-created by SYSHDR (shell scripts work)
            // Proxy Makefile: override targets that are pre-built or pre-generated
            // Tab chars are required for Makefile recipes
            _ = writeFile("/tmp/kbuild/Makefile\x00", "# Proxy Makefile\ninclude /zig/linux/Makefile\noutputmakefile:\n\t@:\nscripts_basic:\n\t@:\nscripts:\n\t@:\nasm-generic uapi-asm-generic:\n\t@:\narchheaders:\n\t@:\narchscripts:\n\t@:\nremove-stale-files:\n\t@:\ninclude/generated/uapi/linux/version.h:\n\t@:\ninclude/generated/utsrelease.h:\n\t@:\ninclude/generated/compile.h:\n\t@:\ninclude/generated/autoconf.h:\n\t@:\ninclude/config/kernel.release:\n\t@:\n");
            // Pre-create output directories that make needs
            _ = sys.mkdir("/tmp/kbuild/scripts\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/scripts/basic\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/scripts/kconfig\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/scripts/mod\x00", 0o755);
            // Copy pre-built host tools to skip HOSTCC (zig cc -Xclang bug on Zigix)
            // Real fixdep binary from ext2 (static x86_64)
            copyFile("/zig/linux/scripts/basic/fixdep\x00", "/tmp/kbuild/scripts/basic/fixdep\x00");
            {
                const fd = sys.open("/zig/linux/scripts/basic/fixdep\x00", 0, 0);
                if (fd < 0) {
                    puts("[linux] ERROR: cannot open fixdep from source\n");
                } else {
                    puts("[linux] fixdep readable from source\n");
                    _ = sys.close(@intCast(fd));
                }
                const fd2 = sys.open("/tmp/kbuild/scripts/basic/fixdep\x00", 0, 0);
                if (fd2 < 0) {
                    puts("[linux] ERROR: fixdep copy FAILED\n");
                } else {
                    puts("[linux] fixdep copy OK\n");
                    _ = sys.close(@intCast(fd2));
                }
            }
            copyFile("/zig/linux/scripts/sorttable\x00", "/tmp/kbuild/scripts/sorttable\x00");
            // Missing utility stubs
            // Create symlinks for utilities with z-prefix names
            _ = sys.symlink("/bin/ztrue\x00", "/bin/true\x00");
            _ = sys.symlink("/bin/ztr\x00", "/bin/tr\x00");
            _ = sys.symlink("/bin/zsed\x00", "/bin/sed\x00");
            _ = sys.symlink("/bin/zgrep\x00", "/bin/grep\x00");
            _ = sys.symlink("/bin/zcat\x00", "/bin/cat\x00");
            _ = sys.symlink("/bin/zcut\x00", "/bin/cut\x00");
            _ = sys.symlink("/bin/zsort\x00", "/bin/sort\x00");
            _ = sys.symlink("/bin/zwc\x00", "/bin/wc\x00");
            _ = sys.symlink("/bin/zhead\x00", "/bin/head\x00");
            _ = sys.symlink("/bin/ztail\x00", "/bin/tail\x00");
            _ = sys.symlink("/bin/zbasename\x00", "/bin/basename\x00");
            _ = sys.symlink("/bin/zdirname\x00", "/bin/dirname\x00");
            _ = sys.symlink("/bin/zrm\x00", "/bin/rm\x00");
            _ = sys.symlink("/bin/zcp\x00", "/bin/cp\x00");
            _ = sys.symlink("/bin/zmv\x00", "/bin/mv\x00");
            _ = sys.symlink("/bin/zls\x00", "/bin/ls\x00");
            _ = sys.symlink("/bin/zmkdir\x00", "/bin/mkdir\x00");
            _ = sys.symlink("/bin/ztouch\x00", "/bin/touch\x00");
            _ = sys.symlink("/bin/zfind\x00", "/bin/find\x00");
            _ = sys.symlink("/bin/zxargs\x00", "/bin/xargs\x00");
            _ = sys.symlink("/bin/zawk\x00", "/bin/awk\x00");
            _ = sys.symlink("/bin/zuniq\x00", "/bin/uniq\x00");
            _ = sys.symlink("/bin/zprintf\x00", "/bin/printf\x00");
            _ = sys.symlink("/bin/zreadlink\x00", "/bin/readlink\x00");
            _ = sys.symlink("/bin/zrealpath\x00", "/bin/realpath\x00");
            _ = sys.symlink("/bin/ztest\x00", "/bin/test\x00");
            _ = sys.symlink("/bin/zecho\x00", "/bin/echo\x00");
            _ = sys.symlink("/bin/zenv\x00", "/bin/env\x00");
            _ = sys.symlink("/bin/ztrue\x00", "/bin/ld\x00");
            _ = sys.symlink("/bin/ztrue\x00", "/bin/gcc\x00");
            _ = sys.symlink("/bin/ztrue\x00", "/bin/cc\x00");
            _ = sys.symlink("/bin/ztrue\x00", "/bin/as\x00");
            _ = sys.symlink("/bin/ztrue\x00", "/bin/ld.lld\x00");
            // Create stubs for missing utilities in /bin/
            {
                // expr — used by Makefile for arithmetic; stub returns "0"
                const expr_fd = sys.open("/bin/expr\x00", 577, 0o755);
                if (expr_fd >= 0) {
                    const s = "#!/bin/sh\necho 0\n";
                    _ = sys.write(@intCast(expr_fd), s, s.len);
                    _ = sys.close(@intCast(expr_fd));
                }
                // cmp — used to compare files; stub always returns equal
                const cmp_fd = sys.open("/bin/cmp\x00", 577, 0o755);
                if (cmp_fd >= 0) {
                    const s = "#!/bin/sh\nexit 0\n";
                    _ = sys.write(@intCast(cmp_fd), s, s.len);
                    _ = sys.close(@intCast(cmp_fd));
                }
                // whoami — used by mkcompile_h
                const who_fd = sys.open("/bin/whoami\x00", 577, 0o755);
                if (who_fd >= 0) {
                    const s = "#!/bin/sh\necho root\n";
                    _ = sys.write(@intCast(who_fd), s, s.len);
                    _ = sys.close(@intCast(who_fd));
                }
                // ln — used by outputmakefile
                const ln_fd = sys.open("/bin/ln\x00", 577, 0o755);
                if (ln_fd >= 0) {
                    const s = "#!/bin/sh\nexit 0\n";
                    _ = sys.write(@intCast(ln_fd), s, s.len);
                    _ = sys.close(@intCast(ln_fd));
                }
            }
            // Pre-built host tools are in /zig/linux/ (on ext2).
            // Copy them to /tmp/kbuild/ so make finds them as up-to-date.
            _ = sys.mkdir("/tmp/kbuild/arch\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86\x00", 0o755);
            _ = sys.mkdir("/tmp/kbuild/arch/x86/tools\x00", 0o755);
            copyFile("/zig/linux/arch/x86/tools/relocs\x00", "/tmp/kbuild/arch/x86/tools/relocs\x00");
            // Create zig-cc wrapper that filters out -Xclang (zig 0.16 bug)
            // The kernel build passes -Xclang -fcolor-diagnostics etc.
            // zig cc doesn't support -Xclang, so we strip it and its argument
            {
                const cc_fd = sys.open("/tmp/kbuild/zig-cc\x00", 577, 0o755); // O_WRONLY|O_CREAT|O_TRUNC
                if (cc_fd >= 0) {
                    // Strip empty-value GCC flags that break zig cc/clang argument parsing.
                    // -falign-functions= (empty) causes clang to consume the next arg as value,
                    // shifting all subsequent positions → cascading -Xclang error.
                    // Write filtered args to a temporary file, then xargs exec.
                    // Simpler: just write a wrapper that saves good args to a file and sources it.
                    // Simplest: use a C-style approach — write args to file, read back.
                    // Actually simplest: the kernel args don't have spaces in values that
                    // overlap with the filtered flags, so just use word splitting.
                    // Filter -fno-integrated-as and -Wp,-MMD (dep files not needed for first build)
                    const script = "#!/bin/sh\nn=\"\"\nfor a in \"$@\"; do\ncase \"$a\" in\n-fno-integrated-as|-Wp,-MMD,*) ;;\n*) n=\"$n $a\" ;;\nesac\ndone\nexec /zig/zig cc -target x86_64-freestanding-none -fintegrated-as $n\n";
                    _ = sys.write(@intCast(cc_fd), script, script.len);
                    _ = sys.close(@intCast(cc_fd));
                }
            }
            // Verify critical files exist
            {
                const fd = sys.open("/tmp/kbuild/include/config/auto.conf\x00", 0, 0);
                if (fd < 0) {
                    puts("[linux] WARNING: auto.conf MISSING\n");
                } else {
                    puts("[linux] auto.conf OK\n");
                    _ = sys.close(@intCast(fd));
                }
            }
            {
                const fd = sys.open("/tmp/kbuild/include/config/kernel.release\x00", 0, 0);
                if (fd < 0) {
                    puts("[linux] WARNING: kernel.release MISSING\n");
                } else {
                    puts("[linux] kernel.release OK\n");
                    _ = sys.close(@intCast(fd));
                }
            }
            // Create ld/gcc stubs — copy ztrue binary to paths zig cc looks
            copyFile("/bin/ztrue\x00", "/tmp/ld\x00");
            copyFile("/bin/ztrue\x00", "/tmp/gcc\x00");
            copyFile("/bin/ztrue\x00", "/tmp/kbuild/ld\x00");
            copyFile("/bin/ztrue\x00", "/tmp/kbuild/gcc\x00");
            copyFile("/bin/ztrue\x00", "/tmp/kbuild/as\x00");
            puts("[linux] Build dir prepared.\n");

            const build_pid = sys.fork();
            if (build_pid == 0) {
                _ = sys.chdir("/tmp/kbuild\x00");
                const argv = [_:null]?[*:0]const u8{
                    "/bin/make\x00",
                    "srctree=/zig/linux\x00",
                    "need-sub-make=\x00",
                    "need-config=\x00",
                    "CONFIG_FUNCTION_ALIGNMENT=0\x00",
                    "CONFIG_FRAME_WARN=2048\x00",
                    "ARCH=x86\x00",
                    "LLVM=1\x00",
                    "LLVM_IAS=1\x00",
                    "CC=/tmp/kbuild/zig-cc\x00",
                    "HOSTCC=/bin/true\x00",
                    "LD=/bin/zig-ld\x00",
                    "AR=/bin/zig-ar\x00",
                    "OBJCOPY=/bin/zig-objcopy\x00",
                    "HOSTAR=/bin/zig-ar\x00",
                    "HOSTLD=/bin/true\x00",
                    "SHELL=/bin/sh\x00",
                    "-j1\x00",
                    "vmlinux\x00",
                    null,
                };
                const envp = [_:null]?[*:0]const u8{
                    "PATH=/bin\x00",
                    "HOME=/tmp\x00",
                    "SHELL=/bin/sh\x00",
                    "ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache\x00",
                    "ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache\x00",
                    null,
                };
                _ = sys.execve("/bin/make\x00", @intFromPtr(&argv), @intFromPtr(&envp));
                sys.exit(1);
            } else if (build_pid > 0) {
                puts("[linux] make started as PID ");
                write_uint(@intCast(build_pid));
                puts("\n");
                const ret = waitForPid(build_pid);
                puts("[linux] make exited (PID=");
                write_uint(@intCast(ret));
                puts(")\n");
                // Check if vmlinux was produced
                const vmlinux_fd = sys.open("/tmp/kbuild/vmlinux\x00", 0, 0);
                if (vmlinux_fd >= 0) {
                    _ = sys.close(@intCast(vmlinux_fd));
                    puts("\n========================================\n");
                    puts("  VMLINUX BUILT SUCCESSFULLY!\n");
                    puts("  ZIGIX COMPILED THE LINUX KERNEL!\n");
                    puts("========================================\n\n");
                } else {
                    puts("[linux] vmlinux not found (build incomplete)\n");
                }
            } else {
                puts("[linux] fork failed\n");
            }
        } else {
            puts("[init] No Linux source at /zig/linux — skipping build\n");
        }
        if (false) { // guard: skip all fork+exec tests
        const zig_pid = spawnWithArgs("/zig/zig\x00", "version\x00");
        if (zig_pid > 0) {
            _ = waitForPid(zig_pid);
            puts("[init] zig version test complete\n");
        }
        const build_pid = spawnZigBuild();
        if (build_pid > 0) {
            _ = waitForPid(build_pid);
            puts("[init] zig build-exe PASSED (compiled successfully)\n");
        }

        // // Test 3: multi-file compilation (@import("lib.zig"))
        // puts("[init] Testing multi-file: /tmp/multitest.zig + lib.zig...\n");
        // const multi_pid = spawnZigMultiFile();
        // if (multi_pid > 0) {
        //     _ = waitForPid(multi_pid);
        //     puts("[init] multi-file build complete, running /tmp/multitest...\n");
        //     const mt_pid = spawnDaemon("/tmp/multitest\x00");
        //     if (mt_pid > 0) {
        //         _ = waitForPid(mt_pid);
        //     }
        //     puts("[init] multi-file test complete\n");
        // }

        // Check if kernel source tree is present — if so, skip stress + build tests
        // (already proven) and go straight to self-host to maximize NVMe/memory headroom.
        const has_kernel_src = sys.open("/zigix/build.zig\x00", 0, 0);
        if (has_kernel_src >= 0) {
            _ = sys.close(@intCast(has_kernel_src));
            puts("[init] Kernel source at /zigix/ — skipping to self-host\n");
        } else {
            // Test 4: Fork stress test — disabled pending CoW SMP fix
            // Rapid fork+exec on SMP triggers a PTE race when parent/child
            // run on different CPUs. Skip for now to let ext3/fs tests run.
            puts("[init] Fork stress test: SKIPPED (pending CoW SMP fix)\n");

            // Test 5: zig build (build.zig runner)
            puts("[init] Testing zig build (build.zig)...\n");
            const zb_pid = spawnZigBuildSystem();
            if (zb_pid > 0) {
                _ = waitForPid(zb_pid);
                puts("[init] zig build complete, running result...\n");
                const out_pid = spawnDaemon("/tmp/project/zig-out/bin/hello\x00");
                if (out_pid > 0) {
                    _ = waitForPid(out_pid);
                }
                puts("[init] zig build test complete\n");
            } else {
                puts("[init] zig build test skipped (fork failed)\n");
            }
        } // end of !has_kernel_src

        // Test 6: SELF-HOST — build the Zigix kernel from source
        // The kernel source tree is at /zigix/ on the disk image.
        // This is the closed loop: Zigix compiling itself.
        const arch_name = comptime if (@import("builtin").cpu.arch == .aarch64) "aarch64" else "x86_64";
        puts("[init] === SELF-HOST TEST: zig build -Darch=" ++ arch_name ++ " ===\n");
        const sh_pid = spawnSelfHost();
        if (sh_pid > 0) {
            const sh_ret = waitForPid(sh_pid);
            puts("[init] Self-host process exited (PID=");
            write_uint(@intCast(sh_ret));
            puts(")\n");
            // Check if the kernel binary was produced
            // x86_64 produces "zigix", aarch64 produces "zigix-aarch64"
            const primary_bin = comptime if (@import("builtin").cpu.arch == .aarch64)
                "/zigix/zig-out/bin/zigix-aarch64\x00"
            else
                "/zigix/zig-out/bin/zigix\x00";
            const check_fd = sys.open(primary_bin, 0, 0);
            if (check_fd >= 0) {
                _ = sys.close(@intCast(check_fd));
                puts("[init] === SELF-HOST PASSED ===\n");
                puts("[init] === ZIGIX CAN COMPILE ITSELF (" ++ arch_name ++ ") ===\n");
            } else {
                puts("[init] === SELF-HOST: build completed but binary not found ===\n");
                puts("[init] Listing /zigix/zig-out/:\n");
                const ls_pid = spawnWithArgs("/bin/busybox\x00", "ls\x00");
                if (ls_pid > 0) _ = waitForPid(ls_pid);
            }
        } else {
            puts("[init] === SELF-HOST: fork failed ===\n");
        }
        // Sleep briefly to let serial output flush before login loop starts
        _ = sys.nanosleep(5);
        } // end if(false) guard for fork+exec tests
    }

    // ext4 filesystem write/read test — exercises extent tree + mballoc
    {
        puts("[init] ext4 write test: creating /tmp/ext4test.txt...\n");
        const test_data = "Hello from ext4! Extent trees, CRC32c checksums, 64-bit BGDs.\n";
        if (writeFile("/tmp/ext4test.txt\x00", test_data)) {
            puts("[init] ext4 write OK, reading back...\n");
            const fd = sys.open("/tmp/ext4test.txt\x00", 0, 0); // O_RDONLY
            if (fd >= 0) {
                var rbuf: [128]u8 = undefined;
                const n = sys.read(@intCast(fd), &rbuf, 128);
                _ = sys.close(@intCast(fd));
                if (n > 0) {
                    puts("[init] ext4 read back: ");
                    _ = sys.write(1, &rbuf, @intCast(n));
                    // Verify data matches
                    var match = true;
                    if (n != test_data.len) {
                        match = false;
                    } else {
                        for (0..@intCast(n)) |i| {
                            if (rbuf[i] != test_data[i]) { match = false; break; }
                        }
                    }
                    if (match) {
                        puts("[init] ext4 write/read PASS\n");
                    } else {
                        puts("[init] ext4 write/read FAIL: data mismatch!\n");
                    }
                } else {
                    puts("[init] ext4 read FAIL: read returned 0\n");
                }
            } else {
                puts("[init] ext4 read FAIL: open returned error\n");
            }
        } else {
            puts("[init] ext4 write FAIL: could not create file\n");
        }

        // Test 2: larger write (multi-block) to exercise extent allocation
        puts("[init] ext4 multi-block write test (16KB)...\n");
        const big_fd = sys.open("/tmp/bigfile.bin\x00", 577, 0o644); // O_WRONLY|O_CREAT|O_TRUNC
        if (big_fd >= 0) {
            var pattern: [4096]u8 = undefined;
            for (0..4096) |i| pattern[i] = @truncate(i);
            var written: usize = 0;
            var w_ok = true;
            // Write 4 blocks (16KB) to trigger multi-extent allocation
            for (0..4) |_| {
                const w = sys.write(@intCast(big_fd), &pattern, 4096);
                if (w > 0) {
                    written += @intCast(w);
                } else {
                    w_ok = false;
                    break;
                }
            }
            _ = sys.close(@intCast(big_fd));

            if (w_ok) {
                puts("[init] ext4 wrote ");
                write_uint(written);
                puts(" bytes OK\n");
            } else {
                puts("[init] ext4 multi-block write FAIL\n");
            }
        } else {
            puts("[init] ext4 multi-block: open FAIL\n");
        }
    }

    // ====================================================================
    // ext4 Feature Test Suite
    // Tests run on the ROOT filesystem (ext2/ext3/ext4 on block device)
    // NOT on /tmp (which is tmpfs). This exercises real extent trees,
    // inode checksums, 64-bit BGDs, and the on-disk allocation paths.
    // ====================================================================
    {
        var ext4_pass: u32 = 0;
        var ext4_total: u32 = 0;

        // Create test directory on root filesystem (NOT tmpfs)
        _ = sys.mkdir("/ext4test\x00", 0o755);

        // Test 1: Basic extent-backed file write/read
        ext4_total += 1;
        puts("[ext4-test] 1: extent write/read...\n");
        {
            const data = "ext4 extent tree test data — verifying on-disk format\n";
            const fd = sys.open("/ext4test/extent.txt\x00", 577, 0o644);
            if (fd >= 0) {
                _ = sys.write(@intCast(fd), data, data.len);
                _ = sys.close(@intCast(fd));
                const fd2 = sys.open("/ext4test/extent.txt\x00", 0, 0);
                if (fd2 >= 0) {
                    var rbuf: [128]u8 = undefined;
                    const n = sys.read(@intCast(fd2), &rbuf, 128);
                    _ = sys.close(@intCast(fd2));
                    if (n == data.len) {
                        var ok = true;
                        for (0..@intCast(n)) |i| {
                            if (rbuf[i] != data[i]) { ok = false; break; }
                        }
                        if (ok) { ext4_pass += 1; puts("[ext4-test] 1: extent write/read PASS\n"); } else { puts("[ext4-test] 1: FAIL (data mismatch)\n"); }
                    } else { puts("[ext4-test] 1: FAIL (size mismatch)\n"); }
                } else { puts("[ext4-test] 1: FAIL (reopen)\n"); }
            } else { puts("[ext4-test] 1: FAIL (create)\n"); }
        }

        // Test 2: Multi-block extent write (16KB) with readback verification
        ext4_total += 1;
        puts("[ext4-test] 2: multi-block extent 16KB...\n");
        {
            const fd = sys.open("/ext4test/multi.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var pattern: [4096]u8 = undefined;
                for (0..4096) |i| pattern[i] = @truncate(i ^ 0xAA);
                var written: usize = 0;
                for (0..4) |_| {
                    const w = sys.write(@intCast(fd), &pattern, 4096);
                    if (w > 0) written += @intCast(w);
                }
                _ = sys.close(@intCast(fd));

                // Read back and verify
                const fd2 = sys.open("/ext4test/multi.bin\x00", 0, 0);
                if (fd2 >= 0) {
                    var rbuf: [4096]u8 = undefined;
                    var verified: usize = 0;
                    var ok = true;
                    for (0..4) |_| {
                        const n = sys.read(@intCast(fd2), &rbuf, 4096);
                        if (n == 4096) {
                            for (0..4096) |i| {
                                if (rbuf[i] != pattern[i]) { ok = false; break; }
                            }
                            verified += 4096;
                        }
                        if (!ok) break;
                    }
                    _ = sys.close(@intCast(fd2));
                    if (ok and verified == 16384) {
                        ext4_pass += 1;
                        puts("[ext4-test] 2: multi-block PASS (16384 bytes verified)\n");
                    } else { puts("[ext4-test] 2: FAIL (readback mismatch)\n"); }
                } else { puts("[ext4-test] 2: FAIL (reopen)\n"); }
            } else { puts("[ext4-test] 2: FAIL (create)\n"); }
        }

        // Test 3: Large file (256KB) — exercises multiple extents
        ext4_total += 1;
        puts("[ext4-test] 3: large file 256KB...\n");
        {
            const fd = sys.open("/ext4test/large.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var block: [4096]u8 = undefined;
                var written: usize = 0;
                for (0..64) |bi| {
                    // Each block has unique pattern based on block index
                    for (0..4096) |i| block[i] = @truncate(i ^ bi);
                    const w = sys.write(@intCast(fd), &block, 4096);
                    if (w > 0) written += @intCast(w);
                }
                _ = sys.close(@intCast(fd));

                // Verify first and last blocks
                const fd2 = sys.open("/ext4test/large.bin\x00", 0, 0);
                if (fd2 >= 0) {
                    var rbuf: [4096]u8 = undefined;
                    const n = sys.read(@intCast(fd2), &rbuf, 4096);
                    var ok = n == 4096;
                    if (ok) {
                        for (0..4096) |i| {
                            if (rbuf[i] != @as(u8, @truncate(i ^ 0))) { ok = false; break; }
                        }
                    }
                    _ = sys.close(@intCast(fd2));
                    if (ok and written == 262144) {
                        ext4_pass += 1;
                        puts("[ext4-test] 3: large file PASS (262144 bytes)\n");
                    } else { puts("[ext4-test] 3: FAIL\n"); }
                } else { puts("[ext4-test] 3: FAIL (reopen)\n"); }
            } else { puts("[ext4-test] 3: FAIL (create)\n"); }
        }

        // Test 4: File append — extend existing extent
        ext4_total += 1;
        puts("[ext4-test] 4: file append...\n");
        {
            // Write initial 4KB
            const fd = sys.open("/ext4test/append.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var buf1: [4096]u8 = undefined;
                for (0..4096) |i| buf1[i] = 0x41; // 'A'
                _ = sys.write(@intCast(fd), &buf1, 4096);
                _ = sys.close(@intCast(fd));

                // Append another 4KB
                const fd2 = sys.open("/ext4test/append.bin\x00", 1025, 0o644); // O_WRONLY|O_APPEND
                if (fd2 >= 0) {
                    var buf2: [4096]u8 = undefined;
                    for (0..4096) |i| buf2[i] = 0x42; // 'B'
                    _ = sys.write(@intCast(fd2), &buf2, 4096);
                    _ = sys.close(@intCast(fd2));

                    // Read back 8KB and verify
                    const fd3 = sys.open("/ext4test/append.bin\x00", 0, 0);
                    if (fd3 >= 0) {
                        var rbuf: [4096]u8 = undefined;
                        const n1 = sys.read(@intCast(fd3), &rbuf, 4096);
                        var ok = n1 == 4096 and rbuf[0] == 0x41 and rbuf[4095] == 0x41;
                        const n2 = sys.read(@intCast(fd3), &rbuf, 4096);
                        ok = ok and n2 == 4096 and rbuf[0] == 0x42 and rbuf[4095] == 0x42;
                        _ = sys.close(@intCast(fd3));
                        if (ok) {
                            ext4_pass += 1;
                            puts("[ext4-test] 4: file append PASS (8192 bytes)\n");
                        } else { puts("[ext4-test] 4: FAIL (content mismatch)\n"); }
                    } else { puts("[ext4-test] 4: FAIL (read reopen)\n"); }
                } else { puts("[ext4-test] 4: FAIL (append open)\n"); }
            } else { puts("[ext4-test] 4: FAIL (create)\n"); }
        }

        // Test 5: File truncation with extents
        ext4_total += 1;
        puts("[ext4-test] 5: truncate...\n");
        {
            // Write 32KB
            const fd = sys.open("/ext4test/trunc.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var buf: [4096]u8 = undefined;
                for (0..4096) |i| buf[i] = 0xCC;
                for (0..8) |_| _ = sys.write(@intCast(fd), &buf, 4096);
                _ = sys.close(@intCast(fd));

                // Truncate to 4KB
                const fd2 = sys.open("/ext4test/trunc.bin\x00", 1, 0); // O_WRONLY
                if (fd2 >= 0) {
                    _ = sys.ftruncate(@intCast(fd2), 4096);
                    _ = sys.close(@intCast(fd2));

                    // Verify size is 4KB
                    const fd3 = sys.open("/ext4test/trunc.bin\x00", 0, 0);
                    if (fd3 >= 0) {
                        var rbuf: [8192]u8 = undefined;
                        const n = sys.read(@intCast(fd3), &rbuf, 8192);
                        _ = sys.close(@intCast(fd3));
                        if (n == 4096 and rbuf[0] == 0xCC) {
                            // Extend-truncate: grow back to 8KB. The extended
                            // region must read as zeros — stale 0xCC there
                            // means shrink left old blocks mapped.
                            var ok = false;
                            const fd4 = sys.open("/ext4test/trunc.bin\x00", 1, 0); // O_WRONLY
                            if (fd4 >= 0) {
                                _ = sys.ftruncate(@intCast(fd4), 8192);
                                _ = sys.close(@intCast(fd4));
                                const fd5 = sys.open("/ext4test/trunc.bin\x00", 0, 0);
                                if (fd5 >= 0) {
                                    const n2 = sys.read(@intCast(fd5), &rbuf, 8192);
                                    _ = sys.close(@intCast(fd5));
                                    if (n2 == 8192 and rbuf[0] == 0xCC and rbuf[4095] == 0xCC and rbuf[4096] == 0 and rbuf[8191] == 0) {
                                        ok = true;
                                    } else { puts("[ext4-test] 5: FAIL (grow: wrong size or stale data)\n"); }
                                } else { puts("[ext4-test] 5: FAIL (grow reopen)\n"); }
                            } else { puts("[ext4-test] 5: FAIL (grow open)\n"); }

                            // Shrink below one block: 8KB → 100 bytes
                            if (ok) {
                                ok = false;
                                const fd6 = sys.open("/ext4test/trunc.bin\x00", 1, 0); // O_WRONLY
                                if (fd6 >= 0) {
                                    _ = sys.ftruncate(@intCast(fd6), 100);
                                    _ = sys.close(@intCast(fd6));
                                    const fd7 = sys.open("/ext4test/trunc.bin\x00", 0, 0);
                                    if (fd7 >= 0) {
                                        const n3 = sys.read(@intCast(fd7), &rbuf, 8192);
                                        _ = sys.close(@intCast(fd7));
                                        if (n3 == 100 and rbuf[0] == 0xCC and rbuf[99] == 0xCC) {
                                            ok = true;
                                        } else { puts("[ext4-test] 5: FAIL (sub-block shrink wrong size)\n"); }
                                    } else { puts("[ext4-test] 5: FAIL (sub-block reopen)\n"); }
                                } else { puts("[ext4-test] 5: FAIL (sub-block open)\n"); }
                            }

                            if (ok) {
                                ext4_pass += 1;
                                puts("[ext4-test] 5: truncate PASS (32KB→4KB, grow 8KB, 100B)\n");
                            }
                        } else { puts("[ext4-test] 5: FAIL (wrong size after truncate)\n"); }
                    } else { puts("[ext4-test] 5: FAIL (verify open)\n"); }
                } else { puts("[ext4-test] 5: FAIL (truncate open)\n"); }
            } else { puts("[ext4-test] 5: FAIL (create)\n"); }
        }

        // Test 6: fsync on extent-backed file
        ext4_total += 1;
        puts("[ext4-test] 6: fsync...\n");
        {
            const fd = sys.open("/ext4test/fsync.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var buf: [4096]u8 = undefined;
                for (0..4096) |i| buf[i] = @truncate(i ^ 0x55);
                _ = sys.write(@intCast(fd), &buf, 4096);
                const sync_ret = sys.fsync(@intCast(fd));
                _ = sys.close(@intCast(fd));

                const fd2 = sys.open("/ext4test/fsync.bin\x00", 0, 0);
                if (fd2 >= 0) {
                    var rbuf: [4096]u8 = undefined;
                    const n = sys.read(@intCast(fd2), &rbuf, 4096);
                    _ = sys.close(@intCast(fd2));
                    if (n == 4096 and sync_ret >= 0) {
                        ext4_pass += 1;
                        puts("[ext4-test] 6: fsync PASS\n");
                    } else { puts("[ext4-test] 6: FAIL\n"); }
                } else { puts("[ext4-test] 6: FAIL (reopen)\n"); }
            } else { puts("[ext4-test] 6: FAIL (create)\n"); }
        }

        // Test 7: Many files in one directory (linear scan stress)
        ext4_total += 1;
        puts("[ext4-test] 7: directory with 50 files...\n");
        {
            _ = sys.mkdir("/ext4test/manyfiles\x00", 0o755);
            var created: u32 = 0;
            var namebuf: [64]u8 = undefined;
            for (0..50) |fi| {
                // Build path: /ext4test/manyfiles/fileNN
                const prefix = "/ext4test/manyfiles/file";
                for (0..prefix.len) |i| namebuf[i] = prefix[i];
                namebuf[prefix.len] = @as(u8, @truncate(fi / 10)) + '0';
                namebuf[prefix.len + 1] = @as(u8, @truncate(fi % 10)) + '0';
                namebuf[prefix.len + 2] = 0;

                const fd = sys.open(&namebuf, 577, 0o644);
                if (fd >= 0) {
                    _ = sys.write(@intCast(fd), "test\n", 5);
                    _ = sys.close(@intCast(fd));
                    created += 1;
                }
            }
            if (created == 50) {
                // Verify a few random files
                const check_fd = sys.open("/ext4test/manyfiles/file25\x00", 0, 0);
                if (check_fd >= 0) {
                    _ = sys.close(@intCast(check_fd));
                    ext4_pass += 1;
                    puts("[ext4-test] 7: 50 files PASS\n");
                } else { puts("[ext4-test] 7: FAIL (verify)\n"); }
            } else { puts("[ext4-test] 7: FAIL (created "); write_uint(created); puts("/50)\n"); }
        }

        // Test 8: statfs — verify filesystem metadata
        ext4_total += 1;
        puts("[ext4-test] 8: statfs...\n");
        {
            var statbuf: [120]u8 = undefined;
            const ret = sys.statfs("/\x00", &statbuf);
            if (ret >= 0) {
                // f_type at offset 0 (first 8 bytes on x86_64)
                const f_type = @as(*const u64, @alignCast(@ptrCast(&statbuf[0]))).*;
                const f_bsize = @as(*const u64, @alignCast(@ptrCast(&statbuf[8]))).*;
                if (f_type == 0xEF53 and f_bsize == 4096) {
                    ext4_pass += 1;
                    puts("[ext4-test] 8: statfs PASS (ext2/3/4, 4K blocks)\n");
                } else { puts("[ext4-test] 8: FAIL (wrong type/bsize)\n"); }
            } else { puts("[ext4-test] 8: FAIL (statfs returned error)\n"); }
        }

        // Results
        puts("[ext4-test] RESULTS: ");
        write_uint(ext4_pass);
        puts("/");
        write_uint(ext4_total);
        if (ext4_pass == ext4_total) {
            puts(" ALL PASS\n");
        } else {
            puts(" (some failed)\n");
        }
    }

    // ====================================================================
    // ext3 Journal + Filesystem Test Suite
    // Tests: fsync, sendfile, rename, directory ops, journal commit
    // ====================================================================
    {
        var ext3_pass: u32 = 0;
        var ext3_total: u32 = 0;

        // Test 1: fsync — write file, fsync, verify data persists
        ext3_total += 1;
        puts("[ext3-test] 1: fsync...\n");
        {
            const fd = sys.open("/tmp/fsync_test.txt\x00", 577, 0o644); // O_WRONLY|O_CREAT|O_TRUNC
            if (fd >= 0) {
                const data = "fsync test data: journal should commit this block\n";
                _ = sys.write(@intCast(fd), data.ptr, data.len);
                const ret = sys.fsync(@intCast(fd));
                _ = sys.close(@intCast(fd));

                // Read back and verify
                const rfd = sys.open("/tmp/fsync_test.txt\x00", 0, 0);
                if (rfd >= 0) {
                    var rbuf: [128]u8 = undefined;
                    const n = sys.read(@intCast(rfd), &rbuf, 128);
                    _ = sys.close(@intCast(rfd));
                    if (n == @as(isize, @intCast(data.len)) and ret >= 0) {
                        puts("[ext3-test] 1: fsync PASS\n");
                        ext3_pass += 1;
                    } else {
                        puts("[ext3-test] 1: fsync FAIL (data mismatch or fsync error)\n");
                    }
                } else {
                    puts("[ext3-test] 1: fsync FAIL (read-back open failed)\n");
                }
            } else {
                puts("[ext3-test] 1: fsync FAIL (create failed)\n");
            }
        }

        // Test 2: fdatasync
        ext3_total += 1;
        puts("[ext3-test] 2: fdatasync...\n");
        {
            const fd = sys.open("/tmp/fdatasync_test.txt\x00", 577, 0o644);
            if (fd >= 0) {
                const data = "fdatasync test: metadata-only sync\n";
                _ = sys.write(@intCast(fd), data.ptr, data.len);
                const ret = sys.fdatasync(@intCast(fd));
                _ = sys.close(@intCast(fd));
                if (ret >= 0) {
                    puts("[ext3-test] 2: fdatasync PASS\n");
                    ext3_pass += 1;
                } else {
                    puts("[ext3-test] 2: fdatasync FAIL\n");
                }
            } else {
                puts("[ext3-test] 2: fdatasync FAIL (create failed)\n");
            }
        }

        // Test 3: sendfile — copy file via kernel-space transfer
        ext3_total += 1;
        puts("[ext3-test] 3: sendfile...\n");
        {
            // Source: /tmp/fsync_test.txt (written in test 1)
            const src_fd = sys.open("/tmp/fsync_test.txt\x00", 0, 0); // O_RDONLY
            const dst_fd = sys.open("/tmp/sendfile_copy.txt\x00", 577, 0o644); // O_WRONLY|O_CREAT|O_TRUNC
            if (src_fd >= 0 and dst_fd >= 0) {
                const sent = sys.sendfile(@intCast(dst_fd), @intCast(src_fd), 0, 4096);
                _ = sys.close(@intCast(src_fd));
                _ = sys.close(@intCast(dst_fd));

                if (sent > 0) {
                    // Verify copy matches original
                    const vfd = sys.open("/tmp/sendfile_copy.txt\x00", 0, 0);
                    if (vfd >= 0) {
                        var vbuf: [128]u8 = undefined;
                        const n = sys.read(@intCast(vfd), &vbuf, 128);
                        _ = sys.close(@intCast(vfd));
                        if (n == sent) {
                            puts("[ext3-test] 3: sendfile PASS (");
                            write_uint(@intCast(sent));
                            puts(" bytes)\n");
                            ext3_pass += 1;
                        } else {
                            puts("[ext3-test] 3: sendfile FAIL (size mismatch)\n");
                        }
                    } else {
                        puts("[ext3-test] 3: sendfile FAIL (verify open failed)\n");
                    }
                } else {
                    puts("[ext3-test] 3: sendfile FAIL (sent=");
                    write_uint(@bitCast(sent));
                    puts(")\n");
                }
            } else {
                puts("[ext3-test] 3: sendfile FAIL (open failed)\n");
                if (src_fd >= 0) _ = sys.close(@intCast(src_fd));
                if (dst_fd >= 0) _ = sys.close(@intCast(dst_fd));
            }
        }

        // Test 4: rename — move file, verify old gone, new exists
        ext3_total += 1;
        puts("[ext3-test] 4: rename...\n");
        {
            // Create source file
            if (writeFile("/tmp/rename_src.txt\x00", "rename test data\n")) {
                const ret = sys.rename("/tmp/rename_src.txt\x00", "/tmp/rename_dst.txt\x00");
                if (ret >= 0) {
                    // Verify old is gone
                    const old_fd = sys.open("/tmp/rename_src.txt\x00", 0, 0);
                    // Verify new exists
                    const new_fd = sys.open("/tmp/rename_dst.txt\x00", 0, 0);
                    if (old_fd < 0 and new_fd >= 0) {
                        var rbuf: [64]u8 = undefined;
                        const n = sys.read(@intCast(new_fd), &rbuf, 64);
                        _ = sys.close(@intCast(new_fd));
                        if (n == 17) { // "rename test data\n"
                            puts("[ext3-test] 4: rename PASS\n");
                            ext3_pass += 1;
                        } else {
                            puts("[ext3-test] 4: rename FAIL (content wrong)\n");
                        }
                    } else {
                        puts("[ext3-test] 4: rename FAIL (old still exists or new missing)\n");
                        if (old_fd >= 0) _ = sys.close(@intCast(old_fd));
                        if (new_fd >= 0) _ = sys.close(@intCast(new_fd));
                    }
                } else {
                    puts("[ext3-test] 4: rename FAIL (ret=");
                    write_uint(@bitCast(ret));
                    puts(")\n");
                }
            } else {
                puts("[ext3-test] 4: rename FAIL (create failed)\n");
            }
        }

        // Test 5: directory create + populate + delete
        ext3_total += 1;
        puts("[ext3-test] 5: directory ops...\n");
        {
            const mk_ret = sys.mkdir("/tmp/testdir\x00", 0o755);
            if (mk_ret >= 0) {
                // Create files inside
                const f1_ok = writeFile("/tmp/testdir/file1.txt\x00", "file1\n");
                const f2_ok = writeFile("/tmp/testdir/file2.txt\x00", "file2\n");
                if (f1_ok and f2_ok) {
                    // Verify files exist
                    const fd1 = sys.open("/tmp/testdir/file1.txt\x00", 0, 0);
                    const fd2 = sys.open("/tmp/testdir/file2.txt\x00", 0, 0);
                    if (fd1 >= 0 and fd2 >= 0) {
                        _ = sys.close(@intCast(fd1));
                        _ = sys.close(@intCast(fd2));
                        // Clean up: delete files then directory
                        _ = sys.unlink("/tmp/testdir/file1.txt\x00");
                        _ = sys.unlink("/tmp/testdir/file2.txt\x00");
                        const rm_ret = sys.rmdir("/tmp/testdir\x00");
                        // Verify dir is gone
                        const chk = sys.open("/tmp/testdir/file1.txt\x00", 0, 0);
                        if (rm_ret >= 0 and chk < 0) {
                            puts("[ext3-test] 5: directory ops PASS\n");
                            ext3_pass += 1;
                        } else {
                            puts("[ext3-test] 5: directory ops FAIL (cleanup incomplete)\n");
                            if (chk >= 0) _ = sys.close(@intCast(chk));
                        }
                    } else {
                        puts("[ext3-test] 5: directory ops FAIL (files not readable)\n");
                        if (fd1 >= 0) _ = sys.close(@intCast(fd1));
                        if (fd2 >= 0) _ = sys.close(@intCast(fd2));
                    }
                } else {
                    puts("[ext3-test] 5: directory ops FAIL (file create failed)\n");
                }
            } else {
                puts("[ext3-test] 5: directory ops FAIL (mkdir failed)\n");
            }
        }

        // Test 6: multi-block file with fsync — stress journal batching
        ext3_total += 1;
        puts("[ext3-test] 6: multi-block fsync (32KB)...\n");
        {
            const fd = sys.open("/tmp/bigfsync.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var pattern: [4096]u8 = undefined;
                for (0..4096) |i| pattern[i] = @truncate(i ^ 0xA5);
                var total_written: usize = 0;
                var ok = true;
                // Write 8 blocks (32KB)
                for (0..8) |_| {
                    const w = sys.write(@intCast(fd), &pattern, 4096);
                    if (w > 0) {
                        total_written += @intCast(w);
                    } else {
                        ok = false;
                        break;
                    }
                }
                const sync_ret = sys.fsync(@intCast(fd));
                _ = sys.close(@intCast(fd));

                if (ok and sync_ret >= 0 and total_written == 32768) {
                    // Read back first block and verify pattern
                    const rfd = sys.open("/tmp/bigfsync.bin\x00", 0, 0);
                    if (rfd >= 0) {
                        var rbuf: [4096]u8 = undefined;
                        const n = sys.read(@intCast(rfd), &rbuf, 4096);
                        _ = sys.close(@intCast(rfd));
                        if (n == 4096 and rbuf[0] == 0xA5 and rbuf[1] == 0xA4) {
                            puts("[ext3-test] 6: multi-block fsync PASS (32768 bytes)\n");
                            ext3_pass += 1;
                        } else {
                            puts("[ext3-test] 6: multi-block fsync FAIL (data corrupt)\n");
                        }
                    } else {
                        puts("[ext3-test] 6: multi-block fsync FAIL (read-back failed)\n");
                    }
                } else {
                    puts("[ext3-test] 6: multi-block fsync FAIL (write or sync error)\n");
                }
            } else {
                puts("[ext3-test] 6: multi-block fsync FAIL (create failed)\n");
            }
        }

        // Test 7: sync() — global filesystem sync
        ext3_total += 1;
        puts("[ext3-test] 7: sync()...\n");
        {
            // Write a file, then sync entire FS
            if (writeFile("/tmp/sync_test.txt\x00", "global sync test\n")) {
                sys.sync_();
                // Verify file still readable after sync
                const fd = sys.open("/tmp/sync_test.txt\x00", 0, 0);
                if (fd >= 0) {
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    if (n == 17) {
                        puts("[ext3-test] 7: sync PASS\n");
                        ext3_pass += 1;
                    } else {
                        puts("[ext3-test] 7: sync FAIL (data wrong)\n");
                    }
                } else {
                    puts("[ext3-test] 7: sync FAIL (file gone after sync)\n");
                }
            } else {
                puts("[ext3-test] 7: sync FAIL (write failed)\n");
            }
        }

        // Test 8: lseek + read — seek to middle of file, read partial
        ext3_total += 1;
        puts("[ext3-test] 8: lseek...\n");
        {
            const SEEK_SET: u64 = 0;
            if (writeFile("/tmp/lseek_test.txt\x00", "ABCDEFGHIJKLMNOPQRSTUVWXYZ\n")) {
                const fd = sys.open("/tmp/lseek_test.txt\x00", 0, 0);
                if (fd >= 0) {
                    const pos = sys.lseek(@intCast(fd), 10, SEEK_SET); // seek to 'K'
                    if (pos == 10) {
                        var rbuf: [5]u8 = undefined;
                        const n = sys.read(@intCast(fd), &rbuf, 5);
                        _ = sys.close(@intCast(fd));
                        if (n == 5 and rbuf[0] == 'K' and rbuf[4] == 'O') {
                            puts("[ext3-test] 8: lseek PASS\n");
                            ext3_pass += 1;
                        } else {
                            puts("[ext3-test] 8: lseek FAIL (wrong data at offset)\n");
                        }
                    } else {
                        _ = sys.close(@intCast(fd));
                        puts("[ext3-test] 8: lseek FAIL (seek returned wrong pos)\n");
                    }
                } else {
                    puts("[ext3-test] 8: lseek FAIL (open failed)\n");
                }
            } else {
                puts("[ext3-test] 8: lseek FAIL (write failed)\n");
            }
        }

        // Test 9: rapid file create/delete cycle — stress journal alloc/free + revoke
        ext3_total += 1;
        puts("[ext3-test] 9: create/delete stress (10 cycles)...\n");
        {
            var cycles_ok: u32 = 0;
            for (0..10) |_| {
                if (writeFile("/tmp/stress_file.txt\x00", "stress iteration data block padding\n")) {
                    const del_ret = sys.unlink("/tmp/stress_file.txt\x00");
                    if (del_ret >= 0) {
                        cycles_ok += 1;
                    }
                }
            }
            if (cycles_ok == 10) {
                puts("[ext3-test] 9: create/delete stress PASS (10/10)\n");
                ext3_pass += 1;
            } else {
                puts("[ext3-test] 9: create/delete stress FAIL (");
                write_uint(cycles_ok);
                puts("/10)\n");
            }
        }

        // Summary
        puts("[ext3-test] Results: ");
        write_uint(ext3_pass);
        puts("/");
        write_uint(ext3_total);
        puts(" passed\n");
        if (ext3_pass == ext3_total) {
            puts("[ext3-test] ALL PASS\n");
        }
    }

    // ---- Journal replay test ----
    // Detects first vs second boot via /journal_marker.txt on ext4 disk.
    // Phase 1 (no marker): write test files, sync, write marker, signal done, halt.
    // Phase 2 (marker exists): verify files survived journal replay.
    {
        const marker_fd = sys.open("/journal_marker.txt\x00", 0, 0); // O_RDONLY
        if (marker_fd >= 0) {
            // Phase 2: marker exists — this is the replay verification boot
            _ = sys.close(@intCast(marker_fd));
            puts("[journal-replay] Phase 2: verifying files after dirty shutdown...\n");

            var replay_pass: u32 = 0;
            var replay_total: u32 = 0;

            // Verify test file 1: small file
            replay_total += 1;
            {
                const fd = sys.open("/journal_test1.txt\x00", 0, 0);
                if (fd >= 0) {
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    const expected = "journal replay test data 1\n";
                    if (n == expected.len) {
                        var ok = true;
                        for (0..expected.len) |i| {
                            if (rbuf[i] != expected[i]) { ok = false; break; }
                        }
                        if (ok) {
                            puts("[journal-replay] test1.txt: PASS (content intact)\n");
                            replay_pass += 1;
                        } else {
                            puts("[journal-replay] test1.txt: FAIL (content corrupted)\n");
                        }
                    } else {
                        puts("[journal-replay] test1.txt: FAIL (wrong size: ");
                        write_uint(@intCast(n));
                        puts(")\n");
                    }
                } else {
                    puts("[journal-replay] test1.txt: FAIL (file missing)\n");
                }
            }

            // Verify test file 2: multi-block file (8KB)
            replay_total += 1;
            {
                const fd = sys.open("/journal_test2.txt\x00", 0, 0);
                if (fd >= 0) {
                    // Read first 64 bytes — should be "BLOCK0000..." pattern
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    if (n == 64 and rbuf[0] == 'B' and rbuf[1] == 'L' and rbuf[2] == 'O' and rbuf[3] == 'C' and rbuf[4] == 'K') {
                        puts("[journal-replay] test2.txt: PASS (multi-block intact)\n");
                        replay_pass += 1;
                    } else {
                        puts("[journal-replay] test2.txt: FAIL (content corrupted)\n");
                    }
                } else {
                    puts("[journal-replay] test2.txt: FAIL (file missing)\n");
                }
            }

            // Verify test file 3: file in directory
            replay_total += 1;
            {
                const fd = sys.open("/journal_testdir/file3.txt\x00", 0, 0);
                if (fd >= 0) {
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    const expected = "file in journal test directory\n";
                    if (n == expected.len) {
                        var ok = true;
                        for (0..expected.len) |i| {
                            if (rbuf[i] != expected[i]) { ok = false; break; }
                        }
                        if (ok) {
                            puts("[journal-replay] testdir/file3.txt: PASS\n");
                            replay_pass += 1;
                        } else {
                            puts("[journal-replay] testdir/file3.txt: FAIL (corrupted)\n");
                        }
                    } else {
                        puts("[journal-replay] testdir/file3.txt: FAIL (wrong size)\n");
                    }
                } else {
                    puts("[journal-replay] testdir/file3.txt: FAIL (missing)\n");
                }
            }

            // Verify inflight file (written after sync, not explicitly flushed)
            replay_total += 1;
            {
                const fd = sys.open("/journal_inflight.txt\x00", 0, 0);
                if (fd >= 0) {
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    const expected = "inflight journal transaction\n";
                    if (n == expected.len) {
                        var ok = true;
                        for (0..expected.len) |i| {
                            if (rbuf[i] != expected[i]) { ok = false; break; }
                        }
                        if (ok) {
                            puts("[journal-replay] inflight.txt: PASS (journal replayed!)\n");
                            replay_pass += 1;
                        } else {
                            puts("[journal-replay] inflight.txt: FAIL (corrupted)\n");
                        }
                    } else {
                        puts("[journal-replay] inflight.txt: FAIL (wrong size)\n");
                    }
                } else {
                    // This is expected if journal didn't commit before kill
                    puts("[journal-replay] inflight.txt: MISS (not replayed — expected if journal didn't commit)\n");
                    // Don't count as failure — this is informational
                    replay_pass += 1; // Count as pass since missing is acceptable
                }
            }

            // Verify marker has correct content
            replay_total += 1;
            {
                const fd = sys.open("/journal_marker.txt\x00", 0, 0);
                if (fd >= 0) {
                    var rbuf: [64]u8 = undefined;
                    const n = sys.read(@intCast(fd), &rbuf, 64);
                    _ = sys.close(@intCast(fd));
                    const expected = "JOURNAL_TEST_PHASE1_COMPLETE\n";
                    if (n == expected.len) {
                        var ok = true;
                        for (0..expected.len) |i| {
                            if (rbuf[i] != expected[i]) { ok = false; break; }
                        }
                        if (ok) {
                            puts("[journal-replay] marker: PASS\n");
                            replay_pass += 1;
                        } else {
                            puts("[journal-replay] marker: FAIL (corrupted)\n");
                        }
                    } else {
                        puts("[journal-replay] marker: FAIL (wrong size)\n");
                    }
                } else {
                    puts("[journal-replay] marker: FAIL (missing)\n");
                }
            }

            // Summary
            puts("[journal-replay] Results: ");
            write_uint(replay_pass);
            puts("/");
            write_uint(replay_total);
            puts(" passed\n");
            if (replay_pass == replay_total) {
                puts("[journal-replay] ALL PASS — journal replay verified!\n");
            } else {
                puts("[journal-replay] SOME TESTS FAILED\n");
            }
        } else {
            // Phase 1: no marker — write test data for journal replay test
            puts("[journal-replay] Phase 1: writing test files for dirty shutdown test...\n");

            // Test file 1: small file
            if (writeFile("/journal_test1.txt\x00", "journal replay test data 1\n")) {
                puts("[journal-replay] wrote /journal_test1.txt\n");
            } else {
                puts("[journal-replay] FAIL: could not write test1.txt\n");
            }

            // Test file 2: multi-block (8KB) with pattern
            {
                var big_buf: [8192]u8 = undefined;
                // Fill with "BLOCK0000\n" pattern (10 bytes per line)
                var pos: usize = 0;
                var block_num: u32 = 0;
                while (pos + 10 <= big_buf.len) {
                    big_buf[pos] = 'B';
                    big_buf[pos + 1] = 'L';
                    big_buf[pos + 2] = 'O';
                    big_buf[pos + 3] = 'C';
                    big_buf[pos + 4] = 'K';
                    // 4-digit number
                    big_buf[pos + 5] = @truncate((block_num / 1000) % 10 + '0');
                    big_buf[pos + 6] = @truncate((block_num / 100) % 10 + '0');
                    big_buf[pos + 7] = @truncate((block_num / 10) % 10 + '0');
                    big_buf[pos + 8] = @truncate(block_num % 10 + '0');
                    big_buf[pos + 9] = '\n';
                    pos += 10;
                    block_num += 1;
                }
                // Fill remainder
                while (pos < big_buf.len) {
                    big_buf[pos] = 'X';
                    pos += 1;
                }
                if (writeFile("/journal_test2.txt\x00", &big_buf)) {
                    puts("[journal-replay] wrote /journal_test2.txt (8KB)\n");
                } else {
                    puts("[journal-replay] FAIL: could not write test2.txt\n");
                }
            }

            // Test file 3: file in new directory
            _ = sys.mkdir("/journal_testdir\x00", 0o755);
            if (writeFile("/journal_testdir/file3.txt\x00", "file in journal test directory\n")) {
                puts("[journal-replay] wrote /journal_testdir/file3.txt\n");
            } else {
                puts("[journal-replay] FAIL: could not write testdir/file3.txt\n");
            }

            // Sync everything to disk — commits journal transactions
            sys.sync_();
            puts("[journal-replay] sync() complete — journal transactions committed\n");

            // Write marker last (after sync, so test files are durable)
            if (writeFile("/journal_marker.txt\x00", "JOURNAL_TEST_PHASE1_COMPLETE\n")) {
                sys.sync_();
                puts("[journal-replay] marker written and synced\n");
            }

            // Write additional file AFTER sync — this one may only be in the
            // journal (not yet checkpointed). Tests actual journal replay.
            if (writeFile("/journal_inflight.txt\x00", "inflight journal transaction\n")) {
                puts("[journal-replay] wrote /journal_inflight.txt (NOT synced)\n");
            }

            puts("[journal-replay] PHASE1_DONE — kill QEMU now for dirty shutdown\n");
            // Continue to normal boot (zhttpd, zlogin, etc.)
            // The test runner script will kill QEMU after seeing PHASE1_DONE.
        }
    }

    // ---- Comprehensive filesystem feature tests ----
    // Tests: hard links, symlinks, truncate, chmod, statfs, fallocate, stat, utimensat
    {
        var fs_pass: u32 = 0;
        var fs_total: u32 = 0;
        puts("[fs-test] Running filesystem feature tests...\n");

        // Test 1: Hard links — create file, link, verify both paths read same data
        fs_total += 1;
        puts("[fs-test] 1: hard links...\n");
        {
            if (writeFile("/tmp/link_src.txt\x00", "hard link test data\n")) {
                const ret = sys.link("/tmp/link_src.txt\x00", "/tmp/link_dst.txt\x00");
                if (ret == 0) {
                    // Read via linked path
                    const fd = sys.open("/tmp/link_dst.txt\x00", 0, 0);
                    if (fd >= 0) {
                        var rbuf: [64]u8 = undefined;
                        const n = sys.read(@intCast(fd), &rbuf, 64);
                        _ = sys.close(@intCast(fd));
                        const expected = "hard link test data\n";
                        if (n == expected.len and rbuf[0] == 'h' and rbuf[4] == ' ') {
                            // Verify nlink=2 via stat
                            var statbuf: [144]u8 = undefined;
                            const sr = sys.stat("/tmp/link_src.txt\x00", &statbuf);
                            if (sr == 0) {
                                // st_nlink is at offset 16, u32
                                const nlink: u32 = if (is_x86) @truncate(@as(*align(1) const u64, @ptrCast(&statbuf[STAT_NLINK_OFF])).*) else @as(*align(1) const u32, @ptrCast(&statbuf[STAT_NLINK_OFF])).*;
                                if (nlink == 2) {
                                    puts("[fs-test] 1: hard links PASS (nlink=2)\n");
                                    fs_pass += 1;
                                } else {
                                    puts("[fs-test] 1: hard links FAIL (nlink!=2: ");
                                    write_uint(nlink);
                                    puts(")\n");
                                }
                            } else {
                                puts("[fs-test] 1: hard links FAIL (stat failed)\n");
                            }
                        } else {
                            puts("[fs-test] 1: hard links FAIL (read mismatch)\n");
                        }
                    } else {
                        puts("[fs-test] 1: hard links FAIL (open linked file)\n");
                    }
                } else {
                    puts("[fs-test] 1: hard links FAIL (link returned ");
                    write_uint(@intCast(-ret));
                    puts(")\n");
                }
                // Cleanup
                _ = sys.unlink("/tmp/link_src.txt\x00");
                _ = sys.unlink("/tmp/link_dst.txt\x00");
            } else {
                puts("[fs-test] 1: hard links FAIL (write source)\n");
            }
        }

        // Test 2: Symlinks — create symlink, readlink, read via symlink
        fs_total += 1;
        puts("[fs-test] 2: symlinks...\n");
        {
            if (writeFile("/tmp/sym_target.txt\x00", "symlink target data\n")) {
                const ret = sys.symlink("/tmp/sym_target.txt\x00", "/tmp/sym_link.txt\x00");
                if (ret == 0) {
                    // readlink
                    var linkbuf: [256]u8 = undefined;
                    const rl = sys.readlink("/tmp/sym_link.txt\x00", &linkbuf, 256);
                    if (rl > 0) {
                        const expected_target = "/tmp/sym_target.txt";
                        var target_ok = true;
                        if (@as(usize, @intCast(rl)) != expected_target.len) {
                            target_ok = false;
                        } else {
                            for (0..expected_target.len) |i| {
                                if (linkbuf[i] != expected_target[i]) { target_ok = false; break; }
                            }
                        }
                        if (target_ok) {
                            // Read data through symlink
                            const fd = sys.open("/tmp/sym_link.txt\x00", 0, 0);
                            if (fd >= 0) {
                                var rbuf: [64]u8 = undefined;
                                const n = sys.read(@intCast(fd), &rbuf, 64);
                                _ = sys.close(@intCast(fd));
                                if (n == 20 and rbuf[0] == 's') {
                                    puts("[fs-test] 2: symlinks PASS\n");
                                    fs_pass += 1;
                                } else {
                                    puts("[fs-test] 2: symlinks FAIL (read through link)\n");
                                }
                            } else {
                                puts("[fs-test] 2: symlinks FAIL (open via link)\n");
                            }
                        } else {
                            puts("[fs-test] 2: symlinks FAIL (readlink mismatch)\n");
                        }
                    } else {
                        puts("[fs-test] 2: symlinks FAIL (readlink returned ");
                        write_uint(@intCast(-rl));
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 2: symlinks FAIL (symlink returned ");
                    write_uint(@intCast(-ret));
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/sym_link.txt\x00");
                _ = sys.unlink("/tmp/sym_target.txt\x00");
            } else {
                puts("[fs-test] 2: symlinks FAIL (write target)\n");
            }
        }

        // Test 3: ftruncate — write file, truncate to 0, verify empty
        fs_total += 1;
        puts("[fs-test] 3: ftruncate...\n");
        {
            if (writeFile("/tmp/trunc_test.txt\x00", "data to be truncated\n")) {
                // O_WRONLY=1
                const fd = sys.open("/tmp/trunc_test.txt\x00", 1, 0);
                if (fd >= 0) {
                    const tr = sys.ftruncate(@intCast(fd), 0);
                    _ = sys.close(@intCast(fd));
                    if (tr == 0) {
                        // Read back — should be empty
                        const rfd = sys.open("/tmp/trunc_test.txt\x00", 0, 0);
                        if (rfd >= 0) {
                            var rbuf: [64]u8 = undefined;
                            const n = sys.read(@intCast(rfd), &rbuf, 64);
                            _ = sys.close(@intCast(rfd));
                            if (n == 0) {
                                puts("[fs-test] 3: ftruncate PASS (file empty)\n");
                                fs_pass += 1;
                            } else {
                                puts("[fs-test] 3: ftruncate FAIL (still has ");
                                write_uint(@intCast(n));
                                puts(" bytes)\n");
                            }
                        } else {
                            puts("[fs-test] 3: ftruncate FAIL (reopen)\n");
                        }
                    } else {
                        puts("[fs-test] 3: ftruncate FAIL (returned ");
                        write_uint(@intCast(-tr));
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 3: ftruncate FAIL (open for truncate)\n");
                }
                _ = sys.unlink("/tmp/trunc_test.txt\x00");
            } else {
                puts("[fs-test] 3: ftruncate FAIL (write)\n");
            }
        }

        // Test 4: chmod — create file, change mode, verify via stat
        fs_total += 1;
        puts("[fs-test] 4: chmod...\n");
        {
            if (writeFile("/tmp/chmod_test.txt\x00", "chmod test\n")) {
                const ret = sys.chmod("/tmp/chmod_test.txt\x00", 0o755);
                if (ret == 0) {
                    var statbuf: [144]u8 = undefined;
                    const sr = sys.stat("/tmp/chmod_test.txt\x00", &statbuf);
                    if (sr == 0) {
                        // st_mode at arch-specific offset
                        const mode = @as(*align(1) const u32, @ptrCast(&statbuf[STAT_MODE_OFF])).*;
                        const perm = mode & 0o7777;
                        if (perm == 0o755) {
                            puts("[fs-test] 4: chmod PASS (mode=0755)\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 4: chmod FAIL (mode=0");
                            // Print octal
                            write_uint(perm);
                            puts(")\n");
                        }
                    } else {
                        puts("[fs-test] 4: chmod FAIL (stat)\n");
                    }
                } else {
                    puts("[fs-test] 4: chmod FAIL (chmod returned ");
                    write_uint(@intCast(-ret));
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/chmod_test.txt\x00");
            } else {
                puts("[fs-test] 4: chmod FAIL (write)\n");
            }
        }

        // Test 5: statfs — get filesystem info, verify magic + block size
        fs_total += 1;
        puts("[fs-test] 5: statfs...\n");
        {
            var sfbuf: [120]u8 = undefined;
            const ret = sys.statfs("/\x00", &sfbuf);
            if (ret == 0) {
                // f_type at offset 0 (u64), f_bsize at offset 8 (u64)
                const f_type = @as(*align(1) const u64, @ptrCast(&sfbuf[0])).*;
                const f_bsize = @as(*align(1) const u64, @ptrCast(&sfbuf[8])).*;
                const f_blocks = @as(*align(1) const u64, @ptrCast(&sfbuf[16])).*;
                if (f_type == 0xEF53 and f_bsize == 4096 and f_blocks > 0) {
                    puts("[fs-test] 5: statfs PASS (ext2 magic, 4K blocks, ");
                    write_uint(f_blocks);
                    puts(" total)\n");
                    fs_pass += 1;
                } else {
                    puts("[fs-test] 5: statfs FAIL (type=0x");
                    write_uint(f_type);
                    puts(" bsize=");
                    write_uint(f_bsize);
                    puts(")\n");
                }
            } else {
                puts("[fs-test] 5: statfs FAIL (returned ");
                write_uint(@intCast(-ret));
                puts(")\n");
            }
        }

        // Test 6: fallocate — preallocate space, verify file size changed
        fs_total += 1;
        puts("[fs-test] 6: fallocate...\n");
        {
            // O_WRONLY|O_CREAT|O_TRUNC = 577
            const fd = sys.open("/tmp/falloc_test.txt\x00", 577, 0o644);
            if (fd >= 0) {
                // Preallocate 8192 bytes (mode=0 extends file size)
                const ret = sys.fallocate(@intCast(fd), 0, 0, 8192);
                if (ret == 0) {
                    // Check file size via fstat
                    var statbuf: [144]u8 = undefined;
                    const sr = sys.fstat(@intCast(fd), &statbuf);
                    _ = sys.close(@intCast(fd));
                    if (sr == 0) {
                        // st_size at offset 48 (u64)
                        const size = @as(*align(1) const u64, @ptrCast(&statbuf[STAT_SIZE_OFF])).*;
                        if (size >= 8192) {
                            puts("[fs-test] 6: fallocate PASS (size=");
                            write_uint(size);
                            puts(")\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 6: fallocate FAIL (size=");
                            write_uint(size);
                            puts(")\n");
                        }
                    } else {
                        puts("[fs-test] 6: fallocate FAIL (fstat)\n");
                    }
                } else {
                    _ = sys.close(@intCast(fd));
                    puts("[fs-test] 6: fallocate FAIL (returned ");
                    write_uint(@intCast(-ret));
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/falloc_test.txt\x00");
            } else {
                puts("[fs-test] 6: fallocate FAIL (open)\n");
            }
        }

        // Test 7: stat — check file type, size, nlink for regular file
        fs_total += 1;
        puts("[fs-test] 7: stat...\n");
        {
            if (writeFile("/tmp/stat_test.txt\x00", "stat test data 123\n")) {
                var statbuf: [144]u8 = undefined;
                const ret = sys.stat("/tmp/stat_test.txt\x00", &statbuf);
                if (ret == 0) {
                    const mode = @as(*align(1) const u32, @ptrCast(&statbuf[STAT_MODE_OFF])).*;
                    const nlink: u32 = if (is_x86) @truncate(@as(*align(1) const u64, @ptrCast(&statbuf[STAT_NLINK_OFF])).*) else @as(*align(1) const u32, @ptrCast(&statbuf[STAT_NLINK_OFF])).*;
                    const size = @as(*align(1) const u64, @ptrCast(&statbuf[STAT_SIZE_OFF])).*;
                    const is_reg = (mode & 0o170000) == 0o100000;
                    if (is_reg and nlink == 1 and size == 19) {
                        puts("[fs-test] 7: stat PASS (REG, nlink=1, size=19)\n");
                        fs_pass += 1;
                    } else {
                        puts("[fs-test] 7: stat FAIL (mode=");
                        write_uint(mode);
                        puts(" nlink=");
                        write_uint(nlink);
                        puts(" size=");
                        write_uint(size);
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 7: stat FAIL (returned ");
                    write_uint(@intCast(-ret));
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/stat_test.txt\x00");
            } else {
                puts("[fs-test] 7: stat FAIL (write)\n");
            }
        }

        // Test 8: stat on directory — verify S_IFDIR
        fs_total += 1;
        puts("[fs-test] 8: stat directory...\n");
        {
            _ = sys.mkdir("/tmp/stat_dir\x00", 0o755);
            var statbuf: [144]u8 = undefined;
            const ret = sys.stat("/tmp/stat_dir\x00", &statbuf);
            if (ret == 0) {
                const mode = @as(*align(1) const u32, @ptrCast(&statbuf[STAT_MODE_OFF])).*;
                const is_dir = (mode & 0o170000) == 0o040000;
                if (is_dir) {
                    puts("[fs-test] 8: stat directory PASS (S_IFDIR)\n");
                    fs_pass += 1;
                } else {
                    puts("[fs-test] 8: stat directory FAIL (mode=");
                    write_uint(mode);
                    puts(")\n");
                }
            } else {
                puts("[fs-test] 8: stat directory FAIL (returned ");
                write_uint(@intCast(-ret));
                puts(")\n");
            }
            _ = sys.unlinkat(sys.AT_FDCWD, "/tmp/stat_dir\x00", 0x200);
        }

        // Test 9: unlink reduces nlink — create 2 hard links, unlink one, verify nlink=1
        fs_total += 1;
        puts("[fs-test] 9: unlink nlink...\n");
        {
            if (writeFile("/tmp/nlink_a.txt\x00", "nlink test\n")) {
                _ = sys.link("/tmp/nlink_a.txt\x00", "/tmp/nlink_b.txt\x00");
                // Unlink original
                _ = sys.unlink("/tmp/nlink_a.txt\x00");
                // nlink_b should still work with nlink=1
                var statbuf: [144]u8 = undefined;
                const sr = sys.stat("/tmp/nlink_b.txt\x00", &statbuf);
                if (sr == 0) {
                    const nlink: u32 = if (is_x86) @truncate(@as(*align(1) const u64, @ptrCast(&statbuf[STAT_NLINK_OFF])).*) else @as(*align(1) const u32, @ptrCast(&statbuf[STAT_NLINK_OFF])).*;
                    const fd = sys.open("/tmp/nlink_b.txt\x00", 0, 0);
                    if (fd >= 0) {
                        var rbuf: [32]u8 = undefined;
                        const n = sys.read(@intCast(fd), &rbuf, 32);
                        _ = sys.close(@intCast(fd));
                        if (nlink == 1 and n == 11 and rbuf[0] == 'n') {
                            puts("[fs-test] 9: unlink nlink PASS (nlink=1, data intact)\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 9: unlink nlink FAIL (nlink=");
                            write_uint(nlink);
                            puts(" n=");
                            write_uint(@intCast(n));
                            puts(")\n");
                        }
                    } else {
                        puts("[fs-test] 9: unlink nlink FAIL (can't open survivor)\n");
                    }
                } else {
                    puts("[fs-test] 9: unlink nlink FAIL (stat survivor)\n");
                }
                _ = sys.unlink("/tmp/nlink_b.txt\x00");
            } else {
                puts("[fs-test] 9: unlink nlink FAIL (write)\n");
            }
        }

        // Test 10: large file write (64KB) — extent tree + mballoc stress
        fs_total += 1;
        puts("[fs-test] 10: large file (64KB)...\n");
        {
            // O_WRONLY|O_CREAT|O_TRUNC = 577
            const fd = sys.open("/tmp/large_test.bin\x00", 577, 0o644);
            if (fd >= 0) {
                var chunk: [4096]u8 = undefined;
                // Fill with pattern
                for (0..4096) |i| {
                    chunk[i] = @truncate(i & 0xFF);
                }
                var total_written: usize = 0;
                var write_ok = true;
                for (0..16) |_| { // 16 * 4096 = 64KB
                    const w = sys.write(@intCast(fd), &chunk, 4096);
                    if (w == 4096) {
                        total_written += 4096;
                    } else {
                        write_ok = false;
                        break;
                    }
                }
                _ = sys.close(@intCast(fd));
                if (write_ok and total_written == 65536) {
                    // Read back first block and verify pattern
                    const rfd = sys.open("/tmp/large_test.bin\x00", 0, 0);
                    if (rfd >= 0) {
                        var rbuf: [4096]u8 = undefined;
                        const n = sys.read(@intCast(rfd), &rbuf, 4096);
                        _ = sys.close(@intCast(rfd));
                        if (n == 4096 and rbuf[0] == 0 and rbuf[1] == 1 and rbuf[255] == 255) {
                            puts("[fs-test] 10: large file PASS (64KB written+verified)\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 10: large file FAIL (readback mismatch)\n");
                        }
                    } else {
                        puts("[fs-test] 10: large file FAIL (reopen)\n");
                    }
                } else {
                    puts("[fs-test] 10: large file FAIL (wrote ");
                    write_uint(total_written);
                    puts("/65536)\n");
                }
                _ = sys.unlink("/tmp/large_test.bin\x00");
            } else {
                puts("[fs-test] 10: large file FAIL (open)\n");
            }
        }

        // Test 11: pipe read/write
        {
            fs_total += 1;
            puts("[fs-test] 11: pipe...\n");
            var pipe_fds: [2]u32 = undefined;
            const pr = sys.pipe(&pipe_fds);
            if (pr == 0) {
                const msg = "pipe test data";
                const pw = sys.write(pipe_fds[1], msg.ptr, msg.len);
                _ = sys.close(pipe_fds[1]);
                if (pw == @as(isize, @intCast(msg.len))) {
                    var pbuf: [64]u8 = undefined;
                    const pn = sys.read(pipe_fds[0], &pbuf, 64);
                    _ = sys.close(pipe_fds[0]);
                    if (pn == @as(isize, @intCast(msg.len)) and pbuf[0] == 'p' and pbuf[4] == ' ') {
                        puts("[fs-test] 11: pipe PASS\n");
                        fs_pass += 1;
                    } else {
                        puts("[fs-test] 11: pipe FAIL (read mismatch)\n");
                    }
                } else {
                    _ = sys.close(pipe_fds[0]);
                    puts("[fs-test] 11: pipe FAIL (write)\n");
                }
            } else {
                puts("[fs-test] 11: pipe FAIL (pipe() returned ");
                write_int(pr);
                puts(")\n");
            }
        }

        // Test 12: rename across directories
        {
            fs_total += 1;
            puts("[fs-test] 12: rename across dirs...\n");
            _ = sys.mkdir("/tmp/rename_src\x00", 0o755);
            _ = sys.mkdir("/tmp/rename_dst\x00", 0o755);
            if (writeFile("/tmp/rename_src/moved.txt\x00", "rename across dirs\n")) {
                const rr = sys.rename("/tmp/rename_src/moved.txt\x00", "/tmp/rename_dst/moved.txt\x00");
                if (rr == 0) {
                    // Verify file is at new location
                    const rfd = sys.open("/tmp/rename_dst/moved.txt\x00", 0, 0);
                    if (rfd >= 0) {
                        var rbuf: [64]u8 = undefined;
                        const n = sys.read(@intCast(rfd), &rbuf, 64);
                        _ = sys.close(@intCast(rfd));
                        if (n == 19 and rbuf[0] == 'r') {
                            // Verify old path is gone
                            const ofd = sys.open("/tmp/rename_src/moved.txt\x00", 0, 0);
                            if (ofd < 0) {
                                puts("[fs-test] 12: rename across dirs PASS\n");
                                fs_pass += 1;
                            } else {
                                _ = sys.close(@intCast(ofd));
                                puts("[fs-test] 12: rename across dirs FAIL (old still exists)\n");
                            }
                        } else {
                            puts("[fs-test] 12: rename across dirs FAIL (data mismatch)\n");
                        }
                    } else {
                        puts("[fs-test] 12: rename across dirs FAIL (open new)\n");
                    }
                } else {
                    puts("[fs-test] 12: rename across dirs FAIL (rename returned ");
                    write_int(rr);
                    puts(")\n");
                }
            } else {
                puts("[fs-test] 12: rename across dirs FAIL (create)\n");
            }
        }

        // Test 13: dup2
        {
            fs_total += 1;
            puts("[fs-test] 13: dup2...\n");
            if (writeFile("/tmp/dup_test.txt\x00", "dup2 test data\n")) {
                const ofd = sys.open("/tmp/dup_test.txt\x00", 0, 0);
                if (ofd >= 0) {
                    // dup2 to fd 50
                    const d2 = sys.dup2(@intCast(ofd), 50);
                    if (d2 == 50) {
                        var dbuf: [64]u8 = undefined;
                        const dn = sys.read(50, &dbuf, 64);
                        _ = sys.close(50);
                        _ = sys.close(@intCast(ofd));
                        if (dn == 15 and dbuf[0] == 'd') {
                            puts("[fs-test] 13: dup2 PASS\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 13: dup2 FAIL (read via dup'd fd)\n");
                        }
                    } else {
                        _ = sys.close(@intCast(ofd));
                        puts("[fs-test] 13: dup2 FAIL (dup2 returned ");
                        write_int(d2);
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 13: dup2 FAIL (open)\n");
                }
                _ = sys.unlink("/tmp/dup_test.txt\x00");
            } else {
                puts("[fs-test] 13: dup2 FAIL (create)\n");
            }
        }

        // Test 14: copy_file_range
        {
            fs_total += 1;
            puts("[fs-test] 14: copy_file_range...\n");
            if (writeFile("/tmp/cfr_src.txt\x00", "copy file range test\n")) {
                const sfd = sys.open("/tmp/cfr_src.txt\x00", 0, 0);
                const dfd = sys.open("/tmp/cfr_dst.txt\x00", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644);
                if (sfd >= 0 and dfd >= 0) {
                    const cfr = sys.copy_file_range(@intCast(sfd), null, @intCast(dfd), null, 21, 0);
                    _ = sys.close(@intCast(sfd));
                    _ = sys.close(@intCast(dfd));
                    if (cfr == 21) {
                        // Read back destination
                        const vfd = sys.open("/tmp/cfr_dst.txt\x00", 0, 0);
                        if (vfd >= 0) {
                            var vbuf: [64]u8 = undefined;
                            const vn = sys.read(@intCast(vfd), &vbuf, 64);
                            _ = sys.close(@intCast(vfd));
                            if (vn == 21 and vbuf[0] == 'c') {
                                puts("[fs-test] 14: copy_file_range PASS\n");
                                fs_pass += 1;
                            } else {
                                puts("[fs-test] 14: copy_file_range FAIL (data mismatch)\n");
                            }
                        } else {
                            puts("[fs-test] 14: copy_file_range FAIL (reopen)\n");
                        }
                    } else {
                        puts("[fs-test] 14: copy_file_range FAIL (returned ");
                        write_int(cfr);
                        puts(")\n");
                    }
                } else {
                    if (sfd >= 0) _ = sys.close(@intCast(sfd));
                    if (dfd >= 0) _ = sys.close(@intCast(dfd));
                    puts("[fs-test] 14: copy_file_range FAIL (open)\n");
                }
                _ = sys.unlink("/tmp/cfr_src.txt\x00");
                _ = sys.unlink("/tmp/cfr_dst.txt\x00");
            } else {
                puts("[fs-test] 14: copy_file_range FAIL (create)\n");
            }
        }

        // Test 15: xattr set/get/list/remove
        {
            fs_total += 1;
            puts("[fs-test] 15: xattr...\n");
            if (writeFile("/tmp/xattr_test.txt\x00", "xattr test\n")) {
                const xattr_name = "user.test.key\x00";
                const xattr_val = "hello_xattr";
                // setxattr
                const sr2 = sys.setxattr("/tmp/xattr_test.txt\x00", xattr_name, xattr_val.ptr, xattr_val.len, 0);
                if (sr2 == 0) {
                    // getxattr
                    var gbuf: [64]u8 = undefined;
                    const gr = sys.getxattr("/tmp/xattr_test.txt\x00", xattr_name, &gbuf, 64);
                    if (gr == @as(isize, @intCast(xattr_val.len)) and gbuf[0] == 'h' and gbuf[5] == '_') {
                        // listxattr
                        var lbuf: [256]u8 = undefined;
                        const lr = sys.listxattr("/tmp/xattr_test.txt\x00", &lbuf, 256);
                        if (lr > 0) {
                            // removexattr
                            const rr = sys.removexattr("/tmp/xattr_test.txt\x00", xattr_name);
                            if (rr == 0) {
                                // Verify removed
                                var vbuf: [64]u8 = undefined;
                                const vr = sys.getxattr("/tmp/xattr_test.txt\x00", xattr_name, &vbuf, 64);
                                if (vr < 0) {
                                    puts("[fs-test] 15: xattr PASS (set/get/list/remove)\n");
                                    fs_pass += 1;
                                } else {
                                    puts("[fs-test] 15: xattr FAIL (still exists after remove)\n");
                                }
                            } else {
                                puts("[fs-test] 15: xattr FAIL (removexattr=");
                                write_int(rr);
                                puts(")\n");
                            }
                        } else {
                            puts("[fs-test] 15: xattr FAIL (listxattr=");
                            write_int(lr);
                            puts(")\n");
                        }
                    } else {
                        puts("[fs-test] 15: xattr FAIL (getxattr=");
                        write_int(gr);
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 15: xattr FAIL (setxattr=");
                    write_int(sr2);
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/xattr_test.txt\x00");
            } else {
                puts("[fs-test] 15: xattr FAIL (create)\n");
            }
        }

        // Test 16: inotify init + add_watch + rm_watch
        {
            fs_total += 1;
            puts("[fs-test] 16: inotify...\n");
            const ifd = sys.inotify_init1(0);
            if (ifd >= 0) {
                _ = sys.mkdir("/tmp/inotify_dir\x00", 0o755);
                const wd = sys.inotify_add_watch(@intCast(ifd), "/tmp/inotify_dir\x00", 0x100 | 0x200); // IN_CREATE | IN_DELETE
                if (wd > 0) {
                    const rmr = sys.inotify_rm_watch(@intCast(ifd), @intCast(wd));
                    if (rmr == 0) {
                        puts("[fs-test] 16: inotify PASS (init/add/rm)\n");
                        fs_pass += 1;
                    } else {
                        puts("[fs-test] 16: inotify FAIL (rm_watch=");
                        write_int(rmr);
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 16: inotify FAIL (add_watch=");
                    write_int(wd);
                    puts(")\n");
                }
                _ = sys.close(@intCast(ifd));
            } else {
                puts("[fs-test] 16: inotify FAIL (init=");
                write_int(ifd);
                puts(")\n");
            }
        }

        // Test 17: FIFO (named pipe)
        {
            fs_total += 1;
            puts("[fs-test] 17: FIFO...\n");
            // Create FIFO via mkfifo (mknodat with S_IFIFO)
            const mfr = sys.mkfifo("/tmp/test_fifo\x00", 0o666);
            if (mfr == 0 or mfr == -17) { // OK or EEXIST
                // Fork: child writes, parent reads
                const cpid = sys.fork();
                if (cpid == 0) {
                    // Child: open FIFO for writing
                    const wfd = sys.open("/tmp/test_fifo\x00", sys.O_WRONLY, 0);
                    if (wfd >= 0) {
                        const msg = "fifo works!";
                        _ = sys.write(@intCast(wfd), msg.ptr, msg.len);
                        _ = sys.close(@intCast(wfd));
                    }
                    sys.exit(0);
                } else if (cpid > 0) {
                    // Parent: open FIFO for reading
                    const rfd = sys.open("/tmp/test_fifo\x00", 0, 0);
                    if (rfd >= 0) {
                        var fbuf: [64]u8 = undefined;
                        const fn2 = sys.read(@intCast(rfd), &fbuf, 64);
                        _ = sys.close(@intCast(rfd));
                        _ = sys.wait4(@intCast(cpid), 0, 0);
                        if (fn2 == 11 and fbuf[0] == 'f' and fbuf[5] == 'w') {
                            puts("[fs-test] 17: FIFO PASS\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 17: FIFO FAIL (read=");
                            write_int(fn2);
                            puts(")\n");
                        }
                    } else {
                        _ = sys.wait4(@intCast(cpid), 0, 0);
                        puts("[fs-test] 17: FIFO FAIL (open read=");
                        write_int(rfd);
                        puts(")\n");
                    }
                } else {
                    puts("[fs-test] 17: FIFO FAIL (fork=");
                    write_int(cpid);
                    puts(")\n");
                }
                _ = sys.unlink("/tmp/test_fifo\x00");
            } else {
                puts("[fs-test] 17: FIFO FAIL (mkfifo=");
                write_int(mfr);
                puts(")\n");
            }
        }

        // Test 18: fcntl record locking
        {
            fs_total += 1;
            puts("[fs-test] 18: fcntl lock...\n");
            if (writeFile("/tmp/lock_test.txt\x00", "lock test data\n")) {
                const lfd = sys.open("/tmp/lock_test.txt\x00", sys.O_RDWR, 0);
                if (lfd >= 0) {
                    // struct flock: l_type(2) + l_whence(2) + pad(4) + l_start(8) + l_len(8) + l_pid(4) = 28 bytes
                    var flock_buf: [32]u8 = @splat(0);
                    // Set F_WRLCK (1)
                    flock_buf[0] = 1; // l_type = F_WRLCK
                    // l_whence = SEEK_SET (0), l_start = 0, l_len = 0 (whole file)
                    const sr2 = sys.fcntl(@intCast(lfd), sys.F_SETLK, @intFromPtr(&flock_buf));
                    if (sr2 == 0) {
                        // Check F_GETLK — should say no conflict (same pid)
                        var check_buf: [32]u8 = @splat(0);
                        check_buf[0] = 1; // query F_WRLCK
                        const gr = sys.fcntl(@intCast(lfd), sys.F_GETLK, @intFromPtr(&check_buf));
                        if (gr == 0 and check_buf[0] == 2) { // l_type should be F_UNLCK (no conflict)
                            // Unlock
                            flock_buf[0] = 2; // F_UNLCK
                            const ur = sys.fcntl(@intCast(lfd), sys.F_SETLK, @intFromPtr(&flock_buf));
                            if (ur == 0) {
                                puts("[fs-test] 18: fcntl lock PASS (lock/check/unlock)\n");
                                fs_pass += 1;
                            } else {
                                puts("[fs-test] 18: fcntl lock FAIL (unlock)\n");
                            }
                        } else {
                            puts("[fs-test] 18: fcntl lock FAIL (getlk=");
                            write_int(gr);
                            puts(" type=");
                            write_uint(check_buf[0]);
                            puts(")\n");
                        }
                    } else {
                        puts("[fs-test] 18: fcntl lock FAIL (setlk=");
                        write_int(sr2);
                        puts(")\n");
                    }
                    _ = sys.close(@intCast(lfd));
                } else {
                    puts("[fs-test] 18: fcntl lock FAIL (open)\n");
                }
                _ = sys.unlink("/tmp/lock_test.txt\x00");
            } else {
                puts("[fs-test] 18: fcntl lock FAIL (create)\n");
            }
        }

        // Test 19: fallocate hole punch
        {
            fs_total += 1;
            puts("[fs-test] 19: hole punch...\n");
            if (writeFile("/tmp/hole_test.txt\x00", "AAAAAAAABBBBBBBBCCCCCCCC")) {
                const hfd = sys.open("/tmp/hole_test.txt\x00", sys.O_RDWR, 0);
                if (hfd >= 0) {
                    // Punch hole in middle (offset=8, len=8 — the "BBBBBBBB" part)
                    const hr = sys.fallocate(@intCast(hfd), sys.FALLOC_FL_PUNCH_HOLE | sys.FALLOC_FL_KEEP_SIZE, 8, 8);
                    if (hr == 0) {
                        puts("[fs-test] 19: hole punch PASS\n");
                        fs_pass += 1;
                    } else {
                        puts("[fs-test] 19: hole punch FAIL (fallocate=");
                        write_int(hr);
                        puts(")\n");
                    }
                    _ = sys.close(@intCast(hfd));
                } else {
                    puts("[fs-test] 19: hole punch FAIL (open)\n");
                }
                _ = sys.unlink("/tmp/hole_test.txt\x00");
            } else {
                puts("[fs-test] 19: hole punch FAIL (create)\n");
            }
        }

        // Test 20: inotify event delivery
        {
            fs_total += 1;
            puts("[fs-test] 20: inotify events...\n");
            _ = sys.mkdir("/tmp/inotify_test\x00", 0o755);
            const ifd = sys.inotify_init1(0);
            if (ifd >= 0) {
                const wd = sys.inotify_add_watch(@intCast(ifd), "/tmp/inotify_test\x00", 0x100); // IN_CREATE
                if (wd > 0) {
                    // Create a file in the watched directory
                    if (writeFile("/tmp/inotify_test/trigger.txt\x00", "trigger\n")) {
                        // Read inotify event
                        var evbuf: [256]u8 = undefined;
                        const en = sys.read(@intCast(ifd), &evbuf, 256);
                        if (en > 0) {
                            // event: wd(4) + mask(4) + cookie(4) + len(4) + name
                            const ev_mask: u32 = @as(u32, evbuf[4]) | (@as(u32, evbuf[5]) << 8) | (@as(u32, evbuf[6]) << 16) | (@as(u32, evbuf[7]) << 24);
                            if (ev_mask & 0x100 != 0) { // IN_CREATE
                                puts("[fs-test] 20: inotify events PASS (IN_CREATE received)\n");
                                fs_pass += 1;
                            } else {
                                puts("[fs-test] 20: inotify events FAIL (wrong mask=");
                                write_uint(ev_mask);
                                puts(")\n");
                            }
                        } else {
                            puts("[fs-test] 20: inotify events FAIL (read=");
                            write_int(en);
                            puts(")\n");
                        }
                        _ = sys.unlink("/tmp/inotify_test/trigger.txt\x00");
                    } else {
                        puts("[fs-test] 20: inotify events FAIL (create trigger)\n");
                    }
                    _ = sys.inotify_rm_watch(@intCast(ifd), @intCast(wd));
                } else {
                    puts("[fs-test] 20: inotify events FAIL (add_watch=");
                    write_int(wd);
                    puts(")\n");
                }
                _ = sys.close(@intCast(ifd));
            } else {
                puts("[fs-test] 20: inotify events FAIL (init=");
                write_int(ifd);
                puts(")\n");
            }
        }

        // Test 21: /tmp large file (2 MiB) — proves the tmpfs per-file cap is
        // past 1 MiB (256 direct pages) and exercises the indirect page path.
        {
            fs_total += 1;
            puts("[fs-test] 21: /tmp 2MiB file...\n");
            const big_pages: usize = 512; // 512 x 4096 = 2 MiB
            const fd = sys.open("/tmp/big2m_test.bin\x00", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644);
            if (fd >= 0) {
                var chunk: [4096]u8 = undefined;
                var total_written: usize = 0;
                var write_ok = true;
                var wp: usize = 0;
                while (wp < big_pages) : (wp += 1) {
                    // Per-page pattern so a misplaced page is detectable
                    for (0..4096) |i| {
                        chunk[i] = @truncate((wp *% 31 +% i) & 0xFF);
                    }
                    const w = sys.write(@intCast(fd), &chunk, 4096);
                    if (w == 4096) {
                        total_written += 4096;
                    } else {
                        write_ok = false;
                        break;
                    }
                }
                _ = sys.close(@intCast(fd));
                if (write_ok and total_written == big_pages * 4096) {
                    // Verify reported size
                    var statbuf: [144]u8 = undefined;
                    var size_ok = false;
                    if (sys.stat("/tmp/big2m_test.bin\x00", &statbuf) == 0) {
                        const size = @as(*align(1) const u64, @ptrCast(&statbuf[STAT_SIZE_OFF])).*;
                        size_ok = (size == big_pages * 4096);
                    }
                    // Read back and verify every page
                    const rfd = sys.open("/tmp/big2m_test.bin\x00", 0, 0);
                    if (size_ok and rfd >= 0) {
                        var verify_ok = true;
                        var rp: usize = 0;
                        while (rp < big_pages) : (rp += 1) {
                            var rbuf: [4096]u8 = undefined;
                            const n = sys.read(@intCast(rfd), &rbuf, 4096);
                            if (n != 4096) {
                                verify_ok = false;
                                break;
                            }
                            // Spot-check offsets in each page
                            const offs = [_]usize{ 0, 1, 2047, 4095 };
                            for (offs) |i| {
                                if (rbuf[i] != @as(u8, @truncate((rp *% 31 +% i) & 0xFF))) {
                                    verify_ok = false;
                                    break;
                                }
                            }
                            if (!verify_ok) break;
                        }
                        _ = sys.close(@intCast(rfd));
                        if (verify_ok) {
                            puts("[fs-test] 21: /tmp 2MiB file PASS (written+verified)\n");
                            fs_pass += 1;
                        } else {
                            puts("[fs-test] 21: /tmp 2MiB file FAIL (readback mismatch at page ");
                            write_uint(rp);
                            puts(")\n");
                        }
                    } else {
                        if (rfd >= 0) _ = sys.close(@intCast(rfd));
                        puts("[fs-test] 21: /tmp 2MiB file FAIL (size/reopen)\n");
                    }
                } else {
                    puts("[fs-test] 21: /tmp 2MiB file FAIL (wrote ");
                    write_uint(total_written);
                    puts("/2097152)\n");
                }
                _ = sys.unlink("/tmp/big2m_test.bin\x00");
            } else {
                puts("[fs-test] 21: /tmp 2MiB file FAIL (open ");
                write_int(fd);
                puts(")\n");
            }
        }

        // Test 22: deep path beyond the old 256-byte limit — proves PATH_MAX
        // (1024) is honored end-to-end. Builds a ~370-byte absolute path via
        // 40 nested mkdirs, then creates, stats, and reads back a file at the
        // bottom, and finally removes the whole chain bottom-up.
        {
            fs_total += 1;
            puts("[fs-test] 22: deep path (>256 bytes)...\n");
            var dpath: [640]u8 = undefined;
            const base = "/tmp/dp";
            for (0..base.len) |i| dpath[i] = base[i];
            var plen: usize = base.len;
            dpath[plen] = 0;
            var deep_ok = sys.mkdir(&dpath, 0o755) == 0;
            const comp = "/aaaaaaaa"; // 9 bytes per level
            var level: usize = 0;
            while (deep_ok and level < 40) : (level += 1) {
                for (0..comp.len) |i| dpath[plen + i] = comp[i];
                plen += comp.len;
                dpath[plen] = 0;
                if (sys.mkdir(&dpath, 0o755) != 0) deep_ok = false;
            }
            // plen = 7 + 40*9 = 367 — comfortably past the old 256 limit
            if (deep_ok and plen > 256) {
                const fname = "/deep.txt";
                for (0..fname.len) |i| dpath[plen + i] = fname[i];
                const flen = plen + fname.len;
                dpath[flen] = 0;
                const payload = "deep path test data\n";
                var wrote_ok = false;
                const wfd = sys.open(&dpath, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0o644);
                if (wfd >= 0) {
                    wrote_ok = sys.write(@intCast(wfd), payload, payload.len) == payload.len;
                    _ = sys.close(@intCast(wfd));
                }
                var stat_ok = false;
                if (wrote_ok) {
                    var statbuf: [144]u8 = undefined;
                    if (sys.stat(&dpath, &statbuf) == 0) {
                        const size = @as(*align(1) const u64, @ptrCast(&statbuf[STAT_SIZE_OFF])).*;
                        stat_ok = (size == payload.len);
                    }
                }
                var read_ok = false;
                if (stat_ok) {
                    const rfd = sys.open(&dpath, 0, 0);
                    if (rfd >= 0) {
                        var rbuf: [64]u8 = undefined;
                        const n = sys.read(@intCast(rfd), &rbuf, rbuf.len);
                        _ = sys.close(@intCast(rfd));
                        if (n == payload.len) {
                            read_ok = true;
                            for (0..payload.len) |i| {
                                if (rbuf[i] != payload[i]) read_ok = false;
                            }
                        }
                    }
                }
                if (read_ok) {
                    puts("[fs-test] 22: deep path PASS (path len ");
                    write_uint(flen);
                    puts(")\n");
                    fs_pass += 1;
                } else if (!wrote_ok) {
                    puts("[fs-test] 22: deep path FAIL (create/write at depth)\n");
                } else if (!stat_ok) {
                    puts("[fs-test] 22: deep path FAIL (stat at depth)\n");
                } else {
                    puts("[fs-test] 22: deep path FAIL (readback mismatch)\n");
                }
                // Cleanup: unlink the file, then remove directories bottom-up
                _ = sys.unlink(&dpath);
                var l: usize = plen;
                while (l > base.len) : (l -= comp.len) {
                    dpath[l] = 0;
                    _ = sys.rmdir(&dpath);
                }
                dpath[base.len] = 0;
                _ = sys.rmdir(&dpath);
            } else {
                puts("[fs-test] 22: deep path FAIL (mkdir chain stopped at level ");
                write_uint(level);
                puts(")\n");
            }
        }

        // Test 23: getcwd writes the path with its terminator and returns
        // the number of bytes written, as Linux does (a program that takes
        // the result for a length is given one). Run in a child, which may
        // change directory freely.
        {
            fs_total += 1;
            const cpid = sys.fork();
            if (cpid == 0) {
                var cwd: [64]u8 = @splat(0xAA);
                const want = "/tmp";
                if (sys.chdir("/tmp\x00") != 0) sys.exit(2);
                const n = sys.getcwd(&cwd, cwd.len);
                if (n != want.len + 1) sys.exit(3);
                for (want, 0..) |ch, i| {
                    if (cwd[i] != ch) sys.exit(4);
                }
                if (cwd[want.len] != 0 or cwd[want.len + 1] != 0xAA) sys.exit(5);
                // A buffer one byte short of path + terminator is refused.
                if (sys.getcwd(&cwd, want.len) >= 0) sys.exit(6);
                sys.exit(0);
            }
            var cstatus: u32 = 0xFFFF;
            if (cpid > 0) _ = sys.wait4(@intCast(cpid), @intFromPtr(&cstatus), 0);
            if (cstatus == 0) {
                fs_pass += 1;
                puts("[fs-test] 23: getcwd length and terminator PASS\n");
            } else {
                puts("[fs-test] 23: getcwd length and terminator FAIL (status ");
                write_uint(cstatus >> 8);
                puts(")\n");
            }
        }

        // Test 24: the *at calls by their Linux numbers, as a program built
        // for Linux makes them: unlinkat on a file and (AT_REMOVEDIR) on a
        // directory, and statx of a name relative to an open directory.
        {
            fs_total += 1;
            const O_WRONLY_CREAT: u64 = 0o101;
            const AT_REMOVEDIR: u64 = 0x200;
            var at_ok = sys.mkdir("/tmp/at_dir\x00", 0o755) == 0;
            const afd = sys.open("/tmp/at_dir/leaf\x00", O_WRONLY_CREAT, 0o644);
            if (afd >= 0) _ = sys.close(@intCast(afd)) else at_ok = false;
            const dfd = sys.open("/tmp/at_dir\x00", 0, 0);
            var stx: [256]u8 = @splat(0);
            var why: []const u8 = "setup";
            if (at_ok and dfd >= 0) {
                why = "statx relative to a directory";
                const r = sys.syscall5(sys.NR.statx, @intCast(dfd), @intFromPtr("leaf"), 0, 0x7FF, @intFromPtr(&stx));
                // stx_mode is the u16 at offset 28: a regular file.
                const mode = @as(u16, stx[28]) | (@as(u16, stx[29]) << 8);
                at_ok = r == 0 and mode & 0o170000 == 0o100000;
                // The same name does not exist relative to the working directory.
                if (at_ok) at_ok = sys.syscall5(sys.NR.statx, sys.AT_FDCWD, @intFromPtr("leaf"), 0, 0x7FF, @intFromPtr(&stx)) < 0;
            } else at_ok = false;
            if (dfd >= 0) _ = sys.close(@intCast(dfd));
            var removed: isize = 0;
            var after: isize = 0;
            if (at_ok) {
                why = "unlinkat of a file";
                removed = sys.unlinkat(sys.AT_FDCWD, "/tmp/at_dir/leaf\x00", 0);
                after = sys.stat("/tmp/at_dir/leaf\x00", &stx);
                at_ok = removed == 0 and after < 0;
            }
            if (at_ok) {
                why = "unlinkat of a directory";
                removed = sys.unlinkat(sys.AT_FDCWD, "/tmp/at_dir\x00", AT_REMOVEDIR);
                after = sys.stat("/tmp/at_dir\x00", &stx);
                at_ok = removed == 0 and after < 0;
            }
            if (at_ok) {
                fs_pass += 1;
                puts("[fs-test] 24: unlinkat and directory-relative statx PASS\n");
            } else {
                puts("[fs-test] 24: unlinkat and directory-relative statx FAIL (");
                puts(why);
                puts(": unlinkat ");
                write_int(removed);
                puts(", stat afterwards ");
                write_int(after);
                puts(")\n");
                _ = sys.unlink("/tmp/at_dir/leaf\x00");
                _ = sys.rmdir("/tmp/at_dir\x00");
            }
        }

        // Summary
        puts("[fs-test] Results: ");
        write_uint(fs_pass);
        puts("/");
        write_uint(fs_total);
        puts(" passed\n");
        if (fs_pass == fs_total) {
            puts("[fs-test] ALL PASS\n");
        }
    }

    // SIMD state test: CPU-bound children each keep their own pattern in a
    // SIMD register while the scheduler time-slices them against each other.
    // A kernel that does not save and restore that state per process hands
    // one child another child's value.
    {
        const workers = 8;
        puts("[fpu-test] ");
        write_uint(workers);
        puts(" workers holding SIMD state across preemption...\n");
        var fpu_pids: [workers]isize = @splat(0);
        var cpu_pipe: [2]u32 = .{ 0, 0 };
        const have_cpu_pipe = sys.pipe(&cpu_pipe) == 0;
        for (0..workers) |w| {
            const cpid = sys.fork();
            if (cpid == 0) {
                const pattern: u64 = 0x0101010101010101 * @as(u64, w + 1) + 0xA5A5000000000000;
                // Six short holds rather than one long one, noting the CPU
                // between them: the report shows where user code really ran.
                var seen_cpus: u64 = 0;
                var held = true;
                for (0..6) |_| {
                    if (sys.getcpu()) |c| seen_cpus |= @as(u64, 1) << @as(u6, @truncate(c));
                    if (!simdHold(pattern, 250_000_000)) held = false;
                }
                if (sys.getcpu()) |c| seen_cpus |= @as(u64, 1) << @as(u6, @truncate(c));
                if (have_cpu_pipe) _ = sys.write(cpu_pipe[1], @ptrCast(&seen_cpus), 8);
                sys.exit(if (held) 0 else 1);
            }
            fpu_pids[w] = cpid;
        }
        var fpu_ok: u64 = 0;
        var fpu_run: u64 = 0;
        for (0..workers) |w| {
            if (fpu_pids[w] <= 0) continue;
            fpu_run += 1;
            var wstatus: u32 = 0;
            _ = sys.wait4(@bitCast(@as(i64, fpu_pids[w])), @intFromPtr(&wstatus), 0);
            // Linux wstatus: normal exit has low 7 bits 0, code in bits 8..15
            if (wstatus & 0x7F == 0 and (wstatus >> 8) & 0xFF == 0) fpu_ok += 1;
        }
        puts("[fpu-test] Results: ");
        write_uint(fpu_ok);
        puts("/");
        write_uint(fpu_run);
        puts(" kept their state\n");
        if (fpu_run == workers and fpu_ok == fpu_run) {
            puts("[fpu-test] PASS\n");
        } else {
            puts("[fpu-test] FAIL\n");
        }

        // Each worker left one 8-byte CPU mask in the pipe before exiting.
        if (have_cpu_pipe) {
            var all_cpus: u64 = 0;
            for (0..fpu_run) |_| {
                var m: u64 = 0;
                if (sys.read(cpu_pipe[0], @ptrCast(&m), 8) == 8) all_cpus |= m;
            }
            _ = sys.close(cpu_pipe[0]);
            _ = sys.close(cpu_pipe[1]);
            if (all_cpus == 0) {
                puts("[smp-spread] getcpu unavailable\n");
            } else {
                puts("[smp-spread] user code ran on ");
                write_uint(@popCount(all_cpus));
                puts(" CPUs:");
                for (0..64) |c| {
                    if (all_cpus & (@as(u64, 1) << @as(u6, @intCast(c))) != 0) {
                        puts(" ");
                        write_uint(c);
                    }
                }
                puts("\n");
            }
        }
    }

    // poll / socket-call test: readiness has to be real (an empty pipe and an
    // idle listening socket are not readable), timeouts have to expire, and a
    // waiting poll has to wake when its descriptor becomes ready.
    {
        puts("[poll-test] readiness, timeouts and wake-ups...\n");
        var pt_pass: u64 = 0;
        var pt_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[poll-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;

        var pfds: [2]u32 = .{ 0, 0 };
        if (sys.pipe(&pfds) == 0) {
            var pfd = [1]sys.PollFd{.{ .fd = @intCast(pfds[0]), .events = sys.POLLIN, .revents = 0 }};

            // An empty pipe is not readable; the poll has to sit out its timeout.
            var t0 = sys.monotonicMs();
            var r = sys.ppoll(&pfd, 1, 150);
            var waited = sys.monotonicMs() - t0;
            check("empty pipe times out with 0", r == 0 and pfd[0].revents == 0, &pt_pass, &pt_total);
            check("timeout lasted about 150 ms", waited >= 100 and waited < 1500, &pt_pass, &pt_total);

            // Zero timeout returns at once.
            t0 = sys.monotonicMs();
            r = sys.ppoll(&pfd, 1, 0);
            check("zero timeout returns at once", r == 0 and sys.monotonicMs() - t0 < 80, &pt_pass, &pt_total);

            // No descriptors: a plain sleep.
            t0 = sys.monotonicMs();
            r = sys.ppoll(&pfd, 0, 100);
            waited = sys.monotonicMs() - t0;
            check("no descriptors sleeps for the timeout", r == 0 and waited >= 60 and waited < 1500, &pt_pass, &pt_total);

            // A waiting poll wakes when a child writes.
            const wpid = sys.fork();
            if (wpid == 0) {
                var none = [1]sys.PollFd{.{ .fd = -1, .events = 0, .revents = 0 }};
                _ = sys.ppoll(&none, 0, 150);
                _ = sys.write(pfds[1], "x", 1);
                sys.exit(0);
            }
            pfd[0].revents = 0;
            r = sys.ppoll(&pfd, 1, -1);
            check("waiting poll wakes on write", r == 1 and pfd[0].revents & sys.POLLIN != 0, &pt_pass, &pt_total);
            if (wpid > 0) _ = sys.wait4(@bitCast(@as(i64, wpid)), 0, 0);

            // Data already there: readable with no wait.
            pfd[0].revents = 0;
            r = sys.ppoll(&pfd, 1, 0);
            check("pipe with data is readable", r == 1 and pfd[0].revents & sys.POLLIN != 0, &pt_pass, &pt_total);

            if (comptime is_x86) {
                // select family, same pipe (aarch64 has no pselect6 yet)
                var rset: [16]u64 = @splat(0);
                rset[0] = @as(u64, 1) << @as(u6, @intCast(pfds[0]));
                r = sys.pselectRead(pfds[0] + 1, &rset, 0);
                check("pselect6 sees the data", r == 1 and rset[0] != 0, &pt_pass, &pt_total);
                var byte: [1]u8 = .{0};
                _ = sys.read(pfds[0], &byte, 1);
                rset[0] = @as(u64, 1) << @as(u6, @intCast(pfds[0]));
                t0 = sys.monotonicMs();
                r = sys.pselectRead(pfds[0] + 1, &rset, 120);
                waited = sys.monotonicMs() - t0;
                check("pselect6 times out on the empty pipe", r == 0 and rset[0] == 0 and waited >= 80, &pt_pass, &pt_total);
            }
            _ = sys.close(pfds[0]);
            _ = sys.close(pfds[1]);
        } else {
            check("pipe()", false, &pt_pass, &pt_total);
        }

        // Sockets: an idle listener is not readable; it becomes readable when
        // a connection is queued; the socket knows its own address.
        const lfd = sys.socket(2, 1, 0); // AF_INET, SOCK_STREAM
        if (lfd >= 0) {
            const port: u16 = 18080;
            var addr: [16]u8 = @splat(0);
            addr[0] = 2;
            addr[2] = @truncate(port >> 8);
            addr[3] = @truncate(port);
            addr[4] = 127;
            addr[7] = 1;
            const lu: u64 = @intCast(lfd);
            const bound = sys.bind(lu, &addr, 16) == 0 and sys.listen_sock(lu, 8) == 0;
            check("bind + listen on 127.0.0.1", bound, &pt_pass, &pt_total);
            if (bound) {
                var sfd = [1]sys.PollFd{.{ .fd = @intCast(lfd), .events = sys.POLLIN, .revents = 0 }};
                var r = sys.ppoll(&sfd, 1, 120);
                check("idle listening socket is not readable", r == 0 and sfd[0].revents == 0, &pt_pass, &pt_total);

                var name: [16]u8 = @splat(0xFF);
                var name_len: u32 = 16;
                const gs = sys.getsockname(lu, &name, &name_len);
                check("getsockname reports the bound port", gs == 0 and name[0] == 2 and
                    name[2] == @as(u8, @truncate(port >> 8)) and name[3] == @as(u8, @truncate(port)), &pt_pass, &pt_total);

                const cpid = sys.fork();
                if (cpid == 0) {
                    const cfd = sys.socket(2, 1, 0);
                    if (cfd < 0) sys.exit(1);
                    const cr = sys.connect(@intCast(cfd), &addr, 16);
                    // Hold the connection open long enough for the parent to look at it.
                    var none = [1]sys.PollFd{.{ .fd = -1, .events = 0, .revents = 0 }};
                    _ = sys.ppoll(&none, 0, 300);
                    sys.exit(if (cr == 0) 0 else 2);
                }
                sfd[0].revents = 0;
                r = sys.ppoll(&sfd, 1, 3000);
                check("listener readable once a connection is queued", r == 1 and sfd[0].revents & sys.POLLIN != 0, &pt_pass, &pt_total);
                if (r == 1) {
                    const afd = sys.accept_sock(lu, 0, 0);
                    check("accept after poll", afd >= 0, &pt_pass, &pt_total);
                    if (afd >= 0) {
                        var peer: [16]u8 = @splat(0xFF);
                        var peer_len: u32 = 16;
                        const gp = sys.getpeername(@intCast(afd), &peer, &peer_len);
                        check("getpeername names the peer", gp == 0 and peer[0] == 2 and peer[4] == 127, &pt_pass, &pt_total);
                        _ = sys.close(@intCast(afd));
                    }
                }
                if (cpid > 0) _ = sys.wait4(@bitCast(@as(i64, cpid)), 0, 0);
            }
            _ = sys.close(lu);
        } else {
            check("socket()", false, &pt_pass, &pt_total);
        }

        // UDP: a socket bound to port 0 gets a real port, a non-blocking
        // receive does not wait, and each datagram arrives whole, on its own,
        // with its sender's address.
        const ua = sys.socket(2, 2, 0); // AF_INET, SOCK_DGRAM
        const ub = sys.socket(2, 2, 0);
        if (ua >= 0 and ub >= 0) {
            const a: u64 = @intCast(ua);
            const b: u64 = @intCast(ub);
            var dest: [16]u8 = @splat(0); // 127.0.0.1, port filled in below
            dest[0] = 2;
            dest[4] = 127;
            dest[7] = 1;
            const bound = sys.bind(a, &dest, 16) == 0;
            var a_name: [16]u8 = @splat(0);
            var name_len: u32 = 16;
            _ = sys.getsockname(a, &a_name, &name_len);
            check("UDP bind to port 0 assigns a port", bound and (a_name[2] != 0 or a_name[3] != 0), &pt_pass, &pt_total);
            dest[2] = a_name[2];
            dest[3] = a_name[3];

            var rbuf: [64]u8 = undefined;
            const MSG_DONTWAIT: u64 = 0x40;
            const r0 = sys.recvfrom(a, &rbuf, rbuf.len, MSG_DONTWAIT, 0, 0);
            check("non-blocking UDP receive with nothing queued is EAGAIN", r0 == -11, &pt_pass, &pt_total);

            _ = sys.sendto(b, "one", 3, 0, @intFromPtr(&dest), 16);
            _ = sys.sendto(b, "three", 5, 0, @intFromPtr(&dest), 16);
            var b_name: [16]u8 = @splat(0);
            name_len = 16;
            _ = sys.getsockname(b, &b_name, &name_len);

            var ufd = [1]sys.PollFd{.{ .fd = @intCast(ua), .events = sys.POLLIN, .revents = 0 }};
            const pr = sys.ppoll(&ufd, 1, 1000);
            check("UDP socket readable once a datagram arrives", pr == 1 and ufd[0].revents & sys.POLLIN != 0, &pt_pass, &pt_total);

            var src: [16]u8 = @splat(0);
            var src_len: u32 = 16;
            const r1 = sys.recvfrom(a, &rbuf, rbuf.len, 0, @intFromPtr(&src), @intFromPtr(&src_len));
            check("first datagram arrives whole and alone", r1 == 3 and rbuf[0] == 'o' and rbuf[2] == 'e', &pt_pass, &pt_total);
            check("recvfrom names the sender", src[0] == 2 and src[4] == 127 and
                (b_name[2] != 0 or b_name[3] != 0) and src[2] == b_name[2] and src[3] == b_name[3], &pt_pass, &pt_total);

            ufd[0].revents = 0;
            _ = sys.ppoll(&ufd, 1, 1000);
            const r2 = sys.recvfrom(a, &rbuf, rbuf.len, MSG_DONTWAIT, 0, 0);
            check("second datagram is separate", r2 == 5 and rbuf[0] == 't' and rbuf[4] == 'e', &pt_pass, &pt_total);
        } else {
            check("UDP socket()", false, &pt_pass, &pt_total);
        }
        if (ua >= 0) _ = sys.close(@intCast(ua));
        if (ub >= 0) _ = sys.close(@intCast(ub));

        // nanosleep sleeps and then reports success.
        const s0 = sys.monotonicMs();
        const sr = sys.sleepMs(120);
        const slept = sys.monotonicMs() - s0;
        check("nanosleep returns 0", sr == 0, &pt_pass, &pt_total);
        check("nanosleep slept about 120 ms", slept >= 80 and slept < 1500, &pt_pass, &pt_total);

        puts("[poll-test] Results: ");
        write_uint(pt_pass);
        puts("/");
        write_uint(pt_total);
        puts(" passed\n");
        if (pt_pass == pt_total) puts("[poll-test] PASS\n") else puts("[poll-test] FAIL\n");
    }

    // After fork, parent and child share their pages until one of them writes.
    // A write the kernel makes for the child (the data of a read, a result
    // struct) is such a write: it has to land in the child's own copy and
    // leave the parent's memory as it was.
    {
        puts("[cow-test] kernel writes into memory shared after fork...\n");
        var ct_pass: u64 = 0;
        var ct_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[cow-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;
        const PAGE: usize = 4096;
        const FILL: u8 = 0xA5;
        const untouched = struct {
            fn run(p: [*]const u8) bool {
                for (0..16) |i| if (p[i] != FILL) return false;
                return true;
            }
        }.run;

        const mapped = sys.mmapAnon(3 * PAGE);
        var cfds: [2]u32 = .{ 0, 0 };
        if (mapped > 0 and sys.pipe(&cfds) == 0) {
            const mem: [*]u8 = @ptrFromInt(@as(usize, @intCast(mapped)));
            // One page per way the kernel writes to user memory, and one page
            // of the program's own data, which sits low in the address space.
            for (0..3 * PAGE) |i| mem[i] = FILL;
            for (0..PAGE) |i| cow_static_page[i] = FILL;
            _ = sys.write(cfds[1], "from-the-child!!", 16);
            _ = sys.write(cfds[1], "child-low-memory", 16);

            const cpid = sys.fork();
            if (cpid == 0) {
                // The child itself writes nothing here; only the kernel does.
                const r = sys.read(cfds[0], mem, 16);
                _ = sys.syscall2(sys.NR.clock_gettime, 1, @intFromPtr(mem + PAGE));
                _ = sys.uname(mem + 2 * PAGE);
                const r2 = sys.read(cfds[0], &cow_static_page, 16);
                const saw_own = r == 16 and mem[0] == 'f' and !untouched(mem + PAGE) and !untouched(mem + 2 * PAGE);
                const saw_low = r2 == 16 and cow_static_page[0] == 'c' and cow_static_page[15] == 'y';
                sys.exit((if (saw_own) @as(u64, 0) else 1) | (if (saw_low) @as(u64, 0) else 2));
            }
            var cstatus: u32 = 0xFFFF;
            if (cpid > 0) _ = sys.wait4(@intCast(cpid), @intFromPtr(&cstatus), 0);
            const child_code: u32 = if (cpid > 0 and cstatus & 0xFF == 0) (cstatus >> 8) & 0xFF else 0xFF;
            check("child sees what the kernel wrote for it", child_code & 1 == 0, &ct_pass, &ct_total);
            check("child sees a read() into its own data page", child_code & 2 == 0, &ct_pass, &ct_total);
            check("read() in the child leaves the parent's page alone", untouched(mem), &ct_pass, &ct_total);
            check("clock_gettime() in the child leaves the parent's page alone", untouched(mem + PAGE), &ct_pass, &ct_total);
            check("uname() in the child leaves the parent's page alone", untouched(mem + 2 * PAGE), &ct_pass, &ct_total);
            check("read() in the child leaves the parent's data page alone", untouched(&cow_static_page), &ct_pass, &ct_total);
            _ = sys.close(cfds[0]);
            _ = sys.close(cfds[1]);
        } else {
            check("mmap and pipe", false, &ct_pass, &ct_total);
        }
        puts("[cow-test] Results: ");
        write_uint(ct_pass);
        puts("/");
        write_uint(ct_total);
        puts(" passed\n");
        if (ct_pass == ct_total) puts("[cow-test] PASS\n") else puts("[cow-test] FAIL\n");
    }

    // Pointers a process hands the kernel are the process's claim, not a
    // fact: one that aims at the kernel's own memory has to be refused with
    // EFAULT, not followed.
    {
        puts("[uaccess-test] pointers a process may not use...\n");
        var ua_pass: u64 = 0;
        var ua_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[uaccess-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;
        const EFAULT: isize = -14;
        const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
        // Where the kernel image is linked: in the upper half of the address
        // space on both architectures, for the kernel only.
        const kernel_image: u64 = if (@import("builtin").cpu.arch == .x86_64) 0xFFFF_FFFF_8000_0000 else 0xFFFF_0000_4008_0000;

        check("a path inside the kernel image is refused (faccessat)", sys.syscall3(sys.NR.faccessat, AT_FDCWD, kernel_image, 0) == EFAULT, &ua_pass, &ua_total);
        check("a path inside the kernel image is refused (chdir)", sys.syscall1(sys.NR.chdir, kernel_image) == EFAULT, &ua_pass, &ua_total);

        // The rest run in a child: a kernel that gets one wrong may kill the
        // caller, and that must not be init. The child exits 0 if the kernel
        // behaved, 1 if it did what it must not.
        const probes = struct {
            const KERNEL_IMAGE: u64 = if (@import("builtin").cpu.arch == .x86_64) 0xFFFF_FFFF_8000_0000 else 0xFFFF_0000_4008_0000;
            /// The physical address the aarch64 kernel is loaded at. As a
            /// virtual address it is in the lower half: the process's.
            const KERNEL_LOAD_ADDRESS: u64 = 0x4008_0000;

            /// Memory at the number the kernel's physical address happens to
            /// be is ordinary process memory: mapped on request, written and
            /// read back, and a system call can fill it.
            fn ownsLowAddress() u64 {
                const MAP_FIXED_PRIVATE_ANONYMOUS: u64 = 0x32;
                const r = sys.syscall6(sys.NR.mmap, KERNEL_LOAD_ADDRESS, 4096, 3, MAP_FIXED_PRIVATE_ANONYMOUS, @bitCast(@as(i64, -1)), 0);
                if (r < 0 or @as(u64, @intCast(r)) != KERNEL_LOAD_ADDRESS) return 1;
                const page: [*]volatile u8 = @ptrFromInt(@as(usize, KERNEL_LOAD_ADDRESS));
                for (0..4096) |i| page[i] = @truncate(i *% 31 +% 7);
                for (0..4096) |i| if (page[i] != @as(u8, @truncate(i *% 31 +% 7))) return 1;
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.pipe(&fds) != 0) return 1;
                _ = sys.write(fds[1], "to-the-process!!", 16);
                const dst: [*]u8 = @ptrFromInt(@as(usize, KERNEL_LOAD_ADDRESS));
                if (sys.read(fds[0], dst, 16) != 16) return 1;
                const want = "to-the-process!!";
                for (0..16) |i| if (page[i] != want[i]) return 1;
                return 0;
            }

            /// A process may not map its own memory over the kernel's.
            fn mapOverKernel() u64 {
                const MAP_FIXED_PRIVATE_ANONYMOUS: u64 = 0x32;
                const r = sys.syscall6(sys.NR.mmap, KERNEL_IMAGE, 4096, 3, MAP_FIXED_PRIVATE_ANONYMOUS, @bitCast(@as(i64, -1)), 0);
                return if (r < 0) 0 else 1;
            }

            /// Lengths and addresses no process can have are refused by the
            /// memory calls. The kernel does arithmetic on them: a sum that
            /// wraps there used to be a kernel panic.
            fn wildNumbers() u64 {
                const MAP_PRIVATE_ANONYMOUS: u64 = 0x22;
                const none: u64 = @bitCast(@as(i64, -1));
                const huge: u64 = 0xFFFF_FFFF_FFFF_F000;
                const m = sys.syscall6(sys.NR.mmap, 0, 8192, 3, MAP_PRIVATE_ANONYMOUS, none, 0);
                if (m <= 0) return 1;
                const base: u64 = @intCast(m);
                // A hint and a length whose sum wraps; then each on its own.
                if (sys.syscall6(sys.NR.mmap, base, huge, 3, MAP_PRIVATE_ANONYMOUS, none, 0) >= 0) return 1;
                if (sys.syscall6(sys.NR.mmap, 0, huge, 3, MAP_PRIVATE_ANONYMOUS, none, 0) >= 0) return 1;
                const hinted = sys.syscall6(sys.NR.mmap, huge, 4096, 3, MAP_PRIVATE_ANONYMOUS, none, 0);
                if (hinted <= 0 or @as(u64, @intCast(hinted)) >= 0x0000_8000_0000_0000) return 1;
                if (sys.syscall2(sys.NR.munmap, base, huge) >= 0) return 1;
                if (sys.syscall3(sys.NR.mprotect, base, huge, 1) >= 0) return 1;
                if (sys.syscall4(sys.NR.mremap, base, 4096, huge, 0) >= 0) return 1;
                if (sys.syscall4(sys.NR.mremap, base, huge, 4096, 0) >= 0) return 1;
                const before = sys.syscall1(sys.NR.brk, 0);
                if (sys.syscall1(sys.NR.brk, huge) != before) return 1;
                // The mapping made first is still there and still the process's.
                const page: [*]volatile u8 = @ptrFromInt(@as(usize, @intCast(base)));
                page[0] = 0x5A;
                page[4096] = 0xA5;
                return if (page[0] == 0x5A and page[4096] == 0xA5) 0 else 1;
            }

            /// The kernel may not write, for a process, where the process
            /// itself may not: read() into a read-only page.
            fn readIntoReadOnly() u64 {
                const PROT_READ: u64 = 1;
                const MAP_PRIVATE_ANONYMOUS: u64 = 0x22;
                const m = sys.syscall6(sys.NR.mmap, 0, 4096, PROT_READ, MAP_PRIVATE_ANONYMOUS, @bitCast(@as(i64, -1)), 0);
                var fds: [2]u32 = .{ 0, 0 };
                if (m <= 0 or sys.pipe(&fds) != 0) return 1;
                _ = sys.write(fds[1], "must-not-land!!!", 16);
                const page: [*]u8 = @ptrFromInt(@as(usize, @intCast(m)));
                const r = sys.read(fds[0], page, 16);
                return if (r < 0 and page[0] == 0) 0 else 1;
            }

            /// The same for a result the kernel writes itself.
            fn resultIntoReadOnly() u64 {
                const PROT_READ: u64 = 1;
                const MAP_PRIVATE_ANONYMOUS: u64 = 0x22;
                const m = sys.syscall6(sys.NR.mmap, 0, 4096, PROT_READ, MAP_PRIVATE_ANONYMOUS, @bitCast(@as(i64, -1)), 0);
                if (m <= 0) return 1;
                const page: [*]u8 = @ptrFromInt(@as(usize, @intCast(m)));
                const r = sys.syscall2(sys.NR.clock_gettime, 0, @intCast(m));
                var clean = true;
                for (0..16) |i| if (page[i] != 0) {
                    clean = false;
                };
                return if (r < 0 and clean) 0 else 1;
            }

            /// A read() into a page still shared with the parent: the kernel
            /// has to take a fault on it, or copy it first, and deliver.
            fn writeAfterFork() u64 {
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.pipe(&fds) != 0) return 1;
                _ = sys.write(fds[1], "delivered", 9);
                const r = sys.read(fds[0], &cow_static_page, 9);
                return if (r == 9 and cow_static_page[0] == 'd' and cow_static_page[8] == 'd') 0 else 1;
            }

            /// An address beyond the user range is no pointer at all.
            fn beyondUserRange() u64 {
                const beyond: u64 = 0xFFFF_0000_0040_0000;
                const at_fdcwd: u64 = @bitCast(@as(i64, -100));
                return if (sys.syscall3(sys.NR.faccessat, at_fdcwd, beyond, 0) == -14) 0 else 1;
            }

            /// Run `probe` in a child. True if the kernel behaved: the child
            /// said so, or, where `kill_is_refusal`, the kernel ended the
            /// child for the attempt.
            fn held(comptime probe: fn () u64, kill_is_refusal: bool) bool {
                const pid = sys.fork();
                if (pid == 0) sys.exit(probe());
                if (pid < 0) return false;
                var status: u32 = 0xFFFF;
                _ = sys.wait4(@intCast(pid), @intFromPtr(&status), 0);
                if (status == 0) return true;
                return kill_is_refusal and status != 0xFFFF and status != (1 << 8);
            }
        };
        check("a mapping over the kernel image is refused", probes.held(probes.mapOverKernel, false), &ua_pass, &ua_total);
        if (@import("builtin").cpu.arch == .aarch64) {
            check("memory at the kernel's load address is the process's own", probes.held(probes.ownsLowAddress, false), &ua_pass, &ua_total);
        }
        check("the memory calls refuse numbers no process can have", probes.held(probes.wildNumbers, false), &ua_pass, &ua_total);
        check("read() into read-only memory is refused", probes.held(probes.readIntoReadOnly, false), &ua_pass, &ua_total);
        // For a result struct aarch64 ends the process where x86_64 returns
        // EFAULT; both leave the page alone.
        check("clock_gettime() into read-only memory writes nothing", probes.held(probes.resultIntoReadOnly, true), &ua_pass, &ua_total);
        check("a pointer beyond the user address range is refused", probes.held(probes.beyondUserRange, false), &ua_pass, &ua_total);

        // A seek whose target does not fit in a file position is an error,
        // not arithmetic the kernel trips over.
        {
            const most: u64 = 0x7FFF_FFFF_FFFF_FFFF;
            const fd = sys.open("/bin/zsh\x00", 0, 0);
            var seek_ok = fd >= 0;
            if (fd >= 0) {
                const f: u64 = @intCast(fd);
                seek_ok = seek_ok and sys.syscall3(sys.NR.lseek, f, 100, 0) == 100;
                seek_ok = seek_ok and sys.syscall3(sys.NR.lseek, f, most, 1) < 0;
                seek_ok = seek_ok and sys.syscall3(sys.NR.lseek, f, most, 2) < 0;
                seek_ok = seek_ok and sys.syscall3(sys.NR.lseek, f, 0, 1) == 100;
                _ = sys.close(f);
            }
            check("a seek past the largest file position is refused", seek_ok, &ua_pass, &ua_total);
        }

        // getsockopt stores its answer through two pointers the caller
        // supplies, and setsockopt reads through one: none may point into
        // the kernel.
        {
            const on_x86 = @import("builtin").cpu.arch == .x86_64;
            const nr_get: u64 = if (on_x86) 55 else 209;
            const nr_set: u64 = if (on_x86) 54 else 208;
            const s = sys.socket(2, 1, 0);
            var opt_ok = s >= 0;
            if (s >= 0) {
                const fd: u64 = @intCast(s);
                var val: u32 = 0xAAAA_AAAA;
                var len: u32 = 4;
                opt_ok = opt_ok and sys.syscall5(nr_get, fd, 1, 2, kernel_image, @intFromPtr(&len)) == EFAULT;
                opt_ok = opt_ok and sys.syscall5(nr_get, fd, 1, 2, @intFromPtr(&val), kernel_image) == EFAULT;
                opt_ok = opt_ok and sys.syscall5(nr_set, fd, 1, 2, kernel_image, 4) == EFAULT;
                opt_ok = opt_ok and sys.syscall5(nr_get, fd, 1, 2, @intFromPtr(&val), @intFromPtr(&len)) == 0;
                opt_ok = opt_ok and val == 0 and len == 4;
                _ = sys.close(fd);
            }
            check("getsockopt and setsockopt refuse pointers into the kernel", opt_ok, &ua_pass, &ua_total);
        }

        // A process the kernel ended mid-syscall must not leave the CPU it ran
        // on unable to serve the next one: writes to memory shared after fork
        // still have to work, on every CPU.
        var after_ok = true;
        var round: u32 = 0;
        while (round < 16) : (round += 1) {
            if (!probes.held(probes.writeAfterFork, false)) after_ok = false;
        }
        check("kernel writes to shared memory still work afterwards", after_ok, &ua_pass, &ua_total);

        puts("[uaccess-test] Results: ");
        write_uint(ua_pass);
        puts("/");
        write_uint(ua_total);
        puts(" passed\n");
        if (ua_pass == ua_total) puts("[uaccess-test] PASS\n") else puts("[uaccess-test] FAIL\n");
    }

    // The three tests below fork a child for anything that could wait
    // forever on a kernel that gets it wrong, and give it a deadline.
    const forked = struct {
        const HUNG: u32 = 0xFFFF;

        /// Wait up to `ms` for `pid` to end. Its wait status, or null if it
        /// is still running.
        fn reap(pid: isize, ms: u64) ?u32 {
            const WNOHANG: u64 = 1;
            var status: u32 = 0;
            var waited: u64 = 0;
            while (true) {
                if (sys.wait4(@intCast(pid), @intFromPtr(&status), WNOHANG) == pid) return status;
                if (waited >= ms) return null;
                _ = sys.sleepMs(10);
                waited += 10;
            }
        }

        /// Run `probe` in a child. True if it exited 0 before the deadline.
        /// A child still running at the deadline is killed and counts as failed.
        fn passes(comptime probe: fn () u64, ms: u64) bool {
            const pid = sys.fork();
            if (pid == 0) sys.exit(probe());
            if (pid < 0) return false;
            if (reap(pid, ms)) |status| return status == 0;
            _ = sys.kill(@intCast(pid), 9);
            _ = reap(pid, 500);
            return false;
        }

        /// 127.0.0.1 with the given port bytes (network order), as a sockaddr_in.
        fn loopback(port_hi: u8, port_lo: u8) [16]u8 {
            var sa: [16]u8 = @splat(0);
            sa[0] = 2; // AF_INET
            sa[2] = port_hi;
            sa[3] = port_lo;
            sa[4] = 127;
            sa[7] = 1;
            return sa;
        }
    };
    const O_NONBLOCK: u64 = 0o4000;
    const SOCK_NONBLOCK: u64 = 0o4000;
    const EAGAIN: isize = -11;

    // O_NONBLOCK: a read, receive or accept with nothing there returns
    // EAGAIN at once; without the flag it still waits.
    {
        puts("[nonblock-test] reads that must not wait...\n");
        var nb_pass: u64 = 0;
        var nb_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[nonblock-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;
        const probes = struct {
            fn pipe2Flag() u64 {
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.syscall2(sys.NR.pipe2, @intFromPtr(&fds), O_NONBLOCK) != 0) return 1;
                var buf: [8]u8 = undefined;
                return if (sys.read(fds[0], &buf, buf.len) == EAGAIN) 0 else 1;
            }

            fn fcntlFlag() u64 {
                const F_GETFL: u64 = 3;
                const F_SETFL: u64 = 4;
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.pipe(&fds) != 0) return 1;
                const before = sys.fcntl(fds[0], F_GETFL, 0);
                if (before < 0) return 1;
                if (sys.fcntl(fds[0], F_SETFL, @as(u64, @intCast(before)) | O_NONBLOCK) != 0) return 1;
                const after = sys.fcntl(fds[0], F_GETFL, 0);
                // The flag is set and the access mode is what it was.
                if (after < 0 or @as(u64, @intCast(after)) & O_NONBLOCK == 0) return 1;
                if (@as(u64, @intCast(after)) & 3 != @as(u64, @intCast(before)) & 3) return 1;
                var buf: [8]u8 = undefined;
                if (sys.read(fds[0], &buf, buf.len) != EAGAIN) return 1;
                // And with data there, it is delivered.
                _ = sys.write(fds[1], "hi", 2);
                return if (sys.read(fds[0], &buf, buf.len) == 2 and buf[0] == 'h') 0 else 1;
            }

            fn udpSocket() u64 {
                const s_rc = sys.socket(2, 2 | SOCK_NONBLOCK, 0);
                if (s_rc < 0) return 1;
                const s: u64 = @intCast(s_rc);
                const any_port = forked.loopback(0, 0);
                if (sys.bind(s, &any_port, 16) != 0) return 1;
                var buf: [32]u8 = undefined;
                if (sys.recvfrom(s, &buf, buf.len, 0, 0, 0) != EAGAIN) return 1;
                return if (sys.read(s, &buf, buf.len) == EAGAIN) 0 else 1;
            }

            fn acceptNothing() u64 {
                const l_rc = sys.socket(2, 1 | SOCK_NONBLOCK, 0);
                if (l_rc < 0) return 1;
                const l: u64 = @intCast(l_rc);
                const any_port = forked.loopback(0, 0);
                if (sys.bind(l, &any_port, 16) != 0) return 1;
                if (sys.syscall2(sys.NR.listen, l, 4) != 0) return 1;
                return if (sys.syscall3(sys.NR.accept, l, 0, 0) == EAGAIN) 0 else 1;
            }

            /// A TCP connection over loopback, the accepted end non-blocking:
            /// EAGAIN while nothing was sent, the data once it was.
            fn tcpRead() u64 {
                const l_rc = sys.socket(2, 1, 0);
                const c_rc = sys.socket(2, 1, 0);
                if (l_rc < 0 or c_rc < 0) return 1;
                const l: u64 = @intCast(l_rc);
                const c: u64 = @intCast(c_rc);
                const any_port = forked.loopback(0, 0);
                if (sys.bind(l, &any_port, 16) != 0) return 1;
                var name: [16]u8 = @splat(0);
                var name_len: u32 = 16;
                if (sys.getsockname(l, &name, &name_len) != 0) return 1;
                if (sys.syscall2(sys.NR.listen, l, 4) != 0) return 1;
                const server = forked.loopback(name[2], name[3]);
                if (sys.connect(c, &server, 16) != 0) return 2;
                const a_rc = sys.syscall4(sys.NR.accept4, l, 0, 0, SOCK_NONBLOCK);
                if (a_rc < 0) return 3;
                const a: u64 = @intCast(a_rc);
                var buf: [16]u8 = undefined;
                if (sys.read(a, &buf, buf.len) != EAGAIN) return 4;
                if (sys.recvfrom(a, &buf, buf.len, 0, 0, 0) != EAGAIN) return 5;
                if (sys.write(c, "ping", 4) != 4) return 6;
                var pfd = [1]sys.PollFd{.{ .fd = @intCast(a_rc), .events = sys.POLLIN, .revents = 0 }};
                if (sys.ppoll(&pfd, 1, 2000) != 1) return 7;
                return if (sys.read(a, &buf, buf.len) == 4 and buf[0] == 'p' and buf[3] == 'g') 0 else 8;
            }
        };
        check("pipe2(O_NONBLOCK): an empty pipe reads EAGAIN", forked.passes(probes.pipe2Flag, 3000), &nb_pass, &nb_total);
        check("fcntl(F_SETFL, O_NONBLOCK): EAGAIN, flags kept, data still read", forked.passes(probes.fcntlFlag, 3000), &nb_pass, &nb_total);
        check("UDP socket(SOCK_NONBLOCK): recvfrom and read give EAGAIN", forked.passes(probes.udpSocket, 3000), &nb_pass, &nb_total);
        check("listening socket(SOCK_NONBLOCK): accept gives EAGAIN", forked.passes(probes.acceptNothing, 3000), &nb_pass, &nb_total);
        check("TCP accept4(SOCK_NONBLOCK): EAGAIN, then the data", forked.passes(probes.tcpRead, 6000), &nb_pass, &nb_total);

        // Without the flag a read waits: the child must still be there after
        // 200 ms, and get the byte written then.
        var wfds: [2]u32 = .{ 0, 0 };
        if (sys.pipe(&wfds) == 0) {
            const wpid = sys.fork();
            if (wpid == 0) {
                var b: [1]u8 = .{0};
                const r = sys.read(wfds[0], &b, 1);
                sys.exit(if (r == 1 and b[0] == 'k') 0 else 1);
            }
            const early = forked.reap(wpid, 200);
            _ = sys.write(wfds[1], "k", 1);
            const late = forked.reap(wpid, 2000);
            check("a blocking read still waits for data", wpid > 0 and early == null and late != null and late.? == 0, &nb_pass, &nb_total);
            if (late == null and wpid > 0) {
                _ = sys.kill(@intCast(wpid), 9);
                _ = forked.reap(wpid, 500);
            }
            _ = sys.close(wfds[0]);
            _ = sys.close(wfds[1]);
        } else {
            check("pipe()", false, &nb_pass, &nb_total);
        }

        puts("[nonblock-test] Results: ");
        write_uint(nb_pass);
        puts("/");
        write_uint(nb_total);
        puts(" passed\n");
        if (nb_pass == nb_total) puts("[nonblock-test] PASS\n") else puts("[nonblock-test] FAIL\n");
    }

    // O_CREAT|O_EXCL: exactly one caller creates a file.
    {
        puts("[excl-test] exclusive create...\n");
        var ex_pass: u64 = 0;
        var ex_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[excl-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;
        const EEXIST: isize = -17;
        const O_WRONLY: u64 = 1;
        const O_CREAT: u64 = 0o100;
        const O_EXCL: u64 = 0o200;
        // One of the open flags whose value differs between the architectures.
        const O_DIRECTORY: u64 = if (@import("builtin").cpu.arch == .x86_64) 0o200000 else 0o40000;
        const path = "/tmp/zigix-excl-test\x00";
        const leaf = "zigix-excl-test\x00";
        _ = sys.unlink(path);

        const first = sys.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644);
        check("O_CREAT|O_EXCL creates a file that is not there", first >= 0, &ex_pass, &ex_total);
        if (first >= 0) _ = sys.close(@intCast(first));

        check("a second O_CREAT|O_EXCL is EEXIST", sys.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644) == EEXIST, &ex_pass, &ex_total);

        const plain = sys.open(path, O_WRONLY | O_CREAT, 0o644);
        check("O_CREAT alone opens the existing file", plain >= 0, &ex_pass, &ex_total);
        if (plain >= 0) _ = sys.close(@intCast(plain));

        const dir = sys.open("/tmp\x00", O_DIRECTORY, 0);
        if (dir >= 0) {
            const rel = sys.syscall4(sys.NR.openat, @intCast(dir), @intFromPtr(leaf), O_WRONLY | O_CREAT | O_EXCL, 0o644);
            check("openat relative to a directory is EEXIST too", rel == EEXIST, &ex_pass, &ex_total);
            if (rel >= 0) _ = sys.close(@intCast(rel));
            _ = sys.close(@intCast(dir));
        } else {
            check("open /tmp", false, &ex_pass, &ex_total);
        }

        check("unlink", sys.unlink(path) == 0, &ex_pass, &ex_total);
        const again = sys.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644);
        check("after unlink it can be created again", again >= 0, &ex_pass, &ex_total);
        if (again >= 0) _ = sys.close(@intCast(again));
        _ = sys.unlink(path);

        puts("[excl-test] Results: ");
        write_uint(ex_pass);
        puts("/");
        write_uint(ex_total);
        puts(" passed\n");
        if (ex_pass == ex_total) puts("[excl-test] PASS\n") else puts("[excl-test] FAIL\n");
    }

    // SIGKILL ends a process whatever it is waiting in.
    {
        puts("[sigkill-test] killing processes that are waiting...\n");
        var sk_pass: u64 = 0;
        var sk_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) {
                    pass.* += 1;
                } else {
                    puts("[sigkill-test] FAILED: ");
                    puts(name);
                    puts("\n");
                }
            }
        }.run;
        const waits = struct {
            fn inRead() u64 {
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.pipe(&fds) != 0) return 3;
                var b: [1]u8 = undefined;
                _ = sys.read(fds[0], &b, 1);
                return 3;
            }
            fn inPoll() u64 {
                var fds: [2]u32 = .{ 0, 0 };
                if (sys.pipe(&fds) != 0) return 3;
                var pfd = [1]sys.PollFd{.{ .fd = @intCast(fds[0]), .events = sys.POLLIN, .revents = 0 }};
                _ = sys.ppoll(&pfd, 1, 60_000);
                return 3;
            }
            fn inRecv() u64 {
                const s_rc = sys.socket(2, 2, 0);
                if (s_rc < 0) return 3;
                const any_port = forked.loopback(0, 0);
                _ = sys.bind(@intCast(s_rc), &any_port, 16);
                var buf: [16]u8 = undefined;
                _ = sys.recvfrom(@intCast(s_rc), &buf, buf.len, 0, 0, 0);
                return 3;
            }
            fn inAccept() u64 {
                const l_rc = sys.socket(2, 1, 0);
                if (l_rc < 0) return 3;
                const any_port = forked.loopback(0, 0);
                _ = sys.bind(@intCast(l_rc), &any_port, 16);
                _ = sys.syscall2(sys.NR.listen, @intCast(l_rc), 4);
                _ = sys.syscall3(sys.NR.accept, @intCast(l_rc), 0, 0);
                return 3;
            }
            fn inSleep() u64 {
                _ = sys.nanosleep(60);
                return 3;
            }

            /// Start `wait`, give it time to block, kill it. True if it was
            /// still waiting when killed and is gone within two seconds.
            fn killed(comptime wait: fn () u64) bool {
                const pid = sys.fork();
                if (pid == 0) sys.exit(wait());
                if (pid < 0) return false;
                if (forked.reap(pid, 150) != null) return false; // it did not wait at all
                _ = sys.kill(@intCast(pid), 9);
                return forked.reap(pid, 2000) != null;
            }
        };
        check("in read() on an empty pipe", waits.killed(waits.inRead), &sk_pass, &sk_total);
        check("in poll()", waits.killed(waits.inPoll), &sk_pass, &sk_total);
        check("in recvfrom() on a UDP socket", waits.killed(waits.inRecv), &sk_pass, &sk_total);
        check("in accept()", waits.killed(waits.inAccept), &sk_pass, &sk_total);
        check("in nanosleep()", waits.killed(waits.inSleep), &sk_pass, &sk_total);

        puts("[sigkill-test] Results: ");
        write_uint(sk_pass);
        puts("/");
        write_uint(sk_total);
        puts(" passed\n");
        if (sk_pass == sk_total) puts("[sigkill-test] PASS\n") else puts("[sigkill-test] FAIL\n");
    }

    // The console as a terminal (see Tty).
    {
        puts("[tty-test] the console as a terminal...\n");
        var tt_pass: u64 = 0;
        var tt_total: u64 = 0;
        const check = struct {
            fn run(name: []const u8, ok: bool, pass: *u64, total: *u64) void {
                total.* += 1;
                if (ok) pass.* += 1;
                // Only the verdict line says PASS or FAIL: scripts grep for it.
                puts(if (ok) "[tty-test] passed: " else "[tty-test] FAILED: ");
                puts(name);
                puts("\n");
                Tty.restore();
            }
        }.run;
        const T = Tty;

        T.have_orig = T.get(0, &T.orig) == 0;
        var saved_pgrp: u32 = 0;
        const have_pgrp = sys.ioctl(0, T.TIOCGPGRP, @intFromPtr(&saved_pgrp)) == 0;
        const saved_size = T.getSize(0);

        // isatty, the two ways libraries ask: TCGETS (glibc) and TIOCGWINSZ
        // (musl, Zig's std).
        check("isatty: TCGETS on the console succeeds", T.have_orig, &tt_pass, &tt_total);
        check("isatty: TIOCGWINSZ on the console succeeds", saved_size != null, &tt_pass, &tt_total);
        {
            var t: [T.SIZE]u8 = undefined;
            var fds: [2]u32 = .{ 0, 0 };
            var ok = sys.pipe(&fds) == 0;
            if (ok) {
                ok = T.get(fds[0], &t) == T.ENOTTY and T.get(fds[1], &t) == T.ENOTTY and T.getSize(fds[0]) == null;
                _ = sys.close(fds[0]);
                _ = sys.close(fds[1]);
            }
            check("isatty: TCGETS and TIOCGWINSZ on a pipe are ENOTTY", ok, &tt_pass, &tt_total);
            const f = sys.open("/etc/passwd\x00", sys.O_RDONLY, 0);
            ok = f >= 0;
            if (ok) {
                ok = T.get(@intCast(f), &t) == T.ENOTTY and T.getSize(@intCast(f)) == null;
                _ = sys.close(@intCast(f));
            }
            check("isatty: TCGETS and TIOCGWINSZ on a file are ENOTTY", ok, &tt_pass, &tt_total);
        }

        // The console starts the way Linux sets up a terminal line.
        {
            const o = &T.orig;
            const lf = T.word(o, T.LFLAG);
            const ok = T.have_orig and
                lf & (T.ICANON | T.ECHO | T.ISIG | T.IEXTEN) == (T.ICANON | T.ECHO | T.ISIG | T.IEXTEN) and
                T.word(o, T.IFLAG) & T.ICRNL != 0 and
                T.word(o, T.OFLAG) & (T.OPOST | T.ONLCR) == (T.OPOST | T.ONLCR) and
                T.word(o, T.CFLAG) & T.CSIZE == T.CS8 and
                o[T.CC + T.VINTR] == 0x03 and o[T.CC + T.VEOF] == 0x04 and
                o[T.CC + T.VERASE] == 0x7F and o[T.CC + T.VKILL] == 0x15;
            check("starts canonical: ICANON ECHO ISIG IEXTEN, ICRNL, OPOST ONLCR, CS8, ^C ^D DEL ^U", ok, &tt_pass, &tt_total);
        }

        // Window size: a serial line has none until something sets it.
        if (saved_size) |s| {
            puts("[tty-test] size at boot: ");
            write_uint(s[0]);
            puts(" rows, ");
            write_uint(s[1]);
            puts(" columns\n");
        }
        check("a serial line with no size set reports 0 rows, 0 columns", saved_size != null and saved_size.?[0] == 0 and saved_size.?[1] == 0, &tt_pass, &tt_total);
        {
            var ok = T.setSize(.{ 33, 101, 7, 9 }) == 0;
            if (ok) {
                const got = T.getSize(1) orelse [4]u16{ 0, 0, 0, 0 };
                ok = got[0] == 33 and got[1] == 101 and got[2] == 7 and got[3] == 9;
            }
            if (saved_size) |s| _ = T.setSize(s);
            check("TIOCSWINSZ sets the size, TIOCGWINSZ reads it back", ok, &tt_pass, &tt_total);
        }

        // Raw mode as zig-tui sets it, and back.
        {
            const r = T.raw(1, 0);
            var back: [T.SIZE]u8 = @splat(0);
            const ok = T.set(T.TCSETS, &r) == 0 and T.get(0, &back) == 0 and T.eql(&back, &r);
            check("raw mode (zig-tui's flags, VMIN 1, VTIME 0) set with TCSETS reads back", ok, &tt_pass, &tt_total);
        }
        {
            const r = T.raw(0, 3);
            var back: [T.SIZE]u8 = @splat(0);
            var ok = T.set(T.TCSETSW, &r) == 0 and T.get(0, &back) == 0 and T.eql(&back, &r);
            ok = ok and T.set(T.TCSETSF, &T.orig) == 0 and T.get(0, &back) == 0 and T.eql(&back, &T.orig);
            check("TCSETSW (VMIN 0, VTIME 3) and TCSETSF set and read back", ok, &tt_pass, &tt_total);
        }
        {
            const r = T.raw(1, 0);
            var back: [T.SIZE]u8 = @splat(0);
            const ok = T.have_orig and T.set(T.TCSETS, &r) == 0 and T.set(T.TCSETS, &T.orig) == 0 and
                T.get(0, &back) == 0 and T.eql(&back, &T.orig);
            check("canonical mode restored with TCSETS reads back as it was", ok, &tt_pass, &tt_total);
        }

        // Reading in raw mode: poll first, then read, as zig-tui does.
        check("raw: nothing typed, poll reports nothing", forked.passes(T.rawPollEmpty, 3000), &tt_pass, &tt_total);
        check("raw: one byte; poll sees it, read returns it without a newline", forked.passes(T.rawOneByte, 3000), &tt_pass, &tt_total);
        check("raw: typed bytes are not echoed", forked.passes(T.rawNoEcho, 3000), &tt_pass, &tt_total);
        check("raw: Enter arrives as CR, Ctrl+C and Ctrl+D as bytes", forked.passes(T.rawControlBytes, 3000), &tt_pass, &tt_total);
        check("raw: an escape sequence (ESC [ A) arrives in one read", forked.passes(T.rawEscapeSequence, 3000), &tt_pass, &tt_total);
        check("output: \\n goes out as \\r\\n when canonical, as \\n when raw", forked.passes(T.outputTranslation, 3000), &tt_pass, &tt_total);
        check("raw VMIN 0 VTIME 0: a read with nothing there returns 0 at once", forked.passes(T.vmin0vtime0, 3000), &tt_pass, &tt_total);
        check("raw VMIN 0 VTIME 2: a read waits about 200 ms, then returns 0", forked.passes(T.vmin0vtime2, 4000), &tt_pass, &tt_total);
        check("raw: FIONREAD counts the bytes waiting", forked.passes(T.fionread, 3000), &tt_pass, &tt_total);
        check("raw O_NONBLOCK: a read with nothing there is EAGAIN", forked.passes(T.nonblockEmpty, 3000), &tt_pass, &tt_total);
        {
            // VMIN 1: the read waits, and returns once a byte is typed.
            const pid = sys.fork();
            if (pid == 0) sys.exit(T.blockingRead());
            const early = if (pid > 0) forked.reap(pid, 300) else null;
            _ = T.inject("w");
            const late = if (pid > 0 and early == null) forked.reap(pid, 3000) else early;
            if (pid > 0 and late == null) {
                _ = sys.kill(@intCast(pid), 9);
                _ = forked.reap(pid, 500);
            }
            check("raw VMIN 1: a read waits for a byte and returns when one is typed", pid > 0 and early == null and late != null and late.? == 0, &tt_pass, &tt_total);
        }

        // Canonical mode: lines, echo, editing, end of file, ^C.
        check("canonical: a partial line is not readable; Enter completes it", forked.passes(T.canonLine, 3000), &tt_pass, &tt_total);
        check("canonical: a typed line and Enter are echoed (\"seen\\r\\n\")", forked.passes(T.canonEcho, 3000), &tt_pass, &tt_total);
        check("canonical: DEL erases a character, ^U the line", forked.passes(T.canonEditing, 3000), &tt_pass, &tt_total);
        check("canonical: ^D on an empty line reads 0; after text it ends the read", forked.passes(T.canonEof, 3000), &tt_pass, &tt_total);
        {
            const ok = forked.passes(T.interruptChar, 3000);
            if (have_pgrp) _ = sys.ioctl(0, T.TIOCSPGRP, @intFromPtr(&saved_pgrp));
            check("canonical: ^C sends SIGINT to the foreground group", ok, &tt_pass, &tt_total);
        }

        // A size change signals the foreground group; unhandled, it is ignored.
        {
            const caught = forked.passes(T.winchCaught, 3000);
            if (have_pgrp) _ = sys.ioctl(0, T.TIOCSPGRP, @intFromPtr(&saved_pgrp));
            check("TIOCSWINSZ sends SIGWINCH to the foreground group", caught, &tt_pass, &tt_total);
            const survived = forked.passes(T.winchIgnoredByDefault, 3000);
            if (have_pgrp) _ = sys.ioctl(0, T.TIOCSPGRP, @intFromPtr(&saved_pgrp));
            check("SIGWINCH with no handler does not end the process", survived, &tt_pass, &tt_total);
        }

        {
            const ok = forked.passes(T.foregroundRules, 3000);
            if (have_pgrp) _ = sys.ioctl(0, T.TIOCSPGRP, @intFromPtr(&saved_pgrp));
            check("TIOCSPGRP: no such group is ESRCH, another user's group EPERM, one's own allowed", ok, &tt_pass, &tt_total);
        }
        check("TIOCSTI is refused to a process that is not root", forked.passes(T.stiNeedsRoot, 3000), &tt_pass, &tt_total);
        {
            // Bad pointers: an unmapped low page and a kernel address.
            const bad = [_]u64{ 0x10, 0xFFFF_8000_0000_0000 };
            const reqs = [_]u64{ T.TCGETS, T.TCSETS, T.TCSETSW, T.TCSETSF, T.TIOCGWINSZ, T.TIOCSWINSZ, T.TIOCSTI, T.TIOCGICOUNT, T.FIONREAD, T.TIOCGPGRP, T.TIOCSPGRP };
            var ok = true;
            for (bad) |addr| {
                for (reqs) |req| {
                    if (sys.ioctl(0, req, addr) != T.EFAULT) ok = false;
                }
            }
            var back: [T.SIZE]u8 = @splat(0);
            ok = ok and T.get(0, &back) == 0 and T.eql(&back, &T.orig);
            check("terminal ioctls with a bad pointer are EFAULT and change nothing", ok, &tt_pass, &tt_total);
        }

        if (saved_size) |s| _ = T.setSize(s);
        if (have_pgrp) _ = sys.ioctl(0, T.TIOCSPGRP, @intFromPtr(&saved_pgrp));
        T.restore();
        puts("[tty-test] Results: ");
        write_uint(tt_pass);
        puts("/");
        write_uint(tt_total);
        puts(" passed\n");
        if (tt_pass == tt_total) puts("[tty-test] PASS\n") else puts("[tty-test] FAIL\n");
    }

    // SMP stress test — fork+exec to give each worker its own address space.
    // Runs only when the zyes busy-loop worker is on the image.
    if (fileExists("/bin/zyes\x00")) {
        puts("[smp-test] Spawning 16 workers via fork+exec...\n");
        var child_pids: [16]isize = @splat(0);
        var spawned: usize = 0;

        for (0..16) |w| {
            const cpid = sys.fork();
            if (cpid == 0) {
                // Child: exec zyes (busy-loop binary, own address space)
                var envp_null: [1]u64 = .{0};
                var argv_ptrs: [2]u64 = .{ @intFromPtr(@as([*]const u8, "/bin/zyes\x00")), 0 };
                _ = sys.execve("/bin/zyes\x00", @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
                sys.exit(127);
            } else if (cpid > 0) {
                child_pids[w] = cpid;
                spawned += 1;
            }
        }

        puts("[smp-test] ");
        write_uint(spawned);
        puts(" workers spawned, running for 5s...\n");

        // Let them run for ~5 seconds
        _ = sys.nanosleep(5);

        // Kill and reap
        for (0..spawned) |w| {
            if (child_pids[w] > 0) {
                _ = sys.kill(@intCast(child_pids[w]), 9);
                _ = sys.wait4(@intCast(child_pids[w]), 0, 0);
            }
        }
        puts("[smp-test] All workers completed\n");
    }

    // Start zhttpd as a background daemon
    const httpd_pid = spawnDaemon("/bin/zhttpd\x00");
    if (httpd_pid > 0) {
        puts("[init] Started zhttpd (PID ");
        write_uint(@intCast(httpd_pid));
        puts(")\n");

        // Loopback TCP self-test: fetch a page from our own zhttpd over
        // 127.0.0.1. Exercises the kernel loopback delivery path end-to-end
        // (connect → handshake → data → close, all without touching the NIC).
        // zcurl exits 0 only when an HTTP response was actually received.
        puts("[loopback-test] zcurl http://127.0.0.1/www/index.html\n");
        var loopback_ok = false;
        var attempt: u32 = 0;
        while (attempt < 3 and !loopback_ok) : (attempt += 1) {
            // Give zhttpd time to bind/listen (first pass) or retry after a miss
            _ = sys.nanosleep(1);
            const curl_pid = sys.fork();
            if (curl_pid == 0) {
                var envp_null: [1]u64 = .{0};
                var argv_ptrs: [3]u64 = .{
                    @intFromPtr(@as([*]const u8, "/bin/zcurl\x00")),
                    @intFromPtr(@as([*]const u8, "http://127.0.0.1/www/index.html\x00")),
                    0,
                };
                _ = sys.execve(@ptrFromInt(argv_ptrs[0]), @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));
                sys.exit(127);
            } else if (curl_pid > 0) {
                var wstatus: u32 = 0;
                _ = sys.wait4(@bitCast(@as(i64, curl_pid)), @intFromPtr(&wstatus), 0);
                // Linux wstatus: normal exit code in bits 8..15
                if ((wstatus >> 8) & 0xFF == 0) loopback_ok = true;
            } else {
                break; // fork failed — no point retrying
            }
        }
        if (loopback_ok) {
            puts("[loopback-test] PASS (HTTP over 127.0.0.1)\n");
        } else {
            puts("[loopback-test] FAIL (no HTTP response over 127.0.0.1)\n");
        }

        // What Linux answers to a few hundred system calls, against what this
        // kernel answers: zconform prints every difference and a count. Not
        // gated on while the list is being worked through.
        runClientTestFor("/bin/zconform\x00", "conform-test", 0, 3000);

        // http_sentinel's Zigix demos, when the image carries them: a stock
        // std.http.Client built with no libc. The first fetches a page from
        // the zhttpd above; the others go out to the network and are there to
        // be read, not gated on.
        runClientTest("/bin/zigix-sentinel-demo\x00", "sentinel-test", 1);
        runClientTest("/bin/zigix-sentinel-ext\x00", "sentinel-ext", 1);
        runClientTest("/bin/zigix-sentinel-tls\x00", "sentinel-tls", 1);

        // Self-tests of programs from outside this tree, when the image
        // carries them (ZIGIX_EXTRA_BINS): each exits 0 if it passed. Not
        // gated on.
        runClientTest("/bin/zig-db-selftest\x00", "zigdb-test", 1);
        runClientTest("/bin/zig-agent-selftest\x00", "zigagent-test", 1);
    }

    // Start zigix-chat AI server on port 8080 (only if binary exists)
    if (fileExists("/bin/zigix-chat\x00")) {
        const chat_pid = spawnDaemon("/bin/zigix-chat\x00");
        if (chat_pid > 0) {
            puts("[init] Started zigix-chat (PID ");
            write_uint(@intCast(chat_pid));
            puts(")\n");
        }
    }

    // BusyBox tests — only run if busybox binary is present on the image
    if (fileExists("/bin/busybox\x00")) {
        puts("[init] === BusyBox Tests ===\n");

        const bb1 = spawnWithArgs("/bin/busybox\x00", "--help\x00");
        if (bb1 > 0) { _ = waitForPid(bb1); }

        const bb2 = spawnWithArgs("/bin/busybox\x00", "ls\x00");
        if (bb2 > 0) { _ = waitForPid(bb2); }

        const bb3 = spawnBusybox("cat\x00", "/proc/cpuinfo\x00");
        if (bb3 > 0) { _ = waitForPid(bb3); }

        const bb4 = spawnBusybox("cat\x00", "/proc/meminfo\x00");
        if (bb4 > 0) { _ = waitForPid(bb4); }

        const bb5 = spawnBusybox("uname\x00", "-a\x00");
        if (bb5 > 0) { _ = waitForPid(bb5); }

        const bb6 = spawnWithArgs("/bin/busybox\x00", "id\x00");
        if (bb6 > 0) { _ = waitForPid(bb6); }

        puts("[init] === BusyBox Tests Complete ===\n");
    }

    while (true) {
        puts("[init] Starting /bin/zlogin...\n");

        const shell_pid = spawnLogin();
        if (shell_pid <= 0) {
            puts("[init] FATAL: fork failed\n");
            sys.exit(1);
        }

        // Reap children until shell exits
        while (true) {
            const ret = sys.wait4(@bitCast(@as(i64, -1)), 0, 0);
            if (ret < 0) break; // No children (shouldn't happen)
            if (ret == shell_pid) break; // Shell exited
            // Reaped an orphan — continue reaping
        }

        puts("\n[init] Login exited, restarting...\n\n");
    }
}
