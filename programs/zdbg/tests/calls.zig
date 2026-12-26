//! The text of system calls. The expected lines are what strace 6.1 printed for
//! tests/calls.c on Linux 6.1; tools/compare-strace.py compares many more.

const std = @import("std");
const zdbg = @import("zdbg");
const testing = std.testing;
const Io = std.Io;

/// Memory from `base` on, and nothing around it.
const Fake = struct {
    b: []const u8,
    /// Zeros up to the end of the page, as in a process.
    page: [4096]u8 = @splat(0),
    const base = 0x7f0000001000;

    fn memory(f: *Fake) zdbg.machine.Memory {
        return .{ .ctx = f, .readFn = struct {
            fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
                const s: *const Fake = @ptrCast(@alignCast(ctx));
                if (addr < base or addr - base > s.b.len or out.len > s.b.len - (addr - base)) return false;
                @memcpy(out, s.b[@intCast(addr - base)..][0..out.len]);
                return true;
            }
        }.read };
    }
};

fn number(name: []const u8, arch: zdbg.machine.Arch) u64 {
    for (0..600) |n| if (zdbg.trace_calls.name(arch, n)) |x| if (std.mem.eql(u8, x, name)) return n;
    unreachable;
}

const m = Fake.base;

fn expect(want: []const u8, name: []const u8, memory: []const u8, args: []const u64, r: i64) !void {
    return expectOn(.x86_64, want, name, memory, args, r);
}

fn expectOn(arch: zdbg.machine.Arch, want: []const u8, name: []const u8, memory: []const u8, args: []const u64, r: i64) !void {
    var f: Fake = .{ .b = undefined };
    @memcpy(f.page[0..memory.len], memory);
    f.b = &f.page;
    var b: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&b);
    var c: zdbg.trace.Call = .{ .number = number(name, arch), .args = @splat(0) };
    @memcpy(c.args[0..args.len], args);
    const d: zdbg.trace.Decoder = .{ .arch = arch, .memory = f.memory(), .out = &w };
    const n = try d.enter(&c);
    const result: zdbg.trace.Return = .{ .value = r, .failed = r < 0 and r > -4096 };
    try d.leave(&c, n, result);
    try w.writeAll(" = ");
    try d.result(&c, result);
    try testing.expectEqualStrings(want, w.buffered());
}

/// Fields of a structure, little-endian.
inline fn pack(comptime fields: anytype) []const u8 {
    return comptime blk: {
        var s: []const u8 = "";
        for (fields) |f| s = s ++ if (@typeInfo(@TypeOf(f)) == .pointer) @as([]const u8, f) else &@as([@sizeOf(@TypeOf(f))]u8, @bitCast(f));
        break :blk s;
    };
}

inline fn u(comptime T: type, v: T) T {
    return v;
}

test "files and strings" {
    try expect("openat(AT_FDCWD, \"/tmp/zz_f\", O_RDWR|O_CREAT|O_TRUNC, 0644) = 13", "openat", "/tmp/zz_f\x00", &.{ 0xffffff9c, m, 0o1102, 0o644 }, 13);
    try expect("openat(AT_FDCWD, 0x1, O_RDONLY) = -1 EFAULT (Bad address)", "openat", "", &.{ 0xffffff9c, 1, 0, 0 }, -14);
    try expect("write(13, \"0123456789abcdef0123456789abcdef\"..., 48) = 48", "write", "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef", &.{ 13, m, 48 }, 48);
    try expect("write(1, 0x8, 5) = 5", "write", "", &.{ 1, 8, 5 }, 5);
    try expect("read(13, \"cdef\", 10) = 4", "read", "cdefXXXXXX", &.{ 13, m, 10 }, 4);
    try expect("symlink(\"a\\tb\\\"\\\\x011\", \"/tmp/zz_i\") = 0", "symlink", "a\tb\"\\x011\x00/tmp/zz_i\x00", &.{ m, m + 10 }, 0);
    // The last byte before a digit takes three.
    try expect("read(3, \"\\177ELF\\2\\1\\1\\0031\\0\", 832) = 10", "read", "\x7fELF\x02\x01\x01\x031\x00", &.{ 3, m, 832 }, 10);
    try expect("lseek(13, -4, SEEK_END) = 44", "lseek", "", &.{ 13, @bitCast(@as(i64, -4)), 2 }, 44);
    try expect("fcntl(13, F_GETFL) = 0x8002 (flags O_RDWR|O_LARGEFILE)", "fcntl", "", &.{ 13, 3 }, 0x8002);
    try expect("fcntl(13, F_SETLK, {l_type=F_WRLCK, l_whence=SEEK_SET, l_start=1, l_len=2}) = 0", "fcntl", pack(.{ u(u16, 1), u(u16, 0), u(u32, 0), u(u64, 1), u(u64, 2), u(u64, 0) }), &.{ 13, 6, m }, 0);
    try expect("umask(022) = 022", "umask", "", &.{0o22}, 0o22);
    try expect("getcwd(\"/tmp\", 100) = 5", "getcwd", "/tmp\x00", &.{ m, 100 }, 5);
    try expect("readlink(\"/bin\", \"usr/bin\", 100) = 7", "readlink", "/bin\x00usr/bin", &.{ m, m + 5, 100 }, 7);
    try expect("readlinkat(5, \"a.pem\", \"/usr/share/ca-certificates/mozil\"..., 95) = 52", "readlinkat", "a.pem\x00/usr/share/ca-certificates/mozilla/vTrus_Root_CA.crt", &.{ 5, m, m + 6, 95 }, 52);
    try expect("pipe2([5, 6], O_NONBLOCK|O_CLOEXEC) = 0", "pipe2", pack(.{ u(u32, 5), u(u32, 6) }), &.{ m, 0o2004000 }, 0);
    const regular = pack(.{ @as([24]u8, @splat(0)), u(u32, 0o100644), @as([12]u8, @splat(0)), u(u64, 0), u(u64, 1401) });
    try expect("newfstatat(3, NULL, {st_mode=S_IFREG|0644, st_size=1401, ...}, AT_EMPTY_PATH) = 0", "newfstatat", regular, &.{ 3, 0, m, 0x1000 }, 0);
    const device = pack(.{ @as([24]u8, @splat(0)), u(u32, 0o020666), @as([12]u8, @splat(0)), u(u64, 0x103), u(u64, 0) });
    try expect("fstat(3, {st_mode=S_IFCHR|0666, st_rdev=makedev(0x1, 0x3), ...}) = 0", "fstat", device, &.{ 3, m }, 0);
    const arm = pack(.{ @as([16]u8, @splat(0)), u(u32, 0o100644), @as([12]u8, @splat(0)), u(u64, 0), u(u64, 0), u(u64, 1401) });
    try expectOn(.aarch64, "fstat(3, {st_mode=S_IFREG|0644, st_size=1401, ...}) = 0", "fstat", arm, &.{ 3, m }, 0);
    try expectOn(.aarch64, "openat(AT_FDCWD, NULL, O_RDONLY|O_DIRECTORY) = 3", "openat", "", &.{ 0xffffff9c, 0, 0o40000 }, 3);
    try expect("openat(AT_FDCWD, NULL, O_RDONLY|O_DIRECTORY) = 3", "openat", "", &.{ 0xffffff9c, 0, 0o200000 }, 3);
}

test "strings at the end of what can be read, and long lists" {
    var page: [4096]u8 = @splat('x');
    page[4090..].* = "/a/bc\x00".*;
    try expect("unlink(\"/a/bc\") = 0", "unlink", &page, &.{m + 4090}, 0);
    // strace shows 32 strings.
    var list: [34]u64 = @splat(m + 34 * 8);
    list[33] = 0;
    var b: [34 * 8 + 2]u8 = undefined;
    for (list, 0..) |x, i| std.mem.writeInt(u64, b[i * 8 ..][0..8], x, .little);
    b[34 * 8 ..].* = "a\x00".*;
    const many = "\"a\", \"a\", \"a\", \"a\", \"a\", \"a\", \"a\", \"a\", ";
    try expect("execve(\"a\", [" ++ many ++ many ++ many ++ many ++ "...], NULL) = 0", "execve", &b, &.{ m + 34 * 8, m, 0 }, 0);
    // As much text as the user likes, but not more than there is room for.
    var f: Fake = .{ .b = &page };
    var out: Io.Writer.Discarding = .init(&.{});
    const d: zdbg.trace.Decoder = .{ .arch = .x86_64, .memory = f.memory(), .out = &out.writer, .text_max = 1 << 20 };
    const c: zdbg.trace.Call = .{ .number = number("write", .x86_64), .args = .{ 1, m, 1 << 20, 0, 0, 0 } };
    _ = try d.enter(&c);
    try testing.expect(out.fullCount() > 4096);
}

test "memory, limits and time" {
    try expect("mmap(NULL, 8192, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0) = 0x7f15f65c5000", "mmap", "", &.{ 0, 8192, 3, 0x22, 0xffffffff, 0 }, 0x7f15f65c5000);
    try expect("mmap(NULL, 4096, PROT_READ, MAP_SHARED, 99, 0x1000) = -1 EBADF (Bad file descriptor)", "mmap", "", &.{ 0, 4096, 1, 1, 99, 0x1000 }, -9);
    try expect("prlimit64(0, RLIMIT_STACK, NULL, {rlim_cur=8192*1024, rlim_max=RLIM64_INFINITY}) = 0", "prlimit64", pack(.{ u(u64, 8192 * 1024), u(i64, -1) }), &.{ 0, 3, 0, m }, 0);
    try expect("prlimit64(0, RLIMIT_NOFILE, NULL, {rlim_cur=1024, rlim_max=1024*1024}) = 0", "prlimit64", pack(.{ u(u64, 1024), u(u64, 1024 * 1024) }), &.{ 0, 7, 0, m }, 0);
    try expect("clock_nanosleep(CLOCK_REALTIME, 0, {tv_sec=0, tv_nsec=1000000}, NULL) = 0", "clock_nanosleep", pack(.{ u(u64, 0), u(u64, 1000000) }), &.{ 0, 0, m, 0 }, 0);
    try expect("futex(0x7f0000001000, FUTEX_WAKE_PRIVATE, 2147483647) = 0", "futex", "", &.{ m, 0x81, 0x7fffffff }, 0);
    try expect("futex(0x7f0000001000, FUTEX_WAIT_BITSET|FUTEX_CLOCK_REALTIME, 17489, NULL, FUTEX_BITSET_MATCH_ANY) = 0", "futex", "", &.{ m, 0x109, 17489, 0, 0, 0xffffffff }, 0);
}

test "sockets and polling" {
    const local = pack(.{ u(u16, 2), "\x00\x50\x7f\x00\x00\x01", u(u64, 0) });
    try expect("connect(7, {sa_family=AF_INET, sin_port=htons(80), sin_addr=inet_addr(\"127.0.0.1\")}, 16) = -1 ECONNREFUSED (Connection refused)", "connect", local, &.{ 7, m, 16 }, -111);
    const six = pack(.{ u(u16, 10), "\x00\x01", u(u32, 0), @as([15]u8, @splat(0)), "\x01", u(u32, 0) });
    try expect("connect(8, {sa_family=AF_INET6, sin6_port=htons(1), sin6_flowinfo=htonl(0), inet_pton(AF_INET6, \"::1\", &sin6_addr), sin6_scope_id=0}, 28) = 0", "connect", six, &.{ 8, m, 28 }, 0);
    try expect("connect(9, {sa_family=AF_UNIX, sun_path=\"/nonexistent\"}, 110) = -1 ENOENT (No such file or directory)", "connect", pack(.{ u(u16, 1), "/nonexistent", @as([96]u8, @splat(0)) }), &.{ 9, m, 110 }, -2);
    try expect("socket(AF_INET, SOCK_STREAM|SOCK_CLOEXEC, IPPROTO_IP) = 7", "socket", "", &.{ 2, 0o2000001, 0 }, 7);
    const two = pack(.{ u(i32, 5), u(u16, 1), u(u16, 0), u(i32, 6), u(u16, 5), u(u16, 4) });
    try expect("poll([{fd=5, events=POLLIN}, {fd=6, events=POLLIN|POLLOUT}], 2, 0) = 1 ([{fd=6, revents=POLLOUT}])", "poll", two, &.{ m, 2, 0 }, 1);
    try expect("poll([{fd=5, events=POLLIN}], 1, 10) = 0 (Timeout)", "poll", two, &.{ m, 1, 10 }, 0);
    const vectors = pack(.{ u(u64, m + 32), u(u64, 2), u(u64, m + 34), u(u64, 50), "abcde\n" });
    try expect("readv(5, [{iov_base=\"ab\", iov_len=2}, {iov_base=\"cde\\n\", iov_len=50}], 2) = 6", "readv", vectors, &.{ 5, m, 2 }, 6);
    try expect("readv(5, [{iov_base=0x7f0000001020, iov_len=2}, {iov_base=0x7f0000001022, iov_len=50}], 2) = -1 EAGAIN (Resource temporarily unavailable)", "readv", vectors, &.{ 5, m, 2 }, -11);
    const event = pack(.{ u(u32, 0x80000001), u(u32, 7), u(u32, 0), u(u32, 0) });
    try expect("epoll_ctl(12, EPOLL_CTL_ADD, 11, {events=EPOLLIN|EPOLLET, data={u32=7, u64=7}}) = 0", "epoll_ctl", event, &.{ 12, 1, 11, m }, 0);
    try expectOn(.aarch64, "epoll_ctl(12, EPOLL_CTL_ADD, 11, {events=EPOLLIN|EPOLLET, data={u32=7, u64=7}}) = 0", "epoll_ctl", pack(.{ u(u32, 0x80000001), u(u32, 0), u(u64, 7) }), &.{ 12, 1, 11, m }, 0);
}

test "processes and signals" {
    try expect("wait4(-1, [{WIFEXITED(s) && WEXITSTATUS(s) == 3}], 0, NULL) = 15927", "wait4", pack(.{u(u32, 0x300)}), &.{ 0xffffffff, m, 0, 0 }, 15927);
    try expect("wait4(-1, [{WIFSIGNALED(s) && WTERMSIG(s) == SIGKILL}], 0, NULL) = 15928", "wait4", pack(.{u(u32, 9)}), &.{ 0xffffffff, m, 0, 0 }, 15928);
    try expect("exit_group(0) = ?", "exit_group", "", &.{0}, 0);
    try expect("kill(15926, SIGUSR1) = 0", "kill", "", &.{ 15926, 10 }, 0);
    try expect("clone(child_stack=NULL, flags=CLONE_CHILD_CLEARTID|CLONE_CHILD_SETTID|SIGCHLD, child_tidptr=0x7f15f63d8a10) = 15927", "clone", "", &.{ 0x1200011, 0, 0, 0x7f15f63d8a10, 0 }, 15927);
    try expectOn(.aarch64, "clone(child_stack=NULL, flags=CLONE_CHILD_CLEARTID|CLONE_CHILD_SETTID|SIGCHLD, child_tidptr=0x7f15f63d8a10) = 15927", "clone", "", &.{ 0x1200011, 0, 0, 0, 0x7f15f63d8a10 }, 15927);
    const strings = pack(.{ u(u64, m + 32), u(u64, m + 37), u(u64, m + 41), u(u64, 0), "echo\x00a b\x00c\n\x00" });
    try expect("execve(\"echo\", [\"echo\", \"a b\", \"c\\n\"], 0x7f0000001010 /* 1 var */) = 0", "execve", strings, &.{ m + 32, m, m + 16 }, 0);
    const action = pack(.{ u(u64, 0x55d7ebc825a9), u(u64, 0x14000000), u(u64, 0x7f15f6417050), u(u64, 0x4002) });
    try expect("rt_sigaction(SIGUSR1, {sa_handler=0x55d7ebc825a9, sa_mask=[INT TERM], sa_flags=SA_RESTORER|SA_RESTART, sa_restorer=0x7f15f6417050}, NULL, 8) = 0", "rt_sigaction", action, &.{ 10, m, 0, 8 }, 0);
    try expect("rt_sigprocmask(SIG_BLOCK, ~[RTMIN RT_1], NULL, 8) = 0", "rt_sigprocmask", pack(.{~u(u64, 3 << 31)}), &.{ 0, m, 0, 8 }, 0);
    var b: [128]u8 = @splat(0);
    @memcpy(b[0..32], pack(.{ u(u32, 11), u(u32, 0), u(u32, 1), u(u32, 0), u(u64, 0x10), u(u64, 0) }));
    var out: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try zdbg.trace.signalInfo(&w, &b);
    try testing.expectEqualStrings("{si_signo=SIGSEGV, si_code=SEGV_MAPERR, si_addr=0x10}", w.buffered());
}

test "calls without a name" {
    var f: Fake = .{ .b = "" };
    var b: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&b);
    const d: zdbg.trace.Decoder = .{ .arch = .x86_64, .memory = f.memory(), .out = &w };
    const c: zdbg.trace.Call = .{ .number = 9999, .args = .{ 1, 2, 3, 4, 5, 6 } };
    try d.leave(&c, try d.enter(&c), .{ .value = -38, .failed = true });
    try testing.expectEqualStrings("syscall_0x270f(0x1, 0x2, 0x3, 0x4, 0x5, 0x6)", w.buffered());
}

test "any numbers, over memory with anything in it" {
    var prng: std.Random.DefaultPrng = .init(27);
    const r = prng.random();
    var bytes: [600]u8 = undefined;
    const out = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(out);
    for (0..200_000) |_| {
        r.bytes(&bytes);
        // Pointers that lead somewhere, and small numbers.
        for (0..12) |_| std.mem.writeInt(u64, bytes[r.uintLessThan(usize, 74) * 8 ..][0..8], if (r.boolean()) m + r.uintLessThan(u64, 640) else r.uintLessThan(u64, 40), .little);
        var f: Fake = .{ .page = undefined, .b = bytes[0..r.uintAtMost(usize, bytes.len)] };
        var w: Io.Writer = .fixed(out);
        const arch: zdbg.machine.Arch = if (r.boolean()) .x86_64 else .aarch64;
        const d: zdbg.trace.Decoder = .{ .arch = arch, .memory = f.memory(), .out = &w, .text_max = r.uintAtMost(usize, 4096) };
        var c: zdbg.trace.Call = .{ .number = r.uintLessThan(u64, 480), .args = undefined, .sp = m };
        for (&c.args) |*a| a.* = switch (r.uintLessThan(u8, 4)) {
            0 => r.int(u64),
            1 => r.uintLessThan(u64, 64),
            2 => std.math.maxInt(u64) - r.uintLessThan(u64, 64),
            else => m + r.uintLessThan(u64, 640),
        };
        const value: i64 = switch (r.uintLessThan(u8, 3)) {
            0 => r.int(i64),
            1 => r.intRangeAtMost(i64, 0, 5000),
            else => -r.intRangeAtMost(i64, 1, 4095),
        };
        const result: zdbg.trace.Return = .{ .value = value, .failed = r.boolean() };
        const n = try d.enter(&c);
        // The memory may be different by the time that the call returns.
        r.bytes(bytes[0..64]);
        try d.leave(&c, n, result);
        try d.result(&c, result);
        // Nothing for a terminal to obey.
        for (w.buffered()) |x| try testing.expect(x >= 0x20 and x < 0x7f);
        var info: [128]u8 = undefined;
        r.bytes(&info);
        std.mem.writeInt(u32, info[0..4], r.uintLessThan(u32, 70), .little);
        try zdbg.trace.signalInfo(&w, &info);
    }
}
