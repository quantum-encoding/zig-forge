//! How many descriptors this process may have open.
//!
//! A pane keeps one open for as long as it lives, a viewer another. Service
//! managers start programs with a low soft limit (launchd: 256) and leave it to
//! those that need more to ask for it, which any process may do up to its hard
//! limit. The programs in the panes get the old limit back: some size tables by
//! it, close every number up to it, or use select(2), which ends at 1024.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const is_windows = builtin.os.tag == .windows;
const is_darwin = builtin.os.tag.isDarwin();

/// More than this is never asked for: far above any number of panes.
const most: u64 = 65536;

/// The limit this process was started with, once `raise` has changed it.
var before: ?c.rlimit = null;

/// Raise the soft limit as far as it goes, and return what it is then. Never
/// lowers it. 0 where there is no such limit.
pub fn raise() u64 {
    if (is_windows) return 0;
    var now: c.rlimit = undefined;
    if (c.getrlimit(.NOFILE, &now) != 0) return 0;
    var want = now;
    want.cur = @max(now.cur, @min(now.max, most));
    if (is_darwin) {
        // The hard limit may say unlimited; the kernel has a limit of its own
        // for each process, and refuses more.
        var kernel: c_int = 0;
        var len: usize = @sizeOf(c_int);
        if (c.sysctlbyname("kern.maxfilesperproc", &kernel, &len, null, 0) == 0 and kernel > 0)
            want.cur = @max(now.cur, @min(want.cur, @as(u64, @intCast(kernel))));
    }
    if (want.cur == now.cur) return now.cur;
    if (c.setrlimit(.NOFILE, &want) != 0) {
        // OPEN_MAX of macOS, which every version accepts.
        want.cur = @min(now.max, 10240);
        if (want.cur <= now.cur or c.setrlimit(.NOFILE, &want) != 0) return now.cur;
    }
    if (before == null) before = now;
    return want.cur;
}

/// Between fork and exec: give the child the limit this process was started
/// with. Makes one system call and nothing else, as it must there.
pub fn restoreInChild() void {
    if (is_windows) return;
    if (before) |old| _ = c.setrlimit(.NOFILE, &old);
}

/// Descriptors held open for no other purpose than to be there when the limit
/// is reached. The holder lets go of them to accept and serve a request, and
/// takes them back afterwards.
pub const Reserve = struct {
    fds: [size]c_int = @splat(-1),

    pub const size = 16;

    /// Take back what is missing. Returns how many are held then.
    pub fn fill(self: *Reserve) usize {
        if (is_windows) return size;
        for (&self.fds, 0..) |*fd, i| {
            if (fd.* < 0) fd.* = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (fd.* < 0) return i;
        }
        return size;
    }

    /// Let go of one, for one connection to be accepted.
    pub fn releaseOne(self: *Reserve) void {
        if (is_windows) return;
        for (&self.fds) |*fd| if (fd.* >= 0) {
            _ = c.close(fd.*);
            fd.* = -1;
            return;
        };
    }

    pub fn release(self: *Reserve) void {
        if (is_windows) return;
        for (&self.fds) |*fd| {
            if (fd.* >= 0) _ = c.close(fd.*);
            fd.* = -1;
        }
    }

    /// Whether the reserve can be held in full and `n` more descriptors opened.
    pub fn roomFor(self: *Reserve, comptime n: usize) bool {
        if (is_windows) return true;
        if (self.fill() < size) return false;
        var more: [n]c_int = undefined;
        var got: usize = 0;
        defer for (more[0..got]) |fd| {
            _ = c.close(fd);
        };
        while (got < n) : (got += 1) {
            more[got] = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (more[got] < 0) return false;
        }
        return true;
    }
};

test "the reserve is held, let go and taken back" {
    if (is_windows) return error.SkipZigTest;
    var r: Reserve = .{};
    defer r.release();
    try std.testing.expectEqual(Reserve.size, r.fill());
    const highest = std.mem.max(c_int, &r.fds);
    r.release();
    for (r.fds) |fd| try std.testing.expectEqual(@as(c_int, -1), fd);
    try std.testing.expectEqual(Reserve.size, r.fill());
    r.releaseOne();
    try std.testing.expectEqual(1, std.mem.count(c_int, &r.fds, &.{-1}));
    r.release();
    try std.testing.expect(r.roomFor(2));
    // The same numbers again: what roomFor tried out is closed.
    try std.testing.expectEqual(highest, std.mem.max(c_int, &r.fds));
}
