//! A repository in memory and a machine to install from it on, for the client's tests.

const std = @import("std");
const zpkg = @import("root.zig");
const crashfs = @import("crashfs.zig");
const state = zpkg.state;
const CrashFs = crashfs.CrashFs;
const Client = zpkg.client.Client;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const now = 1_800_000_000;
pub const day = 86400;

pub const Item = struct { path: []const u8, content: []const u8 = "", link: []const u8 = "", mode: u16 = 0o644 };
pub const Spec = struct { info: zpkg.manifest.Info, files: []const Item };

pub fn spec(name: []const u8, version: []const u8, depends: []const zpkg.manifest.Depend, files: []const Item) Spec {
    return .{ .info = .{ .name = name, .version = version, .arch = "x86_64", .depends = depends }, .files = files };
}
pub fn system(name: []const u8, version: []const u8, files: []const Item) Spec {
    var s = spec(name, version, &.{}, files);
    s.info.system = true;
    return s;
}

/// A repository in memory.
pub const Repo = struct {
    a: Allocator,
    by: zpkg.repo.RoleKeys,
    files: std.array_hash_map.String([]const u8) = .empty,
    list: std.ArrayList(zpkg.repo.PackageTarget) = .empty,
    version: i64 = 0,
    root: []const u8,

    pub fn init(a: Allocator) !Repo {
        const signers = try a.alloc(zpkg.repo.Signer, 1);
        signers[0] = try .fromSeed(a, @splat(7));
        const by: zpkg.repo.RoleKeys = .{ .signers = signers, .threshold = 1 };
        const root = try zpkg.repo.root(a, .{ .version = 1, .expires = now + 1000 * day, .root = by, .timestamp = by, .snapshot = by, .targets = by }, &.{});
        return .{ .a = a, .by = by, .root = root };
    }

    pub fn pack(a: Allocator, s: Spec) ![]const u8 {
        var disk: CrashFs = try .init(a);
        const fs = disk.fs();
        try fs.mkdirNew("t");
        for (s.files) |f| {
            const path = try std.fmt.allocPrint(a, "t/{s}", .{f.path});
            try fs.mkdirAll(zpkg.vfs.parentOf(path));
            if (f.link.len != 0) try fs.symlink(f.link, path) else try fs.writeNew(path, f.mode, f.content);
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try zpkg.package.build(a, fs, "t", .{ .info = s.info, .files = try zpkg.package.scan(a, fs, "t") }, &out.writer);
        return out.written();
    }

    pub fn publish(r: *Repo, specs: []const Spec) !void {
        for (specs) |s| {
            const bytes = try pack(r.a, s);
            const sha = try zpkg.json.unhex(32, &zpkg.json.hexDigest(bytes));
            try r.list.append(r.a, .{ .info = s.info, .length = bytes.len, .sha256 = sha });
            try r.files.put(r.a, try zpkg.tuf.targetFileName(r.a, true, try zpkg.repo.targetPath(r.a, s.info), .{ .sha256 = sha }), bytes);
        }
        r.version += 1;
        const v = r.version;
        const t = try zpkg.repo.targets(r.a, v, now + 100 * day, r.list.items, r.by);
        const s = try zpkg.repo.snapshot(r.a, v, now + 100 * day, v, t, r.by);
        try r.files.put(r.a, try std.fmt.allocPrint(r.a, "{d}.targets.json", .{v}), t);
        try r.files.put(r.a, try std.fmt.allocPrint(r.a, "{d}.snapshot.json", .{v}), s);
        try r.files.put(r.a, "timestamp.json", try zpkg.repo.timestamp(r.a, v, now + 10 * day, v, s, r.by));
    }

    pub fn fetcher(r: *Repo) zpkg.tuf.Fetcher {
        return .{ .ctx = r, .metadata = metadata, .target = target };
    }
    fn metadata(ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) zpkg.tuf.FetchError![]u8 {
        const r: *Repo = @ptrCast(@alignCast(ctx));
        const f = r.files.get(name) orelse return error.NotFound;
        if (f.len > max) return error.TooLarge;
        return arena.dupe(u8, f);
    }
    fn target(ctx: *anyopaque, name: []const u8, max: u64, out: *std.Io.Writer) zpkg.tuf.FetchError!void {
        const r: *Repo = @ptrCast(@alignCast(ctx));
        const f = r.files.get(name) orelse return error.NotFound;
        if (f.len > max) return error.TooLarge;
        out.writeAll(f) catch return error.FetchFailed;
    }
};

pub fn clientOn(a: Allocator, disk: *CrashFs) Client {
    return .{ .arena = a, .fs = disk.fs(), .now = now, .config = .{ .arch = "x86_64" } };
}

/// A kernel that says yes, `left` times.
pub const Kernel = struct {
    left: usize = std.math.maxInt(usize),
    asked: usize = 0,
    /// It is one that never says anything.
    silent: bool = false,

    pub fn sound(k: *Kernel) Client.Sound {
        return .{ .ctx = k, .maps = maps, .silent = isSilent };
    }
    fn isSilent(ctx: *anyopaque, _: []const u8) bool {
        const k: *Kernel = @ptrCast(@alignCast(ctx));
        return k.silent;
    }
    fn maps(ctx: *anyopaque, _: []const u8) bool {
        const k: *Kernel = @ptrCast(@alignCast(ctx));
        k.asked += 1;
        if (k.left == 0) return false;
        k.left -= 1;
        return true;
    }
};
pub var says_yes: Kernel = .{};

/// The generations on the disk that can be gone back to, one line each.
pub fn whole(a: Allocator, c: *Client) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try c.fs.list(a, "zpkg/gen")) |e| {
        const db = c.databaseOf(try std.fmt.parseInt(u64, e.name, 10)) catch continue;
        for (db.packages) |p| {
            if ((try c.checkPackage(p)).len != 0) break;
        } else try out.append(a, e.name);
    }
    return out.items;
}

/// Downloads, generations without a database, and packages that no generation has.
pub fn leftovers(a: Allocator, c: *Client) !usize {
    var n = (try c.fs.list(a, "zpkg/dl")).len;
    var used: std.array_hash_map.String(void) = .empty;
    for (try c.fs.list(a, "zpkg/gen")) |e| {
        const db = c.databaseOf(try std.fmt.parseInt(u64, e.name, 10)) catch {
            n += 1;
            continue;
        };
        for (db.packages) |p| try used.put(a, p.store, {});
    }
    for (try c.fs.list(a, "zpkg/store")) |e| n += @intFromBool(!used.contains(e.name));
    return n;
}

/// "name version, name version" of the running generation.
pub fn names(a: Allocator, c: *Client) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ((try c.list()).packages) |p| try out.print(a, "{s}{s} {s}", .{ if (out.items.len == 0) "" else ", ", p.info.name, p.info.version });
    return out.items;
}

pub fn expectNames(want: []const u8, a: Allocator, c: *Client) !void {
    try testing.expectEqualStrings(want, try names(a, c));
    const bad = try c.verify();
    for (bad) |b| std.debug.print("{s}\n", .{b});
    try testing.expectEqual(0, bad.len);
}

pub fn read(c: *Client, path: []const u8) ![]const u8 {
    return try c.fs.readFile(c.arena, path, 1 << 20) orelse "(none)";
}

/// Through the link that programs are found by.
pub fn readLive(c: *Client, path: []const u8) ![]const u8 {
    const target = try c.fs.readLink(c.arena, zpkg.client.current_link);
    const at = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ target[1..], path });
    const to = try c.fs.readLink(c.arena, at);
    // Links in a generation go up to /zpkg and down into the store.
    const store = to[std.mem.indexOf(u8, to, "store/").?..];
    return read(c, try std.fmt.allocPrint(c.arena, "zpkg/{s}", .{store}));
}

pub const World = struct {
    arena: std.heap.ArenaAllocator,
    disk: CrashFs = undefined,
    repo: Repo = undefined,
    c: Client = undefined,

    pub fn start(w: *World, specs: []const Spec) !void {
        w.arena = .init(testing.allocator);
        errdefer w.arena.deinit();
        const a = w.arena.allocator();
        w.repo = try .init(a);
        try w.repo.publish(specs);
        w.disk = try .init(a);
        try w.disk.fs().mkdirNew("run");
        try w.disk.fs().mkdirNew("etc");
        w.c = clientOn(a, &w.disk);
        try w.c.setUp(w.repo.root);
    }
    pub fn end(w: *World) void {
        w.arena.deinit();
    }
    pub fn install(w: *World, texts: []const []const u8) !zpkg.client.Result {
        const a = w.arena.allocator();
        const r = try a.alloc(zpkg.client.Request, texts.len);
        for (texts, r) |t, *q| q.* = try .parse(t);
        var u = try w.c.refresh(w.repo.fetcher());
        return w.c.install(&u, r);
    }
    pub fn upgrade(w: *World) !zpkg.client.Result {
        var u = try w.c.refresh(w.repo.fetcher());
        return w.c.upgrade(&u);
    }
};

pub const lib1 = spec("libgreet", "1.0.0", &.{}, &.{.{ .path = "lib/greet", .content = "one" }});
pub const lib2 = spec("libgreet", "1.1.0", &.{}, &.{.{ .path = "lib/greet", .content = "two" }});
pub const lib3 = spec("libgreet", "2.0.0", &.{}, &.{.{ .path = "lib/greet", .content = "three" }});
pub const hello1 = spec("hello", "1.0.0", &.{.{ .name = "libgreet", .version = ">=1.0.0,<2.0.0" }}, &.{
    .{ .path = "bin/hello", .content = "hello 1", .mode = 0o755 },
    .{ .path = "etc/hello.conf", .content = "conf 1" },
    .{ .path = "etc/old.conf", .content = "old" },
});
pub const hello2 = spec("hello", "1.2.0", &.{.{ .name = "libgreet", .version = ">=1.1.0,<2.0.0" }}, &.{
    .{ .path = "bin/hello", .content = "hello 2", .mode = 0o755 },
    .{ .path = "etc/hello.conf", .content = "conf 2" },
});

// ---- system updates ----

/// What the loader does, with the code the loader uses. Returns the content of the kernel it starts.
pub fn boot(a: Allocator, c: *Client) ![]const u8 {
    const p: zpkg.slots.Pair = .{ .fs = c.fs, .path = state.path, .max = state.State.encoded_len, .fixed = state.file_size };
    const d = (try p.read(a)).?;
    var s = state.State.decode(d.payload).?;
    if (d.alone) s.or_higher = true;
    var b = s.boot();
    const k = b.start.kernel;
    var content = try c.fs.readFile(a, k.path, 1 << 20) orelse "";
    if (!std.mem.eql(u8, &zpkg.json.hexDigest(content), &std.fmt.bytesToHex(k.sha256, .lower))) {
        b = b.next.giveUp();
        content = try c.fs.readFile(a, b.start.kernel.path, 1 << 20) orelse "";
    }
    try p.write(a, &b.next.encode());
    try c.fs.removeTree(a, "run/zpkg", 3);
    return content;
}

pub const base1 = system("base", "1.0.0", &.{ .{ .path = "boot/kernel", .content = "kernel 1" }, .{ .path = "bin/init", .content = "init 1" }, .{ .path = "etc/motd", .content = "motd 1" } });
pub const base2 = system("base", "2.0.0", &.{ .{ .path = "boot/kernel", .content = "kernel 2" }, .{ .path = "bin/init", .content = "init 2" }, .{ .path = "etc/motd", .content = "motd 2" } });

/// Starts the machine until the loader has given the update up; one that never does is an error, not a loop.
pub fn untilGivenUp(a: Allocator, c: *Client) !void {
    for (0..state.max_tries + 1) |_| {
        if ((try c.loadState()).status != .trial) return;
        _ = try boot(a, c);
    }
    if ((try c.loadState()).status == .trial) return error.NeverGivenUp;
}

pub fn booted(w: *World) !void {
    try w.start(&.{base1});
    errdefer w.end();
    _ = try w.install(&.{"base"});
    try testing.expectEqualStrings("kernel 1", try boot(w.arena.allocator(), &w.c));
    _ = try w.c.activate();
    try w.repo.publish(&.{base2});
}

pub const due_conf = &@as([3000]u8, @splat('d'));

/// A machine whose last operation could not finish /etc because the disk is full. With `.trial` it was an
/// update's first start, and the update has been given up since.
pub fn dueOnFullDisk(w: *World, what: state.Status) !void {
    const files = [_]Item{ .{ .path = "etc/due.conf", .content = due_conf }, .{ .path = "boot/kernel", .content = "kernel 2" } };
    // Of the rooms that there may be, the first that lets the plan be written and not carried out.
    for (0..100) |step| {
        try booted(w);
        errdefer w.end();
        try w.repo.publish(&.{if (what == .trial) system("base", "3.0.0", &files) else spec("due", "1.0.0", &.{}, files[0..1])});
        if (what == .trial) {
            _ = try w.upgrade();
            _ = try boot(w.arena.allocator(), &w.c);
            try w.c.fs.mkdirAll("run/zpkg");
        } else {
            // Going back downloads nothing, so that nothing is freed on the way.
            _ = try w.install(&.{"due"});
            _ = try w.c.remove(&.{"due"});
        }
        w.disk.room = step * 100;
        const e: ?anyerror = if (what == .trial) if (w.c.activate()) |_| null else |e| e else if (w.c.rollback(null)) |_| null else |e| e;
        if (e != null and e.? != error.NoSpaceLeft) return e.?;
        if ((try w.c.loadState()).plan != 0) break;
        w.end();
    } else return error.NeverDue;
    w.disk.room = 0;
    if (what == .trial) try untilGivenUp(w.arena.allocator(), &w.c);
}
