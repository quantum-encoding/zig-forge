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
    \\  zpkg-repo public KEYFILE OUT
    \\      the public half of a key, OUT ending in .pub
    \\  zpkg-repo root REPO DRAFT [--keys DIR] [--name NAME] [--threshold N] [--replace ROLE]...
    \\      a draft of the first root, which needs a name and all keys, or of the next one, which has the
    \\      keys and the threshold of the one before. --replace ROLE gives ROLE the keys in DIR instead
    \\  zpkg-repo sign-root DRAFT OUT --key KEYFILE (--last ROOT | --first) (--other ROOT... | --only)
    \\        [--halves DIR] [--yes DIGEST]
    \\      show it, and how it differs from the root before; with the digest shown, add one signature.
    \\      --other: the newest root of each other repository there is. No key may be in both.
    \\      --halves: the signer's own .pub files, for a first root or one with new root or targets keys.
    \\      Those roles have to have exactly the keys that are there
    \\  zpkg-repo publish REPO --root FILE
    \\      publish a root that enough keys have signed
    \\  zpkg-repo publish REPO --keys DIR [PACKAGE...]
    \\      add packages and sign targets, snapshot and timestamp
    \\  zpkg-repo timestamp REPO --keys DIR
    \\      sign a new timestamp before the old one expires, and a new snapshot when that is due
    \\  zpkg-repo status REPO [--warn-days N]
    \\      when each signature ends; fails if targets or root end within N days (21)
    \\
    \\With the targets key on a machine of its own:
    \\  zpkg-repo propose REPO OUT [PACKAGE...]
    \\      add packages, and write the list to be signed; needs no key
    \\  zpkg-repo sign PROPOSAL OUT --keys DIR --root FILE (--last FILE [--last-root FILE] | --first)
    \\        [--yes DIGEST] [PACKAGE...]
    \\      show what is new since the list signed last; with the digest shown, sign it. Takes the
    \\      signer's own root, own last list, and own copy of every new package. --last-root is the root
    \\      that the last list was signed under, if the targets key is another since. Then every package
    \\      is shown and needed, as the old key may have signed for somebody else
    \\  zpkg-repo publish REPO --keys DIR --targets FILE
    \\      publish a signed list: sign snapshot and timestamp
    \\  zpkg-repo check PACKAGE
    \\      read a package as an installer would
    \\
    \\A key directory has root*.key, targets*.key, snapshot*.key and timestamp*.key. `root` reads no
    \\secret from it that a .pub file could not stand for, and signs nothing.
    \\--now SECONDS stands for the clock, for output that can be repeated.
    \\--days N is how long the timestamp is good for (7).
    \\
;

const day = 86400;
/// How long a list of packages is good for. Whoever holds the online keys can hide newer lists from
/// clients until the one they show expires.
const targets_days = 90;
const root_days = 365;
const roles = [_][]const u8{ "root", "timestamp", "snapshot", "targets" };

const Args = struct {
    words: std.ArrayList([]const u8) = .empty,
    values: std.array_hash_map.String([]const u8) = .empty,
    depends: std.ArrayList(zpkg.manifest.Depend) = .empty,
    system: bool = false,
    others: std.ArrayList([]const u8) = .empty,
    replace: std.ArrayList([]const u8) = .empty,
    first: bool = false,
    only: bool = false,

    fn parse(a: Allocator, argv: []const [:0]const u8) !Args {
        var out: Args = .{};
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = argv[i];
            if (!std.mem.startsWith(u8, arg, "--")) {
                try out.words.append(a, arg);
            } else if (std.mem.eql(u8, arg, "--system")) {
                out.system = true;
            } else if (std.mem.eql(u8, arg, "--first")) {
                out.first = true;
            } else if (std.mem.eql(u8, arg, "--only")) {
                out.only = true;
            } else {
                i += 1;
                if (i == argv.len) return error.Usage;
                if (std.mem.eql(u8, arg, "--other")) {
                    try out.others.append(a, argv[i]);
                    continue;
                }
                if (std.mem.eql(u8, arg, "--replace")) {
                    for (roles) |role| {
                        if (std.mem.eql(u8, role, argv[i])) break;
                    } else return error.Usage;
                    try out.replace.append(a, argv[i]);
                    continue;
                }
                if (std.mem.eql(u8, arg, "--depends")) {
                    const space = std.mem.indexOfScalar(u8, argv[i], ' ') orelse argv[i].len;
                    try out.depends.append(a, .{ .name = argv[i][0..space], .version = if (space == argv[i].len) "*" else argv[i][space + 1 ..] });
                    continue;
                }
                for ([_][]const u8{ "--name", "--version", "--arch", "--description", "--keys", "--threshold", "--now", "--days", "--warn-days", "--targets", "--root", "--last", "--last-root", "--key", "--halves", "--yes" }) |known| {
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
    } else if (std.mem.eql(u8, command, "public")) {
        if (words.len != 2) return error.Usage;
        const s: repo.Signer = try .fromSeed(a, try readKey(a, fs, words[0]));
        try fs.writeNew(words[1], 0o644, &std.fmt.bytesToHex(s.pair.public_key.toBytes(), .lower));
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
        if (words.len != 2) return error.Usage;
        try r.draft(words[1], args);
    } else if (std.mem.eql(u8, command, "sign-root")) {
        if (words.len != 2 or args.first == (args.values.get("--last") != null) or args.only == (args.others.items.len != 0)) return error.Usage;
        try signRoot(a, fs, args, now);
    } else if (std.mem.eql(u8, command, "publish")) {
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        if (args.values.get("--root")) |file| {
            if (words.len != 1) return error.Usage;
            return r.publishRoot(file);
        }
        if (args.values.get("--targets")) |file| {
            if (words.len != 1) return error.Usage;
            try r.publishSigned(try args.need("--keys"), file);
        } else try r.publish(try args.need("--keys"), words[1..]);
    } else if (std.mem.eql(u8, command, "propose")) {
        if (words.len < 2) return error.Usage;
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        try r.propose(words[1], words[2..]);
    } else if (std.mem.eql(u8, command, "sign")) {
        if (words.len < 2 or args.first == (args.values.get("--last") != null)) return error.Usage;
        try signProposal(a, fs, args, now);
    } else if (std.mem.eql(u8, command, "status")) {
        var r: Repo = .{ .a = a, .fs = fs, .io = io, .dir = words[0], .now = now, .days = days };
        try r.status(if (args.values.get("--warn-days")) |t| try std.fmt.parseInt(u16, t, 10) else 21);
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

fn readKey(a: Allocator, fs: zpkg.vfs.Fs, path: []const u8) ![32]u8 {
    const text = try fs.readFile(a, path, 256) orelse return error.BadKeyFile;
    return zpkg.json.unhex(32, std.mem.trim(u8, text, " \r\n")) catch error.BadKeyFile;
}

fn signersIn(a: Allocator, fs: zpkg.vfs.Fs, keys: []const u8, role: []const u8) ![]const repo.Signer {
    var out: std.ArrayList(repo.Signer) = .empty;
    for (try fs.list(a, keys)) |e| {
        if (!std.mem.startsWith(u8, e.name, role) or !std.mem.endsWith(u8, e.name, ".key")) continue;
        try out.append(a, try .fromSeed(a, try readKey(a, fs, try std.fmt.allocPrint(a, "{s}/{s}", .{ keys, e.name }))));
    }
    return out.items;
}

fn noKey(role: []const u8, keys: []const u8) error{NoKey} {
    std.debug.print("zpkg-repo: no {s}*.key in {s}\n", .{ role, keys });
    return error.NoKey;
}

fn readRoot(a: Allocator, fs: zpkg.vfs.Fs, path: []const u8) !zpkg.tuf.Root {
    return zpkg.tuf.loadRoot(a, try fs.readFile(a, path, zpkg.limits.max_root) orelse return error.FileNotFound, .strict);
}

/// Somebody else's text, for a terminal.
fn ascii(a: Allocator, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text);
    for (out) |*c| if (c.* < 0x20 or c.* > 0x7e) {
        c.* = '?';
    };
    return out;
}

/// Whether --yes has the digest of what was shown. Files may have become others since.
fn agreed(args: Args, digest: []const u8) !bool {
    const said = args.values.get("--yes") orelse {
        std.debug.print("nothing signed. To sign this: --yes {s}\n", .{digest});
        return false;
    };
    if (!std.mem.eql(u8, said, digest)) return error.NotWhatWasShown;
    return true;
}

fn has(list: []const []const u8, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// A public key and the file it is in.
const Half = struct { file: []const u8, key: repo.Public };

/// The public halves of a role's keys in a directory, from .pub files and from keys.
fn halvesIn(a: Allocator, fs: zpkg.vfs.Fs, dir: []const u8, role: []const u8) ![]const Half {
    var out: std.ArrayList(Half) = .empty;
    files: for (try fs.list(a, dir)) |e| {
        if (!std.mem.startsWith(u8, e.name, role)) continue;
        const file = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.name });
        const k: repo.Public = if (std.mem.endsWith(u8, e.name, ".pub")) try .fromBytes(a, try readKey(a, fs, file)) else if (std.mem.endsWith(u8, e.name, ".key")) key: {
            const s: repo.Signer = try .fromSeed(a, try readKey(a, fs, file));
            break :key .{ .id = s.id, .object = s.object };
        } else continue;
        for (out.items) |had| if (std.mem.eql(u8, had.key.id, k.id)) continue :files;
        try out.append(a, .{ .file = e.name, .key = k });
    }
    return out.items;
}

fn showRoot(root: zpkg.tuf.Root, last: ?zpkg.tuf.Root, own: []const Half) void {
    std.debug.print("{s}, root {d}, good until {s}\n", .{ root.repository orelse "a repository without a name", root.version, zpkg.time.format(root.expires) });
    inline for (roles) |name| {
        const role = @field(root, name);
        const was = if (last) |l| @field(l, name) else role;
        std.debug.print("{s}: {d} of {d}", .{ name, role.threshold, role.keyids.len });
        if (was.threshold != role.threshold or was.keyids.len != role.keyids.len) std.debug.print("  WAS {d} of {d}", .{ was.threshold, was.keyids.len });
        std.debug.print("\n", .{});
        for (role.keyids) |id| {
            const file = for (own) |h| {
                if (std.mem.eql(u8, h.key.id, id)) break h.file;
            } else if (own.len == 0) "" else "(not among your own)";
            std.debug.print("  {s}{s}  {s}\n", .{ id, if (has(was.keyids, id)) "" else "  NEW", file });
        }
        for (was.keyids) |id| if (!has(role.keyids, id)) std.debug.print("  {s}  GONE\n", .{id});
    }
}

/// The draft comes from somebody else, and an id says nothing to a person: whoever could put in a key
/// of their own for `root` or `targets` would have the repository.
fn ownKeys(a: Allocator, fs: zpkg.vfs.Fs, dir: ?[]const u8, root: zpkg.tuf.Root, last: ?zpkg.tuf.Root) ![]const Half {
    var out: std.ArrayList(Half) = .empty;
    inline for (roles) |name| {
        const matters = comptime std.mem.eql(u8, name, "root") or std.mem.eql(u8, name, "targets");
        const role = @field(root, name);
        const fresh = last == null or for (role.keyids) |id| {
            if (!has(@field(last.?, name).keyids, id)) break true;
        } else false;
        if (dir) |d| {
            const own = try halvesIn(a, fs, d, name);
            try out.appendSlice(a, own);
            if (matters) {
                const same = own.len == role.keyids.len and for (own) |h| {
                    if (!has(role.keyids, h.key.id)) break false;
                } else true;
                if (!same) {
                    std.debug.print("zpkg-repo: the {s} keys are not those in {s}\n", .{ name, d });
                    return error.NotYourKeys;
                }
            }
        } else if (matters and fresh) {
            std.debug.print("zpkg-repo: new {s} keys: --halves DIR with your own .pub files\n", .{name});
            return error.NoHalves;
        }
    }
    return out.items;
}

/// Runs where one root key is, and adds its signature.
fn signRoot(a: Allocator, fs: zpkg.vfs.Fs, args: Args, now: i64) !void {
    const words = args.words.items;
    const bytes = try fs.readFile(a, words[0], zpkg.limits.max_root) orelse return error.FileNotFound;
    const root = try zpkg.offline.reviewRoot(a, bytes);
    const last = if (args.values.get("--last")) |f| try readRoot(a, fs, f) else null;
    try zpkg.offline.follows(last, root);
    // A day for clocks that differ.
    if (root.expires <= now or root.expires > now + (root_days + 1) * day) return error.BadEnd;
    for (args.others.items) |file| {
        const other = try readRoot(a, fs, file);
        if (zpkg.offline.shared(a, root, other)) |id| {
            std.debug.print("zpkg-repo: {s} has key {s} too\n", .{ file, id });
            return error.SharedKey;
        }
    }
    const by: repo.Signer = try .fromSeed(a, try readKey(a, fs, try args.need("--key")));
    if (!has(root.root.keyids, by.id) and !(last != null and has(last.?.root.keyids, by.id))) return error.NotARootKey;
    showRoot(root, last, try ownKeys(a, fs, args.values.get("--halves"), root, last));
    if (!try agreed(args, &try zpkg.offline.rootDigest(a, bytes))) return;
    try fs.writeNew(words[1], 0o644, try repo.cosign(a, bytes, by));
}

/// Runs where the targets key is. Reads nothing of the server's but the proposal.
fn signProposal(a: Allocator, fs: zpkg.vfs.Fs, args: Args, now: i64) !void {
    const words = args.words.items;
    const root = try readRoot(a, fs, try args.need("--root"));
    if (root.expires <= now) return error.RootExpired;
    var last: []const repo.PackageTarget = &.{};
    var number: i64 = 1;
    if (args.values.get("--last")) |file| {
        const bytes = try fs.readFile(a, file, zpkg.limits.max_targets) orelse return error.FileNotFound;
        const by = if (args.values.get("--last-root")) |f| try readRoot(a, fs, f) else root;
        if (by.version > root.version or !zpkg.tuf.sameRepository(by.repository, root.repository)) return error.OtherRepository;
        const t = try zpkg.tuf.loadTargets(a, by.keys, by.targets, bytes, .strict);
        std.debug.print("the list before: {d}, good until {s}\n", .{ t.version, zpkg.time.format(t.expires) });
        last = try zpkg.offline.packages(a, t);
        number = t.version + 1;
    }
    const bytes = try fs.readFile(a, words[0], zpkg.limits.max_targets) orelse return error.FileNotFound;
    var have: std.ArrayList(repo.PackageTarget) = .empty;
    for (words[2..]) |file| try have.append(a, try readPackage(a, fs, file));

    var blame: ?zpkg.manifest.Info = null;
    errdefer if (blame) |i| std.debug.print("zpkg-repo: {s} {s} {s}:\n", .{ i.name, i.version, i.arch });
    const got = try zpkg.offline.review(a, bytes, last, &blame);
    const again = args.values.get("--last-root") != null;
    const looked_at = if (again) got.list else got.new;
    // Before anything of it is shown.
    try zpkg.offline.inHand(looked_at, have.items, &blame);
    const expires = now + targets_days * day;
    std.debug.print("{s}, list {d}: {d} packages, {d} new, good until {s}\n", .{ root.repository orelse "a repository without a name", number, got.list.len, looked_at.len, zpkg.time.format(expires) });
    for (looked_at) |p| {
        std.debug.print("new  {s} {s} {s}{s}  {d} bytes", .{ p.info.name, p.info.version, p.info.arch, if (p.info.system) " (system)" else "", p.length });
        if (!again) if (try zpkg.offline.highest(last, p.info)) |was|
            std.debug.print("  {s} {s}", .{ if (try zpkg.offline.lower(p.info.version, was)) "LOWER THAN" else "was", was });
        std.debug.print("\n     sha256 {s}\n     {s}\n", .{ std.fmt.bytesToHex(p.sha256, .lower), try ascii(a, p.info.description) });
        for (p.info.depends) |d| std.debug.print("     needs {s} {s}\n", .{ d.name, d.version });
    }
    if (!try agreed(args, &try zpkg.offline.digest(a, root.repository, number, got.list))) return;
    const keys = try args.need("--keys");
    const by = try signersIn(a, fs, keys, "targets");
    if (by.len == 0) return noKey("targets", keys);
    const out = try repo.targets(a, number, expires, got.list, .{ .signers = by, .threshold = 1 });
    _ = try zpkg.tuf.loadTargets(a, root.keys, root.targets, out, .strict);
    try fs.writeNew(words[1], 0o644, out);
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
        const out = try signersIn(r.a, r.fs, keys, role);
        return if (out.len == 0) noKey(role, keys) else out;
    }

    fn halves(r: *Repo, keys: []const u8, role: []const u8) ![]const repo.Public {
        const found = try halvesIn(r.a, r.fs, keys, role);
        if (found.len == 0) return noKey(role, keys);
        const out = try r.a.alloc(repo.Public, found.len);
        for (found, out) |h, *k| k.* = h.key;
        return out;
    }

    fn latestRoot(r: *Repo) !?zpkg.tuf.Root {
        var n: i64 = 0;
        var root: ?zpkg.tuf.Root = null;
        while (try r.fs.readFile(r.a, try r.path("metadata/{d}.root.json", .{n + 1}), zpkg.limits.max_root)) |bytes| : (n += 1)
            root = if (root) |prev| try zpkg.tuf.nextRoot(r.a, prev, bytes, .strict) else try zpkg.tuf.loadRoot(r.a, bytes, .strict);
        return root;
    }

    fn draft(r: *Repo, out: []const u8, args: Args) !void {
        const prev = try r.latestRoot();
        const name = args.values.get("--name");
        const repository = if (prev) |p| p.repository else name orelse return error.Usage;
        // Clients take no root with another name than the one before it, and none has gained a name.
        if (name) |n| if (repository == null or !std.mem.eql(u8, n, repository.?)) return error.OtherRepository;
        if (prev == null and args.replace.items.len != 0) return error.Usage;
        if (prev != null and (args.values.get("--keys") != null) != (args.replace.items.len != 0)) return error.Usage;

        var in: repo.RootInput = .{
            .version = if (prev) |p| p.version + 1 else 1,
            .expires = r.now + root_days * day,
            .repository = repository,
            .root = undefined,
            .timestamp = undefined,
            .snapshot = undefined,
            .targets = undefined,
        };
        inline for (roles) |role| {
            const fresh = prev == null or has(args.replace.items, role);
            const members = if (fresh) try r.halves(try args.need("--keys"), role) else try zpkg.offline.publics(r.a, prev.?, @field(prev.?, role));
            @field(in, role) = .{ .signers = &.{}, .absent = members, .threshold = if (prev) |p| @field(p, role).threshold else 1 };
        }
        if (args.values.get("--threshold")) |t| {
            in.root.threshold = try std.fmt.parseInt(usize, t, 10);
        } else if (prev == null and in.root.absent.len > 1) {
            std.debug.print("zpkg-repo: {d} root keys: say with --threshold how many have to sign\n", .{in.root.absent.len});
            return error.NoThreshold;
        }
        const bytes = try zpkg.offline.draftRoot(r.a, in);
        const new = try zpkg.offline.reviewRoot(r.a, bytes);
        try zpkg.offline.follows(prev, new);
        showRoot(new, prev, &.{});
        try r.fs.writeNew(out, 0o644, bytes);
    }

    fn publishRoot(r: *Repo, file: []const u8) !void {
        const bytes = try r.fs.readFile(r.a, file, zpkg.limits.max_root) orelse return error.FileNotFound;
        const new = try zpkg.offline.reviewRoot(r.a, bytes);
        const prev = try r.latestRoot();
        try zpkg.offline.follows(prev, new);
        // Nobody could follow a root that the one before it does not vouch for.
        if (prev) |p| _ = try zpkg.tuf.nextRoot(r.a, p, bytes, .strict) else _ = try zpkg.tuf.loadRoot(r.a, bytes, .strict);
        try r.fs.mkdirAll(try r.path("metadata", .{}));
        try r.fs.mkdirAll(try r.path("targets", .{}));
        try r.replace(try r.path("metadata/{d}.root.json", .{new.version}), bytes);
        const s = try r.load();
        if (s.old.targets) {
            std.debug.print("machines refuse the list until one signed by the new targets key is published\n", .{});
        } else if (s.old.timestamp or s.old.snapshot) std.debug.print("machines refuse the repository until zpkg-repo timestamp has run with the new keys\n", .{});
    }

    const Now = struct { root: zpkg.tuf.Root, timestamp: ?zpkg.tuf.Timestamp = null, targets: ?zpkg.tuf.Targets = null, snapshot_version: i64 = 0, snapshot_expires: i64 = 0, old: Old = .{} };
    /// Signed by the keys of an earlier root only: clients refuse it.
    const Old = struct { timestamp: bool = false, snapshot: bool = false, targets: bool = false };

    /// What is published. After a change of keys the signatures are the old keys', so the files are
    /// taken as this machine's own rather than verified against the new root.
    fn load(r: *Repo) !Now {
        var out: Now = .{ .root = try r.latestRoot() orelse return error.NoRoot };
        const ts = try r.fs.readFile(r.a, try r.path("metadata/timestamp.json", .{}), zpkg.limits.max_timestamp) orelse return out;
        const ts_by = try r.anyRoot(ts, "timestamp");
        out.old.timestamp = ts_by.version != out.root.version;
        out.timestamp = try zpkg.tuf.loadTimestamp(r.a, ts_by, ts);
        out.snapshot_version = out.timestamp.?.snapshot.version;
        const snap_bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.snapshot.json", .{out.snapshot_version}), zpkg.limits.max_snapshot) orelse return error.RepositoryDamaged;
        const snap_by = try r.anyRoot(snap_bytes, "snapshot");
        out.old.snapshot = snap_by.version != out.root.version;
        const snap = try zpkg.tuf.loadSnapshot(r.a, snap_by, snap_bytes);
        out.snapshot_expires = snap.expires;
        const t_bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.targets.json", .{snap.meta.get("targets.json").?.version}), zpkg.limits.max_targets) orelse return error.RepositoryDamaged;
        const by = try r.anyRoot(t_bytes, "targets");
        out.old.targets = by.version != out.root.version;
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

    /// What is published, and `files` with it, whose packages it puts where clients will look for them.
    fn gather(r: *Repo, before: Now, files: []const []const u8) ![]const repo.PackageTarget {
        var list: std.ArrayList(repo.PackageTarget) = .empty;
        if (before.targets) |t| try list.appendSlice(r.a, zpkg.offline.packages(r.a, t) catch return error.RepositoryDamaged);
        for (files) |file| {
            const p = try readPackage(r.a, r.fs, file);
            for (list.items) |q| if (try zpkg.offline.clash(p.info, q.info)) {
                std.debug.print("zpkg-repo: {s} {s} is published already\n", .{ p.info.name, q.info.version });
                return error.VersionExists;
            };
            try list.append(r.a, p);
            try r.fs.mkdirAll(try r.path("targets/{s}", .{p.info.name}));
            try r.copy(file, try r.fileOf(p), p);
        }
        return list.items;
    }

    fn fileOf(r: *Repo, p: repo.PackageTarget) ![]const u8 {
        return r.path("targets/{s}", .{try zpkg.tuf.targetFileName(r.a, true, try repo.targetPath(r.a, p.info), .{ .sha256 = p.sha256 })});
    }

    fn publish(r: *Repo, keys: []const u8, files: []const []const u8) !void {
        const before = try r.load();
        const list = try r.gather(before, files);
        const version = try r.unused("targets", if (before.targets) |t| t.version + 1 else 1);
        const bytes = try repo.targets(r.a, version, r.now + targets_days * day, list, .{ .signers = try r.signers(keys, "targets"), .threshold = 1 });
        _ = try zpkg.tuf.loadTargets(r.a, before.root.keys, before.root.targets, bytes, .strict);
        try r.fs.writeNew(try r.path("metadata/{d}.targets.json", .{version}), 0o644, bytes);
        try r.writeSnapshot(before, keys, version, bytes);
    }

    fn propose(r: *Repo, out: []const u8, files: []const []const u8) !void {
        const before = try r.load();
        const list = try r.gather(before, files);
        try r.fs.writeNew(out, 0o644, try zpkg.offline.proposal(r.a, if (before.targets) |t| t.version + 1 else 1, r.now + targets_days * day, list));
    }

    fn publishSigned(r: *Repo, keys: []const u8, file: []const u8) !void {
        const before = try r.load();
        const bytes = try r.fs.readFile(r.a, file, zpkg.limits.max_targets) orelse return error.FileNotFound;
        const t = try zpkg.tuf.loadTargets(r.a, before.root.keys, before.root.targets, bytes, .strict);
        if (before.targets) |old| if (t.version <= old.version) return error.OldTargets;
        if (t.expires <= r.now) return error.Expired;
        for (try zpkg.offline.packages(r.a, t)) |p| {
            const at = try r.fileOf(p);
            const there = try r.fs.lstat(at) != null;
            if (there and try r.holds(at, p)) continue;
            std.debug.print("zpkg-repo: {s}\n", .{at});
            return if (there) error.PackageChanged else error.PackageMissing;
        }
        const to = try r.path("metadata/{d}.targets.json", .{t.version});
        // An interrupted publication may have left half of it there. No client was led to it.
        try r.replace(to, bytes);
        try r.writeSnapshot(before, keys, t.version, bytes);
    }

    fn writeSnapshot(r: *Repo, before: Now, keys: []const u8, of: i64, targets: []const u8) !void {
        const version = try r.unused("snapshot", before.snapshot_version + 1);
        const bytes = try repo.snapshot(r.a, version, r.now + 30 * day, of, targets, .{ .signers = try r.signers(keys, "snapshot"), .threshold = 1 });
        _ = try zpkg.tuf.loadSnapshot(r.a, before.root, bytes);
        try r.fs.writeNew(try r.path("metadata/{d}.snapshot.json", .{version}), 0o644, bytes);
        try r.writeTimestamp(before, keys, version, bytes);
    }

    fn status(r: *Repo, warn: i64) !void {
        const s = try r.load();
        const t = s.targets orelse return error.NothingPublished;
        std.debug.print("{s}\n", .{s.root.repository orelse "a repository without a name"});
        var soon = false;
        // The first two take a person with an offline key, so there has to be time to fetch one.
        for ([_]struct { []const u8, i64, i64, bool }{
            .{ "root", s.root.expires, warn * day, false },
            .{ "targets", t.expires, warn * day, s.old.targets },
            .{ "snapshot", s.snapshot_expires, 0, s.old.snapshot },
            .{ "timestamp", s.timestamp.?.expires, 0, s.old.timestamp },
        }) |role| {
            const name, const ends, const ahead, const old = role;
            if (old) std.debug.print("{s}: signed by no key of root {d}, so machines refuse it\n", .{ name, s.root.version });
            const bad = old or ends <= r.now + ahead;
            soon = soon or bad;
            std.debug.print("{s} {s}: {s}{s}\n", .{ name, if (ends <= r.now) "ended" else "ends", zpkg.time.format(ends), if (bad) "  RENEW" else "" });
        }
        if (soon) return error.RenewalDue;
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
        // A timestamp must not outlive what it leads to: clients would stop while it still looks good.
        if (before.old.snapshot or before.snapshot_expires < r.now + r.days * day) {
            const version = before.targets.?.version;
            const targets = try r.fs.readFile(r.a, try r.path("metadata/{d}.targets.json", .{version}), zpkg.limits.max_targets) orelse return error.RepositoryDamaged;
            return r.writeSnapshot(before, keys, version, targets);
        }
        const bytes = try r.fs.readFile(r.a, try r.path("metadata/{d}.snapshot.json", .{before.snapshot_version}), zpkg.limits.max_snapshot) orelse return error.RepositoryDamaged;
        try r.writeTimestamp(before, keys, before.snapshot_version, bytes);
    }

    /// The last file written: until then clients see the release before.
    fn writeTimestamp(r: *Repo, before: Now, keys: []const u8, of: i64, bytes: []const u8) !void {
        const version = if (before.timestamp) |t| t.version + 1 else 1;
        const out = try repo.timestamp(r.a, version, r.now + r.days * day, of, bytes, .{ .signers = try r.signers(keys, "timestamp"), .threshold = 1 });
        _ = try zpkg.tuf.loadTimestamp(r.a, before.root, out);
        try r.replace(try r.path("metadata/timestamp.json", .{}), out);
    }

    /// Whole or not at all.
    fn replace(r: *Repo, to: []const u8, bytes: []const u8) !void {
        const new = try std.fmt.allocPrint(r.a, "{s}.new", .{to});
        r.fs.unlink(new) catch |e| if (e != error.FileNotFound) return e;
        try r.fs.writeNew(new, 0o644, bytes);
        const cwd = Io.Dir.cwd();
        try cwd.rename(new, cwd, to, r.io);
        try r.fs.syncDir(zpkg.vfs.parentOf(to));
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
