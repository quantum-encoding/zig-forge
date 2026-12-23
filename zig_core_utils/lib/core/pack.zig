//! Files of the compression utilities: which file becomes which, and replacing one
//! by the other without ever being able to lose the data.
//!
//! The new file is written under a temporary name in the same directory. Only when
//! it is complete, checked, given its owner, mode and times, and closed without an
//! error does it get its name; only then, and only if the original is still the
//! file that was read, is the original removed. After any failure the temporary
//! file is gone and the original untouched.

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

/// The temporary file, which a signal that ends the program has to remove.
var temporary: ?[]const u8 = null;

fn onSignal(n: c_int) callconv(.c) void {
    if (temporary) |t| sys.unlinkAt(sys.cwd, t) catch {};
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
    const fd = sys.open(path, open) catch |first| again: {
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
    defer sys.close(fd);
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
    replace(j, fd, path, target, st);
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

fn replace(j: *Job, fd: sys.fd_t, path: []const u8, target: []const u8, st: sys.Stat) void {
    if (!j.force and exists(target)) {
        if (j.tool.format == .gzip) {
            core.warn("{f} already exists;\tnot overwritten", .{core.qf(target)});
            return j.skipped();
        }
        if (j.tool.format == .zstd) {
            core.warn("{f} already exists; not overwritten  ", .{core.qf(target)});
        } else core.fail(error.EEXIST, "{f}", .{core.qf(target)});
        return j.fail();
    }
    const temp = temporaryName(target);
    const new = sys.open(temp, .{ .mode = .rw, .create = true, .excl = true, .nofollow = true, .perm = 0o600 }) catch |e| {
        apart(j);
        core.fail(e, "{f}", .{core.qf(target)});
        return j.fail();
    };
    temporary = temp;
    var open_new = true;
    var done = false;
    defer if (!done) {
        if (open_new) sys.close(new);
        sys.unlinkAt(sys.cwd, temp) catch {};
        temporary = null;
        j.fail();
    };

    var src: codec.Source = .init(fd, &in_buf);
    var sink: codec.Sink = .{ .fd = new };
    if (!transform(j, &src, &sink, path, target, stamp(j, path, st))) return;

    // A file still being written to would lose what came after it was read.
    const after = sys.fstat(fd) catch |e| return core.fail(e, "{f}", .{core.qf(path)});
    if (after.size != st.size or after.mtime.order(st.mtime) != .eq) {
        return core.warn("{f}: file changed while it was read", .{core.qf(path)});
    }
    if (!j.decompress and !j.keep) {
        // The original is about to go, so prove that it can be had back.
        verify(new, sink.total, src.total) catch
            return core.warn("{f}: the compressed file does not decompress; not replaced", .{core.qf(path)});
    }
    attributes(new, target, st);
    open_new = false;
    sys.closeChecked(new) catch |e| return core.fail(e, "{f}", .{core.qf(target)});

    sys.renameAt(sys.cwd, temp, sys.cwd, target, if (j.force) .replace else .noreplace) catch |e| switch (e) {
        error.ENOSYS, error.EINVAL => {
            // Without a kernel that can refuse, look once more and then rename.
            if (exists(target)) return core.fail(error.EEXIST, "{f}", .{core.qf(target)});
            sys.renameAt(sys.cwd, temp, sys.cwd, target, .replace) catch |x| return core.fail(x, "{f}", .{core.qf(target)});
        },
        else => return core.fail(e, "{f}", .{core.qf(target)}),
    };
    done = true;
    temporary = null;
    if (!j.keep) {
        const now = sys.statAt(sys.cwd, path, .nofollow) catch null;
        const follow_ok = if (now) |n| n.same(st) or (j.force and n.isLink()) else false;
        if (!follow_ok) {
            core.warn("{f}: replaced by another file meanwhile; not removed", .{core.qf(path)});
            return j.fail();
        }
        sys.unlinkAt(sys.cwd, path) catch |e| {
            core.fail(e, "{f}", .{core.qf(path)});
            return j.fail();
        };
    }
    if (j.verbose > 0) report(j, path, target, &src, &sink);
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
