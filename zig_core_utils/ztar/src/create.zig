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
const Doomed = struct { path: []const u8, dir: usize, st: sys.Stat, digest: Digest };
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
    if (archive.self) |s| if (s.isReg() and st.same(s)) {
        core.warn("{f}: archive cannot contain itself; not dumped", .{c.sh(e.path)});
        return;
    };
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
    var in: usize = 0;
    for (doomed.items) |d| {
        if (core.moved.interrupted()) return;
        while (in < d.dir) {
            in += 1;
            sys.chdir(c.dirs.items[in]) catch |e| return c.failure(c.dirs.items[in], "Cannot change to", e);
        }
        const now = sys.statAt(sys.cwd, d.path, .nofollow) catch |e| {
            c.failure(d.path, "Cannot stat", e);
            continue;
        };
        // Taken before the attributes are looked at: whatever is added later shows when
        // the file has been set aside.
        const mark = markOf(&d) catch |e| {
            c.failure(d.path, "Cannot read the attributes", e);
            continue;
        };
        var names: [65536]u8 = undefined;
        const extra = core.attrs.extra(d.path, &names) catch |e| {
            c.failure(d.path, "Cannot read the attributes", e);
            continue;
        };
        if (extra) |x| {
            c.problem("{f}: not removed, as the archive does not hold all of it: {s}", .{ c.sh(d.path), x });
            continue;
        }
        if (d.st.isDir()) {
            if (!now.isDir() or !now.same(d.st)) {
                c.problem("{f}: replaced while we read it; not removed", .{c.sh(d.path)});
            } else if (!isEmpty(d.path)) {
                c.failure(d.path, "Cannot rmdir", error.ENOTEMPTY);
            } else takeAway(&d, now, mark, "Cannot rmdir");
            continue;
        }
        // Removing one name of a file changes the ctime that its other names show.
        const same = now.same(d.st) and now.size == d.st.size and now.mtime.order(d.st.mtime) == .eq and
            (d.st.nlink > 1 or now.ctime.order(d.st.ctime) == .eq);
        if (!same or !asArchived(&d)) {
            c.problem("{f}: changed since it was read; not removed", .{c.sh(d.path)});
            continue;
        }
        takeAway(&d, now, mark, "Cannot unlink");
    }
}

fn markOf(d: *const Doomed) sys.Error!?core.attrs.Mark {
    if (!d.st.isReg() and !d.st.isDir()) return null;
    const fd = try sys.open(d.path, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    return try core.attrs.mark(fd);
}

fn takeAway(d: *const Doomed, now: sys.Stat, mark: ?core.attrs.Mark, comptime what: []const u8) void {
    const gone = core.moved.take(sys.cwd, d.path, now, .{ .st = now, .dst = "", .mark = mark }) catch |e|
        return c.failure(d.path, what, e);
    if (!gone) c.problem("{f}: changed just before its removal; not removed", .{c.sh(d.path)});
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
    if (archive.self == null or !st.same(archive.self.?) or st.size < @max(least, 1)) return error.EIO;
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

/// Copy exactly `n` bytes, as the header has promised them.
fn copy(fd: sys.fd_t, n: u64, path: []const u8) void {
    var left = n;
    var buf: [65536]u8 = undefined;
    while (left > 0) {
        const k = sys.read(fd, buf[0..@intCast(@min(left, buf.len))]) catch |x| {
            c.failure(path, "Read error", x);
            return out.zeros(left);
        };
        if (k == 0) {
            core.warn("{f}: File shrank by {d} bytes; padding with zeros", .{ c.sh(path), left });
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

/// Open an archive for changes and find where its members end.
fn openForUpdate() struct { fd: sys.fd_t, end: u64 } {
    const name = c.archive.?;
    if (std.mem.eql(u8, name, "-")) c.fatal("An archive on standard output cannot be changed", .{});
    if (c.compression != .none) c.fatal("Cannot update compressed archives", .{});
    const fd = sys.open(name, .{ .mode = .rw, .create = c.op != .delete }) catch |e|
        c.fatal("{f}: Cannot open: {s}", .{ c.sh(name), core.errno.message(e) });
    const st = sys.fstat(fd) catch |e| c.fatal("{f}: Cannot stat: {s}", .{ c.sh(name), core.errno.message(e) });
    if (!st.isReg()) c.fatal("{f}: only an archive that is a regular file can be changed", .{c.sh(name)});
    archive.self = st;
    if (c.op == .delete) return .{ .fd = fd, .end = 0 };
    var in: format.Input = .init(fd);
    const head = in.fill(format.block) catch |e| archive.inputFailed(&in, e);
    if (head.len > 0 and !format.isZero(head) and !(head.len == format.block and format.valid(head[0..format.block]))) {
        const gz = std.mem.startsWith(u8, head, "\x1f\x8b") or std.mem.startsWith(u8, head, "BZh") or
            std.mem.startsWith(u8, head, "\xfd7zXZ") or std.mem.startsWith(u8, head, "\x28\xb5\x2f\xfd");
        if (gz) c.fatal("Cannot update compressed archives", .{});
        c.fatal("This does not look like a tar archive", .{});
    }
    var end: u64 = 0;
    while (true) {
        const step = format.next(&in) catch |e| archive.inputFailed(&in, e);
        switch (step) {
            // Writing after damage would hide it, or bury what is behind it.
            .invalid => c.fatal("The archive is damaged at block {d}; not changed", .{end / format.block}),
            .zero, .end => return .{ .fd = fd, .end = end },
            .member => |m| {
                if (c.op == .update) {
                    const key = core.dupe(std.mem.trimEnd(u8, m.name, "/"));
                    times.put(core.arena, key, m.mtime) catch core.oom();
                }
                in.finish() catch |e| archive.inputFailed(&in, e);
                end = in.pos;
            },
        }
    }
}

/// Go on writing at `end`, keeping the record boundaries.
fn resumeAt(fd: sys.fd_t, end: u64) void {
    out = archive.output(fd);
    const part = end % out.buf.len;
    _ = sys.seek(fd, @intCast(end - part), .set) catch |e| c.fatal("Cannot seek: {s}", .{core.errno.message(e)});
    out.end = sys.readFull(fd, out.buf[0..@intCast(part)]) catch |e| c.fatal("Cannot read: {s}", .{core.errno.message(e)});
    out.total = end;
    _ = sys.seek(fd, @intCast(end - part), .set) catch |e| c.fatal("Cannot seek: {s}", .{core.errno.message(e)});
}

fn finishUpdate(fd: sys.fd_t) void {
    out.finish();
    sys.truncate(fd, out.total) catch |e| c.fatal("Cannot truncate: {s}", .{core.errno.message(e)});
    sys.closeChecked(fd) catch |e| c.fatal("Cannot close: {s}", .{core.errno.message(e)});
}

pub fn append() void {
    start();
    const a = openForUpdate();
    resumeAt(a.fd, a.end);
    addAll();
    finishUpdate(a.fd);
    removeOriginals(out.total);
}

/// Append the members of other archives.
pub fn concatenate() void {
    start();
    const a = openForUpdate();
    resumeAt(a.fd, a.end);
    for (c.names.items) |n| {
        const fd = sys.open(n.text, .{}) catch |e| {
            c.failure(n.text, "Cannot open", e);
            continue;
        };
        defer sys.close(fd);
        const st = sys.fstat(fd) catch continue;
        if (st.same(archive.self.?)) {
            c.problem("{f}: archive cannot contain itself; not added", .{c.sh(n.text)});
            continue;
        }
        var in: format.Input = .init(fd);
        copyMembers(&in, n.text);
    }
    finishUpdate(a.fd);
}

/// Copy everything up to the end mark, which only following the members finds.
fn copyMembers(in: *format.Input, name: []const u8) void {
    var end: u64 = 0;
    while (true) {
        const step = format.next(in) catch return c.problem("{f}: Unexpected EOF in archive", .{c.sh(name)});
        switch (step) {
            .invalid => return c.problem("{f}: This does not look like a tar archive", .{c.sh(name)}),
            .zero, .end => break,
            .member => {
                in.finish() catch return c.problem("{f}: Unexpected EOF in archive", .{c.sh(name)});
                end = in.pos;
            },
        }
    }
    copyRange(in.fd, 0, end);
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

/// Take members out: those after them move forward, in place.
pub fn delete() void {
    start();
    const a = openForUpdate();
    var in: format.Input = .init(a.fd);
    in.seekable = true;
    const reader = sys.open(c.archive.?, .{}) catch |e| c.fatal("{f}: Cannot open: {s}", .{ c.sh(c.archive.?), core.errno.message(e) });
    out = archive.output(a.fd);
    var from: u64 = 0;
    var any = false;
    // First see that the whole archive makes sense, and what goes.
    const Range = struct { from: u64, to: u64 };
    var keep: std.ArrayListUnmanaged(Range) = .empty;
    while (true) {
        const step = format.next(&in) catch |e| archive.inputFailed(&in, e);
        switch (step) {
            .invalid => c.fatal("The archive is damaged at block {d}; not changed", .{from / format.block}),
            .zero, .end => break,
            .member => |m| {
                const n = c.wanted(m.name);
                if (n) |x| x.seen = true;
                in.finish() catch |e| archive.inputFailed(&in, e);
                if (n == null) keep.append(core.arena, .{ .from = from, .to = in.pos }) catch core.oom() else any = true;
                from = in.pos;
            },
        }
    }
    c.unmatched();
    if (!any) return;
    _ = sys.seek(a.fd, 0, .set) catch |e| c.fatal("Cannot seek: {s}", .{core.errno.message(e)});
    // What is written is never ahead of what is being read.
    for (keep.items) |r| copyRange(reader, r.from, r.to);
    finishUpdate(a.fd);
}
