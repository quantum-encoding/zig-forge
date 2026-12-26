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
