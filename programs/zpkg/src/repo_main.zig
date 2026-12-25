//! The `zpkg-repo` command: packages from directories, and signed repositories from packages.
//! It runs on the machine of whoever publishes, not on Zigix.

const std = @import("std");
const zpkg = @import("zpkg");
const os = @import("os.zig");
const Io = std.Io;
const repo = zpkg.repo;
const Allocator = std.mem.Allocator;

const usage =
    \\usage:
    \\  zpkg-repo keygen FILE
    \\      a new Ed25519 key: 32 random bytes in hex, readable by you only
    \\  zpkg-repo pack DIR OUTDIR --name N --version V --arch A
    \\        [--description TEXT] [--system] [--depends "NAME CONSTRAINT"]...
    \\      a package of what is below DIR
    \\  zpkg-repo root REPO --keys DIR [--old-keys DIR] [--threshold N]
    \\      the first root, or the next one after a change of keys
    \\  zpkg-repo publish REPO --keys DIR [PACKAGE...]
    \\      add packages and sign targets, snapshot and timestamp
    \\  zpkg-repo timestamp REPO --keys DIR
    \\      sign a new timestamp only, before the old one expires
    \\  zpkg-repo check PACKAGE
    \\      read a package as an installer would
    \\
    \\A key directory has root*.key, targets*.key, snapshot*.key and timestamp*.key.
    \\--now SECONDS stands for the clock, for output that can be repeated.
    \\--days N is how long the timestamp is good for (7).
    \\
;

const day = 86400;

const Args = struct {
    words: std.ArrayList([]const u8) = .empty,
    values: std.array_hash_map.String([]const u8) = .empty,
    depends: std.ArrayList(zpkg.manifest.Depend) = .empty,
    system: bool = false,

    fn parse(a: Allocator, argv: []const [:0]const u8) !Args {
        var out: Args = .{};
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];
            if (!std.mem.startsWith(u8, arg, "--")) {
                try out.words.append(a, arg);
            } else if (std.mem.eql(u8, arg, "--system")) {
                out.system = true;
            } else {
                i += 1;
                if (i == argv.len) return error.Usage;
                if (std.mem.eql(u8, arg, "--depends")) {
                    const space = std.mem.indexOfScalar(u8, argv[i], ' ') orelse argv[i].len;
                    try out.depends.append(a, .{ .name = argv[i][0..space], .version = if (space == argv[i].len) "*" else argv[i][space + 1 ..] });
                    continue;
                }
                for ([_][]const u8{ "--name", "--version", "--arch", "--description", "--keys", "--old-keys", "--threshold", "--now", "--days" }) |known| {
                    if (std.mem.eql(u8, known, arg)) break;
                } else return error.Usage;
                try out.values.put(a, arg, argv[i]);
            }
        }
        return out;
    }

    fn need(args: Args, name: []const u8) ![]const u8 {
        return args.values.get(name) orelse error.Usage;
    }
};

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        if (e == error.Usage) std.debug.print("{s}", .{usage}) else std.debug.print("zpkg-repo: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 3) return error.Usage;
    const args = try Args.parse(a, argv[2..]);
    const words = args.words.items;
    if (words.len == 0) return error.Usage;
    const cwd = Io.Dir.cwd();
    var disk: os.OsFs = .{ .io = io, .root = cwd };
    const fs = disk.fs();
    const now: i64 = if (args.values.get("--now")) |t| try std.fmt.parseInt(i64, t, 10) else @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    const days: i64 = if (args.values.get("--days")) |t| try std.fmt.parseInt(u16, t, 10) else 7;
    const command = argv[1];

    if (std.mem.eql(u8, command, "keygen")) {
        var seed: [32]u8 = undefined;
        try io.randomSecure(&seed);
        const hex = std.fmt.bytesToHex(seed, .lower);
        try fs.writeNew(words[0], 0o600, &hex);
    } else if (std.mem.eql(u8, command, "pack")) {
        if (words.len != 2) return error.Usage;
        const m: zpkg.manifest.Manifest = .{
            .info = .{
                .name = try args.need("--name"),
                .version = try args.need("--version"),
                .arch = try args.need("--arch"),
                .description = args.values.get("--description") orelse "",
                .system = args.system,
                .depends = args.depends.items,
            },
            .files = try zpkg.package.scan(a, fs, words[0]),
        };
        try m.check(a);
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ words[1], try m.info.fileName(a) });
        const h = try fs.createNew(path, 0o644);
        defer fs.close(h);
        var buf: [65536]u8 = undefined;
        var w: zpkg.vfs.FileWriter = .init(fs, h, &buf);
        try zpkg.package.build(a, fs, words[0], m, &w.interface);
        try w.interface.flush();
    } else if (std.mem.eql(u8, command, "check")) {
        _ = try readPackage(a, fs, words[0]);
    } else if (std.mem.eql(u8, command, "root")) {
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        const threshold = if (args.values.get("--threshold")) |t| try std.fmt.parseInt(usize, t, 10) else 1;
        try r.newRoot(try args.need("--keys"), args.values.get("--old-keys"), threshold);
    } else if (std.mem.eql(u8, command, "publish")) {
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        try r.publish(try args.need("--keys"), words[1..]);
    } else if (std.mem.eql(u8, command, "timestamp")) {
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        try r.timestamp(try args.need("--keys"));
    } else return error.Usage;
}

fn readPackage(a: Allocator, fs: zpkg.vfs.Fs, path: []const u8) !repo.PackageTarget {
    const h = try fs.openRead(path);
    defer fs.close(h);
    var buf: [65536]u8 = undefined;
    var r: zpkg.vfs.FileReader = .init(fs, h, &buf);
    const got = try zpkg.package.unpack(a, fs, &r.interface, null);
    const file = try zpkg.package.hashFile(fs, path);
    return .{ .info = got.manifest.info, .length = file.size, .sha256 = file.sha256 };
}

const Repo = struct {
    a: Allocator,
    fs: zpkg.vfs.Fs,
    io: Io,
    dir: []const u8,
    now: i64,
    days: i64,

    fn path(r: *Repo, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(r.a, "{s}/" ++ fmt, .{r.dir} ++ args);
    }

    fn signers(r: *Repo, keys: []const u8, role: []const u8) ![]const repo.Signer {
        var out: std.ArrayList(repo.Signer) = .empty;
        for (try r.fs.list(r.a, keys)) |e| {
            if (!std.mem.startsWith(u8, e.name, role) or !std.mem.endsWith(u8, e.name, ".key")) continue;
            const text = try r.fs.readFile(r.a, try std.fmt.allocPrint(r.a, "{s}/{s}", .{ keys, e.name }), 256) orelse return error.BadKeyFile;
            const seed = zpkg.json.unhex(32, std.mem.trim(u8, text, " \r\n")) catch return error.BadKeyFile;
            try out.append(r.a, try .fromSeed(r.a, seed));
        }
        if (out.items.len == 0) {
            std.debug.print("zpkg-repo: no {s}*.key in {s}\n", .{ role, keys });
            return error.NoKey;
        }
        return out.items;
    }

    fn latestRoot(r: *Repo) !?zpkg.tuf.Root {
        var n: i64 = 0;
        var root: ?zpkg.tuf.Root = null;
        while (try r.fs.readFile(r.a, try r.path("metadata/{d}.root.json", .{n + 1}), zpkg.limits.max_root)) |bytes| : (n += 1)
            root = if (root) |prev| try zpkg.tuf.nextRoot(r.a, prev, bytes, .strict) else try zpkg.tuf.loadRoot(r.a, bytes, .strict);
        return root;
    }

    fn newRoot(r: *Repo, keys: []const u8, old: ?[]const u8, threshold: usize) !void {
        try r.fs.mkdirAll(try r.path("metadata", .{}));
        try r.fs.mkdirAll(try r.path("targets", .{}));
        const prev = try r.latestRoot();
        const version = if (prev) |p| p.version + 1 else 1;
        const bytes = try repo.root(r.a, .{
            .version = version,
            .expires = r.now + 365 * day,
            .root = .{ .signers = try r.signers(keys, "root"), .threshold = threshold },
            .timestamp = .{ .signers = try r.signers(keys, "timestamp"), .threshold = 1 },
            .snapshot = .{ .signers = try r.signers(keys, "snapshot"), .threshold = 1 },
            .targets = .{ .signers = try r.signers(keys, "targets"), .threshold = 1 },
        }, if (old) |o| try r.signers(o, "root") else &.{});
        // Nobody could follow a root that the one before it does not vouch for.
        if (prev) |p| _ = try zpkg.tuf.nextRoot(r.a, p, bytes, .strict) else _ = try zpkg.tuf.loadRoot(r.a, bytes, .strict);
        try r.fs.writeNew(try r.path("metadata/{d}.root.json", .{version}), 0o644, bytes);
    }

    const Now = struct { root: zpkg.tuf.Root, timestamp: ?zpkg.tuf.Timestamp = null, targets: ?zpkg.tuf.Targets = null, snapshot_version: i64 = 0 };

    /// What is published. After a change of keys the signatures are the old keys', so the files are
    /// taken as this machine's own rather than verified against the new root.
    fn load(r: *Repo) !Now {
        var out: Now = .{ .root = try r.latestRoot() orelse return error.NoRoot };
        const ts = try r.fs.readFile(r.a, try r.path("metadata/timestamp.json", .{}), zpkg.limits.max_timestamp) orelse return out;
        out.timestamp = try zpkg.tuf.loadTimestamp(r.a, try r.anyRoot(ts, "timestamp"), ts);
        out.snapshot_version = out.timestamp.?.snapshot.version;
        const snap_bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.snapshot.json", .{out.snapshot_version}), zpkg.limits.max_snapshot) orelse return error.RepositoryDamaged;
        const snap = try zpkg.tuf.loadSnapshot(r.a, try r.anyRoot(snap_bytes, "snapshot"), snap_bytes);
        const t_bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.targets.json", .{snap.meta.get("targets.json").?.version}), zpkg.limits.max_targets) orelse return error.RepositoryDamaged;
        const by = try r.anyRoot(t_bytes, "targets");
        out.targets = try zpkg.tuf.loadTargets(r.a, by.keys, by.targets, t_bytes, .strict);
        return out;
    }

    /// The newest root whose `role` keys signed `bytes`.
    fn anyRoot(r: *Repo, bytes: []const u8, comptime role: []const u8) !zpkg.tuf.Root {
        var n = (try r.latestRoot()).?.version;
        while (n > 0) : (n -= 1) {
            const root = try zpkg.tuf.loadRoot(r.a, (try r.fs.readFile(r.a, try r.path("metadata/{d}.root.json", .{n}), zpkg.limits.max_root)).?, .strict);
            const ok = if (comptime std.mem.eql(u8, role, "timestamp"))
                if (zpkg.tuf.loadTimestamp(r.a, root, bytes)) |_| true else |_| false
            else if (comptime std.mem.eql(u8, role, "snapshot"))
                if (zpkg.tuf.loadSnapshot(r.a, root, bytes)) |_| true else |_| false
            else if (zpkg.tuf.loadTargets(r.a, root.keys, root.targets, bytes, .strict)) |_| true else |_| false;
            if (ok) return root;
        }
        return error.Unsigned;
    }

    fn publish(r: *Repo, keys: []const u8, packages: []const []const u8) !void {
        const before = try r.load();
        var list: std.ArrayList(repo.PackageTarget) = .empty;
        if (before.targets) |t| for (t.targets.values()) |target| {
            const custom = target.custom orelse return error.RepositoryDamaged;
            try list.append(r.a, .{
                .info = try .parse(r.a, try zpkg.json.object(custom.get("zpkg") orelse return error.RepositoryDamaged)),
                .length = target.length,
                .sha256 = target.hashes.sha256 orelse return error.RepositoryDamaged,
            });
        };
        for (packages) |file| {
            const p = try readPackage(r.a, r.fs, file);
            const v = try zpkg.version.parse(p.info.version);
            for (list.items) |q| {
                if (!std.mem.eql(u8, q.info.name, p.info.name)) continue;
                if (!std.mem.eql(u8, q.info.arch, p.info.arch) and !std.mem.eql(u8, q.info.arch, "any") and !std.mem.eql(u8, p.info.arch, "any")) continue;
                if (zpkg.version.order(try zpkg.version.parse(q.info.version), v) == .eq) {
                    std.debug.print("zpkg-repo: {s} {s} is published already\n", .{ p.info.name, q.info.version });
                    return error.VersionExists;
                }
            }
            try list.append(r.a, p);
            const target = try r.path("targets/{s}", .{p.info.name});
            try r.fs.mkdirAll(target);
            const name = try zpkg.tuf.targetFileName(r.a, true, try repo.targetPath(r.a, p.info), .{ .sha256 = p.sha256 });
            try r.copy(file, try r.path("targets/{s}", .{name}), p);
        }

        const t_version = try r.unused("targets", if (before.targets) |t| t.version + 1 else 1);
        const t_bytes = try repo.targets(r.a, t_version, r.now + 365 * day, list.items, .{ .signers = try r.signers(keys, "targets"), .threshold = 1 });
        _ = try zpkg.tuf.loadTargets(r.a, before.root.keys, before.root.targets, t_bytes, .strict);
        try r.fs.writeNew(try r.path("metadata/{d}.targets.json", .{t_version}), 0o644, t_bytes);
        const s_version = try r.unused("snapshot", before.snapshot_version + 1);
        const s_bytes = try repo.snapshot(r.a, s_version, r.now + 30 * day, t_version, t_bytes, .{ .signers = try r.signers(keys, "snapshot"), .threshold = 1 });
        _ = try zpkg.tuf.loadSnapshot(r.a, before.root, s_bytes);
        try r.fs.writeNew(try r.path("metadata/{d}.snapshot.json", .{s_version}), 0o644, s_bytes);
        try r.writeTimestamp(before, keys, s_version, s_bytes);
    }

    /// `from`, or the next version of which there is no file: a publication that was interrupted leaves
    /// some that no timestamp leads to.
    fn unused(r: *Repo, role: []const u8, from: i64) !i64 {
        var v = from;
        while (try r.fs.lstat(try r.path("metadata/{d}.{s}.json", .{ v, role })) != null) v += 1;
        return v;
    }

    fn timestamp(r: *Repo, keys: []const u8) !void {
        const before = try r.load();
        if (before.timestamp == null) return error.NothingPublished;
        const bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.snapshot.json", .{before.snapshot_version}), zpkg.limits.max_snapshot) orelse return error.RepositoryDamaged;
        try r.writeTimestamp(before, keys, before.snapshot_version, bytes);
    }

    /// The last file written: until then clients see the release before.
    fn writeTimestamp(r: *Repo, before: Now, keys: []const u8, of: i64, bytes: []const u8) !void {
        const version = if (before.timestamp) |t| t.version + 1 else 1;
        const out = try repo.timestamp(r.a, version, r.now + r.days * day, of, bytes, .{ .signers = try r.signers(keys, "timestamp"), .threshold = 1 });
        _ = try zpkg.tuf.loadTimestamp(r.a, before.root, out);
        const new = try r.path("metadata/timestamp.json.new", .{});
        r.fs.unlink(new) catch |e| if (e != error.FileNotFound) return e;
        try r.fs.writeNew(new, 0o644, out);
        const cwd = Io.Dir.cwd();
        try cwd.rename(new, cwd, try r.path("metadata/timestamp.json", .{}), r.io);
    }

    /// Under its own name only when it is whole and flushed.
    fn copy(r: *Repo, from: []const u8, to: []const u8, p: repo.PackageTarget) !void {
        if (try r.fs.lstat(to) != null and try r.holds(to, p)) return;
        const new = try std.fmt.allocPrint(r.a, "{s}.new", .{to});
        r.fs.unlink(new) catch |e| if (e != error.FileNotFound) return e;
        {
            const in = try r.fs.openRead(from);
            defer r.fs.close(in);
            const out = try r.fs.createNew(new, 0o644);
            defer r.fs.close(out);
            var buf: [65536]u8 = undefined;
            var at: u64 = 0;
            while (true) {
                const n = try r.fs.read(in, at, &buf);
                if (n == 0) break;
                try r.fs.write(out, at, buf[0..n]);
                at += n;
            }
            try r.fs.sync(out);
        }
        if (!try r.holds(new, p)) return error.PackageChanged;
        const cwd = Io.Dir.cwd();
        try cwd.rename(new, cwd, to, r.io);
        try r.fs.syncDir(zpkg.vfs.parentOf(to));
    }

    fn holds(r: *Repo, path_: []const u8, p: repo.PackageTarget) !bool {
        const got = try zpkg.package.hashFile(r.fs, path_);
        return got.size == p.length and std.mem.eql(u8, &got.sha256, &p.sha256);
    }
};
