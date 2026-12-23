//! zln - make links between files, as GNU ln does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const copy = core.copy;

pub const std_options = core.std_options;

const help =
    \\Usage: zln [OPTION]... [-T] TARGET LINK_NAME
    \\  or:  zln [OPTION]... TARGET
    \\  or:  zln [OPTION]... TARGET... DIRECTORY
    \\  or:  zln [OPTION]... -t DIRECTORY TARGET...
    \\In the 1st form, create a link to TARGET with the name LINK_NAME.
    \\In the 2nd form, create a link to TARGET in the current directory.
    \\In the 3rd and 4th forms, create links to each TARGET in DIRECTORY.
    \\Create hard links by default, symbolic links with --symbolic.
    \\By default, each destination (name of new link) should not already exist.
    \\When creating hard links, each TARGET must exist.  Symbolic links
    \\can hold arbitrary text; if later resolved, a relative link is
    \\interpreted in relation to its parent directory.
    \\
    \\      --backup[=CONTROL]      make a backup of each existing destination file
    \\  -b                          like --backup but does not accept an argument
    \\  -d, -F, --directory         allow the superuser to attempt to hard link
    \\                                directories (this will probably fail due to
    \\                                system restrictions, even for the superuser)
    \\  -f, --force                 remove existing destination files
    \\  -i, --interactive           prompt whether to remove destinations
    \\  -L, --logical               dereference TARGETs that are symbolic links
    \\  -n, --no-dereference        treat LINK_NAME as a normal file if
    \\                                it is a symbolic link to a directory
    \\  -P, --physical              make hard links directly to symbolic links
    \\  -r, --relative              with -s, create links relative to link location
    \\  -s, --symbolic              make symbolic links instead of hard links
    \\  -S, --suffix=SUFFIX         override the usual backup suffix
    \\  -t, --target-directory=DIRECTORY  specify the DIRECTORY in which to create
    \\                                the links
    \\  -T, --no-target-directory   treat LINK_NAME as a normal file always
    \\  -v, --verbose               print name of each linked file
    \\      --help                  display this help and exit
    \\      --version               output version information and exit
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
    \\Using -s ignores -L and -P.  Otherwise, the last option specified controls
    \\behavior when a TARGET is a symbolic link, defaulting to -P (-L on macOS).
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zln", help, run);
}

const Id = struct { dev: u64, ino: u64 };

/// A first attempt at a link, and why it failed.
const Tried = struct { done: bool = false, err: ?sys.Error = null };

const Linker = struct {
    symbolic: bool = false,
    relative: bool = false,
    follow: sys.Follow = if (sys.is_linux) .nofollow else .follow,
    force: bool = false,
    ask: bool = false,
    directories: bool = false,
    verbose: bool = false,
    backup: copy.Backup = .none,
    suffix: []const u8 = "~",
    /// Links made by this command, which it must not replace again.
    made: ?std.AutoHashMapUnmanaged(Id, void) = null,

    fn make(l: *const Linker, target: []const u8, dir: sys.fd_t, name: []const u8) sys.Error!void {
        if (l.symbolic) return sys.symlinkAt(target, dir, name);
        return sys.linkAt(sys.cwd, target, dir, name, l.follow);
    }

    fn attempt(l: *const Linker, target: []const u8, dir: sys.fd_t, name: []const u8) Tried {
        l.make(target, dir, name) catch |e| return .{ .done = true, .err = e };
        return .{ .done = true };
    }

    /// Put a new link in the place of `name` in one step, so that the name is never
    /// missing: the link is made under another name first.
    fn replace(l: *const Linker, target: []const u8, dir: sys.fd_t, name: []const u8) sys.Error!void {
        const at = if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, name, "/"), '/')) |k| k + 1 else 0;
        const tmp = core.alloc(u8, at + 8);
        @memcpy(tmp[0..at], name[0..at]);
        @memcpy(tmp[at..][0..2], "Cu");
        for (0..1000) |_| {
            try core.fs.randomName(tmp[at + 2 ..]);
            l.make(target, dir, tmp) catch |e| if (e == error.EEXIST) continue else return e;
            const r = sys.renameAt(dir, tmp, dir, name, .replace);
            // Renaming one of two hard links of a file to the other does nothing.
            if (r) |_| (if (!l.symbolic) sys.unlinkAt(dir, tmp) catch {}) else |_| sys.unlinkAt(dir, tmp) catch {};
            return r;
        }
        return error.EEXIST;
    }

    /// Link `name` in `dir` to `target0`; `shown` is the whole name of the link.
    /// `first` is the result of an attempt already made.
    fn one(l: *Linker, target0: []const u8, dir: sys.fd_t, name: []const u8, shown: []const u8, first: Tried) bool {
        var target = target0;
        const dst = core.qa(shown);
        const tried = if (first.done or l.relative) first else l.attempt(target, dir, name);
        var err = tried.err;
        const linked = tried.done and err == null;

        var st: ?sys.Stat = null;
        if (!l.symbolic and (!linked or l.made != null)) st = sys.statAt(sys.cwd, target, l.follow) catch |e| {
            core.fail(e, "failed to access {f}", .{core.qa(target)});
            return false;
        };
        var backup: ?[]const u8 = null;
        if (!linked) {
            if (st) |s| if (s.isDir() and !l.directories) {
                core.warn("{f}: hard link not allowed for directory", .{core.qf(target)});
                return false;
            };
            if (l.relative) target = relativeTo(target, shown);
            const may = l.force or l.ask or l.backup != .none;
            var there = false;
            if (may) if (sys.statAt(dir, name, .nofollow)) |old| {
                there = true;
                if (old.isDir()) {
                    core.warn("{f}: cannot overwrite directory", .{core.qf(shown)});
                    return false;
                }
                if (l.made) |m| if (m.contains(.{ .dev = old.dev(), .ino = old.ino })) {
                    core.warn("will not overwrite just-created {f} with {f}", .{ dst, core.qa(target) });
                    return false;
                };
                if (l.sameEntry(target0, dir, name, old)) {
                    core.warn("{f} and {f} are the same file", .{ core.qa(target), dst });
                    return false;
                }
                if (err == null or err.? == error.EEXIST) {
                    if (l.ask and !core.remove.ask("replace {f}? ", .{dst})) return false;
                    if (l.backup != .none) {
                        const b = copy.backupName(shown, l.backup, l.suffix);
                        sys.renameAt(dir, name, sys.cwd, b, .replace) catch |e| {
                            if (e != error.ENOENT) {
                                core.fail(e, "cannot backup {f}", .{dst});
                                return false;
                            }
                        };
                        backup = b;
                        there = false;
                    }
                }
            } else |e| if (e != error.ENOENT) {
                core.fail(e, "failed to access {f}", .{dst});
                return false;
            };
            err = null;
            (l.make(target, dir, name) catch |e| if (e == error.EEXIST and may) l.replace(target, dir, name) else e) catch |e| {
                err = e;
            };
        }
        if (err) |e| {
            l.report(e, dst, target);
            if (backup) |b| sys.renameAt(sys.cwd, b, dir, name, .replace) catch |x| core.fail(x, "cannot un-backup {f}", .{dst});
            return false;
        }
        if (l.made) |*m| if (st) |s| m.put(core.arena, .{ .dev = s.dev(), .ino = s.ino }, {}) catch core.oom();
        if (l.verbose) {
            if (backup) |b| core.out.print("{f} ~ ", .{core.qa(b)});
            core.out.print("{f} {c}> {f}\n", .{ dst, @as(u8, if (l.symbolic) '-' else '='), core.qa(target) });
        }
        return true;
    }

    fn report(l: *const Linker, e: sys.Error, dst: core.Quoted, target: []const u8) void {
        const to = core.qa(target);
        if (l.symbolic) {
            if (e != error.ENAMETOOLONG and target.len > 0) return core.fail(e, "failed to create symbolic link {f}", .{dst});
            return core.fail(e, "failed to create symbolic link {f} -> {f}", .{ dst, to });
        }
        switch (e) {
            error.EMLINK => core.fail(e, "failed to create hard link to {f}", .{to}),
            error.EDQUOT, error.EEXIST, error.ENOSPC, error.EROFS => core.fail(e, "failed to create hard link {f}", .{dst}),
            else => core.fail(e, "failed to create hard link {f} => {f}", .{ dst, to }),
        }
    }

    /// Whether removing `name` would remove the target too. For symbolic links the
    /// target may be missing, which is no reason to refuse.
    fn sameEntry(l: *const Linker, target: []const u8, dir: sys.fd_t, name: []const u8, old: sys.Stat) bool {
        const s = sys.statAt(sys.cwd, target, if (l.symbolic) .follow else l.follow) catch return false;
        if (!s.same(old)) return false;
        if (s.nlink == 1) return true;
        if (!std.mem.eql(u8, copy.baseName(target), copy.baseName(name))) return false;
        const a = sys.stat(core.fs.dirName(target)) catch return false;
        const b = sys.statAt(dir, core.fs.dirName(name), .follow) catch return false;
        return a.same(b);
    }
};

/// The text of a link at `link` that leads to `target` wherever both are moved to.
fn relativeTo(target: []const u8, link: []const u8) []const u8 {
    const dir = core.fs.canonical(core.fs.dirName(link), .none, false) catch return target;
    const to = core.fs.canonical(target, .none, false) catch return target;
    return core.fs.relative(dir, to);
}

fn run(args: []const []const u8) u8 {
    const O = enum { backup, b, directory, force, ask, logical, no_deref, physical, relative, symbolic, suffix, target, no_target, verbose, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .backup, .l = "backup", .arg = .optional },
        .{ .id = .b, .s = 'b' },
        .{ .id = .directory, .s = 'd', .l = "directory" },
        .{ .id = .directory, .s = 'F' },
        .{ .id = .no_deref, .s = 'n', .l = "no-dereference" },
        .{ .id = .no_target, .s = 'T', .l = "no-target-directory" },
        .{ .id = .force, .s = 'f', .l = "force" },
        .{ .id = .ask, .s = 'i', .l = "interactive" },
        .{ .id = .suffix, .s = 'S', .l = "suffix", .arg = .required },
        .{ .id = .target, .s = 't', .l = "target-directory", .arg = .required },
        .{ .id = .logical, .s = 'L', .l = "logical" },
        .{ .id = .physical, .s = 'P', .l = "physical" },
        .{ .id = .relative, .s = 'r', .l = "relative" },
        .{ .id = .symbolic, .s = 's', .l = "symbolic" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var l: Linker = .{};
    var backup = false;
    var kind: ?[]const u8 = null;
    var suffix: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var no_target = false;
    var through = true;
    while (p.next()) |x| switch (x.id) {
        .backup, .b => {
            backup = true;
            if (x.value) |v| kind = v;
        },
        .directory => l.directories = true,
        .force => {
            l.force = true;
            l.ask = false;
        },
        .ask => {
            l.force = false;
            l.ask = true;
        },
        .logical => l.follow = .follow,
        .physical => l.follow = .nofollow,
        .no_deref => through = false,
        .relative => l.relative = true,
        .symbolic => l.symbolic = true,
        .suffix => {
            backup = true;
            suffix = x.value;
        },
        .target => {
            if (target != null) core.die(1, "multiple target directories specified", .{});
            target = x.value;
            const st = sys.stat(x.value.?) catch |e| core.dieErr(1, e, "failed to access {f}", .{core.qa(x.value.?)});
            if (!st.isDir()) core.die(1, "target {f} is not a directory", .{core.qa(x.value.?)});
        },
        .no_target => no_target = true,
        .verbose => l.verbose = true,
        .help => core.help(),
        .version => core.version(),
    };
    var files = p.operands.items;
    if (files.len == 0) core.usageErr(1, "missing file operand", .{});
    if (l.relative and !l.symbolic) core.die(1, "cannot do --relative without --symbolic", .{});
    if (backup) l.backup = copy.backupKind(kind);
    l.suffix = copy.backupSuffix(suffix);

    var first: Tried = .{};
    var dir: ?sys.fd_t = null;
    if (no_target) {
        if (target != null) core.die(1, "cannot combine --target-directory and --no-target-directory", .{});
        if (files.len < 2) core.usageErr(1, "missing destination file operand after {f}", .{core.qa(files[0])});
        if (files.len > 2) core.usageErr(1, "extra operand {f}", .{core.qa(files[2])});
    } else if (files.len == 1 and target == null) {
        target = ".";
        dir = sys.cwd;
    } else {
        // Two names: most often the second is new, which one call settles.
        if (files.len == 2 and target == null and !l.relative) first = l.attempt(files[0], sys.cwd, files[1]);
        const look = !first.done or if (first.err) |e| e == error.EEXIST or e == error.ENOTDIR or e == error.EINVAL else false;
        if (look) {
            const d = target orelse files[files.len - 1];
            if (sys.open(d, .{ .directory = true, .nofollow = !through })) |fd| {
                dir = fd;
                if (target == null) files = files[0 .. files.len - 1];
                target = d;
                first = .{};
            } else |e| if (target != null or files.len > 2) core.dieErr(1, e, "target {f}", .{core.qa(d)});
        }
    }
    const fd = dir orelse return if (l.one(files[0], sys.cwd, files[1], files[1], first)) 0 else 1;
    if (files.len > 1 and l.force and l.backup != .numbered and !l.symbolic) l.made = .empty;
    var ok = true;
    for (files) |f| {
        const name = copy.baseName(f);
        if (!l.one(f, fd, name, core.join(target.?, name), .{})) ok = false;
    }
    return if (ok) 0 else 1;
}
