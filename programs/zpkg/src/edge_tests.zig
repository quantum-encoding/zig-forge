//! What must hold when a refresh ends half way, when /etc is not as a package expects it, and when files
//! that zpkg relies on have gone.

const std = @import("std");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const World = world.World;
const now = world.now;
const day = world.day;
const spec = world.spec;
const read = world.read;
const lib1 = world.lib1;
const lib2 = world.lib2;

/// The repository, but the request for `fails` breaks off.
const Failing = struct {
    inner: zpkg.tuf.Fetcher,
    fails: []const u8,

    fn fetcher(f: *Failing) zpkg.tuf.Fetcher {
        return .{ .ctx = f, .metadata = metadata, .target = target };
    }
    fn metadata(ctx: *anyopaque, arena: Allocator, name: []const u8, max: usize) zpkg.tuf.FetchError![]u8 {
        const f: *Failing = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, f.fails)) return error.FetchFailed;
        return f.inner.metadata(f.inner.ctx, arena, name, max);
    }
    fn target(ctx: *anyopaque, name: []const u8, max: u64, out: *std.Io.Writer) zpkg.tuf.FetchError!void {
        const f: *Failing = @ptrCast(@alignCast(ctx));
        return f.inner.target(f.inner.ctx, name, max, out);
    }
};

fn keysFrom(a: Allocator, seed: u8) !zpkg.repo.RoleKeys {
    const signers = try a.alloc(zpkg.repo.Signer, 1);
    signers[0] = try .fromSeed(a, @splat(seed));
    return .{ .signers = signers, .threshold = 1 };
}

/// Well signed metadata with one version number for all but the snapshot.
fn publishAs(w: *World, version: i64, snapshot_version: i64, snapshot_by: zpkg.repo.RoleKeys) !void {
    const a = w.arena.allocator();
    const later = now + 9 * day;
    const t = try zpkg.repo.targets(a, version, later, w.repo.list.items, w.repo.by);
    const s = try zpkg.repo.snapshot(a, snapshot_version, later, version, t, snapshot_by);
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.targets.json", .{version}), t);
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.snapshot.json", .{snapshot_version}), s);
    try w.repo.files.put(a, "timestamp.json", try zpkg.repo.timestamp(a, version, later, snapshot_version, s, w.repo.by));
}

fn putRoot(w: *World, version: i64, expires: i64, snapshot_by: zpkg.repo.RoleKeys) !void {
    const a = w.arena.allocator();
    const by = w.repo.by;
    const name = try std.fmt.allocPrint(a, "{d}.root.json", .{version});
    try w.repo.files.put(a, name, try zpkg.repo.root(a, .{ .version = version, .expires = expires, .root = by, .timestamp = by, .snapshot = snapshot_by, .targets = by }, &.{}));
}

test "spec 5.3.11 holds when the refresh that brought the new keys did not get to it" {
    // The request for the root after the new one breaks off; or the new root has expired.
    for ([_]bool{ true, false }) |breaks_off| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{lib1});
        defer w.end();
        const fresh = try keysFrom(w.arena.allocator(), 8);
        try publishAs(&w, 2, 1000, w.repo.by);
        _ = try w.c.refresh(w.repo.fetcher());
        if (breaks_off) {
            try putRoot(&w, 2, now + 1000 * day, fresh);
            try publishAs(&w, 3, 3, fresh);
            var f: Failing = .{ .inner = w.repo.fetcher(), .fails = "3.root.json" };
            try testing.expectError(error.FetchFailed, w.c.refresh(f.fetcher()));
        } else {
            try putRoot(&w, 2, now - 1, fresh);
            try publishAs(&w, 3, 3, fresh);
            try testing.expectError(error.Expired, w.c.refresh(w.repo.fetcher()));
            try putRoot(&w, 3, now + 1000 * day, fresh);
        }
        const u = try w.c.refresh(w.repo.fetcher());
        try testing.expectEqual(3, u.snapshot.version);
        // Once: what is trusted since then is not dropped again.
        try publishAs(&w, 2, 2, fresh);
        try testing.expectError(error.Rollback, w.c.refresh(w.repo.fetcher()));
    }
}

test "a key taken away and given back in later roots has been replaced all the same" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    try publishAs(&w, 2, 1000, w.repo.by);
    _ = try w.c.refresh(w.repo.fetcher());
    try putRoot(&w, 2, now + 1000 * day, try keysFrom(w.arena.allocator(), 8));
    try putRoot(&w, 3, now + 1000 * day, w.repo.by);
    try publishAs(&w, 3, 3, w.repo.by);
    try testing.expectEqual(3, (try w.c.refresh(w.repo.fetcher())).snapshot.version);
}

test "a delegated role of any name is kept apart from the client's own records" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    const s = w.repo.by.signers[0];
    const later = now + 9 * day;
    for ([_][]const u8{ "clock", "rotated", "state", "root.0" }, 2..) |role, v| {
        const version: i64 = @intCast(v);
        const v_text = try std.fmt.allocPrint(a, "{d}", .{version}); // zig-lens-ignore: JSON-IN-FMT a number only; the text is concatenated from constants
        const top_text = try std.mem.concat(a, u8, &.{
            "{\"_type\":\"targets\",\"spec_version\":\"1.0.37\",\"version\":",                    v_text,
            ",\"expires\":\"2040-01-01T00:00:00Z\",\"targets\":{},\"delegations\":{\"keys\":{\"", s.id,
            "\":",                                                                                try zpkg.json.canonical(a, s.object),
            "},\"roles\":[{\"name\":\"",                                                          role,
            "\",\"keyids\":[\"",                                                                  s.id,
            "\"],\"threshold\":1,\"terminating\":false,\"paths\":[\"x\"]}]}}",
        });
        const top = try zpkg.repo.sign(a, try zpkg.json.parse(a, top_text), &.{s});
        const child = try zpkg.repo.sign(a, try zpkg.json.parse(a, "{\"_type\":\"targets\",\"spec_version\":\"1.0.37\",\"version\":1,\"expires\":\"2040-01-01T00:00:00Z\",\"targets\":{\"x\":{\"length\":0,\"hashes\":{\"sha256\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"}}}}"), &.{s});
        const snap_text = try std.mem.concat(a, u8, &.{
            "{\"_type\":\"snapshot\",\"spec_version\":\"1.0.37\",\"version\":", v_text, ",\"expires\":\"2040-01-01T00:00:00Z\",\"meta\":{\"targets.json\":{\"version\":", v_text, "},\"clock.json\":{\"version\":1},\"rotated.json\":{\"version\":1},\"state.json\":{\"version\":1},\"root.0.json\":{\"version\":1}}}",
        });
        const snap = try zpkg.repo.sign(a, try zpkg.json.parse(a, snap_text), &.{s});
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.targets.json", .{version}), top);
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.snapshot.json", .{version}), snap);
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "1.{s}.json", .{role}), child);
        try w.repo.files.put(a, "timestamp.json", try zpkg.repo.timestamp(a, version, later, version, snap, w.repo.by));
        var u = try w.c.refresh(w.repo.fetcher());
        try testing.expectEqual(0, (try u.find("x")).length);
        _ = try w.c.refresh(w.repo.fetcher());
    }
}

/// After whatever went wrong: the machine starts its generation, and zpkg still works.
fn expectUsable(w: *World, want: []const u8) !void {
    const a = w.arena.allocator();
    try w.c.fs.removeTree(a, "run/zpkg", 3);
    _ = try w.c.activate();
    try world.expectNames(want, a, &w.c);
    try testing.expectEqualStrings("tool", try world.readLive(&w.c, "bin/tool"));
    try testing.expectEqual(0, (try w.c.loadState()).plan);
    _ = try w.c.remove(&.{"tool"});
    try world.expectNames("", a, &w.c);
}

const tool = spec("tool", "1.0.0", &.{}, &.{ .{ .path = "bin/tool", .content = "tool" }, .{ .path = "etc/tool/conf", .content = "conf" }, .{ .path = "etc/tool.conf", .content = "conf" }, .{ .path = "etc/zz", .content = "last" } });

test "/etc holds a file where a package has a directory: installed, said, and not stuck" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{tool});
    defer w.end();
    try w.c.fs.writeNew("etc/tool", 0o644, "a person's file");
    const r = try w.install(&.{"tool"});
    try testing.expectEqual(1, r.skipped.len);
    try testing.expectEqualStrings("etc/tool/conf", r.skipped[0]);
    try testing.expectEqualStrings("a person's file", try read(&w.c, "etc/tool"));
    try testing.expectEqualStrings("last", try read(&w.c, "etc/zz"));
    try expectUsable(&w, "tool 1.0.0");
}

test "the place beside an edited file is taken by a link: the link is not followed, nor in the way" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{tool});
    defer w.end();
    try w.c.fs.writeNew("etc/tool.conf", 0o644, "mine");
    try w.c.fs.writeNew("secret", 0o600, "secret");
    try w.c.fs.symlink("../secret", "etc/tool.conf.zpkg-new");
    const r = try w.install(&.{"tool"});
    try testing.expectEqualStrings("etc/tool.conf.zpkg-new", r.skipped[0]);
    try testing.expectEqualStrings("secret", try read(&w.c, "secret"));
    try testing.expectEqualStrings("last", try read(&w.c, "etc/zz"));
    try expectUsable(&w, "tool 1.0.0");
}

test "a generation is linked at boot even when its configuration cannot be put in place" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    try testing.expectEqualStrings("kernel 2", try world.boot(a, &w.c));
    // The content of the new etc/motd is gone from the store.
    const db = try w.c.loadDatabase((try w.c.loadState()).target);
    try w.c.fs.unlink(try std.fmt.allocPrint(a, "zpkg/store/{s}/etc/motd", .{db.find("base").?.store}));
    try testing.expectError(error.DatabaseDamaged, w.c.activate());
    try testing.expectEqualStrings("init 2", try world.readLive(&w.c, "bin/init"));
}

test "a configuration file larger than zpkg copies is refused before anything is installed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info: zpkg.manifest.Info = .{ .name = "big", .version = "1.0.0", .arch = "any" };
    const etc: zpkg.manifest.File = .{ .path = "etc", .kind = .dir, .mode = 0o755 };
    var big: zpkg.manifest.File = .{ .path = "etc/big", .kind = .file, .mode = 0o644, .size = zpkg.limits.max_config, .sha256 = @splat(0) };
    try (zpkg.manifest.Manifest{ .info = info, .files = &.{ etc, big } }).check(a);
    big.size += 1;
    try testing.expectError(error.InvalidManifest, (zpkg.manifest.Manifest{ .info = info, .files = &.{ etc, big } }).check(a));
}

test "a directory's mode is the one directories get" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const info: zpkg.manifest.Info = .{ .name = "x", .version = "1.0.0", .arch = "any" };
    try testing.expectError(error.InvalidManifest, (zpkg.manifest.Manifest{ .info = info, .files = &.{.{ .path = "private", .kind = .dir, .mode = 0o700 }} }).check(arena.allocator()));
}

test "a package that is refused leaves nothing on the disk, however often it is offered" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, world.hello1 });
    defer w.end();
    const a = w.arena.allocator();
    for (w.repo.files.keys(), w.repo.files.values()) |name, *bytes| if (std.mem.startsWith(u8, name, "libgreet/")) {
        const altered = try a.dupe(u8, bytes.*);
        altered[600] ^= 1;
        bytes.* = altered;
    };
    for (0..3) |_| try testing.expectError(error.HashMismatch, w.install(&.{"libgreet"}));
    // Signed, and still not what the signed description says.
    w.repo.list.items[1].info.description = "other";
    try w.repo.publish(&.{});
    for (0..3) |_| try testing.expectError(error.SignedInfoMismatch, w.install(&.{"hello"}));
    w.repo.list.items[1].info.description = "";
    try w.repo.publish(&.{});
    // The first of two is in order, the second is not.
    for (0..3) |_| try testing.expectError(error.HashMismatch, w.install(&.{"hello"}));
    try w.repo.publish(&.{spec("alone", "1.0.0", &.{}, &.{.{ .path = "bin/x", .content = "x" }})});
    w.repo.list.items[2].info.description = "other";
    try w.repo.publish(&.{});
    for (0..3) |_| try testing.expectError(error.SignedInfoMismatch, w.install(&.{"alone"}));
    try testing.expectEqual(0, (try w.c.fs.list(a, "zpkg/dl")).len);
    try testing.expectEqual(0, (try w.c.fs.list(a, "zpkg/store")).len);
}

test "verify sees a program added to the running generation, and a link that only ends as it should" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    const db = try w.c.list();
    const tree = try std.fmt.allocPrint(a, "zpkg/gen/{d}/tree", .{db.number});
    const at = try std.fmt.allocPrint(a, "{s}/lib/greet", .{tree});
    const to = try w.c.fs.readLink(a, at);
    try w.c.fs.unlink(at);
    try w.c.fs.symlink(try std.fmt.allocPrint(a, "/tmp/{s}", .{to[std.mem.indexOf(u8, to, "store/").?..]}), at);
    try testing.expectEqual(1, (try w.c.verify()).len);
    try w.c.fs.writeNew(try std.fmt.allocPrint(a, "{s}/lib/extra", .{tree}), 0o755, "");
    try w.c.fs.mkdirNew(try std.fmt.allocPrint(a, "{s}/sbin", .{tree}));
    try testing.expectEqual(3, (try w.c.verify()).len);
}

test "gc keeps what a generation that cannot be read may need, and nothing goes if that is the current one" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    try w.repo.publish(&.{lib2});
    _ = try w.upgrade();
    const s = try w.c.loadState();
    for ([_]u64{ s.good.number, s.target.number }) |n| {
        const path = try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{n});
        const text = try read(&w.c, path);
        for ([_]?[]const u8{
            null,
            // Still JSON, with a package less.
            "{\"format\":1,\"number\":1,\"packages\":[]}",
        }) |other| {
            try w.c.fs.unlink(path);
            try w.c.fs.writeNew("zpkg/dl/9.zpk", 0o600, "half");
            if (other) |x| try w.c.fs.writeNew(path, 0o644, x);
            if (n == s.good.number) {
                _ = try w.c.collect();
                try testing.expectEqualSlices(u64, &.{n}, w.c.unreadable.items);
            } else {
                try testing.expectError(error.DatabaseDamaged, w.c.collect());
                try w.c.fs.unlink("zpkg/dl/9.zpk");
            }
            try testing.expectEqual(0, (try w.c.fs.list(a, "zpkg/dl")).len);
            if (other == null) try w.c.fs.writeNew(path, 0o644, "");
        }
        try w.c.fs.unlink(path);
        try w.c.fs.writeNew(path, 0o644, text);
        try testing.expectEqual(2, (try w.c.fs.list(a, "zpkg/store")).len);
    }
    _ = try w.c.collect();
    try testing.expectEqual(0, w.c.unreadable.items.len);
}

test "one key in two spellings of its PEM is one key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const S = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const pair = try S.KeyPair.generateDeterministic(@splat(5));
    const prefix = "\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x42\x00";
    const short_prefix = "\x30\x39\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x22\x00";
    const long = prefix ++ pair.public_key.toUncompressedSec1();
    const short = short_prefix ++ pair.public_key.toCompressedSec1();
    var b1: [200]u8 = undefined;
    var b2: [200]u8 = undefined;
    const e1 = std.base64.standard.Encoder.encode(&b1, long);
    const e2 = std.base64.standard.Encoder.encode(&b2, short);
    const pems = [_][]const u8{
        try std.mem.concat(a, u8, &.{ "-----BEGIN PUBLIC KEY-----\\n", e1, "\\n-----END PUBLIC KEY-----\\n" }),
        try std.mem.concat(a, u8, &.{ "-----BEGIN PUBLIC KEY-----\\n", e1[0..20], "\\n", e1[20..], "\\n-----END PUBLIC KEY-----" }),
        try std.mem.concat(a, u8, &.{ "-----BEGIN PUBLIC KEY-----\\n", e2, "\\n-----END PUBLIC KEY-----\\n" }),
    };
    const policy: zpkg.tuf.Policy = .{ .ed25519_only = false };
    for ([_][2]usize{ .{ 0, 1 }, .{ 0, 2 } }) |which| {
        var ids: [2][]const u8 = undefined;
        var objects: [2][]const u8 = undefined;
        for (which, &ids, &objects) |n, *id, *o| {
            o.* = try std.mem.concat(a, u8, &.{ "{\"keytype\":\"ecdsa\",\"scheme\":\"ecdsa-sha2-nistp256\",\"keyval\":{\"public\":\"", pems[n], "\"}}" });
            id.* = try a.dupe(u8, &zpkg.json.hexDigest(try zpkg.json.canonical(a, try zpkg.json.parse(a, o.*))));
        }
        for ([_]u8{ '1', '2' }) |threshold| {
            const role = try std.mem.concat(a, u8, &.{ "{\"keyids\":[\"", ids[0], "\",\"", ids[1], "\"],\"threshold\":", &.{threshold}, "}" });
            const signed = try std.mem.concat(a, u8, &.{ "{\"_type\":\"root\",\"spec_version\":\"1.0.37\",\"version\":1,\"expires\":\"2040-01-01T00:00:00Z\",\"keys\":{\"", ids[0], "\":", objects[0], ",\"", ids[1], "\":", objects[1], "},\"roles\":{\"root\":", role, ",\"timestamp\":", role, ",\"snapshot\":", role, ",\"targets\":", role, "}}" });
            const sig = try pair.sign(try zpkg.json.canonical(a, try zpkg.json.parse(a, signed)), null);
            var der: [S.Signature.der_encoded_length_max]u8 = undefined;
            const hex = try std.fmt.allocPrint(a, "{x}", .{sig.toDer(&der)}); // zig-lens-ignore: JSON-IN-FMT hex digits only

            const doc = try std.mem.concat(a, u8, &.{ "{\"signed\":", signed, ",\"signatures\":[{\"keyid\":\"", ids[0], "\",\"sig\":\"", hex, "\"},{\"keyid\":\"", ids[1], "\",\"sig\":\"", hex, "\"}]}" });
            if (threshold == '1') _ = try zpkg.tuf.loadRoot(a, doc, policy) else try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, doc, policy));
        }
    }
}

test "resolver: a chain as long as a system may be large" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = zpkg.limits.max_installed;
    const all = try a.alloc(zpkg.resolve.Candidate, n);
    for (all, 0..) |*c, i| {
        const next = try std.fmt.allocPrint(a, "p{d}", .{i + 1});
        const depends = try a.alloc(zpkg.manifest.Depend, @intFromBool(i + 1 < n));
        for (depends) |*d| d.* = .{ .name = next, .version = "*" };
        c.* = .{ .info = .{ .name = try std.fmt.allocPrint(a, "p{d}", .{i}), .version = "1.0.0", .arch = "any", .depends = depends }, .version = try zpkg.version.parse("1.0.0"), .id = i };
    }
    // As much stack as a small system gives a program, not a test runner's.
    const Run = struct {
        fn go(arena_: Allocator, list: []const zpkg.resolve.Candidate, out: *usize) void {
            var report: zpkg.resolve.Report = .{};
            const got = zpkg.resolve.resolve(arena_, .{ .wants = &.{.{ .name = "p0", .constraint = .any }}, .available = list, .installed = &.{} }, &report) catch return;
            out.* = got.len;
        }
    };
    var got: usize = 0;
    const t = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, Run.go, .{ a, all, &got });
    t.join();
    try testing.expectEqual(n, got);
}

test "spec_version is a version, and a listed length is the length" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    const good = w.repo.files.get("timestamp.json").?;
    const Case = struct { spec: ?[]const u8 = null, length: i64 = 0, want: ?anyerror = null };
    for ([_]Case{
        .{},
        .{ .spec = "1.0.37" },
        .{ .spec = "1.999.0" },
        .{ .spec = "1.x", .want = error.UnsupportedSpecVersion },
        .{ .spec = "1.", .want = error.UnsupportedSpecVersion },
        .{ .spec = "1.0.", .want = error.UnsupportedSpecVersion },
        .{ .spec = "1.0.0.0", .want = error.UnsupportedSpecVersion },
        .{ .spec = "2.0.0", .want = error.UnsupportedSpecVersion },
        .{ .length = 1, .want = error.HashMismatch },
        .{ .length = -1, .want = error.TooLarge },
    }) |case| {
        const doc = try zpkg.json.parse(a, good);
        const signed = doc.object.getPtr("signed").?;
        if (case.spec) |s| signed.object.getPtr("spec_version").?.* = .{ .string = s };
        const length = signed.object.getPtr("meta").?.object.getPtr("snapshot.json").?.object.getPtr("length").?;
        length.* = .{ .integer = length.integer + case.length };
        try w.repo.files.put(a, "timestamp.json", try zpkg.repo.sign(a, signed.*, w.repo.by.signers));
        w.disk = try .init(a);
        w.c = world.clientOn(a, &w.disk);
        try w.disk.fs().mkdirNew("run");
        try w.disk.fs().mkdirNew("etc");
        try w.c.setUp(w.repo.root);
        if (case.want) |e| try testing.expectError(e, w.c.refresh(w.repo.fetcher())) else _ = try w.c.refresh(w.repo.fetcher());
    }
}

test "a question mark in a path pattern is one character, not one byte" {
    // What python-tuf 7.0.0 says of each (tools/differential.py, pattern).
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "?", "\u{fc}", true },
        .{ "??", "\u{fc}", false },
        .{ "??", "\u{fc}a", true },
        .{ "*?", "\u{1f600}", true },
        .{ "*??", "\u{1f600}", false },
        .{ "a?/b", "a\u{fc}/b", true },
        .{ "a?b", "a/b", false },
    }) |c| try testing.expectEqual(c[2], zpkg.tuf.matchPath(c[0], c[1]));
}

test "an archive's owner and time are numbers" {
    // 108: owner, 116: group, 136: time.
    for ([_]usize{ 0, 108, 116, 136 }) |at| {
        var h = try zpkg.tar.encodeHeader(.{ .path = "a", .kind = .file, .mode = 0o644 });
        if (at != 0) h[at] = 'x';
        zpkg.tar.writeChecksum(&h);
        var in: std.Io.Reader = .fixed(&h);
        var r: zpkg.tar.Reader = .{ .in = &in };
        if (at == 0) try testing.expectEqualStrings("a", (try r.next()).?.path) else try testing.expectError(error.BadHeader, r.next());
    }
}
