//! PID 1 of the virtual machine tools/vm_test.py boots: starts zlogd as root on a real disk with
//! the real /dev/kmsg, sends to it as other users, and reports on the serial console. Not part
//! of zlogd.
const std = @import("std");
const linux = std.os.linux;

fn say(comptime fmt: []const u8, args: anytype) void {
    var b: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "@@ " ++ fmt ++ "\n", args) catch "@@ (too long)\n";
    _ = linux.write(1, s.ptr, s.len);
}

fn must(what: []const u8, rc: usize) usize {
    if (linux.errno(rc) != .SUCCESS) {
        say("FATAL {s}: {t}", .{ what, linux.errno(rc) });
        powerOff();
    }
    return rc;
}

fn powerOff() noreturn {
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) sleep(1000);
}

fn sleep(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    _ = linux.nanosleep(&ts, null);
}

fn uptimeMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

const env = [_:null]?[*:0]const u8{};

const Child = struct { pid: linux.pid_t, ready: bool };

/// Start zlogd and wait until it says it is ready or exits.
fn startZlogd(user: ?[*:0]const u8) Child {
    var p: [2]linux.fd_t = undefined;
    _ = must("pipe", linux.pipe2(&p, .{}));
    const pid = must("fork", linux.fork());
    if (pid == 0) {
        _ = linux.close(p[0]);
        _ = linux.dup2(p[1], 9);
        const with = [_:null]?[*:0]const u8{ "/zlogd", "--dir", "/disk/log", "--output-socket", "/run-output", "--sync-ms", "200", "--ready-fd", "9", "--rate", "100000", "--burst", "100000", "--user", user };
        const without = [_:null]?[*:0]const u8{ "/zlogd", "--dir", "/disk/log" };
        _ = linux.execve("/zlogd", if (user != null) &with else &without, &env);
        linux.exit(127);
    }
    _ = linux.close(p[1]);
    var b: [1]u8 = undefined;
    const n = linux.read(p[0], &b, 1);
    _ = linux.close(p[0]);
    return .{ .pid = @intCast(pid), .ready = n == 1 };
}

fn wait(pid: linux.pid_t) i32 {
    var status: i32 = 0;
    while (linux.waitpid(pid, &status, 0) != @as(usize, @intCast(pid))) {}
    return status;
}

fn printStatus(pid: linux.pid_t) void {
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/status", .{pid}, 0) catch return;
    const fd: linux.fd_t = @intCast(must("open status", linux.open(name, .{}, 0)));
    var b: [8192]u8 = undefined;
    const n = must("read status", linux.read(fd, &b, b.len));
    _ = linux.close(fd);
    var lines = std.mem.tokenizeScalar(u8, b[0..n], '\n');
    while (lines.next()) |l| for ([_][]const u8{ "Uid:", "Gid:", "Groups:", "CapInh:", "CapPrm:", "CapEff:", "CapAmb:", "NoNewPrivs:", "Threads:" }) |k| {
        if (std.mem.startsWith(u8, l, k)) say("STATUS {s}", .{l});
    };
}

fn connect(path: []const u8, kind: u32) linux.fd_t {
    const fd: linux.fd_t = @intCast(must("socket", linux.socket(linux.AF.UNIX, kind, 0)));
    var a: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(a.path[0..path.len], path);
    _ = must("connect", linux.connect(fd, &a, @sizeOf(linux.sockaddr.un)));
    return fd;
}

fn send(fd: linux.fd_t, s: []const u8) void {
    _ = must("send", linux.write(fd, s.ptr, s.len));
}

/// As uid 1234: numbered messages until `limit`, saying now and then how far it is.
fn sender(limit: u64) linux.pid_t {
    const pid = must("fork", linux.fork());
    if (pid != 0) return @intCast(pid);
    _ = must("setresgid", linux.setresgid(1234, 1234, 1234));
    _ = must("setresuid", linux.setresuid(1234, 1234, 1234));
    const fd = connect("/dev/log", linux.SOCK.DGRAM);
    var b: [400]u8 = undefined;
    for (1..limit + 1) |n| {
        const head = std.fmt.bufPrint(&b, "<14>count: {d} ", .{n}) catch linux.exit(1);
        const len = head.len + n * 7 % 300;
        @memset(b[head.len..len], 'x');
        send(fd, b[0..len]);
        if (n % 100 == 0) say("SENT {d} at {d}", .{ n, uptimeMs() });
        if (n % 8 == 0) sleep(1);
    }
    linux.exit(0);
}

fn service() void {
    const fd = connect("/run-output", linux.SOCK.STREAM);
    send(fd, "ZLOGD1 unit=svc pid=1\n<4>from the service\n");
    _ = linux.close(fd);
}

/// The kernel's records as this process reads them, for comparing.
fn copyKmsg() void {
    const in: linux.fd_t = @intCast(must("open kmsg", linux.open("/dev/kmsg", .{ .NONBLOCK = true }, 0)));
    const out: linux.fd_t = @intCast(must("create kmsg copy", linux.open("/disk/kmsg.txt", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644)));
    var b: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(in, &b, b.len);
        if (linux.errno(n) != .SUCCESS) break;
        _ = linux.write(out, &b, n);
    }
    _ = linux.close(out);
    _ = linux.close(in);
}

fn sendAs(uid: u32, text: []const u8) noreturn {
    _ = must("setresuid", linux.setresuid(uid, uid, uid));
    const fd = connect("/dev/log", linux.SOCK.DGRAM);
    send(fd, text);
    linux.exit(0);
}

/// Send with a descriptor attached.
fn sendWithDescriptor(fd: linux.fd_t, text: []const u8) void {
    var control: [24]u8 align(8) = @splat(0);
    const head: *linux.cmsghdr = @ptrCast(&control);
    head.* = .{ .len = @sizeOf(linux.cmsghdr) + 4, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[@sizeOf(linux.cmsghdr)..][0..4], std.mem.asBytes(&fd));
    const iov = [1]std.posix.iovec_const{.{ .base = text.ptr, .len = text.len }};
    const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    _ = must("sendmsg", linux.sendmsg(fd, &msg, 0));
}

fn descriptors(pid: linux.pid_t) usize {
    var path: [40]u8 = undefined;
    var n: usize = 0;
    for (0..256) |i| {
        const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd/{d}", .{ pid, i }, 0) catch return 0;
        var target: [64]u8 = undefined;
        n += @intFromBool(linux.errno(linux.readlink(p, &target, target.len)) == .SUCCESS);
    }
    return n;
}

/// A registered process sends and ends while zlogd is held up, and another gets its number and
/// sends too, before zlogd looks at either.
fn reuse() noreturn {
    _ = must("mount /disk", linux.mount("tmp", "/disk", "tmpfs", 0, 0));
    // So that numbers come round soon.
    const max: linux.fd_t = @intCast(must("open pid_max", linux.open("/proc/sys/kernel/pid_max", .{ .ACCMODE = .WRONLY }, 0)));
    send(max, "400");
    _ = linux.close(max);
    const z = startZlogd("990:991");
    say("READY {}", .{z.ready});
    var go: [2]linux.fd_t = undefined;
    _ = must("pipe", linux.pipe2(&go, .{ .CLOEXEC = true }));
    const web: linux.pid_t = @intCast(must("fork", linux.fork()));
    if (web == 0) {
        var b: [1]u8 = undefined;
        _ = linux.read(go[0], &b, 1);
        sendAs(1234, "<14>a: from the unit");
    }
    const c = connect("/run-output", linux.SOCK.STREAM);
    var line: [60]u8 = undefined;
    send(c, std.fmt.bufPrint(&line, "ZLOGD1 unit=web pid={d}\n", .{web}) catch "");
    sleep(300);
    const open = descriptors(z.pid);
    _ = linux.kill(z.pid, .STOP);
    send(go[1], "x");
    _ = wait(web);
    const again = for (0..2000) |_| {
        const pid: linux.pid_t = @intCast(must("fork", linux.fork()));
        if (pid == 0) {
            if (linux.getpid() == web) {
                _ = must("setresuid", linux.setresuid(1235, 1235, 1235));
                const fd = connect("/dev/log", linux.SOCK.DGRAM);
                send(fd, "<14>a: from another");
                for (0..8) |_| sendWithDescriptor(fd, "<14>a: with a descriptor");
            }
            linux.exit(0);
        }
        _ = wait(pid);
        if (pid == web) break true;
    } else false;
    say("REUSED {}", .{again});
    _ = linux.kill(z.pid, .CONT);
    sleep(500);
    say("DESCRIPTORS {d} {d}", .{ open, descriptors(z.pid) });
    _ = linux.kill(z.pid, .TERM);
    say("STOPPED {d}", .{wait(z.pid)});
    const show = must("fork", linux.fork());
    if (show == 0) {
        _ = linux.execve("/zlog", &[_:null]?[*:0]const u8{ "/zlog", "-o", "json", "-t", "a", "--dir", "/disk/log" }, &env);
        linux.exit(127);
    }
    _ = wait(@intCast(show));
    powerOff();
}

pub fn main(init: std.process.Init.Minimal) void {
    var second = false;
    var numbers = false;
    var it = init.args.iterate();
    while (it.next()) |a| {
        second = second or std.mem.eql(u8, a, "phase2");
        numbers = numbers or std.mem.eql(u8, a, "reuse");
    }

    _ = must("mount /dev", linux.mount("dev", "/dev", "devtmpfs", 0, 0));
    _ = must("mount /proc", linux.mount("proc", "/proc", "proc", 0, 0));
    if (numbers) reuse();
    _ = must("mount /disk", linux.mount("/dev/vda", "/disk", "ext4", 0, 0));

    if (!second) {
        const refused = startZlogd(null);
        say("ROOT-WITHOUT-USER ready={} status={d}", .{ refused.ready, wait(refused.pid) });
    }
    var z = startZlogd("990:991");
    say("READY {}", .{z.ready});
    printStatus(z.pid);
    service();
    // Injected as a process: facility 1, whatever is asked for.
    const k: linux.fd_t = @intCast(must("open kmsg", linux.open("/dev/kmsg", .{ .ACCMODE = .WRONLY }, 0)));
    send(k, "<0>written by a process\n"); // without the newline the kernel waits for more
    _ = linux.close(k);

    if (!second) {
        _ = wait(sender(500));
        // Restart in the same boot: the kernel's buffer must not be stored twice.
        _ = linux.kill(z.pid, .TERM);
        say("STOPPED {d}", .{wait(z.pid)});
        z = startZlogd("990:991");
        say("READY {}", .{z.ready});
        _ = sender(1_000_000_000);
        while (true) sleep(1000); // until the power goes
    }
    _ = wait(sender(300));
    _ = linux.kill(z.pid, .TERM);
    say("STOPPED {d}", .{wait(z.pid)});
    copyKmsg();
    linux.sync();
    say("UNMOUNT {t}", .{linux.errno(linux.umount("/disk"))});
    powerOff();
}
