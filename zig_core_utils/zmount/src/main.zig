//! mount: attach file systems, change how they are attached, and list them. Options,
//! fstab and the list of mounts are in mnt.zig, system calls in kernel.zig.

const std = @import("std");
const core = @import("core");
const mnt = @import("mnt");
const kernel = @import("kernel");
const sys = core.sys;
const ms = mnt.ms;

pub const std_options = core.std_options;

const help =
    \\Usage: zmount [-t TYPES]
    \\   or: zmount [OPTION]... SOURCE DIRECTORY
    \\   or: zmount [OPTION]... SOURCE|DIRECTORY
    \\   or: zmount -a [OPTION]...
    \\List what is mounted; mount SOURCE at DIRECTORY; mount one entry of /etc/fstab;
    \\or, with -a, all that are not marked noauto. SOURCE may be LABEL=, UUID=,
    \\PARTLABEL= or PARTUUID=.
    \\
    \\  -a, --all            mount what /etc/fstab lists
    \\  -T, --fstab FILE     use FILE in place of /etc/fstab
    \\  -t, --types LIST     type of the file system; with -a or alone, only these
    \\                       types, or all but these if LIST starts with "no"
    \\  -O, --test-opts LIST with -a, only entries with these options
    \\  -o, --options LIST   options, with commas between
    \\  -r, --read-only      the same as -o ro
    \\  -w, --rw             the same as -o rw
    \\  -B, --bind           show a directory in a second place
    \\  -R, --rbind          the same with what is mounted below it
    \\  -M, --move           move a mount to another place
    \\      --make-shared, --make-slave, --make-private, --make-unbindable
    \\                       change what happens to mounts below; --make-rshared and so
    \\                       on for all below as well
    \\  -m, --mkdir[=MODE]   make DIRECTORY if it is missing
    \\      --source SOURCE, --target DIRECTORY
    \\                       say which is which
    \\  -f, --fake           do all but the last step
    \\  -v, --verbose        say what is done
    \\  -n, --no-mtab, -i, --internal-only
    \\                       accepted, as there is no mtab and no helper
    \\      --help           display this help and exit
    \\  -V, --version        output version information and exit
    \\
    \\Exit status: 0 all well, 1 usage or no such entry, 32 a mount failed, 64 some of
    \\those of -a failed.
    \\
;

const Id = enum { all, fstab, types, test_opts, options, ro, rw, bind, rbind, move, mkdir, source, target, fake, verbose, nothing, help, version };
const Parser = core.opts.Parser(Id);

var fake = false;
var verbose = false;
var fstab_path: []const u8 = "/etc/fstab";

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmount", help, run);
}

fn run(args: []const []const u8) u8 {
    kernel.refuseSetId();
    // --make-* are taken out first, as each may come more than once and in any number.
    var options: std.ArrayListUnmanaged(u8) = .empty;
    var rest: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "--make-")) if (mnt.propagationOf(a[7..]) != null) {
            add(&options, a[7..]);
            continue;
        };
        rest.append(core.arena, a) catch core.oom();
    }
    var p: Parser = .init(rest.items, &.{
        .{ .id = .all, .s = 'a', .l = "all" },
        .{ .id = .fstab, .s = 'T', .l = "fstab", .arg = .required },
        .{ .id = .types, .s = 't', .l = "types", .arg = .required },
        .{ .id = .test_opts, .s = 'O', .l = "test-opts", .arg = .required },
        .{ .id = .options, .s = 'o', .l = "options", .arg = .required },
        .{ .id = .ro, .s = 'r', .l = "read-only" },
        .{ .id = .ro, .l = "ro" },
        .{ .id = .rw, .s = 'w', .l = "rw" },
        .{ .id = .rw, .l = "read-write" },
        .{ .id = .bind, .s = 'B', .l = "bind" },
        .{ .id = .rbind, .s = 'R', .l = "rbind" },
        .{ .id = .move, .s = 'M', .l = "move" },
        .{ .id = .mkdir, .s = 'm', .l = "mkdir", .arg = .optional },
        .{ .id = .source, .l = "source", .arg = .required },
        .{ .id = .target, .l = "target", .arg = .required },
        .{ .id = .fake, .s = 'f', .l = "fake" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .nothing, .s = 'n', .l = "no-mtab" },
        .{ .id = .nothing, .s = 'i', .l = "internal-only" },
        .{ .id = .help, .s = 'h', .l = "help" },
        .{ .id = .version, .s = 'V', .l = "version" },
    });
    var all = false;
    var types: ?[]const u8 = null;
    var test_opts: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    while (p.next()) |o| switch (o.id) {
        .all => all = true,
        .fstab => fstab_path = o.value.?,
        .types => types = o.value,
        .test_opts => test_opts = o.value,
        .options => add(&options, o.value.?),
        .ro => add(&options, "ro"),
        .rw => add(&options, "rw"),
        .bind => add(&options, "bind"),
        .rbind => add(&options, "rbind"),
        .move => add(&options, "move"),
        .mkdir => {
            if (o.value) |v| if (mnt.mode(v) == null) core.usageErr(1, "invalid mode: {f}", .{core.q(v)});
            add(&options, if (o.value) |v| std.mem.concat(core.arena, u8, &.{ "x-mount.mkdir=", v }) catch core.oom() else "x-mount.mkdir");
        },
        .source => source = o.value,
        .target => target = o.value,
        .fake => fake = true,
        .verbose => verbose = true,
        .nothing => {},
        .help => core.help(),
        .version => core.version(),
       
    };
    var words = p.operands.items;
    if (all) {
        if (words.len > 0 or source != null or target != null) usage();
        return mountAll(types, test_opts, options.items);
    }
    if (source == null and target == null and words.len == 0) {
        if (options.items.len > 0) usage();
        return list(types);
    }
    if (source == null and (words.len == 2 or target != null and words.len == 1)) {
        source = words[0];
        words = words[1..];
    }
    if (target == null and source != null and words.len == 1) {
        target = words[0];
        words = words[1..];
    }
    if (words.len > 1 or words.len == 1 and (source != null or target != null)) usage();
    if (source != null and target != null) return one(source.?, target.?, types, options.items);
    return byName(source orelse target orelse words[0], types, options.items);
}

fn usage() noreturn {
    core.usageErr(1, "bad usage", .{});
}

fn add(list_: *std.ArrayListUnmanaged(u8), word: []const u8) void {
    if (list_.items.len > 0) list_.append(core.arena, ',') catch core.oom();
    list_.appendSlice(core.arena, word) catch core.oom();
}

fn joined(a: []const u8, b: []const u8) []const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return std.mem.concat(core.arena, u8, &.{ a, ",", b }) catch core.oom();
}

fn parseOptions(text: []const u8) mnt.Options {
    const o = mnt.Options.parse(core.arena, text) catch |e| switch (e) {
        error.OutOfMemory => core.oom(),
        error.BadMode => core.die(1, "invalid mode in {f}", .{core.q(text)}),
        error.TooManyChanges => core.die(1, "too many changes of propagation", .{}),
    };
    return o;
}

fn mountsOrDie() []mnt.Mounted {
    return kernel.mounted() catch |e| core.dieErr(1, e, "cannot read the list of mounts", .{});
}

/// "." and links resolved, as the kernel lists it. A path that is not there stays.
fn real(path: []const u8) []const u8 {
    return core.fs.canonical(path, .all, false) catch path;
}

// ── Listing ─────────────────────────────────────────────────────────────────

fn list(types: ?[]const u8) u8 {
    for (mountsOrDie()) |*m| {
        if (types) |t| if (!mnt.typeMatches(m.kind, t)) continue;
        core.out.print("{f} on {f} type {f} (", .{ kernel.shown(m.source), kernel.shown(m.target), kernel.shown(m.kind) });
        var w: std.Io.Writer.Allocating = .init(core.arena);
        m.writeOptions(&w.writer) catch core.oom();
        core.out.print("{f})\n", .{kernel.shown(w.written())});
    }
    return 0;
}

// ── fstab ───────────────────────────────────────────────────────────────────

fn fstab() []const mnt.Line {
    const text = core.input.readFile(fstab_path) catch |e| {
        // One that is not there is an empty one, unless it was asked for.
        if (e == error.ENOENT and std.mem.eql(u8, fstab_path, "/etc/fstab")) return &.{};
        core.dieErr(1, e, "{f}", .{core.qf(fstab_path)});
    };
    var r: std.ArrayListUnmanaged(mnt.Line) = .empty;
    var f: mnt.Fstab = .init(text);
    while (true) {
        const l = f.next(core.arena) catch |e| {
            if (e == error.OutOfMemory) core.oom();
            core.warn("{f}: parse error at line {d} -- ignored", .{ core.qf(fstab_path), f.number });
            continue;
        } orelse return r.items;
        r.append(core.arena, l) catch core.oom();
    }
}

fn mountAll(types: ?[]const u8, test_opts: ?[]const u8, extra: []const u8) u8 {
    var good: usize = 0;
    var bad: usize = 0;
    for (fstab()) |l| {
        const text = joined(l.options, extra);
        const o = parseOptions(text);
        const root = std.mem.eql(u8, l.target, "/");
        if (l.isSwap() or root or o.noauto or std.mem.eql(u8, l.target, "none") or
            types != null and !mnt.typeMatches(l.kind, types.?) or
            test_opts != null and !mnt.optionsMatch(l.options, test_opts.?))
        {
            state(l.target, "ignored");
            continue;
        }
        const src = find(l.source) orelse {
            if (o.nofail) continue;
            core.warn("{f}: can't find {f}.", .{ core.qf(l.target), core.qf(l.source) });
            bad += 1;
            continue;
        };
        // Read each time, as an entry may lie on the one before it.
        if (isMounted(mountsOrDie(), src, l, &o)) {
            state(l.target, "already mounted");
            good += 1;
            continue;
        }
        // Quiet about what is only missing, not about what is there and fails.
        if (o.nofail and src.len > 0 and src[0] == '/') if (sys.stat(src)) |_| {} else |e| if (e == error.ENOENT or e == error.ENXIO) continue;
        if (attach(src, l.target, l.kind, text)) {
            state(l.target, "successfully mounted");
            good += 1;
        } else bad += 1;
    }
    return if (bad == 0) 0 else if (good == 0) 32 else 64;
}

fn state(target: []const u8, what: []const u8) void {
    if (!verbose) return;
    core.out.print("{f}", .{kernel.shown(target)});
    if (target.len < 25) core.out.splat(' ', 25 - target.len);
    core.out.print(": {s}\n", .{what});
}

fn isMounted(ms_list: []const mnt.Mounted, src: []const u8, l: mnt.Line, o: *const mnt.Options) bool {
    const target = real(l.target);
    if (o.set & ms.bind != 0) {
        const a = sys.stat(src) catch return false;
        const b = sys.stat(target) catch return false;
        return kernel.at(ms_list, target) != null and a.same(b);
    }
    const s = if (src.len > 0 and src[0] == '/') real(src) else src;
    for (ms_list) |*m| {
        if (!std.mem.eql(u8, m.target, target)) continue;
        if (std.mem.eql(u8, m.source, s)) return true;
        // The root of the system is often listed under another name than its device's.
        if (m.dev) |d| if (sys.stat(s)) |st| if (st.kind() == sys.S.IFBLK and d == @as(u64, st.rdev_major) << 32 | st.rdev_minor) return true else {} else |_| {};
    }
    return false;
}

/// One operand: an entry of fstab by its directory or its source, or, to remount, a
/// mount point.
fn byName(name: []const u8, types: ?[]const u8, extra: []const u8) u8 {
    const o = parseOptions(extra);
    if (o.set & ms.remount != 0 or o.changes > 0 and o.set & (ms.bind | ms.move) == 0) return one("", name, types, extra);
    const path = real(name);
    const src = find(name) orelse name;
    const lines = fstab();
    // The last entry for a directory, as it would lie on top.
    var hit: ?mnt.Line = null;
    for (lines) |l| if (!l.isSwap() and (std.mem.eql(u8, l.target, name) or std.mem.eql(u8, l.target, path))) {
        hit = l;
    };
    if (hit == null) for (lines) |l| {
        if (l.isSwap()) continue;
        if (std.mem.eql(u8, l.source, name) or std.mem.eql(u8, find(l.source) orelse continue, src)) {
            hit = l;
            break;
        }
    };
    const l = hit orelse {
        core.warn("{f}: can't find in {s}.", .{ core.qf(name), fstab_path });
        return 1;
    };
    return one(l.source, l.target, types orelse l.kind, joined(l.options, extra));
}

// ── Sources by name ─────────────────────────────────────────────────────────

/// The device that LABEL=, UUID= and so on stand for; other names stay as they are.
fn find(source: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, source, '=') orelse return source;
    const tag = source[0..eq];
    var value = source[eq + 1 ..];
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
    const dir = if (std.mem.eql(u8, tag, "LABEL")) "/dev/disk/by-label" else if (std.mem.eql(u8, tag, "UUID")) "/dev/disk/by-uuid" else if (std.mem.eql(u8, tag, "PARTLABEL")) "/dev/disk/by-partlabel" else if (std.mem.eql(u8, tag, "PARTUUID")) "/dev/disk/by-partuuid" else return source;
    if (value.len == 0) return null;
    if (linked(dir, value)) |p| return p;
    const by_label = std.mem.eql(u8, tag, "LABEL");
    if (!by_label and !std.mem.eql(u8, tag, "UUID")) return null;
    // No device manager keeps such links: look at the devices themselves.
    const text = core.input.readFile("/proc/partitions") catch return null;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        const major = w.next() orelse continue;
        if (!std.ascii.isDigit(major[0])) continue;
        _ = w.next();
        _ = w.next();
        const dev = core.join("/dev", w.next() orelse continue);
        const f = probe(dev) orelse continue;
        if (by_label and std.mem.eql(u8, f.labelText(), value) or !by_label and std.ascii.eqlIgnoreCase(f.uuidText(), value)) return dev;
    }
    return null;
}

/// udev's links write odd characters of a name as \x20.
fn linked(dir: []const u8, value: []const u8) ?[]const u8 {
    const hex = "0123456789abcdef";
    var name: std.ArrayListUnmanaged(u8) = .empty;
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80 or std.mem.indexOfScalar(u8, "#+-.:=@_", c) != null) {
            name.append(core.arena, c) catch core.oom();
        } else name.appendSlice(core.arena, &.{ '\\', 'x', hex[c >> 4], hex[c & 15] }) catch core.oom();
    }
    if (std.mem.eql(u8, name.items, ".") or std.mem.eql(u8, name.items, "..")) return null;
    return core.fs.canonical(core.join(dir, name.items), .all, false) catch null;
}

var probe_buffer: [mnt.probe_len]u8 = undefined;

fn probe(dev: []const u8) ?mnt.Found {
    const fd = sys.open(dev, .{ .nonblock = true }) catch return null;
    defer sys.close(fd);
    const n = sys.readFull(fd, &probe_buffer) catch return null;
    return mnt.probe(probe_buffer[0..n]);
}

// ── Mounting ────────────────────────────────────────────────────────────────

fn one(source: []const u8, target: []const u8, types: ?[]const u8, text: []const u8) u8 {
    const src = find(source) orelse {
        core.warn("{f}: can't find {f}.", .{ core.qf(target), core.qf(source) });
        return 1;
    };
    return if (attach(src, target, types orelse "auto", text)) 0 else 32;
}

fn told(target: []const u8, comptime fmt: []const u8, args: anytype) bool {
    core.warn("{f}: " ++ fmt, .{core.qf(target)} ++ args);
    return false;
}

fn attach(source: []const u8, given: []const u8, kind: []const u8, text: []const u8) bool {
    const o = parseOptions(text);
    if (o.unsupported) |w| return told(given, "option {f} is not supported", .{core.q(w)});
    const how = o.set & (ms.remount | ms.move | ms.bind);
    if (how & ms.move != 0 and how != ms.move) return told(given, "--move goes with no other operation", .{});

    if (o.mkdir) |m| if (how & ms.remount == 0) makeTarget(given, m);
    const target = core.fs.canonical(given, .all, false) catch |e|
        return if (e == error.ENOENT) told(given, "mount point does not exist.", .{}) else told(given, "{s}.", .{core.errno.message(e)});

    if (how == 0 and source.len == 0) {
        // Only its propagation changes.
        return propagate(target, &o);
    }
    if (fake) {
        if (verbose) core.out.print("{s}: {f} mounted on {f}.\n", .{ core.name, kernel.shown(source), kernel.shown(target) });
        return true;
    }
    if (how & ms.remount != 0) {
        if (!remount(source, target, &o)) return false;
    } else if (how & ms.move != 0) {
        const from = realSource(source, target) orelse return false;
        kernel.mount(from, target, "none", ms.move, "") catch |e| return refused(e, from, target, "");
        if (verbose) core.out.print("{s}: {f} moved to {f}.\n", .{ core.name, kernel.shown(from), kernel.shown(target) });
    } else if (how & ms.bind != 0) {
        if (!bind(source, target, &o)) return false;
    } else {
        if (!new(source, target, kind, &o)) return false;
        if (verbose) core.out.print("{s}: {f} mounted on {f}.\n", .{ core.name, kernel.shown(source), kernel.shown(target) });
    }
    return propagate(target, &o);
}

/// Every step of a missing mount point is made, and none through what was not there
/// before, by `core.fs.enter`.
fn makeTarget(path: []const u8, perm: u32) void {
    if (sys.stat(path)) |_| return else |e| if (e != error.ENOENT) return;
    if (fake) return;
    var bad: []const u8 = path;
    const at = core.fs.enter(path, perm, null, &bad) catch |e| return core.fail(e, "cannot create directory {f}", .{core.qa(bad)});
    defer at.close();
    // The mode as asked for, whatever the umask.
    const old = sys.umask(0);
    defer _ = sys.umask(old);
    sys.mkdirAt(at.dir, at.name, perm) catch |e| core.fail(e, "cannot create directory {f}", .{core.qa(path)});
}

fn realSource(source: []const u8, target: []const u8) ?[]const u8 {
    return core.fs.canonical(source, .all, false) catch |e| {
        _ = if (e == error.ENOENT) told(target, "special device {f} does not exist.", .{core.qf(source)}) else told(target, "{f}: {s}.", .{ core.qf(source), core.errno.message(e) });
        return null;
    };
}

fn propagate(target: []const u8, o: *const mnt.Options) bool {
    for (o.propagation[0..o.changes]) |c| {
        if (fake) continue;
        kernel.mount("none", target, "none", c, "") catch |e|
            return if (e == error.EINVAL) told(target, "not mount point or bad option.", .{}) else refused(e, "none", target, "");
    }
    return true;
}

/// Changes a mount and keeps the restrictions it has. The kernel would drop those that
/// are not named: "remount,ro" would allow set-user-ID programs again.
fn remount(source: []const u8, target: []const u8, o: *const mnt.Options) bool {
    const now = kernel.at(mountsOrDie(), target) orelse return told(target, "mount point not mounted or bad option.", .{});
    var super: u32 = 0;
    // Those of the file system stand in the second list.
    for ([_]struct { []const u8, u32 }{ .{ "sync", ms.synchronous }, .{ "dirsync", ms.dirsync }, .{ "mand", ms.mandlock }, .{ "lazytime", ms.lazytime } }) |w| {
        if (mnt.hasOption(now.super, w[0])) super |= w[1];
    }
    const flags = o.over(now.flags() | super) | ms.remount;
    const from = if (source.len > 0) source else now.source;
    kernel.mount(from, target, now.kind, flags & ~ms.rec, if (o.set & ms.bind != 0) "" else o.data) catch |e|
        return if (e == error.EINVAL) told(target, "mount point not mounted or bad option.", .{}) else refused(e, from, target, now.kind);
    if (verbose) core.out.print("{s}: {f} {s} on {f}.\n", .{ core.name, kernel.shown(from), if (o.set & ms.bind != 0) "bound" else "mounted", kernel.shown(target) });
    return true;
}

fn bind(source: []const u8, target: []const u8, o: *const mnt.Options) bool {
    const from = realSource(source, target) orelse return false;
    kernel.mount(from, target, "none", o.set & (ms.bind | ms.rec | ms.silent), "") catch |e| return refused(e, from, target, "");
    // The kernel leaves other flags out of the first call, without a word.
    if (o.changesMount()) {
        const now = if (kernel.at(mountsOrDie(), target)) |m| m.flags() else 0;
        kernel.mount("none", target, "none", o.over(now) & ms.per_mount | ms.bind | ms.remount, "") catch |e| {
            // Rather nothing than a mount that allows what was to be forbidden.
            kernel.umount(target, kernel.detach | kernel.nofollow) catch {};
            return refused(e, from, target, "");
        };
        if (o.set & ms.rec != 0 and verbose) core.warn("the options hold for {f} but not for what is mounted below it", .{core.qf(target)});
    }
    if (verbose) core.out.print("{s}: {f} bound on {f}.\n", .{ core.name, kernel.shown(from), kernel.shown(target) });
    return true;
}

fn new(source: []const u8, target: []const u8, kinds: []const u8, o: *const mnt.Options) bool {
    var kind = kinds;
    const flags = o.set & ~(ms.bind | ms.remount | ms.move | ms.rec);
    if (std.mem.eql(u8, kinds, "auto") or kinds.len == 0) {
        const st = sys.stat(source) catch |e|
            return if (e == error.ENOENT) told(target, "special device {f} does not exist.", .{core.qf(source)}) else refused(e, source, target, "");
        if (st.isReg()) return told(target, "{f} is a file; mounting files through loop devices is not supported.", .{core.qf(source)});
        if (st.kind() != sys.S.IFBLK) return told(target, "{f} is not a block device.", .{core.qf(source)});
        const fd = sys.open(source, .{}) catch |e| return refused(e, source, target, "");
        const n = sys.readFull(fd, &probe_buffer) catch |e| {
            sys.close(fd);
            return refused(e, source, target, "");
        };
        sys.close(fd);
        const f = mnt.probe(probe_buffer[0..n]) orelse
            return told(target, "wrong fs type, or none that is known, on {f}; say which with -t.", .{core.qf(source)});
        kind = core.dupe(f.kind);
    } else if (std.mem.indexOfScalar(u8, kinds, ',') != null or std.mem.startsWith(u8, kinds, "no") and typeMissing(kinds)) {
        return told(target, "one type is needed, not {f}.", .{core.q(kinds)});
    }
    const from = if (source.len > 0 and source[0] == '/') real(source) else source;
    kernel.mount(from, target, kind, flags, o.data) catch |e| {
        // A medium that cannot be written to; as mount(8) does, and says.
        if ((e == error.EROFS or e == error.EACCES) and flags & ms.rdonly == 0 and o.clear & ms.rdonly == 0 and isBlock(from)) {
            if (kernel.mount(from, target, kind, flags | ms.rdonly, o.data)) {
                core.warn("{f}: WARNING: source write-protected, mounted read-only.", .{core.qf(target)});
                return true;
            } else |_| {}
        }
        return refused(e, from, target, kind);
    };
    return true;
}

fn isBlock(path: []const u8) bool {
    const st = sys.stat(path) catch return false;
    return st.kind() == sys.S.IFBLK;
}

/// No file system of the kernel has this name.
fn typeMissing(kind: []const u8) bool {
    const text = core.input.readFile("/proc/filesystems") catch return false;
    var it = std.mem.tokenizeAny(u8, text, "\t\n ");
    while (it.next()) |w| if (std.mem.eql(u8, w, kind)) return false;
    return true;
}

fn refused(e: sys.Error, source: []const u8, target: []const u8, kind: []const u8) bool {
    const src = core.qf(source);
    // Without the right to mount, the kernel does not look so far.
    if (e == error.EPERM and source.len > 0 and source[0] == '/') if (sys.stat(source)) |_| {} else |x| if (x == error.ENOENT)
        return told(target, "special device {f} does not exist.", .{src});
    return switch (e) {
        error.EPERM, error.EACCES => told(target, "permission denied.", .{}),
        error.EBUSY => told(target, "{f} already mounted or mount point busy.", .{src}),
        error.ENOENT => told(target, "special device {f} does not exist.", .{src}),
        error.ENOTBLK => told(target, "{f} is not a block device.", .{src}),
        error.ENXIO => told(target, "{f} is not a valid block device.", .{src}),
        error.ENODEV => told(target, "unknown filesystem type {f}.", .{core.q(kind)}),
        error.EINVAL => told(target, "wrong fs type, bad option, bad superblock on {f}, or other error.", .{src}),
        error.EROFS => told(target, "cannot mount {f} read-only.", .{src}),
        error.ENOTDIR => told(target, "mount point is not a directory.", .{}),
        else => told(target, "{s}.", .{core.errno.message(e)}),
    };
}
