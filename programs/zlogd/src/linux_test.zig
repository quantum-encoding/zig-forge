//! The socket layer against the running kernel.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("linux.zig");
const testing = std.testing;

fn openDescriptors() !usize {
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

const Pair = struct {
    path_buf: [100]u8 = undefined,
    path: [:0]const u8 = undefined,
    rx: sys.fd_t = undefined,
    tx: sys.fd_t = undefined,

    fn init(p: *Pair) !void {
        var r: [8]u8 = undefined;
        testing.io.random(&r);
        p.path = try std.fmt.bufPrintSentinel(&p.path_buf, "{s}/zlogd-test-{x}", .{ testing.environ.getPosix("TMPDIR") orelse "/tmp", r }, 0);
        p.rx = try sys.bind(p.path, .datagram, 0o600);
        p.tx = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM, 0));
        var a: linux.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(a.path[0..p.path.len], p.path);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.connect(p.tx, &a, @sizeOf(linux.sockaddr.un))));
    }
    fn deinit(p: *Pair) void {
        sys.close(p.rx);
        sys.close(p.tx);
        _ = linux.unlinkat(linux.AT.FDCWD, p.path, 0);
    }
    fn send(p: *Pair, bytes: []const u8, rights: []const sys.fd_t) !void {
        var control: [256]u8 align(8) = @splat(0);
        const head: *linux.cmsghdr = @ptrCast(&control);
        head.* = .{ .len = @sizeOf(linux.cmsghdr) + 4 * rights.len, .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
        @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. 4 * rights.len], std.mem.sliceAsBytes(rights));
        const iov = [1]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        const msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = if (rights.len == 0) null else &control,
            .controllen = if (rights.len == 0) 0 else std.mem.alignForward(usize, head.len, 8),
            .flags = 0,
        };
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sendmsg(p.tx, &msg, 0)));
    }
};

/// Receive, and close the sender's pidfd.
fn take(p: *Pair, buf: []u8) sys.SysError!sys.Received {
    const r = try sys.receive(p.rx, buf);
    if (r.process >= 0) sys.close(r.process);
    return r;
}

test "a datagram comes with the process that sent it" {
    var p: Pair = .{};
    try p.init();
    defer p.deinit();
    const me: sys.fd_t = try sys.openProcess(@intCast(linux.getpid()));
    defer sys.close(me);
    // Another process that sends, and is gone and its number free when the datagram is read.
    const child = linux.fork();
    if (child == 0) {
        _ = linux.write(p.tx, "x", 1);
        linux.exit(0);
    }
    var status: i32 = 0;
    const other: sys.fd_t = try sys.openProcess(@intCast(child));
    defer sys.close(other);
    _ = linux.waitpid(@intCast(child), &status, 0);
    var buf: [8]u8 = undefined;
    const theirs = try sys.receive(p.rx, &buf);
    defer if (theirs.process >= 0) sys.close(theirs.process);
    try testing.expectEqual(@as(u32, @intCast(child)), theirs.from.?.pid);
    try p.send("y", &.{});
    const mine = try sys.receive(p.rx, &buf);
    defer if (mine.process >= 0) sys.close(mine.process);
    if (sys.sameProcess(me, me) == null or mine.process < 0) {
        std.debug.print("this kernel cannot tell; not tested\n", .{});
        return;
    }
    try testing.expectEqual(true, sys.sameProcess(me, mine.process));
    try testing.expectEqual(false, sys.sameProcess(other, mine.process));
    if (theirs.process >= 0) {
        try testing.expectEqual(true, sys.sameProcess(other, theirs.process));
        try testing.expectEqual(false, sys.sameProcess(me, theirs.process));
    } else std.debug.print("this kernel does not name a sender that is gone\n", .{});
}

test "receive: the kernel's credentials; attached descriptors are never kept" {
    var p: Pair = .{};
    try p.init();
    defer p.deinit();
    var buf: [64]u8 = undefined;
    const before = try openDescriptors();
    for (0..20) |_| {
        try p.send("hello", &.{ p.rx, p.tx, p.tx });
        const r = try take(&p, &buf);
        try testing.expectEqualStrings("hello", buf[0..r.len]);
        try testing.expectEqual(@as(u32, @intCast(linux.getpid())), r.from.?.pid);
        try testing.expectEqual(linux.getuid(), r.from.?.uid);
        try testing.expectEqual(linux.getgid(), r.from.?.gid);
    }
    try testing.expectEqual(before, try openDescriptors());
    try testing.expectError(error.WouldBlock, take(&p, &buf));
}

test "receive: a datagram longer than the buffer is marked cut" {
    var p: Pair = .{};
    try p.init();
    defer p.deinit();
    var buf: [8]u8 = undefined;
    try p.send("exactly8", &.{});
    try testing.expect(!(try take(&p, &buf)).cut);
    try p.send("nine byte", &.{});
    const r = try take(&p, &buf);
    try testing.expect(r.cut and r.len == 8);
}

test "bind: replaces a dead socket, not a live one, not a file, and sets the mode" {
    var p: Pair = .{};
    try p.init();
    defer _ = linux.unlinkat(linux.AT.FDCWD, p.path, 0);
    try testing.expectError(error.OtherDaemon, sys.bind(p.path, .datagram, 0o600));
    sys.close(p.rx);
    sys.close(p.tx);
    const fd = try sys.bind(p.path, .datagram, 0o666);
    sys.close(fd);
    const io = testing.io;
    const st = try std.Io.Dir.cwd().statFile(io, p.path, .{});
    try testing.expectEqual(0o666, st.permissions.toMode() & 0o777);
    _ = linux.unlinkat(linux.AT.FDCWD, p.path, 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.path, .data = "precious" });
    try testing.expectError(error.NotASocket, sys.bind(p.path, .datagram, 0o600));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("precious", try std.Io.Dir.cwd().readFile(io, p.path, &buf));
    const long: [108]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, sys.bind(&long, .stream, 0o600));
}

/// Puts a link to `victim` in the place of whatever appears at `path`, again and again.
const Swapper = struct {
    path: [:0]const u8,
    aside: [:0]const u8,
    victim: [:0]const u8,
    stop: std.atomic.Value(bool) = .init(false),
    fn run(s: *Swapper) void {
        while (!s.stop.load(.monotonic)) {
            if (linux.errno(linux.rename(s.path, s.aside)) == .SUCCESS) _ = linux.symlink(s.victim, s.path);
        }
    }
};

test "bind: the mode goes to the socket, never to a file someone puts in its place" {
    var r: [8]u8 = undefined;
    testing.io.random(&r);
    const tmp = testing.environ.getPosix("TMPDIR") orelse "/tmp";
    var b: [3][120]u8 = undefined;
    var names: [3][:0]const u8 = undefined;
    for (&names, &b, [_][]const u8{ "path", "aside", "victim" }) |*n, *buf, what| n.* = try std.fmt.bufPrintSentinel(buf, "{s}/zlogd-{s}-{x}", .{ tmp, what, r }, 0);
    defer for (names) |n| {
        _ = linux.unlinkat(linux.AT.FDCWD, n, 0);
    };
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(testing.io, .{ .sub_path = names[2], .data = "private", .flags = .{ .permissions = .fromMode(0o600) } });
    var s: Swapper = .{ .path = names[0], .aside = names[1], .victim = names[2] };
    const t = try std.Thread.spawn(.{}, Swapper.run, .{&s});
    defer {
        s.stop.store(true, .monotonic);
        t.join();
    }
    for (0..20_000) |_| {
        _ = linux.unlinkat(linux.AT.FDCWD, names[0], 0);
        if (sys.bind(names[0], .datagram, 0o666)) |fd| sys.close(fd) else |_| {}
        const st = try cwd.statFile(testing.io, names[2], .{});
        try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
}

test "boot ids" {
    try testing.expect(sys.bootId() != null);
    try testing.expectEqual([_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef }, sys.parseBootId("01234567-89ab-cdef-0123-456789abcdef").?);
    for ([_][]const u8{ "", "0123", "0123456789abcdef0123456789abcdeg", "0123456789abcdef0123456789abcdef0" }) |bad|
        try testing.expectEqual(null, sys.parseBootId(bad));
}
