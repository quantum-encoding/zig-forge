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
    // Its names may be relative to the present directory.
    finishGroup();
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
/// Names are relative to `dir` from `base` on.
var place: ?struct { path: []const u8, dir: sys.fd_t, base: usize } = null;
var place_path: std.ArrayListUnmanaged(u8) = .empty;

fn leavePlace() void {
    if (place) |p| if (p.dir != sys.cwd) {
        // The group still needs it.
        const last = if (group_len > 0) group[group_len - 1].at.dir == p.dir else false;
        if (last) {
            kept[kept_len] = p.dir;
            kept_len += 1;
        } else sys.close(p.dir);
    };
    place = null;
}

const At = struct { dir: sys.fd_t, name: []const u8 };

/// Open the directory that `path` is in, making it if need be.
fn enter(path: []const u8) ?At {
    const p = if (path.len > 1) std.mem.trimEnd(u8, path, "/") else path;
    const k = std.mem.lastIndexOfScalar(u8, p, '/');
    const head = if (k) |i| p[0 .. i + 1] else "";
    if (place) |x| if (std.mem.eql(u8, x.path, head)) return .{ .dir = x.dir, .name = p[x.base..] };
    leavePlace();
    var base: usize = 0;
    const dir = goTo(head, &base) catch |e| {
        if (e != error.Told) c.failure(path, "Cannot open", e);
        return null;
    };
    place_path.clearRetainingCapacity();
    place_path.appendSlice(core.arena, head) catch core.oom();
    place = .{ .path = place_path.items, .dir = dir, .base = base };
    return .{ .dir = dir, .name = if (p.len > base) p[base..] else "." };
}

/// Open directory `path`, making what is missing. Links that were there before, or
/// that the archive holds, are followed; one that takes the place of a directory
/// used earlier is not. `base` is set to where names relative to the result start: it
/// lags behind at directories that may be used but not read.
fn goTo(path: []const u8, base: *usize) (sys.Error || error{Told})!sys.fd_t {
    var dir: sys.fd_t = sys.cwd;
    errdefer if (dir != sys.cwd) sys.close(dir);
    if (path.len > 0 and path[0] == '/') dir = sys.open("/", .{ .directory = true }) catch |e|
        if (crowded(e)) try sys.open("/", .{ .directory = true }) else return e;
    var at: usize = 0;
    while (true) {
        while (at < path.len and path[at] == '/') at += 1;
        if (base.* < at and std.mem.trim(u8, path[base.*..at], "/").len == 0) base.* = at;
        if (at == path.len) return dir;
        at = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        const here: At = .{ .dir = dir, .name = path[base.*..at] };
        var st = sys.statAt(dir, here.name, .nofollow) catch |e| made: {
            if (e != error.ENOENT) return e;
            while (true) {
                sys.mkdirAt(dir, here.name, 0o777 & ~umask | 0o700) catch |m| {
                    if (crowded(m)) continue;
                    if (m != error.EEXIST) return m;
                };
                break;
            }
            break :made try sys.statAt(dir, here.name, .nofollow);
        };
        if (!isDots(here.name)) {
            if (inGroup(path[0..at], st)) {
                finishGroup();
                st = try sys.statAt(dir, here.name, .nofollow);
            }
            var made_link = false;
            if (clashes(here, path[0..at], st)) return error.Told;
            if (st.isLink()) if (spelled.get(spelling(here) orelse "")) |was| {
                if (was == .directory) return error.ELOOP;
                // Existing files are written there, so no link of the archive's leads to them.
                if (was == .link_made and c.old == .overwrite) return error.ELOOP;
                if (was == .link_made) made_link = true;
            };
            use(here, path[0..at], st, made_link);
        }
        const how: sys.Open = .{ .directory = true, .nonblock = true, .nofollow = !st.isLink() };
        const next = sys.openAt(dir, here.name, how) catch |e| {
            if (crowded(e)) {
                at = base.*;
                continue;
            }
            if (e != error.EACCES) return e;
            if (st.isLink()) st = try sys.statAt(dir, here.name, .follow);
            if (!st.isDir()) return e;
            continue;
        };
        if (dir != sys.cwd) sys.close(dir);
        dir = next;
        base.* = at;
    }
}

fn isDots(name: []const u8) bool {
    const b = if (std.mem.lastIndexOfScalar(u8, name, '/')) |k| name[k + 1 ..] else name;
    return b.len == 0 or std.mem.eql(u8, b, ".") or std.mem.eql(u8, b, "..");
}

// ── Names that become one file ──────────────────────────────────────────────

const Id = struct { dev: u64, ino: u64 };
fn idOf(st: sys.Stat) Id {
    return .{ .dev = st.dev(), .ino = st.ino };
}

/// The files and directories that this run has made or used, and under which names:
/// where case or the form of accents does not matter, another member can arrive at one
/// of them by another name, and would destroy it.
var used: std.AutoHashMapUnmanaged(Id, void) = .empty;
/// What names, each after the number of the directory it is in, stood for.
const Kind = enum { directory, link_made, other };
var spelled: std.StringHashMapUnmanaged(Kind) = .empty;
/// Paths by `folded`, for file systems whose file numbers do not last, such as FAT.
var similar: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty;

var key_buffer: std.ArrayListUnmanaged(u8) = .empty;
fn spelling(at: At) ?[]const u8 {
    const dir = (if (at.dir == sys.cwd) sys.stat(".") else sys.fstat(at.dir)) catch return null;
    key_buffer.clearRetainingCapacity();
    key_buffer.appendSlice(core.arena, std.mem.asBytes(&[2]u64{ dir.dev(), dir.ino })) catch core.oom();
    key_buffer.appendSlice(core.arena, at.name) catch core.oom();
    return key_buffer.items;
}

/// `path` with capitals made small and every other character outside ASCII alike.
fn folded(path: []const u8) []const u8 {
    var b = std.ArrayListUnmanaged(u8).initCapacity(core.arena, path.len) catch core.oom();
    for (std.mem.trimEnd(u8, path, "/")) |x| if (x < 0x80) b.appendAssumeCapacity(std.ascii.toLower(x)) else if (x >= 0xc0) b.appendAssumeCapacity(0xff);
    return b.items;
}

/// Remember what is at a name now.
fn use(at: At, path: []const u8, st: sys.Stat, made: bool) void {
    if (isDots(at.name)) return;
    used.put(core.arena, idOf(st), {}) catch core.oom();
    const k = spelling(at) orelse return;
    const e = spelled.getOrPut(core.arena, k) catch core.oom();
    if (!e.found_existing) {
        e.key_ptr.* = core.dupe(k);
        const s = similar.getOrPut(core.arena, folded(path)) catch core.oom();
        if (!s.found_existing) s.value_ptr.* = .empty;
        s.value_ptr.append(core.arena, core.dupe(std.mem.trimEnd(u8, path, "/"))) catch core.oom();
    }
    e.value_ptr.* = if (st.isDir()) .directory else if (st.isLink() and made) .link_made else .other;
}

fn useNow(at: At, path: []const u8) void {
    use(at, path, statOf(at) orelse return, true);
}

/// Whether what is at a name was made or used by this run under another name only.
fn clashes(at: At, path: []const u8, st: sys.Stat) bool {
    if (isDots(at.name)) return false;
    if (spelled.contains(spelling(at) orelse return false)) return false;
    const clash = used.contains(idOf(st)) or other: {
        const p = std.mem.trimEnd(u8, path, "/");
        for ((similar.get(folded(p)) orelse break :other false).items) |o| {
            if (std.mem.eql(u8, o, p)) continue;
            const x = sys.lstat(o) catch continue;
            const y = statOf(at) orelse continue;
            if (x.same(y)) break :other true;
        }
        break :other false;
    };
    if (clash) c.problem("{f}: Not extracted, as in this directory the name means the same file as that of another member", .{c.sh(std.mem.trimEnd(u8, path, "/"))});
    return clash;
}

// ── Replacing ───────────────────────────────────────────────────────────────

/// What is being made to replace something. A signal that ends the program removes it.
var temporary: ?At = null;
var temporary_name: [8192]u8 = undefined;
var watching = false;

fn onSignal(n: c_int) callconv(.c) void {
    for (group[0..group_len]) |g| sys.unlinkAt(g.at.dir, g.temp) catch {};
    dropLate();
    if (temporary) |t| sys.unlinkAt(t.dir, t.name) catch {};
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

// ── The files in which macOS keeps attributes ───────────────────────────────

// On FAT and exFAT macOS keeps the tags of "f" in "._f", and writes that anew when "f" is
// made. Archives from a Mac have "._f" first. So it waits, complete, under a temporary name
// until all else is there; then it tells macOS the tags of "f".

/// `temp` is relative to directory `base` of -C, as `path` is.
const Late = struct { base: usize, path: []const u8, temp: []const u8 };
var late: std.ArrayListUnmanaged(Late) = .empty;
/// Those of `late` that still have their temporary names begin here.
var late_from: usize = 0;

fn dropLate() void {
    for (late.items[@min(late_from, late.items.len)..]) |l| sys.unlinkAt(handles.items[l.base] orelse continue, l.temp) catch {};
}

fn comesLate(at: At) bool {
    const k = if (std.mem.lastIndexOfScalar(u8, at.name, '/')) |i| i + 1 else 0;
    if (core.moved.companionOf(at.name[k..]) == null) return false;
    const fd = if (at.dir == sys.cwd) sys.open(".", .{ .directory = true }) catch return false else at.dir;
    defer if (at.dir == sys.cwd) sys.close(fd);
    const kind = sys.darwinFsType(fd) catch return false;
    const name = std.mem.sliceTo(&kind, 0);
    return std.mem.eql(u8, name, "msdos") or std.mem.eql(u8, name, "exfat");
}

/// Let the finished temporary file wait for the end.
fn joinLate(path: []const u8) void {
    const folder = path[0..if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| k + 1 else 0];
    const t = temporary.?.name;
    const name = t[if (std.mem.lastIndexOfScalar(u8, t, '/')) |k| k + 1 else 0..];
    const temp = std.mem.concat(core.arena, u8, &.{ folder, name }) catch core.oom();
    late.append(core.arena, .{ .base = current.?, .path = core.dupe(path), .temp = temp }) catch core.oom();
    temporary = null;
}

fn finishLate() void {
    for (late.items) |l| {
        enterDir(l.base);
        // Only then is there no temporary name left to remove.
        defer late_from += 1;
        const at = enter(l.path) orelse {
            sys.unlinkAt(sys.cwd, l.temp) catch {};
            continue;
        };
        const k = if (std.mem.lastIndexOfScalar(u8, l.temp, '/')) |i| i + 1 else 0;
        const n = if (std.mem.lastIndexOfScalar(u8, at.name, '/')) |i| i + 1 else 0;
        const t: At = .{ .dir = at.dir, .name = std.mem.concat(core.arena, u8, &.{ at.name[0..n], l.temp[k..] }) catch core.oom() };
        if (rename(t, at, l.path, "Cannot open")) useNow(at, l.path);
    }
    late.clearRetainingCapacity();
    late_from = 0;
}

/// The program gives up: nobody else will know the temporary files.
fn dropAll() void {
    for (group[0..group_len]) |g| {
        sys.unlinkAt(g.at.dir, g.temp) catch {};
    }
    dropLate();
    if (temporary) |t| sys.unlinkAt(t.dir, t.name) catch {};
    if (group_len > 0) core.warn("{d} files that were complete are not extracted; the existing ones stay", .{group_len});
}

/// A new name beside `at`.
fn beside(at: At) At {
    if (!watching) inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    };
    if (!watching) core.at_exit = &dropAll;
    watching = true;
    var r: [8]u8 = undefined;
    sys.random(&r) catch |e| c.fatal("Cannot choose a temporary name: {s}", .{core.errno.message(e)});
    const k = if (std.mem.lastIndexOfScalar(u8, at.name, '/')) |i| i + 1 else 0;
    // macOS makes no file of attributes for one that begins as such.
    const name = std.fmt.bufPrint(&temporary_name, "{s}{s}.ztar-{x:0>16}", .{ at.name[0..k], if (core.moved.companionOf(at.name[k..]) != null) "._" else "", std.mem.readInt(u64, &r, .little) }) catch c.fatal("{f}: {s}", .{ c.sh(at.name), core.errno.message(error.ENAMETOOLONG) });
    return .{ .dir = at.dir, .name = name };
}

fn dropTemporary() void {
    if (temporary) |t| sys.unlinkAt(t.dir, t.name) catch {};
    temporary = null;
}

/// On FAT and exFAT macOS replaces "._f" along with "f", and also when it marks a new "f",
/// even if it is somebody's own file. Then "f" is left as it is, and this says so.
fn wouldTakeAnother(at: At, path: []const u8) bool {
    const new = statOf(at) == null;
    const other = core.moved.besideOther(at.dir, at.name) catch |e| {
        c.failure(path, "Cannot look at the file beside it", e);
        return true;
    } orelse return false;
    // An "f" may follow a "._f" of macOS's, which belongs to it.
    if (new) {
        const p = std.mem.trimEnd(u8, path, "/");
        const folder = p[0..if (std.mem.lastIndexOfScalar(u8, p, '/')) |k| k + 1 else 0];
        const companion = std.mem.concat(core.arena, u8, &.{ folder, "._", p[folder.len..] }) catch core.oom();
        if (core.moved.isLeftOver(companion)) return false;
    }
    c.problem("{f}: not extracted, as macOS would replace {f} with it, which is a file of its own", .{ c.sh(path), c.sh(other) });
    return true;
}

/// Give the finished temporary file its name. What had the name goes only now; a
/// directory only when empty, or with --recursive-unlink.
fn putInPlace(at: At, path: []const u8, comptime what: []const u8) bool {
    defer temporary = null;
    return rename(temporary.?, at, path, what);
}

fn rename(t: At, at: At, path: []const u8, comptime what: []const u8) bool {
    if (wouldTakeAnother(at, path)) {
        sys.unlinkAt(t.dir, t.name) catch {};
        return false;
    }
    leaveLinks(at);
    sys.renameAt(t.dir, t.name, at.dir, at.name, .replace) catch |e| {
        const st = statOf(at);
        const again = if (st != null and st.?.isDir())
            if (clear(at, path)) sys.renameAt(t.dir, t.name, at.dir, at.name, .replace) else error.EEXIST
        else
            e;
        again catch |x| {
            sys.unlinkAt(t.dir, t.name) catch {};
            c.failure(path, what, x);
            return false;
        };
    };
    return true;
}

// ── Replacing in groups ─────────────────────────────────────────────────────

// Waiting for the disk takes longer than all the rest for a small file. So complete
// files that replace others wait under their temporary names, and are flushed and
// renamed together.

const Finished = struct { at: At, path: []const u8, temp: []const u8, fd: sys.fd_t, old: Id, folded: []const u8, dev: u64, ok: bool = true };
var group: [64]Finished = undefined;
var group_len: usize = 0;
/// Fewer where the process may have few files open: names of owners, for one, are
/// looked up in files.
var group_max: usize = 0;
var group_bytes: u64 = 0;
/// Directories that have been left but still hold files of the group.
var kept: [group.len]sys.fd_t = undefined;
var kept_len: usize = 0;

/// Let the temporary file wait, if it is a small one that replaces a file.
fn joinGroup(m: *const Member, fd: sys.fd_t, at: At, path: []const u8) bool {
    const small = 1 << 20;
    if (m.size > small or c.confirm) return false;
    const old = statOf(at) orelse return false;
    if (!old.isReg()) return false;
    const st = sys.fstat(fd) catch return false;
    if (group_max == 0) group_max = @intCast(std.math.clamp((sys.openLimit() -| 16) / 2, 1, group.len));
    group[group_len] = .{
        .at = .{ .dir = at.dir, .name = core.dupe(at.name) },
        .path = core.dupe(path),
        .temp = core.dupe(temporary.?.name),
        .fd = fd,
        .old = idOf(old),
        .folded = folded(path),
        .dev = st.dev(),
    };
    // A signal finds the file in one place or the other, or in both.
    @as(*volatile usize, &group_len).* = group_len + 1;
    temporary = null;
    group_bytes += m.size;
    if (group_len >= group_max or group_bytes >= 32 * small) finishGroup();
    return true;
}

/// Whether something failed for lack of what the group holds, open files, disk space
/// or file numbers, and is worth another try now that the group is finished.
fn crowded(e: sys.Error) bool {
    if (group_len == 0) return false;
    switch (e) {
        error.EMFILE, error.ENFILE, error.ENOSPC, error.EDQUOT => {},
        else => return false,
    }
    finishGroup();
    return true;
}

/// Whether what is at a name is about to be replaced by a file of the group.
fn inGroup(path: []const u8, st: sys.Stat) bool {
    if (group_len == 0) return false;
    const id = idOf(st);
    for (group[0..group_len]) |g| if (std.meta.eql(g.old, id)) return true;
    // Numbers of files do not last on every file system.
    const f = folded(path);
    for (group[0..group_len]) |g| if (std.mem.eql(u8, g.folded, f)) return true;
    return false;
}

/// Put the files of the group in place, once all are on the disk.
fn finishGroup() void {
    if (group_len == 0) return;
    const g = group[0..group_len];
    if (g.len > 1) for (g) |i| sys.startWriting(i.fd);
    // The drive's own memory is emptied as a whole: once for each file system does.
    for (g, 0..) |*i, n| {
        const last = for (g[n + 1 ..]) |k| {
            if (k.dev == i.dev) break false;
        } else true;
        (if (last) sys.flushDrive(i.fd) else sys.fsync(i.fd)) catch |e| {
            for (g[0 .. n + 1]) |*k| if (k.ok and (k == i or (last and k.dev == i.dev))) {
                k.ok = false;
                c.failure(k.path, "Cannot flush", e);
            };
        };
    }
    for (g) |*i| {
        sys.closeChecked(i.fd) catch |e| if (i.ok) {
            i.ok = false;
            c.failure(i.path, "Cannot close", e);
        };
        const t: At = .{ .dir = i.at.dir, .name = i.temp };
        if (!i.ok) {
            sys.unlinkAt(t.dir, t.name) catch {};
        } else if (rename(t, i.at, i.path, "Cannot open")) useNow(i.at, i.path);
    }
    group_len = 0;
    group_bytes = 0;
    for (kept[0..kept_len]) |d| sys.close(d);
    kept_len = 0;
}

/// Remove a directory that is in the way.
fn clear(at: At, path: []const u8) bool {
    sys.rmdirAt(at.dir, at.name) catch {
        if (!c.recursive_unlink) return false;
        var r: core.remove.Remover = .{ .o = .{ .recursive = true, .force = true } };
        r.remove(path);
        leavePlaceLater();
        return r.ok;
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

const Choice = enum { go, replace, leave };

/// Something may be at the name already: whether to go on, and replace it.
fn mayTake(m: *const Member, at: At, path: []const u8, comptime what: []const u8) Choice {
    var st = statOf(at) orelse return if (wouldTakeAnother(at, path)) .leave else .go;
    if (inGroup(path, st)) {
        finishGroup();
        st = statOf(at) orelse return .go;
    }
    if (clashes(at, path, st)) return .leave;
    switch (c.old) {
        .keep => c.failure(path, what, error.EEXIST),
        .skip => if (c.verbose > 0) core.warn("{f}: skipping existing file", .{c.sh(path)}),
        .newer => {
            if (st.mtime.order(m.mtime) == .lt) return .replace;
            core.warn("Current {f} is newer or same age", .{core.q(path)});
        },
        else => return .replace,
    }
    return .leave;
}

/// Make something by `make(context, at)`: at its own name if that is free, otherwise
/// under a temporary one, for `putInPlace`. Null when there is nothing more to do.
fn begin(m: *const Member, at: At, path: []const u8, comptime what: []const u8, context: anytype, comptime make: anytype, comptime failed: anytype) ?At {
    const choice = mayTake(m, at, path, what);
    if (choice == .leave) return null;
    if (choice == .go) {
        while (true) {
            if (make(context, at)) |_| return at else |e| {
                if (e == error.EEXIST) break;
                if (crowded(e)) continue;
                failed(context, path, e);
                return null;
            }
        }
        // It came between the look and the attempt.
        if (mayTake(m, at, path, what) == .leave) return null;
    }
    return makeBeside(at, path, context, make, failed);
}

/// Make something under a temporary name beside `at`.
fn makeBeside(at: At, path: []const u8, context: anytype, comptime make: anytype, comptime failed: anytype) ?At {
    while (true) {
        const t = beside(at);
        make(context, t) catch |e| {
            if (e == error.EEXIST or crowded(e)) continue;
            failed(context, path, e);
            return null;
        };
        temporary = t;
        return t;
    }
}

const NewFile = struct {
    fd: *sys.fd_t,
    perm: u32,
    // O_EXCL never follows a link that is in the way.
    fn make(n: NewFile, at: At) sys.Error!void {
        n.fd.* = try sys.openAt(at.dir, at.name, .{ .mode = .w, .create = true, .excl = true, .perm = n.perm });
    }
    fn failed(_: NewFile, path: []const u8, e: sys.Error) void {
        c.failure(path, "Cannot open", e);
    }
};

/// With --overwrite, the existing file itself is written.
fn openExisting(at: At) ?sys.fd_t {
    if (c.old != .overwrite) return null;
    finishGroup();
    const fd = sys.openAt(at.dir, at.name, .{ .mode = .w, .nofollow = true, .nonblock = true }) catch return null;
    const st = sys.fstat(fd) catch null;
    if (st != null and st.?.isReg()) return fd;
    sys.close(fd);
    return null;
}

fn regular(m: *const Member, path: []const u8) format.Failure!void {
    const at = enter(path) orelse return;
    var fd: sys.fd_t = undefined;
    const waits = comesLate(at);
    if (waits) {
        if (mayTake(m, at, path, "Cannot open") == .leave) return;
        _ = makeBeside(at, path, NewFile{ .fd = &fd, .perm = 0o600 }, NewFile.make, NewFile.failed) orelse return;
    } else if (openExisting(at)) |x| {
        fd = x;
        const st = sys.fstat(fd) catch |e| return c.failure(path, "Cannot stat", e);
        if (clashes(at, path, st)) return sys.close(fd);
        sys.truncate(fd, 0) catch |e| {
            sys.close(fd);
            return c.failure(path, "Cannot open", e);
        };
        // Private until complete.
    } else _ = begin(m, at, path, "Cannot open", NewFile{ .fd = &fd, .perm = 0o600 }, NewFile.make, NewFile.failed) orelse return;
    var ok = true;
    store(m, fd, path, &ok) catch |e| {
        sys.close(fd);
        if (temporary != null and statOf(at) != null) core.warn("{f}: incomplete in the archive; the existing file stays", .{c.sh(path)});
        dropTemporary();
        return e;
    };
    attributes(m, .{ .fd = fd }, path);
    // The old file goes only when the new one would survive a loss of power.
    if (temporary != null and ok and !waits and joinGroup(m, fd, at, path)) return;
    if (temporary != null and ok) sys.flushDrive(fd) catch |e| {
        ok = false;
        c.failure(path, "Cannot flush", e);
    };
    sys.closeChecked(fd) catch |e| {
        ok = false;
        c.failure(path, "Cannot close", e);
    };
    if (temporary != null) {
        // The existing file is better than half of the new one.
        if (!ok) return dropTemporary();
        if (waits) return joinLate(path);
        if (!putInPlace(at, path, "Cannot open")) return;
    }
    useNow(at, path);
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
            if (ok.*) write(fd, b) catch |e| {
                c.failure(path, "Cannot write", e);
                ok.* = false;
            };
        }
    }
    if (m.map != null and ok.*) sys.truncate(fd, m.size) catch |e| {
        c.failure(path, "Cannot truncate", e);
        ok.* = false;
    };
}

/// Write all of `b`. When the disk is full, the old files that the group replaces go
/// first, and it is tried once more.
fn write(fd: sys.fd_t, b: []const u8) sys.Error!void {
    const from = if (group_len > 0) try sys.seek(fd, 0, .cur) else 0;
    sys.writeAll(fd, b) catch |e| {
        if (group_len == 0 or (e != error.ENOSPC and e != error.EDQUOT)) return e;
        const done = try sys.seek(fd, 0, .cur) - from;
        finishGroup();
        return sys.writeAll(fd, b[@intCast(done)..]);
    };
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
    tryMake(m, at, path, &made);
}

fn statOf(at: At) ?sys.Stat {
    return sys.statAt(at.dir, at.name, .nofollow) catch null;
}

fn tryMake(m: *const Member, at: At, path: []const u8, made: *bool) void {
    const perm = m.mode & 0o777 & ~umask | 0o700;
    const dots = std.mem.eql(u8, at.name, ".");
    if (statOf(at)) |now| {
        var st = now;
        if (inGroup(path, st)) {
            finishGroup();
            st = statOf(at) orelse return c.failure(path, "Cannot mkdir", error.ENOENT);
        }
        const link_ok = st.isLink() and c.keep_dir_links and if (sys.statAt(at.dir, at.name, .follow)) |x| x.isDir() else |_| false;
        if (st.isDir() or link_ok) {
            if (clashes(at, path, st)) return;
            made.* = false;
            if (c.old == .skip and c.verbose > 0) core.warn("{f}: skipping existing file", .{c.sh(std.mem.trimEnd(u8, path, "/"))});
        }
    }
    if (made.*) {
        if (dots) return c.failure(path, "Cannot mkdir", error.ENOENT);
        const p = std.mem.trimEnd(u8, path, "/");
        const D = struct {
            perm: u32,
            fn make(d: @This(), a: At) sys.Error!void {
                return sys.mkdirAt(a.dir, a.name, d.perm);
            }
            fn failed(_: @This(), name: []const u8, e: sys.Error) void {
                c.failure(name, "Cannot mkdir", e);
            }
        };
        _ = begin(m, at, p, "Cannot mkdir", D{ .perm = perm }, D.make, D.failed) orelse return;
        if (temporary) |t| {
            // A directory cannot be renamed over a file, so the file goes just before.
            temporary = null;
            leaveLinks(at);
            if (wouldTakeAnother(at, p)) {
                sys.rmdirAt(t.dir, t.name) catch {};
                return;
            }
            sys.unlinkAt(at.dir, at.name) catch |e| if (e != error.ENOENT) {
                sys.rmdirAt(t.dir, t.name) catch {};
                return c.failure(p, "Cannot mkdir", e);
            };
            sys.renameAt(t.dir, t.name, at.dir, at.name, .replace) catch |e| return c.failure(p, "Cannot mkdir", e);
        }
    }
    useNow(at, path);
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

const NewLink = struct {
    target: []const u8,
    hard: bool = false,
    fn make(l: NewLink, at: At) sys.Error!void {
        return if (l.hard) sys.linkAt(sys.cwd, l.target, at.dir, at.name, .nofollow) else sys.symlinkAt(l.target, at.dir, at.name);
    }
    fn failed(l: NewLink, path: []const u8, e: sys.Error) void {
        linkFailed(path, l.target, l.hard, e);
    }
};

fn symlink(m: *const Member, path: []const u8) void {
    const at = enter(path) orelse return;
    const target = if (m.link.len > 0) c.transform(m.link, .symlink) else return c.failure(path, "Cannot create symlink", error.ENOENT);
    if (!c.absolute and (target[0] == '/' or c.hasDotDot(target))) return standIn(m, at, path, target);
    const new = begin(m, at, path, "Cannot open", NewLink{ .target = target }, NewLink.make, NewLink.failed) orelse return;
    attributes(m, .{ .link = new }, path);
    if (temporary != null and !putInPlace(at, path, "Cannot open")) return;
    useNow(at, path);
}

fn linkFailed(path: []const u8, target: []const u8, hard: bool, e: anyerror) void {
    c.problem("{f}: Cannot {s} to {f}: {s}", .{ c.sh(path), if (hard) "hard link" else "create symlink", core.q(target), core.errno.message(e) });
}

fn standIn(m: *const Member, at: At, path: []const u8, target: []const u8) void {
    var fd: sys.fd_t = undefined;
    _ = begin(m, at, path, "Cannot open", NewFile{ .fd = &fd, .perm = 0 }, NewFile.make, NewFile.failed) orelse return;
    defer sys.close(fd);
    if (temporary != null and !putInPlace(at, path, "Cannot open")) return;
    useNow(at, path);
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
    // The target may be among them.
    finishGroup();
    const at = enter(path) orelse return;
    // Already the same file: nothing to do, and replacing it could lose it.
    if (sameFile(target, at)) {
        // With --overwrite the target can be a file of before, which had this name, too.
        if (listed(at) or !clashes(at, path, statOf(at) orelse return)) useNow(at, path);
        return;
    }
    _ = begin(m, at, path, "Cannot open", NewLink{ .target = target, .hard = true }, NewLink.make, NewLink.failed) orelse return;
    if (temporary != null and !putInPlace(at, path, "Cannot open")) return;
    useNow(at, path);
    const st = statOf(at) orelse return;
    for (waiting.items) |*w| if (w.ino == st.ino and w.dev == st.dev()) w.also.append(core.arena, core.dupe(path)) catch core.oom();
}

/// Whether the directory holds the name in exactly this spelling.
fn listed(at: At) bool {
    const k = if (std.mem.lastIndexOfScalar(u8, at.name, '/')) |i| i + 1 else 0;
    var d = sys.Dir.open(at.dir, if (k > 0) at.name[0..k] else ".", .follow) catch return false;
    defer d.deinit();
    while (d.next() catch return false) |e| if (std.mem.eql(u8, e.name, at.name[k..])) return true;
    return false;
}

fn sameFile(target: []const u8, at: At) bool {
    const a = sys.lstat(target) catch return false;
    const b = statOf(at) orelse return false;
    return a.same(b);
}

fn special(m: *const Member, path: []const u8) void {
    const at = enter(path) orelse return;
    const S = sys.S;
    const Node = struct {
        m: *const Member,
        fn make(n: @This(), a: At) sys.Error!void {
            const kind: u32 = switch (n.m.kind) {
                '3' => S.IFCHR,
                '4' => S.IFBLK,
                else => S.IFIFO,
            };
            const major = std.math.cast(u32, n.m.major) orelse return error.EINVAL;
            const minor = std.math.cast(u32, n.m.minor) orelse return error.EINVAL;
            return sys.mknodAt(a.dir, a.name, kind | 0o600, major, minor);
        }
        fn failed(n: @This(), p: []const u8, e: sys.Error) void {
            if (n.m.kind == '6') c.failure(p, "Cannot mkfifo", e) else c.failure(p, "Cannot mknod", e);
        }
    };
    const new = begin(m, at, path, "Cannot open", Node{ .m = m }, Node.make, Node.failed) orelse return;
    attributes(m, .{ .link = new }, path);
    if (temporary != null and !putInPlace(at, path, "Cannot open")) return;
    useNow(at, path);
}

/// The last steps: waiting links, then attributes of directories, innermost first.
fn settle() void {
    finishGroup();
    finishLate();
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
