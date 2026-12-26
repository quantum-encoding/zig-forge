//! Every operation of the client, cut off at every change it makes to the disk.

const std = @import("std");
const zpkg = @import("root.zig");
const crashfs = @import("crashfs.zig");
const world = @import("world.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Client = zpkg.client.Client;
const Repo = world.Repo;
const clientOn = world.clientOn;
const names = world.names;
const read = world.read;
const World = world.World;
const lib1 = world.lib1;
const lib2 = world.lib2;
const hello1 = world.hello1;
const hello2 = world.hello2;
const boot = world.boot;
const booted = world.booted;

const Doing = enum { set_up, install, upgrade, remove, rollback, system_upgrade, boot, activate, confirm, collect, collect_full, collect_full_given_up, free };

fn prepare(w: *World, what: Doing) !void {
    switch (what) {
        .set_up => {
            w.arena = .init(testing.allocator);
            const a = w.arena.allocator();
            w.repo = try .init(a);
            w.disk = try .init(a);
            try w.disk.fs().mkdirNew("run");
            try w.disk.fs().mkdirNew("etc");
        },
        .install => try w.start(&.{ lib1, hello1 }),
        .upgrade, .remove, .rollback, .collect => {
            try w.start(&.{ lib1, hello1 });
            _ = try w.install(&.{"hello"});
            try w.repo.publish(&.{ lib2, hello2 });
            if (what == .rollback or what == .collect) _ = try w.upgrade();
            if (what == .collect) _ = try w.c.rollback(1 + 1);
        },
        .free => {
            try w.start(&.{ lib1, hello1 });
            _ = try w.install(&.{"hello"});
            try w.repo.publish(&.{ lib2, hello2 });
            _ = try w.upgrade();
            const fs = w.disk.fs();
            try fs.writeNew("zpkg/dl/7.zpk", 0o600, "half a package");
            for ([_][]const u8{ "zpkg/gen/9", "zpkg/gen/9/tree", "zpkg/store/9-new-1.0.0", "zpkg/store/9-new-1.0.0/bin" }) |d| try fs.mkdirNew(d);
            try fs.writeNew("zpkg/gen/9/db.json", 0o644, "{\"format\":1,\"num");
            try fs.symlink("../../../etc", "zpkg/gen/9/tree/lib");
            try fs.writeNew("zpkg/store/9-new-1.0.0/bin/new", 0o755, "new");
        },
        .collect_full, .collect_full_given_up => {
            try world.dueOnFullDisk(w, if (what == .collect_full) .confirmed else .trial);
            // Something that gc can free, or not enough of it.
            w.disk.room = std.math.maxInt(usize);
            try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, &@as([2000]u8, @splat('x')));
        },
        .system_upgrade, .boot, .activate, .confirm => {
            try booted(w);
            if (what != .system_upgrade) _ = try w.upgrade();
            if (what == .activate or what == .confirm) _ = try boot(w.arena.allocator(), &w.c);
            if (what == .confirm) _ = try w.c.activate();
        },
    }
}

fn perform(what: Doing, a: Allocator, c: *Client, repo: *Repo) !void {
    switch (what) {
        .set_up => try c.setUp(repo.root),
        .install => {
            _ = try c.freeLeftovers();
            var u = try c.refresh(repo.fetcher());
            _ = try c.install(&u, &.{.{ .name = "hello" }});
        },
        .free => {
            const n = try c.freeLeftovers();
            // It ends without an error, and says what stopped it.
            if (c.left_alone.len != 0) return error.IoFailed;
            try testing.expectEqual(3, n);
        },
        .upgrade, .system_upgrade => {
            _ = try c.freeLeftovers();
            var u = try c.refresh(repo.fetcher());
            _ = try c.upgrade(&u);
        },
        .remove => _ = try c.remove(&.{"hello"}),
        .rollback => _ = try c.rollback(null),
        .boot => _ = try boot(a, c),
        .activate => _ = try c.activate(),
        .confirm => _ = try c.confirm(),
        .collect, .collect_full, .collect_full_given_up => _ = try c.collect(),
    }
}

fn full(what: Doing) bool {
    return what == .collect_full or what == .collect_full_given_up;
}

/// What a person or a program can tell of the machine, or null when zpkg is not set up.
fn seen(a: Allocator, c: *Client) !?[]const u8 {
    const s = c.loadState() catch |e| return if (e == error.NotSetUp) null else e;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}; {t} {d}; ", .{ try names(a, c), s.status, s.tries });
    const target = try c.loadDatabase(s.target);
    for (target.packages) |p| try out.print(a, "{s} {s}, ", .{ p.info.name, p.info.version });
    for ([_][]const u8{ "etc/hello.conf", "etc/old.conf", "etc/motd", "etc/due.conf" }) |f| try out.print(a, "{s}={s}; ", .{ f, try read(c, f) });
    return out.items;
}

/// The machine after `what` was cut at change `k`, power back on: what is seen must be what was
/// there before or what is there after, whole; and the operation can be done again.
fn cutAt(what: Doing, w: *World, k: usize, model: crashfs.Model, seed: u64, before: ?[]const u8, after: []const u8) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var disk = try w.disk.settle(a);
    disk.budget = k;
    if (full(what)) disk.room = 0;
    var c = clientOn(a, &disk);
    c.sound = world.says_yes.sound();
    const whole = if (what == .free) try world.whole(a, &c) else &.{};
    const done = if (perform(what, a, &c, &w.repo)) |_| true else |e| if (disk.cut) false else return e;
    var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
    var disk2 = try disk.afterCut(a, model, prng.random());
    var c2 = clientOn(a, &disk2);

    const is_set_up = if (c2.loadState()) |_| true else |e| if (e == error.NotSetUp) false else return e;
    c2.sound = world.says_yes.sound();
    if (is_set_up) {
        _ = try c2.activate();
        if (what == .free) {
            // Half done is no harm, and the next one does the rest.
            _ = try c2.freeLeftovers();
            try testing.expectEqual(0, try world.leftovers(a, &c2));
            try testing.expectEqualDeep(whole, try world.whole(a, &c2));
        }
        const bad = try c2.verify();
        for (bad) |b| std.debug.print("{s}\n", .{b});
        if (bad.len != 0) return error.Damaged;
    }
    const got = try seen(a, &c2);
    const is_before = if (before) |b| got != null and std.mem.eql(u8, b, got.?) else got == null;
    const is_after = got != null and std.mem.eql(u8, after, got.?);
    if (!is_before and !is_after) {
        std.debug.print("before: {s}\nafter:  {s}\ngot:    {s}\n", .{ before orelse "-", after, got orelse "-" });
        return error.NeitherOldNorNew;
    }
    if (done and !is_after) return error.LostAfterDone;
    // Booting counts tries, so doing it again is a different thing.
    if (is_before and !is_after and what != .boot and what != .free) {
        try perform(what, a, &c2, &w.repo);
        _ = try c2.activate();
        if (!std.mem.eql(u8, after, (try seen(a, &c2)).?)) return error.CannotGoOn;
        // What the cut left went before the second attempt, but for what was as good as committed.
        if ((what == .install or what == .upgrade) and model == .ordered) try testing.expectEqual(0, try world.leftovers(a, &c2));
    }
    return done;
}

fn cutEverywhere(what: Doing) !void {
    var w: World = .{ .arena = undefined };
    try prepare(&w, what);
    defer w.end();
    const a = w.arena.allocator();
    var d0 = try w.disk.settle(a);
    var c0 = clientOn(a, &d0);
    if (what != .set_up) _ = try c0.activate();
    const before = try seen(a, &c0);
    var d1 = try w.disk.settle(a);
    if (full(what)) d1.room = 0;
    var c1 = clientOn(a, &d1);
    c1.sound = world.says_yes.sound();
    try perform(what, a, &c1, &w.repo);
    d1.room = std.math.maxInt(usize);
    _ = try c1.activate();
    const after = (try seen(a, &c1)).?;

    var k: usize = 0;
    var done = false;
    while (!done) : (k += 1) {
        errdefer std.debug.print("{t} cut at change {d}\n", .{ what, k });
        done = try cutAt(what, &w, k, .ordered, 0, before, after);
        for (0..4) |s| {
            errdefer std.debug.print("unordered, seed {d}\n", .{s});
            _ = try cutAt(what, &w, k, .unordered, s, before, after);
        }
    }
    try testing.expect(k > 1);
}

test "power cut at every change: init" {
    try cutEverywhere(.set_up);
}
test "power cut at every change: install" {
    try cutEverywhere(.install);
}
test "power cut at every change: upgrade" {
    try cutEverywhere(.upgrade);
}
test "power cut at every change: remove" {
    try cutEverywhere(.remove);
}
test "power cut at every change: rollback" {
    try cutEverywhere(.rollback);
}
test "power cut at every change: system upgrade" {
    try cutEverywhere(.system_upgrade);
}
test "power cut at every change: the loader's boot of a trial" {
    try cutEverywhere(.boot);
}
test "power cut at every change: activation of a trial" {
    try cutEverywhere(.activate);
}
test "power cut at every change: confirm" {
    try cutEverywhere(.confirm);
}
test "power cut at every change: gc" {
    try cutEverywhere(.collect);
}
test "power cut at every change: gc on a full disk, with configuration due" {
    try cutEverywhere(.collect_full);
}
test "power cut at every change: gc on a full disk, with configuration due of an update given up" {
    try cutEverywhere(.collect_full_given_up);
}
test "power cut at every change: the leftovers of interrupted operations are deleted" {
    try cutEverywhere(.free);
}
