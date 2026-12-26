//! Random lives of a machine: installs, upgrades, rollbacks, restarts, a person's edits in /etc; and at any
//! change to the disk the power fails, the disk is full or a write fails, during recovery too. Not built
//! on crashfs.zig: this disk keeps each sector, each length and each name on its own, in no order, and
//! what was never written reads as rubbish.
//!
//! `zig build test` takes a fixed number of lives; `zig build walk -- SECONDS [SEED]` goes on.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const vfs = zpkg.vfs;
const Error = vfs.Error;
const Allocator = std.mem.Allocator;
const Client = zpkg.client.Client;

const sector = 512;
const Names = std.array_hash_map.String(u32);

const Inode = struct {
    kind: vfs.Kind,
    mode: u16 = 0o755,
    target: []const u8 = "",
    data: []const u8 = "",
    names: Names = .empty,
    /// What a flush has made safe.
    safe_data: []const u8 = "",
    safe_names: Names = .empty,
};

/// One seed, step by step: `zig build walk -- 0 SEED`.
var trace = false;

const Fault = enum { none, power, full, broken };

pub const Disk = struct {
    a: Allocator,
    inodes: std.ArrayList(Inode) = .empty,
    random: std.Random,
    fault: Fault = .none,
    /// Changes and flushes until the fault.
    left: usize = 0,
    count: usize = 0,
    /// After `power` nothing works; after `full` only what needs no room.
    off: bool = false,
    full: bool = false,
    hit: bool = false,

    fn init(a: Allocator, random: std.Random) !Disk {
        var d: Disk = .{ .a = a, .random = random };
        try d.inodes.append(a, .{ .kind = .dir });
        return d;
    }

    fn copy(d: *Disk, a: Allocator) !Disk {
        var out: Disk = .{ .a = a, .random = d.random };
        for (d.inodes.items) |n| {
            var m = n;
            m.names = try n.names.clone(a);
            m.safe_names = try n.safe_names.clone(a);
            try out.inodes.append(a, m);
        }
        return out;
    }

    /// The machine is off and on again.
    fn restart(d: *Disk) !void {
        // Which way this disk leans: all, nothing or some of what was not flushed is there.
        const lean = d.random.uintLessThan(u8, 4);
        for (d.inodes.items) |*n| {
            const len = if (d.kept(lean)) n.data.len else n.safe_data.len;
            const out = try d.a.alloc(u8, len);
            var at: usize = 0;
            while (at < len) : (at += sector) {
                const part = out[at..@min(len, at + sector)];
                const from = if (d.kept(lean)) n.data else n.safe_data;
                if (at + part.len <= from.len) @memcpy(part, from[at..][0..part.len]) else d.random.bytes(part);
            }
            var names: Names = .empty;
            for ([_]Names{ n.names, n.safe_names }) |which| for (which.keys()) |name| {
                if (names.contains(name)) continue;
                const now = n.names.get(name);
                const safe = n.safe_names.get(name);
                const got = if (now == safe or d.kept(lean)) now else safe;
                if (got) |i| try names.put(d.a, name, i);
            };
            n.data = out;
            n.safe_data = out;
            n.names = names;
            n.safe_names = try names.clone(d.a);
        }
        if (d.inodes.items[0].names.get("run")) |i| {
            d.inodes.items[i].names = .empty;
            d.inodes.items[i].safe_names = .empty;
        }
        d.clear();
    }

    fn loseUnflushed(d: *Disk) !void {
        for (d.inodes.items) |*n| {
            n.data = n.safe_data;
            n.names = try n.safe_names.clone(d.a);
        }
    }

    fn kept(d: *Disk, lean: u8) bool {
        return switch (lean) {
            0 => true,
            1 => false,
            else => d.random.boolean(),
        };
    }

    fn clear(d: *Disk) void {
        d.fault = .none;
        d.off = false;
        d.full = false;
        d.hit = false;
        d.count = 0;
    }

    fn arm(d: *Disk, fault: Fault, left: usize) void {
        d.clear();
        d.fault = fault;
        d.left = left;
    }

    /// Called before each change; an error means that it does not happen, or half happens.
    fn step(d: *Disk, needs_room: bool) Error!void {
        if (d.off) return error.IoFailed;
        if (d.full and needs_room) return error.NoSpaceLeft;
        d.count += 1;
        if (d.fault == .none or d.hit) return;
        if (d.left > 0) {
            d.left -= 1;
            return;
        }
        d.hit = true;
        switch (d.fault) {
            .none => unreachable,
            .power => {
                d.off = true;
                return error.IoFailed;
            },
            .full => {
                d.full = true;
                if (needs_room) return error.NoSpaceLeft;
            },
            .broken => return error.IoFailed,
        }
    }

    fn look(d: *Disk, path: []const u8) Error!?u32 {
        var at: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            if (d.inodes.items[at].kind != .dir) return null;
            at = d.inodes.items[at].names.get(part) orelse return null;
        }
        return at;
    }

    fn parent(d: *Disk, path: []const u8) Error!u32 {
        const p = try d.look(vfs.parentOf(path)) orelse return error.FileNotFound;
        return if (d.inodes.items[p].kind == .dir) p else error.NotDir;
    }

    fn of(ctx: *anyopaque) *Disk {
        return @ptrCast(@alignCast(ctx));
    }

    fn make(ctx: *anyopaque, path: []const u8, inode: Inode) Error!u32 {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const p = try d.parent(path);
        const name = std.fs.path.basenamePosix(path);
        if (d.inodes.items[p].names.contains(name)) return error.PathAlreadyExists;
        const i: u32 = @intCast(d.inodes.items.len);
        const half = d.step(true);
        // A creation that fails may have happened.
        if (half) |_| {} else |e| if (e != error.IoFailed or d.random.boolean()) return e;
        try d.inodes.append(d.a, inode);
        try d.inodes.items[p].names.put(d.a, try d.a.dupe(u8, name), i);
        try half;
        return i;
    }

    fn mkdir(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .dir });
    }
    fn mkdirOwn(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .dir, .mode = 0o700 });
    }
    fn createNew(ctx: *anyopaque, path: []const u8, mode: u16) Error!vfs.Handle {
        return try make(ctx, path, .{ .kind = .file, .mode = mode });
    }
    fn symlink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        _ = try make(ctx, path, .{ .kind = .link, .target = try of(ctx).a.dupe(u8, target) });
    }
    fn open(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const i = try d.look(path) orelse return error.FileNotFound;
        return if (d.inodes.items[i].kind == .file) i else error.FileNotFound;
    }
    fn read(ctx: *anyopaque, h: vfs.Handle, offset: u64, buf: []u8) Error!usize {
        const data = of(ctx).inodes.items[@intCast(h)].data;
        if (offset >= data.len) return 0;
        const from = data[@intCast(offset)..];
        // Short reads are allowed.
        const n = @min(buf.len, from.len, 700);
        @memcpy(buf[0..n], from[0..n]);
        return n;
    }
    fn write(ctx: *anyopaque, h: vfs.Handle, offset: u64, bytes: []const u8) Error!void {
        const d = of(ctx);
        const n = &d.inodes.items[@intCast(h)];
        const ok = d.step(offset + bytes.len > n.data.len);
        const some = if (ok) |_| bytes.len else |_| d.random.uintAtMost(usize, bytes.len);
        const at: usize = @intCast(offset);
        const out = try d.a.alloc(u8, @max(n.data.len, at + some));
        @memset(out, 0);
        @memcpy(out[0..n.data.len], n.data);
        @memcpy(out[at..][0..some], bytes[0..some]);
        n.data = out;
        return ok;
    }
    fn setLen(ctx: *anyopaque, h: vfs.Handle, len: u64) Error!void {
        const d = of(ctx);
        try d.step(false);
        const n = &d.inodes.items[@intCast(h)];
        const out = try d.a.alloc(u8, @intCast(len));
        @memset(out, 0);
        const same = @min(out.len, n.data.len);
        @memcpy(out[0..same], n.data[0..same]);
        n.data = out;
    }
    fn sync(ctx: *anyopaque, h: vfs.Handle) Error!void {
        const d = of(ctx);
        try d.step(false);
        const n = &d.inodes.items[@intCast(h)];
        n.safe_data = n.data;
    }
    fn close(_: *anyopaque, _: vfs.Handle) void {}
    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const d = of(ctx);
        const i = try d.look(path) orelse return error.FileNotFound;
        try d.step(false);
        const n = &d.inodes.items[i];
        n.safe_names = try n.names.clone(d.a);
    }
    /// No more than is promised: the names in these folders. Nothing may count on the rest.
    fn syncAll(ctx: *anyopaque, folders: []const []const u8) Error!void {
        const d = of(ctx);
        try d.step(false);
        for (folders) |f| {
            const n = &d.inodes.items[try d.look(f) orelse continue];
            n.safe_names = try n.names.clone(d.a);
        }
    }
    fn readLink(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]const u8 {
        const d = of(ctx);
        const i = try d.look(path) orelse return error.FileNotFound;
        if (d.inodes.items[i].kind != .link) return error.FileNotFound;
        return a.dupe(u8, d.inodes.items[i].target);
    }
    fn replaceLink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        unlink(ctx, path) catch |e| if (e != error.FileNotFound) return e;
        return symlink(ctx, target, path);
    }
    fn lstat(ctx: *anyopaque, path: []const u8) Error!?vfs.Stat {
        const d = of(ctx);
        if (d.off) return error.IoFailed;
        const n = d.inodes.items[try d.look(path) orelse return null];
        return .{ .kind = n.kind, .size = n.data.len, .mode = n.mode };
    }
    fn list(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]vfs.Entry {
        const d = of(ctx);
        const n = d.inodes.items[try d.look(path) orelse return error.FileNotFound];
        if (n.kind != .dir) return error.NotDir;
        const out = try a.alloc(vfs.Entry, n.names.count());
        for (n.names.keys(), n.names.values(), out) |name, i, *e| e.* = .{ .name = name, .kind = d.inodes.items[i].kind };
        return out;
    }
    fn take(ctx: *anyopaque, path: []const u8, dir: bool) Error!void {
        const d = of(ctx);
        const p = try d.parent(path);
        const name = std.fs.path.basenamePosix(path);
        const n = d.inodes.items[d.inodes.items[p].names.get(name) orelse return error.FileNotFound];
        if (dir != (n.kind == .dir)) return if (dir) error.NotDir else error.IsDir;
        if (dir and n.names.count() != 0) return error.DirNotEmpty;
        try d.step(false);
        _ = d.inodes.items[p].names.orderedRemove(name);
    }
    fn unlink(ctx: *anyopaque, path: []const u8) Error!void {
        return take(ctx, path, false);
    }
    fn rmdir(ctx: *anyopaque, path: []const u8) Error!void {
        return take(ctx, path, true);
    }

    pub fn fs(d: *Disk) vfs.Fs {
        return .{ .ctx = d, .vtable = &.{ .mkdir = mkdir, .createNew = createNew, .openWrite = open, .openRead = open, .read = read, .write = write, .setLen = setLen, .sync = sync, .close = close, .symlink = symlink, .readLink = readLink, .replaceLink = replaceLink, .lstat = lstat, .list = list, .unlink = unlink, .rmdir = rmdir, .syncDir = syncDir, .syncAll = syncAll, .mkdirOwn = mkdirOwn } };
    }
};

const universe = [_]world.Spec{
    world.lib1,                                                                                                                                                                                                                          world.hello1,                                                                                                                                                                                  world.base1,                                                                                                                                                                                                                      world.lib2, world.hello2, world.base2, world.lib3,
    world.spec("edit", "1.0.0", &.{.{ .name = "libgreet", .version = "*" }}, &.{ .{ .path = "bin/edit", .content = "e1", .mode = 0o755 }, .{ .path = "etc/edit/main", .content = "a" }, .{ .path = "etc/edit/more", .content = "b" } }), world.spec("edit", "1.1.0", &.{}, &.{ .{ .path = "bin/edit", .content = &@as([1800]u8, @splat('e')), .mode = 0o755 }, .{ .path = "etc/edit/main", .content = &@as([1500]u8, @splat('c')) } }), world.system("base", "3.0.0", &.{ .{ .path = "boot/kernel", .content = "kernel 3" }, .{ .path = "bin/init", .content = "init 3" }, .{ .path = "etc/motd", .content = "motd 3" }, .{ .path = "etc/issue", .content = "issue" } }),
};
const conf = [_][]const u8{ "etc/hello.conf", "etc/old.conf", "etc/motd", "etc/issue", "etc/edit/main", "etc/edit/more" };

const Op = union(enum) { install: []const u8, remove: []const u8, upgrade, rollback, back_to: u64, confirm, collect, activate };

fn perform(op: Op, c: *Client, repo: *world.Repo) !void {
    switch (op) {
        .install => |name| {
            _ = try c.freeLeftovers();
            var u = try c.refresh(repo.fetcher());
            _ = try c.install(&u, &.{.{ .name = name }});
        },
        .remove => |name| _ = try c.remove(&.{name}),
        .upgrade => {
            _ = try c.freeLeftovers();
            var u = try c.refresh(repo.fetcher());
            _ = try c.upgrade(&u);
        },
        .rollback => _ = try c.rollback(null),
        .back_to => |n| _ = try c.rollback(n),
        .confirm => _ = try c.confirm(),
        .collect => _ = try c.collect(),
        .activate => _ = try c.activate(),
    }
}

const Machine = struct {
    a: Allocator,
    disk: *Disk,
    loader: bool,
    /// Whether the kernel vouches for the filesystem.
    sound: bool = false,

    fn client(m: Machine) Client {
        return .{ .arena = m.a, .fs = m.disk.fs(), .now = world.now, .config = .{ .arch = "x86_64", .has_loader = m.loader }, .sound = if (m.sound) world.says_yes.sound() else null };
    }

    /// Power on: the loader, then zpkg-init. The power may fail there too.
    fn start(m: Machine, faults: bool) !void {
        const r = m.disk.random;
        while (true) {
            try m.disk.restart();
            if (faults and r.uintLessThan(u8, 3) == 0) m.disk.arm(.power, r.uintLessThan(usize, 30));
            var c = m.client();
            if (m.loader) m.load(&c) catch |e| if (m.disk.off) continue else return e;
            _ = c.activate() catch |e| if (m.disk.off) continue else return e;
            if (m.disk.off) continue;
            m.disk.clear();
            return;
        }
    }

    /// As boot.zig does it. A generation without a kernel starts the loader's own.
    fn load(m: Machine, c: *Client) !void {
        const state = zpkg.state;
        const p: zpkg.slots.Pair = .{ .fs = c.fs, .path = state.path, .max = state.State.encoded_len, .fixed = state.file_size };
        const d = (try p.read(m.a)).?;
        var s = state.State.decode(d.payload).?;
        if (d.alone) s.or_higher = true;
        const b = s.boot();
        const k = b.start.kernel;
        if (k.path.len != 0) {
            const image = try c.fs.readFile(m.a, k.path, 1 << 20) orelse return if (m.disk.off) error.IoFailed else error.NoKernel;
            if (!std.mem.eql(u8, &zpkg.json.hexDigest(image), &std.fmt.bytesToHex(k.sha256, .lower))) return error.WrongKernel;
        }
        try p.write(m.a, &b.next.encode());
    }

    fn seen(m: Machine) ![]const u8 {
        var c = m.client();
        return world.names(m.a, &c);
    }
};

const Life = struct {
    a: Allocator,
    repo: world.Repo,
    m: Machine,
    edited: std.array_hash_map.String([]const u8) = .empty,
    /// A person removed these: whether they are there is not this test's business.
    unknown: std.array_hash_map.String(void) = .empty,
    /// Every generation that a state has named, by its number, and its database.
    committed: std.array_hash_map.Auto(u64, []const u8) = .empty,

    /// What always holds once a machine has settled.
    fn check(l: *Life) !void {
        var c = l.m.client();
        const bad = try c.verify();
        for (bad) |b| std.debug.print("{s}\n", .{b});
        if (bad.len != 0) return error.Damaged;
        const s = try c.loadState();
        if (s.plan != 0) return error.PlanLeft;
        if (s.config != s.live().number) return error.OtherConfiguration;
        const link = try c.fs.readLink(l.a, zpkg.client.current_link);
        if (!std.mem.eql(u8, link, try std.fmt.allocPrint(l.a, "/zpkg/gen/{d}/tree", .{s.live().number}))) return error.OtherLink;
        for ([_]u64{ s.target.number, s.good.number, s.booted, s.failed, s.config }) |g| if (g != 0) {
            const text = try c.fs.readFile(l.a, try std.fmt.allocPrint(l.a, "zpkg/gen/{d}/db.json", .{g}), 1 << 20) orelse continue;
            const had = try l.committed.getOrPut(l.a, g);
            if (!had.found_existing) had.value_ptr.* = text;
            if (!std.mem.eql(u8, had.value_ptr.*, text)) return error.NumberGivenTwice;
        };
        const db = try c.list();
        for (conf) |path| {
            const got = try world.read(&c, path);
            if (l.edited.get(path)) |mine| {
                if (!std.mem.eql(u8, got, mine)) return error.EditLost;
                continue;
            }
            if (l.unknown.contains(path)) continue;
            var want: []const u8 = "(none)";
            for (universe) |u| for (u.files) |f| if (std.mem.eql(u8, f.path, path)) {
                const p = db.find(u.info.name) orelse continue;
                if (std.mem.eql(u8, p.info.version, u.info.version)) want = f.content;
            };
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("{s}: {s}, not {s}\n", .{ path, got[0..@min(got.len, 40)], want[0..@min(want.len, 40)] });
                return error.WrongConfiguration;
            }
        }
    }

    fn step(l: *Life, n: usize) !void {
        const r = l.m.disk.random;
        const packages = [_][]const u8{ "hello", "libgreet", "base", "edit" };
        switch (r.uintLessThan(u8, 12)) {
            0 => return l.m.start(true),
            1 => {
                const path = conf[r.uintLessThan(usize, conf.len)];
                const fs = l.m.disk.fs();
                if (try fs.lstat(path) == null) return;
                try fs.unlink(path);
                _ = l.edited.orderedRemove(path);
                try l.unknown.put(l.a, path, {});
                if (r.boolean()) {
                    const mine = try std.fmt.allocPrint(l.a, "mine {d}", .{n});
                    try fs.writeNew(path, 0o600, mine);
                    try l.edited.put(l.a, path, mine);
                }
                return fs.syncDir(vfs.parentOf(path));
            },
            else => {},
        }
        const name = packages[r.uintLessThan(usize, packages.len)];
        var c0 = l.m.client();
        const op: Op = switch (r.uintLessThan(u8, 16)) {
            0...4 => .{ .install = name },
            5, 6 => .{ .remove = name },
            7...9 => .upgrade,
            10 => .rollback,
            11 => .{ .back_to = 1 + r.uintLessThan(u64, (try c0.loadState()).target.number) },
            12, 13 => .confirm,
            14 => .collect,
            else => .activate,
        };
        errdefer std.debug.print("step {d}: {t}\n", .{ n, op });

        // The same without a fault, on a copy.
        var other = try l.m.disk.copy(l.a);
        const twin: Machine = .{ .a = l.a, .disk = &other, .loader = l.m.loader, .sound = l.m.sound };
        const before = try twin.seen();
        const may_before = try startable(twin);
        // What is not flushed may be lost: then it is as before that.
        var lost = try l.m.disk.copy(l.a);
        try lost.loseUnflushed();
        const may_lost = try startable(.{ .a = l.a, .disk = &lost, .loader = l.m.loader });
        var c1 = twin.client();
        const fine = if (perform(op, &c1, &l.repo)) |_| true else |e| if (refusal(op, e)) false else return e;
        const changes = other.count;
        const after = try twin.seen();
        const may_after = try startable(twin);

        // Only gc takes away what can be gone back to.
        var c4 = l.m.client();
        const whole = if (op == .collect) &.{} else try world.whole(l.a, &c4);

        const fault: Fault = if (r.uintLessThan(u8, 3) == 0) .none else r.enumValue(Fault);
        l.m.disk.arm(fault, r.uintAtMost(usize, changes));
        var c = l.m.client();
        const done = if (perform(op, &c, &l.repo)) |_| true else |e| if (l.m.disk.hit or refusal(op, e)) false else return e;
        const hit = l.m.disk.hit;
        var collected = op == .collect;
        // On a disk that stays full a person runs gc, and the power may fail there too.
        if (l.m.disk.full and r.boolean()) {
            l.m.disk.hit = false;
            l.m.disk.fault = if (r.boolean()) .power else .none;
            l.m.disk.left = r.uintLessThan(usize, 40);
            var c3 = l.m.client();
            _ = c3.collect() catch |e| if (!l.m.disk.off) return e;
            collected = true;
        }
        const off = l.m.disk.off;
        l.m.disk.clear();
        if (!hit and done != fine) return error.OtherOutcome;
        if (off) try l.m.start(true) else {
            var c2 = l.m.client();
            // Somebody edits a file while configuration waits.
            const due = try c2.configDue(try c2.loadState()) == .yes and r.boolean();
            const path = conf[r.uintLessThan(usize, conf.len)];
            const mine = try std.fmt.allocPrint(l.a, "meanwhile {d}", .{n});
            const fs = l.m.disk.fs();
            if (due) {
                if (try fs.lstat(path) != null) try fs.unlink(path);
                try fs.mkdirAll(vfs.parentOf(path));
                try fs.writeNew(path, 0o600, mine);
                try fs.syncDir(vfs.parentOf(path));
                _ = l.unknown.orderedRemove(path);
            }
            _ = try c2.activate();
            if (due) {
                if (std.mem.eql(u8, mine, try world.read(&c2, path))) try l.edited.put(l.a, path, mine) else {
                    _ = l.edited.orderedRemove(path);
                    for (c2.saved.items) |s| {
                        if (std.mem.eql(u8, s.path, path) and std.mem.eql(u8, mine, try world.read(&c2, s.copy))) break;
                    } else return error.EditLost;
                }
            }
        }
        const got = try l.m.seen();
        // A restart may start the update, or give it up.
        const known = std.mem.eql(u8, got, before) or std.mem.eql(u8, got, after) or
            (off and (may_before.has(got) or may_after.has(got) or may_lost.has(got)));
        const settled = !hit and !std.mem.eql(u8, got, after);
        if (!known or settled or (done and !off and !std.mem.eql(u8, got, after))) {
            std.debug.print("before {s}\nafter {s}\ngot {s}\n", .{ before, after, got });
            return error.NeitherOldNorNew;
        }
        if (trace) {
            const t = try c0.loadState();
            std.debug.print("{d}: {t} {t} at {d} of {d}, hit {}, done {}: {s} | target {d} good {d} booted {d} config {d} plan {d} {t}\n", .{ n, op, fault, l.m.disk.left, changes, hit, done, got, t.target.number, t.good.number, t.booted, t.config, t.plan, t.status });
        }
        try l.check();
        if (collected) return;
        c4 = l.m.client();
        const still = try world.whole(l.a, &c4);
        for (whole) |g| {
            // One that was written and never committed is a leftover.
            if (!l.committed.contains(try std.fmt.parseInt(u64, g, 10))) continue;
            for (still) |h| {
                if (std.mem.eql(u8, g, h)) break;
            } else return error.GenerationLost;
        }
    }

    /// What a restart may come up with: the target, or after enough failed starts the good one.
    const Startable = struct {
        target: []const u8,
        good: ?[]const u8,
        fn has(s: Startable, got: []const u8) bool {
            return std.mem.eql(u8, got, s.target) or (s.good != null and std.mem.eql(u8, got, s.good.?));
        }
    };
    fn startable(m: Machine) !Startable {
        var c = m.client();
        const s = try c.loadState();
        return .{
            .target = try namesOf(m.a, &c, s.target),
            .good = if (s.status == .trial) try namesOf(m.a, &c, s.good) else null,
        };
    }
    fn namesOf(a: Allocator, c: *Client, g: zpkg.state.Generation) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for ((try c.loadDatabase(g)).packages) |p| try out.print(a, "{s}{s} {s}", .{ if (out.items.len == 0) "" else ", ", p.info.name, p.info.version });
        return out.items;
    }

    fn refusal(op: Op, e: anyerror) bool {
        return switch (e) {
            // A generation that an interrupted operation left half made.
            error.DatabaseDamaged => op == .back_to,
            error.UpdatePending, error.NoUpdatePending, error.NotBootedYet, error.LoaderNotSeen, error.NoSuchGeneration, error.NotInstalled, error.StillNeeded, error.Unsatisfiable => true,
            else => false,
        };
    }
};

pub fn life(gpa: Allocator, seed: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var disk: Disk = try .init(a, r);
    var l: Life = .{ .a = a, .repo = try .init(a), .m = .{ .a = a, .disk = &disk, .loader = r.boolean(), .sound = r.boolean() } };
    var published: usize = 1 + r.uintLessThan(usize, 4);
    try l.repo.publish(universe[0..published]);
    try disk.fs().mkdirNew("run");
    try disk.fs().mkdirNew("etc");
    try disk.fs().syncDir("");
    var c = l.m.client();
    try c.setUp(l.repo.root);
    try l.m.start(false);
    for (0..20) |n| {
        if (published < universe.len and r.uintLessThan(u8, 3) == 0) {
            try l.repo.publish(universe[published .. published + 1]);
            published += 1;
        }
        try l.step(n);
    }
}

test "a slot that was written but never flushed is not relied on" {
    for (0..200) |seed| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var d: Disk = try .init(a, prng.random());
        const p: zpkg.slots.Pair = .{ .fs = d.fs(), .path = "s", .max = 2000 };
        for ([_][]const u8{ "one", "two" }) |t| try p.write(a, t);
        // Ended by a signal between the write and the flush.
        var probe = try d.copy(a);
        const q: zpkg.slots.Pair = .{ .fs = probe.fs(), .path = "s", .max = 2000 };
        try q.write(a, "three");
        d.arm(.power, probe.count - 1);
        try std.testing.expectError(error.IoFailed, p.write(a, "three"));
        d.clear();
        try std.testing.expectEqualStrings("three", (try p.read(a)).?.payload);
        // The next one loses power somewhere.
        d.arm(.power, seed % 3);
        p.write(a, "four") catch {};
        try d.restart();
        const got = try p.read(a) orelse return error.BothLost;
        for ([_][]const u8{ "two", "three", "four" }) |t| {
            if (std.mem.eql(u8, got.payload, t)) break;
        } else return error.Unexpected;
    }
}

test "what a slot was given lasts from then on, also in a file that had to be made" {
    for (0..200) |seed| for ([_]usize{ 1, 2, 4 }) |writes| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var d: Disk = try .init(a, prng.random());
        const p: zpkg.slots.Pair = .{ .fs = d.fs(), .path = "s", .max = 2000 };
        const texts = [_][]const u8{ "one", "two", "three", "four" };
        for (texts[0..writes]) |t| try p.write(a, t);
        if (writes == 4) {
            try d.fs().unlink("s.0");
            try d.fs().syncDir("");
            try p.write(a, "last");
        }
        // Nothing more is written.
        d.arm(.power, 0);
        try std.testing.expectError(error.IoFailed, d.fs().mkdir("x"));
        try d.restart();
        const last = if (writes == 4) "last" else texts[writes - 1];
        try std.testing.expectEqualStrings(last, (try p.read(a) orelse return error.BothLost).payload);
    };
}

test "a slot's file that was lost and made again has a name that lasts" {
    for (0..200) |seed| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var d: Disk = try .init(a, prng.random());
        const p: zpkg.slots.Pair = .{ .fs = d.fs(), .path = "s", .max = 2000 };
        for ([_][]const u8{ "one", "two", "three", "four" }) |t| try p.write(a, t);
        try d.fs().unlink("s.0");
        try d.fs().syncDir("");
        // Ended after the file was flushed and before its name was.
        var probe = try d.copy(a);
        const q: zpkg.slots.Pair = .{ .fs = probe.fs(), .path = "s", .max = 2000 };
        try q.write(a, "five");
        d.arm(.power, probe.count - 1);
        try std.testing.expectError(error.IoFailed, p.write(a, "five"));
        d.clear();
        try std.testing.expectEqualStrings("five", (try p.read(a)).?.payload);
        // The next one loses power somewhere.
        d.arm(.power, seed % 4);
        p.write(a, "six") catch {};
        try d.restart();
        const got = try p.read(a) orelse return error.BothLost;
        for ([_][]const u8{ "four", "five", "six" }) |t| {
            if (std.mem.eql(u8, got.payload, t)) break;
        } else return error.Unexpected;
    }
}

test "what is carried on with after an error is as safe as what had none" {
    const edit = universe[7..8];
    for ([_]Op{ .{ .install = "edit" }, .{ .remove = "edit" } }) |op| {
        var at: usize = 0;
        while (true) : (at += 1) {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var prng: std.Random.DefaultPrng = .init(at);
            var disk: Disk = try .init(a, prng.random());
            var l: Life = .{ .a = a, .repo = try .init(a), .m = .{ .a = a, .disk = &disk, .loader = false } };
            errdefer std.debug.print("{t}, step {d}\n", .{ op, at });
            try l.repo.publish(universe[0..1]);
            try l.repo.publish(edit);
            for ([_][]const u8{ "run", "etc" }) |d| try disk.fs().mkdirNew(d);
            try disk.fs().syncDir("");
            var c = l.m.client();
            try c.setUp(l.repo.root);
            if (op == .remove) try perform(.{ .install = "edit" }, &c, &l.repo);
            disk.arm(.broken, at);
            c = l.m.client();
            perform(op, &c, &l.repo) catch {};
            const hit = disk.hit;
            disk.clear();
            c = l.m.client();
            _ = try c.activate();
            try disk.loseUnflushed();
            try l.m.start(false);
            try l.check();
            if (!hit) break;
        }
    }
}

test "after a change whose flush failed, /etc is not touched before the state is safe" {
    const edit = universe[7..8];
    for ([_]Op{ .{ .install = "edit" }, .{ .remove = "edit" } }) |op| {
        var at: usize = 0;
        var failed = true;
        while (failed) : (at += 1) {
            var k: usize = 0;
            var cut = true;
            while (cut) : (k += 1) {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var prng: std.Random.DefaultPrng = .init(at);
                var disk: Disk = try .init(a, prng.random());
                var l: Life = .{ .a = a, .repo = try .init(a), .m = .{ .a = a, .disk = &disk, .loader = false } };
                errdefer std.debug.print("{t}, step {d}, power at {d} of activate\n", .{ op, at, k });
                try l.repo.publish(universe[0..1]);
                try l.repo.publish(edit);
                for ([_][]const u8{ "run", "etc" }) |d| try disk.fs().mkdirNew(d);
                try disk.fs().syncDir("");
                var c = l.m.client();
                try c.setUp(l.repo.root);
                if (op == .remove) try perform(.{ .install = "edit" }, &c, &l.repo);
                disk.arm(.broken, at);
                c = l.m.client();
                perform(op, &c, &l.repo) catch {};
                failed = disk.hit;
                disk.arm(.power, k);
                c = l.m.client();
                _ = c.activate() catch |e| if (!disk.hit) return e;
                cut = disk.hit;
                disk.clear();
                try disk.loseUnflushed();
                try l.m.start(false);
                try l.check();
            }
        }
        try std.testing.expect(at > 20);
    }
}

test "gc after a flush that failed deletes nothing that the state before it needs" {
    for (0..60) |back| for (0..8) |seed| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var disk: Disk = try .init(a, prng.random());
        var l: Life = .{ .a = a, .repo = try .init(a), .m = .{ .a = a, .disk = &disk, .loader = false } };
        errdefer std.debug.print("{d} from the end, seed {d}\n", .{ back, seed });
        try l.repo.publish(universe[0..1]);
        try l.repo.publish(universe[7..8]);
        for ([_][]const u8{ "run", "etc" }) |d| try disk.fs().mkdirNew(d);
        try disk.fs().syncDir("");
        var c = l.m.client();
        try c.setUp(l.repo.root);
        // How many changes the installation takes, on a copy.
        var probe = try disk.copy(a);
        var other: Machine = l.m;
        other.disk = &probe;
        const before = probe.count;
        c = other.client();
        try perform(.{ .install = "edit" }, &c, &l.repo);
        const changes = probe.count - before;
        if (back >= changes) break;

        disk.arm(.broken, changes - 1 - back);
        c = l.m.client();
        perform(.{ .install = "edit" }, &c, &l.repo) catch {};
        disk.clear();
        c = l.m.client();
        _ = try c.collect();
        try disk.restart();
        try l.m.start(false);
        try l.check();
    };
}

test "lives of 400 machines, with power cuts, full disks and failed writes" {
    for (0..400) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try life(std.testing.allocator, seed);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(i64, args[1], 10) else 60;
    const first = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1 << 32;
    const clock: std.Io.Clock = .awake;
    const start = clock.now(init.io).nanoseconds;
    var seed = first;
    if (seconds == 0) {
        trace = true;
        return life(init.gpa, seed);
    }
    while (@divFloor(clock.now(init.io).nanoseconds - start, std.time.ns_per_s) < seconds) : (seed += 1) {
        life(init.gpa, seed) catch |e| {
            std.debug.print("seed {d}: {t}\n", .{ seed, e });
            return e;
        };
    }
    std.debug.print("{d} lives from seed {d}, clean\n", .{ seed - first, first });
}
