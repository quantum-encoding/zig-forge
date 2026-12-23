//! Stream sockets to a server on this host, over which open files can be passed. Linux
//! only; the display servers are reached this way.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const sys = @import("sys.zig");
const errno = @import("errno.zig");
const L = std.os.linux;

fn u(fd: sys.fd_t) usize {
    return @bitCast(@as(isize, fd));
}
fn lx(r: usize) sys.Error!usize {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return errno.from(@enumFromInt(@as(u16, @intCast(-s))));
    return r;
}

const cloexec = 0o2000000;

/// Connect to a socket by its path, or by its abstract name if `abstract`.
pub fn connect(path: []const u8, abstract: bool) sys.Error!sys.fd_t {
    var a: extern struct { family: u16 = 1, path: [108]u8 = @splat(0) } = .{};
    const at: usize = if (abstract) 1 else 0;
    if (path.len == 0 or path.len + 1 > a.path.len) return error.ENAMETOOLONG;
    @memcpy(a.path[at..][0..path.len], path);
    const fd: sys.fd_t = @intCast(try lx(L.syscall3(.socket, 1, 1 | cloexec, 0)));
    errdefer sys.close(fd);
    // The length of an abstract name counts; a path ends with a zero.
    _ = try lx(L.syscall3(.connect, u(fd), @intFromPtr(&a), 2 + path.len + 1));
    return fd;
}

/// Connect to a port of 127.0.0.1, as X11 through ssh has it.
pub fn connectPort(port: u16) sys.Error!sys.fd_t {
    var a: [16]u8 = @splat(0);
    std.mem.writeInt(u16, a[0..2], 2, builtin.cpu.arch.endian());
    std.mem.writeInt(u16, a[2..4], port, .big);
    a[4..8].* = .{ 127, 0, 0, 1 };
    const fd: sys.fd_t = @intCast(try lx(L.syscall3(.socket, 2, 1 | cloexec, 0)));
    errdefer sys.close(fd);
    _ = try lx(L.syscall3(.connect, u(fd), @intFromPtr(&a), a.len));
    return fd;
}

pub const Poll = L.pollfd;

/// Wait for any of the files; false when `ms` passed without one. Negative: for ever.
pub fn poll(p: []Poll, ms: i32) sys.Error!bool {
    const t: [2]i64 = .{ @divFloor(ms, 1000), @as(i64, @mod(ms, 1000)) * 1000000 };
    while (true) {
        const r = lx(L.syscall5(.ppoll, @intFromPtr(p.ptr), p.len, if (ms < 0) 0 else @intFromPtr(&t), 0, 8)) catch |e| {
            if (e == error.EINTR) continue;
            return e;
        };
        return r > 0;
    }
}

/// Make reads and writes return at once.
pub fn setNonblocking(fd: sys.fd_t) sys.Error!void {
    const f = try lx(L.syscall3(.fcntl, u(fd), 3, 0));
    _ = try lx(L.syscall3(.fcntl, u(fd), 4, f | 0o4000));
}

/// Leave the terminal and its session.
pub fn detach() void {
    _ = L.syscall0(.setsid);
}

const Iovec = extern struct { base: [*]u8, len: usize };
const Control = extern struct { len: usize, level: i32, kind: i32, fds: [28]i32 };
const Msghdr = extern struct { name: usize = 0, name_len: u32 = 0, iov: *Iovec, iov_len: usize = 1, control: ?*Control, control_len: usize, flags: i32 = 0 };
const head = @offsetOf(Control, "fds");

/// Write everything, with an open file for the receiver if one is given.
pub fn send(fd: sys.fd_t, bytes: []const u8, file: ?sys.fd_t) sys.Error!void {
    var rest = bytes;
    var c: Control = .{ .len = head + 4, .level = 1, .kind = 1, .fds = undefined };
    var pass = file;
    while (rest.len > 0) {
        var iov: Iovec = .{ .base = @constCast(rest.ptr), .len = rest.len };
        var m: Msghdr = .{ .iov = &iov, .control = null, .control_len = 0 };
        if (pass) |f| {
            c.fds[0] = f;
            m.control = &c;
            m.control_len = head + 8;
        }
        const no_signal = 0x4000;
        const n = lx(L.syscall3(.sendmsg, u(fd), @intFromPtr(&m), no_signal)) catch |e| {
            if (e == error.EINTR) continue;
            if (e != error.EAGAIN) return e;
            var p = [_]Poll{.{ .fd = fd, .events = 4, .revents = 0 }};
            _ = try poll(&p, -1);
            continue;
        };
        pass = null;
        rest = rest[n..];
    }
}

/// Read what there is; 0 at the end. Open files that come with it are put in `files`,
/// and closed if there is no room.
pub fn receive(fd: sys.fd_t, buf: []u8, files: *std.ArrayListUnmanaged(sys.fd_t)) sys.Error!usize {
    while (true) {
        var c: Control = undefined;
        var iov: Iovec = .{ .base = buf.ptr, .len = buf.len };
        var m: Msghdr = .{ .iov = &iov, .control = &c, .control_len = @sizeOf(Control) };
        const n = lx(L.syscall3(.recvmsg, u(fd), @intFromPtr(&m), 0x40000000)) catch |e| {
            if (e == error.EINTR) continue;
            return e;
        };
        if (m.control_len >= head + 4 and c.len >= head and c.len <= m.control_len and c.level == 1 and c.kind == 1) {
            for (c.fds[0..@min((c.len - head) / 4, c.fds.len)]) |f| {
                if (files.items.len < 64) files.append(core.arena, f) catch core.oom() else sys.close(f);
            }
        }
        return n;
    }
}

test "bytes and an open file over a socket" {
    if (!sys.is_linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    var pair: [2]i32 = undefined;
    _ = try lx(L.syscall4(.socketpair, 1, 1 | cloexec, 0, @intFromPtr(&pair)));
    const p = try sys.pipe();
    try send(pair[0], "hello", p[1]);
    sys.close(p[1]);
    var files: std.ArrayListUnmanaged(sys.fd_t) = .empty;
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello", b[0..try receive(pair[1], &b, &files)]);
    try std.testing.expectEqual(1, files.items.len);
    try sys.writeAll(files.items[0], "through it");
    sys.close(files.items[0]);
    try std.testing.expectEqualStrings("through it", b[0..try sys.readFull(p[0], &b)]);
    for ([_]i32{ pair[0], pair[1], p[0] }) |f| sys.close(f);
}
