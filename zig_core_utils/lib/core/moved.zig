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
    /// It holds the attributes of the file beside it, which went with that file.
    companion: bool = false,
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
        if (i.companion) return if (unchanged(i.st, st)) .copied else .changed;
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
    const aside = std.fmt.bufPrint(&b, "{s}.{s}-old-{x}", .{ folder, core.name, std.mem.readInt(u64, &r, .little) }) catch return error.ENAMETOOLONG;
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

/// Where a file system has no place for extended attributes, macOS keeps those of
/// "f", with its resource fork, in a file "._f" beside it, and shows them as f's own.
pub fn companionOf(name: []const u8) ?[]const u8 {
    if (sys.is_linux or name.len < 3 or !std.mem.startsWith(u8, name, "._")) return null;
    return name[2..];
}

/// Whether all that is in `path` shows as attributes of the file `owner` it belongs
/// to, and so travels with that. macOS hides what it does not understand, and others
/// may write such files too; those are files like any other.
pub fn holdsAttributes(path: []const u8, owner: []const u8) bool {
    const fd = sys.open(path, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return false;
    if (!st.isReg() or st.size > 64 << 20) return false;
    const b = std.heap.page_allocator.alloc(u8, @intCast(st.size)) catch return false;
    defer std.heap.page_allocator.free(b);
    if ((sys.readFull(fd, b) catch return false) != b.len) return false;
    const f = sys.open(owner, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(f);
    var list: [65536]u8 = undefined;
    const names = sys.listAttrs(f, &list) catch return false;
    return allShown(b, names, struct {
        file: sys.fd_t,
        fn size(x: @This(), name: [*:0]const u8) ?usize {
            return sys.attrSize(x.file, name) catch null;
        }
    }{ .file = f });
}

/// `b` is an AppleDouble file: entries for Finder information, with the attributes
/// behind it, and for a resource fork. `names` are those shown, each ending in a zero.
fn allShown(b: []const u8, names: []const u8, shown: anytype) bool {
    const S = struct {
        fn int(comptime T: type, x: []const u8, at: usize) ?T {
            if (at > x.len or x.len - at < @sizeOf(T)) return null;
            return std.mem.readInt(T, x[at..][0..@sizeOf(T)], .big);
        }
        fn has(all: []const u8, name: []const u8) bool {
            var it = std.mem.splitScalar(u8, all, 0);
            while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
            return false;
        }
    };
    if (S.int(u32, b, 0) != 0x00051607 or S.int(u32, b, 4) != 0x00020000) return false;
    const n = S.int(u16, b, 24) orelse return false;
    for (0..n) |i| {
        const e = 26 + 12 * i;
        const id = S.int(u32, b, e) orelse return false;
        const at = S.int(u32, b, e + 4) orelse return false;
        const len = S.int(u32, b, e + 8) orelse return false;
        if (at > b.len or b.len - at < len) return false;
        const data = b[at..][0..len];
        switch (id) {
            2 => {
                // macOS puts a fork that says it is blank where there is none.
                const blank = len == 0 or (len == 286 and std.mem.startsWith(u8, data[16..], "This resource fork intentionally left blank"));
                if (!blank and shown.size("com.apple.ResourceFork") != len) return false;
            },
            9 => {
                if (len < 32) return false;
                if (!std.mem.allEqual(u8, data[0..32], 0) and !S.has(names, "com.apple.FinderInfo")) return false;
                if (len == 32) continue;
                // Two bytes of padding, then the list of attributes.
                if (S.int(u32, data, 34) != 0x41545452) return false;
                const count = S.int(u16, data, 68) orelse return false;
                var p: usize = 70;
                for (0..count) |_| {
                    const size = S.int(u32, data, p + 4) orelse return false;
                    const l = S.int(u8, data, p + 10) orelse return false;
                    if (l < 2 or data.len - (p + 11) < l) return false;
                    const name = data[p + 11 ..][0 .. l - 1];
                    if (data[p + 11 + l - 1] != 0 or !S.has(names, name)) return false;
                    if (shown.size(@ptrCast(name.ptr)) != size) return false;
                    p = std.mem.alignForward(usize, p + 11 + l + at, 4) - at;
                }
            },
            else => return false,
        }
    }
    return true;
}

test "a ._ file travels with its file only if that shows all it holds" {
    const Shown = struct {
        sizes: []const struct { []const u8, usize },
        fn size(x: @This(), name: [*:0]const u8) ?usize {
            for (x.sizes) |s| if (std.mem.eql(u8, s[0], std.mem.span(name))) return s[1];
            return null;
        }
    };
    // As macOS writes it: entry 9 at 50, entry 2 behind it, one attribute of 5 bytes.
    var b: [400]u8 = @splat(0);
    const w = struct {
        fn put(x: []u8, at: usize, v: anytype) void {
            std.mem.writeInt(@TypeOf(v), x[at..][0..@sizeOf(@TypeOf(v))], v, .big);
        }
    }.put;
    w(&b, 0, @as(u32, 0x00051607));
    w(&b, 4, @as(u32, 0x00020000));
    w(&b, 24, @as(u16, 2));
    for ([_]u32{ 9, 50, 330, 2, 380, 0 }, 0..) |v, i| w(&b, 26 + 4 * i, v);
    @memcpy(b[84..88], "ATTR");
    w(&b, 118, @as(u16, 1));
    w(&b, 124, @as(u32, 5));
    w(&b, 130, @as(u8, 9));
    @memcpy(b[131..139], "user.tag");
    const all: Shown = .{ .sizes = &.{.{ "user.tag", 5 }} };
    try std.testing.expect(allShown(&b, "user.tag\x00", all));
    try std.testing.expect(!allShown(&b, "", all));
    try std.testing.expect(!allShown(&b, "user.tag\x00", Shown{ .sizes = &.{.{ "user.tag", 4 }} }));
    // Finder information, then a fork, that nobody is told of.
    b[50] = 'T';
    try std.testing.expect(!allShown(&b, "user.tag\x00", all));
    b[50] = 0;
    w(&b, 46, @as(u32, 7));
    try std.testing.expect(!allShown(&b, "user.tag\x00", all));
    w(&b, 46, @as(u32, 0));
    // An unknown entry, a cut file, and something else.
    w(&b, 38, @as(u32, 5));
    try std.testing.expect(!allShown(&b, "user.tag\x00", all));
    try std.testing.expect(!allShown(b[0..100], "user.tag\x00", all));
    try std.testing.expect(!allShown("text", "", all));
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
