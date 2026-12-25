//! What a move between file systems has copied, so that only that is removed.
//!
//! The original of a file may be edited, replaced or joined by others while the rest
//! is still being copied. Each name is therefore looked at again just before it goes.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const attrs = @import("attrs.zig");
const Stat = sys.Stat;

pub const Id = struct { dev: u64, ino: u64 };
pub fn idOf(s: Stat) Id {
    return .{ .dev = s.dev(), .ino = s.ino };
}

/// A folder that was there, to notice when its disk is gone: pulled out, or its network
/// lost. What was mounted there then has another device or none.
pub const Place = struct {
    path: []const u8,
    /// The same without links, to find what is left above it.
    real: []const u8,
    dev: u64,

    pub fn of(path: []const u8) ?Place {
        const st = sys.stat(path) catch return null;
        const p = core.dupe(path);
        return .{ .path = p, .real = core.fs.canonical(path, .all, false) catch p, .dev = st.dev() };
    }

    /// A folder that somebody renamed or removed is missing as well, but then the nearest
    /// one above it that still exists is on the same disk.
    pub fn isGone(p: Place) bool {
        var at = p.path;
        var up = p.real;
        while (true) {
            const st = sys.stat(at) catch |e| switch (e) {
                error.ENOENT, error.ENOTDIR => {
                    if (up.len == 0) return true;
                    at = up;
                    const k = std.mem.lastIndexOfScalar(u8, up, '/') orelse 0;
                    up = if (up.len == 1) "" else up[0..@max(k, 1)];
                    continue;
                },
                error.EIO, error.ESTALE, error.ETIMEDOUT => return true,
                else => return says(e),
            };
            return st.dev() != p.dev;
        }
    }

    /// Whether an error means by itself that a disk is gone.
    pub fn says(e: anyerror) bool {
        return e == error.ENXIO or e == error.ENODEV or e == error.ENOTCONN;
    }
};

/// `st` is how the original was when it was last found equal to `dst`.
pub const Item = struct {
    st: Stat,
    dst: []const u8,
    /// It had changed so shortly before that one more change could carry the same
    /// time: clocks of file systems tick every few milliseconds, FAT's every 2 seconds.
    recent: bool = false,
    /// It holds the attributes of the file beside it, which went with that file.
    companion: bool = false,
    /// The original's attributes when they were copied. Times do not always tell: on
    /// exFAT macOS changes another file, and those of a directory, or of a file that
    /// has lost a name here, change anyway.
    mark: ?attrs.Mark = null,
};

pub const Moved = struct {
    items: std.StringHashMapUnmanaged(Item) = .empty,
    /// Files that lost one of several names here, which changes their status time.
    touched: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Files whose last name went. Their numbers may come back for others.
    gone: std.ArrayListUnmanaged(Id) = .empty,
    /// Whether the originals are on a file system that numbers files afresh.
    renumbers: ?bool = null,
    /// Where the originals and the copies are.
    home: ?Place = null,
    to: ?Place = null,
    /// Set once one of these disks went away while originals were removed: its folder, or
    /// "" if it is not known which.
    away: ?[]const u8 = null,
    /// Why `check` could not compare a file with its copy, if that made it `changed`.
    trouble: ?sys.Error = null,

    /// `needed`: it holds the attributes of a file that stayed.
    pub const Finding = enum { copied, new, changed, needed };

    pub fn put(m: *Moved, path: []const u8, i: Item) void {
        var x = i;
        x.recent = i.st.ctime.sec >= sys.now(.real).sec - 3;
        m.items.put(core.arena, path, x) catch core.oom();
    }

    /// Whether `name` in `dir`, called `path` in the move, is still what was copied.
    pub fn check(m: *Moved, dir: sys.fd_t, name: []const u8, path: []const u8, st: Stat) Finding {
        m.trouble = null;
        const i = m.items.get(path) orelse return .new;
        if (st.kind() != i.st.kind()) return .changed;
        // What is inside a directory is checked by itself. Another number means that it
        // was replaced, or is the copy; another device, that something is mounted there.
        if (st.isDir()) return if (st.same(i.st) or (st.dev() == i.st.dev() and m.renumbered(path))) .copied else .changed;
        // It goes by itself with the file it belongs to. Whether that has been changed
        // cannot be seen here: on FAT times are 2 seconds apart.
        if (i.companion) {
            if (companionOf(name)) |of| if (!isGone(dir, of)) return .needed;
            return if (!i.recent and unchanged(i.st, st)) .copied else .changed;
        }
        if (st.same(i.st)) {
            const quiet = st.ctime.order(i.st.ctime) == .eq or m.touched.contains(idOf(st));
            if (!quiet or !unchanged(i.st, st)) return .changed;
            return if (!i.recent or m.matches(dir, name, st, i.dst)) .copied else .changed;
        }
        // FAT gives a file a new number when it is looked up again. Elsewhere this is
        // another file. It can be the copy itself, with the original's contents, if
        // both names lead to one place, as through an overlay.
        return if (m.renumbered(path) and unchanged(i.st, st) and m.matches(dir, name, st, i.dst)) .copied else .changed;
    }

    fn matches(m: *Moved, dir: sys.fd_t, name: []const u8, st: Stat, dst: []const u8) bool {
        return alike(dir, name, st, dst) catch |e| {
            m.trouble = e;
            return false;
        };
    }

    /// Whether files where `path` is may get new numbers while nothing happens to them.
    pub fn renumbered(m: *Moved, path: []const u8) bool {
        if (m.renumbers == null) m.renumbers = renumbersAt(path);
        return m.renumbers.?;
    }

    const Owner = union(enum) { none, changed, item: *Item };

    /// For "._f" that is about to go as a file of its own, although it also has attributes
    /// that f shows: f, which loses them with it. `changed` if f has others by now than
    /// were copied; then neither may go.
    pub fn ownerOf(m: *Moved, dir: sys.fd_t, name: []const u8, path: []const u8) sys.Error!Owner {
        const of = companionOf(name) orelse return .none;
        if (isGone(dir, of) or try besideOther(dir, of) == null) return .none;
        const folder = path[0..if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| k + 1 else 0];
        const item = m.items.getPtr(std.mem.concat(core.arena, u8, &.{ folder, of }) catch core.oom()) orelse return .none;
        const want = item.mark orelse return .none;
        const fd = try sys.openAt(dir, of, .{ .nofollow = true, .nonblock = true });
        defer sys.close(fd);
        return if (std.mem.eql(u8, &want, &try attrs.mark(fd))) .{ .item = item } else .changed;
    }

    pub fn removed(m: *Moved, st: Stat) void {
        if (st.isDir() or st.nlink <= 1)
            m.gone.append(core.arena, idOf(st)) catch core.oom()
        else
            m.touched.put(core.arena, idOf(st), {}) catch core.oom();
    }
};

/// Whether macOS keeps the attributes of files where `path` is in others beside them.
pub fn besideFiles(path: []const u8) bool {
    return !sys.is_linux and renumbersAt(path);
}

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
    return take(dir, name, st, null);
}

/// Like `takeAway`, also for an empty directory, and only if the attributes are still
/// those that were copied.
pub fn take(dir: sys.fd_t, name0: []const u8, st: Stat, item: ?Item) sys.Error!bool {
    const name = if (name0.len > 1) std.mem.trimEnd(u8, name0, "/") else name0;
    var r: [8]u8 = undefined;
    try sys.random(&r);
    // In the same directory, as `name` can be a path.
    const folder = name[0..if (std.mem.lastIndexOfScalar(u8, name, '/')) |k| k + 1 else 0];
    var b: [4096]u8 = undefined;
    const aside = std.fmt.bufPrint(&b, "{s}.{s}-old-{x}", .{ folder, core.name, std.mem.readInt(u64, &r, .little) }) catch return error.ENAMETOOLONG;
    if (try besideOther(dir, name)) |other| {
        core.warn("{f} stays, as macOS would delete {f} with it, which is a file of its own", .{ core.qa(name), core.qa(other) });
        return error.EPERM;
    }
    // On FAT and exFAT macOS gives an empty file a new number with every name. A handle
    // from before shows which number it has then.
    const handle: ?sys.fd_t = if (st.isReg() and st.size == 0) sys.openAt(dir, name, .{ .nofollow = true, .nonblock = true }) catch null else null;
    if (handle) |h| {
        const at = sys.fstat(h) catch |x| {
            sys.close(h);
            return x;
        };
        if (!at.same(st) or !unchanged(at, st)) {
            sys.close(h);
            return false;
        }
    }
    sys.renameAt(dir, name, dir, aside, .replace) catch |x| {
        defer if (handle) |h| sys.close(h);
        // macOS lists names with accents on FAT in a form that it finds for everything
        // but a rename. Such a file can only be looked at once more and then removed.
        if (x != error.ENOENT or isGone(dir, name)) return x;
        if (!try isStill(dir, name, if (handle) |h| try sys.fstat(h) else st, st, item)) return false;
        try if (st.isDir()) sys.rmdirAt(dir, name) else sys.unlinkAt(dir, name);
        return true;
    };
    // Closed before the removal: a network may keep a file that is open under another name.
    const known: sys.Error!Stat = if (handle) |h| sys.fstat(h) else st;
    if (handle) |h| sys.close(h);
    const e: ?sys.Error = if (if (known) |k| isStill(dir, aside, k, st, item) else |x| x) |same|
        (if (!same) null else if (if (st.isDir()) sys.rmdirAt(dir, aside) else sys.unlinkAt(dir, aside)) |_| return true else |x| x)
    else |x|
        x;
    putBack(dir, aside, name) catch |x| core.fail(x, "cannot give {f} its name {f} back", .{ core.qa(aside), core.qa(name) });
    return if (e) |x| x else false;
}

/// Whether nothing has this name, which an ENOENT from another call does not prove.
pub fn isGone(dir: sys.fd_t, name: []const u8) bool {
    return if (sys.statAt(dir, name, .nofollow)) |_| false else |e| e == error.ENOENT;
}

/// Whether `name` is the file that `known` has the number of, and as it was at `st`.
fn isStill(dir: sys.fd_t, name: []const u8, known: Stat, st: Stat, item: ?Item) sys.Error!bool {
    const now = try sys.statAt(dir, name, .nofollow);
    if (!now.same(known)) return false;
    if (st.isDir()) {
        if (item) |i| if (now.mode != i.st.mode or now.uid != i.st.uid or now.gid != i.st.gid) return false;
    } else if (!unchanged(now, st)) return false;
    const want = (item orelse return true).mark orelse return true;
    const fd = try sys.openAt(dir, name, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    return std.mem.eql(u8, &want, &try attrs.mark(fd));
}

/// Rename without replacing anything, as far as the file system can.
pub fn putBack(dir: sys.fd_t, from: []const u8, to: []const u8) sys.Error!void {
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
    return holdsAttributesAt(sys.cwd, path, owner);
}

fn holdsAttributesAt(dir: sys.fd_t, path: []const u8, owner: []const u8) bool {
    const fd = sys.openAt(dir, path, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return false;
    if (!st.isReg() or st.size > 64 << 20) return false;
    const b = std.heap.page_allocator.alloc(u8, @intCast(st.size)) catch return false;
    defer std.heap.page_allocator.free(b);
    if ((sys.readFull(fd, b) catch return false) != b.len) return false;
    const f = sys.openAt(dir, owner, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(f);
    var list: [65536]u8 = undefined;
    const names = sys.listAttrs(f, &list) catch return false;
    return allShown(b, names, struct {
        file: sys.fd_t,
        fn has(x: @This(), name: [*:0]const u8, value: []const u8) bool {
            if ((sys.attrSize(x.file, name) catch return false) != value.len) return false;
            if (value.len == 0) return true;
            const v = std.heap.page_allocator.alloc(u8, value.len) catch return false;
            defer std.heap.page_allocator.free(v);
            const n = sys.readAttr(x.file, name, v, 0) catch return false;
            return std.mem.eql(u8, v[0..n], value);
        }
    }{ .file = f });
}

var beside_buf: [4096]u8 = undefined;

/// On FAT and exFAT macOS renames and deletes "._f" along with "f", whatever it is. This
/// gives its name if it is there and holds more than the attributes of f, or something
/// else altogether.
pub fn besideOther(dir: sys.fd_t, path: []const u8) sys.Error!?[]const u8 {
    if (sys.is_linux) return null;
    const k = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    if (std.mem.startsWith(u8, path[k..], "._")) return null;
    const other = std.fmt.bufPrint(&beside_buf, "{s}._{s}", .{ path[0..k], path[k..] }) catch return error.ENAMETOOLONG;
    if (isGone(dir, other)) return null;
    const fd = try sys.openAt(dir, other, .{ .nofollow = true, .nonblock = true });
    const kind = sys.darwinFsType(fd);
    sys.close(fd);
    const name = std.mem.sliceTo(&(try kind), 0);
    if (!std.mem.eql(u8, name, "msdos") and !std.mem.eql(u8, name, "exfat")) return null;
    return if (holdsAttributesAt(dir, other, path)) null else other;
}

/// Whether a file starts as those in which macOS keeps attributes. One without its owner
/// is what is left of a file that others have deleted.
pub fn isLeftOver(path: []const u8) bool {
    const fd = sys.open(path, .{ .nofollow = true, .nonblock = true }) catch return false;
    defer sys.close(fd);
    var b: [24]u8 = undefined;
    return (sys.readFull(fd, &b) catch return false) == b.len and isAppleDouble(&b);
}

/// Whether 24 bytes are the start of an AppleDouble file of version 2. Behind the version
/// is the name of the system that wrote it, or nothing.
fn isAppleDouble(b: []const u8) bool {
    if (!std.mem.eql(u8, b[0..8], "\x00\x05\x16\x07\x00\x02\x00\x00")) return false;
    const by = b[8..24];
    return std.mem.allEqual(u8, by, 0) or std.mem.allEqual(u8, by, ' ') or
        std.mem.eql(u8, by, "Mac OS X        ") or std.mem.eql(u8, by, "Netatalk        ");
}

/// Reads an AppleDouble file, noting which bytes have been accounted for.
const Parts = struct {
    b: []const u8,
    seen: []bool,

    fn int(p: Parts, comptime T: type, at: usize) error{Odd}!T {
        return std.mem.readInt(T, (try p.bytes(at, @sizeOf(T)))[0..@sizeOf(T)], .big);
    }
    /// No byte may serve twice.
    fn bytes(p: Parts, at: usize, len: usize) error{Odd}![]const u8 {
        if (at > p.b.len or p.b.len - at < len) return error.Odd;
        for (p.seen[at..][0..len]) |*s| {
            if (s.*) return error.Odd;
            s.* = true;
        }
        return p.b[at..][0..len];
    }
    fn expect(p: Parts, at: usize, want: []const u8) error{Odd}!void {
        if (!std.mem.eql(u8, try p.bytes(at, want.len), want)) return error.Odd;
    }
    fn zero(p: Parts, at: usize, len: usize) error{Odd}!void {
        if (!std.mem.allEqual(u8, try p.bytes(at, len), 0)) return error.Odd;
    }
};

/// What macOS writes for "no resource fork".
const blank_fork: [286]u8 = blk: {
    var f: [286]u8 = @splat(0);
    // Data and map both start at 256; the map is 30 bytes long.
    for ([_]usize{ 0, 256 }) |i| {
        f[i + 2] = 1;
        f[i + 6] = 1;
        f[i + 15] = 30;
    }
    const text = "This resource fork intentionally left blank   ";
    @memcpy(f[16..][0..text.len], text);
    @memcpy(f[280..286], "\x00\x1c\x00\x1e\xff\xff");
    break :blk f;
};

/// Whether every byte of `b` is as macOS writes it, and every value is one that
/// `shown` has. `names` are those listed, each ending in a zero.
fn allShown(b: []const u8, names: []const u8, shown: anytype) bool {
    const seen = std.heap.page_allocator.alloc(bool, b.len) catch return false;
    defer std.heap.page_allocator.free(seen);
    @memset(seen, false);
    const p: Parts = .{ .b = b, .seen = seen };
    accountFor(p, names, shown) catch return false;
    for (b, seen) |x, s| if (!s and x != 0) return false;
    return true;
}

/// macOS gives these when asked for them by name, but lists them, and so has them copied,
/// only if there is a list of attributes in the file, too. Old systems wrote none.
const fork_name = "com.apple.ResourceFork";
const finder_name = "com.apple.FinderInfo";

fn accountFor(p: Parts, names: []const u8, shown: anytype) error{Odd}!void {
    if (!isAppleDouble(try p.bytes(0, 24))) return error.Odd;
    var had = [2]bool{ false, false };
    for (0..try p.int(u16, 24)) |i| {
        const e = 26 + 12 * i;
        const id = try p.int(u32, e);
        const at = try p.int(u32, e + 4);
        const len = try p.int(u32, e + 8);
        const k: usize = switch (id) {
            2 => 0,
            9 => 1,
            else => return error.Odd,
        };
        if (had[k]) return error.Odd;
        had[k] = true;
        if (id == 2) {
            const fork = try p.bytes(at, len);
            if (len == 0 or std.mem.eql(u8, fork, &blank_fork)) continue;
            if (!isNamed(names, fork_name) or !shown.has(fork_name, fork)) return error.Odd;
            continue;
        }
        if (len < 32) return error.Odd;
        const finder = try p.bytes(at, 32);
        if (!std.mem.allEqual(u8, finder, 0) and !(isNamed(names, finder_name) and shown.has(finder_name, finder))) return error.Odd;
        if (len == 32) continue;
        if (len < 70) return error.Odd;
        const end = @as(usize, at) + len;
        // Padding, the word, a number for debugging, and the length up to here.
        try p.expect(at + 32, "\x00\x00ATTR\x00\x00\x00\x00");
        if (try p.int(u32, at + 42) != end) return error.Odd;
        const start = try p.int(u32, at + 46);
        const total = try p.int(u32, at + 50);
        try p.zero(at + 54, 14);
        var q: usize = at + 70;
        var sum: usize = 0;
        const count = try p.int(u16, at + 68);
        for (0..count) |_| {
            const from = try p.int(u32, q);
            const size = try p.int(u32, q + 4);
            try p.zero(q + 8, 2);
            const l = try p.int(u8, q + 10);
            if (l < 2) return error.Odd;
            const name = try p.bytes(q + 11, l);
            if (name[l - 1] != 0 or std.mem.indexOfScalar(u8, name, 0) != l - 1) return error.Odd;
            if (!isNamed(names, name[0 .. l - 1])) return error.Odd;
            if (from < start or from > end or end - from < size) return error.Odd;
            if (!shown.has(@ptrCast(name.ptr), try p.bytes(from, size))) return error.Odd;
            sum += size;
            q = std.mem.alignForward(usize, q + 11 + l, 4);
        }
        if (total != sum or start != q) return error.Odd;
    }
}

fn isNamed(names: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

test "a ._ file travels with its file only if that shows all it holds" {
    const Shown = struct {
        name: []const u8,
        value: []const u8,
        fn has(x: @This(), name: [*:0]const u8, value: []const u8) bool {
            return std.mem.eql(u8, x.name, std.mem.span(name)) and std.mem.eql(u8, x.value, value);
        }
    };
    const w = struct {
        fn put(x: []u8, at: usize, v: anytype) void {
            std.mem.writeInt(@TypeOf(v), x[at..][0..@sizeOf(@TypeOf(v))], v, .big);
        }
    }.put;
    // As macOS writes it: attributes from 50 to 400, then a blank fork.
    var good: [700]u8 = @splat(0);
    @memcpy(good[0..24], "\x00\x05\x16\x07\x00\x02\x00\x00Mac OS X        ");
    w(&good, 24, @as(u16, 2));
    for ([_]u32{ 9, 50, 350, 2, 400, 286 }, 0..) |v, i| w(&good, 26 + 4 * i, v);
    @memcpy(good[84..88], "ATTR");
    for ([_]u32{ 400, 140, 5 }, 0..) |v, i| w(&good, 92 + 4 * i, v);
    w(&good, 118, @as(u16, 1));
    w(&good, 120, @as(u32, 140));
    w(&good, 124, @as(u32, 5));
    good[130] = 9;
    @memcpy(good[131..139], "user.tag");
    @memcpy(good[140..145], "value");
    @memcpy(good[400..686], &blank_fork);
    const all: Shown = .{ .name = "user.tag", .value = "value" };
    const names = "user.tag\x00";
    try std.testing.expect(allShown(&good, names, all));
    try std.testing.expect(!allShown(&good, "", all));
    try std.testing.expect(!allShown(&good, names, Shown{ .name = "user.tag", .value = "other" }));
    // Change any single byte, and it is no longer what macOS wrote or shows.
    for (0..good.len) |i| {
        var x = good;
        x[i] ^= 0x41;
        try std.testing.expect(!allShown(&x, names, all));
    }
    for (0..686) |n| try std.testing.expect(!allShown(good[0..n], names, all));
    for ([_][]const u8{ "Netatalk        ", "                ", "\x00" ++ "\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x00" }) |by| {
        var x = good;
        @memcpy(x[8..24], by);
        try std.testing.expect(allShown(&x, names, all));
    }
    // Finder information that is given by name, but not listed.
    var old: [82]u8 = @splat(0);
    @memcpy(old[0..24], good[0..24]);
    w(&old, 24, @as(u16, 1));
    for ([_]u32{ 9, 50, 32 }, 0..) |v, i| w(&old, 26 + 4 * i, v);
    old[50] = 'T';
    const info: Shown = .{ .name = finder_name, .value = old[50..82] };
    try std.testing.expect(!allShown(&old, "", info));
    try std.testing.expect(allShown(&old, finder_name ++ "\x00", info));
    // The same entry twice.
    var twice = good;
    for ([_]u32{ 9, 50, 350 }, 0..) |v, i| w(&twice, 38 + 4 * i, v);
    try std.testing.expect(!allShown(&twice, names, all));
    try std.testing.expect(!allShown("text", "", all));
}

/// Whether two looks at a file agree on everything that a change would show in,
/// except its status time and its number.
pub fn unchanged(a: Stat, b: Stat) bool {
    return a.mode == b.mode and a.uid == b.uid and a.gid == b.gid and a.size == b.size and
        a.mtime.order(b.mtime) == .eq and a.rdev_major == b.rdev_major and a.rdev_minor == b.rdev_minor;
}

fn alike(dir: sys.fd_t, name: []const u8, st: Stat, dst: []const u8) sys.Error!bool {
    if (st.isLink()) {
        var x: [4096]u8 = undefined;
        var y: [4096]u8 = undefined;
        const a = try sys.readlinkAt(dir, name, &x);
        const b = try sys.readlinkAt(sys.cwd, dst, &y);
        return std.mem.eql(u8, a, b);
    }
    if (!st.isReg()) return true;
    const a = try sys.openAt(dir, name, .{ .nofollow = true, .nonblock = true });
    defer sys.close(a);
    if (!(try sys.fstat(a)).same(st)) return false;
    const b = try sys.open(dst, .{ .nofollow = true, .nonblock = true });
    defer sys.close(b);
    return sameContents(a, b);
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

test "a folder that was renamed or removed does not count as a lost disk" {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const top = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-place-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, top, 0o700);
    defer {
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(top);
    }
    const a = core.join(top, "a");
    const b = core.join(a, "b");
    for ([_][]const u8{ a, b }) |d| try sys.mkdirAt(sys.cwd, d, 0o700);
    var p = Place.of(b).?;
    try std.testing.expect(!p.isGone());
    try sys.renameAt(sys.cwd, a, sys.cwd, core.join(top, "c"), .noreplace);
    try std.testing.expect(!p.isGone());
    // As when the folder that is left is where the disk was mounted.
    p.dev += 1;
    try std.testing.expect(p.isGone());
}
