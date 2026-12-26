//! What the client does when nothing goes wrong, and what it refuses.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const testing = std.testing;
const now = world.now;
const day = world.day;
const spec = world.spec;
const system = world.system;
const expectNames = world.expectNames;
const read = world.read;
const readLive = world.readLive;
const World = world.World;
const lib1 = world.lib1;
const lib2 = world.lib2;
const lib3 = world.lib3;
const hello1 = world.hello1;
const hello2 = world.hello2;
const boot = world.boot;
const booted = world.booted;

test "install brings dependencies, upgrade moves both, remove takes what nobody needs" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, hello1, lib3 });
    defer w.end();
    const a = w.arena.allocator();
    try expectNames("", a, &w.c);
    const r = try w.install(&.{"hello"});
    try testing.expectEqual(2, r.changes.len);
    try expectNames("hello 1.0.0, libgreet 1.0.0", a, &w.c);
    try testing.expectEqualStrings("hello 1", try readLive(&w.c, "bin/hello"));
    try testing.expectEqualStrings("conf 1", try read(&w.c, "etc/hello.conf"));
    try testing.expectEqual(0, (try w.install(&.{"hello"})).generation);

    try w.repo.publish(&.{ lib2, hello2 });
    _ = try w.upgrade();
    // 2.0.0 is newer, but hello does not take it.
    try expectNames("hello 1.2.0, libgreet 1.1.0", a, &w.c);
    try testing.expectEqualStrings("hello 2", try readLive(&w.c, "bin/hello"));
    try testing.expectEqualStrings("conf 2", try read(&w.c, "etc/hello.conf"));
    try testing.expectEqualStrings("(none)", try read(&w.c, "etc/old.conf"));

    _ = try w.c.rollback(null);
    try expectNames("hello 1.0.0, libgreet 1.0.0", a, &w.c);
    try testing.expectEqualStrings("conf 1", try read(&w.c, "etc/hello.conf"));
    _ = try w.c.rollback(null);
    try expectNames("hello 1.2.0, libgreet 1.1.0", a, &w.c);

    try testing.expectError(error.StillNeeded, w.c.remove(&.{"libgreet"}));
    try testing.expectEqualStrings("hello", w.c.report.needed_by);
    try testing.expectError(error.NotInstalled, w.c.remove(&.{"nothing"}));
    _ = try w.c.remove(&.{"hello"});
    try expectNames("", a, &w.c);
    try testing.expectEqualStrings("(none)", try read(&w.c, "etc/hello.conf"));
}

test "configuration a person changed is kept, with the new version beside it" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, hello1 });
    defer w.end();
    _ = try w.install(&.{"hello"});
    const fs = w.disk.fs();
    try fs.unlink("etc/hello.conf");
    try fs.writeNew("etc/hello.conf", 0o600, "mine");
    try fs.unlink("etc/old.conf");
    try fs.writeNew("etc/old.conf", 0o600, "mine too");
    try w.repo.publish(&.{ lib2, hello2 });
    const r = try w.upgrade();
    try testing.expectEqual(1, r.kept.len);
    try testing.expectEqualStrings("etc/hello.conf", r.kept[0]);
    try testing.expectEqualStrings("mine", try read(&w.c, "etc/hello.conf"));
    try testing.expectEqualStrings("conf 2", try read(&w.c, "etc/hello.conf.zpkg-new"));
    // The new version has no old.conf, but this one is the person's now.
    try testing.expectEqualStrings("mine too", try read(&w.c, "etc/old.conf"));
    _ = try w.c.remove(&.{"hello"});
    try testing.expectEqualStrings("mine", try read(&w.c, "etc/hello.conf"));
}

test "resolver: backtracks from the newest, says who asked, prefers what is there" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{
        spec("app", "1.0.0", &.{ .{ .name = "x", .version = "*" }, .{ .name = "y", .version = "*" } }, &.{}),
        spec("x", "1.0.0", &.{.{ .name = "z", .version = "=1.0.0" }}, &.{}),
        spec("x", "2.0.0", &.{.{ .name = "z", .version = "=2.0.0" }}, &.{}),
        spec("y", "1.0.0", &.{.{ .name = "z", .version = "<2.0.0" }}, &.{}),
        spec("z", "1.0.0", &.{}, &.{}),
        spec("z", "2.0.0", &.{}, &.{}),
        spec("z", "3.0.0-beta", &.{}, &.{}),
        spec("bad", "1.0.0", &.{.{ .name = "z", .version = ">=9.0.0" }}, &.{}),
        spec("loop-a", "1.0.0", &.{.{ .name = "loop-b", .version = "*" }}, &.{}),
        spec("loop-b", "1.0.0", &.{.{ .name = "loop-a", .version = "*" }}, &.{}),
    });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"app"});
    try expectNames("app 1.0.0, x 1.0.0, y 1.0.0, z 1.0.0", a, &w.c);
    try testing.expectError(error.Unsatisfiable, w.install(&.{"bad"}));
    try testing.expectEqualStrings("z", w.c.report.name);
    try testing.expectEqualStrings("bad", w.c.report.needed_by);
    try testing.expectError(error.Unsatisfiable, w.install(&.{"no-such"}));
    try expectNames("app 1.0.0, x 1.0.0, y 1.0.0, z 1.0.0", a, &w.c);
    _ = try w.install(&.{"loop-a"});
    _ = try w.c.remove(&.{ "app", "loop-a" });
    try expectNames("", a, &w.c);
    // A pre-release only when asked for.
    _ = try w.install(&.{"z"});
    try expectNames("z 2.0.0", a, &w.c);
    _ = try w.install(&.{"z=3.0.0-beta"});
    try expectNames("z 3.0.0-beta", a, &w.c);
}

test "two packages with one file are refused; a shared directory is not" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{
        spec("one", "1.0.0", &.{}, &.{.{ .path = "bin/tool", .content = "1" }}),
        spec("two", "1.0.0", &.{}, &.{.{ .path = "bin/tool", .content = "2" }}),
        spec("three", "1.0.0", &.{}, &.{.{ .path = "bin/other", .content = "3" }}),
        spec("four", "1.0.0", &.{}, &.{.{ .path = "bin", .content = "a file" }}),
    });
    defer w.end();
    _ = try w.install(&.{ "one", "three" });
    try testing.expectError(error.FileConflict, w.install(&.{"two"}));
    try testing.expectEqualStrings("bin/tool", w.c.conflict);
    try testing.expectError(error.FileConflict, w.install(&.{"four"}));
    try expectNames("one 1.0.0, three 1.0.0", w.arena.allocator(), &w.c);
}

test "a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, hello1 });
    defer w.end();
    const a = w.arena.allocator();
    const old_timestamp = w.repo.files.get("timestamp.json").?;
    const sha = std.fmt.bytesToHex(w.repo.list.items[0].sha256, .lower);
    const name = try std.fmt.allocPrint(a, "libgreet/{s}.libgreet-1.0.0-x86_64.zpk", .{sha});
    const real = w.repo.files.get(name).?;
    const altered = try a.dupe(u8, real);
    altered[altered.len - 1500] ^= 1;
    try w.repo.files.put(a, name, altered);
    try testing.expectError(error.HashMismatch, w.install(&.{"libgreet"}));
    try w.repo.files.put(a, name, real[0 .. real.len - 1]);
    if (w.install(&.{"libgreet"})) |_| return error.Accepted else |_| {}
    const longer = try std.mem.concat(a, u8, &.{ real, "x" });
    try w.repo.files.put(a, name, longer);
    try testing.expectError(error.TooLarge, w.install(&.{"libgreet"}));
    try w.repo.files.put(a, name, real);
    try expectNames("", a, &w.c);

    try w.repo.publish(&.{lib2});
    _ = try w.install(&.{"libgreet"});
    try expectNames("libgreet 1.1.0", a, &w.c);
    try w.repo.files.put(a, "timestamp.json", old_timestamp);
    try testing.expectError(error.Rollback, w.upgrade());
    try w.repo.publish(&.{});
    w.c.now = now + 11 * day;
    try testing.expectError(error.Expired, w.upgrade());
    w.c.now = now - 1;
    try testing.expectError(error.ClockWentBack, w.upgrade());
}

test "signed metadata and archive must describe the same package" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    // The signer was handed other metadata than the package has.
    w.repo.list.items[0].info.depends = &.{.{ .name = "libgreet2", .version = "*" }};
    try w.repo.publish(&.{spec("libgreet2", "1.0.0", &.{}, &.{})});
    try testing.expectError(error.SignedInfoMismatch, w.install(&.{"libgreet"}));
    try expectNames("", w.arena.allocator(), &w.c);
}

test "verify finds what was altered, removed and added" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, hello1 });
    defer w.end();
    _ = try w.install(&.{"hello"});
    const db = try w.c.list();
    const a = w.arena.allocator();
    const fs = w.disk.fs();
    const dir = try std.fmt.allocPrint(a, "zpkg/store/{s}", .{db.find("hello").?.store});
    const h = try fs.openWrite(try std.fmt.allocPrint(a, "{s}/bin/hello", .{dir}));
    try fs.write(h, 0, "HELLO");
    try testing.expectEqual(1, (try w.c.verify()).len);
    try fs.unlink(try std.fmt.allocPrint(a, "{s}/etc/old.conf", .{dir}));
    try fs.writeNew(try std.fmt.allocPrint(a, "{s}/bin/extra", .{dir}), 0o755, "");
    try testing.expectEqual(3, (try w.c.verify()).len);
    try fs.unlink(try std.fmt.allocPrint(a, "zpkg/gen/{d}/tree/lib/greet", .{db.number}));
    try testing.expectEqual(4, (try w.c.verify()).len);
}

test "gc keeps the present and the previous generation, and nothing else" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, hello1 });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"hello"});
    try w.repo.publish(&.{ lib2, hello2 });
    _ = try w.upgrade();
    _ = try w.c.remove(&.{"hello"});
    try testing.expect(try w.c.collect() > 0);
    try testing.expectEqual(2, (try w.c.fs.list(a, "zpkg/gen")).len);
    try testing.expectEqual(2, (try w.c.fs.list(a, "zpkg/store")).len);
    try expectNames("", a, &w.c);
    _ = try w.c.rollback(null);
    try expectNames("hello 1.2.0, libgreet 1.1.0", a, &w.c);
    // The rollback's own plan.
    try testing.expectEqual(1, try w.c.collect());
    try testing.expectEqual(0, try w.c.collect());
}

// ---- system updates ----

test "a system update waits for its boot, and stays once confirmed" {
    var w: World = .{ .arena = undefined };
    try booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    const r = try w.upgrade();
    try testing.expect(r.restart);
    try expectNames("base 1.0.0", a, &w.c);
    try testing.expectEqualStrings("motd 1", try read(&w.c, "etc/motd"));
    try testing.expectError(error.NotBootedYet, w.c.confirm());
    try testing.expectError(error.UpdatePending, w.upgrade());

    try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
    _ = try w.c.activate();
    try expectNames("base 2.0.0", a, &w.c);
    try testing.expectEqualStrings("init 2", try readLive(&w.c, "bin/init"));
    try testing.expectEqualStrings("motd 2", try read(&w.c, "etc/motd"));
    _ = try w.c.confirm();
    try testing.expectError(error.NoUpdatePending, w.c.confirm());
    for (0..5) |_| try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
}

/// Stands for /dev/trial. Told, it looks at what a power cut at that moment would leave.
const Kernel = struct {
    w: *World,
    told: usize = 0,
    refuses: bool = false,

    fn end(ctx: *anyopaque) anyerror!void {
        const k: *Kernel = @ptrCast(@alignCast(ctx));
        k.told += 1;
        var prng: std.Random.DefaultPrng = .init(k.told);
        for (0..50) |_| {
            var left = try k.w.disk.afterCut(k.w.arena.allocator(), .unordered, prng.random());
            var c = world.clientOn(k.w.arena.allocator(), &left);
            try testing.expectEqual(.confirmed, (try c.loadState()).status);
        }
        if (k.refuses) return error.Refused;
    }
};

/// The simulated disk, on which one write or flush fails, and does nothing.
const Failing = struct {
    disk: *@import("crashfs.zig").CrashFs,
    vtable: zpkg.vfs.Fs.VTable = undefined,
    left: usize,
    failed: ?enum { write, sync, sync_dir } = null,

    fn fs(f: *Failing) zpkg.vfs.Fs {
        f.vtable = f.disk.fs().vtable.*;
        f.vtable.write = write;
        f.vtable.sync = sync;
        f.vtable.syncDir = syncDir;
        return .{ .ctx = f.disk, .vtable = &f.vtable };
    }
    var active: *Failing = undefined;
    fn fails(what: @typeInfo(@FieldType(Failing, "failed")).optional.child) bool {
        if (active.left == 0 and active.failed == null) {
            active.failed = what;
            return true;
        }
        active.left -|= 1;
        return false;
    }
    fn write(_: *anyopaque, h: zpkg.vfs.Handle, offset: u64, bytes: []const u8) zpkg.vfs.Error!void {
        return if (fails(.write)) error.IoFailed else active.disk.fs().write(h, offset, bytes);
    }
    fn sync(_: *anyopaque, h: zpkg.vfs.Handle) zpkg.vfs.Error!void {
        return if (fails(.sync)) error.IoFailed else active.disk.fs().sync(h);
    }
    fn syncDir(_: *anyopaque, path: []const u8) zpkg.vfs.Error!void {
        return if (fails(.sync_dir)) error.IoFailed else active.disk.fs().syncDir(path);
    }
};

test "the kernel hears of a confirmation that a power cut cannot undo, and of no other" {
    var steps: usize = 0;
    var flushes: usize = 0;
    var writes: usize = 0;
    while (true) : (steps += 1) {
        var w: World = .{ .arena = undefined };
        try booted(&w);
        defer w.end();
        const a = w.arena.allocator();
        var k: Kernel = .{ .w = &w };
        w.c.kernel_trial = .{ .ctx = &k, .end = Kernel.end };
        _ = try w.upgrade();
        try testing.expectError(error.NotBootedYet, w.c.confirm());
        try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
        _ = try w.c.activate();
        var failing: Failing = .{ .disk = &w.disk, .left = steps };
        Failing.active = &failing;
        w.c.fs = failing.fs();
        const number = w.c.confirm() catch {
            try testing.expectEqual(0, k.told);
            if (failing.failed.? == .write) writes += 1 else flushes += 1;
            try testing.expect(steps < 100);
            continue;
        };
        try testing.expectEqual(null, failing.failed);
        try testing.expectEqual(1, k.told);
        try testing.expectEqual(null, w.c.kernel_trial_error);
        try testing.expectEqual(number, (try w.c.loadState()).target.number);
        try testing.expectError(error.NoUpdatePending, w.c.confirm());
        try testing.expectEqual(1, k.told);
        break;
    }
    // The newest state's file and directory are flushed, then the other one is written and flushed.
    try testing.expectEqual(1, writes);
    try testing.expectEqual(3, flushes);
}

test "a kernel that does not take the word leaves the update confirmed" {
    var w: World = .{ .arena = undefined };
    try booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    _ = try boot(a, &w.c);
    var k: Kernel = .{ .w = &w, .refuses = true };
    w.c.kernel_trial = .{ .ctx = &k, .end = Kernel.end };
    _ = try w.c.confirm();
    try testing.expectEqual(error.Refused, w.c.kernel_trial_error.?);
    for (0..5) |_| try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
}

test "where the loader reads the state, no system package before it has done so" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ world.base1, lib1 });
    defer w.end();
    const a = w.arena.allocator();
    w.c.config.has_loader = true;
    try testing.expectError(error.LoaderNotSeen, w.install(&.{"base"}));
    try testing.expectEqual(0, (try w.c.fs.list(a, "zpkg/store")).len);
    _ = try w.install(&.{"libgreet"});
    try expectNames("libgreet 1.0.0", a, &w.c);
    _ = try boot(a, &w.c);
    _ = try w.c.activate();
    try testing.expect((try w.install(&.{"base"})).restart);
    try testing.expectEqualStrings("kernel 1", try boot(a, &w.c));
}

test "nor is one taken away before the loader has read the state" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{world.base1});
    defer w.end();
    _ = try w.install(&.{"base"});
    w.c.config.has_loader = true;
    try testing.expectError(error.LoaderNotSeen, w.c.remove(&.{"base"}));
    try testing.expectError(error.LoaderNotSeen, w.c.rollback(null));
    try expectNames("base 1.0.0", w.arena.allocator(), &w.c);
}

test "on a read-only disk a generation is linked, and its configuration waits" {
    var w: World = .{ .arena = undefined };
    try booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
    w.disk.read_only = true;
    _ = try w.c.activate();
    try testing.expectEqualStrings("init 2", try readLive(&w.c, "bin/init"));
    try testing.expectEqualStrings("motd 1", try read(&w.c, "etc/motd"));
    try testing.expectError(error.ReadOnly, w.c.confirm());
    w.disk.read_only = false;
    _ = try w.c.activate();
    try testing.expectEqualStrings("motd 2", try read(&w.c, "etc/motd"));
}

test "one state file is enough, whichever it is, and the next change makes the other one again" {
    for ([_][]const u8{ "zpkg/state.0", "zpkg/state.1" }) |lost| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{ lib1, hello1 });
        defer w.end();
        const a = w.arena.allocator();
        _ = try w.install(&.{"hello"});
        var before = try w.c.loadState();
        // The older of the two, by writing the same once more if need be.
        if (try newestIs(a, w.c.fs, lost)) try rewrite(a, w.c.fs, before);
        try w.c.fs.unlink(lost);
        // Which numbers have been given is not known then: the lost one could have been the newer one.
        try testing.expectEqual(before.target.number, before.highest);
        before.or_higher = true;
        try testing.expectEqualDeep(before, try w.c.loadState());
        try testing.expectError(error.AlreadySetUp, w.c.setUp(w.repo.root));
        _ = try w.c.remove(&.{"hello"});
        try expectNames("", a, &w.c);
        try testing.expect(try w.c.fs.lstat(lost) != null);
        const after = try w.c.loadState();
        try testing.expectEqual(after.target.number, after.highest);
        try testing.expect(!after.or_higher);
    }
}

fn pairOf(fs: zpkg.vfs.Fs) zpkg.slots.Pair {
    return .{ .fs = fs, .path = zpkg.state.path, .max = zpkg.state.State.encoded_len, .fixed = zpkg.state.file_size };
}
fn rewrite(a: std.mem.Allocator, fs: zpkg.vfs.Fs, s: zpkg.state.State) !void {
    try pairOf(fs).write(a, &s.encode());
}
fn newestIs(a: std.mem.Allocator, fs: zpkg.vfs.Fs, path: []const u8) !bool {
    const d = zpkg.slots.decode((try fs.readFile(a, path, zpkg.state.file_size)).?).?;
    return d.seq == (try pairOf(fs).read(a)).?.seq;
}

test "a system update that is never confirmed is given up after three boots" {
    var w: World = .{ .arena = undefined };
    try booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    for (0..3) |_| {
        try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
        _ = try w.c.activate();
    }
    try testing.expectEqualStrings("kernel 1", try boot(a, &w.c));
    _ = try w.c.activate();
    try expectNames("base 1.0.0", a, &w.c);
    try testing.expectEqualStrings("motd 1", try read(&w.c, "etc/motd"));
    try testing.expect((try w.c.loadState()).failed != 0);
}

test "a damaged new kernel is given up at once; rollback drops a waiting or running trial" {
    var w: World = .{ .arena = undefined };
    try booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    const h = try w.c.fs.openWrite((try w.c.loadState()).target.kernel.path);
    try w.c.fs.write(h, 0, "KERNEL");
    try testing.expectEqualStrings("kernel 1", try boot(a, &w.c));
    _ = try w.c.activate();
    try expectNames("base 1.0.0", a, &w.c);

    _ = try w.upgrade();
    try testing.expect(!(try w.c.rollback(null)).restart);
    try testing.expectEqualStrings("kernel 1", try boot(a, &w.c));
    _ = try w.c.activate();
    _ = try w.upgrade();
    try testing.expectEqualStrings("kernel 2", try boot(a, &w.c));
    _ = try w.c.activate();
    try testing.expect((try w.c.rollback(null)).restart);
    try testing.expectEqualStrings("kernel 1", try boot(a, &w.c));
    _ = try w.c.activate();
    try expectNames("base 1.0.0", a, &w.c);
}

/// A root that needs two root keys, listing and signed by the given ones.
fn rootOfTwo(a: std.mem.Allocator, key_objects: [2][]const u8, signers: [2]zpkg.repo.Signer, honest_ids: bool) ![]const u8 {
    var ids: [2][]const u8 = undefined;
    for (key_objects, &ids) |text, *id|
        id.* = try a.dupe(u8, &zpkg.json.hexDigest(try zpkg.json.canonical(a, try zpkg.json.parse(a, text))));
    if (!honest_ids) ids[1] = "0000000000000000000000000000000000000000000000000000000000000000";
    const one = try std.fmt.allocPrint(a, "{{\"keyids\":[\"{s}\"],\"threshold\":1}}", .{ids[0]}); // zig-lens-ignore: JSON-IN-FMT hex digests only
    const signed = try std.mem.concat(a, u8, &.{
        "{\"_type\":\"root\",\"spec_version\":\"1.0.31\",\"version\":1,\"consistent_snapshot\":true,\"expires\":\"2040-01-01T00:00:00Z\",\"keys\":{\"",
        ids[0],
        "\":",
        key_objects[0],
        ",\"",
        ids[1],
        "\":",
        key_objects[1],
        "},\"roles\":{\"root\":{\"keyids\":[\"",
        ids[0],
        "\",\"",
        ids[1],
        "\"],\"threshold\":2},\"timestamp\":",
        one,
        ",\"snapshot\":",
        one,
        ",\"targets\":",
        one,
        "}}",
    });
    const message = try zpkg.json.canonical(a, try zpkg.json.parse(a, signed));
    var sigs: [2][128]u8 = undefined;
    for (signers, &sigs) |s, *sig| sig.* = std.fmt.bytesToHex((try s.pair.sign(message, null)).toBytes(), .lower);
    return std.mem.concat(a, u8, &.{ "{\"signed\":", signed, ",\"signatures\":[{\"keyid\":\"", ids[0], "\",\"sig\":\"", &sigs[0], "\"},{\"keyid\":\"", ids[1], "\",\"sig\":\"", &sigs[1], "\"}]}" });
}

test "one key under two ids does not meet a threshold of two" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x: zpkg.repo.Signer = try .fromSeed(a, @splat(0xa1));
    const y: zpkg.repo.Signer = try .fromSeed(a, @splat(0xb2));
    const head = "{\"keytype\":\"ed25519\",\"scheme\":\"ed25519\",\"keyval\":{\"public\":\"";
    const x_hex = std.fmt.bytesToHex(x.pair.public_key.toBytes(), .lower);
    const x_capitals = std.fmt.bytesToHex(x.pair.public_key.toBytes(), .upper);
    const y_hex = std.fmt.bytesToHex(y.pair.public_key.toBytes(), .lower);
    const plain = try std.mem.concat(a, u8, &.{ head, &x_hex, "\"}}" });

    const other = try std.mem.concat(a, u8, &.{ head, &y_hex, "\"}}" });
    _ = try zpkg.tuf.loadRoot(a, try rootOfTwo(a, .{ plain, other }, .{ x, y }, true), .strict);

    try testing.expectError(error.InvalidJson, zpkg.tuf.loadRoot(a, try rootOfTwo(a, .{ plain, other }, .{ x, y }, false), .strict));

    const extra = try std.mem.concat(a, u8, &.{ head, &x_hex, "\"},\"x\":1}" });
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, try rootOfTwo(a, .{ plain, extra }, .{ x, x }, true), .strict));
    const capitals = try std.mem.concat(a, u8, &.{ head, &x_capitals, "\"}}" });
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, try rootOfTwo(a, .{ plain, capitals }, .{ x, x }, true), .strict));
}

/// Publishes properly signed metadata in which the numbers need not agree.
const Numbers = struct { timestamp: i64, listed_snapshot: i64, snapshot: i64, listed_targets: i64, targets: i64 };

fn publishNumbers(w: *World, n: Numbers, snapshot_by: zpkg.repo.RoleKeys) !void {
    const a = w.arena.allocator();
    const later = now + 9 * day;
    const t = try zpkg.repo.targets(a, n.targets, later, w.repo.list.items, w.repo.by);
    const s = try zpkg.repo.snapshot(a, n.snapshot, later, n.listed_targets, t, snapshot_by);
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.targets.json", .{n.listed_targets}), t);
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.snapshot.json", .{n.listed_snapshot}), s);
    try w.repo.files.put(a, "timestamp.json", try zpkg.repo.timestamp(a, n.timestamp, later, n.listed_snapshot, s, w.repo.by));
}

test "signed metadata whose versions disagree, or go back, is refused" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const by = w.repo.by;
    try publishNumbers(&w, .{ .timestamp = 5, .listed_snapshot = 5, .snapshot = 5, .listed_targets = 5, .targets = 5 }, by);
    _ = try w.c.refresh(w.repo.fetcher());
    try publishNumbers(&w, .{ .timestamp = 6, .listed_snapshot = 6, .snapshot = 5, .listed_targets = 6, .targets = 6 }, by);
    try testing.expectError(error.VersionMismatch, w.c.refresh(w.repo.fetcher()));
    try publishNumbers(&w, .{ .timestamp = 7, .listed_snapshot = 7, .snapshot = 7, .listed_targets = 7, .targets = 6 }, by);
    try testing.expectError(error.VersionMismatch, w.c.refresh(w.repo.fetcher()));
    try publishNumbers(&w, .{ .timestamp = 8, .listed_snapshot = 8, .snapshot = 8, .listed_targets = 4, .targets = 4 }, by);
    try testing.expectError(error.Rollback, w.c.refresh(w.repo.fetcher()));
}

test "a stolen snapshot key is replaced: the versions its thief ran up do not lock the machine out" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    try publishNumbers(&w, .{ .timestamp = 2, .listed_snapshot = 1000, .snapshot = 1000, .listed_targets = 2, .targets = 2 }, w.repo.by);
    _ = try w.c.refresh(w.repo.fetcher());

    // The timestamp key stays, so what it signed before is still well signed.
    const signers = try a.alloc(zpkg.repo.Signer, 1);
    signers[0] = try .fromSeed(a, @splat(8));
    const fresh: zpkg.repo.RoleKeys = .{ .signers = signers, .threshold = 1 };
    const by = w.repo.by;
    const next: zpkg.repo.RootInput = .{ .version = 2, .expires = now + 1000 * day, .root = by, .timestamp = by, .snapshot = fresh, .targets = by };
    try w.repo.files.put(a, "2.root.json", try zpkg.repo.root(a, next, &.{}));
    try publishNumbers(&w, .{ .timestamp = 3, .listed_snapshot = 3, .snapshot = 3, .listed_targets = 3, .targets = 3 }, fresh);
    const u = try w.c.refresh(w.repo.fetcher());
    try testing.expectEqual(3, u.snapshot.version);
}

test "a download longer than signed is refused, by a fetcher with limits and by one without" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    var u = try w.c.refresh(w.repo.fetcher());
    const path = "libgreet/libgreet-1.0.0-x86_64.zpk";
    const signed = try u.find(path);
    const name = try zpkg.tuf.targetFileName(a, true, path, signed.hashes);
    try w.repo.files.put(a, name, try std.mem.concat(a, u8, &.{ w.repo.files.get(name).?, "x" }));
    var out: std.Io.Writer.Allocating = .init(a);
    try testing.expectError(error.TooLarge, u.download(path, signed, &out.writer));
    try testing.expect(out.written().len <= signed.length);
    u.fetcher.target = struct {
        fn all(ctx: *anyopaque, file: []const u8, _: u64, to: *std.Io.Writer) zpkg.tuf.FetchError!void {
            const r: *world.Repo = @ptrCast(@alignCast(ctx));
            to.writeAll(r.files.get(file) orelse return error.NotFound) catch return error.FetchFailed;
        }
    }.all;
    try testing.expectError(error.TooLarge, u.download(path, signed, &out.writer));
}

test "JSON nested deeper than the limit is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const n = zpkg.limits.max_json_depth;
    const open: [n + 1]u8 = @splat('[');
    const close: [n + 1]u8 = @splat(']');
    _ = try zpkg.json.parse(arena.allocator(), open[0..n] ++ close[0..n]);
    try testing.expectError(error.InvalidJson, zpkg.json.parse(arena.allocator(), &open ++ &close));
}
