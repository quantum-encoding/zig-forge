//! Opening archives, with the child processes that compress and decompress.

const std = @import("std");
const core = @import("core");
const format = @import("format.zig");
const c = @import("common.zig");
const sys = core.sys;
const codec = core.digest.codec;

/// The process between us and the archive, if there is one.
var child: ?sys.pid_t = null;
/// The archive being written, which must not go into itself, as it was when opened.
pub var self: ?sys.Stat = null;
/// An open handle on it, held until the program ends: with the lock, where others ask
/// for that.
pub var held: sys.fd_t = -1;

/// The archive as it is now. On exFAT and FAT macOS gives an empty file a number that
/// changes with the first data.
pub fn current() ?sys.Stat {
    if (held < 0) return self;
    return sys.fstat(held) catch self;
}

fn cannotOpen(name: []const u8, e: anyerror) noreturn {
    c.fatal("{f}: Cannot open: {s}", .{ c.sh(name), core.errno.message(e) });
}

fn isStd(name: []const u8) bool {
    return std.mem.eql(u8, name, "-");
}

fn magic(b: []const u8) c.Compression {
    const table = [_]struct { []const u8, c.Compression }{
        .{ "\x1f\x8b", .gzip },
        .{ "BZh", .bzip2 },
        .{ "\xfd7zXZ\x00", .xz },
        .{ "\x28\xb5\x2f\xfd", .zstd },
        .{ "\x5d\x00\x00", .lzma },
    };
    for (table) |t| if (std.mem.startsWith(u8, b, t[0])) return t[1];
    return .none;
}

/// Open the archive for reading, decompressed according to its contents.
pub fn openInput(name: []const u8) format.Input {
    const fd = if (isStd(name)) 0 else sys.open(name, .{}) catch |e| cannotOpen(name, e);
    if (isStd(name) and sys.isatty(0)) c.fatal("Refusing to read archive contents from terminal (missing -f option?)", .{});
    if (sys.fstat(fd) catch null) |st| if (st.isDir()) c.fatal("{f}: Cannot read: Is a directory", .{c.sh(name)});
    var in: format.Input = .init(fd);
    if (c.compression == .other) return decompressor(in, .other);
    const head = in.fill(format.block) catch c.fatal("{f}: Cannot read: {s}", .{ c.sh(name), core.errno.message(in.err) });
    // A header's checksum decides: a name can look like a compressed file's start.
    if (head.len == format.block and format.valid(head[0..format.block])) {
        if (c.compression == .none) return in;
        return decompressor(in, c.compression);
    }
    const found = magic(head);
    if (found == .none and c.compression == .none) return in;
    return decompressor(in, if (found == .none) c.compression else found);
}

/// The program for a format that is not decoded here.
fn external(k: c.Compression) []const u8 {
    return switch (k) {
        .gzip => "gzip",
        .bzip2 => "bzip2",
        .xz => "xz",
        .lzma => "lzma",
        .zstd => "zstd",
        .other => c.program,
        .none => unreachable,
    };
}

fn fork() sys.pid_t {
    core.out.flush();
    return sys.fork() catch |e| c.fatal("Cannot fork: {s}", .{core.errno.message(e)});
}

fn pipe() [2]sys.fd_t {
    return sys.pipe() catch |e| c.fatal("Cannot make a pipe: {s}", .{core.errno.message(e)});
}

fn runProgram(k: c.Compression, unpack: bool) noreturn {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, external(k), " \t");
    while (it.next()) |w| argv.append(core.arena, w) catch core.oom();
    if (unpack) argv.append(core.arena, "-d") catch core.oom();
    const e = core.proc.exec(argv.items, core.environ);
    core.warn("{s}: Cannot exec: {s}", .{ argv.items[0], core.errno.message(e) });
    sys.exit(core.proc.execStatus(e));
}

fn decompressor(in: format.Input, k: c.Compression) format.Input {
    const p = pipe();
    const pid = fork();
    if (pid == 0) {
        sys.close(p[0]);
        decompress(in, k, p[1]);
    }
    sys.close(p[1]);
    if (in.fd != 0) sys.close(in.fd);
    child = pid;
    var r: format.Input = .init(p[0]);
    r.seekable = false;
    return r;
}

fn decompress(in: format.Input, k: c.Compression, to: sys.fd_t) noreturn {
    const f: codec.Format = switch (k) {
        .gzip => .gzip,
        .xz => .xz,
        .lzma => .lzma,
        .zstd => .zstd,
        .bzip2, .other, .none => {
            sys.dup2(to, 1) catch sys.exit(2);
            // What has been read already goes back, or through one more process.
            const have = in.end - in.start;
            if (have > 0) if (sys.seek(in.fd, -@as(i64, @intCast(have)), .cur)) |_| {} else |_| return feed(in, k);
            sys.dup2(in.fd, 0) catch sys.exit(2);
            runProgram(k, true);
        },
    };
    var src: codec.Source = .init(in.fd, in.buf);
    src.reader.seek = in.start;
    src.reader.end = in.end;
    var sink: codec.Sink = .{ .fd = to };
    const found = codec.detect(&src) catch null;
    if (found != f) {
        core.warn("the archive is not in {s} format", .{external(k)});
        sys.exit(1);
    }
    _ = codec.decode(f, &src, &sink) catch |e| {
        // Whoever reads has what was wanted and is gone.
        if (e == error.WriteFailed) sys.exit(0);
        core.warn("{s}: {s}", .{ external(k), switch (e) {
            error.Truncated => "unexpected end of file",
            error.ReadFailed => core.errno.message(src.err orelse error.EIO),
            else => "the compressed data is damaged",
        } });
        sys.exit(1);
    };
    sys.exit(0);
}

/// Pass the archive on to a program when its start has been read from a pipe.
fn feed(in: format.Input, k: c.Compression) noreturn {
    const p = pipe();
    const pid = fork();
    if (pid == 0) {
        sys.close(p[1]);
        sys.dup2(p[0], 0) catch sys.exit(2);
        runProgram(k, true);
    }
    sys.close(p[0]);
    core.sys.onSignal(core.proc.sig("PIPE"), .ignore) catch {};
    var b: []const u8 = in.buf[in.start..in.end];
    var buf: [65536]u8 = undefined;
    while (b.len > 0) {
        sys.writeAll(p[1], b) catch break;
        const n = sys.read(in.fd, &buf) catch sys.exit(2);
        b = buf[0..n];
    }
    sys.close(p[1]);
    sys.exit(exitStatus(pid));
}

fn exitStatus(pid: sys.pid_t) u8 {
    const w = sys.wait(pid, .{}, false) catch return 2;
    return switch (w.?.exit) {
        .exited => |s| s,
        .signaled => |s| if (s == core.proc.sig("PIPE")) 0 else 128 +| s,
        else => 2,
    };
}

/// Close the input and see how decompressing went.
pub fn closeInput(in: *format.Input) void {
    if (in.fd != 0) sys.close(in.fd);
    reap();
}

fn reap() void {
    const pid = child orelse return;
    child = null;
    const s = exitStatus(pid);
    if (s != 0) c.fatal("Child returned status {d}", .{s});
}

/// The input failed: report it, blaming the child if it failed first.
pub fn inputFailed(in: *format.Input, e: format.Failure) noreturn {
    core.out.flush();
    if (child != null) {
        if (in.fd != 0) sys.close(in.fd);
        reap();
    }
    switch (e) {
        error.Truncated => c.fatal("Unexpected EOF in archive", .{}),
        error.Damaged => c.fatal("Malformed extended header", .{}),
        error.ReadFailed => c.fatal("Cannot read: {s}", .{core.errno.message(in.err)}),
    }
}

fn writeFailed(e: sys.Error) noreturn {
    // When the compressor has ended, why it did is what matters.
    if (e == error.EPIPE) reap();
    c.fatal("{f}: Cannot write: {s}", .{ c.sh(c.archive orelse "-"), core.errno.message(e) });
}

/// Create the archive.
pub fn openOutput(name: []const u8) format.Output {
    if (isStd(name) and sys.isatty(1)) c.fatal("Refusing to write archive contents to terminal (missing -f option?)", .{});
    const fd = if (isStd(name)) 1 else openNew(name);
    self = sys.fstat(fd) catch null;
    if (c.compression == .none) return output(fd);
    const p = pipe();
    const pid = fork();
    if (pid == 0) {
        sys.close(p[1]);
        compress(p[0], fd);
    }
    sys.close(p[0]);
    if (fd != 1) sys.close(fd);
    child = pid;
    // Its end must be reported, not end this program without a word.
    sys.onSignal(core.proc.sig("PIPE"), .ignore) catch {};
    return output(p[1]);
}

/// Open the archive to write it anew. Two programs that write one archive at a time
/// would mix their contents, so the second stops, before anything is emptied.
fn openNew(name: []const u8) sys.fd_t {
    // On FAT and exFAT macOS marks a new "f" in "._f", even if that is somebody's own file.
    if (sys.lstat(name)) |_| {} else |_| {
        const beside = core.moved.besideOther(sys.cwd, name) catch |e| cannotOpen(name, e);
        if (beside) |other| if (!core.moved.isLeftOver(other))
            c.fatal("{f}: Cannot create: macOS would replace {f} with it, which is a file of its own", .{ c.sh(name), c.sh(other) });
    }
    while (true) {
        const fd = sys.open(name, .{ .mode = .w, .create = true }) catch |e| cannotOpen(name, e);
        const st = sys.fstat(fd) catch |e| cannotOpen(name, e);
        if (!st.isReg()) return fd;
        // Not the handle that is written with, as others get that one, too.
        if (sys.open(name, .{})) |l| {
            sys.lock(l, false) catch |e| if (e == error.EAGAIN)
                c.fatal("{f}: another program is writing this archive", .{c.sh(name)});
            const there = sys.fstat(l) catch st;
            const now = sys.stat(name) catch null;
            if (!there.same(st) or now == null or !now.?.same(st)) {
                sys.close(l);
                sys.close(fd);
                continue;
            }
            held = l;
        } else |_| {}
        sys.truncate(fd, 0) catch |e| cannotOpen(name, e);
        return fd;
    }
}

pub fn output(fd: sys.fd_t) format.Output {
    return .{ .fd = fd, .buf = core.alloc(u8, c.blocking * format.block), .failed = &writeFailed };
}

fn compress(from: sys.fd_t, to: sys.fd_t) noreturn {
    if (c.compression != .gzip) {
        sys.dup2(from, 0) catch sys.exit(2);
        sys.dup2(to, 1) catch sys.exit(2);
        runProgram(c.compression, false);
    }
    var src: codec.Source = .init(from, core.alloc(u8, 65536));
    var sink: codec.Sink = .{ .fd = to };
    codec.gzip(&src, &sink, 6, .{}) catch |e| {
        core.warn("gzip: {s}", .{core.errno.message(if (e == error.WriteFailed) sink.err orelse error.EIO else src.err orelse error.EIO)});
        sys.exit(1);
    };
    sys.closeChecked(to) catch |e| {
        core.warn("gzip: {s}", .{core.errno.message(e)});
        sys.exit(1);
    };
    sys.exit(0);
}

/// Complete the archive on disk.
pub fn closeOutput(o: *format.Output) void {
    o.finish();
    sys.closeChecked(o.fd) catch |e| writeFailed(e);
    reap();
}
