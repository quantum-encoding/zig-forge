//! Listing, extracting and comparing.
//!
//! An archive may come from anyone, so its names never lead out of the directory
//! that is extracted into. ".." is refused and leading slashes are taken off. A
//! symbolic link that is absolute or holds ".." could redirect a later member; in
//! its place an empty file stands until everything else has been extracted.

const std = @import("std");
const core = @import("core");
const format = @import("format.zig");
const archive = @import("archive.zig");
const c = @import("common.zig");
const sys = core.sys;
const Member = format.Member;

var in: format.Input = undefined;
var umask: u32 = 0;
var same_owner = false;
var same_mode = false;

/// Go through the archive and give every selected member to `each`.
pub fn run(comptime each: fn (*Member) format.Failure!void) void {
    in = archive.openInput(c.archive.?);
    for (c.dirs.items) |_| handles.append(core.arena, null) catch core.oom();
    umask = sys.umask(0);
    if (c.op == .extract) {
        same_owner = c.same_owner orelse (sys.geteuid() == 0);
        same_mode = c.same_permissions orelse (sys.geteuid() == 0);
    } else _ = sys.umask(umask);
    // A -C that fails is noticed before anything is done.
    enterDir(if (c.names.items.len > 0) c.names.items[0].dir else c.dirs.items.len - 1);
    walk(each) catch |e| {
        settle();
        archive.inputFailed(&in, e);
    };
    settle();
    archive.closeInput(&in);
    c.unmatched();
    // What was read, in whole records.
    const record = c.blocking * format.block;
    if (c.totals) total("read", (in.pos + record - 1) / record * record);
}

pub fn total(what: []const u8, n: u64) void {
    var b: [16]u8 = undefined;
    core.errOut().print("Total bytes {s}: {d} ({s}iB)\n", .{ what, n, core.size.human(&b, n, false) });
}

fn walk(comptime each: fn (*Member) format.Failure!void) format.Failure!void {
    var before: enum { nothing, member, invalid } = .nothing;
    var started = c.starting == null;
    while (true) {
        const step = format.next(&in) catch |e| {
            if (e != error.Truncated or before != .nothing or in.pos >= format.block) return e;
            return c.problem("This does not look like a tar archive", .{});
        };
        const at = in.pos / format.block;
        switch (step) {
            .end => {
                if (before == .nothing and !nullDevice()) c.problem("This does not look like a tar archive", .{});
                return;
            },
            .zero => {
                if (c.ignore_zeros) continue;
                if (c.block_numbers) core.out.print("block {d}: ** Block of NULs **\n", .{at - 1});
                const b = in.next() catch null;
                if (b == null or !format.isZero(b.?)) core.warn("A lone zero block at {d}", .{at});
                try drain();
                return;
            },
            .invalid => {
                if (before == .nothing) c.problem("This does not look like a tar archive", .{});
                if (before == .member or before == .nothing) c.problem("Skipping to next header", .{});
                before = .invalid;
            },
            .member => |found| {
                before = .member;
                var m = found;
                if (!started) {
                    if (!std.mem.eql(u8, std.mem.trimEnd(u8, m.name, "/"), c.starting.?)) continue;
                    started = true;
                }
                if (c.names.items.len > 0) {
                    const n = c.wanted(m.name) orelse continue;
                    n.seen = true;
                    enterDir(n.dir);
                }
                if (c.excluded(m.name)) continue;
                if (tooOld(&m)) continue;
                try each(&m);
                if (c.occurrence > 0 and allSeen()) return;
            },
        }
    }
}

/// An empty archive is an error, but /dev/null serves as an archive of nothing.
fn nullDevice() bool {
    const st = sys.fstat(in.fd) catch return false;
    return st.isDevice();
}

/// Read a pipe to its end, or the program that fills it fails for no reason.
fn drain() format.Failure!void {
    if (in.seekable) return;
    while (true) {
        const b = try in.fill(1);
        if (b.len == 0) return;
        in.pos += in.end - in.start;
        in.start = in.end;
    }
}

fn allSeen() bool {
    if (c.names.items.len == 0) return false;
    for (c.names.items) |n| if (!n.seen) return false;
    return true;
}

fn tooOld(m: *const Member) bool {
    if (m.isDir()) return false;
    if (c.newer_mtime orelse c.newer) |t| return m.mtime.order(t) == .lt;
    return false;
}

// ── Listing ─────────────────────────────────────────────────────────────────

pub fn list(m: *Member) format.Failure!void {
    if (c.show_transformed) {
        m.name = c.stripped(c.transform(m.name, .regular)) orelse return;
    }
    if (m.isDir() and !std.mem.endsWith(u8, m.name, "/")) m.name = core.join(m.name, "");
    c.show(core.out, m, c.verbose + 1);
}

// ── Where things go ─────────────────────────────────────────────────────────

/// Handles on the directories of -C, opened when first needed.
var handles: std.ArrayListUnmanaged(?sys.fd_t) = .empty;
var current: ?usize = null;

fn enterDir(want: usize) void {
    if (current == want) return;
    if (handles.items[0] == null) handles.items[0] = sys.open(".", .{ .directory = true }) catch |e|
        c.fatal("Cannot open the current directory: {s}", .{core.errno.message(e)});
    for (c.dirs.items[1 .. want + 1], 1..) |d, i| {
        if (handles.items[i] != null) continue;
        handles.items[i] = sys.openAt(handles.items[i - 1].?, d, .{ .directory = true }) catch |e|
            c.fatal("{f}: Cannot open: {s}", .{ c.sh(d), core.errno.message(e) });
    }
    sys.fchdir(handles.items[want].?) catch |e| c.fatal("{f}: Cannot change to: {s}", .{ c.sh(c.dirs.items[want]), core.errno.message(e) });
    current = want;
    leavePlace();
}

/// The directory of the last member, kept open as the next is likely to be there.
var place: ?struct { path: []const u8, dir: sys.fd_t } = null;
var place_path: std.ArrayListUnmanaged(u8) = .empty;

fn leavePlace() void {
    if (place) |p| if (p.dir != sys.cwd) sys.close(p.dir);
    place = null;
}

const At = struct { dir: sys.fd_t, name: []const u8 };

/// Open the directory that `path` is in, making it if need be.
fn enter(path: []const u8) ?At {
    const p = if (path.len > 1) std.mem.trimEnd(u8, path, "/") else path;
    const k = std.mem.lastIndexOfScalar(u8, p, '/');
    const head = if (k) |i| p[0 .. i + 1] else "";
    const name = if (k) |i| p[i + 1 ..] else p;
    if (place) |x| if (std.mem.eql(u8, x.path, head)) return .{ .dir = x.dir, .name = name };
    leavePlace();
    var bad: []const u8 = "";
    const r = core.fs.enter(p, 0o777 & ~umask | 0o700, null, &bad) catch |e| {
        c.failure(path, "Cannot open", if (e == error.ENOTDIR) error.ENOTDIR else e);
        return null;
    };
    place_path.clearRetainingCapacity();
    place_path.appendSlice(core.arena, head) catch core.oom();
    place = .{ .path = place_path.items, .dir = r.dir };
    return .{ .dir = r.dir, .name = if (name.len > 0) name else "." };
}

/// Remove what is in the way. A directory goes only when empty, or with
/// --recursive-unlink.
fn clear(at: At, path: []const u8) bool {
    leaveLinks(at);
    sys.unlinkAt(at.dir, at.name) catch |e| {
        if (e == error.ENOENT) return true;
        const st = sys.statAt(at.dir, at.name, .nofollow) catch return false;
        if (!st.isDir()) return false;
        sys.rmdirAt(at.dir, at.name) catch {
            if (!c.recursive_unlink) return false;
            var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
            r.remove(path);
            leavePlaceLater();
            return r.ok;
        };
    };
    leavePlaceLater();
    return true;
}

var stale = false;
fn leavePlaceLater() void {
    stale = true;
}

// ── Extracting ──────────────────────────────────────────────────────────────

pub fn extract(m: *Member) format.Failure!void {
    if (stale) {
        leavePlace();
        stale = false;
    }
    const given = m.name;
    var name = c.transform(m.name, .regular);
    name = c.stripped(name) orelse return;
    // The rest of a listing shows the name as it is in the archive.
    if (c.verbose > 0) {
        var shown = m.*;
        if (c.show_transformed) shown.name = name;
        if (m.isDir() and !std.mem.endsWith(u8, shown.name, "/")) shown.name = core.join(shown.name, "");
        c.show(if (c.to_stdout) core.errOut() else core.out, &shown, c.verbose);
    }
    if (!c.absolute and c.hasDotDot(name)) {
        _ = c.safe(name, false);
        return c.problem("{f}: Member name contains '..'", .{c.sh(given)});
    }
    name = c.safe(name, false);
    if (!c.confirmed("extract", std.mem.trimEnd(u8, name, "/"))) return;
    if (c.to_stdout) {
        if (m.isReg()) try toStdout(m);
        return;
    }
    switch (m.kind) {
        '5', 'D' => directory(m, name),
        '2' => symlink(m, name),
        '1' => hardlink(m, name),
        '3', '4', '6' => special(m, name),
        'V' => {},
        'M' => c.problem("{f}: Cannot extract -- file is continued from another volume", .{c.sh(given)}),
        else => {
            if (std.mem.indexOfScalar(u8, "07S", m.kind) == null)
                core.warn("{f}: Unknown file type '{c}', extracted as normal file", .{ c.sh(given), m.kind });
            try regular(m, name);
        },
    }
}

fn toStdout(m: *const Member) format.Failure!void {
    var at: u64 = 0;
    const whole = [1]format.Segment{.{ .offset = 0, .len = m.size }};
    for (m.map orelse &whole) |s| {
        zeros(s.offset - at);
        var left = s.len;
        while (left > 0) {
            const b = try in.data(@intCast(@min(left, 1 << 16)));
            if (b.len == 0) return error.Truncated;
            core.out.write(b);
            left -= b.len;
        }
        at = s.offset + s.len;
        if (core.out.failed()) core.exit(2);
    }
    zeros(m.size - at);
}

fn zeros(n: u64) void {
    var left = n;
    const z: [32768]u8 = @splat(0);
    while (left > 0 and !core.out.failed()) {
        const k: usize = @intCast(@min(left, z.len));
        core.out.write(z[0..k]);
        left -= k;
    }
}

/// The mode to give, and whether set-id bits may be among it.
fn finalMode(m: *const Member) u32 {
    return if (same_mode) m.mode & 0o7777 else m.mode & 0o777 & ~umask;
}

fn owner(m: *const Member) struct { u: u32, g: u32 } {
    var u: u32 = std.math.cast(u32, m.uid) orelse sys.keep;
    var g: u32 = std.math.cast(u32, m.gid) orelse sys.keep;
    if (!c.numeric) {
        if (m.uname.len > 0) if (core.users.byName(m.uname)) |x| {
            u = x.uid;
        };
        if (m.gname.len > 0) if (core.users.groupByName(m.gname)) |x| {
            g = x.gid;
        };
    }
    if (c.owner) |o| u = o.id;
    if (c.group) |o| g = o.id;
    return .{ .u = u, .g = g };
}

const Choice = enum { go, leave };

/// Something is at the name already. Decide, and clear the way if so decided.
fn inTheWay(m: *const Member, at: At, path: []const u8, comptime what: []const u8) Choice {
    switch (c.old) {
        .keep => c.failure(path, what, error.EEXIST),
        .skip => if (c.verbose > 0) core.warn("{f}: skipping existing file", .{c.sh(path)}),
        .newer => {
            const st = sys.statAt(at.dir, at.name, .nofollow) catch return .go;
            if (st.mtime.order(m.mtime) != .lt) {
                core.warn("Current {f} is newer or same age", .{core.q(path)});
                return .leave;
            }
            if (clear(at, path)) return .go;
            c.failure(path, what, error.EEXIST);
        },
        else => {
            if (clear(at, path)) return .go;
            c.failure(path, what, error.EEXIST);
        },
    }
    return .leave;
}

fn regular(m: *const Member, path: []const u8) format.Failure!void {
    const at = enter(path) orelse return;
    if (c.old == .unlink_first) _ = clear(at, path);
    // Private until complete; O_EXCL never follows a link that is in the way.
    const new: sys.Open = .{ .mode = .w, .create = true, .excl = true, .perm = 0o600 };
    const fd = open: {
        if (c.old == .overwrite) {
            if (sys.openAt(at.dir, at.name, .{ .mode = .w, .trunc = true, .nofollow = true, .nonblock = true })) |x| {
                const st = sys.fstat(x) catch null;
                if (st != null and st.?.isReg()) break :open x;
                sys.close(x);
            } else |_| {}
        }
        break :open sys.openAt(at.dir, at.name, new) catch |e| {
            if (e != error.EEXIST) return c.failure(path, "Cannot open", e);
            if (inTheWay(m, at, path, "Cannot open") == .leave) return;
            break :open sys.openAt(at.dir, at.name, new) catch |x| return c.failure(path, "Cannot open", x);
        };
    };
    var ok = true;
    const written = store(m, fd, path, &ok);
    if (written) |_| {} else |e| {
        sys.close(fd);
        return e;
    }
    attributes(m, .{ .fd = fd }, path);
    sys.closeChecked(fd) catch |e| c.failure(path, "Cannot close", e);
}

fn store(m: *const Member, fd: sys.fd_t, path: []const u8, ok: *bool) format.Failure!void {
    const whole = [1]format.Segment{.{ .offset = 0, .len = m.size }};
    for (m.map orelse &whole) |s| {
        if (m.map != null and ok.*) _ = sys.seek(fd, std.math.cast(i64, s.offset) orelse return error.Damaged, .set) catch |e| {
            c.failure(path, "Cannot seek", e);
            ok.* = false;
        };
        var left = s.len;
        while (left > 0) {
            const b = try in.data(@intCast(@min(left, 1 << 17)));
            if (b.len == 0) return error.Truncated;
            left -= b.len;
            if (ok.*) sys.writeAll(fd, b) catch |e| {
                c.failure(path, "Cannot write", e);
                ok.* = false;
            };
        }
    }
    if (m.map != null and ok.*) sys.truncate(fd, m.size) catch |e| c.failure(path, "Cannot truncate", e);
}

const Target = union(enum) { fd: sys.fd_t, link: At };

/// Owner first, as changing it takes set-id bits away; then mode, then times.
fn attributes(m: *const Member, t: Target, path: []const u8) void {
    var owned = true;
    if (same_owner) {
        const o = owner(m);
        (switch (t) {
            .fd => |fd| sys.fchown(fd, o.u, o.g),
            .link => |a| sys.chownAt(a.dir, a.name, o.u, o.g, .nofollow),
        }) catch |e| {
            owned = false;
            problemOwner(path, o.u, o.g, e);
        };
    }
    if (m.kind != '2') {
        var mode = finalMode(m);
        // Someone else's set-id program must not become ours.
        if (!owned) mode &= 0o1777;
        (switch (t) {
            .fd => |fd| sys.fchmod(fd, mode),
            .link => |a| sys.chmodNoFollowAt(a.dir, a.name, mode),
        }) catch |e| c.failure(path, "Cannot change mode", e);
    }
    if (!c.touch) {
        const mt: sys.SetTime = .{ .at = m.mtime };
        const a: sys.SetTime = if (m.atime) |x| .{ .at = x } else .now;
        (switch (t) {
            .fd => |fd| sys.futimens(fd, a, mt),
            .link => |x| sys.utimensAt(x.dir, x.name, a, mt, .nofollow),
        }) catch |e| c.failure(path, "Cannot utime", e);
    }
}

fn problemOwner(path: []const u8, u: u32, g: u32, e: anyerror) void {
    c.problem("{f}: Cannot change ownership to uid {d}, gid {d}: {s}", .{ c.sh(path), u, g, core.errno.message(e) });
}

/// Directories get their attributes at the end: extracting into them changes their
/// times, and their modes may forbid it.
const Later = struct { path: []const u8, base: usize, member: Member, dev: u64, ino: u64 };
var directories: std.ArrayListUnmanaged(Later) = .empty;

fn directory(m: *const Member, path: []const u8) void {
    const at = enter(path) orelse return;
    var made = true;
    if (c.old == .unlink_first and !(statOf(at) orelse return tryMake(m, at, path, &made)).isDir()) _ = clear(at, path);
    tryMake(m, at, path, &made);
}

fn statOf(at: At) ?sys.Stat {
    return sys.statAt(at.dir, at.name, .nofollow) catch null;
}

fn tryMake(m: *const Member, at: At, path: []const u8, made: *bool) void {
    const perm = m.mode & 0o777 & ~umask | 0o700;
    for (0..2) |_| {
        sys.mkdirAt(at.dir, at.name, perm) catch |e| {
            if (e != error.EEXIST and !(std.mem.eql(u8, at.name, ".") and e != error.EACCES)) return c.failure(path, "Cannot mkdir", e);
            const st = statOf(at) orelse return c.failure(path, "Cannot mkdir", e);
            const link_ok = st.isLink() and c.keep_dir_links and if (sys.statAt(at.dir, at.name, .follow)) |x| x.isDir() else |_| false;
            if (st.isDir() or link_ok) {
                made.* = false;
                if (c.old == .skip and c.verbose > 0) core.warn("{f}: skipping existing file", .{c.sh(std.mem.trimEnd(u8, path, "/"))});
                break;
            }
            if (inTheWay(m, at, std.mem.trimEnd(u8, path, "/"), "Cannot mkdir") == .leave) return;
            continue;
        };
        break;
    } else return c.failure(path, "Cannot mkdir", error.EEXIST);
    if (!made.*) switch (c.old) {
        .keep, .skip, .newer => return,
        else => if (c.no_overwrite_dir) return,
    };
    const st = statOf(at) orelse return;
    if (!st.isDir()) return;
    var keep = m.*;
    // Only what `attributes` uses, in memory that lasts.
    keep.name = "";
    keep.link = "";
    keep.uname = core.dupe(m.uname);
    keep.gname = core.dupe(m.gname);
    directories.append(core.arena, .{ .path = core.dupe(path), .base = current.?, .member = keep, .dev = st.dev(), .ino = st.ino }) catch core.oom();
    if (!made.* and st.perm() & 0o700 != 0o700) sys.chmodNoFollowAt(at.dir, at.name, st.perm() | 0o700) catch {};
}

/// Links that wait until nothing more is extracted through them.
const Waiting = struct { path: []const u8, base: usize, target: []const u8, member: Member, dev: u64, ino: u64, ctime: sys.Time, also: std.ArrayListUnmanaged([]const u8) = .empty };
var waiting: std.ArrayListUnmanaged(Waiting) = .empty;

/// Forget a waiting link whose stand-in is about to be removed.
fn leaveLinks(at: At) void {
    if (waiting.items.len == 0) return;
    const st = statOf(at) orelse return;
    for (waiting.items) |*w| if (w.ino == st.ino and w.dev == st.dev() and st.nlink <= 1) {
        w.ino = 0;
    };
}

fn symlink(m: *const Member, path: []const u8) void {
    const at = enter(path) orelse return;
    if (c.old == .unlink_first) _ = clear(at, path);
    const target = if (m.link.len > 0) c.transform(m.link, .symlink) else return c.failure(path, "Cannot create symlink", error.ENOENT);
    if (!c.absolute and (target[0] == '/' or c.hasDotDot(target))) return standIn(m, at, path, target);
    sys.symlinkAt(target, at.dir, at.name) catch |e| {
        if (e != error.EEXIST) return linkFailed(path, target, false, e);
        if (inTheWay(m, at, path, "Cannot open") == .leave) return;
        sys.symlinkAt(target, at.dir, at.name) catch |x| return linkFailed(path, target, false, x);
    };
    attributes(m, .{ .link = at }, path);
}

fn linkFailed(path: []const u8, target: []const u8, hard: bool, e: anyerror) void {
    c.problem("{f}: Cannot {s} to {f}: {s}", .{ c.sh(path), if (hard) "hard link" else "create symlink", core.q(target), core.errno.message(e) });
}

fn standIn(m: *const Member, at: At, path: []const u8, target: []const u8) void {
    const new: sys.Open = .{ .mode = .w, .create = true, .excl = true, .perm = 0 };
    const fd = sys.openAt(at.dir, at.name, new) catch |e| again: {
        if (e != error.EEXIST) return c.failure(path, "Cannot open", e);
        if (inTheWay(m, at, path, "Cannot open") == .leave) return;
        break :again sys.openAt(at.dir, at.name, new) catch |x| return c.failure(path, "Cannot open", x);
    };
    defer sys.close(fd);
    const st = sys.fstat(fd) catch |e| return c.failure(path, "Cannot stat", e);
    var keep = m.*;
    keep.name = "";
    keep.link = "";
    keep.uname = core.dupe(m.uname);
    keep.gname = core.dupe(m.gname);
    waiting.append(core.arena, .{ .path = core.dupe(path), .base = current.?, .target = core.dupe(target), .member = keep, .dev = st.dev(), .ino = st.ino, .ctime = st.ctime }) catch core.oom();
}

fn hardlink(m: *const Member, path: []const u8) void {
    const link = c.stripped(c.transform(m.link, .hardlink)) orelse return;
    const target = c.safe(link, true);
    const at = enter(path) orelse return;
    if (c.old == .unlink_first and !sameFile(target, at)) _ = clear(at, path);
    sys.linkAt(sys.cwd, target, at.dir, at.name, .nofollow) catch |e| {
        if (e != error.EEXIST) return linkFailed(path, target, true, e);
        // Already the same file: nothing to do, and removing it could lose it.
        if (sameFile(target, at)) return;
        if (inTheWay(m, at, path, "Cannot open") == .leave) return;
        sys.linkAt(sys.cwd, target, at.dir, at.name, .nofollow) catch |x| return linkFailed(path, target, true, x);
    };
    const st = statOf(at) orelse return;
    for (waiting.items) |*w| if (w.ino == st.ino and w.dev == st.dev()) w.also.append(core.arena, core.dupe(path)) catch core.oom();
}

fn sameFile(target: []const u8, at: At) bool {
    const a = sys.lstat(target) catch return false;
    const b = statOf(at) orelse return false;
    return a.same(b);
}

fn special(m: *const Member, path: []const u8) void {
    const at = enter(path) orelse return;
    if (c.old == .unlink_first) _ = clear(at, path);
    const S = sys.S;
    const kind: u32 = switch (m.kind) {
        '3' => S.IFCHR,
        '4' => S.IFBLK,
        else => S.IFIFO,
    };
    for (0..2) |i| {
        sys.mknodAt(at.dir, at.name, kind | 0o600, m.major, m.minor) catch |e| {
            if (e != error.EEXIST or i == 1) {
                if (m.kind == '6') c.failure(path, "Cannot mkfifo", e) else c.failure(path, "Cannot mknod", e);
                return;
            }
            if (inTheWay(m, at, path, "Cannot open") == .leave) return;
            continue;
        };
        break;
    }
    attributes(m, .{ .link = at }, path);
}

/// The last steps: waiting links, then attributes of directories, innermost first.
fn settle() void {
    leavePlace();
    for (waiting.items) |*w| {
        enterDir(w.base);
        var first: ?[]const u8 = null;
        if (w.ino != 0) placeLink(w, w.path, &first);
        for (w.also.items) |p| placeLink(w, p, &first);
    }
    waiting.clearRetainingCapacity();
    var i = directories.items.len;
    while (i > 0) {
        i -= 1;
        const d = &directories.items[i];
        enterDir(d.base);
        const at = enter(d.path) orelse continue;
        const st = statOf(at) orelse continue;
        // Something else may have taken its place.
        if (!st.isDir() or st.ino != d.ino or st.dev() != d.dev) continue;
        attributes(&d.member, .{ .link = at }, d.path);
        leavePlace();
    }
    directories.clearRetainingCapacity();
}

fn placeLink(w: *const Waiting, path: []const u8, first: *?[]const u8) void {
    const at = enter(path) orelse return;
    const st = statOf(at) orelse return;
    // Only the untouched stand-in is replaced.
    if (st.ino != w.ino and w.ino != 0 or st.dev() != w.dev or !st.isReg() or st.size != 0 or st.perm() != 0) return;
    if (first.*) |f| {
        sys.unlinkAt(at.dir, at.name) catch return;
        sys.linkAt(sys.cwd, f, at.dir, at.name, .nofollow) catch |e| linkFailed(path, f, true, e);
        return;
    }
    sys.unlinkAt(at.dir, at.name) catch |e| return c.failure(path, "Cannot unlink", e);
    sys.symlinkAt(w.target, at.dir, at.name) catch |e| return linkFailed(path, w.target, false, e);
    first.* = path;
    attributes(&w.member, .{ .link = at }, path);
}

// ── Comparing ───────────────────────────────────────────────────────────────

fn differ(m: *const Member, comptime what: []const u8, args: anytype) void {
    core.out.print("{f}: ", .{c.sh(std.mem.trimEnd(u8, m.name, "/"))});
    core.out.print(what ++ "\n", args);
    core.out.flush();
    c.differs(1);
}

pub fn compare(m: *Member) format.Failure!void {
    if (c.verbose > 0) c.show(core.out, m, c.verbose);
    const path = c.stripped(c.transform(m.name, .regular)) orelse return;
    const name = if (path.len > 1) std.mem.trimEnd(u8, path, "/") else path;
    const st = sys.statAt(sys.cwd, name, if (c.dereference) .follow else .nofollow) catch |e| {
        if (m.kind == '2' and e == error.ENOENT) {
            core.warn("{f}: Warning: Cannot readlink: {s}", .{ c.sh(name), core.errno.message(e) });
            return c.differs(1);
        }
        if (e == error.ENOENT) {
            core.warn("{f}: Warning: Cannot stat: {s}", .{ c.sh(name), core.errno.message(e) });
            return c.differs(1);
        }
        return c.failure(name, "Cannot stat", e);
    };
    switch (m.kind) {
        '1' => {
            const o = sys.statAt(sys.cwd, m.link, .nofollow) catch |e| return c.failure(m.link, "Cannot stat", e);
            if (!o.same(st)) differ(m, "Not linked to {f}", .{c.sh(m.link)});
            return;
        },
        '2' => {
            var b: [4096]u8 = undefined;
            const l = sys.readlinkAt(sys.cwd, name, &b) catch |e| return c.failure(name, "Cannot readlink", e);
            if (!std.mem.eql(u8, l, m.link)) differ(m, "Symlink differs", .{});
            return;
        },
        '3', '4', '6' => {
            const letter = core.mode.letter(st.mode);
            if (letter != @as(u8, switch (m.kind) {
                '3' => 'c',
                '4' => 'b',
                else => 'p',
            })) return differ(m, "File type differs", .{});
            if (m.kind != '6' and (st.rdev_major != m.major or st.rdev_minor != m.minor)) return differ(m, "Device number differs", .{});
            if (st.perm() != m.mode) differ(m, "Mode differs", .{});
            return;
        },
        '5', 'D' => {
            if (!st.isDir()) return differ(m, "File type differs", .{});
            if (st.perm() != m.mode) differ(m, "Mode differs", .{});
            return;
        },
        'V', 'M' => return,
        else => {},
    }
    if (!st.isReg()) return differ(m, "File type differs", .{});
    if (st.perm() != m.mode) differ(m, "Mode differs", .{});
    const o = owner(m);
    if (st.uid != o.u) differ(m, "Uid differs", .{});
    if (st.gid != o.g) differ(m, "Gid differs", .{});
    const exact = m.mtime.nsec != 0;
    if (st.mtime.sec != m.mtime.sec or (exact and st.mtime.nsec != m.mtime.nsec)) differ(m, "Mod time differs", .{});
    if (st.size != m.size) return differ(m, "Size differs", .{});
    const fd = sys.open(name, .{ .nofollow = !c.dereference }) catch |e| return c.failure(name, "Cannot open", e);
    defer sys.close(fd);
    const whole = [1]format.Segment{.{ .offset = 0, .len = m.size }};
    var buf: [65536]u8 = undefined;
    for (m.map orelse &whole) |s| {
        _ = sys.seek(fd, std.math.cast(i64, s.offset) orelse return error.Damaged, .set) catch |e| return c.failure(name, "Cannot seek", e);
        var left = s.len;
        while (left > 0) {
            const a = try in.data(@intCast(@min(left, buf.len)));
            if (a.len == 0) return error.Truncated;
            const n = sys.readFull(fd, buf[0..a.len]) catch |e| return c.failure(name, "Cannot read", e);
            if (!std.mem.eql(u8, a, buf[0..n])) return differ(m, "Contents differ", .{});
            left -= a.len;
        }
    }
}
