//! Opens, writes and removes files named by a patch without ever leaving the current
//! directory: no absolute names, no "..", and no symbolic link on the way. Each folder
//! is opened from the one above, so a link put there meanwhile is not followed either.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

/// Whether a name in a patch may be used at all.
pub fn acceptable(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[path.len - 1] == '/') return false;
    // No file name should have one; it would forge lines of our messages, and more of
    // whatever reads them.
    if (std.mem.indexOfAny(u8, path, "\n\x00") != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return false;
    return true;
}

/// Where a name comes from.
pub const Trust = enum {
    /// Typed by the user: it may lead anywhere.
    user,
    patch,
};

pub const Place = struct {
    dir: sys.fd_t,
    leaf: []const u8,

    pub fn close(p: Place) void {
        if (p.dir != sys.cwd) sys.close(p.dir);
    }
};

/// The folder a file is in. ELOOP for a symbolic link on the way.
pub fn enter(path: []const u8, trust: Trust, make: bool) sys.Error!Place {
    if (trust == .user) {
        const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{ .dir = sys.cwd, .leaf = path };
        const dir = if (cut == 0) "/" else path[0..cut];
        const fd = sys.open(dir, .{ .directory = true }) catch |e| fd: {
            if (e != error.ENOENT or !make) return e;
            var i: usize = 0;
            while (i < dir.len) {
                i = std.mem.indexOfScalarPos(u8, dir, i + 1, '/') orelse dir.len;
                sys.mkdirAt(sys.cwd, dir[0..i], 0o777) catch |x| if (x != error.EEXIST) return x;
            }
            break :fd try sys.open(dir, .{ .directory = true });
        };
        return .{ .dir = fd, .leaf = path[cut + 1 ..] };
    }
    if (!acceptable(path)) return error.EINVAL;
    return below(sys.cwd, path, make);
}

/// As `enter` for a name from a patch, inside `dir`, which is not closed.
pub fn below(dir: sys.fd_t, path: []const u8, make: bool) sys.Error!Place {
    var fd = dir;
    errdefer if (fd != dir) sys.close(fd);
    var rest = path;
    while (std.mem.indexOfScalar(u8, rest, '/')) |i| {
        const part = rest[0..i];
        rest = rest[i + 1 ..];
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        const next = open(fd, part) catch |e| next: {
            if (e != error.ENOENT or !make) return e;
            sys.mkdirAt(fd, part, 0o777) catch |x| if (x != error.EEXIST) return x;
            break :next try open(fd, part);
        };
        if (fd != dir) sys.close(fd);
        fd = next;
    }
    if (fd == dir and dir != sys.cwd) fd = try sys.openAt(dir, ".", .{ .directory = true });
    return .{ .dir = fd, .leaf = rest };
}

fn open(dir: sys.fd_t, part: []const u8) sys.Error!sys.fd_t {
    return sys.openAt(dir, part, .{ .directory = true, .nofollow = true }) catch |e| {
        // Systems differ in what they say about a link here.
        if (e == error.ENOTDIR or e == error.EMLINK) return error.ELOOP;
        return e;
    };
}

pub const Content = struct {
    bytes: []const u8,
    mode: u32,
    link: bool = false,
    /// Whose it is, for what takes its place: user and group.
    owner: ?[2]u32 = null,
};

/// What a name stands for: null if nothing. Links are not followed. The caller owns the
/// bytes.
pub fn read(a: std.mem.Allocator, path: []const u8, trust: Trust) sys.Error!?Content {
    const p = enter(path, trust, false) catch |e| return if (e == error.ENOENT) null else e;
    defer p.close();
    const st = sys.statAt(p.dir, p.leaf, .nofollow) catch |e| return if (e == error.ENOENT) null else e;
    if (st.isLink()) {
        var buf: [4096]u8 = undefined;
        const to = try sys.readlinkAt(p.dir, p.leaf, &buf);
        return .{ .bytes = a.dupe(u8, to) catch core.oom(), .mode = 0o120000, .link = true, .owner = .{ st.uid, st.gid } };
    }
    if (st.isDir()) return error.EISDIR;
    // A pipe or device could block or never end.
    if (!st.isReg()) return error.EINVAL;
    const fd = try sys.openAt(p.dir, p.leaf, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    const now = try sys.fstat(fd);
    if (!now.isReg()) return error.EINVAL;
    return .{ .bytes = try readAll(a, fd, now.size), .mode = now.mode & 0o7777, .owner = .{ now.uid, now.gid } };
}

fn readAll(a: std.mem.Allocator, fd: sys.fd_t, size: u64) sys.Error![]u8 {
    var buf = a.alloc(u8, @as(usize, @intCast(@min(size, 1 << 40))) + 1) catch core.oom();
    var n: usize = 0;
    while (true) {
        const got = try sys.readFull(fd, buf[n..]);
        n += got;
        if (n < buf.len) break;
        buf = a.realloc(buf, buf.len * 2) catch core.oom();
    }
    return a.realloc(buf, n) catch core.oom();
}

/// The name being written to, which a signal that ends the program has to remove. It is
/// noted before the file is made.
var unfinished: ?Place = null;

pub fn tidyOnSignals() void {
    inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
}

fn onSignal(n: c_int) callconv(.c) void {
    if (unfinished) |x| sys.unlinkAt(x.dir, x.leaf) catch {};
    // The default action again, so that whoever waits learns of the signal.
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

/// Put a file in place in one step: written under another name first. Whatever had the
/// name is replaced, not written to, so a link there leads nowhere.
pub fn write(p: Place, c: Content) sys.Error!void {
    var name: [18]u8 = undefined;
    if (c.link) {
        while (true) {
            const t = try temp(&name);
            unfinished = .{ .dir = p.dir, .leaf = t };
            defer unfinished = null;
            sys.symlinkAt(c.bytes, p.dir, t) catch |e| if (e == error.EEXIST) continue else return e;
            errdefer sys.unlinkAt(p.dir, t) catch {};
            if (c.owner) |o| {
                const st = try sys.statAt(p.dir, t, .nofollow);
                if (st.uid != o[0] or st.gid != o[1]) sys.chownAt(p.dir, t, o[0], o[1], .nofollow) catch |e| if (e != error.EPERM) return e;
            }
            return sys.renameAt(p.dir, t, p.dir, p.leaf, .replace);
        }
    }
    while (true) {
        const t = try temp(&name);
        unfinished = .{ .dir = p.dir, .leaf = t };
        defer unfinished = null;
        const fd = sys.openAt(p.dir, t, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e|
            if (e == error.EEXIST) continue else return e;
        errdefer sys.unlinkAt(p.dir, t) catch {};
        {
            errdefer sys.close(fd);
            try sys.writeAll(fd, c.bytes);
            if (c.owner) |o| try give(fd, o);
            try sys.fchmod(fd, c.mode & 0o777);
        }
        try sys.closeChecked(fd);
        return sys.renameAt(p.dir, t, p.dir, p.leaf, .replace);
    }
}

/// Give a new file its owner. Users other than root may do so with a group of theirs only,
/// and otherwise keep the file.
fn give(fd: sys.fd_t, owner: [2]u32) sys.Error!void {
    const st = try sys.fstat(fd);
    if (st.uid == owner[0] and st.gid == owner[1]) return;
    sys.fchown(fd, owner[0], owner[1]) catch |e| {
        if (e != error.EPERM) return e;
        if (st.gid != owner[1]) sys.fchown(fd, st.uid, owner[1]) catch |x| if (x != error.EPERM) return x;
    };
}

/// Open what the user named if it is there and no regular file, such as /dev/null or a
/// pipe: that is written to and never replaced. Null for anything else.
pub fn special(path: []const u8) sys.Error!?sys.fd_t {
    const st = sys.stat(path) catch return null;
    if (st.isReg() or st.isDir()) return null;
    return try sys.open(path, .{ .mode = .w, .noctty = true });
}

/// A name nobody can guess, for a file on its way to its real one.
fn temp(name: *[18]u8) sys.Error![]const u8 {
    var r: [5]u8 = undefined;
    try sys.random(&r);
    name[0..7].* = ".zpatch".*;
    for (r, 0..) |x, i| {
        name[7 + 2 * i] = std.fmt.digitToChar(x >> 4, .lower);
        name[8 + 2 * i] = std.fmt.digitToChar(x & 15, .lower);
    }
    return name[0..17];
}

/// Keep the file under another name as well. A second link does if the first name is about
/// to get another file; if it `stays`, the two must not be one.
pub fn keep(from: Place, to: Place, c: Content, stays: bool) sys.Error!void {
    var name: [18]u8 = undefined;
    if (stays) {
        const st = try sys.statAt(from.dir, from.leaf, .nofollow);
        try write(to, c);
        return sys.utimensAt(to.dir, to.leaf, .omit, .{ .at = st.mtime }, .nofollow);
    }
    if (temp(&name)) |t| {
        unfinished = .{ .dir = to.dir, .leaf = t };
        defer unfinished = null;
        if (sys.linkAt(from.dir, from.leaf, to.dir, t, .nofollow)) |_| {
            // If the two are links to one file already, renaming does nothing and leaves
            // both names.
            defer sys.unlinkAt(to.dir, t) catch {};
            return sys.renameAt(to.dir, t, to.dir, to.leaf, .replace);
        } else |_| {}
    } else |_| {}
    return write(to, c);
}

/// Remove folders that have become empty, from the one the file was in upwards.
pub fn prune(path: []const u8, tell: *const fn ([]const u8) void) void {
    var rest = path;
    while (std.mem.lastIndexOfScalar(u8, rest, '/')) |i| {
        rest = std.mem.trimEnd(u8, rest[0..i], "/");
        if (rest.len == 0) return;
        const p = below(sys.cwd, rest, false) catch return;
        defer p.close();
        if (std.mem.eql(u8, p.leaf, ".")) continue;
        sys.rmdirAt(p.dir, p.leaf) catch return;
        tell(rest);
    }
}

/// Whether a link at `path` with this target stays inside the current directory,
/// judged by the names alone.
pub fn linkStaysInside(path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target[0] == '/' or std.mem.indexOfAny(u8, target, "\n\x00") != null) return false;
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| if (c.len > 0 and !std.mem.eql(u8, c, ".")) {
        depth += 1;
    };
    depth -= 1; // the link itself
    it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (depth == 0) return false;
            depth -= 1;
        } else depth += 1;
    }
    return true;
}
