//! zfsimg: look into filesystem images and change them, without mounting them.

const std = @import("std");
const fsimg = @import("zig_fs_image");
const fat = fsimg.fat;
const exfat = fsimg.exfat;
const FileDevice = @import("file_device.zig").FileDevice;
const guard = @import("guard.zig");

const usage =
    \\usage: zfsimg info IMAGE                      what is in it, and how full it is
    \\       zfsimg ls [-c] IMAGE [PATH]            list everything below PATH; -c with SHA-256
    \\       zfsimg cat IMAGE PATH                  write a file to standard output
    \\       zfsimg get IMAGE PATH HOST             copy a file or directory out; HOST must not exist
    \\       zfsimg put IMAGE HOST PATH             copy a file or directory to PATH
    \\       zfsimg mkdir IMAGE PATH
    \\       zfsimg rm [-r] IMAGE PATH
    \\       zfsimg mv [-f] [--unordered] IMAGE OLD NEW
    \\                                              -f: in the place of a file that exists
    \\       zfsimg check [-y] IMAGE                -y: clean up after a power cut
    \\       zfsimg mkfs TYPE [options] IMAGE       TYPE: fat, fat12, fat16, fat32
    \\                                              or exfat
    \\
    \\  --offset N        the filesystem starts N bytes into IMAGE
    \\  --unordered       change something even if that takes several steps, and a power cut
    \\                    between them could damage it
    \\
    \\  mkfs:
    \\  --size N[K|M|G]   make IMAGE this large; it must not exist
    \\  --label NAME      up to 11 characters
    \\  --id HEX          serial number (random)
    \\  --cluster N[K]    bytes in a cluster (by size)
    \\  --sector N        bytes in a sector (512)
    \\  --time SECONDS    the time for everything written, since 1970 (now)
    \\
    \\Exit status: 0 done, 1 failed, 2 wrong usage; check: 4 if problems are left.
    \\
;

const Usage = error{Usage};

const Args = struct {
    words: [4][]const u8 = undefined,
    n: usize = 0,
    sums: bool = false,
    recursive: bool = false,
    force: bool = false,
    mend: bool = false,
    unordered: bool = false,
    offset: u64 = 0,
    size: ?u64 = null,
    label: []const u8 = "",
    id: ?u32 = null,
    cluster: ?u32 = null,
    sector: u32 = 512,
    time: ?i64 = null,

    fn parse(args: []const [:0]const u8) !Args {
        var a: Args = .{};
        var i: usize = 0;
        var plain = false;
        while (i < args.len) : (i += 1) {
            const s = args[i];
            if (plain or s.len < 2 or s[0] != '-') {
                if (a.n == a.words.len) return error.Usage;
                a.words[a.n] = s;
                a.n += 1;
            } else if (is(s, "--")) {
                plain = true;
            } else if (is(s, "-c")) {
                a.sums = true;
            } else if (is(s, "-r")) {
                a.recursive = true;
            } else if (is(s, "-f")) {
                a.force = true;
            } else if (is(s, "--unordered")) {
                a.unordered = true;
            } else if (is(s, "-y")) {
                a.mend = true;
            } else {
                i += 1;
                if (i == args.len) return error.Usage;
                const v = args[i];
                if (is(s, "--offset")) {
                    a.offset = try number(v);
                } else if (is(s, "--size")) {
                    a.size = try number(v);
                } else if (is(s, "--label")) {
                    a.label = v;
                } else if (is(s, "--id")) {
                    a.id = std.fmt.parseInt(u32, v, 16) catch return error.Usage;
                } else if (is(s, "--cluster")) {
                    a.cluster = std.math.cast(u32, try number(v)) orelse return error.Usage;
                } else if (is(s, "--sector")) {
                    a.sector = std.math.cast(u32, try number(v)) orelse return error.Usage;
                } else if (is(s, "--time")) {
                    a.time = std.fmt.parseInt(i64, v, 10) catch return error.Usage;
                } else return error.Usage;
            }
        }
        return a;
    }

    fn number(s: []const u8) Usage!u64 {
        if (s.len == 0) return error.Usage;
        const shift: u6 = switch (s[s.len - 1]) {
            'K', 'k' => 10,
            'M', 'm' => 20,
            'G', 'g' => 30,
            else => 0,
        };
        const n = std.fmt.parseInt(u64, s[0 .. s.len - @intFromBool(shift != 0)], 10) catch return error.Usage;
        return std.math.mul(u64, n, @as(u64, 1) << shift) catch error.Usage;
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        if (e == error.Usage) {
            std.debug.print("{s}", .{usage});
            return 2;
        }
        std.debug.print("zfsimg: {s}\n", .{explain(e)});
        return 1;
    };
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.NotFat, error.NotExfat => "not a filesystem that zfsimg knows, or cut short",
        error.Corrupt => "the filesystem is damaged; see zfsimg check",
        error.NoSpaceLeft => "the filesystem is full",
        error.DirectoryFull => "the directory is full",
        error.FileTooBig => "too big for this filesystem",
        error.NotFound, error.FileNotFound => "no such file or directory",
        error.AlreadyExists, error.PathAlreadyExists => "it exists already",
        error.IsDirectory, error.IsDir => "it is a directory",
        error.NotDirectory, error.NotDir => "not a directory",
        error.DirectoryNotEmpty => "the directory is not empty",
        error.AccessDenied => "read-only file, or no permission",
        error.NotAtomic => "this takes several steps, which a power cut could come between; --unordered does it anyway",
        error.BadName => "the filesystem does not allow this name",
        error.NameTooLong => "the name is too long",
        error.NameCollision => "another file there answers to this name already, in other letters or as a short name",
        error.NotRegular => "neither a file nor a directory",
        error.BadSize => "the size does not suit this type of filesystem",
        error.BadOption => "an option has a value that is not possible",
        error.InUse => "in use, or not a regular file",
        error.WouldBlock => "in use by another program",
        error.Unsupported => "it has parts that zfsimg does not know, and would lose",
        error.ReadOnlyVolume => "volumes of this kind can only be read",
        error.InputOutput => "cannot read or write the image",
        else => @errorName(e),
    };
}

const Image = struct {
    file: std.Io.File,
    disk: FileDevice,
    part: fsimg.device.Part,
    io: std.Io,

    /// Fills in place: the devices point at each other.
    fn open(m: *Image, init: std.process.Init, a: *const Args, path: []const u8, write: bool, create: bool) !fsimg.Device {
        const io = init.io;
        const cwd = std.Io.Dir.cwd();
        if (create) {
            m.file = try cwd.createFile(io, path, .{ .read = true, .exclusive = true });
        } else {
            if (write) if (try guard.refusal(init.arena.allocator(), io, path)) |why| {
                std.debug.print("zfsimg: {s}: {s}\n", .{ path, why });
                return error.InUse;
            };
            m.file = try cwd.openFile(io, path, .{
                .allow_directory = false,
                .mode = if (write) .read_write else .read_only,
                .lock = if (write) .exclusive else .none,
                .lock_nonblocking = write,
            });
        }
        errdefer m.file.close(io);
        if (create) try m.file.setLength(io, std.math.add(u64, a.offset, a.size.?) catch return error.BadSize);
        m.io = io;
        m.disk = .{ .io = io, .file = m.file, .size = try m.file.length(io), .writable = write };
        m.part = .{ .base = m.disk.device(), .start = a.offset };
        return m.part.device(null);
    }

    fn close(m: *Image) void {
        m.file.close(m.io);
    }
};

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 2) return error.Usage;
    const command = argv[1];
    const a: Args = try .parse(argv[2..]);
    var out_buf: [65536]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_file.interface;
    if (is(command, "--help") or is(command, "help")) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    const now = a.time orelse std.Io.Clock.real.now(io).toSeconds();

    const c = std.meta.stringToEnum(Command, command) orelse return error.Usage;
    const words: [2]usize = switch (c) {
        .info, .check => .{ 1, 1 },
        .ls => .{ 1, 2 },
        .cat, .mkdir, .rm, .mkfs => .{ 2, 2 },
        .get, .put, .mv => .{ 3, 3 },
    };
    if (a.n < words[0] or a.n > words[1]) return error.Usage;

    var image: Image = undefined;
    if (c == .mkfs) {
        const Type = enum { fat, fat12, fat16, fat32, exfat };
        const t = std.meta.stringToEnum(Type, a.words[0]) orelse return error.Usage;
        const dev = try image.open(init, &a, a.words[1], true, a.size != null);
        defer image.close();
        var id: [4]u8 = undefined;
        io.random(&id);
        if (t == .exfat) {
            const g = try exfat.mkfs.make(dev, .{ .sector_size = a.sector, .cluster_size = a.cluster, .label = a.label, .id = a.id orelse @bitCast(id) });
            try out.print("{s}: exfat, {d} clusters of {d} bytes\n", .{ a.words[1], g.clusters, g.cluster_size });
            try out.flush();
            return 0;
        }
        const g = try fat.mkfs.make(dev, .{
            .kind = switch (t) {
                .fat => null,
                .fat12 => .fat12,
                .fat16 => .fat16,
                .fat32 => .fat32,
                .exfat => unreachable,
            },
            .sector_size = a.sector,
            .cluster_size = a.cluster,
            .label = a.label,
            .id = a.id orelse @bitCast(id),
            .now = now,
        });
        try out.print("{s}: {s}, {d} clusters of {d} bytes\n", .{ a.words[1], @tagName(g.kind), g.clusters, g.cluster_size });
        try out.flush();
        return 0;
    }

    const write = switch (c) {
        .put, .mkdir, .rm, .mv => true,
        .check => a.mend,
        else => false,
    };
    const dev = try image.open(init, &a, a.words[0], write, false);
    defer image.close();
    var first: [11]u8 = undefined;
    try dev.read(0, &first);
    if (is(first[3..], "EXFAT   ")) {
        var v: exfat.Volume = try .open(gpa, dev, .{ .write = write, .now = now, .unordered = a.unordered });
        return Commands(exfat).run(&v, c, &a, io, out, write);
    }
    var v: fat.Volume = try .open(gpa, dev, .{ .write = write, .now = now });
    return Commands(fat).run(&v, c, &a, io, out, write);
}

const Command = enum { info, ls, cat, get, put, mkdir, rm, mv, check, mkfs };

fn parent(path: []const u8) []const u8 {
    const p = std.mem.trimEnd(u8, path, "/");
    return p[0 .. std.mem.lastIndexOfScalar(u8, p, '/') orelse 0];
}

fn leaf(path: []const u8) []const u8 {
    const p = std.mem.trimEnd(u8, path, "/");
    return p[if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0..];
}

/// Names come from the image or the host, which allows any bytes: nothing in them may reach the
/// terminal as a command.
fn show(out: *std.Io.Writer, path: []const u8) !void {
    var i: usize = 0;
    while (i < path.len) {
        const len = std.unicode.utf8ByteSequenceLength(path[i]) catch 0;
        const s = path[i..@min(path.len, i + @max(len, 1))];
        const c: ?u21 = if (s.len == len) std.unicode.utf8Decode(s) catch null else null;
        if (c == null or c.? < 0x20 or c.? == '\\' or (c.? >= 0x7f and c.? < 0xa0)) {
            // One byte at a time, as what follows a wrong one may be right.
            const n = if (c == null) 1 else s.len;
            for (s[0..n]) |b| try out.print("\\x{x:0>2}", .{b});
            i += n;
        } else {
            try out.writeAll(s);
            i += s.len;
        }
    }
}

test "names on a terminal" {
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try show(&w, "a\xff\xc3é\x1b[1m\\\u{9b}\xed\xa0\x80\xe6\x97");
    try std.testing.expectEqualStrings("a\\xff\\xc3é\\x1b[1m\\x5c\\xc2\\x9b\\xed\\xa0\\x80\\xe6\\x97", w.buffered());
}

/// `Fs` is fsimg.fat or fsimg.exfat.
fn Commands(comptime Fs: type) type {
    return struct {
        fn run(v: *Fs.Volume, c: Command, a: *const Args, io: std.Io, out: *std.Io.Writer, write: bool) !u8 {
            if (write and v.was_dirty and c != .check)
                std.debug.print("zfsimg: warning: it was not cleanly unmounted; see zfsimg check -y\n", .{});
            const status = act(v, c, a, io, out) catch |e| {
                // Every step is complete or was taken back, except when the image cannot be written.
                v.close() catch {};
                return e;
            };
            try out.flush();
            try v.close();
            return status;
        }

        fn act(v: *Fs.Volume, c: Command, a: *const Args, io: std.Io, out: *std.Io.Writer) !u8 {
            switch (c) {
                .mkfs => unreachable,
                .info => try info(v, out),
                .ls => try list(v, if (a.n > 1) a.words[1] else "", a.sums, out),
                .cat => {
                    var n = try v.lookup(a.words[1]);
                    try copy(v, &n, out);
                },
                .get => try get(v, a.words[1], io, a.words[2]),
                .put => try put(v, io, a.words[1], a.words[2], a.time),
                .mkdir => _ = try v.makeDir(try v.openDir(parent(a.words[1])), leaf(a.words[1])),
                .rm => {
                    const n = try v.lookup(a.words[1]);
                    if (a.recursive and n.isDir()) try removeAll(v, n) else try v.remove(&n);
                },
                .mv => {
                    const n = try v.lookup(a.words[1]);
                    // Into a directory, under its old name, as mv does.
                    const into: ?Fs.Dir = v.openDir(a.words[2]) catch |e| switch (e) {
                        error.NotFound, error.NotDirectory => null,
                        else => return e,
                    };
                    if (into) |d| {
                        // Its own name in other letters is no directory to go into.
                        const same = n.isDir() and d.start != 0 and (try n.asDir()).start == d.start;
                        _ = try v.rename(&n, if (same) n.dir else d, if (same) leaf(a.words[2]) else n.name(), .{ .replace = a.force, .unordered = a.unordered });
                    } else _ = try v.rename(&n, try v.openDir(parent(a.words[2])), leaf(a.words[2]), .{ .replace = a.force, .unordered = a.unordered });
                },
                .check => return check(v, a.words[0], a.mend, out),
            }
            return 0;
        }

        fn info(v: *Fs.Volume, out: *std.Io.Writer) !void {
            const g = &v.geo;
            try out.print("type: {s}\nid: {X:0>4}-{X:0>4}\nsize: {d}\nsector: {d}\ncluster: {d}\n", .{
                if (Fs == exfat) "exfat" else @tagName(g.kind), g.id >> 16, g.id & 0xffff, g.size, g.sector_size, g.cluster_size,
            });
            if (Fs == exfat) {
                var buf: [fsimg.names.max_bytes]u8 = undefined;
                try out.writeAll("label: ");
                try show(out, fsimg.names.toUtf8(&buf, v.label.slice()));
                try out.writeByte('\n');
            }
            try out.print("clusters: {d}\nfree: {d}\ncleanly unmounted: {s}\n", .{ g.clusters, try v.freeClusters(), if (v.was_dirty) "no" else "yes" });
        }

        /// One line for each: kind, size, time, sum, path.
        fn list(v: *Fs.Volume, path: []const u8, sums: bool, out: *std.Io.Writer) !void {
            if (std.mem.trim(u8, path, "/").len != 0) {
                var n = try v.lookup(path);
                if (!n.isDir()) return line(v, &n, std.mem.trim(u8, path, "/"), sums, out);
            }
            var w: fsimg.Walker(Fs) = try .init(v, try v.openDir(path));
            defer w.deinit();
            while (try w.next()) |found| {
                var n = found;
                try line(v, &n, w.path.items, sums, out);
            }
        }

        fn line(v: *Fs.Volume, n: *Fs.Node, path: []const u8, sums: bool, out: *std.Io.Writer) !void {
            try out.print("{c} {d} {d} ", .{ @as(u8, if (n.isDir()) 'd' else '-'), if (n.isDir()) 0 else n.size, n.modified().toUnix() orelse 0 });
            if (sums) {
                if (n.isDir()) {
                    try out.writeAll("- ");
                } else {
                    var buf: [4096]u8 = undefined;
                    var h: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buf);
                    try copy(v, n, &h.writer);
                    try h.writer.flush();
                    try out.print("{x} ", .{&h.hasher.finalResult()});
                }
            }
            try show(out, path);
            try out.writeByte('\n');
        }

        fn copy(v: *Fs.Volume, n: *Fs.Node, out: *std.Io.Writer) !void {
            if (n.isDir()) return error.IsDirectory;
            const buf = try v.gpa.alloc(u8, 1 << 18);
            defer v.gpa.free(buf);
            var at: u64 = 0;
            while (true) {
                const got = try v.read(n, at, buf);
                if (got == 0) return;
                try out.writeAll(buf[0..got]);
                at += got;
            }
        }

        fn get(v: *Fs.Volume, path: []const u8, io: std.Io, host: []const u8) !void {
            const cwd = std.Io.Dir.cwd();
            if (std.mem.trim(u8, path, "/").len != 0) {
                var n = try v.lookup(path);
                if (!n.isDir()) return getFile(v, &n, io, cwd, host);
            }
            const dir = try v.openDir(path);
            // New and ours, so that no link that somebody left there leads elsewhere.
            try cwd.createDir(io, host, .default_dir);
            var top = try cwd.openDir(io, host, .{});
            defer top.close(io);
            var w: fsimg.Walker(Fs) = try .init(v, dir);
            defer w.deinit();
            // A small image can claim any amount of data by using its clusters many times.
            var budget: fsimg.Budget = .{ .left = v.geo.size };
            while (try w.next()) |found| {
                var n = found;
                if (n.isDir()) {
                    try top.createDir(io, w.path.items, .default_dir);
                } else {
                    budget.take(n.size) catch return error.Corrupt;
                    try getFile(v, &n, io, top, w.path.items);
                }
            }
        }

        fn getFile(v: *Fs.Volume, n: *Fs.Node, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
            const file = try dir.createFile(io, path, .{ .exclusive = true });
            defer file.close(io);
            var buf: [4096]u8 = undefined;
            var w = file.writer(io, &buf);
            try copy(v, n, &w.interface);
            try w.interface.flush();
        }

        fn put(v: *Fs.Volume, io: std.Io, host: []const u8, path: []const u8, time: ?i64) !void {
            const cwd = std.Io.Dir.cwd();
            const st = try cwd.statFile(io, host, .{});
            if (st.kind == .file) {
                // To a directory: with its own name.
                const into: ?Fs.Dir = v.openDir(path) catch |e| switch (e) {
                    error.NotFound, error.NotDirectory => null,
                    else => return e,
                };
                if (into) |d| return putFile(v, io, cwd, host, d, std.fs.path.basename(host), time);
                return putFile(v, io, cwd, host, try v.openDir(parent(path)), leaf(path), time);
            }
            if (st.kind != .directory) return error.NotRegular;
            var top = try cwd.openDir(io, host, .{ .iterate = true });
            defer top.close(io);
            const dir = v.openDir(path) catch |e| switch (e) {
                error.NotFound => try (try v.makeDir(try v.openDir(parent(path)), leaf(path))).asDir(),
                else => return e,
            };
            try putDir(v, io, top, dir, time, 0);
        }

        fn putDir(v: *Fs.Volume, io: std.Io, host: std.Io.Dir, dir: Fs.Dir, time: ?i64, depth: u32) !void {
            if (depth == Fs.max_depth) return error.NameTooLong;
            var it = host.iterate();
            while (try it.next(io)) |e| {
                errdefer {
                    std.debug.print("zfsimg: at ", .{});
                    var buf: [256]u8 = undefined;
                    var w = std.Io.File.stderr().writerStreaming(io, &buf);
                    show(&w.interface, e.name) catch {};
                    w.interface.writeByte('\n') catch {};
                    w.interface.flush() catch {};
                }
                const there = try v.find(dir, e.name);
                if (there) |t| if (!is(t.name(), e.name)) return error.NameCollision;
                const st = try host.statFile(io, e.name, .{ .follow_symlinks = false });
                switch (st.kind) {
                    .file => try putFile(v, io, host, e.name, dir, e.name, time),
                    .directory => {
                        const sub = if (there) |t| try t.asDir() else d: {
                            if (time == null) v.now = st.mtime.toSeconds();
                            break :d try (try v.makeDir(dir, e.name)).asDir();
                        };
                        var h = try host.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false });
                        defer h.close(io);
                        try putDir(v, io, h, sub, time, depth + 1);
                    },
                    // Neither has links or devices.
                    else => return error.NotRegular,
                }
            }
        }

        fn putFile(v: *Fs.Volume, io: std.Io, host: std.Io.Dir, from: []const u8, dir: Fs.Dir, name: []const u8, time: ?i64) !void {
            const file = try host.openFile(io, from, .{ .allow_directory = false });
            defer file.close(io);
            if (time == null) v.now = (try file.stat(io)).mtime.toSeconds();
            var buf: [65536]u8 = undefined;
            var r = file.reader(io, &buf);
            _ = try v.writeFile(dir, name, &r.interface);
        }

        fn removeAll(v: *Fs.Volume, n: Fs.Node) !void {
            // What is inside first; the walker cannot be used while its directory changes.
            const Step = struct { node: Fs.Node, it: Fs.Volume.Iterator };
            var stack: std.ArrayList(Step) = .empty;
            defer stack.deinit(v.gpa);
            try stack.append(v.gpa, .{ .node = n, .it = v.iterate(try n.asDir()) });
            while (stack.items.len != 0) {
                const top = &stack.items[stack.items.len - 1];
                const x = try top.it.next() orelse {
                    try v.remove(&top.node);
                    _ = stack.pop();
                    continue;
                };
                if (!x.isDir()) {
                    try v.remove(&x);
                    continue;
                }
                if (stack.items.len == Fs.max_depth) return error.Corrupt;
                const d = try x.asDir();
                for (stack.items) |s| if (d.start != 0 and s.node.start == d.start) return error.Corrupt;
                try stack.append(v.gpa, .{ .node = x, .it = v.iterate(d) });
            }
        }

        fn check(v: *Fs.Volume, name: []const u8, mend: bool, out: *std.Io.Writer) !u8 {
            var r = if (mend) try Fs.repair(v) else try Fs.check(v);
            defer r.deinit();
            for (r.problems.items) |p| {
                try out.print("{s}: {s}", .{ if (p.kind.isLeftover()) "leftover" else "damage", @tagName(p.kind) });
                if (p.start != 0) try out.print(", first cluster {d}", .{p.start});
                if (p.count > 1) try out.print(", {d}", .{p.count});
                try out.writeByte('\n');
            }
            const total = r.damage + r.leftovers;
            if (total > r.problems.items.len) try out.print("and {d} more\n", .{total - r.problems.items.len});
            const mended = mend and r.damage == 0;
            try out.print("{s}: {s}, {d} files, {d} directories, {d} of {d} clusters used\n", .{
                name,
                if (total == 0) "clean" else if (mended) "cleaned up" else if (r.damage == 0) "not cleanly unmounted" else "damaged",
                r.files,
                r.dirs,
                r.used + r.bad,
                v.geo.clusters,
            });
            return if (total == 0 or mended) 0 else 4;
        }
    };
}
