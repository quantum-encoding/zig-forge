//! Jobs on a pretend system of two disks, where any step can fail or be the last one. What must
//! hold afterwards: every file there was is somewhere, whole; nothing was replaced; nothing half
//! done is left under a name.

const std = @import("std");
const f = @import("zfiles_ui");
const jobs = f.jobs;
const testing = std.testing;
const expect = testing.expect;
const Fault = jobs.Fault;

const World = struct {
    arena: std.heap.ArenaAllocator,
    /// Path to content; null for a folder.
    nodes: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty,
    /// The step that fails, and how; after `stop` every step does nothing: the process is dead.
    step: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    how: Fault = error.DiskFull,
    stop: bool = false,
    dead: bool = false,
    /// Something else that happens just before a step.
    meanwhile: ?struct { at: usize, f: *const fn (*World) void } = null,
    /// From this step on the user wants it to stop.
    asked_at: usize = std.math.maxInt(usize),
    /// It comes as this program runs.
    asked_in: usize = std.math.maxInt(usize),
    /// What was flushed since it was made.
    flushed: []const u8 = "",
    unfinished: []const u8 = "",
    mv_leaves: bool = false,
    said: std.ArrayListUnmanaged([]const u8) = .empty,
    log: std.ArrayListUnmanaged([]const u8) = .empty,

    fn a(w: *World) std.mem.Allocator {
        return w.arena.allocator();
    }
    fn put(w: *World, path: []const u8, text: ?[]const u8) void {
        w.nodes.put(w.a(), w.a().dupe(u8, path) catch @panic("OOM"), if (text) |c| w.a().dupe(u8, c) catch @panic("OOM") else null) catch @panic("OOM");
    }
    fn of(ctx: *anyopaque) *World {
        return @ptrCast(@alignCast(ctx));
    }
    fn tick(w: *World) Fault!void {
        if (w.meanwhile) |m| if (m.at == w.step) m.f(w);
        defer w.step += 1;
        if (w.dead) return error.Failed;
        if (w.step == w.fail_at) {
            if (w.stop) w.dead = true;
            return w.how;
        }
    }
    fn disk(path: []const u8) u8 {
        return if (std.mem.startsWith(u8, path, "/usb")) 1 else 0;
    }
    fn parentOk(w: *World, path: []const u8) Fault!void {
        const p = f.names.parent(path);
        if (std.mem.eql(u8, p, "/")) return;
        const n = w.nodes.get(p) orelse return error.NotThere;
        if (n != null) return error.NotThere;
    }
    /// Everything at and under `path`, moved or copied to `to`.
    fn transfer(w: *World, path: []const u8, to: []const u8, keep: bool) void {
        const keys = w.a().dupe([]const u8, w.nodes.keys()) catch @panic("OOM");
        for (keys) |k| if (f.names.within(k, path)) {
            const v = w.nodes.get(k).?;
            if (!keep) _ = w.nodes.orderedRemove(k);
            w.put(std.fmt.allocPrint(w.a(), "{s}{s}", .{ to, k[path.len..] }) catch @panic("OOM"), v);
        };
    }
    fn drop(w: *World, path: []const u8) void {
        const keys = w.a().dupe([]const u8, w.nodes.keys()) catch @panic("OOM");
        for (keys) |k| if (f.names.within(k, path)) {
            _ = w.nodes.orderedRemove(k);
        };
    }

    fn rename(ctx: *anyopaque, from: []const u8, to: []const u8) Fault!void {
        const w = of(ctx);
        try w.tick();
        if (!w.nodes.contains(from)) return error.NotThere;
        try w.parentOk(to);
        if (w.nodes.contains(to)) return error.Exists;
        if (disk(from) != disk(to)) return error.OtherDisk;
        // A copy gets its name when it is on the disk.
        if (std.mem.indexOf(u8, from, "/.unfinished-") != null and !std.mem.eql(u8, w.flushed, from)) @panic("not flushed");
        if (f.names.within(to, from)) return error.IntoItself;
        w.transfer(from, to, false);
    }
    fn create(ctx: *anyopaque, path: []const u8, bytes: []const u8, _: bool) Fault!void {
        const w = of(ctx);
        try w.tick();
        try w.parentOk(path);
        if (w.nodes.contains(path)) return error.Exists;
        w.put(path, bytes);
    }
    fn makeDir(ctx: *anyopaque, path: []const u8, private: bool) Fault!void {
        const w = of(ctx);
        try expect_(private == (std.mem.indexOf(u8, path, "/new") == null));
        try w.tick();
        if (w.nodes.contains(path)) return error.Exists;
        try w.parentOk(path);
        w.put(path, null);
    }
    fn expect_(ok: bool) Fault!void {
        if (!ok) return error.Failed;
    }
    fn read(ctx: *anyopaque, path: []const u8, buf: []u8) Fault![]const u8 {
        const w = of(ctx);
        try w.tick();
        const c = (w.nodes.get(path) orelse return error.NotThere) orelse return error.Failed;
        @memcpy(buf[0..c.len], c);
        return buf[0..c.len];
    }
    fn remove(ctx: *anyopaque, path: []const u8) Fault!void {
        const w = of(ctx);
        try w.tick();
        if ((w.nodes.get(path) orelse return error.NotThere) == null) return error.Failed;
        _ = w.nodes.orderedRemove(path);
    }
    fn there(ctx: *anyopaque, path: []const u8) bool {
        const w = of(ctx);
        w.tick() catch return true;
        return w.nodes.contains(path);
    }
    fn flush(ctx: *anyopaque, path: []const u8) Fault!void {
        const w = of(ctx);
        try w.tick();
        if (!w.nodes.contains(path)) return error.NotThere;
        w.flushed = w.a().dupe(u8, path) catch @panic("OOM");
    }
    fn stopping(ctx: *anyopaque) bool {
        const w = of(ctx);
        return w.step >= w.asked_at;
    }
    fn run(ctx: *anyopaque, argv: []const []const u8, may_stop: bool, said: *jobs.Text) Fault!void {
        const w = of(ctx);
        w.log.append(w.a(), std.mem.join(w.a(), " ", argv) catch @panic("OOM")) catch @panic("OOM");
        const failing = w.step == w.fail_at and !w.dead;
        if (w.log.items.len > w.asked_in and may_stop) w.asked_at = 0;
        const cmd = argv[0];
        const end = argv.len;
        // Options end before the names, whatever those begin with.
        const dashes = for (argv, 0..) |s, i| {
            if (std.mem.eql(u8, s, "--")) break i;
        } else return error.Failed;
        if (std.mem.eql(u8, cmd, "/bin/rm")) {
            try w.tick();
            if (dashes + 2 != end or !has(argv, "--one-file-system")) @panic("rm");
            if (may_stop and stopping(ctx)) return error.Stopped;
            w.drop(argv[end - 1]);
            return;
        }
        if (dashes + 3 != end or !has(argv, "--update=none-fail") or !has(argv, "-T")) @panic("cp or mv");
        const from = argv[end - 2];
        const to = argv[end - 1];
        // A copy that fails, or is stopped, leaves a part; `mv` does not.
        if (may_stop and stopping(ctx)) {
            if (std.mem.eql(u8, cmd, "/bin/cp")) w.put(to, "part");
            return error.Stopped;
        }
        if (failing and std.mem.eql(u8, cmd, "/bin/cp")) w.put(to, "part");
        w.tick() catch |e| {
            said.add("cp: error writing '");
            said.add(to);
            said.add("': No space left on device\n");
            return e;
        };
        if (!w.nodes.contains(from)) return error.NotThere;
        try w.parentOk(to);
        if (w.nodes.contains(to)) return error.Exists;
        w.transfer(from, to, std.mem.eql(u8, cmd, "/bin/cp"));
        // `mv` may have to leave the original, though the file has arrived.
        if (w.mv_leaves and std.mem.eql(u8, cmd, "/bin/mv")) {
            w.transfer(to, from, true);
            said.add("mv: cannot remove 'x': Permission denied");
            return error.NotAllowed;
        }
    }

    fn has(argv: []const []const u8, option: []const u8) bool {
        return for (argv) |s| {
            if (std.mem.eql(u8, s, option)) break true;
        } else false;
    }

    fn told(ctx: *anyopaque, m: jobs.Message) void {
        const w = of(ctx);
        // A dead process says nothing.
        if (w.dead) return;
        switch (m) {
            .begin => {},
            .unfinished => |p| w.unfinished = w.a().dupe(u8, p) catch @panic("OOM"),
            .failed => |x| w.said.append(w.a(), w.a().dupe(u8, x.why) catch @panic("OOM")) catch @panic("OOM"),
        }
    }

    fn work(w: *World, job: jobs.Job) void {
        var r: jobs.Runner = .{
            .sys = .{ .ctx = w, .vt = &.{ .rename = rename, .create = create, .makeDir = makeDir, .read = read, .remove = remove, .there = there, .flush = flush, .run = run, .stopping = stopping } },
            .tools = .{ .cp = "/bin/cp", .mv = "/bin/mv", .rm = "/bin/rm" },
            .report = .{ .ctx = w, .f = told },
            .trash_dir = "/home/u/.local/share/Trash",
            .when = "2026-12-25T10:00:00",
            .tag = 0xabc,
            .arena = std.heap.ArenaAllocator.init(testing.allocator),
        };
        defer r.arena.deinit();
        r.work(job);
        // What the window does when the process has ended, however it did.
        if (w.unfinished.len > 0) w.drop(w.unfinished);
    }

    fn content(w: *World, path: []const u8) ?[]const u8 {
        return (w.nodes.get(path) orelse return null) orelse "(folder)";
    }
    fn count(w: *World, text: []const u8) usize {
        var n: usize = 0;
        for (w.nodes.values()) |v| if (v) |c| {
            n += @intFromBool(std.mem.eql(u8, c, text));
        };
        return n;
    }
};

const T = "/home/u/.local/share/Trash";

fn world() World {
    var w: World = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    for ([_][]const u8{ "/home", "/home/u", "/home/u/dir", "/home/u/dir/sub", "/usb", "/usb/dir" }) |d| w.put(d, null);
    w.put("/home/u/a", "A");
    w.put("/home/u/b", "B");
    w.put("/home/u/-rf", "R");
    w.put("/home/u/dir/one", "1");
    w.put("/home/u/dir/sub/two", "2");
    w.put("/usb/a", "UA");
    w.put("/usb/dir/x", "X");
    return w;
}

test "copy, move, rename, make a folder: here and across disks" {
    var w = world();
    defer w.arena.deinit();
    w.work(.{ .kind = .copy, .items = &.{ .{ .from = "/home/u/a", .to = "/home/u/dir/a" }, .{ .from = "/home/u/dir/sub", .to = "/usb/sub" }, .{ .from = "/home/u/-rf", .to = "/usb/-rf" } } });
    try testing.expectEqualStrings("A", w.content("/home/u/dir/a").?);
    try testing.expectEqualStrings("2", w.content("/usb/sub/two").?);
    try expect(w.count("A") == 2 and w.count("2") == 2 and w.count("R") == 2);
    w.work(.{ .kind = .move, .items = &.{ .{ .from = "/home/u/b", .to = "/home/u/dir/b" }, .{ .from = "/usb/dir", .to = "/home/u/usbdir" } } });
    try testing.expectEqualStrings("B", w.content("/home/u/dir/b").?);
    try testing.expectEqualStrings("X", w.content("/home/u/usbdir/x").?);
    try expect(w.count("B") == 1 and w.count("X") == 1 and w.content("/usb/dir") == null);
    w.work(.{ .kind = .rename, .items = &.{.{ .from = "/home/u/a", .to = "/home/u/z" }} });
    w.work(.{ .kind = .make_dir, .items = &.{.{ .to = "/home/u/new" }} });
    w.work(.{ .kind = .make_file, .items = &.{.{ .to = "/home/u/new.txt" }} });
    try expect(w.content("/home/u/z") != null and w.content("/home/u/new") != null and w.said.items.len == 0);
    // Only the copies and the move across disks needed a program.
    try testing.expectEqual(@as(usize, 4), w.log.items.len);
    try testing.expectEqualStrings("", w.unfinished);
}

test "nothing is replaced: a name that is taken is said to be, though it was free when it was asked" {
    for ([_]jobs.Kind{ .copy, .move, .rename }) |kind| for ([_][]const u8{ "/home/u/a", "/usb/a" }) |from| {
        if (kind == .rename and from[1] == 'u') continue;
        var w = world();
        defer w.arena.deinit();
        w.work(.{ .kind = kind, .items = &.{.{ .from = from, .to = "/home/u/b" }} });
        try testing.expectEqualStrings("There is something of that name already.", w.said.items[0]);
        try expect(w.count("B") == 1 and std.mem.eql(u8, w.content("/home/u/b").?, "B") and w.content(from) != null);
        // It appears at the last moment, whichever that is.
        for (0..6) |at| {
            var v = world();
            defer v.arena.deinit();
            v.meanwhile = .{ .at = at, .f = struct {
                fn f(x: *World) void {
                    if (x.content("/home/u/c") == null) x.put("/home/u/c", "SOMEBODY'S");
                }
            }.f };
            v.work(.{ .kind = kind, .items = &.{.{ .from = from, .to = "/home/u/c" }} });
            if (v.step > at) try expect(v.count("SOMEBODY'S") == 1 or v.said.items.len == 0);
            try expect(v.count("part") == 0 and (v.count("A") >= 1 and v.count("UA") >= 1));
        }
    };
}

test "replace: the old one is in the trash, with where it was" {
    for ([_]jobs.Kind{ .copy, .move }) |kind| for ([_][]const u8{ "/home/u/a", "/usb/a" }) |from| {
        var w = world();
        defer w.arena.deinit();
        const what = w.content(from).?;
        w.work(.{ .kind = kind, .items = &.{.{ .from = from, .to = "/home/u/b", .replace = true }} });
        try expect(w.said.items.len == 0);
        try testing.expectEqualStrings(what, w.content("/home/u/b").?);
        try testing.expectEqualStrings("B", w.content(T ++ "/files/b").?);
        try testing.expectEqualStrings("[Trash Info]\nPath=/home/u/b\nDeletionDate=2026-12-25T10:00:00\n", w.content(T ++ "/info/b.trashinfo").?);
        try expect((w.content(from) != null) == (kind == .copy));
    };
}

test "trash: names that are taken, from another disk, and back again" {
    var w = world();
    defer w.arena.deinit();
    w.work(.{ .kind = .trash, .items = &.{ .{ .from = "/home/u/a" }, .{ .from = "/usb/a" }, .{ .from = "/home/u/dir" }, .{ .from = "/usb/dir" } } });
    try expect(w.said.items.len == 0);
    try testing.expectEqualStrings("A", w.content(T ++ "/files/a").?);
    try testing.expectEqualStrings("UA", w.content(T ++ "/files/a (2)").?);
    try testing.expectEqualStrings("1", w.content(T ++ "/files/dir/one").?);
    try testing.expectEqualStrings("X", w.content(T ++ "/files/dir (2)/x").?);
    w.put("/usb/a", "NEW");
    w.work(.{ .kind = .restore, .items = &.{ .{ .from = T ++ "/files/a" }, .{ .from = T ++ "/files/a (2)" }, .{ .from = T ++ "/files/dir (2)" } } });
    // Its place was taken: it stays, record and all.
    try testing.expectEqual(@as(usize, 1), w.said.items.len);
    try testing.expectEqualStrings("NEW", w.content("/usb/a").?);
    try expect(w.content(T ++ "/files/a (2)") != null and w.content(T ++ "/info/a (2).trashinfo") != null);
    try expect(w.content("/home/u/a") != null and w.content("/usb/dir/x") != null and w.content(T ++ "/info/a.trashinfo") == null);
    // For good: only there, and only what is named.
    w.work(.{ .kind = .erase, .items = &.{ .{ .from = T ++ "/files/dir" }, .{ .from = "/home/u/b" }, .{ .from = T ++ "/files" }, .{ .from = T } } });
    try testing.expectEqual(@as(usize, 4), w.said.items.len);
    try expect(w.count("1") == 0 and w.count("B") == 1 and w.count("UA") == 1 and w.content(T ++ "/info/dir.trashinfo") == null);
    // The trash and what holds it cannot go into it.
    const steps = w.step;
    w.work(.{ .kind = .trash, .items = &.{ .{ .from = "/home" }, .{ .from = T } } });
    try testing.expectEqual(@as(usize, 6), w.said.items.len);
    // Nor is it tried: from another disk that would be left to `mv`.
    try testing.expectEqual(steps, w.step);
    try expect(w.content("/home/u/a") != null);
}

test "trash: a file there without a record keeps its name; names too long for a record" {
    var w = world();
    defer w.arena.deinit();
    for ([_][]const u8{ "/home/u/.local", "/home/u/.local/share", T, T ++ "/files", T ++ "/info" }) |d| w.put(d, null);
    w.put(T ++ "/files/a", "OLD");
    w.work(.{ .kind = .trash, .items = &.{.{ .from = "/home/u/a" }} });
    try testing.expectEqualStrings("OLD", w.content(T ++ "/files/a").?);
    try testing.expectEqualStrings("A", w.content(T ++ "/files/a (2)").?);
    try expect(w.content(T ++ "/info/a.trashinfo") == null);
    var name: [255]u8 = @splat('n');
    const path = try std.fmt.allocPrint(w.a(), "/home/u/{s}", .{&name});
    w.put(path, "LONG");
    w.put(try std.fmt.allocPrint(w.a(), "/usb/{s}", .{&name}), "LONG");
    w.work(.{ .kind = .trash, .items = &.{ .{ .from = path }, .{ .from = try std.fmt.allocPrint(w.a(), "/usb/{s}", .{&name}) } } });
    try expect(w.said.items.len == 0 and w.count("LONG") == 2);
    for (w.nodes.keys()) |k| try expect(f.names.base(k).len <= 255);
}

test "moved across disks, and the original could not go: both are there, and the record" {
    var w = world();
    defer w.arena.deinit();
    w.mv_leaves = true;
    w.work(.{ .kind = .trash, .items = &.{.{ .from = "/usb/a" }} });
    try testing.expectEqualStrings("You are not allowed to do that.", w.said.items[0]);
    try expect(w.count("UA") == 2 and w.content(T ++ "/files/a") != null and w.content(T ++ "/info/a.trashinfo") != null);
}

test "a folder cannot go into itself, by copying or moving" {
    for ([_]jobs.Kind{ .copy, .move }) |kind| {
        var w = world();
        defer w.arena.deinit();
        w.work(.{ .kind = kind, .items = &.{ .{ .from = "/home/u/dir", .to = "/home/u/dir/sub/dir" }, .{ .from = "/home/u/dir", .to = "/home/u/dir", .replace = true } } });
        try testing.expectEqual(@as(usize, 2), w.said.items.len);
        try expect(w.count("1") == 1 and w.count("2") == 1 and w.step == 0);
    }
}

/// What is in the trash can be put back.
fn records(w: *World) !void {
    for (w.nodes.keys()) |k| if (std.mem.eql(u8, f.names.parent(k), T ++ "/files")) {
        try expect(w.nodes.contains(try std.fmt.allocPrint(w.a(), T ++ "/info/{s}.trashinfo", .{f.names.base(k)})));
    };
}

test "for good: what could not go keeps its record" {
    for ([_]bool{ false, true }) |stop| for (0..3) |at| {
        var w = world();
        defer w.arena.deinit();
        w.work(.{ .kind = .trash, .items = &.{.{ .from = "/home/u/dir" }} });
        w.fail_at = w.step + at;
        w.stop = stop;
        w.work(.{ .kind = .erase, .items = &.{.{ .from = T ++ "/files/dir" }} });
        try records(&w);
        try expect((w.count("1") == 1) == (at == 0));
    };
}

test "whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done" {
    const Job = struct { jobs.Kind, []const jobs.Item };
    const files = [_][]const u8{ "A", "B", "R", "1", "2", "UA", "X" };
    var cases: usize = 0;
    for ([_]Job{
        .{ .copy, &.{ .{ .from = "/home/u/a", .to = "/usb/new" }, .{ .from = "/home/u/dir", .to = "/usb/b" } } },
        .{ .copy, &.{.{ .from = "/usb/a", .to = "/home/u/a", .replace = true }} },
        .{ .copy, &.{.{ .from = "/usb/dir", .to = "/home/u/dir", .replace = true }} },
        .{ .move, &.{ .{ .from = "/home/u/a", .to = "/home/u/b", .replace = true }, .{ .from = "/home/u/dir", .to = "/home/u/new" } } },
        .{ .move, &.{ .{ .from = "/usb/a", .to = "/home/u/a", .replace = true }, .{ .from = "/usb/dir", .to = "/home/u/new" } } },
        .{ .trash, &.{ .{ .from = "/home/u/dir" }, .{ .from = "/usb/dir" }, .{ .from = "/usb/a" } } },
        .{ .rename, &.{.{ .from = "/home/u/a", .to = "/home/u/new" }} },
    }) |j| {
        // The user stops it: no words of a failure, and nothing after it is begun.
        for (0..12) |at| {
            var w = world();
            defer w.arena.deinit();
            w.asked_at = at;
            w.work(.{ .kind = j[0], .items = j[1] });
            for (files) |c| try expect(w.count(c) > 0);
            try expect(w.count("part") == 0 and w.said.items.len == 0 and w.unfinished.len == 0);
            if (at == 0) try expect(w.step == 0);
        }
        for (0..3) |n| {
            var w = world();
            defer w.arena.deinit();
            w.asked_in = n;
            w.work(.{ .kind = j[0], .items = j[1] });
            for (files) |c| try expect(w.count(c) > 0);
            try expect(w.count("part") == 0 and w.said.items.len == 0 and w.unfinished.len == 0);
            try records(&w);
        }
        var steps: usize = 1;
        for ([_]bool{ false, true }) |stop| for ([_]Fault{ error.DiskFull, error.DiskFailed, error.NotAllowed, error.NotThere, error.ReadOnly, error.Failed }) |how| {
            var at: usize = 0;
            while (at <= steps) : (at += 1) {
                var w = world();
                defer w.arena.deinit();
                w.fail_at = at;
                w.how = how;
                w.stop = stop;
                w.work(.{ .kind = j[0], .items = j[1] });
                steps = @max(steps, w.step);
                cases += 1;
                for (files) |c| if (w.count(c) == 0) {
                    std.debug.print("{s} lost: {s}, step {d}, {s}, stop {}\n", .{ c, @tagName(j[0]), at, @errorName(how), stop });
                    return error.Lost;
                };
                try expect(w.count("part") == 0);
                for (w.nodes.keys()) |k| try expect(std.mem.indexOf(u8, k, ".unfinished") == null);
                try records(&w);
                if (!stop) {
                    // No record of what is not there; and where one was to be replaced, there is one.
                    for (w.nodes.keys()) |k| if (std.mem.eql(u8, f.names.parent(k), T ++ "/info")) {
                        const name = f.names.base(k);
                        try expect(w.nodes.contains(try std.fmt.allocPrint(w.a(), T ++ "/files/{s}", .{name[0 .. name.len - ".trashinfo".len]})));
                    };
                    for (j[1]) |i| if (i.replace) try expect(w.nodes.contains(i.to));
                }
                // A failure is told, unless it was one that did not matter.
                if (!stop and how == error.DiskFull and w.step > at and w.said.items.len > 0) try testing.expectEqualStrings("The disk is full.", w.said.items[0]);
            }
        };
    }
    try expect(cases > 400);
}

test "what a program says of a failure is said plainly, by the words it ends with" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "zcp: error writing '/usb/a': No space left on device\n", "The disk is full." },
        .{ "zcp: error reading 'x': Input/output error", "The disk failed: it may be damaged or gone." },
        .{ "zmv: cannot create regular file '/m/No space left on device': Read-only file system\n", "This disk cannot be written to." },
        // A file's name is no reason.
        .{ "zcp: skipping 'No space left on device'\n", "skipping 'No space left on device'" },
        .{ "zcp: not replacing '/usb/a'\n", "There is something of that name already." },
        .{ "zcp: a\x1b[31mb\nmore", "a\\x1B[31mb" },
        .{ "", "It failed, and nothing says why." },
    }) |c| {
        var b: [1400]u8 = undefined;
        try testing.expectEqualStrings(c[1], jobs.explain(&b, jobs.faultOf(c[0]), c[0]));
    }
}
