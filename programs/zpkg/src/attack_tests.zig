//! An auditor's cases about full disks and leftovers, of 26 Dec 2026. Each says what has to hold. The first five
//! and the last are red on 39e5c407: they are findings. The others are green, and kill mutants that every suite had let live.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const testing = std.testing;
const World = world.World;
const spec = world.spec;

fn generations(w: *World) !usize {
    return (try w.c.fs.list(w.arena.allocator(), "zpkg/gen")).len;
}
fn stores(w: *World) !usize {
    return (try w.c.fs.list(w.arena.allocator(), "zpkg/store")).len;
}
fn broken(w: *World, n: u64) !void {
    const dir = try std.fmt.allocPrint(w.arena.allocator(), "zpkg/gen/{d}", .{n});
    try w.c.fs.mkdirNew(dir);
    try w.c.fs.writeNew(try std.fmt.allocPrint(w.arena.allocator(), "{s}/db.json", .{dir}), 0o644, "{\"format\":1,\"num");
}

test "attack: an operation that a full disk ends before the commit takes back all it wrote" {
    // Many files are installed: then a generation takes more room than a small package's download.
    const many = comptime files: {
        @setEvalBranchQuota(200_000);
        var f: [150]world.Item = undefined;
        for (&f, 0..) |*i, n| i.* = .{ .path = std.fmt.comptimePrint("lib/{d}", .{n}), .content = "x" };
        const out = f;
        break :files &out;
    };
    var bad: usize = 0;
    var first: usize = 0;
    var room: usize = 9000;
    while (true) : (room += 48) {
        var w: World = .{ .arena = undefined };
        try w.start(&.{spec("many", "1.0.0", &.{}, many)});
        defer w.end();
        _ = try w.install(&.{"many"});
        try w.repo.publish(&.{spec("new", "1.0.0", &.{}, &.{ .{ .path = "bin/new", .content = &@as([600]u8, @splat('s')) }, .{ .path = "etc/new.conf", .content = "c" } })});
        w.disk.room = room;
        const before = try w.c.loadState();
        if (w.install(&.{"new"})) |_| break else |e| try testing.expectEqual(error.NoSpaceLeft, e);
        if ((try w.c.loadState()).target.number == before.target.number and (try generations(&w) != 2 or try stores(&w) != 1)) {
            if (bad == 0) first = room;
            bad += 1;
        }
    }
    errdefer std.debug.print("{d} sizes of disk, from {d}; room enough: {d}\n", .{ bad, first, room });
    try testing.expectEqual(0, bad);
}

test "attack: an operation that fails each time does not leave a package each time" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    // The installed package's own list is damaged, and the upgrade would replace it.
    const at = try std.fmt.allocPrint(a, "zpkg/store/{s}/.zpkg/manifest.json", .{(try w.c.list()).packages[0].store});
    const h = try w.c.fs.openWrite(at);
    try w.c.fs.write(h, 0, "x");
    try w.repo.publish(&.{world.lib2});
    w.c.sound = world.says_yes.sound();
    for (0..5) |_| {
        _ = try w.c.freeLeftovers();
        try testing.expectError(error.DatabaseDamaged, w.upgrade());
    }
    try testing.expect(try stores(&w) <= 2);
}

test "attack: gc after an update that was given up leaves the running system its own configuration" {
    var w: World = .{ .arena = undefined };
    try world.dueOnFullDisk(&w, .trial);
    defer w.end();
    _ = w.c.activate() catch {}; // the start after it was given up
    // What gc finds to delete is enough.
    w.disk.room = std.math.maxInt(usize);
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, &@as([9000]u8, @splat('x')));
    w.disk.room = 0;
    _ = try w.c.collect();
    const s = try w.c.loadState();
    try testing.expect(s.plan != 0 or w.c.configuration_due or s.config == s.live().number);
}

test "attack: leftovers go by themselves although gc has made a number free that was given up" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    for (0..4) |_| _ = try world.boot(a, &w.c);
    _ = try w.c.activate();
    const s = try w.c.loadState();
    try testing.expect(s.failed > s.target.number and s.status == .confirmed);
    _ = try w.c.collect();
    // The next upgrade is cut off while it writes its generation, which does not get that number again.
    try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{s.failed})) == null);
    var probe = try w.disk.settle(a);
    var c = world.clientOn(a, &probe);
    var u = try c.refresh(w.repo.fetcher());
    _ = try c.upgrade(&u);
    try testing.expect((try c.loadState()).target.number > s.failed);
    try broken(&w, (try c.loadState()).target.number);
    try w.c.fs.writeNew("zpkg/dl/1.zpk", 0o600, "half");
    w.c.sound = world.says_yes.sound();
    const n = try w.c.freeLeftovers();
    errdefer std.debug.print("{d} deleted; said: {s}\n", .{ n, w.c.left_alone });
    try testing.expectEqual(2, n);
}

test "attack: leftovers go by themselves after a gc that was cut off" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{world.lib2});
    _ = try w.upgrade();
    var stuck: usize = 0;
    var cuts: usize = 0;
    while (true) : (cuts += 1) {
        var d = try w.disk.settle(a);
        d.budget = cuts;
        var c = world.clientOn(a, &d);
        const over = if (c.collect()) |_| true else |_| false;
        var after = try d.settle(a);
        c = world.clientOn(a, &after);
        try c.fs.writeNew("zpkg/dl/1.zpk", 0o600, "half");
        c.sound = world.says_yes.sound();
        if (try c.freeLeftovers() == 0) {
            if (stuck == 0) std.debug.print("cut {d}: {s}\n", .{ cuts, c.left_alone });
            stuck += 1;
        }
        if (over) break;
    }
    errdefer std.debug.print("{d} of {d} cuts\n", .{ stuck, cuts });
    try testing.expectEqual(0, stuck);
}

test "attack: names that are numbers in another spelling, and things of another kind, stay" {
    // What is there besides, and whether the three real leftovers may go nevertheless.
    const cases = [_]struct { []const u8, zpkg.vfs.Kind, bool }{
        .{ "zpkg/dl/8.zpk", .dir, true },                     .{ "zpkg/dl/08.zpk", .file, true },
        .{ "zpkg/dl/+8.zpk", .file, true },                   .{ "zpkg/dl/1_0.zpk", .file, true },
        .{ "zpkg/dl/18446744073709551616.zpk", .file, true }, .{ "zpkg/dl/.zpk", .file, true },
        .{ "zpkg/store/08-x-1.0.0", .dir, true },             .{ "zpkg/store/+8-x-1.0.0", .dir, true },
        .{ "zpkg/store/8", .dir, true },                      .{ "zpkg/store/8-x-1.0.0", .file, true },
        .{ "zpkg/gen/08", .dir, false },                      .{ "zpkg/gen/+8", .dir, false },
        .{ "zpkg/gen/0", .dir, false },                       .{ "zpkg/gen/8", .file, false },
        .{ "zpkg/gen/8", .link, false },                      .{ "zpkg/gen/18446744073709551616", .dir, false },
    };
    for (cases) |case| {
        const path, const kind, const goes = case;
        errdefer std.debug.print("{s}, {t}\n", .{ path, kind });
        var w: World = .{ .arena = undefined };
        try w.start(&.{world.lib1});
        defer w.end();
        _ = try w.install(&.{"libgreet"});
        const fs = w.c.fs;
        try fs.writeNew("zpkg/dl/7.zpk", 0o600, "half");
        try fs.mkdirNew("zpkg/store/7-new-1.0.0");
        try broken(&w, 9);
        switch (kind) {
            .dir => try fs.mkdirNew(path),
            .link => try fs.symlink("../../etc", path),
            else => try fs.writeNew(path, 0o600, "mine"),
        }
        w.c.sound = world.says_yes.sound();
        try testing.expectEqual(@as(usize, if (goes) 3 else 0), try w.c.freeLeftovers());
        try testing.expectEqual(kind, (try fs.lstat(path)).?.kind);
        try testing.expectEqual(goes, w.c.left_alone.len == 0);
    }
}

test "attack: nothing goes where a folder or a database is a link or of another kind" {
    for ([_][]const u8{ "zpkg", "zpkg/gen", "zpkg/gen/9/db.json", "a folder", "too long" }) |what| {
        errdefer std.debug.print("{s}\n", .{what});
        var w: World = .{ .arena = undefined };
        try w.start(&.{world.lib1});
        defer w.end();
        const a = w.arena.allocator();
        _ = try w.install(&.{"libgreet"});
        const fs = w.c.fs;
        try fs.writeNew("zpkg/dl/7.zpk", 0o600, "half");
        try fs.mkdirNew("zpkg/gen/9");
        const db = "zpkg/gen/9/db.json";
        if (std.mem.eql(u8, what, "a folder")) {
            try fs.mkdirNew(db);
        } else if (std.mem.eql(u8, what, "too long")) {
            try fs.writeNew(db, 0o644, try a.alloc(u8, zpkg.limits.max_db + 1));
        } else if (std.mem.eql(u8, what, db)) {
            try fs.symlink("../../../etc/none", db);
        } else {
            // The same things, one name further.
            const names = &w.disk.nodes.items[if (std.mem.eql(u8, what, "zpkg")) 0 else w.disk.nodes.items[0].names.get("zpkg").?].names;
            const name = std.fs.path.basenamePosix(what);
            const i = names.get(name).?;
            _ = names.orderedRemove(name);
            try names.put(a, "elsewhere", i);
            try fs.symlink("elsewhere", what);
        }
        w.c.sound = world.says_yes.sound();
        try testing.expectEqual(0, try w.c.freeLeftovers());
        try testing.expect(w.c.left_alone.len != 0);
        try testing.expect(try fs.lstat("zpkg/dl/7.zpk") != null);
    }
}

test "attack: with the running generation's database damaged, the whole one before it can be gone back to" {
    for ([_]?u64{ null, 2 }) |to| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{world.lib1});
        defer w.end();
        const a = w.arena.allocator();
        _ = try w.install(&.{"libgreet"});
        try w.repo.publish(&.{world.lib2});
        _ = try w.upgrade();
        const h = try w.c.fs.openWrite("zpkg/gen/3/db.json");
        try w.c.fs.write(h, 0, "{\"signatures\":[");
        for ([_][]const u8{ "activate", "upgrade", "rollback" }, 0..) |what, i| {
            const e: ?anyerror = switch (i) {
                0 => if (w.c.activate()) |_| null else |e| e,
                1 => if (w.upgrade()) |_| null else |e| e,
                else => if (w.c.rollback(to)) |_| null else |e| e,
            };
            errdefer std.debug.print("{s}: {?t}\n", .{ what, e });
            try std.testing.expectEqual(if (i < 2) @as(?anyerror, error.DatabaseDamaged) else null, e);
        }
        try world.expectNames("libgreet 1.0.0", a, &w.c);
    }
}

/// Every file below `path`.
fn filesBelow(a: std.mem.Allocator, c: *zpkg.client.Client, path: []const u8, out: *std.ArrayList([]const u8)) !void {
    for (try c.fs.list(a, path)) |e| {
        const at = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, e.name });
        if (e.kind == .dir) try filesBelow(a, c, at, out) else try out.append(a, at);
    }
}

test "attack: whichever file of the running generation is damaged, and how, the way is back, then forward" {
    const Harm = enum { half, other, empty, gone };
    var w: World = .{ .arena = undefined };
    try w.start(&.{ world.lib1, world.hello1 });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"hello"});
    try w.repo.publish(&.{ world.lib2, world.hello2 });
    _ = try w.upgrade();
    const s = try w.c.loadState();
    var paths: std.ArrayList([]const u8) = .empty;
    try filesBelow(a, &w.c, try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{s.target.number}), &paths);
    for ((try w.c.loadDatabase(s.target)).packages) |p| try filesBelow(a, &w.c, try std.fmt.allocPrint(a, "zpkg/store/{s}", .{p.store}), &paths);
    try w.repo.publish(&.{world.spec("libgreet", "1.3.0", &.{}, &.{.{ .path = "lib/greet", .content = "newer" }})});
    var bad: usize = 0;
    for (paths.items) |path| for (std.enums.values(Harm)) |harm| {
        var d = try w.disk.settle(a);
        var c = world.clientOn(a, &d);
        c.sound = world.says_yes.sound();
        const st = (try c.fs.lstat(path)).?;
        if (harm == .gone) try c.fs.unlink(path) else if (st.kind == .link) {
            try c.fs.replaceLink("nowhere", path);
        } else {
            const h = try c.fs.openWrite(path);
            switch (harm) {
                .half => try c.fs.setLen(h, st.size / 2),
                .empty => try c.fs.setLen(h, 0),
                else => try c.fs.write(h, 0, "\x00\xff other blocks"),
            }
        }
        for ([_][]const u8{ "rollback", "gc", "upgrade", "gc again" }, 0..) |what, i| {
            const failed: ?anyerror = switch (i) {
                0 => if (c.rollback(null)) |_| null else |e| e,
                1, 3 => if (c.collect()) |_| null else |e| e,
                else => if (c.refresh(w.repo.fetcher())) |got| blk: {
                    var u = got;
                    break :blk if (c.upgrade(&u)) |_| null else |e| e;
                } else |e| e,
            };
            const wrong = if (c.verify()) |v| v.len else |_| 999;
            if (failed == null and wrong == 0) continue;
            bad += 1;
            std.debug.print("{s} {t}: {s}: {?t}, verify {d}\n", .{ path, harm, what, failed, wrong });
        }
    };
    try std.testing.expectEqual(0, bad);
}

test "attack: after going back from a damaged database a full disk can still be freed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{world.lib2});
    _ = try w.upgrade();
    const h = try w.c.fs.openWrite("zpkg/gen/3/db.json");
    try w.c.fs.setLen(h, 10);
    _ = try w.c.rollback(null);
    try w.repo.publish(&.{world.lib3});
    // Metadata still fits.
    var u = try w.c.refresh(w.repo.fetcher());
    w.disk.room = 0;
    try std.testing.expectError(error.NoSpaceLeft, w.c.upgrade(&u));
    if (w.c.rollback(null)) |_| {} else |_| {}
    if (w.c.collect()) |_| {} else |e| {
        std.debug.print("gc: {t}\n", .{e});
        return error.NoWayToMakeRoom;
    }
}

test "attack: where /proc is an empty folder it is not known that the kernel never says anything" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var buf: [64]u8 = undefined;
    const empty = try std.fmt.bufPrintSentinel(&buf, "/tmp/zpkg-empty-{d}", .{linux.getpid()}, 0);
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(empty, 0o700)));
    defer _ = linux.rmdir(empty);
    const root = linux.openat(linux.AT.FDCWD, "/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    try std.testing.expectEqual(.SUCCESS, linux.errno(root));
    const Maps = @import("sound.zig").Maps;
    var m: Maps = .{ .root = @intCast(root), .proc = empty };
    try std.testing.expect(!Maps.ask(&m, "tmp"));
    try std.testing.expect(!Maps.silent(&m, "tmp"));
}

test "attack: an edit is a person's where only its middle differs, and where it is too long to be configuration" {
    const old: []const u8 = &@as([1500]u8, @splat('o'));
    const new: []const u8 = &@as([1500]u8, @splat('n'));
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.spec("conf", "1.0.0", &.{}, &.{.{ .path = "etc/x.conf", .content = old }})});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"conf"});
    try w.repo.publish(&.{world.spec("conf", "2.0.0", &.{}, &.{.{ .path = "etc/x.conf", .content = new }})});
    const middle = try a.dupe(u8, old);
    middle[700] = '!';
    const long = try a.alloc(u8, zpkg.limits.max_config + 1);
    @memset(long, 'o');
    var due: usize = 0;
    for (0..200) |k| for ([_][]const u8{ middle, long }) |edit| {
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        var u = c.refresh(w.repo.fetcher()) catch continue;
        _ = c.upgrade(&u) catch {};
        if (!d.cut) continue;
        var after = try d.settle(a);
        c = world.clientOn(a, &after);
        if ((try c.loadState()).plan == 0) continue;
        due += 1;
        const h = try c.fs.openWrite("etc/x.conf");
        try c.fs.setLen(h, 0);
        try c.fs.write(h, 0, edit);
        try c.fs.mkdirAll("run/zpkg");
        _ = try c.activate();
        try std.testing.expectEqual(1, c.saved.items.len);
        const kept = (try c.fs.readFile(a, c.saved.items[0].copy, 1 << 26)).?;
        try std.testing.expect(std.mem.eql(u8, edit, kept));
        try std.testing.expect(std.mem.eql(u8, new, (try c.fs.readFile(a, "etc/x.conf", 1 << 26)).?));
    };
    try std.testing.expect(due > 4);
}

test "attack: after a damaged state file a rollback forgets no generation that may have been committed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{world.lib2});
    var seen: usize = 0;
    for (0..300) |k| for ([_][]const u8{ "zpkg/state.0", "zpkg/state.1" }) |file| {
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        var u = c.refresh(w.repo.fetcher()) catch continue;
        _ = c.upgrade(&u) catch {};
        var after = try d.settle(a);
        c = world.clientOn(a, &after);
        c.sound = world.says_yes.sound();
        if ((try c.loadState()).target.number != 3) continue;
        const h = try c.fs.openWrite(file);
        try c.fs.write(h, 100, "damage");
        if ((try c.loadState()).target.number != 2) continue;
        seen += 1;
        _ = try c.rollback(null);
        _ = try c.freeLeftovers();
        try std.testing.expect(try c.fs.lstat("zpkg/gen/3/db.json") != null);
    };
    try std.testing.expect(seen != 0);
}

test "attack: while a system that cannot be read still runs, any change waits for the restart" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    _ = try world.boot(a, &w.c);
    try w.c.fs.mkdirAll("run/zpkg");
    _ = try w.c.activate();
    _ = try w.c.confirm();
    const s = try w.c.loadState();
    const h = try w.c.fs.openWrite(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.target.number}));
    try w.c.fs.setLen(h, 10);
    try std.testing.expect((try w.c.rollback(null)).restart);
    const link = try w.c.fs.readLink(a, zpkg.client.current_link);
    try w.repo.publish(&.{world.lib1});
    const r = try w.install(&.{"libgreet"});
    try std.testing.expect(r.restart);
    try std.testing.expectEqualStrings(link, try w.c.fs.readLink(a, zpkg.client.current_link));
}

test "attack: a version cut off half way over another one of the same length is not a person's" {
    const old: []const u8 = &@as([1500]u8, @splat('o'));
    const new: []const u8 = &@as([1500]u8, @splat('n'));
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.spec("conf", "1.0.0", &.{}, &.{.{ .path = "etc/x.conf", .content = old }})});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"conf"});
    try w.repo.publish(&.{world.spec("conf", "2.0.0", &.{}, &.{.{ .path = "etc/x.conf", .content = new }})});
    var due: usize = 0;
    for (0..200) |k| for ([_]usize{ std.math.maxInt(usize), 0 }) |room| {
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        var u = c.refresh(w.repo.fetcher()) catch continue;
        _ = c.upgrade(&u) catch {};
        if (!d.cut) continue;
        var after = try d.settle(a);
        c = world.clientOn(a, &after);
        if ((try c.loadState()).plan == 0) continue;
        due += 1;
        // The first sector is on the disk, the others are not.
        const h = try c.fs.openWrite("etc/x.conf");
        try c.fs.write(h, 0, new[0..512]);
        try c.fs.write(h, 512, old[512..]);
        try c.fs.mkdirAll("run/zpkg");
        // It needs no room.
        after.room = room;
        _ = try c.activate();
        try std.testing.expectEqual(0, c.saved.items.len);
        try std.testing.expectEqualStrings(new, try world.read(&c, "etc/x.conf"));
    };
    try std.testing.expect(due > 2);
}
