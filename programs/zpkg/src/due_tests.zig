//! Configuration that is due: carried out or undone, on a full disk, over a person's edits; and the highest number.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const crashfs = @import("crashfs.zig");
const testing = std.testing;
const state = zpkg.state;
const World = world.World;
const Client = zpkg.client.Client;
const read = world.read;
const saved_dir = zpkg.client.saved_dir;

fn text(comptime c: u8, comptime n: usize) []const u8 {
    return &@as([n]u8, @splat(c));
}

/// Of each file in /etc: as it is with the old system, and with the new one.
const files = [_]struct { path: []const u8, old: ?[]const u8, new: ?[]const u8 }{
    .{ .path = "etc/a.conf", .old = text('a', 700), .new = text('A', 1900) },
    .{ .path = "etc/b.conf", .old = text('b', 1900), .new = text('B', 700) },
    .{ .path = "etc/c.conf", .old = text('c', 600), .new = text('C', 600) },
    .{ .path = "etc/d/gone.conf", .old = text('d', 1300), .new = null },
    .{ .path = "etc/e/fresh.conf", .old = null, .new = text('E', 1300) },
};
const old_system = system("1.0.0", false);
const new_system = system("2.0.0", true);

fn system(comptime version: []const u8, comptime new: bool) world.Spec {
    const items = comptime items: {
        var out: []const world.Item = &.{.{ .path = "boot/kernel", .content = "kernel " ++ version }};
        for (files) |f| if (if (new) f.new else f.old) |c| {
            out = out ++ [_]world.Item{.{ .path = f.path, .content = c }};
        };
        break :items out;
    };
    return world.system("base", version, items);
}

/// The new system has started for the first time, and has not looked at /etc yet.
fn started(w: *World) !void {
    try w.start(&.{old_system});
    errdefer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"base"});
    _ = try world.boot(a, &w.c);
    _ = try w.c.activate();
    try w.repo.publish(&.{new_system});
    _ = try w.upgrade();
    _ = try world.boot(a, &w.c);
    try w.c.fs.mkdirAll("run/zpkg");
}

fn giveUp(a: std.mem.Allocator, c: *Client) !void {
    try world.untilGivenUp(a, c);
    try c.fs.mkdirAll("run/zpkg");
}

fn content(c: *Client, path: []const u8) !?[]const u8 {
    return c.fs.readFile(c.arena, path, 1 << 20);
}

fn same(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

fn expectAll(c: *Client, new: bool) !void {
    for (files) |f| if (!same(try content(c, f.path), if (new) f.new else f.old)) {
        std.debug.print("{s} is not the {s} one\n", .{ f.path, if (new) "new" else "old" });
        return error.WrongConfiguration;
    };
}

fn count(c: *Client, dir: []const u8) !usize {
    return (c.fs.list(c.arena, dir) catch |e| return if (e == error.FileNotFound) 0 else e).len;
}

test "an update given up half way through /etc is undone, with any room on the disk or none" {
    var w: World = .{ .arena = undefined };
    try started(&w);
    defer w.end();
    var due: usize = 0;
    var undone_without_room: usize = 0;
    var k: usize = 0;
    var finished = false;
    while (!finished) : (k += 1) for ([_]usize{ 0, 300, 1100, 4000, std.math.maxInt(usize) }) |room| for ([_]usize{ 0, std.math.maxInt(usize) }) |names| {
        errdefer std.debug.print("cut at {d}, room {d}, names {d}\n", .{ k, room, names });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        _ = c.activate() catch |e| if (!d.cut) return e;
        finished = !d.cut;
        var prng: std.Random.DefaultPrng = .init(0);
        var after = try d.afterCut(a, .ordered, prng.random());
        c = world.clientOn(a, &after);
        try giveUp(a, &c);
        const old = (try c.loadState()).target.number;
        const waits = (try c.loadState()).plan != 0;
        after.room = room;
        after.names = names;
        const ok = if (c.activate()) |_| true else |e| if (e == error.NoSpaceLeft) false else return e;
        // The machine starts, whatever became of /etc.
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "/zpkg/gen/{d}/tree", .{old}), try c.fs.readLink(a, zpkg.client.current_link));
        try testing.expectEqual(0, (try c.verify()).len);
        // Each file is one of the two, never part of one.
        for (files) |f| {
            const is = try content(&c, f.path);
            if (!same(is, f.old) and !same(is, f.new)) {
                std.debug.print("{s} is half a file\n", .{f.path});
                return error.HalfAFile;
            }
        }
        const s = try c.loadState();
        try testing.expectEqual(if (ok) Client.Due.no else .yes, try c.configDue(s));
        if (!ok) {
            due += 1;
            // Leftovers and gc are no way round it.
            c.sound = world.says_yes.sound();
            _ = try c.freeLeftovers();
            _ = try c.collect();
            try testing.expectEqual(try c.configDue(try c.loadState()) == .yes, c.configuration_due);
            after.room = std.math.maxInt(usize);
            after.names = std.math.maxInt(usize);
            _ = try c.activate();
        } else if (room == 0 and names == 0 and waits) undone_without_room += 1;
        try expectAll(&c, false);
        try testing.expectEqual(old, (try c.loadState()).config);
        try testing.expectEqual(0, try count(&c, saved_dir));
    };
    errdefer std.debug.print("{d} cuts, {d} due, {d} undone on a full disk\n", .{ k, due, undone_without_room });
    try testing.expect(k > 15 and due > 10 and undone_without_room > 3);
}

test "a start that cannot even write its plan leaves the configuration due, and says so" {
    var w: World = .{ .arena = undefined };
    try started(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.c.activate();
    try expectAll(&w.c, true);
    try giveUp(a, &w.c);
    const plans = try count(&w.c, "zpkg/plan");
    w.disk.names = 0;
    try testing.expectError(error.NoSpaceLeft, w.c.activate());
    try testing.expectEqual(Client.Due.yes, try w.c.configDue(try w.c.loadState()));
    try testing.expectEqual(plans, try count(&w.c, "zpkg/plan"));
    // Nor is half of one left, where its name found room.
    w.disk.names = std.math.maxInt(usize);
    var halves: usize = 0;
    for (0..60) |room| {
        var d = try w.disk.settle(a);
        d.room = room * 10;
        var c = world.clientOn(a, &d);
        c.sound = world.says_yes.sound();
        const from = d.log.items.len;
        if (c.activate()) |_| {} else |e| try testing.expectEqual(error.NoSpaceLeft, e);
        if ((try c.loadState()).plan != 0) continue;
        halves += @intFromBool(d.log.items.len > from);
        try testing.expectEqual(plans, try count(&c, "zpkg/plan"));
    }
    try testing.expect(halves > 10);
    w.disk.names = 0;
    // gc makes the room for it.
    w.disk.names = std.math.maxInt(usize);
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, "half");
    w.disk.names = 0;
    _ = try w.c.collect();
    try testing.expect(!w.c.configuration_due);
    try expectAll(&w.c, false);
}

test "a full disk does not keep an update from being dropped; until the restart it keeps its configuration" {
    for ([_]usize{ 0, std.math.maxInt(usize) }) |room| {
        var w: World = .{ .arena = undefined };
        try started(&w);
        defer w.end();
        const a = w.arena.allocator();
        w.disk.room = if (room == 0) 1500 else room;
        if (w.c.activate()) |_| try testing.expect(room != 0) else |e| try testing.expectEqual(error.NoSpaceLeft, e);
        w.disk.room = room;
        const plan = (try w.c.loadState()).plan;
        const r = try w.c.rollback(null);
        try testing.expect(r.restart);
        try testing.expectEqual(Client.Due.at_start, try w.c.configDue(try w.c.loadState()));
        const a_conf = try content(&w.c, "etc/a.conf");
        w.c.sound = world.says_yes.sound();
        _ = try w.c.freeLeftovers();
        _ = try w.c.collect();
        try testing.expect(!w.c.configuration_due);
        try testing.expectEqual(plan, (try w.c.loadState()).plan);
        try testing.expect(same(a_conf, try content(&w.c, "etc/a.conf")));
        _ = try world.boot(a, &w.c);
        w.disk.room = std.math.maxInt(usize);
        _ = try w.c.activate();
        try expectAll(&w.c, false);
        try testing.expectEqual(0, (try w.c.verify()).len);
    }
}

test "after a dropped update the next change does not wait for the restart" {
    var w: World = .{ .arena = undefined };
    try started(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.c.activate();
    _ = try w.c.rollback(null);
    try w.repo.publish(&.{world.lib1});
    // Another system than the one that runs, so on trial again.
    try testing.expect((try w.install(&.{"libgreet"})).restart);
    _ = try world.boot(a, &w.c);
    _ = try w.c.activate();
    try expectAll(&w.c, false);
    try testing.expectEqual(0, (try w.c.verify()).len);
}

/// Each change to the plan's files that a person can make while it waits.
fn whileDue(w: *World) !void {
    try started(w);
    errdefer w.end();
    // The plan is committed, and none of it done.
    var k: usize = 0;
    while (true) : (k += 1) {
        var d = try w.disk.settle(w.arena.allocator());
        d.budget = k;
        var c = world.clientOn(w.arena.allocator(), &d);
        _ = c.activate() catch {};
        var prng: std.Random.DefaultPrng = .init(0);
        d = try d.afterCut(w.arena.allocator(), .ordered, prng.random());
        c = world.clientOn(w.arena.allocator(), &d);
        if ((try c.loadState()).plan == 0) continue;
        w.disk = d;
        w.c = world.clientOn(w.arena.allocator(), &w.disk);
        try expectAll(&w.c, false);
        try w.c.fs.mkdirAll("run/zpkg");
        return;
    }
}

fn edit(c: *Client, path: []const u8, mine: []const u8, mode: u16) !void {
    if (try c.fs.lstat(path) != null) try c.fs.unlink(path);
    try c.fs.mkdirAll(zpkg.vfs.parentOf(path));
    try c.fs.writeNew(path, mode, mine);
}

test "what a person changed while configuration was due is kept, elsewhere and for the same eyes" {
    for ([_]bool{ true, false }) |forward| {
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        const a = w.arena.allocator();
        if (!forward) try giveUp(a, &w.c);
        const mine = "mine, and longer than nothing\n";
        for (files) |f| try edit(&w.c, f.path, mine, 0o640);
        // Of an earlier time: never written over.
        for ([_][]const u8{ "var", "var/lib", "var/lib/zpkg" }) |d| try w.c.fs.mkdir(d);
        for ([_][]const u8{ saved_dir, saved_dir ++ "/7", saved_dir ++ "/7/etc" }) |d| try w.c.fs.mkdirOwn(d);
        try w.c.fs.writeNew(saved_dir ++ "/7/etc/a.conf", 0o600, "earlier");

        _ = try w.c.activate();
        try testing.expectEqualStrings("earlier", try read(&w.c, saved_dir ++ "/7/etc/a.conf"));
        for (files) |f| {
            const goes = forward and f.new == null;
            errdefer std.debug.print("{s}, forward {}\n", .{ f.path, forward });
            // One that was to go stays where it is, as on every removal.
            try testing.expect(same(if (goes) mine else if (forward) f.new else f.old, try content(&w.c, f.path)));
            const copy = try std.fmt.allocPrint(a, saved_dir ++ "/8/{s}", .{f.path});
            const st = try w.c.fs.lstat(copy);
            try testing.expectEqual(goes, st == null);
            if (goes) continue;
            try testing.expectEqualStrings(mine, try read(&w.c, copy));
            try testing.expectEqual(0o640, st.?.mode);
            for (w.c.saved.items) |x| {
                if (std.mem.eql(u8, x.path, f.path)) break try testing.expectEqualStrings(copy, x.copy);
            } else return error.NotNamed;
        }
        for ([_][]const u8{ saved_dir ++ "/8", saved_dir ++ "/8/etc", saved_dir ++ "/8/etc/e" }) |d| try testing.expectEqual(0o700, (try w.c.fs.lstat(d)).?.mode);
        try testing.expectEqual(w.c.saved.items.len + 1, try w.c.savedCount());
        // Nothing beside the files, where programs would read it.
        for (try w.c.fs.list(a, "etc")) |e| try testing.expect(std.mem.indexOf(u8, e.name, "zpkg") == null);
        _ = try w.c.collect();
        try testing.expectEqualStrings("earlier", try read(&w.c, saved_dir ++ "/7/etc/a.conf"));
        try testing.expect(try w.c.savedCount() > 1);
    }
}

test "a person's version is there after a power cut too, once or not yet needed" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    const mine = text('m', 1000);
    try edit(&w.c, "etc/a.conf", mine, 0o600);
    var k: usize = 0;
    var finished = false;
    while (!finished) : (k += 1) for ([_]crashfs.Model{ .ordered, .unordered, .unordered, .unordered }, 0..) |model, seed| {
        errdefer std.debug.print("cut at {d}, {t} {d}\n", .{ k, model, seed });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        _ = c.activate() catch |e| if (!d.cut) return e;
        finished = !d.cut;
        var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
        var after = try d.afterCut(a, model, prng.random());
        c = world.clientOn(a, &after);
        // It could be shadow: at no moment more eyes than the file itself has.
        if (try after.fs().lstat("var/lib/zpkg") != null) for (try after.fs().list(a, "var/lib/zpkg")) |e| {
            const dir = try std.fmt.allocPrint(a, "var/lib/zpkg/{s}", .{e.name});
            try testing.expectEqual(0o700, (try after.fs().lstat(dir)).?.mode);
            for (try after.fs().list(a, dir)) |n| {
                const st = try after.fs().lstat(try std.fmt.allocPrint(a, "{s}/{s}/etc/a.conf", .{ dir, n.name })) orelse continue;
                try testing.expectEqual(0o600, st.mode);
            }
        };
        _ = try c.activate();
        try expectAll(&c, true);
        var copies: usize = 0;
        for (try c.fs.list(a, saved_dir)) |e| {
            const is = try content(&c, try std.fmt.allocPrint(a, saved_dir ++ "/{s}/etc/a.conf", .{e.name})) orelse continue;
            copies += @intFromBool(std.mem.eql(u8, is, mine));
        }
        try testing.expectEqual(1, copies);
    };
}

test "a person's version that cannot be saved is not replaced" {
    const Case = enum { no_room, no_names, a_file, a_link, open_to_all };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{t}\n", .{case});
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        const fs = w.c.fs;
        try edit(&w.c, "etc/a.conf", "mine", 0o600);
        try fs.mkdir("var");
        switch (case) {
            .no_room => w.disk.room = 3,
            .no_names => w.disk.names = 0,
            .a_file => try fs.writeNew("var/lib", 0o644, ""),
            .a_link => {
                try fs.mkdirNew("home");
                try fs.mkdirAll("var/lib/zpkg");
                try fs.symlink("../../../home", saved_dir);
            },
            .open_to_all => try fs.mkdirAll(saved_dir),
        }
        const full = case == .no_room or case == .no_names;
        if (w.c.activate()) |_| try testing.expect(!full) else |e| try testing.expectEqual(error.NoSpaceLeft, e);
        try testing.expectEqualStrings("mine", try read(&w.c, "etc/a.conf"));
        if (full) {
            try testing.expectEqual(Client.Due.yes, try w.c.configDue(try w.c.loadState()));
        } else {
            try testing.expectEqualStrings("etc/a.conf", w.c.unsaved.items[0]);
            try testing.expectEqualStrings(files[1].new.?, try read(&w.c, "etc/b.conf"));
        }
    }
}

// ---- the highest number ----

fn pairOf(c: *Client) zpkg.slots.Pair {
    return .{ .fs = c.fs, .path = state.path, .max = state.State.encoded_len, .fixed = state.file_size };
}

/// What a zpkg or a loader from before the field makes of a state: the same with five zeros.
fn throughOld(c: *Client) !void {
    var bytes = (try c.loadState()).encode();
    @memset(bytes[3..8], 0);
    try pairOf(c).write(c.arena, &bytes);
}

test "the highest number is in bytes that were zero, inside what the digest covers" {
    var s: state.State = .{ .target = .{ .number = 5 }, .config = 5, .tries = 2 };
    const old = s.encode();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0 }, old[3..8]);
    try testing.expectEqual(0, state.State.decode(&old).?.highest);
    s.highest = 0x0102030405;
    s.or_higher = true;
    const new = s.encode();
    try testing.expectEqual(s.highest, state.State.decode(&new).?.highest);
    try testing.expect(state.State.decode(&new).?.or_higher);
    // Nothing else moved: this is all that a program from before it sees.
    try testing.expectEqualSlices(u8, old[0..3], new[0..3]);
    try testing.expectEqualSlices(u8, old[8..], new[8..]);
    for ([_][]const u8{ &old, &new }) |payload| {
        var slot: [state.file_size]u8 = undefined;
        zpkg.slots.encode(&slot, 9, payload);
        try testing.expect(zpkg.slots.decode(&slot) != null);
        for (3..8) |i| {
            slot[zpkg.slots.header_len + i] ^= 1;
            try testing.expect(zpkg.slots.decode(&slot) == null);
            slot[zpkg.slots.header_len + i] ^= 1;
        }
    }
    // More than fits is not known, rather than wrong.
    s.highest = 1 << 39;
    try testing.expectEqual(0, state.State.decode(&s.encode()).?.highest);
}

test "old and new programs in turn: no committed generation is ever a leftover" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    w.c.sound = world.says_yes.sound();
    const versions = [_][]const u8{ "1.0.1", "1.0.2", "1.0.3", "1.0.4", "1.0.5", "1.0.6" };
    _ = try w.install(&.{"libgreet"});
    for (versions, 0..) |v, i| {
        // Every second operation is an old program's, and so is each restart's loader now and then.
        try w.repo.publish(&.{world.spec("libgreet", v, &.{}, &.{.{ .path = "lib/greet", .content = v }})});
        const before = try world.whole(a, &w.c);
        if (i % 2 == 0) try throughOld(&w.c);
        try testing.expectEqual(0, try w.c.freeLeftovers());
        try testing.expectEqualDeep(before, try world.whole(a, &w.c));
        _ = try w.upgrade();
        // Known again, and above all that is there: also a whole one that nobody may take for uncommitted.
        const s = try w.c.loadState();
        try testing.expectEqual(s.target.number, s.highest);
        if (i % 2 == 0) try throughOld(&w.c);
        // Back to an old one, by its number: the newest is then no longer named by the state.
        if (i == 2) {
            try throughOld(&w.c);
            _ = try w.c.rollback(null);
            try testing.expectEqual(s.target.number, (try w.c.loadState()).highest);
        }
        try testing.expectEqual(0, try w.c.freeLeftovers());
        try testing.expectEqualStrings("", w.c.left_alone);
    }
}

test "a generation written and not committed is a leftover, though it is whole" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{world.lib2});
    // The last cut before the new state can be read.
    var k: usize = 0;
    var last: @TypeOf(w.disk) = undefined;
    while (true) : (k += 1) {
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        var u = c.refresh(w.repo.fetcher()) catch continue;
        _ = c.upgrade(&u) catch {};
        var prng: std.Random.DefaultPrng = .init(0);
        d = try d.afterCut(a, .ordered, prng.random());
        c = world.clientOn(a, &d);
        if ((try c.loadState()).target.number != 2) break;
        last = d;
    }
    for ([_]bool{ true, false }) |known| {
        var d = try last.settle(a);
        var c = world.clientOn(a, &d);
        if (!known) try throughOld(&c);
        c.sound = world.says_yes.sound();
        try testing.expectEqual(3, (try world.whole(a, &c)).len);
        // Its folder and its package.
        try testing.expectEqual(@as(usize, if (known) 2 else 0), try c.freeLeftovers());
        try testing.expectEqual(@as(usize, if (known) 2 else 3), (try world.whole(a, &c)).len);
        try testing.expectEqual(0, (try c.verify()).len);
    }
    // One of the two state files is damaged: the other may be from before a commit.
    var d = try last.settle(a);
    var c = world.clientOn(a, &d);
    const other = 1 - ((try pairOf(&c).read(a)).?.seq + 1) % 2;
    const h = try c.fs.openWrite(try std.fmt.allocPrint(a, state.path ++ ".{d}", .{other}));
    try c.fs.write(h, 100, "xx");
    if (zpkg.slots.decode((try c.fs.readFile(a, state.path ++ ".0", 4096)).?) != null) try testing.expect(zpkg.slots.decode((try c.fs.readFile(a, state.path ++ ".1", 4096)).?) == null);
    c.sound = world.says_yes.sound();
    try testing.expect((try c.loadState()).or_higher);
    _ = try c.freeLeftovers();
    try testing.expectEqual(3, (try world.whole(a, &c)).len);
    // That stays known when the file is written again, by the loader too.
    _ = try world.boot(a, &c);
    try testing.expect(zpkg.slots.decode((try c.fs.readFile(a, state.path ++ ".0", 4096)).?) != null and zpkg.slots.decode((try c.fs.readFile(a, state.path ++ ".1", 4096)).?) != null);
    _ = try c.freeLeftovers();
    try testing.expectEqual(3, (try world.whole(a, &c)).len);
}

test "no number is given twice, though gc has deleted the generation that had it" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    const given = (try w.c.loadState()).target.number;
    _ = try w.c.rollback(null);
    _ = try w.c.collect();
    try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{given})) == null);
    _ = try w.upgrade();
    try testing.expectEqual(given + 1, (try w.c.loadState()).target.number);
}

test "a gc cut off anywhere leaves only whole generations and what goes by itself" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    for ([_]world.Spec{ world.lib2, world.lib3 }) |s| {
        _ = try w.install(&.{"libgreet"});
        try w.repo.publish(&.{s});
        _ = try w.upgrade();
    }
    var k: usize = 0;
    var finished = false;
    while (!finished) : (k += 1) for (0..6) |seed| {
        errdefer std.debug.print("cut at {d}, seed {d}\n", .{ k, seed });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        _ = c.collect() catch |e| if (!d.cut) return e;
        finished = !d.cut;
        var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
        var after = try d.afterCut(a, if (seed == 0) .ordered else .unordered, prng.random());
        c = world.clientOn(a, &after);
        c.sound = world.says_yes.sound();
        const whole = try world.whole(a, &c);
        _ = try c.freeLeftovers();
        try testing.expectEqualStrings("", c.left_alone);
        try testing.expectEqual(0, try world.leftovers(a, &c));
        try testing.expectEqualDeep(whole, try world.whole(a, &c));
        // Each that is there can be gone back to, also where its links had gone already.
        for (whole) |name| {
            var copy = try after.settle(a);
            var c2 = world.clientOn(a, &copy);
            const n = try std.fmt.parseInt(u64, name, 10);
            if (n != (try c2.loadState()).target.number) _ = try c2.rollback(n);
            try testing.expectEqual(0, (try c2.verify()).len);
        }
    };
}

test "a generation whose database is damaged can be gone back from, wherever it had come to" {
    const Case = enum { confirmed, trial, half_configured, planless };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |gone| {
        errdefer std.debug.print("{t}, gone {}\n", .{ case, gone });
        var w: World = .{ .arena = undefined };
        if (case == .half_configured) try whileDue(&w) else try started(&w);
        defer w.end();
        const a = w.arena.allocator();
        if (case == .confirmed or case == .trial) _ = try w.c.activate();
        if (case != .trial) _ = try w.c.confirm();
        const s = try w.c.loadState();
        const db = try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.target.number});
        if (gone) try w.c.fs.unlink(db) else {
            const h = try w.c.fs.openWrite(db);
            try w.c.fs.write(h, 0, "not a database");
        }
        try testing.expectError(if (case == .trial) error.UpdatePending else error.DatabaseDamaged, w.upgrade());
        const r = try w.c.rollback(null);
        // What system that was is not known, so it is on trial.
        try testing.expect(r.restart);
        try testing.expectEqual(s.target.number, r.unreadable);
        _ = try world.boot(a, &w.c);
        try w.c.fs.mkdirAll("run/zpkg");
        _ = try w.c.activate();
        try testing.expectEqualStrings("kernel 1.0.0", try world.readLive(&w.c, "boot/kernel"));
        if ((try w.c.loadState()).status == .trial) _ = try w.c.confirm();
        try testing.expectEqual(Client.Due.no, try w.c.configDue(try w.c.loadState()));
        try testing.expectEqual(0, (try w.c.verify()).len);
        // Nothing of a person's is taken for the damaged generation's; the old files are at least beside.
        for (files) |f| if (f.old) |old| {
            const beside = try std.fmt.allocPrint(a, "{s}.zpkg-new", .{f.path});
            try testing.expect(same(old, try content(&w.c, f.path)) or same(old, try content(&w.c, beside)));
        };
        if (case == .planless) try expectAll(&w.c, false);
        // And it goes on from there.
        try w.repo.publish(&.{world.lib1});
        try testing.expect((try w.install(&.{"libgreet"})).generation != 0);
    };
}

test "a package that is gone from the downloads does not come back" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    var seen = false;
    for (0..400) |k| for (0..3) |seed| {
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        var u = c.refresh(w.repo.fetcher()) catch continue;
        _ = c.install(&u, &.{.{ .name = "libgreet" }}) catch {};
        // Once a generation is being written, its blocks may be the download's.
        if ((try d.fs().list(a, "zpkg/gen")).len < 2) continue;
        seen = true;
        var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
        var after = try d.afterCut(a, .unordered, prng.random());
        try testing.expectEqual(0, (try after.fs().list(a, "zpkg/dl")).len);
    };
    try testing.expect(seen);
}

/// Every path below `dir`.
fn walkNames(a: std.mem.Allocator, fs: zpkg.vfs.Fs, dir: []const u8, out: *std.array_hash_map.String(void)) !void {
    for (try fs.list(a, dir)) |e| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.name });
        try out.put(a, path, {});
        if (e.kind == .dir) try walkNames(a, fs, path, out);
    }
}

test "what a killed zpkg had deleted does not come back once the next one has written anything" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.spec("libgreet", "1.0.0", &.{}, &.{ .{ .path = "lib/a/b", .content = "b" }, .{ .path = "lib/a/c", .content = "c" } })});
    defer w.end();
    for ([_][]const u8{ "1.0.1", "1.0.2" }) |v| {
        _ = try w.install(&.{"libgreet"});
        try w.repo.publish(&.{world.spec("libgreet", v, &.{}, &.{.{ .path = "lib/a/b", .content = v }})});
        _ = try w.upgrade();
    }
    try w.c.fs.unlink("zpkg/state.0");
    const Next = enum { refresh, remove, rollback, activate };
    for (std.enums.values(Next)) |next| {
        var k: usize = 0;
        var finished = false;
        while (!finished) : (k += 1) {
            errdefer std.debug.print("{t} after a gc killed at {d}\n", .{ next, k });
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var d = try w.disk.settle(a);
            d.budget = k;
            var c = world.clientOn(a, &d);
            _ = c.collect() catch |e| if (!d.cut) return e;
            finished = !d.cut;
            // The machine stays on.
            d.cut = false;
            var there: std.array_hash_map.String(void) = .empty;
            try walkNames(a, d.fs(), "zpkg", &there);
            // The first change that the next one makes, or the first few.
            for (1..6) |writes| {
                d.budget = writes;
                c = world.clientOn(a, &d);
                _ = switch (next) {
                    .refresh => if (c.refresh(w.repo.fetcher())) |_| {} else |_| {},
                    .remove => if (c.remove(&.{"libgreet"})) |_| {} else |_| {},
                    .rollback => if (c.rollback(null)) |_| {} else |_| {},
                    .activate => if (c.activate()) |_| {} else |_| {},
                };
                d.cut = false;
                for (0..3) |seed| {
                    var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
                    var after = try d.afterCut(a, .unordered, prng.random());
                    var back: std.array_hash_map.String(void) = .empty;
                    try walkNames(a, after.fs(), "zpkg", &back);
                    for (back.keys()) |p| {
                        for ([_][]const u8{ "zpkg/gen/1", "zpkg/gen/2", "zpkg/store/1-", "zpkg/store/2-" }) |old| {
                            if (std.mem.startsWith(u8, p, old) and !there.contains(p)) {
                                std.debug.print("{s} is back\n", .{p});
                                return error.CameBack;
                            }
                        }
                    }
                }
            }
        }
        try testing.expect(k > 10);
    }
}

test "going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too" {
    for ([_]enum { links, no_links }{ .links, .no_links }) |tree| for ([_]bool{ false, true }) |to_older| {
        errdefer std.debug.print("{t}, older {}\n", .{ tree, to_older });
        var w: World = .{ .arena = undefined };
        try started(&w);
        defer w.end();
        const a = w.arena.allocator();
        _ = try w.c.activate();
        _ = try w.c.confirm();
        // One more that nobody needs, so that there is something to free.
        try w.repo.publish(&.{world.lib1});
        _ = try w.install(&.{"libgreet"});
        _ = try w.c.activate();
        _ = try w.c.remove(&.{"libgreet"});
        _ = try world.boot(a, &w.c);
        const s = try w.c.loadState();
        const kernel = try std.fmt.allocPrint(a, "{s}", .{s.target.kernel.path});
        const h = try w.c.fs.openWrite(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.target.number}));
        try w.c.fs.setLen(h, 10);
        if (tree == .no_links) try w.c.fs.removeTree(a, try std.fmt.allocPrint(a, "zpkg/gen/{d}/tree", .{s.target.number}), 40);
        const r = try w.c.rollback(if (to_older) 2 else null);
        const now = try w.c.loadState();
        try testing.expect(r.restart);
        try testing.expectEqual(s.target.number, now.failed);
        // What the loader falls back on can be read, and is another one, or there is no trial.
        try testing.expect(now.good.number != s.target.number);
        _ = try w.c.loadDatabase(now.good);
        try testing.expectEqual(to_older, now.status == .trial);
        try testing.expectEqual(to_older, now.good.number != now.target.number);
        try testing.expectEqual(Client.Due.at_start, try w.c.configDue(now));
        // Nor does a change before the restart change what is kept.
        const more = !to_older;
        if (more) {
            const i = try w.c.remove(&.{"libgreet"});
            try testing.expect(i.restart and i.running_unknown);
        } else try testing.expect(r.running_unknown);
        w.c.sound = world.says_yes.sound();
        try testing.expectEqual(0, try w.c.freeLeftovers());
        // Nor is /etc touched.
        const conf = try content(&w.c, "etc/a.conf");
        try testing.expect(try w.c.collect() != 0);
        try testing.expect(same(conf, try content(&w.c, "etc/a.conf")));
        try testing.expectEqualSlices(u64, &.{s.target.number}, w.c.unreadable.items);
        // It runs until the restart.
        try testing.expect(try w.c.fs.lstat(kernel) != null);
        try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{s.target.number})) != null);
        _ = try world.boot(a, &w.c);
        try w.c.fs.mkdirAll("run/zpkg");
        _ = try w.c.activate();
        if (to_older or more) _ = try w.c.confirm();
        // Then nothing of it is needed.
        _ = try w.c.collect();
        try testing.expectEqual(0, w.c.unreadable.items.len);
        try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{s.target.number})) == null);
        try testing.expectEqual(0, (try w.c.verify()).len);
    };
}

test "gc without a readable generation before it frees what no link of that one leads to" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ world.lib1, world.hello1 });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"hello"});
    try w.repo.publish(&.{world.spec("libgreet", "1.0.1", &.{}, &.{.{ .path = "lib/greet", .content = "1" }})});
    _ = try w.upgrade();
    try w.repo.publish(&.{world.spec("libgreet", "1.0.2", &.{}, &.{.{ .path = "lib/greet", .content = "2" }})});
    _ = try w.upgrade();
    const s = try w.c.loadState();
    const good = (try w.c.loadDatabase(s.good)).packages;
    const h = try w.c.fs.openWrite(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.good.number}));
    try w.c.fs.setLen(h, 0);
    for ([_]bool{ true, false }) |links| {
        var d = try w.disk.settle(a);
        var c = world.clientOn(a, &d);
        const tree = try std.fmt.allocPrint(a, "zpkg/gen/{d}/tree", .{s.good.number});
        if (!links) try c.fs.removeTree(a, tree, 40);
        const before = (try c.fs.list(a, "zpkg/store")).len;
        try testing.expectEqual(4, before);
        _ = try c.collect();
        // Without a link everything stays; with them, the oldest package that only a deleted generation had goes.
        try testing.expectEqual(@as(usize, if (links) 3 else 4), (try c.fs.list(a, "zpkg/store")).len);
        for (good) |p| try testing.expectEqual(0, (try c.checkPackage(p)).len);
        try testing.expectEqual(0, (try c.verify()).len);
    }
}

test "what a power cut leaves of zpkg's own writing is not taken for a person's" {
    const c1 = files[0];
    const c2 = files[1];
    const fresh = files[4];
    const Case = struct { path: []const u8, is: []const u8, ours: bool = true };
    const zeros = &@as([2000]u8, @splat(0));
    const cases = [_]Case{
        // Nothing was there: its length came through, and some or none of its content.
        .{ .path = fresh.path, .is = zeros[0..1300] },
        .{ .path = fresh.path, .is = zeros[0..700] },
        .{ .path = fresh.path, .is = "" },
        .{ .path = fresh.path, .is = fresh.new.?[0..512] ++ zeros[0..788] },
        .{ .path = fresh.path, .is = zeros[0..512] ++ fresh.new.?[512..] },
        .{ .path = fresh.path, .is = fresh.new.?[0..900] },
        // 700 bytes, to become 1900.
        .{ .path = c1.path, .is = c1.old.? ++ zeros[0..1200] },
        .{ .path = c1.path, .is = c1.old.? ++ zeros[0..300] },
        .{ .path = c1.path, .is = c1.old.? ++ c1.new.?[700..1024] ++ zeros[0..876] },
        .{ .path = c1.path, .is = c1.old.? ++ c1.new.?[700..] },
        .{ .path = c1.path, .is = c1.new.?[0..512] ++ c1.old.?[512..] ++ c1.new.?[700..] },
        // The beginning is written once the end is safe, so not this; nor one byte within a sector.
        .{ .path = c1.path, .is = c1.new.?[0..512] ++ c1.old.?[512..] ++ zeros[0..1200], .ours = false },
        .{ .path = c1.path, .is = c1.old.? ++ c1.new.?[700..1000] ++ "x" ++ c1.new.?[1001..], .ours = false },
        // Not so: zeros where nothing was written yet, or that are too many, or one byte that is neither's.
        .{ .path = c1.path, .is = zeros[0..700], .ours = false },
        .{ .path = c1.path, .is = zeros[0..1900], .ours = false },
        .{ .path = fresh.path, .is = zeros[0..1301], .ours = false },
        .{ .path = fresh.path, .is = zeros[0..600] ++ "x" ++ zeros[0..699], .ours = false },
        .{ .path = c1.path, .is = c1.old.?[0..300], .ours = false },
        .{ .path = c2.path, .is = "", .ours = false },
    };
    for (cases, 0..) |case, i| for ([_]bool{ true, false }) |forward| for ([_]bool{ true, false }) |full| {
        errdefer std.debug.print("case {d}, forward {}, full {}\n", .{ i, forward, full });
        if (full and !case.ours) continue;
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        const a = w.arena.allocator();
        if (!forward) try giveUp(a, &w.c);
        try edit(&w.c, case.path, case.is, 0o644);
        if (full) {
            // Whole, though there is no room to go on.
            w.disk.room = 300;
            if (w.c.activate()) |_| {} else |e| try testing.expectEqual(error.NoSpaceLeft, e);
            for (files) |f| if (std.mem.eql(u8, f.path, case.path)) {
                const is = try content(&w.c, f.path);
                // One that nobody has got to yet is as it was.
                try testing.expect(same(is, f.old) or same(is, f.new) or same(is, case.is));
            };
            w.disk.room = std.math.maxInt(usize);
        }
        _ = try w.c.activate();
        try testing.expectEqual(@as(usize, if (case.ours) 0 else 1), try count(&w.c, saved_dir));
        if (case.ours) try expectAll(&w.c, forward);
    };
}

test "a file that one power cut left torn is still zpkg's own after another" {
    const zeros = &@as([1300]u8, @splat(0));
    const torn = [_]struct { path: []const u8, is: []const u8 }{
        .{ .path = files[0].path, .is = files[0].old.? ++ zeros[0..1200] },
        .{ .path = files[0].path, .is = files[0].old.? ++ zeros[0..300] },
        .{ .path = files[4].path, .is = zeros },
        // Not torn yet: the first cut may do that.
        .{ .path = files[0].path, .is = files[0].old.? },
        .{ .path = files[1].path, .is = files[1].new.? },
    };
    for (torn, 0..) |t, i| for ([_]bool{ true, false }) |forward| {
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        if (!forward) try giveUp(w.arena.allocator(), &w.c);
        try edit(&w.c, t.path, t.is, 0o644);
        var k: usize = 0;
        var finished = false;
        while (!finished) : (k += 1) for (0..16) |seed| {
            errdefer std.debug.print("file {d}, forward {}, cut at {d}, seed {d}\n", .{ i, forward, k, seed });
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var d = try w.disk.settle(a);
            d.budget = k;
            var c = world.clientOn(a, &d);
            _ = c.activate() catch |e| if (!d.cut) return e;
            finished = !d.cut;
            var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
            var after = try d.afterCut(a, if (seed == 0) .ordered else .sectors, prng.random());
            c = world.clientOn(a, &after);
            try c.fs.mkdirAll("run/zpkg");
            _ = try c.activate();
            try testing.expectEqual(0, try count(&c, saved_dir));
            try expectAll(&c, forward);
        };
        try testing.expect(k > 10);
    };
}

test "of a person's version there is a whole copy or none, whatever room there is" {
    const mine = text('m', 40_000);
    var full: usize = 0;
    var room: usize = 0;
    while (true) : (room += 1500) {
        errdefer std.debug.print("room {d}\n", .{room});
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        const a = w.arena.allocator();
        try edit(&w.c, files[0].path, mine, 0o644);
        w.disk.room = room;
        const done = if (w.c.activate()) |_| true else |e| e != error.NoSpaceLeft;
        var names: std.array_hash_map.String(void) = .empty;
        if (try w.c.fs.lstat(saved_dir) != null) try walkNames(a, w.c.fs, saved_dir, &names);
        var copies: usize = 0;
        for (names.keys()) |n| if ((try w.c.fs.lstat(n)).?.kind == .file) {
            copies += 1;
            try testing.expectEqualStrings(mine, try read(&w.c, n));
        };
        if (copies == 0) try testing.expectEqualStrings(mine, (try content(&w.c, files[0].path)).?);
        if (done) break;
        full += 1;
    }
    try testing.expect(full > 20);
}

test "a rollback stops where the configuration cannot be put in order, if its database can be read" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    const a = w.arena.allocator();
    try giveUp(a, &w.c);
    try edit(&w.c, files[0].path, "mine", 0o644);
    const before = try w.c.loadState();
    w.disk.room = 0;
    try testing.expectError(error.NoSpaceLeft, w.c.rollback(null));
    try testing.expectEqualDeep(before, try w.c.loadState());
    try testing.expectEqualStrings("mine", (try content(&w.c, files[0].path)).?);
}

test "gc keeps the kernel to fall back on, though nothing else says that it is needed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ world.base1, world.lib1 });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{ "base", "libgreet" });
    _ = try world.boot(a, &w.c);
    _ = try w.c.activate();
    try w.repo.publish(&.{world.base2});
    _ = try w.upgrade();
    _ = try world.boot(a, &w.c);
    _ = try w.c.activate();
    _ = try w.c.confirm();
    const s = try w.c.loadState();
    const kernel = try a.dupe(u8, s.good.kernel.path);
    try testing.expect(!std.mem.eql(u8, kernel, s.target.kernel.path));
    const h = try w.c.fs.openWrite(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.good.number}));
    try w.c.fs.setLen(h, 0);
    const tree = try std.fmt.allocPrint(a, "zpkg/gen/{d}/tree", .{s.good.number});
    for (try w.c.fs.list(a, tree)) |e| if (!std.mem.eql(u8, e.name, "lib")) {
        try w.c.fs.removeTree(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ tree, e.name }), 40);
    };
    try testing.expectEqual(1, (try w.c.fs.list(a, tree)).len);
    _ = try w.c.collect();
    try testing.expectEqualSlices(u64, &.{s.good.number}, w.c.unreadable.items);
    try testing.expectEqualStrings("kernel 1", try read(&w.c, kernel));
}

test "where the running generation is gone from the disk nothing goes by itself: its packages may be in use" {
    var w: World = .{ .arena = undefined };
    try started(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.c.activate();
    _ = try w.c.confirm();
    try w.repo.publish(&.{world.lib1});
    _ = try w.install(&.{"libgreet"});
    // It runs with a package that no later generation has.
    _ = try world.boot(a, &w.c);
    try w.c.fs.mkdirAll("run/zpkg");
    _ = try w.c.activate();
    const running = try w.c.loadState();
    for ([_][]const u8{ "1.0.1", "1.0.2" }) |v| {
        try w.repo.publish(&.{world.spec("libgreet", v, &.{}, &.{.{ .path = "lib/greet", .content = v }})});
        _ = try w.upgrade();
    }
    const s = try w.c.loadState();
    try testing.expectEqual(running.target.number, s.booted);
    try testing.expect(s.booted != s.target.number and s.booted != s.good.number);
    const packages = (try w.c.databaseOf(s.booted)).packages;
    try w.c.fs.removeTree(a, try std.fmt.allocPrint(a, "zpkg/gen/{d}", .{s.booted}), 40);
    w.c.sound = world.says_yes.sound();
    try testing.expectEqual(0, try w.c.freeLeftovers());
    for (packages) |p| try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(a, "zpkg/store/{s}", .{p.store})) != null);
}

test "a full disk's gc keeps what tells zpkg's own writing from a person's, also of an update given up since" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    const a = w.arena.allocator();
    // The second has its new version, and has to grow to get the old one back; the third is half way.
    try edit(&w.c, files[1].path, files[1].new.?, 0o644);
    try edit(&w.c, files[2].path, files[2].new.?[0..512] ++ files[2].old.?[512..], 0o644);
    try giveUp(a, &w.c);
    const s = try w.c.loadState();
    try testing.expect(s.plan != 0 and s.failed != 0 and s.failed != s.config);
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, text('x', 9000));
    w.disk.room = 0;
    _ = try w.c.collect();
    try testing.expectEqual(0, (try w.c.loadState()).plan);
    try testing.expectEqual(0, try count(&w.c, saved_dir));
    try expectAll(&w.c, false);
}

test "a number that was given up is not given again where the state does not know the highest" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    var s = try w.c.loadState();
    s.highest = 0;
    s.failed = 40;
    try pairOf(&w.c).write(w.arena.allocator(), &s.encode());
    _ = try w.install(&.{"libgreet"});
    try testing.expectEqual(41, (try w.c.loadState()).target.number);
}

test "gc names a file that found no place once, though it tried twice" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    try w.c.fs.unlink(files[1].path);
    try w.c.fs.mkdirNew(files[1].path);
    // The first has to grow, and there is no room for the one after the folder either.
    try edit(&w.c, files[0].path, files[0].new.?, 0o644);
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, text('x', 9000));
    w.disk.room = 0;
    _ = try w.c.collect();
    try testing.expectEqual(0, (try w.c.loadState()).plan);
    try testing.expectEqual(1, w.c.skipped.items.len);
    try testing.expectEqualStrings(files[1].path, w.c.skipped.items[0]);
}

test "an update that was given up is undone without its database" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    const a = w.arena.allocator();
    const given_up = (try w.c.loadState()).target.number;
    try giveUp(a, &w.c);
    try w.c.fs.unlink(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{given_up}));
    _ = try w.c.activate();
    const s = try w.c.loadState();
    try testing.expectEqual(0, s.plan);
    try testing.expectEqual(s.target.number, s.config);
    try expectAll(&w.c, false);
}

test "an undone plan counts as undone: nothing is put beside what has the place of a file" {
    var w: World = .{ .arena = undefined };
    try whileDue(&w);
    defer w.end();
    try giveUp(w.arena.allocator(), &w.c);
    const path = files[1].path;
    try w.c.fs.unlink(path);
    try w.c.fs.mkdirNew(path);
    _ = try w.c.activate();
    try testing.expectEqual(1, w.c.skipped.items.len);
    try testing.expect(try w.c.fs.lstat(try std.fmt.allocPrint(w.arena.allocator(), "{s}.zpkg-new", .{path})) == null);
}

test "where there is no room for a new file, no beginning of one stays, a power cut's neither" {
    for ([_]usize{ 0, 300 }) |room| {
        var w: World = .{ .arena = undefined };
        try whileDue(&w);
        defer w.end();
        for (files[0..2]) |f| try edit(&w.c, f.path, f.new.?, 0o644);
        const fresh = files[4];
        try edit(&w.c, fresh.path, &@as([700]u8, @splat(0)), 0o644);
        w.disk.room = room;
        try testing.expectError(error.NoSpaceLeft, w.c.activate());
        try testing.expect(try content(&w.c, fresh.path) == null);
        w.disk.room = std.math.maxInt(usize);
        _ = try w.c.activate();
        try expectAll(&w.c, true);
    }
}

test "a machine whose loader never wrote anything can be gone back on from a damaged database" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.lib1});
    defer w.end();
    const a = w.arena.allocator();
    w.c.config.has_loader = true;
    _ = try w.install(&.{"libgreet"});
    _ = try w.c.remove(&.{"libgreet"});
    const s = try w.c.loadState();
    try testing.expectEqual(0, s.booted);
    try w.c.fs.unlink(try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{s.target.number}));
    const r = try w.c.rollback(null);
    try testing.expectEqual(s.target.number, r.unreadable);
    try testing.expect(!r.restart);
    try testing.expectEqual(s.good.number, (try w.c.loadState()).target.number);
}

test "a state file is made anew only when what a killed zpkg had deleted is gone for good" {
    var w: World = .{ .arena = undefined };
    try started(&w);
    defer w.end();
    try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, "half");
    // The older one of the two is lost.
    const newest = (try pairOf(&w.c).read(w.arena.allocator())).?.seq;
    const other = try w.c.fs.readFile(w.arena.allocator(), "zpkg/state.0", 4096);
    try w.c.fs.unlink("zpkg/state.0");
    if ((try pairOf(&w.c).read(w.arena.allocator())).?.seq != newest) {
        try w.c.fs.writeNew("zpkg/state.0", 0o644, other.?);
        try w.c.fs.unlink("zpkg/state.1");
    }
    // An operation that writes nothing but the state.
    for ([_]enum { confirm, drop }{ .confirm, .drop }) |next| for (1..4) |writes| for (0..12) |seed| {
        errdefer std.debug.print("{t}, {d} writes, seed {d}\n", .{ next, writes, seed });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        try d.fs().unlink("zpkg/dl/9.zpk");
        d.budget = writes;
        var c = world.clientOn(a, &d);
        switch (next) {
            .confirm => _ = c.confirm() catch |e| if (!d.cut) return e,
            .drop => _ = c.rollback(null) catch |e| if (!d.cut) return e,
        }
        var prng: std.Random.DefaultPrng = .init(writes * 64 + seed);
        var after = try d.afterCut(a, .unordered, prng.random());
        try testing.expect(try after.fs().lstat("zpkg/dl/9.zpk") == null);
    };
}
