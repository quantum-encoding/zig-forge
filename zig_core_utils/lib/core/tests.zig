//! Tests that need more than one module.

const std = @import("std");
const core = @import("core.zig");
const time = core.time;
const sys = core.sys;

fn fmt(f: []const u8, sec: i64, z: time.Zone) [200]u8 {
    var b: core.quote.Buf = .{};
    time.strftime(&b, f, z.tm(.{ .sec = sec, .nsec = 123456789 }));
    var r: [200]u8 = @splat(0);
    @memcpy(r[0..b.len], b.text());
    return r;
}

fn expectTime(want: []const u8, f: []const u8, sec: i64, tz: []const u8) !void {
    const r = fmt(f, sec, .named(tz));
    try std.testing.expectEqualStrings(want, std.mem.sliceTo(&r, 0));
}

fn setup() void {
    core.arena = std.heap.page_allocator;
}

test "calendar round trip" {
    var d: i64 = -800000;
    while (d < 800000) : (d += 37) {
        const c = time.civilFromDays(d);
        try std.testing.expectEqual(d, time.daysFromCivil(c.year, c.month, c.day));
    }
    try std.testing.expectEqual(19782, time.daysFromCivil(2024, 2, 29));
}

// The expected text of the next three tests is GNU date 9.7's output.
test "strftime" {
    setup();
    try expectTime("Tue Nov 14 22:13:20 UTC 2023", "%a %b %e %H:%M:%S %Z %Y", 1700000000, "UTC0");
    try expectTime("14|14|00014|TUE|0000002023|22|22|        14|2023", "%-d|%_d|%05d|%^a|%10Y|%-H|%_H|%_10d|%+4Y", 1700000000, "UTC0");
    try expectTime("123456789 123 123456 1700000000.123", "%N %3N %6N %s.%3N", 1700000000, "UTC0");
    try expectTime("46 2 46 46 318 2023 23 20", "%V %w %U %W %j %G %g %C", 1700000000, "UTC0");
    try expectTime("1969-12-31T23:59:59+00:00", "%FT%T%:z", -1, "UTC0");
    try expectTime("%Q%", "%Q%", 0, "UTC0");
}

test "POSIX zones" {
    setup();
    try expectTime("EDT -0400 02:00", "%Z %z %H:%M", 1690005600, "EST5EDT,M3.2.0,M11.1.0");
    try expectTime("EST -0500", "%Z %z", 1700000000, "EST5EDT,M3.2.0,M11.1.0");
    try expectTime("XYZ +0300", "%Z %z", 0, "XYZ-3");
    // Southern hemisphere: daylight time spans the new year.
    try expectTime("AEDT +1100", "%Z %z", 1704067200, "AEST-10AEDT,M10.1.0,M4.1.0/3");
    try expectTime("<-03>"[1..4] ++ " -0300", "%Z %z", 0, "<-03>3");
}

test "wall clock to moment" {
    setup();
    const z: time.Zone = .named("EST5EDT,M3.2.0,M11.1.0");
    const day = time.daysFromCivil(2024, 3, 10) * 86400;
    // 02:30 was skipped that night; 01:30 and 03:30 were not.
    try std.testing.expectEqual(null, z.toUnix(day + 9000));
    try std.testing.expectEqual(day + 5400 + 18000, z.toUnix(day + 5400).?);
    try std.testing.expectEqual(day + 12600 + 14400, z.toUnix(day + 12600).?);
}

test "damaged zone files are refused" {
    setup();
    try std.testing.expect(time.Zone.parse("TZif") == null);
    var h: [60]u8 = @splat(0xff);
    @memcpy(h[0..4], "TZif");
    try std.testing.expect(time.Zone.parse(&h) == null);
    h[4] = 0;
    try std.testing.expect(time.Zone.parse(&h) == null);
}

/// A new private directory outside the source tree.
fn scratch() ![]const u8 {
    var id: [8]u8 = undefined;
    try sys.random(&id);
    const root = core.getenvTest("TMPDIR") orelse "/tmp";
    const d = try std.fmt.allocPrint(core.arena, "{s}/zcu-test-{x}", .{ root, std.mem.readInt(u64, &id, .little) });
    try sys.mkdirAt(sys.cwd, d, 0o700);
    return d;
}

fn put(path: []const u8, text: []const u8, perm: u32) !void {
    const f = try sys.open(path, .{ .mode = .w, .create = true, .excl = true, .perm = perm });
    defer sys.close(f);
    try sys.writeAll(f, text);
}

test "a tree is copied whole and removed, links and FIFOs as themselves" {
    setup();
    const d = try scratch();
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true } };
        r.remove(d);
    }
    const src = core.join(d, "src");
    try sys.mkdirAt(sys.cwd, src, 0o750);
    try put(core.join(src, "data"), "payload\n", 0o600);
    try sys.linkAt(sys.cwd, core.join(src, "data"), sys.cwd, core.join(src, "twin"), .nofollow);
    try sys.symlinkAt("data", sys.cwd, core.join(src, "rel"));
    try sys.symlinkAt("/no/such/target", sys.cwd, core.join(src, "dangling"));
    try sys.mknodAt(sys.cwd, core.join(src, "pipe"), sys.S.IFIFO | 0o640, 0, 0);
    try sys.mkdirAt(sys.cwd, core.join(src, "sub"), 0o700);
    // Something outside that the tree only links to must survive its removal.
    try put(core.join(d, "outside"), "keep", 0o644);
    try sys.symlinkAt("../../src", sys.cwd, core.join(src, "sub/up"));

    const dst = core.join(d, "dst");
    var c: core.copy.Copier = .init(.{ .recursive = true, .deref = .never, .mode = true, .owner = true, .times = true, .links = true });
    c.operand(src, dst);
    try std.testing.expect(c.ok);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("data", try sys.readlinkAt(sys.cwd, core.join(dst, "rel"), &b));
    try std.testing.expectEqualStrings("/no/such/target", try sys.readlinkAt(sys.cwd, core.join(dst, "dangling"), &b));
    try std.testing.expectEqualStrings("payload\n", try core.input.readFile(core.join(dst, "data")));
    try std.testing.expect((try sys.lstat(core.join(dst, "data"))).same(try sys.lstat(core.join(dst, "twin"))));
    try std.testing.expectEqual(sys.S.IFIFO | 0o640, (try sys.lstat(core.join(dst, "pipe"))).mode);
    const was = try sys.lstat(core.join(src, "data"));
    const is = try sys.lstat(core.join(dst, "data"));
    try std.testing.expectEqual(was.mode, is.mode);
    try std.testing.expectEqual(was.mtime, is.mtime);
    try std.testing.expectEqual(0o750, (try sys.lstat(dst)).perm());

    var r: core.remove.Remover = .{ .o = .{ .recursive = true } };
    r.remove(src);
    try std.testing.expect(r.ok);
    try std.testing.expectError(error.ENOENT, sys.lstat(src));
    try std.testing.expectEqual(4, (try sys.stat(core.join(d, "outside"))).size);
    try std.testing.expect((try sys.stat(dst)).isDir());
}

test "base names" {
    for ([_][2][]const u8{ .{ "ts/", "ts" }, .{ "a/ts//", "ts" }, .{ "a/b", "b" }, .{ "b", "b" }, .{ "/", "/" }, .{ "//", "/" } }) |x|
        try std.testing.expectEqualStrings(x[1], core.copy.baseName(x[0]));
}

test "file calls: create, stat, link, rename, times, directory listing" {
    var b: [64]u8 = undefined;
    setup();
    const d = try scratch();
    defer sys.rmdirAt(sys.cwd, d) catch {};
    const dir = try sys.open(d, .{ .directory = true });
    defer sys.close(dir);

    const f = try sys.openAt(dir, "a", .{ .mode = .w, .create = true, .excl = true, .perm = 0o640 });
    try sys.writeAll(f, "hello");
    try sys.futimens(f, .{ .at = .{ .sec = 1 } }, .{ .at = .{ .sec = 1000000000, .nsec = 5 } });
    sys.close(f);
    try std.testing.expectError(error.EEXIST, sys.openAt(dir, "a", .{ .mode = .w, .create = true, .excl = true }));
    const s = try sys.statAt(dir, "a", .nofollow);
    try std.testing.expect(s.isReg());
    try std.testing.expectEqual(5, s.size);
    try std.testing.expectEqual(0o640, s.perm());
    try std.testing.expectEqual(sys.getuid(), s.uid);
    try std.testing.expectEqual(1000000000, s.mtime.sec);
    try std.testing.expectEqual(5, s.mtime.nsec);

    try sys.linkAt(dir, "a", dir, "b", .nofollow);
    try std.testing.expectEqual(2, (try sys.statAt(dir, "a", .follow)).nlink);
    try sys.symlinkAt("a", dir, "l");
    try std.testing.expectEqualStrings("a", try sys.readlinkAt(dir, "l", &b));
    try std.testing.expect((try sys.statAt(dir, "l", .nofollow)).isLink());
    try std.testing.expect((try sys.statAt(dir, "l", .follow)).isReg());
    try sys.mkdirAt(dir, "sub", 0o755);
    try sys.mknodAt(dir, "p", sys.S.IFIFO | 0o600, 0, 0);
    try std.testing.expectError(error.EEXIST, sys.renameAt(dir, "a", dir, "b", .noreplace));
    try sys.renameAt(dir, "a", dir, "c", .replace);
    try std.testing.expectError(error.ENOENT, sys.statAt(dir, "a", .nofollow));

    var it: sys.Dir = try .open(dir, ".", .nofollow);
    defer it.deinit();
    var n: usize = 0;
    while (try it.nextChild()) |e| {
        n += 1;
        const want: sys.Kind = switch (e.name[0]) {
            'l' => .link,
            's' => .dir,
            'p' => .fifo,
            else => .file,
        };
        if (e.kind != .unknown) try std.testing.expectEqual(want, e.kind);
    }
    try std.testing.expectEqual(5, n);
    try std.testing.expectError(error.ENOTEMPTY, sys.rmdirAt(sys.cwd, d));
    for ([_][]const u8{ "b", "c", "l", "p" }) |x| try sys.unlinkAt(dir, x);
    try sys.rmdirAt(dir, "sub");
    try std.testing.expectError(error.ENAMETOOLONG, sys.stat(&@as([5000]u8, @splat('a'))));
}

test "running commands" {
    setup();
    core.environ = &.{"PATH=/usr/bin:/bin"};
    defer core.environ = &.{};
    try std.testing.expectEqual(sys.Exit{ .exited = 7 }, try core.proc.run(&.{ "sh", "-c", "exit 7" }));
    try std.testing.expectEqual(sys.Exit{ .signaled = 9 }, try core.proc.run(&.{ "sh", "-c", "kill -9 $$" }));
    try std.testing.expectError(error.ENOENT, core.proc.run(&.{"no-such-command"}));
    try std.testing.expectError(error.EACCES, core.proc.run(&.{"/etc/passwd"}));
}

var got: u32 = 0;
fn onUsr1(_: c_int) callconv(.c) void {
    got += 1;
}

test "signal handlers run and return" {
    const s = core.proc.sig("USR1");
    try sys.onSignal(s, .{ .call = onUsr1 });
    try sys.kill(sys.getpid(), s);
    try sys.kill(sys.getpid(), s);
    try std.testing.expectEqual(2, got);
    try sys.onSignal(s, .ignore);
    try std.testing.expect(sys.isIgnored(s));
    try sys.onSignal(s, .default);
    try std.testing.expectEqual(core.proc.sig("KILL"), core.proc.parseSignal("sigkill").?);
}

test "dates" {
    setup();
    const T = struct {
        const now: sys.Time = .{ .sec = 1700000000 }; // Tue 2023-11-14 22:13:20 UTC
        fn eq(want: ?i64, s: []const u8) !void {
            const r = core.date.parse(s, now, .utc);
            errdefer std.debug.print("input: {s}\n", .{s});
            try std.testing.expectEqual(want, if (r) |x| x.sec else null);
        }
    };
    // Expected values are GNU date 9.7's for the same input with TZ=UTC0.
    try T.eq(1577934245, "2020-01-02 03:04:05");
    try T.eq(1577934245, "2020-01-02T03:04:05Z");
    try T.eq(1577927045, "2020-01-02T03:04:05+02:00");
    try T.eq(1577952245, "2020-01-02 03:04:05 EST");
    try T.eq(1577934245, "Thu, 02 Jan 2020 03:04:05 +0000");
    try T.eq(1578009600, "2020-01-02 +1 day");
    try T.eq(1583107200, "2020-01-31 +1 month");
    try T.eq(1575244800, "2020-01-02 1 month ago");
    try T.eq(1577977200, "Jan 2 2020 3pm");
    try T.eq(1577923200, "1/2/2020");
    try T.eq(1577923200, "20200102");
    try T.eq(1577979000, "20200102 1530");
    try T.eq(1577923200, "2020-01-02 monday");
    try T.eq(1699920000, "today 00:00");
    try T.eq(1699913600, "yesterday");
    try T.eq(-1, "@-1");
    try T.eq(null, "2020-02-30");
    try T.eq(null, "25:00");
    try T.eq(null, "bogus");
    try T.eq(null, "@1e3");
}

test "chmod without following refuses a link and leaves its target alone" {
    setup();
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dir = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-mode-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, dir, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(dir);
    }
    const d = try sys.open(dir, .{ .directory = true });
    defer sys.close(d);
    sys.close(try sys.openAt(d, "f", .{ .mode = .w, .create = true, .perm = 0o600 }));
    try sys.symlinkAt("f", d, "l");
    if (sys.chmodNoFollowAt(d, "l", 0o777)) |_| {
        // Only macOS keeps a mode for the link itself.
        try std.testing.expect(!sys.is_linux);
    } else |e| try std.testing.expectEqual(error.EOPNOTSUPP, e);
    try std.testing.expectEqual(0o600, (try sys.statAt(d, "f", .follow)).perm());
    try sys.chmodNoFollowAt(d, "f", 0o640);
    try std.testing.expectEqual(0o640, (try sys.statAt(d, "f", .follow)).perm());
    if (!sys.is_linux) return;
    // The way older kernels go must give the same results.
    try std.testing.expectError(error.EOPNOTSUPP, sys.chmodByHandle(d, "l", 0o777, true));
    try sys.chmodByHandle(d, "f", 0o604, true);
    try std.testing.expectEqual(0o604, (try sys.statAt(d, "f", .follow)).perm());
    try sys.chmodByHandle(d, "f", 0, true);
    try sys.chmodByHandle(d, "f", 0o600, true);
    try std.testing.expectEqual(0o600, (try sys.statAt(d, "f", .follow)).perm());
}

test "flags of an open file change without touching its access mode" {
    const p = try sys.pipe();
    defer sys.close(p[0]);
    defer sys.close(p[1]);
    try sys.setFlags(p[0], .{ .nonblock = true }, true);
    var b: [1]u8 = undefined;
    try std.testing.expectError(error.EAGAIN, sys.read(p[0], &b));
    try sys.setFlags(p[1], .{ .append = true }, true);
    try std.testing.expect(sys.isAppend(p[1]));
    try sys.setFlags(p[1], .{ .append = true }, false);
    try std.testing.expect(!sys.isAppend(p[1]));
    try sys.writeAll(p[1], "x");
    try std.testing.expectEqual(1, try sys.read(p[0], &b));
}

test "file system figures and extended attributes" {
    setup();
    const i = try sys.fsInfo("/");
    try std.testing.expect(i.blocks > 0 and i.bfree <= i.blocks and i.bavail <= i.blocks);
    try std.testing.expect(i.frsize >= 512 and i.namelen == 255);
    var b: [64]u8 = undefined;
    const r = sys.getAttr("/", "user.zcu-none", &b, .follow);
    if (r) |_| return error.Unexpected else |e| try std.testing.expect(e == error.ENODATA or e == error.EUNKNOWN or e == error.EPERM or e == error.EOPNOTSUPP);
}

test "with standard streams closed no new descriptor takes their place" {
    // In a child, because the test runner needs its own streams.
    for ([_]bool{ false, true }) |hold| {
        const pid = try sys.fork();
        if (pid == 0) sys.exit(closedStreams(hold));
        try std.testing.expectEqual(sys.Exit{ .exited = 0 }, (try sys.wait(pid, .{}, false)).?.exit);
    }
}

/// 0, or the number of the check that failed.
fn closedStreams(hold: bool) u8 {
    for (0..3) |i| sys.close(@intCast(i));
    if (hold) sys.holdStandard();
    const f = sys.open("/dev/null", .{ .mode = .rw }) catch return 1;
    if (f < 3) return 2;
    const p = sys.pipe() catch return 3;
    if (p[0] < 3 or p[1] < 3) return 4;
    sys.writeAll(p[1], "ab") catch return 5;
    var b: [2]u8 = undefined;
    if ((sys.readFull(p[0], &b) catch return 6) != 2) return 7;
    for (0..3) |i| {
        const fd: sys.fd_t = @intCast(i);
        if (sys.isOpen(fd)) return 8;
        if (sys.fstat(fd)) |_| return 9 else |e| if (e != error.EBADF) return 10;
        if (sys.futimens(fd, .now, .now)) |_| return 20 else |e| if (e != error.EBADF) return 21;
        if (sys.fchmod(fd, 0o600)) |_| return 22 else |e| if (e != error.EBADF) return 23;
        if (sys.closeChecked(fd)) |_| return 11 else |e| if (e != error.EBADF) return 12;
    }
    if (sys.read(0, &b)) |_| return 13 else |e| if (e != error.EBADF) return 14;
    for ([_]sys.fd_t{ 1, 2 }) |fd| if (sys.write(fd, "x")) |_| return 15 else |e| if (e != error.EBADF) return 16;
    sys.dup2(f, 1) catch return 17;
    if (!sys.isOpen(1)) return 18;
    sys.writeAll(1, "x") catch return 19;
    return 0;
}

test "poll reports input, a full stop for time, and a pipe that lost its reader" {
    const p = try sys.pipe();
    var f = [_]sys.Poll{.{ .fd = p[0], .want = .{ .in = true } }};
    try std.testing.expectEqual(0, try sys.poll(&f, 0));
    try std.testing.expectEqual(0, try sys.poll(&f, 5));
    try sys.writeAll(p[1], "x");
    try std.testing.expectEqual(1, try sys.poll(&f, null));
    try std.testing.expect(f[0].got.in and !f[0].got.err);
    sys.close(p[0]);
    // Linux says error and macOS says hang-up.
    f[0] = .{ .fd = p[1], .want = .{ .band = true } };
    try std.testing.expectEqual(1, try sys.poll(&f, 1000));
    try std.testing.expect(f[0].got.err or f[0].got.hup);
    sys.close(p[1]);
}

test "device numbers that do not fit are refused, not cut off" {
    setup();
    const chr = sys.S.IFCHR | 0o600;
    const top: [2]u32 = if (sys.is_linux) .{ 0xfff, 0xfffff } else .{ 0xff, 0xffffff };
    // The name cannot be made either way, which only numbers that fit get to hear.
    const nowhere = "/nonexistent/zcu/node";
    try std.testing.expectError(error.EINVAL, sys.mknodAt(sys.cwd, nowhere, chr, top[0] + 1, 1));
    try std.testing.expectError(error.EINVAL, sys.mknodAt(sys.cwd, nowhere, chr, 1, top[1] + 1));
    if (sys.mknodAt(sys.cwd, nowhere, chr, top[0], top[1])) |_| return error.Unexpected else |e| try std.testing.expect(e != error.EINVAL);
}
