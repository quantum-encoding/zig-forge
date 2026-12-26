//! What zpkg deletes by itself, and what it leaves alone.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const crashfs = @import("crashfs.zig");
const testing = std.testing;
const vfs = zpkg.vfs;
const World = world.World;

/// Generations 1 (empty), 2 (libgreet 1.0.0) and 3 (1.1.0), 3 running; and three leftovers.
fn machine(w: *World) !void {
    try w.start(&.{world.lib1});
    errdefer w.end();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{world.lib2});
    _ = try w.upgrade();
    const fs = w.disk.fs();
    try fs.writeNew("zpkg/dl/7.zpk", 0o600, "half a package");
    try fs.mkdirNew("zpkg/gen/9");
    try fs.mkdirNew("zpkg/gen/9/tree");
    try fs.writeNew("zpkg/gen/9/db.json", 0o644, "{\"format\":1,\"num");
    try fs.mkdirNew("zpkg/store/9-new-1.0.0");
    try fs.writeNew("zpkg/store/9-new-1.0.0/new", 0o755, "new");
}
const in_machine = 3;
/// Names in them, with their own: each is asked about.
const names_in_machine = 1 + 3 + 2;

fn stays(w: *World, why: []const u8) !void {
    const before = w.disk.log.items.len;
    var kernel: world.Kernel = .{};
    w.c.sound = kernel.sound();
    w.c.left_alone = "";
    try testing.expectEqual(0, try w.c.freeLeftovers());
    try testing.expectEqual(before, w.disk.log.items.len);
    if (std.mem.indexOf(u8, w.c.left_alone, why) == null) {
        std.debug.print("said: {s}\n", .{w.c.left_alone});
        return error.OtherReason;
    }
}

test "leftovers go, each flushed, and what can be gone back to stays" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    var kernel: world.Kernel = .{};
    w.c.sound = kernel.sound();
    const from = w.disk.log.items.len;
    try testing.expectEqual(in_machine, try w.c.freeLeftovers());
    try testing.expectEqualStrings("", w.c.left_alone);
    try testing.expectEqual(0, try world.leftovers(a, &w.c));
    try testing.expectEqual(3, (try world.whole(a, &w.c)).len);
    // The first question is whether to look at all.
    try testing.expectEqual(1 + names_in_machine, kernel.asked);
    var flushed: usize = 0;
    for (w.disk.log.items[from..]) |op| flushed += @intFromBool(op.settled);
    // Inside the generation too, before its database goes and after it.
    try testing.expectEqual(in_machine + 2, flushed);
    try testing.expectEqual(0, try w.c.freeLeftovers());
    _ = try w.c.rollback(2);
    try world.expectNames("libgreet 1.0.0", a, &w.c);
}

test "nothing goes unless the kernel says yes, and nothing more once it no longer does" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const from = w.disk.log.items.len;
    w.c.sound = null;
    try testing.expectEqual(0, try w.c.freeLeftovers());
    for (0..names_in_machine + 1) |yes| {
        var d = try w.disk.settle(w.arena.allocator());
        const before = d.log.items.len;
        var c = world.clientOn(w.arena.allocator(), &d);
        var kernel: world.Kernel = .{ .left = yes };
        c.sound = kernel.sound();
        _ = try c.freeLeftovers();
        try testing.expectEqual(yes -| 1, d.log.items.len - before);
        try testing.expectEqual(yes + 1, kernel.asked);
        try testing.expectEqual(yes != 0, std.mem.indexOf(u8, c.left_alone, "NotSound") != null);
    }
    try testing.expectEqual(from, w.disk.log.items.len);
}

test "a generation that cannot be read is a leftover only if it is the newest of all" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    const fs = w.c.fs;
    // Older than what the state names.
    const old = try world.read(&w.c, "zpkg/gen/1/db.json");
    try fs.unlink("zpkg/gen/1/db.json");
    try stays(&w, "generation 1 cannot be read");
    try fs.writeNew("zpkg/gen/1/db.json", 0o644, old);
    // Newer than that, and a whole one is newer still.
    const ten = try std.mem.replaceOwned(u8, a, try world.read(&w.c, "zpkg/gen/3/db.json"), "\"number\": 3", "\"number\": 10");
    try testing.expect(std.mem.indexOf(u8, ten, "10") != null);
    try fs.mkdirNew("zpkg/gen/10");
    try fs.writeNew("zpkg/gen/10/db.json", 0o644, ten);
    const pair: zpkg.slots.Pair = .{ .fs = fs, .path = zpkg.state.path, .max = zpkg.state.State.encoded_len, .fixed = zpkg.state.file_size };
    var s = try w.c.loadState();
    // The state knows that neither was ever committed.
    {
        var d = try w.disk.settle(a);
        var c = world.clientOn(a, &d);
        c.sound = world.says_yes.sound();
        // Unless programs are found in it now.
        try d.fs().mkdirAll("run/zpkg");
        try d.fs().replaceLink("/zpkg/gen/10/tree", zpkg.client.current_link);
        try testing.expectEqual(0, try c.freeLeftovers());
        try testing.expectEqualStrings("generation 9 cannot be read", c.left_alone);
        try d.fs().replaceLink("/zpkg/gen/3/tree", zpkg.client.current_link);
        try testing.expectEqual(in_machine + 1, try c.freeLeftovers());
        try testing.expectEqual(3, (try world.whole(a, &c)).len);
    }
    // One written by an older zpkg does not.
    s.highest = 0;
    try pair.write(a, &s.encode());
    try stays(&w, "generation 9 cannot be read");
    // An update that was given up counts as named.
    try fs.removeTree(a, "zpkg/gen/10", 3);
    s.failed = 9;
    try pair.write(a, &s.encode());
    try stays(&w, "generation 9 cannot be read");
}

test "nothing goes while something is there that zpkg does not understand" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    const fs = w.c.fs;
    // Of a newer zpkg, or with another number than its folder.
    for ([_][]const u8{ "{\"format\":2,\"number\":9,\"things\":[]}", "{\"format\":1,\"number\":8,\"packages\":[]}" }) |text| {
        try fs.unlink("zpkg/gen/9/db.json");
        try fs.writeNew("zpkg/gen/9/db.json", 0o644, text);
        try stays(&w, "generation 9 is not as");
    }
    try fs.removeTree(a, "zpkg/gen/9", 3);
    try fs.mkdirNew("zpkg/gen/old");
    try stays(&w, "gen/old is not zpkg's");
    try fs.rmdir("zpkg/gen/old");
    // The generation that runs is not as it was committed.
    const path = "zpkg/gen/3/db.json";
    const text = try world.read(&w.c, path);
    try fs.unlink(path);
    try fs.writeNew(path, 0o644, "{\"format\":1,\"number\":3,\"packages\":[]}");
    try stays(&w, "generation 3 is not as");
    try fs.unlink(path);
    try fs.writeNew(path, 0o644, text);
    w.c.sound = world.says_yes.sound();
    try testing.expectEqual(2, try w.c.freeLeftovers());
}

test "nothing goes during a trial" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    _ = try w.upgrade();
    try w.c.fs.writeNew("zpkg/dl/7.zpk", 0o600, "half");
    try stays(&w, "");
}

/// A folder that lists names no filesystem should have.
const Hostile = struct {
    var real: *const vfs.Fs.VTable = undefined;
    var folder: []const u8 = "";
    var name: []const u8 = "";
    var kind: vfs.Kind = .dir;
    /// Something was looked at by a path that goes up. The simulated disk has no `..`; a real one has.
    var strayed = false;

    fn lstat(ctx: *anyopaque, path: []const u8) vfs.Error!?vfs.Stat {
        if (std.mem.indexOf(u8, path, "..") != null) strayed = true;
        return real.lstat(ctx, path);
    }

    fn list(ctx: *anyopaque, a: std.mem.Allocator, path: []const u8) vfs.Error![]vfs.Entry {
        const got = try real.list(ctx, a, path);
        if (!std.mem.eql(u8, path, folder)) return got;
        const out = try a.alloc(vfs.Entry, got.len + 1);
        @memcpy(out[0..got.len], got);
        out[got.len] = .{ .name = name, .kind = kind };
        return out;
    }
};

test "no name leads out of the three folders, and no link is followed" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    const fs = w.c.fs;
    try fs.mkdirNew("home");
    try fs.writeNew("home/letter", 0o600, "mine");
    // Links in a leftover go; what they lead to stays. Names that zpkg does not give stay.
    try fs.symlink("../../../home", "zpkg/store/9-new-1.0.0/out");
    try fs.symlink("../../home", "zpkg/store/8-link-1.0.0");
    try fs.mkdirNew("zpkg/store/mine");
    try fs.writeNew("zpkg/dl/notes", 0o600, "mine");
    try fs.writeNew("zpkg/dl/notes.zpk", 0o600, "mine");
    const table = fs.vtable.*;
    Hostile.real = &table;
    var changed = table;
    changed.list = Hostile.list;
    changed.lstat = Hostile.lstat;
    w.c.fs = .{ .ctx = fs.ctx, .vtable = &changed };
    w.c.sound = world.says_yes.sound();
    const cases = [_]struct { []const u8, []const u8, vfs.Kind }{
        // First, while that leftover is there: a name like these keeps it from going.
        .{ "zpkg/store/9-new-1.0.0", "../../../home/letter", .file },
        .{ "zpkg/store/9-new-1.0.0", "..", .dir },
        .{ "zpkg/dl", "../../home/letter", .file },
        .{ "zpkg/store", "5-x/../../../home", .dir },
        .{ "zpkg/store", "..", .dir },
    };
    for (cases) |case| {
        Hostile.folder, Hostile.name, Hostile.kind = case;
        _ = try w.c.freeLeftovers();
        try testing.expect(!Hostile.strayed);
        try testing.expectEqualStrings("mine", try world.read(&w.c, "home/letter"));
        try testing.expect(try fs.lstat("zpkg/store") != null);
    }
    Hostile.folder = "";
    _ = try w.c.freeLeftovers();
    try testing.expectEqualStrings("", w.c.left_alone);
    try testing.expect(try fs.lstat("zpkg/store/9-new-1.0.0") == null);
    for ([_][]const u8{ "zpkg/store/mine", "zpkg/dl/notes", "zpkg/dl/notes.zpk", "zpkg/store/8-link-1.0.0", "home/letter" }) |p| try testing.expect(try fs.lstat(p) != null);
    try testing.expectEqual(3, (try world.whole(a, &w.c)).len);
}

test "a folder that is a link is not looked into" {
    for ([_][]const u8{ "zpkg/dl", "zpkg/store" }) |folder| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{world.lib1});
        defer w.end();
        const fs = w.c.fs;
        try fs.mkdirNew("home");
        try fs.writeNew("home/7.zpk", 0o600, "mine");
        try fs.mkdirNew("home/7-mine-1.0.0");
        try fs.rmdir(folder);
        try fs.symlink("../home", folder);
        try stays(&w, "is no directory");
    }
}

test "a deletion that fails is the last" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    w.c.sound = world.says_yes.sound();
    const fs = w.c.fs;
    var changed = fs.vtable.*;
    changed.rmdir = struct {
        fn no(_: *anyopaque, _: []const u8) vfs.Error!void {
            return error.IoFailed;
        }
    }.no;
    w.c.fs = .{ .ctx = fs.ctx, .vtable = &changed };
    // The download goes; then a folder of the generation does not.
    try testing.expectEqual(1, try w.c.freeLeftovers());
    try testing.expectEqualStrings("zpkg/gen/9: IoFailed", w.c.left_alone);
    try testing.expect(try fs.lstat("zpkg/store/9-new-1.0.0/new") != null);
    w.c.fs = fs;
    try testing.expectEqual(in_machine - 1, try w.c.freeLeftovers());
}

test "a generation that lists a package which is not there keeps everything; one without packages does not" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    // An older one, and then the one that runs.
    for ([_]u64{ 2, 3 }) |n| {
        const store = (try w.c.databaseOf(n)).packages[0].store;
        var d = try w.disk.settle(a);
        try d.fs().removeTree(a, try std.fmt.allocPrint(a, "zpkg/store/{s}", .{store}), 4);
        var other: World = .{ .arena = w.arena, .disk = d };
        other.c = world.clientOn(a, &other.disk);
        try stays(&other, "is not as");
    }
    // Generation 1 has none.
    try testing.expectEqual(0, (try w.c.databaseOf(1)).packages.len);
    w.c.sound = world.says_yes.sound();
    try testing.expectEqual(in_machine, try w.c.freeLeftovers());
}

test "half a leftover is never taken for a package's own, wherever the deletion was cut" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    try w.repo.publish(&.{world.spec("new", "1.0.0", &.{}, &.{.{ .path = "bin/other", .content = "other" }})});
    var k: usize = 0;
    var halves: usize = 0;
    var finished = false;
    while (!finished) : (k += 1) for ([_]crashfs.Model{ .ordered, .unordered, .unordered, .unordered }, 0..) |model, seed| {
        errdefer std.debug.print("cut at {d}, {t} {d}\n", .{ k, model, seed });
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        d.budget = k;
        var c = world.clientOn(a, &d);
        c.sound = world.says_yes.sound();
        _ = try c.freeLeftovers();
        finished = !d.cut;
        var prng: std.Random.DefaultPrng = .init(k * 64 + seed);
        var after = try d.afterCut(a, model, prng.random());
        // Without the kernel's word, so that the half is still there when the number is chosen.
        c = world.clientOn(a, &after);
        const old = "zpkg/store/9-new-1.0.0";
        const half = try c.fs.lstat(old) != null;
        halves += @intFromBool(half and try c.fs.lstat(old ++ "/new") == null);
        var u = try c.refresh(w.repo.fetcher());
        _ = try c.install(&u, &.{.{ .name = "new" }});
        const got = (try c.list()).find("new").?.store;
        try testing.expectEqual(half, !std.mem.eql(u8, got, "9-new-1.0.0") and !std.mem.eql(u8, got, "4-new-1.0.0") and !std.mem.eql(u8, got, "3-new-1.0.0"));
        try testing.expectEqual(0, (try c.verify()).len);
        // And the next run with it takes the half away.
        c.sound = world.says_yes.sound();
        c.left_alone = "";
        _ = try c.freeLeftovers();
        if (c.left_alone.len == 0) try testing.expect(try c.fs.lstat(old) == null);
        try testing.expectEqual(0, (try c.verify()).len);
    };
    try testing.expect(halves != 0);
}

test "configuration that was due is finished once, though the network then fails twice" {
    var w: World = .{ .arena = undefined };
    try world.dueOnFullDisk(&w, .confirmed);
    defer w.end();
    w.disk.room = std.math.maxInt(usize);
    w.c.sound = world.says_yes.sound();
    var changes: [2]usize = undefined;
    for (&changes) |*n| {
        const from = w.disk.log.items.len;
        _ = try w.c.freeLeftovers();
        n.* = w.disk.log.items.len - from;
        const s = try w.c.loadState();
        try testing.expectEqual(0, s.plan);
        try testing.expectEqual(s.target.number, s.config);
        try testing.expectEqualStrings(world.due_conf, try world.read(&w.c, "etc/due.conf"));
        // A repository without anything stands for no network.
        const files = w.repo.files;
        w.repo.files = .empty;
        try testing.expectError(error.NotFound, w.c.refresh(w.repo.fetcher()));
        w.repo.files = files;
    }
    try testing.expect(changes[0] != 0);
    try testing.expectEqual(0, changes[1]);
    // An edit made in between is a person's, and stays.
    const h = try w.c.fs.openWrite("etc/due.conf");
    try w.c.fs.write(h, 0, "mine");
    _ = try w.c.freeLeftovers();
    try testing.expectEqualStrings("mine", (try world.read(&w.c, "etc/due.conf"))[0..4]);
}

test "gc asks the kernel too, before each name, unless it never says anything or a person insists" {
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    const a = w.arena.allocator();
    var all: world.Kernel = .{};
    var copy = try w.disk.settle(a);
    var c0 = world.clientOn(a, &copy);
    c0.sound = all.sound();
    const things = try c0.collect();
    const gone = all.asked - 1;
    try testing.expect(things > in_machine and gone > names_in_machine);
    for (0..gone + 2) |yes| {
        var d = try w.disk.settle(a);
        const before = d.log.items.len;
        var c = world.clientOn(a, &d);
        var kernel: world.Kernel = .{ .left = yes };
        c.sound = kernel.sound();
        const got = c.collect();
        if (yes <= gone) try testing.expectError(error.NotSound, got) else _ = try got;
        try testing.expectEqual(yes -| 1, d.log.items.len - before);
        try testing.expectEqual(0, (try c.verify()).len);
    }
    for ([_]bool{ true, false }) |silent| {
        var d = try w.disk.settle(a);
        var c = world.clientOn(a, &d);
        var kernel: world.Kernel = .{ .left = 0, .silent = silent };
        c.sound = kernel.sound();
        try testing.expectEqual(@as(zpkg.client.Client.Word, if (silent) .none else .not_sound), c.word());
        c.even_if_damaged = !silent;
        try testing.expectEqual(things, try c.collect());
        try testing.expectEqual(0, try world.leftovers(a, &c));
    }
}

test "the kernel is asked about each folder that a name goes from: another disk may be mounted there" {
    const Elsewhere = struct {
        fn maps(_: *anyopaque, folder: []const u8) bool {
            return !std.mem.startsWith(u8, folder, "zpkg/store/9-new-1.0.0");
        }
    };
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    w.c.sound = .{ .ctx = undefined, .maps = Elsewhere.maps };
    _ = try w.c.freeLeftovers();
    try testing.expect(std.mem.indexOf(u8, w.c.left_alone, "NotSound") != null);
    try testing.expectEqualStrings("new", try world.read(&w.c, "zpkg/store/9-new-1.0.0/new"));
}

test "a database that is there and cannot be opened is no leftover's" {
    const Lost = struct {
        var real: *const vfs.Fs.VTable = undefined;
        fn openRead(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Handle {
            return if (std.mem.eql(u8, path, "zpkg/gen/9/db.json")) error.FileNotFound else real.openRead(ctx, path);
        }
    };
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    Lost.real = w.c.fs.vtable;
    var table = w.c.fs.vtable.*;
    table.openRead = Lost.openRead;
    w.c.fs.vtable = &table;
    try stays(&w, "generation 9");
}

test "where the kernel ends a deletion half way, what went does not come back once this run has written" {
    const half = "zpkg/store/9-new-1.0.0/new";
    var w: World = .{ .arena = undefined };
    try machine(&w);
    defer w.end();
    for (1..5) |writes| for (0..8) |seed| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = try w.disk.settle(a);
        var c = world.clientOn(a, &d);
        // One question first, and then one for each name but the last.
        var kernel: world.Kernel = .{ .left = names_in_machine };
        c.sound = kernel.sound();
        try testing.expectEqual(in_machine - 1, try c.freeLeftovers());
        try testing.expect(try d.fs().lstat(half) == null);
        try testing.expect(try d.fs().lstat(zpkg.vfs.parentOf(half)) != null);
        d.budget = writes + 1; // the flush
        _ = if (c.refresh(w.repo.fetcher())) |_| {} else |_| {};
        d.cut = false;
        var prng: std.Random.DefaultPrng = .init(writes * 64 + seed);
        var after = try d.afterCut(a, .unordered, prng.random());
        try testing.expect(try after.fs().lstat(half) == null);
    };
}
