//! What zuseradd, zuserdel, zusermod and zgroupadd have in common: messages, --root and
//! --prefix, groups by name or number, and home directories.

const std = @import("std");
const core = @import("core");
pub const accounts = @import("accounts");
pub const store = @import("store");
const sys = core.sys;
const linux = std.os.linux;
pub const Store = store.Store;

/// Say what is wrong with the files or with a value, and leave.
pub fn broken(s: *const Store, which: store.Which, name: []const u8, e: accounts.Error) noreturn {
    const f = store.names[@intFromEnum(which)];
    switch (e) {
        error.OutOfMemory => core.oom(),
        error.Duplicate => core.die(store.failure, "multiple entries named '{s}' in {f}; please fix this first", .{ name, core.qf(s.path(core.join("/etc", f))) }),
        error.Malformed => core.die(store.failure, "the entry for '{s}' in {f} is damaged; please fix this first", .{ name, core.qf(s.path(core.join("/etc", f))) }),
        error.BadText => core.die(3, "a value has a character that cannot be stored", .{}),
    }
}

/// The line of a name, or null.
pub fn find(s: *Store, which: store.Which, name: []const u8) ?usize {
    if (!s.has(which)) return null;
    return s.table(which).find(name) catch |e| broken(s, which, name, e);
}

pub fn set(s: *Store, which: store.Which, i: usize, field: usize, value: []const u8) void {
    s.table(which).set(i, field, value) catch |e| broken(s, which, "", e);
}

pub fn add(s: *Store, which: store.Which, fields: []const []const u8) void {
    s.table(which).add(fields) catch |e| broken(s, which, fields[0], e);
}

pub fn print(comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(core.arena, fmt, args) catch core.oom();
}

/// The directory that --root or --prefix gives. The first is entered for good, so that
/// links in it lead nowhere else; the second only goes before every path.
pub fn enter(root: ?[]const u8, prefix: ?[]const u8) []const u8 {
    if (sys.getuid() != sys.geteuid() or sys.getgid() != sys.getegid())
        core.die(1, "refused, as this program is not made to run set-user-ID", .{});
    // Files are made with the modes they need, whatever the caller's mask.
    _ = sys.umask(0o022);
    if (root != null and prefix != null) core.usageErr(2, "options --root and --prefix cannot be combined", .{});
    if (root) |r| {
        if (r.len == 0 or r[0] != '/') core.usageErr(3, "invalid chroot path '{s}', only absolute paths are supported.", .{r});
        sys.chroot(r) catch |e| core.dieErr(1, e, "cannot change root directory to {f}", .{core.qa(r)});
        sys.chdir("/") catch |e| core.dieErr(1, e, "cannot change to the new root directory", .{});
        return "";
    }
    const p = prefix orelse return "";
    if (p.len == 0 or p[0] != '/') core.usageErr(3, "prefix must be an absolute path", .{});
    return std.mem.trimEnd(u8, p, "/");
}

/// A group by its name, or by number if no group has that name.
pub fn groupOf(s: *Store, given: []const u8) ?usize {
    if (find(s, .group, given)) |i| return i;
    return s.table(.group).byId(accounts.group.gid, accounts.number(given) orelse return null);
}

/// The places of the groups in a list; leaves if one does not exist.
pub fn groupList(s: *Store, list: []const u8) []const usize {
    var r: std.ArrayListUnmanaged(usize) = .empty;
    var bad = false;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |g| {
        if (g.len == 0) continue;
        if (groupOf(s, g)) |i| {
            if (std.mem.indexOfScalar(usize, r.items, i) == null) r.append(core.arena, i) catch core.oom();
            continue;
        }
        core.warn("group '{s}' does not exist", .{g});
        bad = true;
    }
    if (bad) core.exit(6);
    return r.items;
}

/// Put a user into a group, or take them out.
pub fn member(s: *Store, group: usize, user: []const u8, in: bool) void {
    const name = s.table(.group).get(group, 0);
    const m = accounts.group.members;
    const e1 = if (in) s.table(.group).addMember(group, m, user) else s.table(.group).changeMember(group, m, user, null);
    e1 catch |e| broken(s, .group, name, e);
    const g = find(s, .gshadow, name) orelse return;
    const e2 = if (in) s.table(.gshadow).addMember(g, accounts.gshadow.members, user) else s.table(.gshadow).changeMember(g, accounts.gshadow.members, user, null);
    e2 catch |e| broken(s, .gshadow, name, e);
}

/// Add a group; its password field is "x" where gshadow has the real one.
pub fn addGroup(s: *Store, name: []const u8, gid: u32, password: ?[]const u8, members: []const u8) void {
    const shadowed = s.has(.gshadow);
    add(s, .group, &.{ name, if (shadowed or password == null) "x" else password.?, print("{d}", .{gid}), members });
    if (shadowed) add(s, .gshadow, &.{ name, password orelse "!", "", members });
}

/// The limits for new numbers, from login.defs, with shadow-utils' own if it has none.
pub fn limits(s: *const Store, comptime kind: []const u8, system: bool) [2]u32 {
    const n = accounts.settingNumber;
    if (!system) return .{ n(s.defs, kind ++ "_MIN") orelse 1000, n(s.defs, kind ++ "_MAX") orelse 60000 };
    const top = (n(s.defs, kind ++ "_MIN") orelse 1000) -| 1;
    return .{ n(s.defs, "SYS_" ++ kind ++ "_MIN") orelse 101, n(s.defs, "SYS_" ++ kind ++ "_MAX") orelse top };
}

/// Days since 1970, for the date of the last change of a password. Empty while the clock is
/// not set, as 0 would ask for a new password at the next login.
pub fn today() []const u8 {
    const d = @divFloor(sys.now(.real).sec, 86400);
    return if (d <= 0) "" else print("{d}", .{d});
}

pub fn expiryOrDie(v: []const u8) []const u8 {
    return (accounts.expiry(core.arena, v) catch core.oom()) orelse core.die(3, "invalid date '{s}'", .{v});
}

/// Days for --inactive; -1 is never.
pub fn inactiveOrDie(v: []const u8) []const u8 {
    if (std.mem.eql(u8, v, "-1") or v.len == 0) return "";
    return print("{d}", .{accounts.number(v) orelse core.die(3, "invalid numeric argument '{s}'", .{v})});
}

pub fn textOrDie(v: []const u8, comptime what: []const u8) []const u8 {
    if (!accounts.isText(v)) core.die(3, "invalid " ++ what ++ " '{s}'", .{v});
    return v;
}

pub fn homeOrDie(v: []const u8) []const u8 {
    if (!accounts.isPath(v)) core.die(3, "invalid home directory '{s}'", .{v});
    return v;
}

pub fn shellOrDie(v: []const u8) []const u8 {
    if (v.len > 0 and !accounts.isPath(v)) core.die(3, "invalid shell '{s}'", .{v});
    return v;
}

/// Leave if a rule about who may run what names the user: whoever gets the name next would have it. The files are zsudo's and
/// the one that login.defs gives as RUN_RULES.
pub fn noRules(s: *const Store, name: []const u8) void {
    for ([_]?[]const u8{ "/etc/zsudo.conf", accounts.setting(s.defs, "RUN_RULES") }) |file| {
        const path = s.path(file orelse continue);
        const text = core.input.readFile(path) catch |e| {
            if (e == error.ENOENT) continue;
            core.dieErr(14, e, "cannot read {f}, which may name user {s}", .{ core.qa(path), name });
        };
        if (accounts.ruleFor(text, name)) |line| core.die(14, "line {d} of {f} names user {s}; remove that rule first", .{ line, core.qf(path), name });
    }
}

/// A process that runs as `uid`, when the accounts are those of this system.
pub fn inUse(s: *const Store, rooted: bool, uid: u32) ?i32 {
    if (s.prefix.len > 0 or rooted or !sys.is_linux) return null;
    var d = sys.Dir.open(sys.cwd, "/proc", .follow) catch return null;
    defer d.deinit();
    while (d.next() catch null) |e| {
        const pid = accounts.number(e.name) orelse continue;
        const st = sys.stat(print("/proc/{d}", .{pid})) catch continue;
        if (st.uid == uid) return @intCast(pid);
    }
    return null;
}

// ── Home directories ────────────────────────────────────────────────────────

pub const Owner = struct { uid: u32, gid: u32 };

fn homeFailed(e: sys.Error, path: []const u8) bool {
    core.fail(e, "cannot create {f}", .{core.qa(path)});
    return false;
}

/// Make a home directory and fill it from `skel`. Until it is full it is root's alone, so
/// the new user cannot reach into what is being made.
pub fn makeHome(s: *const Store, home: []const u8, skel: []const u8, own: Owner) bool {
    const path = s.path(home);
    if (sys.lstat(path)) |st| {
        core.warn("warning: the home directory {f} already exists.", .{core.qf(path)});
        core.warn("Not copying any file from skel directory into it.", .{});
        if (st.isDir() and st.uid != own.uid) core.warn("warning: it does not belong to the user", .{});
        return st.isDir();
    } else |e| if (e != error.ENOENT) return homeFailed(e, path);
    return newHome(s, home, skel, own);
}

/// The same where nothing may be yet.
pub fn newHome(s: *const Store, home: []const u8, skel: []const u8, own: Owner) bool {
    const path = s.path(home);
    var bad: []const u8 = path;
    const at = core.fs.enter(path, 0o755, null, &bad) catch |e| return homeFailed(e, bad);
    defer at.close();
    sys.mkdirAt(at.dir, at.name, 0o700) catch |e| return homeFailed(e, path);
    store.staged.isOurs(path);
    const dir = sys.openAt(at.dir, at.name, .{ .directory = true, .nofollow = true }) catch |e| return homeFailed(e, path);
    defer sys.close(dir);
    const from = sys.open(s.path(skel), .{ .directory = true }) catch |e| blank: {
        if (e != error.ENOENT) core.fail(e, "cannot read {f}", .{core.qa(s.path(skel))});
        break :blank null;
    };
    var ok = true;
    if (from) |f| {
        defer sys.close(f);
        ok = fill(f, dir, path, own, 0);
    }
    sys.fchown(dir, own.uid, own.gid) catch |e| return homeFailed(e, path);
    // The user's alone, if login.defs does not say otherwise.
    const mode = accounts.settingNumber(s.defs, "HOME_MODE") orelse 0o700;
    sys.fchmod(dir, mode & 0o7777) catch |e| return homeFailed(e, path);
    return ok;
}

fn fill(from: sys.fd_t, to: sys.fd_t, path: []const u8, own: Owner, depth: usize) bool {
    if (depth > 64) {
        core.warn("{f}: too deep", .{core.qf(path)});
        return false;
    }
    var ok = true;
    var d = sys.Dir.open(from, ".", .follow) catch |e| return homeFailed(e, path);
    defer d.deinit();
    while (d.nextChild() catch |e| return homeFailed(e, path)) |x| {
        const name = core.dupe(x.name);
        copyOne(from, to, name, core.join(path, name), own, depth) catch |e| {
            ok = homeFailed(e, core.join(path, name));
        };
    }
    return ok;
}

fn copyOne(from: sys.fd_t, to: sys.fd_t, name: []const u8, path: []const u8, own: Owner, depth: usize) sys.Error!void {
    const st = try sys.statAt(from, name, .nofollow);
    if (st.isLink()) {
        var b: [4096]u8 = undefined;
        try sys.symlinkAt(try sys.readlinkAt(from, name, &b), to, name);
        return sys.chownAt(to, name, own.uid, own.gid, .nofollow);
    }
    if (st.isDir()) {
        const f = try sys.openAt(from, name, .{ .directory = true, .nofollow = true });
        defer sys.close(f);
        try sys.mkdirAt(to, name, 0o700);
        const t = try sys.openAt(to, name, .{ .directory = true, .nofollow = true });
        defer sys.close(t);
        if (!fill(f, t, path, own, depth + 1)) return error.EIO;
        try sys.fchown(t, own.uid, own.gid);
        return sys.fchmod(t, st.perm());
    }
    // Devices and the like have no place in a home directory.
    if (!st.isReg()) return;
    const f = try sys.openAt(from, name, .{ .nofollow = true, .nonblock = true });
    defer sys.close(f);
    const t = try sys.openAt(to, name, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0o600 });
    {
        errdefer sys.close(t);
        while (true) {
            const n = try sys.read(f, &buffer);
            if (n == 0) break;
            try sys.writeAll(t, buffer[0..n]);
        }
        try sys.fchown(t, own.uid, own.gid);
        // Never set-user-ID: these files are the user's.
        try sys.fchmod(t, st.perm() & 0o777);
        sys.futimens(t, .{ .at = st.atime }, .{ .at = st.mtime }) catch {};
    }
    try sys.closeChecked(t);
}

var buffer: [65536]u8 = undefined;

/// The user's mailbox, where mail is kept in a common directory.
pub fn mailbox(s: *const Store, name: []const u8) ?[]const u8 {
    const dir = accounts.setting(s.defs, "MAIL_DIR") orelse return null;
    if (dir.len == 0 or dir[0] != '/' or !accounts.isName(name)) return null;
    return s.path(core.join(dir, name));
}

pub fn makeMailbox(s: *Store, name: []const u8, own: Owner) void {
    const path = mailbox(s, name) orelse return;
    if (accounts.setting(s.defaults, "CREATE_MAIL_SPOOL")) |v| if (std.ascii.eqlIgnoreCase(v, "no")) return;
    const fd = sys.open(path, .{ .mode = .w, .create = true, .excl = true, .nofollow = true, .perm = 0 }) catch |e| {
        // Where there is no common directory for mail there are no mailboxes either.
        if (e != error.ENOENT and e != error.EEXIST) core.fail(e, "cannot create {f}", .{core.qa(path)});
        return;
    };
    defer sys.close(fd);
    const mail = if (find(s, .group, "mail")) |i| accounts.number(s.table(.group).get(i, accounts.group.gid)) else null;
    sys.fchown(fd, own.uid, mail orelse own.gid) catch |e| return core.fail(e, "cannot change the owner of {f}", .{core.qa(path)});
    sys.fchmod(fd, if (mail != null) 0o660 else 0o600) catch {};
}

/// Give the files of a home directory that belong to `old` to `new`. They are looked at and
/// changed by the same handle: the user may be exchanging names for links meanwhile, also
/// for hard links to files that are not theirs.
pub fn giveAway(path: []const u8, old: Owner, new: Owner) bool {
    const fd = sys.open(path, .{ .directory = true, .nofollow = true }) catch |e| {
        if (e == error.ENOENT) return true;
        core.fail(e, "cannot open {f}", .{core.qa(path)});
        return false;
    };
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return false;
    if (st.uid != old.uid) return true;
    return giveTree(fd, st, path, old, new, 0);
}

/// The same for one file, such as a mailbox.
pub fn giveFile(path: []const u8, old: Owner, new: Owner) bool {
    const fd = openPath(sys.cwd, path) catch |e| {
        if (e == error.ENOENT) return true;
        core.fail(e, "cannot open {f}", .{core.qa(path)});
        return false;
    };
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return false;
    return !st.isReg() or give(fd, st, path, old, new);
}

fn giveTree(fd: sys.fd_t, st: sys.Stat, path: []const u8, old: Owner, new: Owner, depth: usize) bool {
    if (depth > 512) {
        core.warn("{f}: too deep; what is in it keeps its owner", .{core.qf(path)});
        return false;
    }
    var ok = true;
    var d = sys.Dir.open(fd, ".", .follow) catch |e| {
        core.fail(e, "cannot read {f}", .{core.qa(path)});
        return false;
    };
    defer d.deinit();
    while (d.nextChild() catch null) |x| {
        const name = core.dupe(x.name);
        const p = core.join(path, name);
        const h = openPath(fd, name) catch |e| {
            if (e == error.ENOENT) continue;
            core.fail(e, "cannot open {f}", .{core.qa(p)});
            ok = false;
            continue;
        };
        defer sys.close(h);
        const s = sys.fstat(h) catch continue;
        if (s.isDir()) {
            // Another file system may be mounted here, which is not the user's home.
            if (s.dev() != st.dev()) continue;
            const sub = sys.openAt(h, ".", .{ .directory = true }) catch |e| {
                core.fail(e, "cannot open {f}", .{core.qa(p)});
                ok = false;
                continue;
            };
            defer sys.close(sub);
            ok = giveTree(sub, s, p, old, new, depth + 1) and ok;
        } else ok = give(h, s, p, old, new) and ok;
    }
    return give(fd, st, path, old, new) and ok;
}

fn give(fd: sys.fd_t, st: sys.Stat, path: []const u8, old: Owner, new: Owner) bool {
    const uid = if (st.uid == old.uid) new.uid else sys.keep;
    const gid = if (st.gid == old.gid) new.gid else sys.keep;
    if ((uid == sys.keep or uid == st.uid) and (gid == sys.keep or gid == st.gid)) return true;
    // Others' files in the directory stay theirs.
    if (uid == sys.keep) return true;
    chownHandle(fd, uid, gid) catch |e| {
        core.fail(e, "cannot change the owner of {f}", .{core.qa(path)});
        return false;
    };
    return true;
}

/// O_PATH: a handle on the name itself, which opens neither a pipe nor a device.
fn openPath(dir: sys.fd_t, name: []const u8) sys.Error!sys.fd_t {
    if (!sys.is_linux) return error.ENOSYS;
    const nofollow: usize = if (@import("builtin").cpu.arch == .aarch64) 0o100000 else 0o400000;
    const r = linux.syscall4(.openat, @bitCast(@as(isize, dir)), @intFromPtr(core.dupeZ(name).ptr), 0o10000000 | 0o2000000 | nofollow, 0);
    try check(r);
    return sys.aboveStandard(@intCast(r));
}

fn chownHandle(fd: sys.fd_t, uid: u32, gid: u32) sys.Error!void {
    if (!sys.is_linux) return error.ENOSYS;
    const empty: [:0]const u8 = "";
    // AT_EMPTY_PATH
    return check(linux.syscall5(.fchownat, @intCast(fd), @intFromPtr(empty.ptr), uid, gid, 0x1000));
}

fn check(r: usize) sys.Error!void {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return core.errno.from(@enumFromInt(@as(u16, @intCast(-s))));
}
