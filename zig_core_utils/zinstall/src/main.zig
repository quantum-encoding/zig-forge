//! zinstall - copy files and set their attributes, as GNU install does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const copy = core.copy;
const fs = core.fs;

pub const std_options = core.std_options;

const help =
    \\Usage: zinstall [OPTION]... [-T] SOURCE DEST
    \\  or:  zinstall [OPTION]... SOURCE... DIRECTORY
    \\  or:  zinstall [OPTION]... -t DIRECTORY SOURCE...
    \\  or:  zinstall [OPTION]... -d DIRECTORY...
    \\
    \\In the first three forms, copy SOURCE to DEST or multiple SOURCE(s) to
    \\the existing DIRECTORY, while setting permission modes and owner/group.
    \\In the 4th form, create all components of the given DIRECTORY(ies).
    \\
    \\      --backup[=CONTROL]  make a backup of each existing destination file
    \\  -b                  like --backup but does not accept an argument
    \\  -c                  (ignored)
    \\  -C, --compare       compare content of source and destination files, and
    \\                        if no change to content, ownership, and permissions,
    \\                        do not modify the destination at all
    \\  -d, --directory     treat all arguments as directory names; create all
    \\                        components of the specified directories
    \\  -D                  create all leading components of DEST except the last,
    \\                        or all components of --target-directory,
    \\                        then copy SOURCE to DEST
    \\      --debug         accepted; the same as -v
    \\  -g, --group=GROUP   set group ownership, instead of process' current group
    \\  -m, --mode=MODE     set permission mode (as in chmod), instead of rwxr-xr-x
    \\  -o, --owner=OWNER   set ownership (super-user only)
    \\  -p, --preserve-timestamps   apply access/modification times of SOURCE files
    \\                        to corresponding destination files
    \\  -s, --strip         strip symbol tables
    \\      --strip-program=PROGRAM  program used to strip binaries
    \\  -S, --suffix=SUFFIX  override the usual backup suffix
    \\  -t, --target-directory=DIRECTORY  copy all SOURCE arguments into DIRECTORY
    \\  -T, --no-target-directory  treat DEST as a normal file
    \\  -v, --verbose       print the name of each created file or directory
    \\      --preserve-context  accepted; there are no security contexts to keep
    \\  -Z, --context[=CTX]  likewise
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\The backup suffix is '~', unless set with --suffix or SIMPLE_BACKUP_SUFFIX.
    \\The version control method may be selected via the --backup option or through
    \\the VERSION_CONTROL environment variable.  Here are the values:
    \\
    \\  none, off       never make backups (even if --backup is given)
    \\  numbered, t     make numbered backups
    \\  existing, nil   numbered if numbered backups exist, simple otherwise
    \\  simple, never   always make simple backups
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zinstall", help, run);
}

var verbose = false;
var uid: u32 = sys.keep;
var gid: u32 = sys.keep;
var mode: u32 = 0o755;
/// The mode given with -m, which directories read a little differently.
var given: ?core.mode.Mode = null;

fn made(dir: []const u8) void {
    if (verbose) core.out.print("{s}: creating directory {f}\n", .{ core.name, core.qa(dir) });
}

fn run(args: []const []const u8) u8 {
    const O = enum {
        backup, b, c, compare, directory, D, debug, group, mode, owner, times, strip, strip_program, suffix, target,
        no_target, verbose, keep_context, context, help, version,
    };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .backup, .l = "backup", .arg = .optional },
        .{ .id = .b, .s = 'b' },
        .{ .id = .c, .s = 'c' },
        .{ .id = .compare, .s = 'C', .l = "compare" },
        .{ .id = .context, .l = "context", .arg = .optional },
        .{ .id = .context, .s = 'Z' },
        .{ .id = .debug, .l = "debug" },
        .{ .id = .directory, .s = 'd', .l = "directory" },
        .{ .id = .D, .s = 'D' },
        .{ .id = .group, .s = 'g', .l = "group", .arg = .required },
        .{ .id = .mode, .s = 'm', .l = "mode", .arg = .required },
        .{ .id = .no_target, .s = 'T', .l = "no-target-directory" },
        .{ .id = .owner, .s = 'o', .l = "owner", .arg = .required },
        .{ .id = .times, .s = 'p', .l = "preserve-timestamps" },
        .{ .id = .keep_context, .l = "preserve-context" },
        .{ .id = .strip, .s = 's', .l = "strip" },
        .{ .id = .strip_program, .l = "strip-program", .arg = .required },
        .{ .id = .suffix, .s = 'S', .l = "suffix", .arg = .required },
        .{ .id = .target, .s = 't', .l = "target-directory", .arg = .required },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var backup = false;
    var kind: ?[]const u8 = null;
    var suffix: ?[]const u8 = null;
    var compare = false;
    var directories = false;
    var leading = false;
    var times = false;
    var strip = false;
    var strip_program: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var no_target = false;
    var owner: ?[]const u8 = null;
    var group: ?[]const u8 = null;
    var text: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .backup, .b => {
            backup = true;
            if (x.value) |v| kind = v;
        },
        .c => {},
        .compare => compare = true,
        .directory => directories = true,
        .D => leading = true,
        .debug, .verbose => verbose = true,
        .group => group = x.value,
        .mode => text = x.value,
        .owner => owner = x.value,
        .times => times = true,
        .strip => strip = true,
        .strip_program => strip_program = x.value,
        .suffix => {
            backup = true;
            suffix = x.value;
        },
        .target => {
            if (target != null) core.die(1, "multiple target directories specified", .{});
            target = x.value;
        },
        .no_target => no_target = true,
        .keep_context => core.warn("WARNING: ignoring --preserve-context; this kernel is not SELinux-enabled", .{}),
        .context => fs.context(x.value),
        .help => core.help(),
        .version => core.version(),
    };
    if (directories and strip) core.die(1, "the strip option may not be used when installing a directory", .{});
    if (directories and target != null) core.die(1, "target directory not allowed when installing a directory", .{});
    var o: copy.Options = .{ .contents = true, .remove_dest = true, .attrs = true, .rules = true, .verbose = verbose, .times = times };
    if (backup) o.backup = copy.backupKind(kind);
    o.suffix = copy.backupSuffix(suffix);

    var files: []const []const u8 = p.operands.items;
    if (files.len == 0) core.usageErr(1, "missing file operand", .{});
    if (files.len == 1 and !directories and target == null)
        core.usageErr(1, "missing destination file operand after {f}", .{core.qa(files[0])});
    if (no_target) {
        if (target != null) core.die(1, "cannot combine --target-directory (-t) and --no-target-directory (-T)", .{});
        if (files.len > 2) core.usageErr(1, "extra operand {f}", .{core.qa(files[2])});
    } else if (target) |t| {
        const why: ?sys.Error = if (sys.stat(t)) |st| (if (st.isDir()) null else error.ENOTDIR) else |e| e;
        if (why) |e| if (!(leading and e == error.ENOENT)) core.dieErr(1, e, "failed to access {f}", .{core.qa(t)});
    } else if (!directories) {
        const last = files[files.len - 1];
        const why: ?sys.Error = if (sys.stat(last)) |st| (if (st.isDir()) null else error.ENOTDIR) else |e| e;
        if (why) |e| {
            if (files.len > 2) core.dieErr(1, e, "target {f}", .{core.qa(last)});
        } else {
            target = last;
            files = files[0 .. files.len - 1];
        }
    }
    if (text) |t| {
        given = core.mode.Mode.parse(t) orelse core.die(1, "invalid mode {f}", .{core.q(t)});
        mode = given.?.apply(0, false, 0);
    }
    if (strip_program != null and !strip)
        core.warn("WARNING: ignoring --strip-program option as -s option was not specified", .{});
    if (compare and times)
        core.usageErr(1, "options --compare (-C) and --preserve-timestamps are mutually exclusive", .{});
    if (compare and strip) core.usageErr(1, "options --compare (-C) and --strip are mutually exclusive", .{});
    if (compare and mode & ~@as(u32, 0o777) != 0)
        core.warn("the --compare (-C) option is ignored when you specify a mode with non-permission bits", .{});
    if (owner) |n| uid = id(n, "user");
    if (group) |n| gid = id(n, "group");
    // Modes are exact here, whatever the caller's umask.
    _ = sys.umask(0);

    if (directories) {
        var ok = true;
        for (files) |f| if (!directory(f)) {
            ok = false;
        };
        return if (ok) 0 else 1;
    }

    // A program is stripped before others may run it, so it stays private till then.
    o.install = if (strip) .{ .uid = sys.keep, .gid = sys.keep, .mode = 0o600 } else .{ .uid = uid, .gid = gid, .mode = mode };
    var c: copy.Copier = .init(o);
    if (target) |t| {
        if (leading and !parents(core.join(t, "x"))) return 1;
        for (files) |f| one(&c, f, copy.into(t, f), compare, strip, strip_program);
    } else {
        if (leading and !parents(files[1])) return 1;
        one(&c, files[0], files[1], compare, strip, strip_program);
    }
    return if (c.ok) 0 else 1;
}

/// A name, or a number when nobody has that name. Unlike GNU's, 4294967295 is refused:
/// the kernel takes it for "no change".
fn id(name: []const u8, comptime what: []const u8) u32 {
    const r = if (what[0] == 'u') core.users.uidOf(name) else core.users.gidOf(name);
    return r orelse core.die(1, "invalid " ++ what ++ " {f}", .{core.q(name)});
}

/// Make the directories above `path`.
fn parents(path: []const u8) bool {
    var bad: []const u8 = path;
    const at = fs.enter(path, 0o755, made, &bad) catch |e| {
        core.fail(e, "cannot create directory {f}", .{core.qa(bad)});
        return false;
    };
    at.close();
    return true;
}

/// Make a directory and those above it, and give it, new or not, its attributes.
fn directory(path: []const u8) bool {
    const shown = core.qa(path);
    var bad: []const u8 = path;
    const at = (if (path.len == 0) error.ENOENT else fs.enter(path, 0o755, made, &bad)) catch |e| {
        core.fail(e, "cannot create directory {f}", .{core.qa(bad)});
        return false;
    };
    defer at.close();
    var fresh = true;
    // Private to its maker until it has its owner.
    sys.mkdirAt(at.dir, at.name, if (uid == sys.keep and gid == sys.keep) dirMode(0, true) & 0o777 else 0o700) catch |e| {
        const there = if (sys.statAt(at.dir, at.name, .follow)) |st| st.isDir() else |_| false;
        if (!there) {
            core.fail(e, "cannot create directory {f}", .{shown});
            return false;
        }
        fresh = false;
    };
    if (fresh) made(path);
    // Hold what was made, so that the owner and mode cannot land on something else.
    const fd = sys.openAt(at.dir, at.name, .{ .directory = true, .nofollow = fresh, .nonblock = true }) catch |e| {
        return byName(at, path, fresh, e);
    };
    defer sys.close(fd);
    const st = sys.fstat(fd) catch |e| {
        core.fail(e, "cannot access {f}", .{shown});
        return false;
    };
    if (uid != sys.keep or gid != sys.keep) sys.fchown(fd, uid, gid) catch |e| {
        core.fail(e, "cannot change owner and permissions of {f}", .{shown});
        return false;
    };
    const want = dirMode(st.mode, fresh);
    const now = if (uid == sys.keep and gid == sys.keep) st.perm() else null;
    if (now != want) sys.fchmod(fd, want) catch |e| {
        core.fail(e, "cannot change permissions of {f}", .{shown});
        return false;
    };
    return true;
}

/// As `directory`, for one that may not be read and so cannot be held.
fn byName(at: fs.Place, path: []const u8, fresh: bool, why: sys.Error) bool {
    const st = sys.statAt(at.dir, at.name, .follow) catch |e| {
        core.fail(e, "cannot access {f}", .{core.qa(path)});
        return false;
    };
    const r: sys.Error!void = r: {
        if (why != error.EACCES) break :r why;
        if (uid != sys.keep or gid != sys.keep) sys.chownAt(at.dir, at.name, uid, gid, .nofollow) catch |e| break :r e;
        const want = dirMode(st.mode, fresh);
        if (st.perm() != want) sys.chmodAt(at.dir, at.name, want) catch |e| break :r e;
    };
    r catch |e| {
        core.fail(e, "cannot change permissions of {f}", .{core.qa(path)});
        return false;
    };
    return true;
}

/// The mode for a directory that has mode `old`. -m changes the mode of one that was
/// there and builds that of a new one from nothing; bits it does not name, such as
/// the set-group-id bit a new directory inherits, stay.
fn dirMode(old: u32, fresh: bool) u32 {
    const m = given orelse return 0o755;
    return m.apply(if (fresh) old & 0o6000 else old, true, 0);
}

fn one(c: *copy.Copier, src: []const u8, dst: []const u8, compare: bool, strip: bool, program: ?[]const u8) void {
    const is_dir = if (sys.stat(src)) |st| st.isDir() else |_| false;
    if (is_dir) {
        core.warn("omitting directory {f}", .{core.qa(src)});
        c.ok = false;
        return;
    }
    if (compare and same(src, dst)) return;
    const before = c.ok;
    c.ok = true;
    defer c.ok = c.ok and before;
    c.operand(src, dst);
    if (!c.ok or !strip) return;
    stripped(src, dst, program orelse "strip", c.o.times) catch |e| {
        c.ok = false;
        if (e != error.ECANCELED) core.fail(e, "cannot change permissions of {f}", .{core.qa(dst)});
    };
}

/// Strip an installed program, then give it its attributes. ECANCELED: reported.
fn stripped(src: []const u8, dst: []const u8, program: []const u8, times: bool) sys.Error!void {
    // A name with a dash in front would be taken for an option.
    const name = if (dst.len > 0 and dst[0] == '-') core.join(".", dst) else dst;
    const good = if (core.proc.run(&.{ program, name })) |r| r == .exited and r.exited == 0 else |e| ran: {
        core.fail(e, "cannot run {f}", .{core.qa(program)});
        break :ran false;
    };
    if (!good) {
        core.warn("strip process terminated abnormally", .{});
        sys.unlinkAt(sys.cwd, dst) catch |e| core.fail(e, "cannot unlink {f}", .{core.qa(dst)});
        return error.ECANCELED;
    }
    const fd = try sys.open(dst, .{ .nofollow = true, .nonblock = true });
    defer sys.close(fd);
    if (!(try sys.fstat(fd)).isReg()) return error.ESTALE;
    if (times) {
        const st = try sys.stat(src);
        try sys.futimens(fd, .{ .at = st.atime }, .{ .at = st.mtime });
    }
    if (uid != sys.keep or gid != sys.keep) try sys.fchown(fd, uid, gid);
    try sys.fchmod(fd, mode);
}

/// Whether `dst` already is what installing `src` would make of it.
fn same(src: []const u8, dst: []const u8) bool {
    if (mode & ~@as(u32, 0o777) != 0) return false;
    const a = sys.lstat(src) catch return false;
    const b = sys.lstat(dst) catch return false;
    if (!a.isReg() or !b.isReg() or (a.perm() | b.perm()) & 0o7000 != 0) return false;
    if (a.size != b.size or b.perm() != mode) return false;
    if (b.uid != (if (uid == sys.keep) sys.getuid() else uid)) return false;
    if (b.gid != (if (gid == sys.keep) sys.getgid() else gid)) return false;
    const x = sys.open(src, .{}) catch return false;
    defer sys.close(x);
    const y = sys.open(dst, .{}) catch return false;
    defer sys.close(y);
    const s = struct {
        var p: [65536]u8 = undefined;
        var q: [65536]u8 = undefined;
    };
    while (true) {
        const n = sys.readFull(x, &s.p) catch return false;
        const m = sys.readFull(y, &s.q) catch return false;
        if (!std.mem.eql(u8, s.p[0..n], s.q[0..m])) return false;
        if (n == 0) return true;
    }
}
