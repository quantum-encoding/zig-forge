//! Creating and changing archives.

const std = @import("std");
const core = @import("core");
const format = @import("format.zig");
const archive = @import("archive.zig");
const extract = @import("extract.zig");
const c = @import("common.zig");
const sys = core.sys;
const Member = format.Member;

var out: format.Output = undefined;
/// Where the names of -v go: not into an archive on standard output.
var log: *core.Out = undefined;

const Id = struct { dev: u64, ino: u64 };
/// Files with several names that are in the archive already.
var linked: std.AutoHashMapUnmanaged(Id, struct { path: []const u8, digest: Digest }) = .empty;

const Digest = [32]u8;
/// With --remove-files, over what goes into the archive as the contents of a file.
var hasher: std.crypto.hash.Blake3 = undefined;
/// Newest time of each member, for -u.
var times: std.StringHashMapUnmanaged(sys.Time) = .empty;
/// What --remove-files removes, in the order in which it went into the archive, a
/// directory after its contents. Nothing goes before the archive is on the disk.
const Doomed = struct { path: []const u8, dir: usize, st: sys.Stat, digest: Digest, done: bool = false, gone: bool = false };
var doomed: std.ArrayListUnmanaged(Doomed) = .empty;
/// The directory of -C that is being worked in.
var current: usize = 0;
var home: sys.fd_t = -1;

fn start() void {
    log = if (std.mem.eql(u8, c.archive.?, "-")) core.errOut() else core.out;
    if (c.remove_files) home = sys.open(".", .{ .directory = true }) catch |e|
        c.fatal("Cannot open the current directory: {s}", .{core.errno.message(e)});
}

pub fn create() void {
    start();
    out = archive.openOutput(c.archive.?);
    // What goes into a pipe may never arrive.
    if (c.remove_files and (archive.self == null or !archive.self.?.isReg()))
        c.fatal("--remove-files needs an archive that is a regular file", .{});
    addAll();
    finish();
    removeOriginals(if (c.compression == .none) out.total else 0);
}

fn finish() void {
    const n = out.total;
    archive.closeOutput(&out);
    if (c.totals) extract.total("written", (n + 1024 + out.buf.len - 1) / out.buf.len * out.buf.len);
}

/// Dump the operands, going into the directories of -C on the way.
fn addAll() void {
    var at: usize = 0;
    var i: usize = 0;
    while (i < c.names.items.len) {
        const dir = c.names.items[i].dir;
        while (at < dir) {
            at += 1;
            current = at;
            const d = c.dirs.items[at];
            sys.chdir(d) catch |e| c.fatal("{f}: Cannot open: {s}", .{ c.sh(d), core.errno.message(e) });
        }
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        while (i < c.names.items.len and c.names.items[i].dir == dir) : (i += 1) list.append(core.arena, c.names.items[i].text) catch core.oom();
        add(list.items);
    }
}

fn add(operands: []const []const u8) void {
    var w: core.fs.Walk = .{
        .operands = operands,
        .recurse = c.recursion,
        .follow = if (c.dereference) .always else .never,
        .sorted = c.by_name,
    };
    var device: u64 = 0;
    while (w.next()) |e| {
        switch (e.kind) {
            .no_stat => {
                if (c.excluded(e.path)) continue;
                if (c.ignore_failed_read) core.warn("{f}: Warning: Cannot stat: {s}", .{ c.sh(e.path), core.errno.message(e.err) }) else c.failure(e.path, "Cannot stat", e.err);
            },
            .post => doom(&e, @splat(0)),
            .unreadable => c.failure(e.path, "Cannot read directory", e.err),
            .cycle => core.warn("{f}: contains a cache directory tag or a loop; not dumped", .{c.sh(e.path)}),
            .node => {
                if (c.excluded(e.path)) continue;
                file(&e);
            },
            .pre => {
                if (e.level == 0) device = e.st.dev();
                if (c.excluded(e.path) or !directory(&e, e.st.dev() == device)) w.skip();
            },
        }
    }
}

/// Fill in what all kinds of members have in common.
fn describe(st: *const sys.Stat, name: []const u8) Member {
    var m: Member = .{ .name = name, .mode = st.perm(), .uid = st.uid, .gid = st.gid, .mtime = st.mtime };
    if (c.mode) |x| m.mode = x.apply(m.mode, st.isDir(), 0);
    if (c.mtime) |t| if (!c.clamp_mtime or m.mtime.order(t) == .gt) {
        m.mtime = t;
    };
    if (c.owner) |o| {
        m.uid = o.id;
        m.uname = o.name;
    } else m.uname = c.userName(st.uid);
    if (c.group) |g| {
        m.gid = g.id;
        m.gname = g.name;
    } else m.gname = c.groupName(st.gid);
    if (c.numeric) {
        m.uname = "";
        m.gname = "";
    }
    if (c.kind == .pax) {
        m.atime = st.atime;
        m.ctime = st.ctime;
    } else m.mtime.nsec = 0;
    m.at = out.total / format.block;
    return m;
}

/// The name for the archive: transformed, then without what would lead elsewhere.
fn stored(path: []const u8) ?[]const u8 {
    const t = c.stripped(c.transform(path, .regular)) orelse return null;
    return c.safe(t, false);
}

fn header(m: *const Member, path: []const u8) bool {
    format.write(&out, m, c.kind) catch |e| {
        switch (e) {
            error.NameTooLong => c.problem("{f}: file name is too long; not dumped", .{c.sh(path)}),
            error.LinkTooLong => c.problem("{f}: link name is too long; not dumped", .{c.sh(m.link)}),
            error.NumberTooLarge => c.problem("{f}: a number is too large for this format; not dumped", .{c.sh(path)}),
        }
        return false;
    };
    return true;
}

fn tell(m: *const Member, path: []const u8) void {
    if (c.verbose == 0) return;
    var x = m.*;
    if (!c.show_transformed) x.name = if (m.isDir() and !std.mem.endsWith(u8, path, "/")) core.join(path, "") else path;
    c.show(log, &x, c.verbose);
}

/// Whether -N or -u leaves this one out.
fn old(st: *const sys.Stat, name: []const u8) bool {
    if (c.newer_mtime) |t| if (st.mtime.order(t) == .lt) return true;
    if (c.newer) |t| if (st.mtime.order(t) == .lt and st.ctime.order(t) == .lt) return true;
    if (c.op == .update) if (times.get(std.mem.trimEnd(u8, name, "/"))) |t| {
        // Archives mostly keep whole seconds.
        if (st.mtime.sec < t.sec or (st.mtime.sec == t.sec and (t.nsec == 0 or st.mtime.nsec <= t.nsec))) return true;
    };
    return false;
}

/// Dump a directory's own entry. False when its contents are to be left out.
fn directory(e: *const core.fs.Walk.Entry, same_device: bool) bool {
    if (c.recursion) {
        // Not being able to look inside is reported in place of the entry.
        const fd = sys.openAt(e.dir, e.name, .{ .directory = true, .nofollow = !e.followed, .nonblock = true }) catch |x| {
            c.failure(e.path, "Cannot open", x);
            return false;
        };
        defer sys.close(fd);
        if (tagged(fd)) |how| {
            if (how.how == .all or !dirHeader(e)) return false;
            if (how.how == .contents) if (sys.statAt(fd, how.file, .nofollow)) |st| {
                if (!st.isDir()) file(&.{ .kind = .node, .dir = fd, .name = how.file, .path = core.join(e.path, how.file), .st = st, .level = e.level + 1, .followed = false });
            } else |_| {};
            return false;
        }
    }
    if (!dirHeader(e)) return false;
    return !(c.one_file_system and !same_device);
}

/// Whether a tag file excludes the directory.
fn tagged(dir: sys.fd_t) ?struct { file: []const u8, how: c.Tagged } {
    if (c.exclude_caches) |how| {
        const sig = "Signature: 8a477f597d28d172789f06886806bc55";
        var b: [sig.len]u8 = undefined;
        const s = core.input.readInto(dir, "CACHEDIR.TAG", &b) catch "";
        if (std.mem.eql(u8, s, sig)) return .{ .file = "CACHEDIR.TAG", .how = how };
    }
    for (c.exclude_tags.items) |t| if (sys.statAt(dir, t.file, .follow)) |_| return .{ .file = t.file, .how = t.how } else |_| {};
    return null;
}

fn dirHeader(e: *const core.fs.Walk.Entry) bool {
    // Directories that -N would leave out still hold newer files.
    if (c.op == .update and times.contains(std.mem.trimEnd(u8, e.path, "/"))) return true;
    if (!c.confirmed("add", e.path)) return false;
    var name = stored(if (e.path.len > 1) std.mem.trimEnd(u8, e.path, "/") else e.path) orelse return true;
    if (!std.mem.endsWith(u8, name, "/")) name = core.join(name, "");
    var m = describe(&e.st, name);
    m.kind = '5';
    tell(&m, e.path);
    _ = header(&m, e.path);
    return true;
}

fn file(e: *const core.fs.Walk.Entry) void {
    const st = &e.st;
    if (archive.current()) |s| if (s.isReg() and st.same(s)) {
        core.warn("{f}: archive cannot contain itself; not dumped", .{c.sh(e.path)});
        return;
    };
    if (temporary != null) {
        const t = sys.fstat(change.new) catch null;
        if (t != null and st.same(t.?)) return;
    }
    if (old(st, e.path)) return;
    const S = sys.S;
    if (st.kind() == S.IFSOCK) return core.warn("{f}: socket ignored", .{c.sh(e.path)});
    if (!c.confirmed("add", e.path)) return;
    const name = stored(e.path) orelse return;
    var m = describe(st, name);

    const id: Id = .{ .dev = st.dev(), .ino = st.ino };
    if (st.nlink > 1 and !c.hard_dereference) {
        if (linked.get(id)) |first| {
            m.kind = '1';
            m.link = c.safe(c.stripped(c.transform(first.path, .hardlink)) orelse return, true);
            tell(&m, e.path);
            if (header(&m, e.path)) doom(e, first.digest);
            return;
        }
    }
    if (c.remove_files) hasher = .init(.{});
    switch (st.kind()) {
        S.IFREG => if (!regular(e, &m)) return,
        S.IFLNK => {
            var b: [4096]u8 = undefined;
            const l = sys.readlinkAt(e.dir, e.name, &b) catch |x| return c.failure(e.path, "Cannot readlink", x);
            m.kind = '2';
            if (c.remove_files) hasher.update(l);
            m.link = c.transform(l, .symlink);
            tell(&m, e.path);
            if (!header(&m, e.path)) return;
        },
        S.IFCHR, S.IFBLK, S.IFIFO => |k| {
            m.kind = switch (k) {
                S.IFCHR => '3',
                S.IFBLK => '4',
                else => '6',
            };
            m.major = st.rdev_major;
            m.minor = st.rdev_minor;
            tell(&m, e.path);
            if (!header(&m, e.path)) return;
        },
        else => return c.problem("{f}: Unknown file type; file ignored", .{c.sh(e.path)}),
    }
    var digest: Digest = @splat(0);
    if (c.remove_files) hasher.final(&digest);
    if (st.nlink > 1) linked.put(core.arena, id, .{ .path = core.dupe(e.path), .digest = digest }) catch core.oom();
    doom(e, digest);
}

fn doom(e: *const core.fs.Walk.Entry, digest: Digest) void {
    if (!c.remove_files) return;
    doomed.append(core.arena, .{ .path = core.dupe(e.path), .dir = current, .st = e.st, .digest = digest }) catch core.oom();
}

/// Remove what is now in the archive, once that is complete and on the disk. `least`
/// is the length it must have, if that is known.
fn removeOriginals(least: u64) void {
    if (!c.remove_files or doomed.items.len == 0) return;
    // After a problem the archive may lack something: then everything stays.
    if (c.status != 0) return core.warn("nothing removed because of the problems above", .{});
    sys.fchdir(home) catch |e| return c.failure(".", "Cannot change to", e);
    const name = c.archive.?;
    settle(name, least) catch |e| {
        c.failure(name, "Cannot make sure that the archive is on the disk", e);
        return core.warn("nothing removed", .{});
    };
    // A signal waits until the file being removed is gone or has its name back.
    core.moved.holdSignals();
    defer core.moved.releaseSignals();
    // Where macOS keeps the attributes of "f" in a file "._f", those two are one.
    var places: std.StringHashMapUnmanaged(usize) = .empty;
    if (!sys.is_linux) for (doomed.items, 0..) |d, i| places.put(core.arena, placeKey(d.dir, d.path), i) catch core.oom();
    var in: usize = 0;
    for (doomed.items, 0..) |d, i| {
        if (core.moved.interrupted()) return;
        while (in < d.dir) {
            in += 1;
            sys.chdir(c.dirs.items[in]) catch |e| return c.failure(c.dirs.items[in], "Cannot change to", e);
        }
        if (doomed.items[i].done) continue;
        // One that belongs to another waits for it.
        if (ownerOf(d.path)) |owner| if (places.contains(placeKey(d.dir, owner))) continue;
        // Somebody's own file with such a name would be deleted along with this one, so it
        // goes first, once it is known to be in the archive as it is.
        if (foreignBeside(d.path)) |path| if (places.get(placeKey(d.dir, path))) |m| {
            if (!doomed.items[m].done) removeOne(&doomed.items[m]);
        };
        removeOne(&doomed.items[i]);
        // A companion can have one, too.
        var last = i;
        while (companionPath(doomed.items[last].path)) |path| {
            const mate = places.get(placeKey(d.dir, path)) orelse break;
            if (!doomed.items[mate].done) removeCompanion(&doomed.items[mate], &doomed.items[last]);
            last = mate;
        }
    }
}

/// The path of "._f" if that is not the file in which macOS keeps the attributes of "f",
/// although the disk has no other place for them: then macOS says that it has no data.
fn foreignBeside(path: []const u8) ?[]const u8 {
    const beside = companionPath(path) orelse return null;
    var names: [65536]u8 = undefined;
    _ = core.attrs.extra(path, &names) catch |e| return if (e == error.ENODATA) beside else null;
    return null;
}

/// Remove what held the attributes of `owner`, which has had its turn.
fn removeCompanion(d: *Doomed, owner: *const Doomed) void {
    if (sys.statAt(sys.cwd, d.path, .nofollow)) |_| {
        // It stays with a file that stays, and that one has been reported.
        if (core.moved.holdsAttributes(d.path, owner.path)) return;
    } else |e| {
        // It went with its file, and the archive has it.
        if (e == error.ENOENT and owner.gone) return;
    }
    removeOne(d);
}

fn placeKey(dir: usize, path: []const u8) []const u8 {
    return std.fmt.allocPrint(core.arena, "{d} {s}", .{ dir, std.mem.trimEnd(u8, path, "/") }) catch core.oom();
}

/// For "x/._f" the path "x/f"; null for other names, and everywhere but on macOS.
fn ownerOf(path: []const u8) ?[]const u8 {
    const k = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    const name = core.moved.companionOf(path[k..]) orelse return null;
    return std.mem.concat(core.arena, u8, &.{ path[0..k], name }) catch core.oom();
}

/// For "x/f" the path "x/._f"; null but on macOS.
fn companionPath(path: []const u8) ?[]const u8 {
    if (sys.is_linux) return null;
    const p = std.mem.trimEnd(u8, path, "/");
    const k = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0;
    return std.mem.concat(core.arena, u8, &.{ p[0..k], "._", p[k..] }) catch core.oom();
}

fn removeOne(d: *Doomed) void {
    d.done = true;
    const now = sys.statAt(sys.cwd, d.path, .nofollow) catch |e| {
        c.failure(d.path, "Cannot stat", e);
        return;
    };
    // Taken before the attributes are looked at: whatever is added later shows when
    // the file has been set aside.
    const mark = markOf(d) catch |e| {
        c.failure(d.path, "Cannot read the attributes", e);
        return;
    };
    var names: [65536]u8 = undefined;
    const extra = core.attrs.extra(d.path, &names) catch |e| none: {
        // On a disk without attributes macOS refuses to tell those of such a file: it
        // gives it none.
        if (e == error.EPERM and ownerOf(d.path) != null) break :none null;
        c.failure(d.path, "Cannot read the attributes", e);
        return;
    };
    if (extra) |x| {
        c.problem("{f}: not removed, as the archive does not hold all of it: {s}", .{ c.sh(d.path), x });
        return;
    }
    if (d.st.isDir()) {
        if (!now.isDir() or !now.same(d.st)) {
            c.problem("{f}: replaced while we read it; not removed", .{c.sh(d.path)});
        } else if (!isEmpty(d.path)) {
            c.failure(d.path, "Cannot rmdir", error.ENOTEMPTY);
        } else takeAway(d, now, mark, "Cannot rmdir");
        return;
    }
    // Removing one name of a file changes the ctime that its other names show.
    const same = now.same(d.st) and now.size == d.st.size and now.mtime.order(d.st.mtime) == .eq and
        (d.st.nlink > 1 or now.ctime.order(d.st.ctime) == .eq);
    if (!same or !asArchived(d)) {
        c.problem("{f}: changed since it was read; not removed", .{c.sh(d.path)});
        return;
    }
    takeAway(d, now, mark, "Cannot unlink");
}

fn markOf(d: *const Doomed) sys.Error!?core.attrs.Mark {
    if (!d.st.isReg() and !d.st.isDir()) return null;
    const fd = try sys.open(d.path, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    return try core.attrs.mark(fd);
}

fn takeAway(d: *Doomed, now: sys.Stat, mark: ?core.attrs.Mark, comptime what: []const u8) void {
    const gone = core.moved.take(sys.cwd, d.path, now, .{ .st = now, .dst = "", .mark = mark }) catch |e|
        return c.failure(d.path, what, e);
    if (!gone) c.problem("{f}: changed just before its removal; not removed", .{c.sh(d.path)});
    d.gone = gone;
}

/// Whether a directory is empty, so that one that stays need not be set aside.
fn isEmpty(path: []const u8) bool {
    var d = sys.Dir.open(sys.cwd, path, .nofollow) catch return true;
    defer d.deinit();
    while (d.next() catch return true) |e| {
        if (!std.mem.eql(u8, e.name, ".") and !std.mem.eql(u8, e.name, "..")) return false;
    }
    return true;
}

/// Whether a file, read once more, holds what went into the archive.
fn asArchived(d: *const Doomed) bool {
    var h: std.crypto.hash.Blake3 = .init(.{});
    var buf: [65536]u8 = undefined;
    if (d.st.isLink()) {
        h.update(sys.readlinkAt(sys.cwd, d.path, buf[0..4096]) catch return false);
    } else if (d.st.isReg()) {
        const fd = sys.open(d.path, .{ .nofollow = true, .nonblock = true }) catch return false;
        defer sys.close(fd);
        const before = sys.fstat(fd) catch return false;
        if (!before.same(d.st)) return false;
        while (true) {
            const n = sys.read(fd, &buf) catch return false;
            if (n == 0) break;
            h.update(buf[0..n]);
        }
        const after = sys.fstat(fd) catch return false;
        if (after.ctime.order(before.ctime) != .eq or after.mtime.order(before.mtime) != .eq) return false;
    } else return true;
    var digest: Digest = undefined;
    h.final(&digest);
    return std.mem.eql(u8, &digest, &d.digest);
}

/// Flush the archive and the directory that names it, and check that it is the file
/// that was written.
fn settle(name: []const u8, least: u64) sys.Error!void {
    const fd = if (std.mem.eql(u8, name, "-")) 1 else try sys.open(name, .{ .nofollow = false });
    defer if (fd != 1) sys.close(fd);
    try sys.flushDrive(fd);
    const st = try sys.fstat(fd);
    const written = archive.current() orelse return error.EIO;
    if (!st.same(written) or st.size < @max(least, 1)) return error.EIO;
    // Written to by a program that does not ask for the lock.
    if (change_done and !unchanged(st, archive.self.?)) return error.EIO;
    if (fd == 1) return;
    try sys.flushDir(core.fs.dirName(name));
}

/// Dump a regular file. False when it is not in the archive.
fn regular(e: *const core.fs.Walk.Entry, m: *Member) bool {
    const fd = sys.openAt(e.dir, e.name, .{ .nofollow = !e.followed, .nonblock = true }) catch |x| {
        if (c.ignore_failed_read) {
            core.warn("{f}: Warning: Cannot open: {s}", .{ c.sh(e.path), core.errno.message(x) });
        } else c.failure(e.path, "Cannot open", x);
        return false;
    };
    defer sys.close(fd);
    const st = sys.fstat(fd) catch |x| {
        c.failure(e.path, "Cannot stat", x);
        return false;
    };
    if (!st.same(e.st) or !st.isReg()) {
        c.problem("{f}: File was replaced while we read it; not dumped", .{c.sh(e.path)});
        return false;
    }
    m.size = st.size;
    m.stored = st.size;
    if (c.sparse and c.kind == .gnu and st.blocks * 512 < st.size) {
        if (holes(fd, st.size, st.blocks)) |map| {
            m.map = map;
            m.kind = 'S';
            m.stored = 0;
            for (map) |s| m.stored += s.len;
        }
    }
    tell(m, e.path);
    if (!header(m, e.path)) return false;
    const whole = [1]format.Segment{.{ .offset = 0, .len = st.size }};
    var at: u64 = 0;
    for (m.map orelse &whole) |s| {
        if (m.map != null) _ = sys.seek(fd, @intCast(s.offset), .set) catch {};
        blank(s.offset - at);
        copy(fd, s.len, e.path);
        at = s.offset + s.len;
    }
    blank(st.size - at);
    out.padding(m.stored);
    const now = sys.fstat(fd) catch return true;
    if (now.size != st.size or now.mtime.order(st.mtime) != .eq or now.ctime.order(st.ctime) != .eq) {
        core.warn("{f}: file changed as we read it", .{c.sh(e.path)});
        c.differs(1);
        // What is in the archive may not be the last version.
        if (c.remove_files) return false;
    }
    return true;
}

/// Whether a member was filled up with zeros.
var incomplete = false;

/// Copy exactly `n` bytes, as the header has promised them.
fn copy(fd: sys.fd_t, n: u64, path: []const u8) void {
    var left = n;
    var buf: [65536]u8 = undefined;
    while (left > 0) {
        const k = sys.read(fd, buf[0..@intCast(@min(left, buf.len))]) catch |x| {
            c.failure(path, "Read error", x);
            incomplete = true;
            return out.zeros(left);
        };
        if (k == 0) {
            core.warn("{f}: File shrank by {d} bytes; padding with zeros", .{ c.sh(path), left });
            incomplete = true;
            c.differs(1);
            return out.zeros(left);
        }
        out.put(buf[0..k]);
        if (c.remove_files) hasher.update(buf[0..k]);
        left -= k;
    }
}

/// Count a hole, which the archive has only as a gap, among the contents.
fn blank(n: u64) void {
    if (!c.remove_files) return;
    const z: [65536]u8 = @splat(0);
    var left = n;
    while (left > 0) {
        const k: usize = @intCast(@min(left, z.len));
        hasher.update(z[0..k]);
        left -= k;
    }
}

/// The parts of a file that are not zeros, found by reading it.
fn findData(fd: sys.fd_t, size: u64) ?[]const format.Segment {
    var list: std.ArrayListUnmanaged(format.Segment) = .empty;
    defer _ = sys.seek(fd, 0, .set) catch {};
    const unit = 4096;
    var buf: [16 * unit]u8 = undefined;
    var at: u64 = 0;
    while (at < size) {
        const n = sys.readFull(fd, buf[0..@intCast(@min(buf.len, size - at))]) catch return null;
        if (n == 0) return null;
        var i: usize = 0;
        while (i < n) : (i += unit) {
            const part = buf[i..@min(i + unit, n)];
            if (std.mem.allEqual(u8, part, 0)) continue;
            if (list.items.len > 0) {
                const last = &list.items[list.items.len - 1];
                if (last.offset + last.len == at + i) {
                    last.len += part.len;
                    continue;
                }
            }
            list.append(core.arena, .{ .offset = at + i, .len = part.len }) catch core.oom();
        }
        at += n;
    }
    // An empty part at the end records where the file ends.
    list.append(core.arena, .{ .offset = size, .len = 0 }) catch core.oom();
    return list.items;
}

/// The parts of a file that hold data, or null if that cannot be told.
fn holes(fd: sys.fd_t, size: u64, blocks: u64) ?[]const format.Segment {
    // macOS reports a file that it keeps compressed as one large hole, and ZFS has
    // reported data just written as holes. Before anything is removed, and on macOS
    // always, only the contents themselves count.
    if (!sys.is_linux or c.remove_files) return findData(fd, size);
    var list: std.ArrayListUnmanaged(format.Segment) = .empty;
    var at: u64 = 0;
    while (at < size) {
        const d = sys.seek(fd, @intCast(at), .data) catch |e| {
            if (e == error.ENXIO) break;
            _ = sys.seek(fd, 0, .set) catch {};
            return null;
        };
        const h = sys.seek(fd, @intCast(d), .hole) catch return null;
        if (d >= size) break;
        const end = @min(h, size);
        list.append(core.arena, .{ .offset = d, .len = end - d }) catch core.oom();
        at = end;
    }
    // A file without data should not occupy any space either.
    if (list.items.len == 0 and blocks > 0) {
        _ = sys.seek(fd, 0, .set) catch {};
        return null;
    }
    // An empty part at the end records where the file ends.
    list.append(core.arena, .{ .offset = size, .len = 0 }) catch core.oom();
    return list.items;
}

// ── Changing an archive ─────────────────────────────────────────────────────

// An archive is never changed in place. The new one is written beside it, flushed,
// and takes its name: whatever goes wrong before that, the old one is still whole.

const Change = struct {
    /// Without links, as those are to stay.
    path: []const u8,
    fd: sys.fd_t = -1,
    /// The archive as it was opened; null when there was none.
    old: ?sys.Stat = null,
    /// Where its last member ends.
    end: u64 = 0,
    temp: []const u8 = "",
    new: sys.fd_t = -1,
};
var change: Change = undefined;
/// Set once the new archive has its name.
var change_done = false;
/// The temporary file, while there is one.
var temporary: ?[]const u8 = null;

fn dropTemporary() void {
    if (temporary) |t| {
        sys.unlinkAt(sys.cwd, t) catch {};
        core.warn("{f}: not changed", .{c.sh(c.archive.?)});
    }
    temporary = null;
}

fn onSignal(n: c_int) callconv(.c) void {
    if (temporary) |t| sys.unlinkAt(sys.cwd, t) catch {};
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

fn unchanged(a: sys.Stat, b: sys.Stat) bool {
    return a.same(b) and core.moved.unchanged(a, b) and a.ctime.order(b.ctime) == .eq;
}

/// On FAT and exFAT macOS replaces and deletes "._f" along with "f", even if it is
/// somebody's own file. No archive takes such a name.
fn keepBeside(exists: bool) void {
    const other = core.moved.besideOther(sys.cwd, change.path) catch |e| replaceFailed("Cannot look at the file beside it", e) orelse return;
    // What is left of a file that is gone holds nobody's text.
    if (!exists and core.moved.isLeftOver(other)) return;
    c.fatal("{f}: Cannot replace: macOS would delete {f} with it, which is a file of its own", .{ c.sh(c.archive.?), c.sh(other) });
}

/// Open the archive to be changed, keep others from changing it, and see that all of
/// it makes sense. `each` hears of every member.
fn openOld(each: ?*const fn (*const Member, u64, u64) void) void {
    const given = c.archive.?;
    if (std.mem.eql(u8, given, "-")) c.fatal("An archive on standard output cannot be changed", .{});
    if (c.compression != .none) c.fatal("Cannot update compressed archives", .{});
    change = .{ .path = core.fs.canonical(given, .all_but_last, false) catch |e| c.fatal("{f}: Cannot open: {s}", .{ c.sh(given), core.errno.message(e) }) };
    while (true) {
        const fd = sys.open(change.path, .{ .nonblock = true }) catch |e| {
            if (e == error.ENOENT and c.op != .delete) return keepBeside(false);
            c.fatal("{f}: Cannot open: {s}", .{ c.sh(given), core.errno.message(e) });
        };
        const st = sys.fstat(fd) catch |e| c.fatal("{f}: Cannot stat: {s}", .{ c.sh(given), core.errno.message(e) });
        if (!st.isReg()) c.fatal("{f}: only an archive that is a regular file can be changed", .{c.sh(given)});
        // Replacing it takes no permission to write it, but should.
        sys.access(sys.cwd, change.path, .{ .w = true }) catch |e| c.fatal("{f}: Cannot open: {s}", .{ c.sh(given), core.errno.message(e) });
        if (!sys.darwinMayDelete(change.path) or !sys.darwinMayDeleteIn(core.fs.dirName(change.path)))
            c.fatal("{f}: Cannot replace: it may not be renamed or deleted", .{c.sh(given)});
        keepBeside(true);
        sys.lock(fd, false) catch |e| if (e == error.EAGAIN) {
            core.warn("{f}: waiting for another program to finish with it", .{c.sh(given)});
            sys.lock(fd, true) catch {};
        };
        // Whoever had it may have put a new one in its place, or written to it.
        const now = sys.stat(change.path) catch null;
        const held = sys.fstat(fd) catch st;
        if (now == null or !now.?.same(st)) {
            sys.close(fd);
            continue;
        }
        change.fd = fd;
        change.old = held;
        break;
    }
    archive.self = change.old;
    change.end = scan(change.fd, given, each);
    if (format.globals.any and c.op != .delete)
        c.fatal("{f}: has attributes for all members that follow, which would apply to new ones, too; not changed", .{c.sh(given)});
}

/// Read an archive to its end, which nothing but zeros may follow. Returns where its
/// members end.
fn scan(fd: sys.fd_t, name: []const u8, each: ?*const fn (*const Member, u64, u64) void) u64 {
    format.forgetGlobals();
    var in: format.Input = .init(fd);
    const head = in.fill(format.block) catch |e| archive.inputFailed(&in, e);
    if (head.len > 0 and !format.isZero(head) and !(head.len == format.block and format.valid(head[0..format.block]))) {
        const packed_ = std.mem.startsWith(u8, head, "\x1f\x8b") or std.mem.startsWith(u8, head, "BZh") or
            std.mem.startsWith(u8, head, "\xfd7zXZ") or std.mem.startsWith(u8, head, "\x28\xb5\x2f\xfd");
        if (packed_) c.fatal("{f}: Cannot update compressed archives", .{c.sh(name)});
        c.fatal("{f}: This does not look like a tar archive", .{c.sh(name)});
    }
    var end: u64 = 0;
    while (true) {
        const step = format.next(&in) catch |e| {
            core.warn("{f}: not changed, as the archive cannot be read to its end", .{c.sh(name)});
            archive.inputFailed(&in, e);
        };
        switch (step) {
            .invalid => c.fatal("{f}: damaged at block {d}; nothing changed", .{ c.sh(name), end / format.block }),
            .end => return end,
            .zero => break,
            .member => |m| {
                var held = m;
                held.name = core.dupe(m.name);
                held.link = core.dupe(m.link);
                in.finish() catch |e| archive.inputFailed(&in, e);
                if (each) |f| f(&held, end, in.pos);
                end = in.pos;
            },
        }
    }
    // Another archive, or members after a damaged header, can follow a block of zeros.
    while (in.next() catch @as(?*const format.Block, &@splat(1))) |b| {
        if (!format.isZero(b)) c.fatal("{f}: there is data after the end mark at block {d}, which would be lost; nothing changed", .{ c.sh(name), end / format.block });
    }
    return end;
}

/// Begin the new archive beside the old one.
fn beginNew() void {
    inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
    const folder = core.fs.dirName(change.path);
    while (true) {
        var r: [8]u8 = undefined;
        sys.random(&r) catch |e| c.fatal("Cannot choose a temporary name: {s}", .{core.errno.message(e)});
        change.temp = core.join(folder, std.fmt.allocPrint(core.arena, ".ztar-{x:0>16}", .{std.mem.readInt(u64, &r, .little)}) catch core.oom());
        change.new = sys.open(change.temp, .{ .mode = .rw, .create = true, .excl = true, .perm = 0o600 }) catch |e| {
            if (e == error.EEXIST) continue;
            c.fatal("{f}: Cannot create a new archive beside it: {s}", .{ c.sh(c.archive.?), core.errno.message(e) });
        };
        break;
    }
    temporary = change.temp;
    core.at_exit = &dropTemporary;
    out = archive.output(change.new);
}

fn orNumber(name: []const u8, id: u32) []const u8 {
    return if (name.len > 0) name else std.fmt.allocPrint(core.arena, "{d}", .{id}) catch core.oom();
}

fn replaceFailed(comptime what: []const u8, e: anyerror) noreturn {
    c.fatal("{f}: " ++ what ++ ": {s}", .{ c.sh(c.archive.?), core.errno.message(e) });
}

/// Give the new archive all that the old one had besides its contents, and its name.
fn commit() void {
    out.finish();
    const fd = change.new;
    if (change.old) |o| {
        if (!(core.attrs.copy(change.fd, fd, .contents) catch |e| replaceFailed("Cannot copy its attributes", e)))
            c.fatal("{f}: Cannot copy all of its attributes", .{c.sh(c.archive.?)});
        sys.fchown(fd, o.uid, o.gid) catch sys.fchown(fd, sys.keep, o.gid) catch {};
        const mine = sys.fstat(fd) catch |e| replaceFailed("Cannot stat", e);
        if (mine.uid != o.uid) {
            core.warn("{f}: warning: it belonged to {s} and now belongs to {s}", .{ c.sh(c.archive.?), orNumber(c.userName(o.uid), o.uid), orNumber(c.userName(mine.uid), mine.uid) });
        } else if (mine.gid != o.gid)
            core.warn("{f}: warning: its group was {s} and is now {s}", .{ c.sh(c.archive.?), orNumber(c.groupName(o.gid), o.gid), orNumber(c.groupName(mine.gid), mine.gid) });
        sys.fchmod(fd, o.mode & 0o777) catch |e| replaceFailed("Cannot change mode", e);
        if (!(core.attrs.copy(change.fd, fd, .rules) catch |e| replaceFailed("Cannot copy its access rules", e)))
            core.warn("{f}: warning: its access rules are not kept", .{c.sh(c.archive.?)});
        if (o.nlink > 1) core.warn("{f}: warning: its other names keep the old version", .{c.sh(c.archive.?)});
    } else {
        const mask = sys.umask(0);
        _ = sys.umask(mask);
        sys.fchmod(fd, 0o666 & ~mask) catch |e| replaceFailed("Cannot change mode", e);
    }
    sys.flushDrive(fd) catch |e| replaceFailed("Cannot write", e);
    // Others that want to change it wait from the moment it has the name.
    sys.lock(fd, false) catch {};
    if (change.old) |o| {
        const now = sys.stat(change.path) catch |e| replaceFailed("Cannot stat", e);
        const read = sys.fstat(change.fd) catch |e| replaceFailed("Cannot stat", e);
        if (!unchanged(now, o) or !unchanged(read, o)) c.fatal("{f}: changed or replaced by another program meanwhile", .{c.sh(c.archive.?)});
        sys.renameAt(sys.cwd, change.temp, sys.cwd, change.path, .replace) catch |e| replaceFailed("Cannot rename", e);
    } else sys.renameAt(sys.cwd, change.temp, sys.cwd, change.path, .noreplace) catch |e| switch (e) {
        error.ENOSYS, error.EINVAL => {
            if (sys.lstat(change.path)) |_| replaceFailed("Cannot create", error.EEXIST) else |_| {}
            sys.renameAt(sys.cwd, change.temp, sys.cwd, change.path, .replace) catch |x| replaceFailed("Cannot rename", x);
        },
        error.EEXIST => c.fatal("{f}: created by another program meanwhile", .{c.sh(c.archive.?)}),
        else => replaceFailed("Cannot rename", e),
    };
    temporary = null;
    change_done = true;
    core.at_exit = null;
    archive.self = sys.fstat(fd) catch null;
    archive.held = fd;
    const folder = core.fs.dirName(change.path);
    sys.flushDir(folder) catch |e| if (e == error.EACCES) core.unflushed(folder) else c.failure(c.archive.?, "Changed, but the folder cannot be flushed", e);
}

fn newest(m: *const Member, _: u64, _: u64) void {
    const e = times.getOrPut(core.arena, std.mem.trimEnd(u8, m.name, "/")) catch core.oom();
    if (!e.found_existing or e.value_ptr.order(m.mtime) == .lt) e.value_ptr.* = m.mtime;
}

pub fn append() void {
    start();
    openOld(if (c.op == .update) &newest else null);
    beginNew();
    if (change.old != null) copyRange(change.fd, 0, change.end);
    addAll();
    // Extracting would put such a member in the place of an older one that is whole.
    if (incomplete) c.fatal("{f}: not written, as a file could not be read to its end", .{c.sh(c.archive.?)});
    if (change.old != null and out.total == change.end) {
        // Nothing was newer.
        sys.unlinkAt(sys.cwd, change.temp) catch {};
        temporary = null;
        core.at_exit = null;
        return;
    }
    goHome();
    commit();
    removeOriginals(out.total);
}

/// Back to where the program began; the paths of `change` are absolute.
fn goHome() void {
    if (c.remove_files) sys.fchdir(home) catch |e| c.fatal("Cannot change to the first directory: {s}", .{core.errno.message(e)});
}

const Source = struct { fd: sys.fd_t, st: sys.Stat, end: u64, name: []const u8 };

/// Append the members of other archives.
pub fn concatenate() void {
    start();
    openOld(null);
    var sources: std.ArrayListUnmanaged(Source) = .empty;
    // All are read before anything is written: a bad one changes nothing.
    for (c.names.items, 1..) |n, i| {
        const fd = sys.open(n.text, .{ .nonblock = true }) catch |e| c.fatal("{f}: Cannot open: {s}", .{ c.sh(n.text), core.errno.message(e) });
        const st = sys.fstat(fd) catch |e| c.fatal("{f}: Cannot stat: {s}", .{ c.sh(n.text), core.errno.message(e) });
        if (!st.isReg()) c.fatal("{f}: not a regular file", .{c.sh(n.text)});
        if (change.old) |o| if (st.same(o)) c.fatal("{f}: archive cannot contain itself; not added", .{c.sh(n.text)});
        const end = scan(fd, n.text, null);
        if (format.globals.any and i < c.names.items.len)
            c.fatal("{f}: has attributes for all members that follow, so it can only be the last", .{c.sh(n.text)});
        sources.append(core.arena, .{ .fd = fd, .st = st, .end = end, .name = n.text }) catch core.oom();
    }
    beginNew();
    if (change.old != null) copyRange(change.fd, 0, change.end);
    for (sources.items) |s| {
        copyRange(s.fd, 0, s.end);
        const now = sys.fstat(s.fd) catch |e| c.fatal("{f}: Cannot stat: {s}", .{ c.sh(s.name), core.errno.message(e) });
        if (!unchanged(now, s.st)) c.fatal("{f}: changed while it was read", .{c.sh(s.name)});
        sys.close(s.fd);
    }
    commit();
}

fn copyRange(fd: sys.fd_t, from: u64, to: u64) void {
    _ = sys.seek(fd, @intCast(from), .set) catch |e| c.fatal("Cannot seek: {s}", .{core.errno.message(e)});
    var buf: [65536]u8 = undefined;
    var left = to - from;
    while (left > 0) {
        const n = sys.read(fd, buf[0..@intCast(@min(left, buf.len))]) catch |e| c.fatal("Cannot read: {s}", .{core.errno.message(e)});
        if (n == 0) c.fatal("Unexpected EOF in archive", .{});
        out.put(buf[0..n]);
        left -= n;
    }
}

const Range = struct { from: u64, to: u64 };
var keep: std.ArrayListUnmanaged(Range) = .empty;
var any_deleted = false;
/// Members that have contents of their own and stay so far, for the links to them.
var contents: std.StringHashMapUnmanaged(void) = .empty;
var orphan: ?struct { link: []const u8, to: []const u8 } = null;
var global_lost = false;

fn choose(m: *const Member, from: u64, to: u64) void {
    const n = c.wanted(m.name);
    if (n) |x| {
        x.seen = true;
        any_deleted = true;
        if (format.globals.last) global_lost = true;
        return;
    }
    keep.append(core.arena, .{ .from = from, .to = to }) catch core.oom();
    if (m.kind == '1') {
        // Its contents are those of an earlier member.
        if (orphan == null and !contents.contains(m.link) and deleted.contains(m.link)) orphan = .{ .link = m.name, .to = m.link };
    }
    contents.put(core.arena, m.name, {}) catch core.oom();
}

/// Names of members that go.
var deleted: std.StringHashMapUnmanaged(void) = .empty;

fn chooseAndNote(m: *const Member, from: u64, to: u64) void {
    const before = keep.items.len;
    choose(m, from, to);
    if (keep.items.len == before) deleted.put(core.arena, m.name, {}) catch core.oom();
}

/// Take members out.
pub fn delete() void {
    start();
    openOld(&chooseAndNote);
    c.unmatched();
    if (!any_deleted) return;
    if (orphan) |o| c.fatal("{f}: is a link to {f}, whose contents would be lost; delete both or neither. {f}: not changed", .{ c.sh(o.link), c.sh(o.to), c.sh(c.archive.?) });
    if (global_lost) c.fatal("{f}: attributes for all later members stand before one that is to go; not changed", .{c.sh(c.archive.?)});
    beginNew();
    for (keep.items) |r| copyRange(change.fd, r.from, r.to);
    commit();
}
