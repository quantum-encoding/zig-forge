//! umount: detach file systems. What it shares with mount is in ../zmount.

const std = @import("std");
const core = @import("core");
const mnt = @import("mnt");
const kernel = @import("kernel");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zumount [OPTION]... DIRECTORY|SOURCE...
    \\   or: zumount -a [-t TYPES] [-O OPTIONS]
    \\Detach file systems.
    \\
    \\  -a, --all            all, the last mounted first, but not /, proc, sysfs, devfs,
    \\                       devpts, rpc_pipefs and nfsd
    \\  -t, --types LIST     with -a, only these types, or all but these if LIST starts
    \\                       with "no"
    \\  -O, --test-opts LIST with -a, only those whose entry in /etc/fstab has these options
    \\  -A, --all-targets    every place where the file system is mounted
    \\  -R, --recursive      with all that is mounted below it
    \\  -l, --lazy           take it out of the tree now, detach it when it is not busy
    \\  -f, --force          even if a server does not answer
    \\  -r, --read-only      if it is busy, make it read-only instead
    \\  -q, --quiet          say nothing if it is not mounted
    \\  -v, --verbose        say what is done
    \\      --fake           do all but the last step
    \\  -c, --no-canonicalize  take the names as they are
    \\  -d, --detach-loop, -n, --no-mtab, -i, --internal-only
    \\                       accepted: the kernel frees loop devices by itself, and
    \\                       there is no mtab and no helper
    \\      --help           display this help and exit
    \\  -V, --version        output version information and exit
    \\
    \\Exit status: 0 all well, 1 usage, 32 one failed, 64 some of those of -a failed.
    \\
;

const Id = enum { all, types, test_opts, all_targets, recursive, lazy, force, read_only, quiet, verbose, fake, plain, nothing, help, version };
const Parser = core.opts.Parser(Id);

var flags: u32 = kernel.nofollow;
var read_only = false;
var quiet = false;
var verbose = false;
var fake = false;
var plain = false;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zumount", help, run);
}

fn run(args: []const []const u8) u8 {
    kernel.refuseSetId();
    var p: Parser = .init(args, &.{
        .{ .id = .all, .s = 'a', .l = "all" },
        .{ .id = .types, .s = 't', .l = "types", .arg = .required },
        .{ .id = .test_opts, .s = 'O', .l = "test-opts", .arg = .required },
        .{ .id = .all_targets, .s = 'A', .l = "all-targets" },
        .{ .id = .recursive, .s = 'R', .l = "recursive" },
        .{ .id = .lazy, .s = 'l', .l = "lazy" },
        .{ .id = .force, .s = 'f', .l = "force" },
        .{ .id = .read_only, .s = 'r', .l = "read-only" },
        .{ .id = .quiet, .s = 'q', .l = "quiet" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .fake, .l = "fake" },
        .{ .id = .plain, .s = 'c', .l = "no-canonicalize" },
        .{ .id = .nothing, .s = 'd', .l = "detach-loop" },
        .{ .id = .nothing, .s = 'n', .l = "no-mtab" },
        .{ .id = .nothing, .s = 'i', .l = "internal-only" },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .s = 'V', .l = "version" },
    });
    var all = false;
    var all_targets = false;
    var recursive = false;
    var types: ?[]const u8 = null;
    var test_opts: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .all => all = true,
        .types => types = o.value,
        .test_opts => test_opts = o.value,
        .all_targets => all_targets = true,
        .recursive => recursive = true,
        .lazy => flags |= kernel.detach,
        .force => flags |= kernel.force,
        .read_only => read_only = true,
        .quiet => quiet = true,
        .verbose => verbose = true,
        .fake => fake = true,
        .plain => plain = true,
        .nothing => {},
        .help => core.help(),
        .version => core.version(),
    };
    if (all) {
        if (p.operands.items.len > 0) core.usageErr(1, "unexpected number of arguments", .{});
        return everything(types, test_opts);
    }
    if (p.operands.items.len == 0) core.usageErr(1, "bad usage", .{});
    var status: u8 = 0;
    for (p.operands.items) |name| {
        // Read anew, as the one before may have changed it.
        const list: ?[]mnt.Mounted = kernel.mounted() catch null;
        const r = named(name, list, all_targets, recursive);
        if (r != 0) status = r;
    }
    return status;
}

/// Without /proc the kernel alone decides, by the path.
fn named(name: []const u8, known: ?[]mnt.Mounted, all_targets: bool, recursive: bool) u8 {
    const path = if (plain) name else core.fs.canonical(name, .all, false) catch name;
    const list = known orelse {
        if (all_targets or recursive) core.die(1, "cannot read the list of mounts", .{});
        return if (detach(null, path)) 0 else 32;
    };
    const here = kernel.at(list, path);
    if (here == null and !hasSource(list, name, path)) {
        if (sys.lstat(path)) |_| {} else |e| {
            if (e != error.ENOENT) {
                core.warn("{f}: {s}.", .{ core.qf(name), core.errno.message(e) });
            } else core.warn("{f}: no mount point specified.", .{core.qf(name)});
            return 32;
        }
        if (!quiet) core.warn("{f}: not mounted.", .{core.qf(name)});
        return 32;
    }
    if (all_targets) {
        // Every place of the same file system.
        const m = here orelse bySource(list, name, path).?;
        var ok = true;
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const x = &list[i];
            if (if (m.dev != null and x.dev != null) m.dev.? != x.dev.? else !std.mem.eql(u8, m.source, x.source)) continue;
            ok = (if (recursive) below(list, x) else detach(x, x.target)) and ok;
        }
        return if (ok) 0 else 32;
    }
    const m = here orelse one: {
        // By source: only if there is no doubt which is meant.
        const m = bySource(list, name, path).?;
        for (list) |*x| if (x != m and isSource(x, name, path)) {
            core.warn("{f}: mounted in several places; name one of them or use -A.", .{core.qf(name)});
            return 32;
        };
        break :one m;
    };
    // Something else may lie on top of it.
    return if (if (recursive) below(list, m) else detach(m, m.target)) 0 else 32;
}

fn isSource(m: *const mnt.Mounted, name: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, m.source, name) or std.mem.eql(u8, m.source, path)) return true;
    return false;
}

fn hasSource(list: []const mnt.Mounted, name: []const u8, path: []const u8) bool {
    return bySource(list, name, path) != null;
}

fn bySource(list: []const mnt.Mounted, name: []const u8, path: []const u8) ?*const mnt.Mounted {
    for (list) |*m| if (isSource(m, name, path)) return m;
    return null;
}

/// A mount and those below it, the last first. The tree is that of the kernel's
/// numbers, not of the names.
fn below(list: []const mnt.Mounted, top: *const mnt.Mounted) bool {
    const inside = core.alloc(bool, list.len);
    @memset(inside, false);
    var more = true;
    while (more) {
        more = false;
        for (list, inside) |*m, *in| {
            if (in.*) continue;
            const child = m == top or for (list, inside) |*x, y| {
                if (y and x.id == m.parent and x.id != m.id) break true;
            } else false;
            if (child) {
                in.* = true;
                more = true;
            }
        }
    }
    var i = list.len;
    while (i > 0) {
        i -= 1;
        if (inside[i] and !detach(&list[i], list[i].target)) return false;
    }
    return true;
}

fn detach(m: ?*const mnt.Mounted, target: []const u8) bool {
    if (!fake) kernel.umount(target, flags) catch |e| {
        if (e == error.EBUSY and read_only) {
            const keep = if (m) |x| x.flags() else 0;
            if (kernel.mount("none", target, "", mnt.ms.remount | mnt.ms.rdonly | keep, "")) {
                core.warn("{f} busy - remounted read-only", .{core.qf(target)});
                return true;
            } else |x| {
                core.warn("{f}: could not remount read-only: {s}.", .{ core.qf(target), core.errno.message(x) });
                return false;
            }
        }
        switch (e) {
            error.EINVAL => if (!quiet) core.warn("{f}: not mounted.", .{core.qf(target)}),
            error.EBUSY => core.warn("{f}: target is busy.", .{core.qf(target)}),
            error.EPERM => core.warn("{f}: must be superuser to unmount.", .{core.qf(target)}),
            error.ENOENT => core.warn("{f}: no mount point specified.", .{core.qf(target)}),
            else => core.warn("{f}: {s}.", .{ core.qf(target), core.errno.message(e) }),
        }
        return false;
    };
    if (verbose) if (m) |x| {
        core.out.print("{s}: {f} ({f}) unmounted\n", .{ core.name, kernel.shown(target), kernel.shown(x.source) });
    } else core.out.print("{s}: {f} unmounted\n", .{ core.name, kernel.shown(target) });
    return true;
}

fn everything(types: ?[]const u8, test_opts: ?[]const u8) u8 {
    const list = kernel.mounted() catch |e| core.dieErr(1, e, "cannot read the list of mounts", .{});
    var good: usize = 0;
    var bad: usize = 0;
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const m = &list[i];
        if (std.mem.eql(u8, m.target, "/")) continue;
        const kept = [_][]const u8{ "proc", "sysfs", "devfs", "devtmpfs", "devpts", "rpc_pipefs", "nfsd", "rootfs" };
        const skip = for (kept) |k| {
            if (std.mem.eql(u8, m.kind, k)) break true;
        } else false;
        if (skip) continue;
        if (types) |t| if (!mnt.typeMatches(m.kind, t)) continue;
        if (test_opts) |t| if (!mnt.optionsMatch(fstabOptions(m.target), t)) continue;
        if (detach(m, m.target)) good += 1 else bad += 1;
    }
    return if (bad == 0) 0 else if (good == 0) 32 else 64;
}

fn fstabOptions(target: []const u8) []const u8 {
    const text = core.input.readFile("/etc/fstab") catch return "";
    var f: mnt.Fstab = .init(text);
    var r: []const u8 = "";
    while (true) {
        const l = f.next(core.arena) catch |e| {
            if (e == error.OutOfMemory) core.oom();
            continue;
        } orelse return r;
        if (std.mem.eql(u8, l.target, target)) r = l.options;
    }
}
