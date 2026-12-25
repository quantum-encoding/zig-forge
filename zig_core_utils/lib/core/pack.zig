//! Files of the compression utilities: which file becomes which, and replacing one
//! by the other without ever being able to lose the data.
//!
//! The new file is written under a temporary name in the same directory. Only when
//! it is complete, checked, given what else the original carries, and safely on the
//! disk does it get its name. The original is removed last, and only if the name is on
//! the disk too, if nothing it carries would go with it, and if it is still the file
//! that was read. After any failure the original is untouched.
//!
//! Waiting for the disk takes longer than all the rest for a small file. So files go
//! through these steps in groups, each step for the whole group before the next.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const codec = @import("codec.zig");
const Format = codec.Format;
const out = core.out;

pub const Tool = struct {
    /// Name of the format in messages and the suffix that compressing adds.
    format: Format,
    /// Suffixes that decompressing takes away, with what replaces them.
    suffixes: []const [2][]const u8,
    /// Formats it decodes.
    accepts: []const Format,
    /// Status when a file was skipped but nothing failed.
    warning: u8 = 2,
    /// How messages name standard input.
    stdin: []const u8 = "stdin",
};

pub const Job = struct {
    tool: *const Tool,
    decompress: bool = false,
    to_stdout: bool = false,
    @"test": bool = false,
    keep: bool = false,
    force: bool = false,
    recurse: bool = false,
    quiet: bool = false,
    verbose: u8 = 0,
    level: u4 = 6,
    /// Store the name and time in the output, or take them from the input.
    names: ?bool = null,
    /// Given with --suffix, in place of the usual one.
    suffix: ?[]const u8 = null,

    status: u8 = 0,
    /// The disk was full while originals that are done with still took up room.
    crowded: bool = false,

    fn fail(j: *Job) void {
        if (j.status != 70) j.status = 1;
    }

    fn skipped(j: *Job) void {
        if (j.status == 0) j.status = j.tool.warning;
    }

    /// A message about a file that is left alone, which -q silences.
    fn skip(j: *Job, comptime fmt: []const u8, args: anytype) void {
        if (!j.quiet) core.warn(fmt, args);
        j.skipped();
    }
};

var in_buf: [128 * 1024]u8 = undefined;

/// The temporary files, which a signal that ends the program has to remove: those of
/// the group, and last the one being written.
var temporary: [group_max + 1]?[]const u8 = @splat(null);

fn onSignal(n: c_int) callconv(.c) void {
    for (temporary) |x| if (x) |t| sys.unlinkAt(sys.cwd, t) catch {};
    // The default action again, so that whoever waits learns of the signal.
    const s: u8 = @intCast(n);
    sys.onSignal(s, .default) catch {};
    sys.maskSignal(s, false);
    sys.kill(sys.getpid(), s) catch {};
    sys.exit(128 +| s);
}

/// Work through the operands; without any, standard input to standard output.
pub fn run(j: *Job, files: []const []const u8) u8 {
    inline for (.{ "HUP", "INT", "TERM" }) |s| {
        const n = comptime core.proc.sig(s);
        if (!sys.isIgnored(n)) sys.onSignal(n, .{ .call = onSignal }) catch {};
    }
    if (files.len == 0) stream(j, 0, j.tool.stdin);
    for (files) |f| {
        if (std.mem.eql(u8, f, "-")) stream(j, 0, j.tool.stdin) else file(j, f);
    }
    finishGroup(j);
    if (j.to_stdout or files.len == 0) sys.closeChecked(1) catch |e| {
        core.fail(e, "stdout", .{});
        j.fail();
    };
    return j.status;
}

fn accepted(j: *const Job, f: Format) bool {
    return std.mem.indexOfScalar(Format, j.tool.accepts, f) != null;
}

/// Decode or encode `fd` to standard output, or to nowhere for a test.
fn stream(j: *Job, fd: sys.fd_t, name: []const u8) void {
    if (!j.force and !j.@"test") {
        // Binary data on a terminal is a mistake in either direction.
        const end: sys.fd_t = if (j.decompress) fd else 1;
        if (sys.isatty(end)) {
            core.warn("compressed data not {s} a terminal. Use -f to force {s}compression.", .{
                if (j.decompress) "read from" else "written to", if (j.decompress) "de" else "",
            });
            return j.fail();
        }
    }
    var src: codec.Source = .init(fd, &in_buf);
    var sink: codec.Sink = .{ .fd = if (j.@"test") null else 1 };
    // A file as standard input has a time worth keeping, but no name to tell.
    var o: codec.Origin = .{};
    if (!j.decompress and (j.names orelse true)) if (sys.fstat(fd)) |st| {
        if (st.isReg()) o.mtime = std.math.cast(u32, st.mtime.sec) orelse 0;
    } else |_| {};
    _ = transform(j, &src, &sink, name, "stdout", o);
}

/// One conversion. Reports whatever goes wrong and says whether all went well.
fn transform(j: *Job, src: *codec.Source, sink: *codec.Sink, name: []const u8, target: []const u8, origin: codec.Origin) bool {
    if (!j.decompress) {
        codec.gzip(src, sink, j.level, origin) catch |e| return explain(j, e, src, sink, name, target);
        return true;
    }
    const f = codec.detect(src) catch |e| return explain(j, e, src, sink, name, target);
    if (f == null or !accepted(j, f.?)) {
        // With -dcf anything else passes unchanged, so that zcat works on all files.
        if (j.force and j.to_stdout) {
            copy(src, sink) catch |e| return explain(j, e, src, sink, name, target);
            return true;
        }
        // Too little to hold a signature.
        const least: usize = if (j.tool.format == .gzip) 2 else 1;
        const cut = src.reader.bufferedLen() < least and j.tool.format != .xz;
        return explain(j, if (cut) error.Truncated else error.Unrecognized, src, sink, name, target);
    }
    const r = codec.decode(f.?, src, sink) catch |e| return explain(j, e, src, sink, name, target);
    if (r.trailing_garbage) j.skip("{f}: decompression OK, trailing garbage ignored", .{shown(j, name)});
    return true;
}

fn copy(src: *codec.Source, sink: *codec.Sink) codec.Error!void {
    while (!try src.atEnd()) {
        const b = src.reader.buffered();
        try sink.write(b);
        src.reader.toss(b.len);
    }
}

/// A name for a message. The words for standard input are no file name to quote.
fn shown(j: *const Job, name: []const u8) core.Quoted {
    var n = core.qf(name);
    if (std.mem.eql(u8, name, j.tool.stdin)) n.style = .literal;
    return n;
}

/// gzip sets its complaints about data off from a line that -v may have begun.
fn apart(j: *const Job) void {
    out.flush();
    if (j.tool.format == .gzip) core.errOut().byte('\n');
}

/// What finishing the group can cure: it frees room on the disk and open files.
fn isCrowded(e: sys.Error) bool {
    return e == error.ENOSPC or e == error.EDQUOT or e == error.EMFILE or e == error.ENFILE;
}

fn cannotWrite(j: *const Job, e: sys.Error, target: []const u8) void {
    apart(j);
    const std_out = std.mem.eql(u8, target, "stdout");
    switch (j.tool.format) {
        .gzip => core.fail(e, "{f}", .{core.qf(target)}),
        .xz, .lzma => if (std_out) core.fail(e, "(stdout): Write error", .{}) else core.fail(e, "{f}: Write error", .{core.qf(target)}),
        .zstd => core.warn("error 70 : Write error : cannot write block : {s} ", .{core.errno.message(e)}),
    }
}

fn explain(j: *Job, e: codec.Error, src: *const codec.Source, sink: *const codec.Sink, name: []const u8, target: []const u8) bool {
    if (e == error.WriteFailed and group_len > 0 and isCrowded(sink.err.?)) {
        j.crowded = true;
        return false;
    }
    j.fail();
    const n = shown(j, name);
    if (e != error.WriteFailed) apart(j);
    switch (e) {
        error.WriteFailed => {
            cannotWrite(j, sink.err.?, target);
            if (j.tool.format == .zstd) j.status = 70;
            // Standard output will not get better with the next file.
            if (sink.fd == 1) core.exit(j.status);
        },
        error.ReadFailed => if (src.err) |x| core.fail(x, "{f}", .{n}) else core.warn("{f}: read error", .{n}),
        error.OutOfMemory => core.warn("{f}: memory exhausted", .{n}),
        error.TooMuchMemory => core.warn("{f}: needs more memory to decompress than allowed", .{n}),
        else => core.warn("{f}: {s}", .{ n, reason(j.tool.format, e) }),
    }
    return false;
}

/// Each format's own program words these its own way.
fn reason(f: Format, e: codec.Error) []const u8 {
    return switch (f) {
        .gzip => switch (e) {
            error.Truncated => "unexpected end of file",
            error.Unrecognized => "not in gzip format",
            error.BadCheck => "invalid compressed data--crc error",
            error.BadLength => "invalid compressed data--length error",
            error.Unsupported => "unknown method or flags -- not supported",
            else => "invalid compressed data--format violated",
        },
        .xz, .lzma => switch (e) {
            error.Truncated => "Unexpected end of input",
            error.Unrecognized => "File format not recognized",
            error.Unsupported => "Unsupported options",
            else => "Compressed data is corrupt",
        },
        .zstd => switch (e) {
            error.Truncated => "unexpected end of file ",
            error.Unrecognized => "unsupported format ",
            error.BadCheck => "Decoding error: Restored data doesn't match checksum",
            error.Unsupported => "Decoding error: Unsupported frame parameter",
            else => "Decoding error: Data corruption detected",
        },
    };
}

// ── Files ───────────────────────────────────────────────────────────────────

fn file(j: *Job, given: []const u8) void {
    var path = given;
    // Following a link would replace the link by a file and leave its target.
    const follow = j.force or j.to_stdout or j.@"test";
    const open: sys.Open = .{ .nonblock = true, .noctty = true, .nofollow = !follow };
    const fd = sys.open(path, open) catch |missing| again: {
        // It may be what an earlier operand is turned into.
        var first = missing;
        if (group_len > 0 and (first == error.ENOENT or isCrowded(first))) {
            finishGroup(j);
            if (sys.open(path, open)) |x| break :again x else |e| first = e;
        }
        // "gzip -d name" also finds name.gz.
        if (j.tool.format == .gzip and j.decompress and first == error.ENOENT and original(j, path) == null) {
            path = std.mem.concat(core.arena, u8, &.{ given, j.suffix orelse usual(j) }) catch core.oom();
            if (sys.open(path, open)) |x| break :again x else |_| {}
        }
        if (j.tool.format == .zstd and first == error.ENOENT) {
            core.warn("can't stat {f} : No such file or directory -- ignored ", .{core.qf(path)});
        } else core.fail(first, "{f}", .{core.qf(path)});
        return j.fail();
    };
    var mine = true;
    defer if (mine) sys.close(fd);
    const st = sys.fstat(fd) catch |e| {
        core.fail(e, "{f}", .{core.qf(path)});
        return j.fail();
    };
    if (st.isDir()) {
        if (j.recurse) return directory(j, fd, path);
        return switch (j.tool.format) {
            .gzip => j.skip("{f} is a directory -- ignored", .{core.qf(path)}),
            .xz, .lzma => j.skip("{f}: Is a directory, skipping", .{core.qf(path)}),
            .zstd => j.skip("{f} is a directory -- ignored ", .{core.qf(path)}),
        };
    }
    if (!st.isReg() and !j.to_stdout and !j.@"test") {
        if (j.tool.format == .xz) return j.skip("{f}: Not a regular file, skipping", .{core.qf(path)});
        return j.skip("{f} is not a directory or a regular file - ignored", .{core.qf(path)});
    }

    if (j.to_stdout or j.@"test") {
        if (!j.@"test" and !j.force and !j.decompress and sys.isatty(1)) return stream(j, fd, path);
        var src: codec.Source = .init(fd, &in_buf);
        var sink: codec.Sink = .{ .fd = if (j.@"test") null else 1 };
        const ok = transform(j, &src, &sink, path, "stdout", stamp(j, path, st));
        if (ok and j.verbose > 0) report(j, path, null, &src, &sink);
        return;
    }

    const target = if (j.decompress) original(j, path) orelse {
        return unknownSuffix(j, fd, path);
    } else blk: {
        if (original(j, path) != null and !j.force) {
            // Nothing was left undone, so this is no failure either.
            if (!j.quiet) core.warn("{f} already has {s} suffix -- unchanged", .{ core.qf(path), usual(j) });
            return;
        }
        break :blk std.mem.concat(core.arena, u8, &.{ path, j.suffix orelse usual(j) }) catch core.oom();
    };
    if (!j.force and !j.keep) {
        if (st.nlink > 1) {
            return j.skip("{f} has {d} other link{s} -- file ignored", .{ core.qf(path), st.nlink - 1, if (st.nlink == 2) "" else "s" });
        }
    }
    if (j.tool.format == .gzip and !j.force and st.mode & (sys.S.ISUID | sys.S.ISGID) != 0) {
        return j.skip("{f} is set-{s}-ID on execution - ignored", .{ core.qf(path), if (st.mode & sys.S.ISUID != 0) "user" else "group" });
    }
    if (replace(j, fd, path, target, st)) mine = false;
}

fn unknownSuffix(j: *Job, fd: sys.fd_t, path: []const u8) void {
    const n = core.qf(path);
    switch (j.tool.format) {
        .gzip => j.skip("{f}: unknown suffix -- ignored", .{n}),
        .xz, .lzma => {
            // What is not even compressed is an error, not only a doubtful name.
            var src: codec.Source = .init(fd, &in_buf);
            const sink: codec.Sink = .{ .fd = null };
            const f = codec.detect(&src) catch |e| return void_(explain(j, e, &src, &sink, path, path));
            if (f == null) return void_(explain(j, error.Unrecognized, &src, &sink, path, path));
            j.skip("{f}: Filename has an unknown suffix, skipping", .{n});
        },
        .zstd => {
            core.warn("{f}: unknown suffix (.zst/.tzst expected). Can't derive the output file name. Ignoring.", .{n});
            j.fail();
        },
    }
}

fn void_(_: bool) void {}

fn usual(j: *const Job) []const u8 {
    return j.tool.suffixes[0][0];
}

/// The name without its suffix, or null if it has none that is known.
fn original(j: *const Job, path: []const u8) ?[]const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    if (j.suffix) |s| {
        if (path.len - base > s.len and std.mem.endsWith(u8, path, s)) return path[0 .. path.len - s.len];
    }
    for (j.tool.suffixes) |s| {
        if (path.len - base <= s[0].len or !std.ascii.endsWithIgnoreCase(path, s[0])) continue;
        return std.mem.concat(core.arena, u8, &.{ path[0 .. path.len - s[0].len], s[1] }) catch core.oom();
    }
    return null;
}

/// What compressing stores of the original.
fn stamp(j: *const Job, path: []const u8, st: sys.Stat) codec.Origin {
    if (j.decompress or !(j.names orelse true)) return .{};
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    // A time that 32 bits cannot hold is left out.
    return .{ .name = base, .mtime = std.math.cast(u32, st.mtime.sec) orelse 0 };
}

fn exists(path: []const u8) bool {
    _ = sys.lstat(path) catch |e| return e != error.ENOENT;
    return true;
}

/// Make the new file and add it to the group. True if the group now has charge of `fd`.
fn replace(j: *Job, fd: sys.fd_t, path: []const u8, target: []const u8, first: sys.Stat) bool {
    var st = first;
    // One file under two names, or two for one new name, take turns.
    for (group[0..group_len]) |*i| if (i.st.same(st) or std.mem.eql(u8, i.target, target)) {
        finishGroup(j);
        const now = sys.lstat(path) catch |e| {
            core.fail(e, "{f}", .{core.qf(path)});
            j.fail();
            return false;
        };
        if (now.isReg() and !now.same(st)) {
            core.warn("{f}: changed or replaced meanwhile", .{core.qf(path)});
            j.fail();
            return false;
        }
        // It has one link less, which changes its status time.
        st = sys.fstat(fd) catch |e| {
            core.fail(e, "{f}", .{core.qf(path)});
            j.fail();
            return false;
        };
        break;
    };
    if (group_len > 0 and exists(target)) finishGroup(j);
    if (!j.force and exists(target)) {
        if (j.tool.format == .gzip) {
            core.warn("{f} already exists;\tnot overwritten", .{core.qf(target)});
            j.skipped();
            return false;
        }
        if (j.tool.format == .zstd) {
            core.warn("{f} already exists; not overwritten  ", .{core.qf(target)});
        } else core.fail(error.EEXIST, "{f}", .{core.qf(target)});
        j.fail();
        return false;
    }
    var src: codec.Source = .init(fd, &in_buf);
    var sink: codec.Sink = .{ .fd = undefined };
    var i = make(j, fd, path, target, st, &src, &sink) orelse again: {
        if (!j.crowded) return false;
        // Once the originals of the group are gone there may be room.
        finishGroup(j);
        j.crowded = false;
        _ = sys.seek(fd, 0, .set) catch return false;
        src = .init(fd, &in_buf);
        break :again make(j, fd, path, target, st, &src, &sink) orelse return false;
    };
    if (j.keep) {
        // Nothing is removed, so nothing has to wait for the disk.
        if (place(j, &i, group_max) and j.verbose > 0) report(j, path, target, &src, &sink);
        return false;
    }
    group[group_len] = i;
    temporary[group_len] = i.temp;
    temporary[group_max] = null;
    group_len += 1;
    group_bytes += src.total + sink.total;
    // With -v each file is reported when it is done, in the order of the operands.
    if (j.verbose > 0) {
        const before = j.status;
        j.status = 0;
        finishGroup(j);
        if (j.status == 0) report(j, path, target, &src, &sink);
        j.status = if (j.status == 0) before else j.status;
    } else if (group_len == group_max or group_bytes >= group_size) finishGroup(j);
    return true;
}

/// Write the new file under its temporary name, with all that the original carries.
fn make(j: *Job, fd: sys.fd_t, path: []const u8, target: []const u8, st: sys.Stat, src: *codec.Source, sink: *codec.Sink) ?Item {
    const temp = temporaryName(target);
    const new = sys.open(temp, .{ .mode = .rw, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e| {
        if (group_len > 0 and isCrowded(e)) {
            j.crowded = true;
            return null;
        }
        apart(j);
        core.fail(e, "{f}", .{core.qf(target)});
        j.fail();
        return null;
    };
    temporary[group_max] = temp;
    var done = false;
    defer if (!done) {
        sys.close(new);
        sys.unlinkAt(sys.cwd, temp) catch {};
        temporary[group_max] = null;
        if (!j.crowded) j.fail();
    };

    sink.* = .{ .fd = new };
    if (!transform(j, src, sink, path, target, stamp(j, path, st))) return null;

    // A file still being written to would lose what came after it was read.
    const after = sys.fstat(fd) catch |e| {
        core.fail(e, "{f}", .{core.qf(path)});
        return null;
    };
    if (after.size != st.size or after.mtime.order(st.mtime) != .eq) {
        core.warn("{f}: file changed while it was read", .{core.qf(path)});
        return null;
    }
    if (!j.decompress and !j.keep) {
        // The original is about to go, so prove that it can be had back.
        verify(new, sink.total, src.total) catch {
            core.warn("{f}: the compressed file does not decompress; not replaced", .{core.qf(path)});
            return null;
        };
    }
    const lost = carry(fd, new, target, st);
    done = true;
    return .{ .old = fd, .new = new, .path = path, .temp = temp, .target = target, .st = st, .lost = lost };
}

// ── Groups ──────────────────────────────────────────────────────────────────

/// A file whose new version is written and has yet to take its place.
const Item = struct {
    old: sys.fd_t,
    new: sys.fd_t,
    path: []const u8,
    temp: []const u8,
    target: []const u8,
    st: sys.Stat,
    lost: ?Loss,
    ok: bool = true,
    /// The file system that the new file is on.
    dev: u64 = 0,
};

/// Each has two files open, and until the group is finished both take up room.
const group_max = 64;
const group_size = 32 << 20;
var group: [group_max]Item = undefined;
var group_len: usize = 0;
var group_bytes: u64 = 0;

/// Put the files of the group in place and remove their originals.
fn finishGroup(j: *Job) void {
    const g = group[0..group_len];
    if (g.len == 0) return;
    syncGroup(j, g);
    for (g, 0..) |*i, n| if (i.ok) {
        i.ok = place(j, i, n);
    };
    syncNames(j, g);
    for (g) |*i| {
        if (i.ok) remove(i.old, i.path, i.target, i.st, i.lost) catch j.fail();
        sys.close(i.old);
    }
    @memset(temporary[0..g.len], null);
    group_len = 0;
    group_bytes = 0;
}

/// Have the contents of all new files written to the disk. The drive's own memory is
/// emptied as a whole, so once for each file system is enough, after the last file.
fn syncGroup(j: *Job, g: []Item) void {
    for (g) |*i| if (sys.fstat(i.new)) |st| {
        i.dev = st.dev();
    } else |_| {};
    if (g.len > 1) for (g) |i| sys.startWriting(i.new);
    for (g, 0..) |*i, n| {
        const last = for (g[n + 1 ..]) |k| {
            if (k.dev == i.dev) break false;
        } else true;
        (if (last) sys.flushDrive(i.new) else sys.fsync(i.new)) catch |e| {
            // Nobody knows then what of the others is only in the drive's memory.
            for (g[0 .. n + 1]) |*k| if (k.ok and (k == i or (last and k.dev == i.dev))) {
                core.fail(e, "{f}", .{core.qf(k.target)});
                giveUp(j, k);
            };
        };
    }
}

fn giveUp(j: *Job, i: *Item) void {
    i.ok = false;
    j.fail();
    sys.close(i.new);
    sys.unlinkAt(sys.cwd, i.temp) catch {};
}

/// Close a new file and give it its name; its temporary one is number `n`.
fn place(j: *Job, i: *Item, n: usize) bool {
    defer temporary[n] = null;
    const wrong: sys.Error = wrong: {
        sys.closeChecked(i.new) catch |e| break :wrong e;
        // On FAT and exFAT macOS would overwrite "._f" along with f.
        const beside = core.moved.besideOther(sys.cwd, i.target) catch |e| break :wrong e;
        if (beside) |other| if (!core.moved.isLeftOver(other)) {
            core.warn("{f}: not made, as macOS would overwrite {f} with it", .{ core.qf(i.target), core.qf(other) });
            sys.unlinkAt(sys.cwd, i.temp) catch {};
            j.fail();
            return false;
        };
        sys.renameAt(sys.cwd, i.temp, sys.cwd, i.target, if (j.force) .replace else .noreplace) catch |e| switch (e) {
            error.ENOSYS, error.EINVAL => {
                // Without a kernel that can refuse, look once more and then rename.
                if (exists(i.target)) break :wrong error.EEXIST;
                sys.renameAt(sys.cwd, i.temp, sys.cwd, i.target, .replace) catch |x| break :wrong x;
            },
            else => break :wrong e,
        };
        return true;
    };
    core.fail(wrong, "{f}", .{core.qf(i.target)});
    sys.unlinkAt(sys.cwd, i.temp) catch {};
    j.fail();
    return false;
}

/// Have the new names written to the disk, for each directory once.
fn syncNames(j: *Job, g: []Item) void {
    for (g, 0..) |*i, n| {
        if (!i.ok) continue;
        const seen = for (g[0..n]) |k| {
            if (k.ok and std.mem.eql(u8, directoryOf(k.target), directoryOf(i.target))) break true;
        } else false;
        if (seen) continue;
        sys.flushDir(directoryOf(i.target)) catch |e| for (g[n..]) |*k| {
            if (!k.ok or !std.mem.eql(u8, directoryOf(k.target), directoryOf(i.target))) continue;
            core.fail(e, "{f}: not removed, as {f} may not be on the disk yet", .{ core.qf(k.path), core.qf(k.target) });
            k.ok = false;
            j.fail();
        };
    }
}

fn directoryOf(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[0 .. i + 1] else ".";
}

/// Remove the original, now that the new file has its name. Says why if it stays.
fn remove(fd: sys.fd_t, path: []const u8, target: []const u8, st: sys.Stat, lost: ?Loss) error{Kept}!void {
    if (lost) |l| {
        if (l.why) |e| core.fail(e, "{f}: {s} cannot be kept in {f}; not removed", .{ core.qf(path), l.what, core.qf(target) }) else core.warn("{f}: {f} has no place for its {s}; not removed", .{ core.qf(path), core.qf(target), l.what });
        return error.Kept;
    }
    // The name may lead elsewhere by now, or the file have been written to.
    const gone = gone: {
        const name = sys.statAt(sys.cwd, path, .nofollow) catch break :gone false;
        const there = if (name.isLink()) sys.stat(path) catch break :gone false else name;
        const read = sys.fstat(fd) catch break :gone false;
        if (!there.same(read) or !core.moved.unchanged(st, there) or there.ctime.order(st.ctime) != .eq) break :gone false;
        break :gone core.moved.takeAway(sys.cwd, path, name) catch |e| {
            core.fail(e, "{f}", .{core.qf(path)});
            return error.Kept;
        };
    };
    if (!gone) {
        core.warn("{f}: changed or replaced meanwhile; not removed", .{core.qf(path)});
        return error.Kept;
    }
}

/// Something of the original that the new file does not have.
const Loss = struct { what: []const u8, why: ?sys.Error };

/// Give the new file what the original carries besides its contents.
fn carry(old: sys.fd_t, new: sys.fd_t, name: []const u8, st: sys.Stat) ?Loss {
    var lost: ?Loss = null;
    const what = [2][]const u8{ if (sys.is_linux) "extended attributes" else "resource fork, tags or other attributes", "access rules" };
    if (core.attrs.copy(old, new, .contents)) |all| {
        if (!all) lost = .{ .what = what[0], .why = null };
    } else |e| lost = .{ .what = what[0], .why = e };
    attributes(new, name, st);
    if (core.attrs.copy(old, new, .rules)) |all| {
        if (!all and lost == null) lost = .{ .what = what[1], .why = null };
    } else |e| if (lost == null) {
        lost = .{ .what = what[1], .why = e };
    }
    return lost;
}

/// Decompress what was written and compare the lengths; the checks are in the data.
fn verify(fd: sys.fd_t, size: u64, plain: u64) !void {
    _ = try sys.seek(fd, 0, .set);
    var src: codec.Source = .init(fd, &in_buf);
    var sink: codec.Sink = .{ .fd = null };
    const r = try codec.decode(.gzip, &src, &sink);
    if (r.trailing_garbage or src.total != size or sink.total != plain) return error.Corrupt;
}

/// Set-ID bits are never carried over: the new contents came from a file, and no
/// one decided that they should run with someone else's rights.
fn attributes(fd: sys.fd_t, name: []const u8, st: sys.Stat) void {
    var perm = st.perm() & 0o1777;
    sys.fchown(fd, sys.keep, st.gid) catch {
        // Rights meant for that group must not go to another.
        perm &= ~@as(u32, 0o070);
    };
    sys.fchown(fd, st.uid, sys.keep) catch {};
    sys.fchmod(fd, perm) catch |e| core.fail(e, "{f}", .{core.qf(name)});
    sys.futimens(fd, .{ .at = st.atime }, .{ .at = st.mtime }) catch |e| core.fail(e, "{f}", .{core.qf(name)});
}

/// A name in the directory of `target` that no one can guess.
fn temporaryName(target: []const u8) []const u8 {
    var r: [8]u8 = undefined;
    sys.random(&r) catch {
        const t = sys.now(.real);
        std.mem.writeInt(u64, &r, @as(u64, @bitCast(t.sec)) << 30 ^ t.nsec ^ @as(u64, @intCast(sys.getpid())) << 44, .little);
    };
    const dir = if (std.mem.lastIndexOfScalar(u8, target, '/')) |i| target[0 .. i + 1] else "";
    return std.fmt.allocPrint(core.arena, "{s}.z{s}", .{ dir, std.fmt.bytesToHex(r, .lower) }) catch core.oom();
}

fn directory(j: *Job, fd: sys.fd_t, path: []const u8) void {
    _ = fd;
    // Its temporary files are not to be found here.
    finishGroup(j);
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    // The whole list first: files appear and vanish here as they are replaced.
    var d = sys.Dir.open(sys.cwd, path, .follow) catch |e| {
        core.fail(e, "{f}", .{core.qf(path)});
        return j.fail();
    };
    while (d.nextChild() catch |e| bad: {
        core.fail(e, "{f}", .{core.qf(path)});
        j.fail();
        break :bad null;
    }) |e| names.append(core.arena, core.dupe(e.name)) catch core.oom();
    d.deinit();
    for (names.items) |n| {
        const p = core.join(path, n);
        // Links are left alone, as they may lead anywhere.
        const st = sys.lstat(p) catch |e| {
            core.fail(e, "{f}", .{core.qf(p)});
            j.fail();
            continue;
        };
        if (st.isDir() or st.isReg()) file(j, p);
    }
}

// ── Reports ─────────────────────────────────────────────────────────────────

/// "name: 63.2% -- replaced with name.gz", on standard error.
fn report(j: *const Job, path: []const u8, target: ?[]const u8, src: *const codec.Source, sink: *const codec.Sink) void {
    const e = core.errOut();
    e.print("{f}:\t", .{core.qf(path)});
    if (j.@"test") return e.write(" OK\n");
    e.write(&if (j.decompress) ratio(sink.total, src.total -| sink.overhead) else ratio(src.total, sink.total -| sink.overhead));
    if (target) |t| {
        e.print(" -- {s} {f}", .{ if (j.keep) "created" else "replaced with", core.qf(t) });
    } else if (!j.decompress) e.write(" -- replaced with stdout");
    e.byte('\n');
}

/// Saving in percent, right-aligned to six columns: " 63.2%".
pub fn ratio(plain: u64, small: u64) [6]u8 {
    var b: [6]u8 = @splat(' ');
    const saved = @as(i128, plain) - small;
    const tenths: i128 = if (plain == 0) 0 else @divTrunc(saved * 1000 + if (saved < 0) -@as(i128, plain / 2) else @as(i128, plain / 2), plain);
    var t: [32]u8 = undefined;
    const mag: u128 = @abs(tenths);
    const s = std.fmt.bufPrint(&t, "{s}{d}.{d}%", .{ if (tenths < 0) "-" else "", mag / 10, mag % 10 }) catch unreachable;
    if (s.len > b.len) return "-99.9%".*;
    @memcpy(b[b.len - s.len ..], s);
    return b;
}

test "saved space" {
    try std.testing.expectEqualStrings(" 50.0%", &ratio(100, 50));
    try std.testing.expectEqualStrings("  0.0%", &ratio(0, 20));
    try std.testing.expectEqualStrings("-20.0%", &ratio(100, 120));
    try std.testing.expectEqualStrings("100.0%", &ratio(1 << 40, 10));
}

// What `tool` leaves of a file with extended attributes, in a new directory.
fn testKeeps(tool: Tool, decompress: bool, name: []const u8, bytes: []const u8, target: []const u8) !void {
    core.arena = std.heap.page_allocator;
    const base = core.getenvTest("TMPDIR") orelse "/tmp";
    const dir = core.join(base, try std.fmt.allocPrint(core.arena, "zcu-pack-{d}-{d}", .{ sys.getpid(), sys.now(.mono).nsec }));
    try sys.mkdirAt(sys.cwd, dir, 0o700);
    const path = core.join(dir, name);
    const made = core.join(dir, target);
    defer {
        sys.unlinkAt(sys.cwd, path) catch {};
        sys.unlinkAt(sys.cwd, made) catch {};
        sys.rmdirAt(sys.cwd, dir) catch {};
    }
    const fd = try sys.open(path, .{ .mode = .w, .create = true, .excl = true });
    try sys.writeAll(fd, bytes);
    sys.close(fd);
    const names: []const [*:0]const u8 = if (sys.is_linux) &.{"user.zcu"} else &.{ "com.apple.ResourceFork", "com.apple.metadata:_kMDItemUserTags", "user.zcu" };
    for (names) |n| sys.setAttr(path, n, "value", .nofollow) catch |e| return if (sys.is_linux and e == error.EOPNOTSUPP) error.SkipZigTest else e;
    var j: Job = .{ .tool = &tool, .decompress = decompress };
    try std.testing.expectEqual(0, run(&j, &.{path}));
    try std.testing.expectError(error.ENOENT, sys.lstat(path));
    var v: [16]u8 = undefined;
    for (names) |n| try std.testing.expectEqualStrings("value", try sys.getAttr(made, n, &v, .nofollow));
}

test "attributes of the original go with it" {
    const gz: Tool = .{ .format = .gzip, .suffixes = &.{.{ ".gz", "" }}, .accepts = &.{.gzip} };
    try testKeeps(gz, false, "a", "data\n", "a.gz");
    // Written by gzip, xz and zstd themselves: "data" and a newline.
    try testKeeps(gz, true, "b.gz", "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x4b\x49\x2c\x49\xe4\x02\x00\x82\xc5\xc1\xe6\x05\x00\x00\x00", "b");
    try testKeeps(.{ .format = .xz, .suffixes = &.{.{ ".xz", "" }}, .accepts = &.{.xz} }, true, "c.xz", "\xfd\x37\x7a\x58\x5a\x00\x00\x04\xe6\xd6\xb4\x46\x04\xc0\x09\x05\x21\x01\x16\x00\x00\x00\x00\x00\x00\x00\x00\x00\xbf\x79\x25\x67\x01\x00\x04\x64\x61\x74\x61\x0a\x00\x00\x00\x00\x10\x55\x44\x12\x54\xcf\x8a\x35\x00\x01\x25\x05\x43\x91\x1f\xb8\x1f\xb6\xf3\x7d\x01\x00\x00\x00\x00\x04\x59\x5a", "c");
    try testKeeps(.{ .format = .zstd, .suffixes = &.{.{ ".zst", "" }}, .accepts = &.{.zstd} }, true, "d.zst", "\x28\xb5\x2f\xfd\x04\x58\x29\x00\x00\x64\x61\x74\x61\x0a\xa3\x83\x5c\x7a", "d");
}
