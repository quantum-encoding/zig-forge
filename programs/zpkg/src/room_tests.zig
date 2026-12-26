//! A disk that is full, at every moment that it can become so.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const testing = std.testing;
const World = world.World;
const spec = world.spec;
const read = world.read;

/// One that goes to the disk while it arrives, and one that a buffer holds until the end.
const big = package(&@as([20_000]u8, @splat('b')));
const small = package(&@as([6_000]u8, @splat('s')));

fn package(comptime program: []const u8) world.Spec {
    return spec("new", "1.0.0", &.{}, &.{
        .{ .path = "bin/new", .content = program, .mode = 0o755 },
        .{ .path = "etc/new.conf", .content = &@as([900]u8, @splat('c')) },
    });
}

test "a disk that is full is said to be, whatever was being written, and gc gets through" {
    for ([_]world.Spec{ big, small }) |new| {
        var room: usize = 0;
        while (true) : (room += 331) {
            var w: World = .{ .arena = undefined };
            try w.start(&.{world.lib1});
            defer w.end();
            const a = w.arena.allocator();
            _ = try w.install(&.{"libgreet"});
            try w.repo.publish(&.{new});
            errdefer std.debug.print("room for {d} bytes\n", .{room});
            w.disk.room = room;
            if (w.install(&.{"new"})) |_| break else |e| try testing.expectEqual(error.NoSpaceLeft, e);
            // What the attempt itself wrote is gone, or it had committed.
            try testing.expectEqual(0, (try w.c.fs.list(a, "zpkg/dl")).len);
            const db = try w.c.list();
            try testing.expectEqual(db.packages.len, (try w.c.fs.list(a, "zpkg/store")).len);
            try testing.expectEqual(0, (try w.c.verify()).len);
            // As the message says; then there is room.
            _ = try w.c.collect();
            w.disk.room = std.math.maxInt(usize);
            _ = try w.install(&.{"new"});
            _ = try w.c.activate();
            try testing.expectEqualStrings(new.files[1].content, try read(&w.c, "etc/new.conf"));
        }
        // Each of its bytes is on the disk twice for a while.
        try testing.expect(room > 2 * new.files[0].content.len);
    }
}

/// As many names as a small system has: a generation takes far more of them than a package.
fn system(comptime version: []const u8, comptime conf: []const u8) world.Spec {
    const items = comptime items: {
        @setEvalBranchQuota(100_000);
        var out: [122]world.Item = undefined;
        for (out[0..120], 0..) |*i, n| i.* = .{ .path = std.fmt.comptimePrint("lib/{d}/{d}", .{ n / 10, n }), .content = "x" };
        out[120] = .{ .path = "etc/changed.conf", .content = conf };
        out[121] = .{ .path = "etc/" ++ version, .content = "only here" };
        const done = out;
        break :items &done;
    };
    return spec("many", version, &.{}, items);
}

fn everything(a: std.mem.Allocator, c: *zpkg.client.Client) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "zpkg/gen", "zpkg/store", "zpkg/plan", "zpkg/dl" }) |dir| for (try c.fs.list(a, dir)) |e|
        try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.name }));
    return out.items;
}

const Change = enum { upgrade, remove, back };

fn change(w: *World, c: *zpkg.client.Client, what: Change) !void {
    _ = switch (what) {
        .upgrade => up: {
            var u = try c.refresh(w.repo.fetcher());
            break :up try c.upgrade(&u);
        },
        .remove => try c.remove(&.{"many"}),
        .back => try c.rollback(2),
    };
}

test "whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over" {
    for (std.enums.values(Change)) |what| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{system("1.0.0", "one")});
        defer w.end();
        _ = try w.install(&.{"many"});
        try w.repo.publish(&.{system("2.0.0", "two")});
        // To one that the state does not name, so that it is made anew.
        if (what == .back) for ([_]Change{ .upgrade, .remove }) |x| try change(&w, &w.c, x);
        const before = try everything(w.arena.allocator(), &w.c);
        const state = try w.c.loadState();
        var by_plan: usize = 0;
        var names: usize = 0;
        while (true) : (names += 1) {
            errdefer std.debug.print("{t}, {d} names\n", .{ what, names });
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var d = try w.disk.settle(a);
            d.names = names;
            var c = world.clientOn(a, &d);
            if (change(&w, &c, what)) |_| break else |e| try testing.expectEqual(error.NoSpaceLeft, e);
            if ((try c.loadState()).target.number != state.target.number) {
                // Committed: only /etc is left to do.
                try testing.expect((try c.loadState()).plan != 0);
                continue;
            }
            by_plan = names;
            // Near the end, where the most has been made, each time; elsewhere now and then.
            if (names % 16 == 0 or names > 270) for (0..4) |_| try testing.expectError(error.NoSpaceLeft, change(&w, &c, what));
            try testing.expectEqualDeep(before, try everything(a, &c));
            try testing.expectEqualDeep(state, try c.loadState());
        }
        // A whole generation fitted, and what it has names for: only what `remove` leaves is empty.
        errdefer std.debug.print("{t}: at most {d} names\n", .{ what, by_plan });
        try testing.expect(by_plan > @as(usize, if (what == .upgrade) 250 else if (what == .back) 125 else 2));
    }
}

test "on a disk that is not sound a change that fails deletes nothing; the next sound one frees it" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{system("1.0.0", "one")});
    defer w.end();
    _ = try w.install(&.{"many"});
    try w.repo.publish(&.{system("2.0.0", "two")});
    const before = try everything(w.arena.allocator(), &w.c);
    var damaged: world.Kernel = .{ .left = 0 };
    w.c.sound = damaged.sound();
    w.disk.names = 200;
    try testing.expectError(error.NoSpaceLeft, w.upgrade());
    try testing.expectEqual(200, 200 - w.disk.names);
    try testing.expect((try everything(w.arena.allocator(), &w.c)).len > before.len);
    w.c.sound = world.says_yes.sound();
    try testing.expect(try w.c.freeLeftovers() != 0);
    try testing.expectEqualDeep(before, try everything(w.arena.allocator(), &w.c));
    // Damage that shows meanwhile ends it too.
    for (0..100) |left| {
        var d = try w.disk.settle(w.arena.allocator());
        d.names = 200;
        var c = world.clientOn(w.arena.allocator(), &d);
        damaged = .{ .left = left };
        c.sound = damaged.sound();
        var u = try c.refresh(w.repo.fetcher());
        try testing.expectError(error.NoSpaceLeft, c.upgrade(&u));
        try testing.expect(damaged.asked <= left + 1);
        try testing.expect(d.names <= left);
    }
}

test "setting up on a full disk says so" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{});
    defer w.end();
    const a = w.arena.allocator();
    var disk: @TypeOf(w.disk) = try .init(a);
    var c = world.clientOn(a, &disk);
    disk.room = 700;
    try testing.expectError(error.NoSpaceLeft, c.setUp(w.repo.root));
}

test "gc frees a full disk on which the last operation's configuration is still due" {
    for ([_]bool{ true, false }) |leftover| {
        var w: World = .{ .arena = undefined };
        try world.dueOnFullDisk(&w, .confirmed);
        defer w.end();
        const due = try w.c.loadState();
        try testing.expect(due.plan != 0);
        if (leftover) {
            const room = w.disk.room;
            w.disk.room = std.math.maxInt(usize);
            try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, big.files[0].content);
            w.disk.room = room;
        }
        _ = try w.c.collect();
        const s = try w.c.loadState();
        if (leftover) {
            try testing.expect(!w.c.configuration_due);
            try testing.expectEqual(0, s.plan);
        } else {
            // Nothing to free: it is still due, and gc says so.
            try testing.expect(w.c.configuration_due);
            try testing.expectEqual(due.plan, s.plan);
            w.disk.room = std.math.maxInt(usize);
            _ = try w.c.activate();
        }
        try testing.expectEqualStrings(world.due_conf, try read(&w.c, "etc/due.conf"));
        try testing.expectEqual(0, (try w.c.verify()).len);
    }
}

test "gc undoes a plan whose generation was given up since" {
    var w: World = .{ .arena = undefined };
    try world.dueOnFullDisk(&w, .trial);
    defer w.end();
    const due = try w.c.loadState();
    try testing.expect(due.plan != 0);
    // The plan leads to a generation that the state no longer names.
    for ([_]u64{ due.target.number, due.good.number, due.booted, due.config }) |n| try testing.expect(n != due.failed);
    // Undoing it takes no room.
    _ = try w.c.collect();
    try testing.expect(!w.c.configuration_due);
    const s = try w.c.loadState();
    try testing.expectEqual(0, s.plan);
    try testing.expectEqual(due.target.number, s.config);
    try testing.expectEqualStrings("(none)", try read(&w.c, "etc/due.conf"));
    try testing.expectEqual(0, (try w.c.verify()).len);
}

test "gc deletes nothing when the state cannot be flushed for want of room" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    _ = try w.install(&.{"libgreet"});
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, "half");
    w.disk.sync_full = true;
    try testing.expectError(error.NoSpaceLeft, w.c.collect());
    try testing.expect(try w.c.fs.lstat("zpkg/dl/9.zpk") != null);
}
