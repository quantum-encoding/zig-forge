//! zip: make and change ZIP archives. The format itself is in ../zunzip/src/zip.zig.
//!
//! A changed archive is written beside the old one and takes its name only when it is
//! complete and on the disk, so a failure leaves the old one as it was.

const std = @import("std");
const core = @import("core");
const zip = @import("zip");
const sys = core.sys;
const flate = std.compress.flate;

pub const std_options = core.std_options;

const help =
    \\Usage: zzip [-OPTIONS] ARCHIVE[.zip] FILE... [-x PATTERN...] [-i PATTERN...]
    \\Put files into a ZIP archive, in place of members with the same names.
    \\ARCHIVE "-" is standard output, FILE "-" is standard input.
    \\
    \\  -r          with the contents of directories
    \\  -d          delete the members that match FILE, which are patterns
    \\  -u          only files that are newer than their members, or have none
    \\  -f          only files that are newer than their members
    \\  -0 ... -9   store only, or compress faster ... better (-6)
    \\  -j          leave out the directories of the names
    \\  -D          no members for directories
    \\  -y          store symbolic links as such, not the files they lead to
    \\  -X          leave out owners and exact times
    \\  -x, -i      leave out names that match, or put in only those
    \\  -@          read names of files from standard input, one on a line
    \\  -q          no messages but problems
    \\      --force-zip64  use the 64-bit form of the format for everything
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\Exit status: 0 all well, 3 the archive is damaged, 12 nothing to do, 15 cannot
    \\write, 16 usage, 18 a file is missing or cannot be read.
    \\
;

const Action = enum { add, freshen, update, delete };
var action: Action = .add;
var recurse = false;
var junk = false;
var no_dirs = false;
var keep_links = false;
var bare = false;
var quiet = false;
var from_stdin = false;
var force64 = false;
var level: u4 = 6;
var status: u8 = 0;

const Pattern = struct { text: []const u8, seen: bool = false };
var excluded: std.ArrayListUnmanaged(Pattern) = .empty;
var included: std.ArrayListUnmanaged(Pattern) = .empty;
var names: std.ArrayListUnmanaged([]const u8) = .empty;

var zone: core.time.Zone = undefined;
/// Where messages go: not into an archive on standard output.
var log: *core.Out = undefined;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zzip", help, run);
}

fn usageErr(comptime fmt: []const u8, args: anytype) noreturn {
    core.usageErr(16, fmt, args);
}

fn run(args: []const []const u8) u8 {
    core.write_error_status = 15;
    const given = parse(args) orelse usageErr("no archive given", .{});
    if (from_stdin) {
        var l: core.input.Lines = .init(0, '\n');
        while (l.next() catch |e| core.dieErr(18, e, "standard input", .{})) |x|
            if (x.text.len > 0) names.append(core.arena, core.dupe(x.text)) catch core.oom();
    }
    zone = .local();
    const to_stdout = std.mem.eql(u8, given, "-");
    log = if (to_stdout) core.errOut() else core.out;
    if (to_stdout and action != .add) usageErr("an archive on standard output cannot be changed", .{});
    // ".zip" is added to a name without a dot.
    const bare_name = std.mem.indexOfScalar(u8, core.copy.baseName(given), '.') == null;
    const target = if (to_stdout or !bare_name) given else std.mem.concat(core.arena, u8, &.{ given, ".zip" }) catch core.oom();
    if (!to_stdout) openOld(target);
    if (names.items.len == 0) {
        if (action == .add or action == .delete) usageErr("no files given", .{});
        // Without names, what is in the archive is brought up to date.
        if (old) |*z| for (z.entries) |*e| {
            const p = zip.safePath(core.arena, e.name) catch continue;
            if (sys.lstat(p)) |_| names.append(core.arena, p) catch core.oom() else |_| {}
        };
    }
    plan();
    if (work.items.len == 0 or !anything()) {
        if (action == .freshen or action == .update) return if (status != 0) status else 12;
        core.warn("nothing to do: {f}", .{core.qf(target)});
        return 12;
    }
    write(if (to_stdout) null else target);
    return status;
}

fn parse(args: []const []const u8) ?[]const u8 {
    var archive: ?[]const u8 = null;
    var list: enum { names, exclude, include } = .names;
    var plain = false;
    for (args) |a| {
        if (plain or a.len < 2 or a[0] != '-') {
            // "@" ends a list, as in Info-ZIP.
            if (list != .names and std.mem.eql(u8, a, "@")) {
                list = .names;
            } else switch (list) {
                .exclude => excluded.append(core.arena, .{ .text = a }) catch core.oom(),
                .include => included.append(core.arena, .{ .text = a }) catch core.oom(),
                .names => if (archive == null) {
                    archive = a;
                } else names.append(core.arena, a) catch core.oom(),
            }
            continue;
        }
        list = .names;
        if (a[1] == '-') {
            if (a.len == 2) {
                plain = true;
            } else if (std.mem.eql(u8, a, "--help")) {
                core.help();
            } else if (std.mem.eql(u8, a, "--version")) {
                core.version();
            } else if (std.mem.eql(u8, a, "--force-zip64")) {
                force64 = true;
            } else usageErr("unrecognized option '{s}'", .{a});
            continue;
        }
        for (a[1..], 1..) |c, k| switch (c) {
            'r' => recurse = true,
            'd' => action = .delete,
            'f' => action = .freshen,
            'u' => action = .update,
            '0'...'9' => level = @intCast(c - '0'),
            'j' => junk = true,
            'D' => no_dirs = true,
            'y' => keep_links = true,
            'X' => bare = true,
            'q' => quiet = true,
            '@' => from_stdin = true,
            'x', 'i' => {
                list = if (c == 'x') .exclude else .include;
                if (k + 1 < a.len) {
                    (if (c == 'x') &excluded else &included).append(core.arena, .{ .text = a[k + 1 ..] }) catch core.oom();
                    break;
                }
            },
            else => usageErr("invalid option -- '{f}'", .{core.q(&.{c})}),
        };
    }
    return archive;
}

fn matches(ps: []Pattern, name: []const u8) bool {
    var any = false;
    for (ps) |*p| if (core.glob.match(p.text, name, .{ .utf8 = core.utf8 })) {
        p.seen = true;
        any = true;
    };
    return any;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (!quiet) log.print(fmt, args);
}

// ── The archive that is changed ─────────────────────────────────────────────

const Input = struct {
    fd: sys.fd_t,
    at: u64 = 0,
    err: ?sys.Error = null,

    fn readAt(ctx: *anyopaque, off: u64, buf: []u8) error{ReadFailed}!void {
        const f: *Input = @ptrCast(@alignCast(ctx));
        f.get(off, buf) catch |e| {
            f.err = e;
            return error.ReadFailed;
        };
    }

    fn get(f: *Input, off: u64, buf: []u8) sys.Error!void {
        if (f.at != off) _ = try sys.seek(f.fd, std.math.cast(i64, off) orelse return error.EINVAL, .set);
        const n = try sys.readFull(f.fd, buf);
        f.at = off + n;
        if (n < buf.len) return error.EIO;
    }
};
var old_input: Input = undefined;
var old: ?zip.Archive = null;
var old_stat: ?sys.Stat = null;
var old_name: []const u8 = "";
var buffers: zip.Buffers = undefined;

fn openOld(path: []const u8) void {
    old_name = path;
    const fd = sys.open(path, .{ .nonblock = true }) catch |e| {
        if (e == error.ENOENT) {
            if (action == .delete or action == .freshen) core.dieErr(12, e, "{f}", .{core.qf(path)});
            return;
        }
        core.dieErr(15, e, "{f}", .{core.qf(path)});
    };
    const st = sys.fstat(fd) catch |e| core.dieErr(15, e, "{f}", .{core.qf(path)});
    // It is replaced and never written to, but one that may not be written to stays.
    if (st.isReg()) sys.close(sys.open(path, .{ .mode = .rw }) catch |e| core.dieErr(15, e, "{f}", .{core.qf(path)}));
    if (!st.isReg()) core.die(15, "{f}: not a regular file", .{core.qf(path)});
    old_stat = st;
    old_input = .{ .fd = fd };
    old = zip.Archive.open(core.arena, .{ .ctx = &old_input, .size = st.size, .readAt = Input.readAt }, .{}) catch |e| badOld(e);
    if (old.?.after > 0) core.die(3, "{f}: {d} bytes after the archive would be lost", .{ core.qf(path), old.?.after });
}

fn badOld(e: anyerror) noreturn {
    if (e == error.OutOfMemory) core.oom();
    core.die(3, "{f}: {s}", .{ core.qf(old_name), switch (e) {
        error.NotZip => "not a ZIP archive, or the end of it is missing",
        error.Ambiguous => "it has more than one end",
        error.MultiDisk => "part of an archive in several files, which is not supported",
        error.DirectoryTooLarge => "the directory of the archive is larger than 128 MiB",
        error.Overlap => "members overlap",
        error.ReadFailed => core.errno.message(old_input.err orelse error.EIO),
        else => "the archive is damaged",
    } });
}

// ── What goes in ────────────────────────────────────────────────────────────

const File = struct { path: []const u8, st: sys.Stat, stdin: bool = false };
/// A member of the new archive: from the old one, from a file, or a file in the place
/// of an old one.
const Work = struct { name: []const u8, entry: ?*const zip.Entry = null, file: ?File = null };
var work: std.ArrayListUnmanaged(Work) = .empty;
var by_name: std.StringHashMapUnmanaged(usize) = .empty;
var deletes = false;

fn anything() bool {
    if (deletes) return true;
    for (work.items) |w| if (w.file != null) return true;
    return false;
}

fn plan() void {
    const unwanted: []Pattern = if (action == .delete) core.arena.alloc(Pattern, names.items.len) catch core.oom() else &.{};
    if (action == .delete) for (unwanted, names.items) |*p, n| {
        p.* = .{ .text = n };
    };
    if (old) |*z| for (z.entries) |*e| {
        if (action == .delete) {
            const hit = matches(unwanted, e.name);
            if (hit and !matches(excluded.items, e.name)) {
                say("deleting: {f}\n", .{Text{ .s = e.name }});
                deletes = true;
                continue;
            }
        }
        by_name.put(core.arena, e.name, work.items.len) catch core.oom();
        work.append(core.arena, .{ .name = e.name, .entry = e }) catch core.oom();
    };
    if (action == .delete) {
        for (unwanted) |p| if (!p.seen) core.warn("warning: name not matched: {f}", .{core.qf(p.text)});
        // All of them: an archive of nothing, which says so.
        if (deletes and work.items.len == 0) {
            core.warn("warning: {f}: the archive is now empty", .{core.qf(old_name)});
            write(old_name);
            core.exit(status);
        }
        return;
    }
    var walk: core.fs.Walk = .{
        .operands = names.items,
        .recurse = recurse,
        .follow = if (keep_links) .never else .always,
        .sorted = true,
    };
    while (walk.next()) |v| {
        if (v.level == 0 and std.mem.eql(u8, v.path, "-")) {
            const now = sys.now(.real);
            var st = std.mem.zeroes(sys.Stat);
            st.mode = sys.S.IFREG | 0o600;
            st.uid = sys.geteuid();
            st.gid = sys.getegid();
            st.mtime = now;
            st.atime = now;
            put("-", .{ .path = "-", .st = st, .stdin = true });
            continue;
        }
        switch (v.kind) {
            .post => continue,
            .no_stat, .unreadable => {
                core.fail(v.err, "{f}", .{core.qf(v.path)});
                status = 18;
                continue;
            },
            .cycle => {
                core.warn("{f}: not entered again, as it contains itself", .{core.qf(v.path)});
                status = 18;
                continue;
            },
            .node, .pre => {},
        }
        const dir = v.st.isDir();
        if (!dir and !v.st.isReg() and !(v.st.isLink() and keep_links)) {
            core.warn("{f}: neither a file, a directory nor a symbolic link, left out", .{core.qf(v.path)});
            status = 18;
            continue;
        }
        if (dir and (no_dirs or junk)) continue;
        // The archive itself, when it is in a directory that goes into it.
        if (old_stat) |o| if (o.same(v.st)) continue;
        const name = memberName(v.path, dir) orelse continue;
        if (matches(excluded.items, name)) continue;
        if (included.items.len > 0 and !matches(included.items, name)) continue;
        put(name, .{ .path = core.dupe(v.path), .st = v.st });
    }
}

/// The name a file gets: relative, without "." and never leading out of the directory
/// where the archive will be extracted.
fn memberName(path: []const u8, dir: bool) ?[]const u8 {
    var from: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) {
        from = it.index;
    };
    if (from > 0) {
        const S = struct {
            var told = false;
        };
        if (!S.told) core.warn("leaving out {f} at the start of names", .{core.qa(path[0..from])});
        S.told = true;
    }
    var r: std.ArrayListUnmanaged(u8) = .empty;
    it = std.mem.tokenizeScalar(u8, path[from..], '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (r.items.len > 0) r.append(core.arena, '/') catch core.oom();
        r.appendSlice(core.arena, c) catch core.oom();
    }
    if (r.items.len == 0) return null;
    if (junk) return if (std.mem.lastIndexOfScalar(u8, r.items, '/')) |k| r.items[k + 1 ..] else r.items;
    if (dir) r.append(core.arena, '/') catch core.oom();
    if (r.items.len > 65535) {
        core.warn("{f}: the name is too long", .{core.qf(path)});
        status = 18;
        return null;
    }
    return r.items;
}

fn put(name: []const u8, file: File) void {
    const g = by_name.getOrPut(core.arena, name) catch core.oom();
    if (!g.found_existing) {
        if (action == .freshen) {
            _ = by_name.remove(name);
            return;
        }
        g.value_ptr.* = work.items.len;
        work.append(core.arena, .{ .name = name, .file = file }) catch core.oom();
        return;
    }
    const w = &work.items[g.value_ptr.*];
    if (w.file) |f| {
        // The same file twice is once enough.
        if (f.st.same(file.st)) return;
        core.die(16, "{f} and {f} would both be the member {f}", .{ core.qf(f.path), core.qf(file.path), core.qf(name) });
    }
    if (action != .add and file.st.mtime.sec <= timeOf(w.entry.?)) return;
    w.file = file;
}

fn timeOf(e: *const zip.Entry) i64 {
    if (e.mtime()) |t| return t;
    const d: zip.DosTime = .from(e.dos);
    const wall = core.time.daysFromCivil(d.year, d.month, d.day) * 86400 + @as(i64, d.hour) * 3600 + @as(i64, d.min) * 60 + d.sec;
    // The last second of the two that the format cannot tell apart.
    return (zone.toUnix(wall) orelse wall - zone.at(wall).off) + 1;
}

// ── Writing ─────────────────────────────────────────────────────────────────

/// The new archive. Stops at the first failure, unlike `core.Out`.
const Output = struct {
    fd: sys.fd_t,
    /// Bytes handed to the system: the position in the file.
    sent: u64 = 0,
    /// Can go back to fill in a header.
    seekable: bool,
    w: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, repeat: usize) std.Io.Writer.Error!usize {
        const o: *Output = @alignCast(@fieldParentPtr("w", w));
        o.emit(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            o.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..repeat) |_| o.emit(last);
        return n + last.len * repeat;
    }

    fn emit(o: *Output, b: []const u8) void {
        if (b.len == 0) return;
        sys.writeAll(o.fd, b) catch |e| cannotWrite(e);
        o.sent += b.len;
    }

    fn flush(o: *Output) void {
        o.emit(o.w.buffered());
        o.w.end = 0;
    }

    fn at(o: *const Output) u64 {
        return o.sent + o.w.end;
    }

    fn goTo(o: *Output, pos: u64) void {
        o.flush();
        _ = sys.seek(o.fd, @intCast(pos), .set) catch |e| cannotWrite(e);
        o.sent = pos;
    }
};

var out_buffer: [65536]u8 = undefined;
var in_buffer: [65536]u8 = undefined;
var window: [256 * 1024]u8 = undefined;
var compressor: flate.Compress = undefined;
var out: Output = undefined;
var target_name: []const u8 = "";
/// The unfinished archive, for a signal to remove.
var temporary: ?[]const u8 = null;

fn dropTemporary() void {
    if (temporary) |t| sys.unlinkAt(sys.cwd, t) catch {};
    temporary = null;
}

fn onSignal(n: c_int) callconv(.c) void {
    dropTemporary();
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

/// `Output` never fails, as it leaves by `cannotWrite`; this is for what cannot happen.
fn stopped() noreturn {
    cannotWrite(error.EIO);
}

fn cannotWrite(e: sys.Error) noreturn {
    core.dieErr(15, e, "cannot write {f}", .{core.qa(target_name)});
}

/// The format's functions fail only when `Output` does, which does not return, or when
/// a name with its fields is too long for the header.
fn ok(r: zip.WriteError!void, name: []const u8) void {
    r catch core.die(15, "{f}: the name is too long", .{core.qf(name)});
}

fn write(path: ?[]const u8) void {
    target_name = path orelse "standard output";
    var fd: sys.fd_t = 1;
    if (path) |p| {
        inline for (.{ "HUP", "INT", "TERM", "PIPE" }) |s| {
            const n = comptime core.proc.sig(s);
            if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
        }
        core.at_exit = &dropTemporary;
        // Through a link to where the archive is, so that the link stays.
        target_name = core.fs.canonical(p, .all_but_last, false) catch |e| cannotWrite(e);
        const k = if (std.mem.lastIndexOfScalar(u8, target_name, '/')) |i| i + 1 else 0;
        var random: [12]u8 = undefined;
        core.fs.randomName(&random) catch |e| cannotWrite(e);
        const t = std.mem.concat(core.arena, u8, &.{ target_name[0..k], ".zzip-", &random }) catch core.oom();
        // Noted first, so that a signal at any moment finds it.
        temporary = t;
        fd = sys.open(t, .{ .mode = .rw, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e| {
            temporary = null;
            cannotWrite(e);
        };
    }
    out = .{ .fd = fd, .seekable = path != null, .w = .{ .vtable = &.{ .drain = Output.drain }, .buffer = &out_buffer } };

    if (old) |*z| if (z.before > 0) copyFront(z);
    var directory: std.Io.Writer.Allocating = .init(core.arena);
    var count: u64 = 0;
    for (work.items) |*w| {
        const n = (if (w.file) |f| addFile(w, f) else addOld(w.entry.?)) orelse continue;
        ok(zip.writeCentral(&directory.writer, &n), w.name);
        count += 1;
    }
    const at = out.at();
    out.w.writeAll(directory.written()) catch stopped();
    ok(zip.writeEnd(&out.w, count, directory.written().len, at, if (old) |z| z.comment else "", force64), "");
    out.flush();
    if (path == null) return;

    sys.fchmod(fd, if (old_stat) |s| s.mode & 0o777 else 0o666 & ~sys.getUmask()) catch |e| cannotWrite(e);
    if (old_stat) |s| sys.fchown(fd, s.uid, s.gid) catch {};
    sys.fsync(fd) catch |e| if (e != error.EINVAL and e != error.EOPNOTSUPP) cannotWrite(e);
    sys.closeChecked(fd) catch |e| cannotWrite(e);
    // What another program put there meanwhile must not be lost.
    const now: ?sys.Stat = sys.lstat(target_name) catch null;
    if (if (old_stat) |s| now == null or !core.moved.unchanged(s, now.?) else now != null)
        core.die(15, "{f}: changed by another program meanwhile, so it stays as it is", .{core.qf(target_name)});
    sys.renameAt(sys.cwd, temporary.?, sys.cwd, target_name, .replace) catch |e| cannotWrite(e);
    temporary = null;
}

/// What stands before an archive, such as a self-extractor, stays there.
fn copyFront(z: *const zip.Archive) void {
    var at: u64 = 0;
    while (at < z.before) {
        const b = in_buffer[0..@intCast(@min(in_buffer.len, z.before - at))];
        old_input.get(at, b) catch |e| core.dieErr(3, e, "{f}", .{core.qf(old_name)});
        out.w.writeAll(b) catch stopped();
        at += b.len;
    }
}

fn addOld(e: *const zip.Entry) ?zip.New {
    const z = &old.?;
    const local = z.localExtra(core.arena, e) catch |x| badOld(x);
    var n: zip.New = .{
        .name = e.raw_name,
        .comment = e.comment,
        .extra_local = zip.keptFields(core.arena, local) catch core.oom(),
        .extra_central = zip.keptFields(core.arena, e.extra) catch core.oom(),
        .host = e.host,
        .version = e.version,
        .flags = e.flags,
        .method = e.method,
        .dos = e.dos,
        .crc = e.crc,
        .csize = e.csize,
        .size = e.size,
        .offset = out.at(),
        .internal = e.internal,
        .external = e.external,
        .zip64 = force64 or e.csize >= 0xffffffff or e.size >= 0xffffffff,
    };
    // The sizes are known now. In an encrypted member the flag also says what its
    // password is checked against, so there it stays.
    const later = e.encrypted() and e.flags & zip.flag_descriptor != 0;
    if (!later) n.flags &= ~zip.flag_descriptor;
    ok(zip.writeLocal(&out.w, &n), e.name);
    z.copyRaw(e, &out.w, &buffers) catch |x| badOld(x);
    if (later) zip.writeDescriptor(&out.w, &n) catch stopped();
    return n;
}

const Extra = struct { local: [32]u8, central: [32]u8, nl: usize, nc: usize };

/// Exact times and numeric owner, as Info-ZIP's fields UT and ux.
fn extras(st: sys.Stat, x: *Extra) void {
    var l: std.Io.Writer = .fixed(&x.local);
    var c: std.Io.Writer = .fixed(&x.central);
    if (std.math.cast(i32, st.mtime.sec)) |m| if (std.math.cast(i32, st.atime.sec)) |a| {
        l.writeAll("UT\x09\x00\x03") catch stopped();
        l.writeInt(i32, m, .little) catch stopped();
        l.writeInt(i32, a, .little) catch stopped();
        c.writeAll("UT\x05\x00\x03") catch stopped();
        c.writeInt(i32, m, .little) catch stopped();
    };
    for ([_]*std.Io.Writer{ &l, &c }) |w| {
        w.writeAll("ux\x0b\x00\x01\x04") catch stopped();
        w.writeInt(u32, st.uid, .little) catch stopped();
        w.writeByte(4) catch stopped();
        w.writeInt(u32, st.gid, .little) catch stopped();
    }
    x.nl = l.end;
    x.nc = c.end;
}

fn dosTime(st: sys.Stat) u32 {
    // Up to the next even second, as the format has no odd ones.
    const m = zone.tm(.{ .sec = st.mtime.sec +| @mod(st.mtime.sec, 2) });
    return zip.DosTime.pack(m.year, m.month, m.day, m.hour, m.min, m.sec);
}

/// Space saved in percent, rounded as Info-ZIP does.
fn percent(size: u64, csize: u64) u64 {
    if (size <= csize) return 0;
    return (1 + @as(u64, @intCast(@as(u128, 200) * (size - csize) / size))) / 2;
}

fn addFile(w: *const Work, f: File) ?zip.New {
    const kind = f.st.kind();
    var n: zip.New = .{
        .name = w.name,
        .dos = dosTime(f.st),
        .offset = out.at(),
        .external = f.st.mode << 16 | @as(u32, if (kind == sys.S.IFDIR) 0x10 else 0) | @as(u32, if (f.st.mode & 0o200 == 0) 1 else 0),
    };
    var x: Extra = undefined;
    if (!bare) {
        extras(f.st, &x);
        n.extra_local = core.dupe(x.local[0..x.nl]);
        n.extra_central = core.dupe(x.central[0..x.nc]);
    }
    const done = switch (kind) {
        sys.S.IFDIR => small(&n, ""),
        sys.S.IFLNK => link: {
            var b: [4096]u8 = undefined;
            const t = sys.readlinkAt(sys.cwd, f.path, &b) catch |e| {
                unreadable(f, e);
                break :link false;
            };
            break :link small(&n, t);
        },
        else => contents(&n, f),
    };
    if (!done) {
        // An old member stays rather than being lost.
        if (w.entry) |e| return addOld(e);
        return null;
    }
    say("{s}{f} ({s} {d}%)\n", .{ if (w.entry == null) "  adding: " else if (action == .freshen) "freshening: " else "updating: ", Text{ .s = w.name }, if (n.method == zip.deflated) "deflated" else "stored", percent(n.size, n.csize) });
    return n;
}

fn unreadable(f: File, e: sys.Error) void {
    core.fail(e, "cannot read {f}", .{core.qa(f.path)});
    status = 18;
}

fn small(n: *zip.New, data: []const u8) bool {
    n.size = data.len;
    n.csize = data.len;
    n.crc = std.hash.Crc32.hash(data);
    n.zip64 = force64;
    ok(zip.writeLocal(&out.w, n), n.name);
    out.w.writeAll(data) catch stopped();
    return true;
}

fn contents(n: *zip.New, f: File) bool {
    const fd = if (f.stdin) 0 else sys.open(f.path, .{ .nonblock = true }) catch |e| {
        unreadable(f, e);
        return false;
    };
    defer if (!f.stdin) sys.close(fd);
    if (!f.stdin) {
        const st = sys.fstat(fd) catch |e| {
            unreadable(f, e);
            return false;
        };
        if (!st.isReg()) {
            core.warn("{f}: changed into something else, left out", .{core.qf(f.path)});
            status = 18;
            return false;
        }
    }
    // Input of unknown length may need the large form; deflate adds a little to what
    // does not compress. /proc files say they are empty.
    n.zip64 = force64 or f.stdin or f.st.size >= 0xfff00000;
    if (level > 0 and (f.stdin or f.st.size > 0)) {
        n.method = zip.deflated;
        if (!pass(n, fd, f)) return false;
        if (n.csize < n.size or !out.seekable or f.stdin) return true;
        // It did not get smaller.
        n.method = zip.stored;
        n.csize = 0;
        n.size = 0;
        out.goTo(n.offset);
        sys.truncate(out.fd, n.offset) catch |e| cannotWrite(e);
        _ = sys.seek(fd, 0, .set) catch |e| {
            unreadable(f, e);
            return false;
        };
    }
    return pass(n, fd, f);
}

/// Write header and data of one file, from where it stands. False if the file cannot
/// be read; then nothing of it is left in the archive.
fn pass(n: *zip.New, fd: sys.fd_t, f: File) bool {
    var known: ?u32 = null;
    if (!out.seekable) {
        // The end of data that is only stored cannot be seen by one who reads the archive
        // as a stream, so there the header should have the length.
        if (n.method == zip.stored and !f.stdin) {
            known = measure(n, fd, f);
        } else n.flags |= zip.flag_descriptor;
    }
    if (n.method == zip.deflated) n.flags |= switch (level) {
        9, 8 => 2,
        2 => 4,
        1 => 6,
        else => 0,
    } else n.flags &= ~@as(u16, 6);
    ok(zip.writeLocal(&out.w, n), n.name);
    const data = out.at();
    if (n.method == zip.deflated) {
        const O = flate.Compress.Options;
        const levels = [_]O{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
        compressor = flate.Compress.init(&out.w, &window, .raw, levels[level - 1]) catch stopped();
    }
    var crc: std.hash.Crc32 = .init();
    var size: u64 = 0;
    while (true) {
        const got = sys.read(fd, &in_buffer) catch |e| {
            unreadable(f, e);
            if (!out.seekable) core.die(18, "the archive is incomplete", .{});
            out.goTo(n.offset);
            sys.truncate(out.fd, n.offset) catch |x| cannotWrite(x);
            return false;
        };
        if (got == 0) break;
        const b = in_buffer[0..got];
        crc.update(b);
        size += got;
        (if (n.method == zip.deflated) &compressor.writer else &out.w).writeAll(b) catch stopped();
    }
    if (n.method == zip.deflated) compressor.finish() catch stopped();
    const announced = n.size;
    n.size = size;
    n.crc = crc.final();
    n.csize = out.at() - data;
    if (known) |c| {
        if (c != n.crc or announced != size) core.die(18, "{f}: the file changed while it was read; the archive is incomplete", .{core.qf(f.path)});
        return true;
    }
    if (!n.fits()) core.die(18, "{f}: the file grew beyond 4 GiB while it was read", .{core.qf(f.path)});
    if (!out.seekable) {
        zip.writeDescriptor(&out.w, n) catch stopped();
        return true;
    }
    const end = out.at();
    out.goTo(n.offset);
    ok(zip.writeLocal(&out.w, n), n.name);
    out.goTo(end);
    return true;
}

/// Length and CRC-32 of a file, for its header. It is read again after that.
fn measure(n: *zip.New, fd: sys.fd_t, f: File) u32 {
    const failed = struct {
        fn x(file: File, e: sys.Error) noreturn {
            core.dieErr(18, e, "cannot read {f}; the archive is incomplete", .{core.qa(file.path)});
        }
    }.x;
    var crc: std.hash.Crc32 = .init();
    var size: u64 = 0;
    while (true) {
        const got = sys.read(fd, &in_buffer) catch |e| failed(f, e);
        if (got == 0) break;
        crc.update(in_buffer[0..got]);
        size += got;
    }
    _ = sys.seek(fd, 0, .set) catch |e| failed(f, e);
    n.size = size;
    n.csize = size;
    n.crc = crc.final();
    n.zip64 = n.zip64 or size >= 0xffffffff;
    return n.crc;
}

/// Text that cannot act on the terminal.
const Text = struct {
    s: []const u8,

    pub fn format(t: Text, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (t.s, 0..) |c, i| {
            if (c < 0x20 or c == 0x7f) {
                try w.writeByte('^');
                try w.writeByte(c ^ 0x40);
            } else if (c >= 0x80 and c < 0xa0 and (!core.utf8 or i > 0 and t.s[i - 1] == 0xc2)) {
                try w.writeByte('?');
            } else try w.writeByte(c);
        }
    }
};
