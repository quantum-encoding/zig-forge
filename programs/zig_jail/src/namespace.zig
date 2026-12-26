//! What the program sees of the machine: a root directory of its own, made of read-only views of
//! the host's directories, and its own /dev, /proc, /run and /tmp.

const std = @import("std");
const linux = std.os.linux;
const Profile = @import("profile.zig").Profile;
const s = @import("sys.zig");
const check = s.check;

pub const Bind = struct {
    source: [:0]const u8,
    target: [:0]const u8,
    readonly: bool,

    /// SOURCE:TARGET or SOURCE:TARGET:ro
    pub fn parse(arena: std.mem.Allocator, spec: []const u8) !Bind {
        var it = std.mem.splitScalar(u8, spec, ':');
        const source = it.first();
        const target = it.next() orelse return error.InvalidBind;
        const mode = it.next();
        if (it.next() != null) return error.InvalidBind;
        if (mode) |m| if (!std.mem.eql(u8, m, "ro")) return error.InvalidBind;
        for ([_][]const u8{ source, target }) |p| if (!std.fs.path.isAbsolute(p)) return error.InvalidBind;
        var parts = std.mem.tokenizeScalar(u8, target, '/');
        if (parts.peek() == null) return error.InvalidBind;
        while (parts.next()) |p| if (std.mem.eql(u8, p, "..") or std.mem.eql(u8, p, ".")) return error.InvalidBind;
        return .{
            .source = try arena.dupeSentinel(u8, source, 0),
            .target = try arena.dupeSentinel(u8, target, 0),
            .readonly = mode != null,
        };
    }
};

pub const View = struct {
    profile: *const Profile,
    binds: []const Bind,
    home: ?[]const u8,
    /// Whether /dev/zero is there: shared mappings of it are memory that RLIMIT_DATA doesn't count.
    zero: bool,
    /// The most that the program can write to /tmp, /var/tmp and /dev/shm together.
    scratch_mb: u32,
};

const AT_FDCWD = linux.AT.FDCWD;
const AT_EMPTY_PATH = 0x1000;
const AT_RECURSIVE = 0x8000;
const OPEN_TREE_CLONE = 1;
const OPEN_TREE_CLOEXEC = 0o2000000;
const MOVE_MOUNT_F_EMPTY_PATH = 4;

const RDONLY = 1;
const NOSUID = 2;
const NODEV = 4;

const MS_REC = 16384;
const MS_PRIVATE = 1 << 18;
const MNT_DETACH = 2;

fn at(dir: i32) usize {
    return @bitCast(@as(isize, dir));
}

fn setAttr(dir: i32, path: [*:0]const u8, flags: usize, set: u64) !void {
    const attr: extern struct { set: u64, clr: u64 = 0, propagation: u64 = 0, userns: u64 = 0 } = .{ .set = set };
    _ = try check(linux.syscall5(.mount_setattr, at(dir), @intFromPtr(path), flags, @intFromPtr(&attr), @sizeOf(@TypeOf(attr))), "mount_setattr");
}

fn cloneTree(path: [*:0]const u8) usize {
    return linux.syscall3(.open_tree, at(AT_FDCWD), @intFromPtr(path), OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | AT_RECURSIVE);
}

/// A detached copy of what is mounted at `path` and below it.
fn tree(path: [:0]const u8, attr: u64) !i32 {
    const f = try s.fd(cloneTree(path), path);
    if (attr != 0) try setAttr(f, "", AT_EMPTY_PATH | AT_RECURSIVE, attr);
    return f;
}

/// The same, or null for a path that doesn't exist.
fn treeIfThere(path: [:0]const u8, attr: u64) !?i32 {
    const rc = cloneTree(path);
    switch (linux.errno(rc)) {
        .NOENT, .NOTDIR => return null,
        // Hidden from this user already: nothing that the program could open either.
        .ACCES => return null,
        else => _ = try check(rc, path),
    }
    const f: i32 = @intCast(rc);
    if (attr != 0) try setAttr(f, "", AT_EMPTY_PATH | AT_RECURSIVE, attr);
    return f;
}

fn attach(f: i32, path: [:0]const u8) !void {
    _ = try check(linux.syscall5(.move_mount, at(f), @intFromPtr(""), at(AT_FDCWD), @intFromPtr(path.ptr), MOVE_MOUNT_F_EMPTY_PATH), path);
    _ = linux.close(f);
}

fn mountFs(kind: [*:0]const u8, path: [*:0]const u8, flags: u32, data: ?[*:0]const u8) !void {
    _ = try check(linux.mount(kind, path, kind, flags, @intFromPtr(data)), std.mem.span(path));
}

fn mkdir(path: [*:0]const u8, mode: linux.mode_t) !void {
    const rc = linux.mkdir(path, mode);
    if (linux.errno(rc) != .EXIST) _ = try check(rc, std.mem.span(path));
}

fn touch(path: [*:0]const u8) !void {
    const f = try s.fd(linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644), std.mem.span(path));
    _ = linux.close(f);
}

const Kind = enum { dir, link, other, none };

fn kindOf(path: [*:0]const u8, follow: bool) !Kind {
    const flags: linux.O = .{ .PATH = true, .NOFOLLOW = !follow, .CLOEXEC = true };
    const rc = linux.open(path, flags, 0);
    switch (linux.errno(rc)) {
        .NOENT, .NOTDIR => return .none,
        else => {},
    }
    const f = try s.fd(rc, std.mem.span(path));
    defer _ = linux.close(f);
    var stx: linux.Statx = undefined;
    _ = try check(linux.statx(f, "", AT_EMPTY_PATH, .{ .TYPE = true }, &stx), std.mem.span(path));
    return switch (stx.mode & linux.S.IFMT) {
        linux.S.IFDIR => .dir,
        linux.S.IFLNK => .link,
        else => .other,
    };
}

/// Makes the place for a mount, with the directories that lead to it. The host's
/// directories are read-only by now, but for those that the caller made writable.
fn place(path: [:0]const u8, kind: Kind) !void {
    if (try kindOf(path, true) != .none) return;
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    for (1..path.len) |i| if (buf[i] == '/') {
        buf[i] = 0;
        try mkdir(buf[0..i :0], 0o755);
        buf[i] = '/';
    };
    if (kind == .dir) try mkdir(path, 0o755) else try touch(path);
}

const Entry = struct { path: [:0]const u8, kind: Kind, tree: i32 = -1, link: [:0]const u8 = "" };

/// What the host's root holds, but for what the program gets of its own.
fn hostRoot(arena: std.mem.Allocator) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    const dir = try s.fd(linux.open("/", .{ .DIRECTORY = true, .CLOEXEC = true }, 0), "/");
    defer _ = linux.close(dir);
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = try check(linux.getdents64(dir, &buf, buf.len), "/");
        if (n == 0) break;
        var i: usize = 0;
        while (i < n) {
            const len = std.mem.readInt(u16, buf[i + 16 ..][0..2], .native);
            const name = std.mem.sliceTo(buf[i + 19 .. i + len], 0);
            i += len;
            const own = [_][]const u8{ ".", "..", "dev", "proc", "run", "tmp" };
            if (for (own) |o| {
                if (std.mem.eql(u8, o, name)) break true;
            } else false) continue;
            const path = try std.mem.concatWithSentinel(arena, u8, &.{ "/", name }, 0);
            const kind = try kindOf(path, false);
            switch (kind) {
                .none => {},
                .link => {
                    const target = try arena.alloc(u8, std.fs.max_path_bytes);
                    const got = try check(linux.readlinkat(AT_FDCWD, path, target.ptr, target.len), path);
                    try out.append(arena, .{ .path = path, .kind = .link, .link = try arena.dupeSentinel(u8, target[0..got], 0) });
                },
                .dir, .other => if (try treeIfThere(path, RDONLY | NOSUID | NODEV)) |t| {
                    try out.append(arena, .{ .path = path, .kind = kind, .tree = t });
                },
            }
        }
    }
    return out.items;
}

const Mount = struct { tree: i32, target: [:0]const u8, kind: Kind };

const stage = "/tmp";
const root = "/tmp/root";
const scratch = [_]struct { from: [:0]const u8, to: [:0]const u8 }{
    .{ .from = "/tmp/tmp", .to = "/tmp" },
    .{ .from = "/tmp/vartmp", .to = "/var/tmp" },
    .{ .from = "/tmp/shm", .to = "/dev/shm" },
};

/// In new mount and process namespaces: gives the caller its root. `cwd` is kept if it is there.
pub fn enter(arena: std.mem.Allocator, v: *const View) !void {
    const fs = &v.profile.filesystem;
    var cwd_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const cwd_len = linux.getcwd(&cwd_buf, cwd_buf.len);
    const cwd: [:0]const u8 = if (linux.errno(cwd_len) == .SUCCESS and cwd_buf[0] == '/') std.mem.sliceTo(&cwd_buf, 0) else "/";

    _ = try check(linux.mount(null, "/", null, MS_REC | MS_PRIVATE, 0), "making the mounts private");

    // All of the host that the program gets is copied before anything covers it.
    const entries = try hostRoot(arena);
    var mounts: std.ArrayList(Mount) = .empty;
    for (fs.writable_paths) |p| {
        const path = try arena.dupeSentinel(u8, p, 0);
        const t = try treeIfThere(path, NOSUID | NODEV) orelse continue;
        try mounts.append(arena, .{ .tree = t, .target = path, .kind = try kindOf(path, true) });
    }
    for (v.binds) |b| {
        const attr: u64 = if (b.readonly) RDONLY else 0;
        try mounts.append(arena, .{ .tree = try tree(b.source, attr | NOSUID | NODEV), .target = b.target, .kind = try kindOf(b.source, true) });
    }
    const resolve = "/run/systemd/resolve";
    if (v.profile.namespaces.network == .host) if (try treeIfThere(resolve, RDONLY | NOSUID | NODEV)) |t| {
        try mounts.insert(arena, 0, .{ .tree = t, .target = resolve, .kind = .dir });
    };
    var nodes: std.ArrayList(Mount) = .empty;
    for ([_][:0]const u8{ "/dev/null", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty", "/dev/zero" }) |p| {
        if (!v.zero and std.mem.eql(u8, p, "/dev/zero")) continue;
        try nodes.append(arena, .{ .tree = try tree(p, NOSUID), .target = p, .kind = .other });
    }

    const size = try std.fmt.allocPrintSentinel(arena, "mode=755,size={d}m,nr_inodes={d}", .{ v.scratch_mb, @min(@as(u64, v.scratch_mb) * 256, 1 << 30) }, 0);
    try mountFs("tmpfs", stage, NOSUID | NODEV, size);
    for (scratch) |x| {
        try mkdir(x.from, 0o777);
        _ = try check(linux.chmod(x.from, 0o1777), x.from);
    }
    var own: [scratch.len]i32 = undefined;
    for (scratch, &own) |x, *t| t.* = try tree(x.from, 0);

    try mkdir(root, 0o755);
    try mountFs("tmpfs", root, NOSUID | NODEV, "mode=755,size=1m,nr_inodes=4096");
    for (entries) |e| {
        const to = try std.mem.concatWithSentinel(arena, u8, &.{ root, e.path }, 0);
        switch (e.kind) {
            .link => _ = try check(linux.symlinkat(e.link, AT_FDCWD, to), to),
            .dir => {
                try mkdir(to, 0o755);
                try attach(e.tree, to);
            },
            .other => {
                try touch(to);
                try attach(e.tree, to);
            },
            .none => unreachable,
        }
    }
    for ([_][*:0]const u8{ root ++ "/dev", root ++ "/proc", root ++ "/run", root ++ "/tmp" }) |p| try mkdir(p, 0o755);
    // Before the host's /proc goes: the kernel wants to see a whole one in a user namespace.
    try mountFs("proc", root ++ "/proc", RDONLY | NOSUID | NODEV | 8, null);

    _ = try check(linux.chdir(root), root);
    _ = try check(linux.pivot_root(".", "."), "pivot_root");
    _ = try check(linux.umount2(".", MNT_DETACH), "leaving the host's root");
    _ = try check(linux.chdir("/"), "/");

    // Nothing below here names the host's files but by the copies made above.
    for (nodes.items) |m| {
        try touch(m.target);
        try attach(m.tree, m.target);
    }
    try mkdir("/dev/shm", 0o755);
    for ([_][2][*:0]const u8{ .{ "/proc/self/fd", "/dev/fd" }, .{ "/proc/self/fd/0", "/dev/stdin" }, .{ "/proc/self/fd/1", "/dev/stdout" }, .{ "/proc/self/fd/2", "/dev/stderr" } }) |l| {
        _ = try check(linux.symlinkat(l[0], AT_FDCWD, l[1]), std.mem.span(l[1]));
    }
    for (scratch, own) |x, t| {
        if (try kindOf(x.to, true) == .none) {
            _ = linux.close(t);
            continue;
        }
        try attach(t, x.to);
    }
    for (mounts.items) |m| {
        try place(m.target, m.kind);
        try attach(m.tree, m.target);
    }
    for (fs.hidden_paths) |p| {
        const path = if (std.mem.startsWith(u8, p, "~/"))
            try std.mem.concatWithSentinel(arena, u8, &.{ v.home orelse return error.HomeUnknown, p[1..] }, 0)
        else
            try arena.dupeSentinel(u8, p, 0);
        const rc = linux.open(path, .{ .PATH = true, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .NOENT, .NOTDIR, .ACCES => continue,
            else => _ = linux.close(try s.fd(rc, path)),
        }
        if (try kindOf(path, true) == .dir)
            try mountFs("tmpfs", path, RDONLY | NOSUID | NODEV, "mode=000,size=4k,nr_inodes=1")
        else
            try attach(try tree("/dev/null", RDONLY | NOSUID), path);
    }
    // The directories of the root itself, not what is mounted in them.
    try setAttr(AT_FDCWD, "/", 0, RDONLY | NOSUID | NODEV);

    if (linux.errno(linux.chdir(cwd)) != .SUCCESS) _ = try check(linux.chdir("/"), "/");
}

test "binds: read-only is spelt in one way, and paths are absolute and plain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rw = try Bind.parse(a, "/a:/b");
    try std.testing.expect(!rw.readonly);
    try std.testing.expectEqualStrings("/a", rw.source);
    try std.testing.expectEqualStrings("/b", rw.target);
    try std.testing.expect((try Bind.parse(a, "/a:/b:ro")).readonly);
    for ([_][]const u8{ "", "/a", "/a:", ":/b", "a:/b", "/a:b", "/a:/b:RO", "/a:/b:rw", "/a:/b:", "/a:/b:ro:", "/a:/b:ro,x", "/a:/", "/a:/b/../c", "/a:/./b" }) |x| {
        try std.testing.expectError(error.InvalidBind, Bind.parse(a, x));
    }
}
