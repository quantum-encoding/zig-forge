//! The Linux system calls the daemon makes that std.Io does not cover: sockets with sender
//! credentials, /dev/kmsg, signals, and giving up root.
const std = @import("std");
const linux = std.os.linux;
const zlog = @import("zlog");
const Credentials = zlog.ingest.Credentials;

pub const fd_t = linux.fd_t;

pub fn errno(rc: usize) linux.E {
    return linux.errno(rc);
}

pub const SysError = error{ WouldBlock, Overrun, NotSupported, InUse, Failed };

fn check(rc: usize) SysError!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN, .INTR => error.WouldBlock,
        .PIPE => error.Overrun,
        .AFNOSUPPORT => error.NotSupported,
        .ADDRINUSE => error.InUse,
        else => error.Failed,
    };
}

pub fn clock(id: linux.clockid_t) i64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(id, &ts)) != .SUCCESS) return 0;
    return @as(i64, ts.sec) *| std.time.ns_per_s +| @as(i64, ts.nsec);
}

pub fn now() zlog.ingest.Now {
    return .{ .realtime = clock(.REALTIME), .monotonic = @intCast(@max(0, clock(.MONOTONIC))) };
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

fn address(path: []const u8) error{NameTooLong}!linux.sockaddr.un {
    var a: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len == 0 or path.len >= a.path.len or path[0] == 0) return error.NameTooLong;
    @memcpy(a.path[0..path.len], path);
    return a;
}

fn pathOf(a: *const linux.sockaddr.un) [*:0]const u8 {
    return @ptrCast(&a.path);
}

pub const BindError = SysError || error{ NameTooLong, NotASocket, OtherDaemon };

/// Bind a UNIX socket at `path` with exactly `mode`. A socket nobody listens on is replaced;
/// anything else in the way is an error.
pub fn bind(path: []const u8, kind: enum { datagram, stream }, mode: linux.mode_t) BindError!fd_t {
    const a = try address(path);
    const sock_type: u32 = if (kind == .datagram) linux.SOCK.DGRAM else linux.SOCK.STREAM;
    const fd: fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, sock_type | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer close(fd);

    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, pathOf(&a), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => {
            if (st.mode & linux.S.IFMT != linux.S.IFSOCK) return error.NotASocket;
            const probe: fd_t = @intCast(try check(linux.socket(linux.AF.UNIX, sock_type | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
            defer close(probe);
            if (linux.errno(linux.connect(probe, &a, @sizeOf(linux.sockaddr.un))) != .CONNREFUSED) return error.OtherDaemon;
            _ = try check(linux.unlinkat(linux.AT.FDCWD, pathOf(&a), 0));
        },
        .NOENT => {},
        else => return error.Failed,
    }
    if (kind == .datagram) {
        // Every datagram then comes with the sender's pid, uid and gid from the kernel. (There
        // is no connection to ask SO_PEERCRED about.) Set before bind, so none comes without.
        const on: u32 = 1;
        _ = try check(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.PASSCRED, std.mem.asBytes(&on), @sizeOf(u32)));
        // And with the process itself, where the kernel can (Linux 6.5).
        senders_known = linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, SO_PASSPIDFD, std.mem.asBytes(&on), @sizeOf(u32))) == .SUCCESS;
    }
    // Linux gives the file the descriptor's mode less the umask, so it has the right one from the
    // start and nothing is done to the path a second time.
    _ = try check(linux.fchmod(fd, mode));
    const old = umask(0);
    defer _ = umask(old);
    _ = try check(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.un)));
    if (kind == .stream) _ = try check(linux.listen(fd, 16));
    return fd;
}

pub fn umask(mode: u32) u32 {
    return @intCast(linux.syscall1(.umask, mode) & 0o777);
}

const SO_PASSPIDFD = 76;
const SCM_PIDFD = 4;
var senders_known = false;

pub const Received = struct {
    len: usize,
    cut: bool,
    from: ?Credentials,
    /// A pidfd of the sender, for the caller to close; -1 if the kernel gave none.
    process: fd_t = -1,
    /// The kernel names senders, but this one left no room for that.
    hidden: bool = false,
};

const ucred = extern struct { pid: i32, uid: u32, gid: u32 };

fn cmsgSpace(len: usize) usize {
    return std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + len, @sizeOf(usize));
}

/// Receive one datagram without waiting.
pub fn receive(fd: fd_t, buf: []u8) SysError!Received {
    var iov = [1]std.posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    // Room for what `bind` asked for. The credentials come first, but a descriptor that a sender
    // attaches comes before the pidfd and can take its place (seen on Linux 7.3.9).
    var control: [cmsgSpace(@sizeOf(ucred)) + cmsgSpace(@sizeOf(fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const n = try check(linux.recvmsg(fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC));
    var r: Received = .{ .len = n, .cut = msg.flags & linux.MSG.TRUNC != 0, .from = null, .hidden = senders_known };
    var at: usize = 0;
    const end = @min(msg.controllen, control.len);
    while (end - at >= @sizeOf(linux.cmsghdr)) {
        const head = std.mem.bytesToValue(linux.cmsghdr, control[at..][0..@sizeOf(linux.cmsghdr)]);
        if (head.len < @sizeOf(linux.cmsghdr) or head.len > end - at) break;
        const data = control[at + @sizeOf(linux.cmsghdr) .. at + head.len];
        if (head.level == linux.SOL.SOCKET) switch (head.type) {
            linux.SCM.CREDENTIALS => if (data.len >= @sizeOf(ucred)) {
                const c = std.mem.bytesToValue(ucred, data[0..@sizeOf(ucred)]);
                r.from = .{ .pid = @intCast(@max(0, c.pid)), .uid = c.uid, .gid = c.gid };
            },
            // An error number instead when the sender is gone and the kernel cannot name it.
            SCM_PIDFD => if (data.len >= @sizeOf(fd_t)) {
                r.hidden = false;
                r.process = @max(-1, std.mem.bytesToValue(fd_t, data[0..@sizeOf(fd_t)]));
            },
            linux.SCM.RIGHTS => for (0..data.len / @sizeOf(fd_t)) |i| {
                close(std.mem.bytesToValue(fd_t, data[i * @sizeOf(fd_t) ..][0..@sizeOf(fd_t)]));
            },
            else => {},
        };
        at = @min(end, at + cmsgSpace(data.len));
    }
    return r;
}

/// Whether two pidfds are of one process. Null where the kernel does not give each process an
/// inode of its own (before Linux 6.9).
pub fn sameProcess(a: fd_t, b: fd_t) ?bool {
    var ino: [2]u64 = undefined;
    for ([_]fd_t{ a, b }, &ino) |fd, *out| {
        var fs: [16]u64 = undefined; // struct statfs; its first field is the type
        if (linux.errno(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&fs))) != .SUCCESS or fs[0] != pidfs_magic) return null;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return null;
        out.* = st.ino;
    }
    return ino[0] == ino[1];
}

const pidfs_magic = 0x5049_4446;

/// Accept a connection and ask the kernel who made it (SO_PEERCRED).
pub fn accept(fd: fd_t) SysError!struct { fd: fd_t, from: Credentials } {
    const c: fd_t = @intCast(try check(linux.accept4(fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK)));
    errdefer close(c);
    var cred: ucred = undefined;
    var len: linux.socklen_t = @sizeOf(ucred);
    _ = try check(linux.getsockopt(c, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len));
    if (len != @sizeOf(ucred)) return error.Failed;
    return .{ .fd = c, .from = .{ .pid = @intCast(@max(0, cred.pid)), .uid = cred.uid, .gid = cred.gid } };
}

/// A descriptor that becomes readable when the process ends.
pub fn openProcess(pid: u32) error{ Gone, NotSupported }!fd_t {
    const rc = linux.pidfd_open(std.math.cast(linux.pid_t, pid) orelse return error.Gone, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .SRCH, .INVAL => error.Gone,
        else => error.NotSupported,
    };
}

pub fn read(fd: fd_t, buf: []u8) SysError!usize {
    return check(linux.read(fd, buf.ptr, buf.len));
}

pub fn writeAll(fd: fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = check(linux.write(fd, rest.ptr, rest.len)) catch |err| if (err == error.WouldBlock) continue else return;
        rest = rest[n..];
    }
}

pub fn openRead(path: [*:0]const u8) SysError!fd_t {
    return @intCast(try check(linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0)));
}

pub const DropError = error{DropFailed};

/// Give up root for good and check that it is gone. Every step is a system call for this thread
/// alone, so the process must have only one.
pub fn dropRoot(uid: u32, gid: u32) DropError!void {
    std.debug.assert(uid != 0 and gid != 0);
    const none: [1]linux.gid_t = undefined;
    const steps = [_]usize{
        linux.setgroups(0, &none),
        linux.setresgid(gid, gid, gid),
        linux.setresuid(uid, uid, uid),
    };
    for (steps) |rc| if (linux.errno(rc) != .SUCCESS) return error.DropFailed;
    if (linux.geteuid() != uid or linux.getegid() != gid) return error.DropFailed;
    if (linux.errno(linux.setresuid(0, 0, 0)) != .PERM or linux.errno(linux.setresgid(0, 0, 0)) != .PERM) return error.DropFailed;
}

/// Neither this process nor anything it might start can gain privileges again, and no other
/// process of its user can attach to it.
pub fn lockDown() void {
    _ = linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
}

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: linux.SIG) callconv(.c) void {
    stop_requested.store(true, .monotonic);
}

pub fn stopping() bool {
    return stop_requested.load(.monotonic);
}

/// TERM and INT are delivered only inside `wait`, so none is missed between checking
/// `stopping` and sleeping. HUP is ignored.
pub fn catchSignals() void {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .TERM);
    linux.sigaddset(&set, .INT);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
    const act: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.INT, &act, null);
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.HUP, &ignore, null);
    _ = linux.sigaction(.PIPE, &ignore, null);
}

pub fn wait(fds: []linux.pollfd, timeout_ns: ?u64) SysError!void {
    const mask = linux.sigemptyset();
    var ts: linux.timespec = undefined;
    if (timeout_ns) |t| ts = .{ .sec = @intCast(t / std.time.ns_per_s), .nsec = @intCast(t % std.time.ns_per_s) };
    _ = try check(linux.ppoll(fds.ptr, fds.len, if (timeout_ns != null) &ts else null, &mask));
}

/// The running kernel's boot id, or null where there is none to read.
pub fn bootId() ?[16]u8 {
    const fd = openRead("/proc/sys/kernel/random/boot_id") catch return null;
    defer close(fd);
    var b: [64]u8 = undefined;
    const n = read(fd, &b) catch return null;
    return parseBootId(std.mem.trim(u8, b[0..n], "\n"));
}

/// 32 hex digits, with or without the dashes of a UUID.
pub fn parseBootId(s: []const u8) ?[16]u8 {
    var hex: [32]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == '-') continue;
        if (n == hex.len) return null;
        hex[n] = c;
        n += 1;
    }
    if (n != hex.len) return null;
    var out: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, &hex) catch return null;
    return out;
}

pub fn randomId() ?[16]u8 {
    var b: [16]u8 = undefined;
    return if (linux.getrandom(&b, b.len, 0) == b.len) b else null;
}
