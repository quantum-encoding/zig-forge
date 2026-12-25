//! Files that only root can change: neither they, nor any folder or link on the way to them,
//! may be written to by anybody else. What is true of such a path when it is looked at stays
//! true, as far as ordinary users go.

const std = @import("std");
const os = @import("os.zig");
const isPlainPath = @import("rules.zig").isPlainPath;

pub const max_path = 4096;

pub const Error = error{
    /// It does not exist.
    Missing,
    /// Somebody other than root could change it.
    NotRoots,
    /// It is of the wrong kind, or in a form that is not supported.
    Unusable,
    TooLong,
    /// `os.last` says why.
    Failed,
};

/// What tells one state of a file from another.
pub const Id = struct { dev: u64, ino: u64, size: u64, changed: [2]i64 };

fn idOf(s: os.Stat) Id {
    return .{ .dev = @as(u64, s.dev_major) << 32 | s.dev_minor, .ino = s.ino, .size = s.size, .changed = .{ s.ctime.sec, s.ctime.nsec } };
}

pub const Path = struct {
    buf: [max_path]u8 = undefined,
    len: usize = 0,

    pub fn slice(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }

    fn add(p: *Path, name: []const u8) Error!void {
        if (p.len + 1 + name.len >= p.buf.len) return error.TooLong;
        p.buf[p.len] = '/';
        @memcpy(p.buf[p.len + 1 ..][0..name.len], name);
        p.len += 1 + name.len;
    }

    pub fn z(p: *Path) [*:0]const u8 {
        p.buf[p.len] = 0;
        return p.buf[0..p.len :0];
    }
};

fn stat(path: [*:0]const u8) Error!os.Stat {
    return os.lstat(path) catch switch (os.last) {
        .NOENT, .NOTDIR => error.Missing,
        else => error.Failed,
    };
}

/// Follow `path` from the root folder, link by link, checking every step. `real` gets the path
/// without links.
pub fn walk(path: []const u8, real: *Path) Error!os.Stat {
    if (path.len == 0 or path[0] != '/') return error.Unusable;
    var s = try stat("/");
    if (!s.isRoots()) return error.NotRoots;
    real.len = 0;
    // What is left to follow, at the end of its buffer, so that a link's text goes before it.
    var rest: [max_path]u8 = undefined;
    if (path.len > rest.len) return error.TooLong;
    var at = rest.len - path.len;
    @memcpy(rest[at..], path);
    var links: usize = 0;
    while (at < rest.len) {
        const end = std.mem.indexOfScalarPos(u8, &rest, at, '/') orelse rest.len;
        const name = rest[at..end];
        at = @min(end + 1, rest.len);
        if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
        if (!s.isDir()) return error.Missing;
        if (std.mem.eql(u8, name, "..")) {
            real.len = std.mem.lastIndexOfScalar(u8, real.slice(), '/') orelse 0;
            s = try stat(if (real.len == 0) "/" else real.z());
            continue;
        }
        const before = real.len;
        try real.add(name);
        const next = try stat(real.z());
        if (!next.isLink()) {
            if (!next.isRoots()) return error.NotRoots;
            s = next;
            continue;
        }
        // A link's own mode says nothing; the folder it is in was checked.
        if (next.uid != 0) return error.NotRoots;
        links += 1;
        if (links > 40) return error.Unusable;
        var to: [max_path]u8 = undefined;
        const t = os.readlink(real.z(), &to) catch return error.Failed;
        if (t.len == 0 or t.len == to.len) return error.Unusable;
        if (t.len + 1 > at) return error.TooLong;
        at -= 1;
        rest[at] = '/';
        at -= t.len;
        @memcpy(rest[at..][0..t.len], t);
        real.len = if (t[0] == '/') 0 else before;
        s = try stat(if (real.len == 0) "/" else real.z());
    }
    return s;
}

/// Open the file at the end of a walk, and make sure it is the one that was looked at.
fn openChecked(real: *Path, s: os.Stat) Error!os.fd_t {
    if (!s.isFile()) return error.Unusable;
    const fd = os.openAt(os.cwd, real.z(), os.O.RDONLY | os.O.NOFOLLOW | os.O.NONBLOCK | os.O.NOCTTY, 0) catch return error.Failed;
    errdefer os.close(fd);
    const now = os.fstat(fd) catch return error.Failed;
    if (!now.isFile() or !now.isRoots() or !std.meta.eql(idOf(now), idOf(s))) return error.Unusable;
    return fd;
}

/// All of a file that only root can change.
pub fn readRoots(path: []const u8, buf: []u8) Error![]u8 {
    var real: Path = .{};
    const s = try walk(path, &real);
    const fd = try openChecked(&real, s);
    defer os.close(fd);
    return readAll(fd, buf);
}

pub fn readAll(fd: os.fd_t, buf: []u8) Error![]u8 {
    var n: usize = 0;
    while (true) {
        if (n == buf.len) return error.TooLong;
        const got = os.read(fd, buf[n..]) catch return error.Failed;
        if (got == 0) return buf[0..n];
        n += got;
    }
}

pub const Program = struct { file: Id, interpreter: ?Id = null };

/// A program that only root can change. For a script that goes for its interpreter too, which
/// must be a binary, and not `env`, which would go looking for another one.
pub fn program(path: []const u8) Error!Program {
    var real: Path = .{};
    const s = try walk(path, &real);
    if (!s.isFile() or s.mode & 0o111 == 0) return error.Unusable;
    var head: [256]u8 = undefined;
    const h = try start(&real, s, &head);
    if (isElf(h)) return .{ .file = idOf(s) };
    const line = scriptLine(h) orelse return error.Unusable;
    if (!isPlainPath(line) or std.mem.eql(u8, line[std.mem.lastIndexOfScalar(u8, line, '/').? + 1 ..], "env")) return error.Unusable;
    const i = try walk(line, &real);
    if (!i.isFile() or i.mode & 0o111 == 0 or !isElf(try start(&real, i, &head))) return error.Unusable;
    return .{ .file = idOf(s), .interpreter = idOf(i) };
}

fn start(real: *Path, s: os.Stat, buf: []u8) Error![]u8 {
    const fd = try openChecked(real, s);
    defer os.close(fd);
    return buf[0 .. os.read(fd, buf) catch return error.Failed];
}

fn isElf(h: []const u8) bool {
    return std.mem.startsWith(u8, h, "\x7fELF");
}

/// The interpreter a script's first line names. The line must end within the bytes the kernel
/// looks at.
pub fn scriptLine(h: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, h, "#!")) return null;
    const end = std.mem.indexOfScalar(u8, h, '\n') orelse return null;
    if (std.mem.indexOfScalar(u8, h[0..end], 0) != null) return null;
    var it = std.mem.tokenizeAny(u8, h[2..end], " \t");
    return it.next();
}

test scriptLine {
    const eq = std.testing.expectEqualStrings;
    try eq("/bin/sh", scriptLine("#!/bin/sh\necho").?);
    try eq("/bin/sh", scriptLine("#! \t/bin/sh -e\n").?);
    try eq("/bin/sh\r", scriptLine("#!/bin/sh\r\n").?);
    for ([_][]const u8{ "", "#!", "#!/bin/sh", "#!\n", "#! \n", "echo\n", " #!/bin/sh\n", "#!/bin/\x00sh\n" }) |h|
        try std.testing.expect(scriptLine(h) == null);
}
