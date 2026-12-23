//! What a move between file systems has copied, so that only that is removed.
//!
//! The original of a file may be edited, replaced or joined by others while the rest
//! is still being copied. Each name is therefore looked at again just before it goes.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const Stat = sys.Stat;

pub const Id = struct { dev: u64, ino: u64 };
pub fn idOf(s: Stat) Id {
    return .{ .dev = s.dev(), .ino = s.ino };
}

/// `st` is how the original was when it was last found equal to `dst`.
pub const Item = struct {
    st: Stat,
    dst: []const u8,
    /// It had changed so shortly before that one more change could carry the same
    /// time: clocks of file systems tick every few milliseconds, FAT's every 2 seconds.
    recent: bool = false,
};

pub const Moved = struct {
    items: std.StringHashMapUnmanaged(Item) = .empty,
    /// Files that lost one of several names here, which changes their status time.
    touched: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Files whose last name went. Their numbers may come back for others.
    gone: std.ArrayListUnmanaged(Id) = .empty,
    /// Whether the originals are on a file system that numbers files afresh.
    renumbers: ?bool = null,

    pub const Finding = enum { copied, new, changed };

    pub fn put(m: *Moved, path: []const u8, i: Item) void {
        var x = i;
        x.recent = i.st.ctime.sec >= sys.now(.real).sec - 3;
        m.items.put(core.arena, path, x) catch core.oom();
    }

    /// Whether `name` in `dir`, called `path` in the move, is still what was copied.
    pub fn check(m: *Moved, dir: sys.fd_t, name: []const u8, path: []const u8, st: Stat) Finding {
        const i = m.items.get(path) orelse return .new;
        if (st.kind() != i.st.kind()) return .changed;
        // What is inside a directory is checked by itself. Another number means that it
        // was replaced, or is the copy; another device, that something is mounted there.
        if (st.isDir()) return if (st.same(i.st) or (st.dev() == i.st.dev() and m.renumbered(path))) .copied else .changed;
        if (st.same(i.st)) {
            const quiet = st.ctime.order(i.st.ctime) == .eq or m.touched.contains(idOf(st));
            if (!quiet or !unchanged(i.st, st)) return .changed;
            return if (!i.recent or alike(dir, name, st, i.dst)) .copied else .changed;
        }
        // FAT gives a file a new number when it is looked up again. Elsewhere this is
        // another file. It can be the copy itself, with the original's contents, if
        // both names lead to one place, as through an overlay.
        return if (m.renumbered(path) and unchanged(i.st, st) and alike(dir, name, st, i.dst)) .copied else .changed;
    }

    /// Whether files where `path` is may get new numbers while nothing happens to them.
    pub fn renumbered(m: *Moved, path: []const u8) bool {
        if (m.renumbers == null) m.renumbers = renumbersAt(path);
        return m.renumbers.?;
    }

    pub fn removed(m: *Moved, st: Stat) void {
        if (st.isDir() or st.nlink <= 1)
            m.gone.append(core.arena, idOf(st)) catch core.oom()
        else
            m.touched.put(core.arena, idOf(st), {}) catch core.oom();
    }
};

fn renumbersAt(path: []const u8) bool {
    const t = std.mem.trimEnd(u8, path, "/");
    const k = std.mem.lastIndexOfScalar(u8, t, '/');
    const i = sys.fsInfo(if (k) |x| t[0 .. x + 1] else ".") catch return false;
    if (sys.is_linux) return i.type == 0x4d44 or i.type == 0x2011bab0;
    const name = std.mem.sliceTo(&i.type_name, 0);
    return std.mem.eql(u8, name, "msdos") or std.mem.eql(u8, name, "exfat");
}

/// Remove `name`, which `check` has just found to be what was copied. Between a look
/// and a removal others may put a new file there, so it first gets a name nobody
/// knows and is looked at again. False when it was not the same file and stays.
pub fn takeAway(dir: sys.fd_t, name: []const u8, st: Stat) sys.Error!bool {
    var r: [8]u8 = undefined;
    try sys.random(&r);
    // In the same directory, as `name` can be a path.
    const folder = name[0..if (std.mem.lastIndexOfScalar(u8, name, '/')) |k| k + 1 else 0];
    var b: [4096]u8 = undefined;
    const aside = std.fmt.bufPrint(&b, "{s}.zmv-old-{x}", .{ folder, std.mem.readInt(u64, &r, .little) }) catch return error.ENAMETOOLONG;
    try sys.renameAt(dir, name, dir, aside, .replace);
    const same = if (sys.statAt(dir, aside, .nofollow)) |now| now.same(st) and unchanged(now, st) else |_| false;
    const e: ?sys.Error = if (same) (if (sys.unlinkAt(dir, aside)) |_| return true else |x| x) else null;
    putBack(dir, aside, name) catch |x| {
        core.fail(x, "cannot give {f} its name {f} back", .{ core.qa(aside), core.qa(name) });
        return false;
    };
    return if (e) |x| x else false;
}

/// Rename without replacing anything, as far as the file system can.
fn putBack(dir: sys.fd_t, from: []const u8, to: []const u8) sys.Error!void {
    sys.renameAt(dir, from, dir, to, .noreplace) catch |e| {
        if (e != error.ENOSYS and e != error.EINVAL) return e;
        if (sys.statAt(dir, to, .nofollow)) |_| return error.EEXIST else |x| if (x != error.ENOENT) return x;
        return sys.renameAt(dir, from, dir, to, .replace);
    };
}

/// Whether two looks at a file agree on everything that a change would show in,
/// except its status time and its number.
pub fn unchanged(a: Stat, b: Stat) bool {
    return a.mode == b.mode and a.uid == b.uid and a.gid == b.gid and a.size == b.size and
        a.mtime.order(b.mtime) == .eq and a.rdev_major == b.rdev_major and a.rdev_minor == b.rdev_minor;
}

fn alike(dir: sys.fd_t, name: []const u8, st: Stat, dst: []const u8) bool {
    if (st.isLink()) {
        var x: [4096]u8 = undefined;
        var y: [4096]u8 = undefined;
        const a = sys.readlinkAt(dir, name, &x) catch return false;
        const b = sys.readlinkAt(sys.cwd, dst, &y) catch return false;
        return std.mem.eql(u8, a, b);
    }
    if (!st.isReg()) return true;
    const a = sys.openAt(dir, name, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(a);
    const now = sys.fstat(a) catch return false;
    if (!now.same(st)) return false;
    const b = sys.open(dst, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(b);
    return sameContents(a, b) catch false;
}

var left: [131072]u8 align(4096) = undefined;
var right: [131072]u8 align(4096) = undefined;

/// Compare two files from where their handles stand to the end.
pub fn sameContents(a: sys.fd_t, b: sys.fd_t) sys.Error!bool {
    while (true) {
        if (interrupted()) return error.EINTR;
        const n = try sys.readFull(a, &left);
        const m = try sys.readFull(b, &right);
        if (!std.mem.eql(u8, left[0..n], right[0..m])) return false;
        if (n == 0) return true;
    }
}

// ── Interruption ────────────────────────────────────────────────────────────

var signal: u32 = 0;
/// Hangup, interrupt and termination, numbered alike everywhere.
const signals = [_]u32{ 1, 2, 15 };

fn note(sig: c_int) callconv(.c) void {
    @atomicStore(u32, &signal, @intCast(sig), .seq_cst);
}

/// Note signals that would end the program, so that a half made copy can go first.
pub fn holdSignals() void {
    for (signals) |s| if (!sys.isIgnored(s)) sys.onSignal(s, .{ .call = note }) catch {};
}

pub fn interrupted() bool {
    return @atomicLoad(u32, &signal, .seq_cst) != 0;
}

/// Let signals act again, and act on one that came in the meantime.
pub fn releaseSignals() void {
    for (signals) |s| if (!sys.isIgnored(s)) sys.onSignal(s, .default) catch {};
    const s = @atomicLoad(u32, &signal, .seq_cst);
    if (s == 0) return;
    core.out.flush();
    sys.kill(sys.getpid(), s) catch {};
    core.exit(@intCast(128 + s));
}

test "a move removes only what it copied" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const top = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-moved-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    const src = core.join(top, "src");
    const dst = core.join(top, "dst");
    try sys.mkdirAt(sys.cwd, top, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(top);
    }
    const S = struct {
        fn write(dir: []const u8, name: []const u8, text: []const u8) !void {
            const fd = try sys.open(core.join(dir, name), .{ .mode = .w, .create = true, .trunc = true });
            defer sys.close(fd);
            try sys.writeAll(fd, text);
        }
    };
    var m: Moved = .{};
    for ([_][]const u8{ src, dst }) |d| {
        try sys.mkdirAt(sys.cwd, d, 0o700);
        for ([_][]const u8{ "same", "edited", "replaced", "renumbered", "one" }) |n| try S.write(d, n, "old");
        try sys.linkAt(sys.cwd, core.join(d, "one"), sys.cwd, core.join(d, "two"), .nofollow);
    }
    m.put(src, .{ .st = try sys.lstat(src), .dst = dst });
    for ([_][]const u8{ "same", "edited", "replaced", "renumbered", "one", "two" }) |n|
        m.put(core.join(src, n), .{ .st = try sys.lstat(core.join(src, n)), .dst = core.join(dst, n) });
    // As FAT does, another number for the same file; and a real replacement that has
    // the length and the time of the one it replaces.
    m.items.getPtr(core.join(src, "renumbered")).?.st.ino += 1 << 40;
    const old = try sys.lstat(core.join(src, "replaced"));
    try S.write(src, "r", "new");
    try sys.utimensAt(sys.cwd, core.join(src, "r"), .{ .at = old.atime }, .{ .at = old.mtime }, .nofollow);
    try sys.renameAt(sys.cwd, core.join(src, "r"), sys.cwd, core.join(src, "replaced"), .replace);
    const was = try sys.lstat(core.join(src, "edited"));
    try S.write(src, "edited", "new");
    try sys.utimensAt(sys.cwd, core.join(src, "edited"), .{ .at = was.atime }, .{ .at = was.mtime }, .nofollow);
    try S.write(src, "third", "new");

    const dir = try sys.openAt(sys.cwd, src, .{ .directory = true });
    defer sys.close(dir);
    // A new number means another file, whatever is in it, except on FAT.
    const st0 = try sys.statAt(dir, "renumbered", .nofollow);
    try std.testing.expectEqual(.changed, m.check(dir, "renumbered", core.join(src, "renumbered"), st0));
    const sub = core.join(src, "sub");
    try sys.mkdirAt(sys.cwd, sub, 0o700);
    const folder = try sys.lstat(sub);
    m.put(sub, .{ .st = folder, .dst = dst });
    try std.testing.expectEqual(.copied, m.check(dir, "sub", sub, folder));
    m.items.getPtr(sub).?.st.ino += 1 << 40;
    try std.testing.expectEqual(.changed, m.check(dir, "sub", sub, folder));
    m.renumbers = true;
    try std.testing.expectEqual(.copied, m.check(dir, "sub", sub, folder));
    try sys.rmdirAt(sys.cwd, sub);
    const want = [_]struct { []const u8, Moved.Finding }{
        .{ "same", .copied },    .{ "renumbered", .copied }, .{ "one", .copied }, .{ "two", .copied },
        .{ "edited", .changed }, .{ "replaced", .changed },  .{ "third", .new },
    };
    for (want) |w| {
        const st = try sys.statAt(dir, w[0], .nofollow);
        try std.testing.expectEqual(w[1], m.check(dir, w[0], core.join(src, w[0]), st));
        if (w[1] != .copied) continue;
        try sys.unlinkAt(dir, w[0]);
        m.removed(st);
    }
    // The number of a file may be used again only when its last name went.
    try std.testing.expectEqual(3, m.gone.items.len);
}

test "a file is set aside in its own directory, and one that is not the same comes back" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const top = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-aside-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, top, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(top);
    }
    const f = core.join(top, "f");
    for ([_][]const u8{ "f", "g" }) |n| sys.close(try sys.open(core.join(top, n), .{ .mode = .w, .create = true }));
    const other = try sys.lstat(core.join(top, "g"));
    try std.testing.expect(!try takeAway(sys.cwd, f, other));
    var d = try sys.Dir.open(sys.cwd, top, .nofollow);
    defer d.deinit();
    while (try d.nextChild()) |e| try std.testing.expectEqual(1, e.name.len);
    try std.testing.expect(try takeAway(sys.cwd, f, try sys.lstat(f)));
    try std.testing.expectError(error.ENOENT, sys.lstat(f));
}
