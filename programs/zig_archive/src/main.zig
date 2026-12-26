//! zarchive: lists, tests, extracts and makes archives.

const std = @import("std");
const archive = @import("zig_archive");
const zig_inflate = @import("zig_inflate");
const zstd = @import("zig_zstd");
const flate = std.compress.flate;
const tar = archive.tar;
const cpio = archive.cpio;
const zip = archive.zip;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const usage =
    \\usage: zarchive list    [-v] FILE
    \\       zarchive test    FILE
    \\       zarchive extract [-C DIR] [--replace] [--skip-special] [--any-links]
    \\                        [--max-size BYTES] [--max-ratio N] FILE
    \\       zarchive create  FILE PATH...
    \\
    \\Reads tar, cpio (newc) and ZIP; tar and cpio also compressed with gzip, zstd or xz.
    \\create goes by the name: .tar .tar.gz .tgz .tar.zst .cpio .cpio.gz .cpio.zst .zip
    \\
;

const Failure = error{Told};

const App = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,

    fn fail(a: *App, comptime fmt: []const u8, args: anytype) Failure {
        a.out.flush() catch {};
        a.err.print("zarchive: " ++ fmt ++ "\n", args) catch {};
        a.err.flush() catch {};
        return error.Told;
    }
};

pub fn main(init: std.process.Init) u8 {
    var out_buf: [16384]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buf);
    var a: App = .{ .gpa = init.gpa, .io = init.io, .out = &out.interface, .err = &err.interface };
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    run(&a, args[1..]) catch |e| {
        if (e != error.Told) _ = a.fail("{s}", .{@errorName(e)}) catch {};
        return 1;
    };
    a.out.flush() catch return 1;
    return 0;
}

fn run(a: *App, args: []const [:0]const u8) !void {
    if (args.len == 0) return a.fail("no command\n{s}", .{usage});
    const Command = enum { list, @"test", extract, create };
    if (std.mem.eql(u8, args[0], "--help")) return a.out.writeAll(usage);
    const cmd = std.meta.stringToEnum(Command, args[0]) orelse return a.fail("no command {f}\n{s}", .{ shown(args[0]), usage });
    var o: archive.extract.Options = .{};
    var verbose = false;
    var target: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        const x = args[i];
        const is = struct {
            fn yes(s: []const u8, name: []const u8) bool {
                return std.mem.eql(u8, s, name);
            }
        }.yes;
        if (is(x, "--")) {
            i += 1;
            break;
        }
        const more = is(x, "-C") or is(x, "--max-size") or is(x, "--max-ratio");
        if (more) {
            i += 1;
            if (i == args.len) return a.fail("{s} needs a value", .{x});
        }
        if (cmd == .list and is(x, "-v")) {
            verbose = true;
        } else if (cmd != .extract) {
            return a.fail("no option {f}", .{shown(x)});
        } else if (is(x, "-C")) {
            target = args[i];
        } else if (is(x, "--replace")) {
            o.existing = .replace;
        } else if (is(x, "--skip-special")) {
            o.special = .skip;
        } else if (is(x, "--any-links")) {
            o.links = .any;
        } else if (more) {
            const n = std.fmt.parseInt(u64, args[i], 10) catch return a.fail("{f} is no number", .{shown(args[i])});
            if (is(x, "--max-size")) {
                o.max_total = n;
                o.max_file = n;
            } else o.max_ratio = std.math.cast(u32, @max(n, 1)) orelse std.math.maxInt(u32);
        } else return a.fail("no option {f}", .{shown(x)});
    }
    const rest = args[i..];
    if (rest.len == 0) return a.fail("no archive given", .{});
    if (cmd == .create) return create(a, rest[0], rest[1..]);
    if (rest.len > 1) return a.fail("one archive at a time", .{});
    const f = Dir.cwd().openFile(a.io, rest[0], .{}) catch |e| return a.fail("{f}: {s}", .{ shown(rest[0]), @errorName(e) });
    defer f.close(a.io);
    switch (cmd) {
        .list => try read(a, f, rest[0], Lister{ .a = a, .verbose = verbose }),
        .@"test" => {
            var n: Tester = .{ .gpa = a.gpa };
            try read(a, f, rest[0], &n);
            try a.out.print("{d} entries, no errors\n", .{n.count});
            if (n.unlisted > 0) try a.out.print("{d} bytes belong to no entry\n", .{n.unlisted});
        },
        .extract => {
            const d = Dir.cwd().openDir(a.io, target orelse ".", .{}) catch |e| return a.fail("{f}: {s}", .{ shown(target.?), @errorName(e) });
            defer d.close(a.io);
            try read(a, f, rest[0], Extract{ .a = a, .dir = d, .options = o });
        },
        .create => unreachable,
    }
}

/// Names can hold anything, also what a terminal takes for a command.
fn shown(s: []const u8) std.fmt.Alt([]const u8, show) {
    return .{ .data = s };
}

fn show(s: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    const utf8 = std.unicode.utf8ValidateSlice(s);
    for (s, 0..) |c, i| {
        // U+0080 to U+009F are controls too.
        const high = c >= 0x80 and utf8 and !(c == 0xc2 and s[i + 1] < 0xa0) and !(i > 0 and s[i - 1] == 0xc2 and c < 0xa0);
        if (c == '\\') {
            try w.writeAll("\\\\");
        } else if (c >= ' ' and c < 0x7f or high) {
            try w.writeByte(c);
        } else try w.print("\\x{x:0>2}", .{c});
    }
}

// ── Reading ─────────────────────────────────────────────────────────────────

/// Open what is in the file and give its reader to `with`.
fn read(a: *App, f: Io.File, path: []const u8, with: anytype) !void {
    const w = with;
    open(a, f, w) catch |e| {
        if (e == error.Told) return error.Told;
        return a.fail("{f}: {s}", .{ shown(path), @errorName(e) });
    };
}

fn open(a: *App, f: Io.File, with: anytype) !void {
    var buf: [65536]u8 = undefined;
    var fr = f.reader(a.io, &buf);
    const in = &fr.interface;
    const start = in.peek(4) catch |e| switch (e) {
        error.EndOfStream => return error.NotAnArchive,
        error.ReadFailed => return e,
    };
    const has = struct {
        fn yes(s: []const u8, sig: []const u8) bool {
            return std.mem.startsWith(u8, s, sig);
        }
    }.yes;
    if (has(start, "PK\x03\x04") or has(start, "PK\x05\x06")) {
        var x: File = .{ .io = a.io, .file = f };
        var z: zip.Reader = try .init(a.gpa, .{ .ctx = &x, .size = try f.length(a.io), .readAt = File.at }, .{});
        defer z.deinit();
        return with.zip(&z);
    }
    if (has(start, "\x1f\x8b")) {
        const window = try a.gpa.alloc(u8, zig_inflate.Inflate.buffer_len);
        defer a.gpa.free(window);
        var d: zig_inflate.Inflate = .init(in, .gzip, .reject, window);
        return stream(a, &d.reader, &fr.pos, with) catch |e| if (e == error.ReadFailed) d.err orelse e else e;
    }
    if (has(start, "\x28\xb5\x2f\xfd")) return unpacked(a, zstd.Decoder, .{ .window_max = 1 << 27 }, in, &fr.pos, with);
    if (has(start, "\xfd7zX")) return unpacked(a, zstd.Xz, .{}, in, &fr.pos, with);
    return stream(a, in, null, with);
}

fn unpacked(a: *App, comptime Decoder: type, options: Decoder.Options, in: *Io.Reader, pos: *const u64, with: anytype) !void {
    var u: Unpack(Decoder) = .{ .decoder = try .init(a.gpa, options), .in = in, .reader = undefined };
    defer u.decoder.deinit();
    const buf = try a.gpa.alloc(u8, 65536);
    defer a.gpa.free(buf);
    u.reader = .{ .buffer = buf, .seek = 0, .end = 0, .vtable = &.{ .stream = Unpack(Decoder).stream } };
    return stream(a, &u.reader, pos, with) catch |e| if (e == error.ReadFailed) u.err orelse e else e;
}

fn stream(a: *App, in: *Io.Reader, consumed: ?*const u64, with: anytype) !void {
    const start = in.peek(6) catch |e| switch (e) {
        error.EndOfStream => return error.NotAnArchive,
        error.ReadFailed => return e,
    };
    if (std.mem.startsWith(u8, start, "07070")) {
        var r: cpio.Reader = .init(a.gpa, in, .{ .trailing = .join });
        defer r.deinit();
        try with.cpio(&r, consumed);
    } else {
        var r: tar.Reader = .init(a.gpa, in, .{});
        defer r.deinit();
        try with.tar(&r, consumed);
    }
    // A checksum may stand at the very end.
    if (in.peek(1)) |_| return error.TrailingData else |e| if (e == error.ReadFailed) return error.ReadFailed;
}

const File = struct {
    io: Io,
    file: Io.File,

    fn at(ctx: *anyopaque, from: u64, buf: []u8) error{ReadFailed}!void {
        const x: *File = @ptrCast(@alignCast(ctx));
        const n = x.file.readPositionalAll(x.io, buf, from) catch return error.ReadFailed;
        if (n != buf.len) return error.ReadFailed;
    }
};

/// A decoder of zig_zstd as a stream.
fn Unpack(comptime Decoder: type) type {
    return struct {
        decoder: Decoder,
        in: *Io.Reader,
        err: ?Decoder.Error = null,
        reader: Io.Reader,

        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const u: *@This() = @alignCast(@fieldParentPtr("reader", r));
            const room = limit.slice(try w.writableSliceGreedy(1));
            while (true) {
                const in = u.in.peekGreedy(1) catch |e| switch (e) {
                    error.EndOfStream => "",
                    error.ReadFailed => return e,
                };
                const s = u.decoder.decode(in, room) catch |e| return u.fail(e);
                u.in.toss(s.in);
                if (s.out > 0) {
                    w.advance(s.out);
                    return s.out;
                }
                if (s.in == 0 and in.len == 0) {
                    u.decoder.finish() catch |e| return u.fail(e);
                    return error.EndOfStream;
                }
            }
        }

        fn fail(u: *@This(), e: Decoder.Error) error{ReadFailed} {
            u.err = e;
            return error.ReadFailed;
        }
    };
}

const Lister = struct {
    a: *App,
    verbose: bool,

    fn line(l: Lister, kind: u8, mode: u32, size: u64, sec: i64, name: []const u8, link: []const u8) !void {
        const w = l.a.out;
        if (l.verbose) {
            try w.print("{c}{o:0>4} {d:>12} ", .{ kind, mode & 0o7777, size });
            // Years that a calendar has room for.
            if (sec >= 0 and sec < 253402300800) {
                const s: std.time.epoch.EpochSeconds = .{ .secs = @intCast(sec) };
                const y = s.getEpochDay().calculateYearDay();
                const m = y.calculateMonthDay();
                const d = s.getDaySeconds();
                try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}  ", .{ y.year, m.month.numeric(), m.day_index + 1, d.getHoursIntoDay(), d.getMinutesIntoHour(), d.getSecondsIntoMinute() });
            } else try w.print("{d:>19}  ", .{sec});
        }
        try w.print("{f}", .{shown(name)});
        if (l.verbose and link.len > 0) try w.print(" {s} {f}", .{ if (kind == 'h') "=" else "->", shown(link) });
        try w.writeByte('\n');
    }

    fn tar(l: Lister, r: *archive.tar.Reader, _: ?*const u64) !void {
        while (try r.next()) |e| {
            const k: u8 = switch (e.kind) {
                .file => '-',
                .dir => 'd',
                .symlink => 'l',
                .hard_link => 'h',
                .char_device => 'c',
                .block_device => 'b',
                .fifo => 'p',
                .other => '?',
            };
            try l.line(k, e.mode, e.size, e.mtime.sec, e.name, e.link);
        }
    }

    fn cpio(l: Lister, r: *archive.cpio.Reader, _: ?*const u64) !void {
        while (try r.next()) |e| {
            const k: u8 = switch (e.kind()) {
                .file => '-',
                .dir => 'd',
                .symlink => 'l',
                .char_device => 'c',
                .block_device => 'b',
                .fifo => 'p',
                .socket => 's',
                .other => '?',
            };
            try l.line(k, e.mode, e.size, e.mtime, e.name, "");
        }
    }

    fn zip(l: Lister, z: *archive.zip.Reader) !void {
        for (z.entries) |*e| {
            const k: u8 = switch (e.kind()) {
                .file => '-',
                .dir => 'd',
                .symlink => 'l',
                .other => '?',
            };
            try l.line(k, e.mode() orelse 0, e.size, e.mtime() orelse archive.zip.DosTime.from(e.dos).seconds(), e.name, "");
        }
    }
};

/// Reads everything.
const Tester = struct {
    gpa: Allocator,
    count: u64 = 0,
    unlisted: u64 = 0,

    fn all(n: *Tester, r: anytype) !void {
        n.count += 1;
        var buf: [65536]u8 = undefined;
        while (true) {
            if (@hasDecl(@typeInfo(@TypeOf(r)).pointer.child, "skipHole")) _ = r.skipHole();
            if (try r.read(&buf) == 0) return;
        }
    }

    fn tar(n: *Tester, r: *archive.tar.Reader, _: ?*const u64) !void {
        while (try r.next()) |_| try n.all(r);
    }

    fn cpio(n: *Tester, r: *archive.cpio.Reader, _: ?*const u64) !void {
        while (try r.next()) |_| try n.all(r);
    }

    fn zip(n: *Tester, z: *archive.zip.Reader) !void {
        for (z.entries) |*e| {
            const c: *archive.zip.Contents = try .open(n.gpa, z, e);
            defer c.close();
            try n.all(c);
        }
        n.unlisted = try z.unlisted();
    }
};

const Extract = struct {
    a: *App,
    dir: Dir,
    options: archive.extract.Options,

    fn go(s: Extract, r: anytype, consumed: ?*const u64) !void {
        var o = s.options;
        o.consumed = consumed;
        const x = try s.a.gpa.create(archive.extract.Extractor);
        defer s.a.gpa.destroy(x);
        x.* = .init(s.a.gpa, s.a.io, s.dir, o);
        defer x.deinit();
        const add = switch (@TypeOf(r)) {
            *archive.tar.Reader => x.addTar(r),
            *archive.cpio.Reader => x.addCpio(r),
            else => x.addZip(r),
        };
        (if (add) x.finish() else |e| e) catch |e| {
            // The archive's own errors are told with its name.
            return if (e == error.ReadFailed) e else s.a.fail("{f}: {s}", .{ shown(x.path), @errorName(e) });
        };
        if (x.counts.skipped > 0) {
            try s.a.err.print("zarchive: {d} special files skipped\n", .{x.counts.skipped});
            try s.a.err.flush();
        }
    }

    fn tar(s: Extract, r: *archive.tar.Reader, consumed: ?*const u64) !void {
        return s.go(r, consumed);
    }

    fn cpio(s: Extract, r: *archive.cpio.Reader, consumed: ?*const u64) !void {
        return s.go(r, consumed);
    }

    fn zip(s: Extract, z: *archive.zip.Reader) !void {
        return s.go(z, null);
    }
};

// ── Writing ─────────────────────────────────────────────────────────────────

const To = union(enum) { tar: tar.Writer, cpio: cpio.Writer, zip: zip.Writer };

fn create(a: *App, path: []const u8, from: []const [:0]const u8) !void {
    if (from.len == 0) return a.fail("nothing to put into the archive", .{});
    const ends = struct {
        fn yes(s: []const u8, e: []const u8) bool {
            return std.mem.endsWith(u8, s, e);
        }
    }.yes;
    const Pack = enum { none, gzip, zstd };
    const pack: Pack = if (ends(path, ".gz") or ends(path, ".tgz")) .gzip else if (ends(path, ".zst")) .zstd else .none;
    const stem = if (pack == .gzip and !ends(path, ".tgz")) path[0 .. path.len - 3] else if (pack == .zstd) path[0 .. path.len - 4] else path;
    const kind: std.meta.Tag(To) = if (ends(stem, ".tar") or ends(stem, ".tgz")) .tar else if (ends(stem, ".cpio")) .cpio else if (ends(stem, ".zip") and pack == .none) .zip else return a.fail("{f}: the name does not tell the format", .{shown(path)});

    const f = Dir.cwd().createFile(a.io, path, .{ .exclusive = true }) catch |e| return a.fail("{f}: {s}", .{ shown(path), @errorName(e) });
    errdefer Dir.cwd().deleteFile(a.io, path) catch {};
    defer f.close(a.io);
    var buf: [65536]u8 = undefined;
    var fw = f.writer(a.io, &buf);
    const out = &fw.interface;
    var c: Creator = .{ .a = a, .kind = kind, .own = try identity(f) };
    switch (pack) {
        .none => try c.all(out, from),
        .gzip => {
            const window = try a.gpa.alloc(u8, 2 * flate.max_window_len);
            defer a.gpa.free(window);
            var p: flate.Compress = try .init(out, window, .gzip, .default);
            try c.all(&p.writer, from);
            try p.finish();
        },
        .zstd => {
            const room = try a.gpa.alloc(u8, 65536);
            defer a.gpa.free(room);
            var p: Zstd = .{ .encoder = try .init(a.gpa, .{}), .out = out, .writer = .{ .buffer = room, .vtable = &.{ .drain = Zstd.drain } } };
            defer p.encoder.deinit();
            try c.all(&p.writer, from);
            try p.finish();
        },
    }
    try out.flush();
}

const Zstd = struct {
    encoder: zstd.Encoder,
    out: *Io.Writer,
    writer: Io.Writer,

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const z: *Zstd = @alignCast(@fieldParentPtr("writer", w));
        try z.encode(w.buffered(), .run);
        w.end = 0;
        var n: usize = 0;
        for (data, 0..) |d, i| for (0..if (i + 1 == data.len) splat else 1) |_| {
            try z.encode(d, .run);
            n += d.len;
        };
        return n;
    }

    fn finish(z: *Zstd) !void {
        try z.writer.flush();
        try z.encode("", .end);
    }

    fn encode(z: *Zstd, bytes: []const u8, mode: zstd.Encoder.Mode) Io.Writer.Error!void {
        var from: usize = 0;
        while (true) {
            const room = try z.out.writableSliceGreedy(1);
            const s = z.encoder.encode(bytes[from..], room, mode) catch return error.WriteFailed;
            z.out.advance(s.out);
            from += s.in;
            if (s.done) return;
        }
    }
};

const Identity = struct { dev: u64, ino: u64 };

/// An inode number alone means nothing on another file system.
fn identity(f: Io.File) error{StatFailed}!Identity {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const rc = linux.statx(f.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
        return .{ .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .ino = st.ino };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(f.handle, &st) != 0) return error.StatFailed;
    return .{ .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino };
}

const Creator = struct {
    a: *App,
    kind: std.meta.Tag(To),
    /// The archive, which does not go into itself.
    own: Identity,
    to: To = undefined,
    ino: u32 = 0,

    fn all(c: *Creator, w: *Io.Writer, from: []const [:0]const u8) !void {
        const gpa = c.a.gpa;
        c.to = switch (c.kind) {
            .tar => .{ .tar = .init(gpa, w, .{}) },
            .cpio => .{ .cpio = .init(w, .{}) },
            .zip => .{ .zip = .init(gpa, w) },
        };
        defer switch (c.to) {
            .cpio => {},
            inline else => |*x| x.deinit(),
        };
        for (from) |p| {
            var b: [archive.names.path_max]u8 = undefined;
            const name = archive.names.clean(&b, p) catch |e| return c.a.fail("{f}: {s}", .{ shown(p), @errorName(e) });
            c.put(Dir.cwd(), p, name) catch |e| {
                if (e == error.Told) return error.Told;
                return c.a.fail("{f}: {s}", .{ shown(p), @errorName(e) });
            };
        }
        switch (c.to) {
            .zip => |*x| try x.finish(""),
            inline else => |*x| try x.finish(),
        }
    }

    /// Whether this is the archive, which would go into itself. Files of two disks can have the
    /// same number, but hardly the same times too.
    /// `sub` in `dir`, which is called `name` in the archive, and all that is in it.
    fn put(c: *Creator, dir: Dir, sub: []const u8, name: []const u8) anyerror!void {
        const io = c.a.io;
        const gpa = c.a.gpa;
        const st = try dir.statFile(io, sub, .{ .follow_symlinks = false });
        const mode: u32 = st.permissions.toMode() & 0o7777;
        const ns = st.mtime.nanoseconds;
        const sec: i64 = @intCast(@divFloor(ns, std.time.ns_per_s));
        switch (st.kind) {
            .file => {
                const f = try dir.openFile(io, sub, .{ .follow_symlinks = false });
                defer f.close(io);
                if (std.meta.eql(try identity(f), c.own)) return;
                const now = try f.stat(io);
                if (now.kind != .file) return error.FileChanged;
                try c.begin(name, .file, mode, sec, @intCast(@mod(ns, std.time.ns_per_s)), now.size, "");
                var b: [65536]u8 = undefined;
                var fr = f.reader(io, &.{});
                var left = now.size;
                while (left > 0) {
                    const n = try fr.interface.readSliceShort(b[0..@intCast(@min(b.len, left))]);
                    if (n == 0) return error.FileChanged;
                    switch (c.to) {
                        inline else => |*x| try x.write(b[0..n]),
                    }
                    left -= n;
                }
                if (c.kind == .zip) try c.to.zip.end();
            },
            .sym_link => {
                var b: [archive.names.path_max]u8 = undefined;
                const n = try dir.readLink(io, sub, &b);
                try c.begin(name, .symlink, 0o777, sec, @intCast(@mod(ns, std.time.ns_per_s)), n, b[0..n]);
            },
            .directory => {
                if (name.len > 0) try c.begin(name, .dir, mode, sec, @intCast(@mod(ns, std.time.ns_per_s)), 0, "");
                const d = try dir.openDir(io, sub, .{ .iterate = true, .follow_symlinks = false });
                defer d.close(io);
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const aa = arena.allocator();
                var list: std.ArrayList([]const u8) = .empty;
                var it = d.iterate();
                while (try it.next(io)) |e| try list.append(aa, try aa.dupe(u8, e.name));
                std.mem.sortUnstable([]const u8, list.items, {}, struct {
                    fn f(_: void, x: []const u8, y: []const u8) bool {
                        return std.mem.lessThan(u8, x, y);
                    }
                }.f);
                for (list.items) |e| {
                    const whole = if (name.len > 0) try std.fmt.allocPrint(aa, "{s}/{s}", .{ name, e }) else e;
                    c.put(d, e, whole) catch |err| {
                        if (err == error.Told) return err;
                        return c.a.fail("{f}: {s}", .{ shown(whole), @errorName(err) });
                    };
                }
            },
            else => return error.SpecialFile,
        }
    }

    fn begin(c: *Creator, name: []const u8, kind: enum { file, dir, symlink }, mode: u32, sec: i64, nsec: u32, size: u64, link: []const u8) !void {
        const gpa = c.a.gpa;
        const slash = kind == .dir and c.kind != .cpio;
        const full = if (slash) try std.mem.concat(gpa, u8, &.{ name, "/" }) else name;
        defer if (slash) gpa.free(full);
        switch (c.to) {
            .tar => |*w| try w.begin(.{
                .name = full,
                .kind = switch (kind) {
                    .file => .file,
                    .dir => .dir,
                    .symlink => .symlink,
                },
                .link = link,
                .mode = @intCast(mode),
                .mtime = .{ .sec = sec, .nsec = nsec },
                .size = if (kind == .file) size else 0,
            }),
            .cpio => |*w| {
                c.ino += 1;
                const t: u32 = switch (kind) {
                    .file => 0o100000,
                    .dir => 0o040000,
                    .symlink => 0o120000,
                };
                try w.begin(.{ .name = full, .mode = t | mode, .ino = c.ino, .mtime = std.math.lossyCast(u32, sec), .size = std.math.cast(u32, size) orelse return error.DoesNotFit });
                try w.write(link);
            },
            .zip => |*w| {
                const e: zip.New = .{
                    .name = full,
                    .kind = switch (kind) {
                        .file => .file,
                        .dir => .dir,
                        .symlink => .symlink,
                    },
                    .mode = @intCast(mode),
                    .mtime = sec,
                };
                if (kind == .file) try w.begin(e, size) else try w.add(e, link);
            },
        }
    }
};
