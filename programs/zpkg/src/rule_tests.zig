//! Single rules, each with a case that keeps it and one that breaks it: what signed metadata and packages
//! may say, what is believed of what is on the disk, and what a search may cost.

const std = @import("std");
const data = @import("testdata");
const zpkg = @import("root.zig");
const world = @import("world.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const World = world.World;
const Signer = zpkg.repo.Signer;
const now = world.now;
const day = world.day;
const spec = world.spec;
const lib1 = world.lib1;
const lib2 = world.lib2;
const lib3 = world.lib3;

fn sign(a: Allocator, s: Signer, parts: []const []const u8) ![]u8 {
    return zpkg.repo.sign(a, try zpkg.json.parse(a, try std.mem.concat(a, u8, parts)), &.{s});
}

fn number(a: Allocator, n: u64) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{n}); // zig-lens-ignore: JSON-IN-FMT a number only
}

const head = ",\"spec_version\":\"1.0.37\",\"expires\":\"2040-01-01T00:00:00Z\"";
const empty_sha256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

test "a role lists each key once and needs at least one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Signer = try .fromSeed(a, @splat(7));
    const key = try zpkg.json.canonical(a, s.object);
    const once = try std.mem.concat(a, u8, &.{ "[\"", s.id, "\"]" });
    const twice = try std.mem.concat(a, u8, &.{ "[\"", s.id, "\",\"", s.id, "\"]" });
    for ([_]struct { []const u8, []const u8, bool }{
        .{ once, "1", true },
        .{ twice, "1", false },
        .{ once, "0", false },
        .{ once, "-1", false },
    }) |c| {
        const good = try std.mem.concat(a, u8, &.{ "{\"keyids\":", once, ",\"threshold\":1}" });
        const bytes = try sign(a, s, &.{
            "{\"_type\":\"root\",\"version\":1", head, ",\"keys\":{\"",  s.id, "\":",                       key,  "},\"roles\":{\"root\":", good,
            ",\"timestamp\":",                   good, ",\"snapshot\":", good, ",\"targets\":{\"keyids\":", c[0], ",\"threshold\":",        c[1],
            "}}}",
        });
        const got = zpkg.tuf.loadRoot(a, bytes, .strict);
        if (c[2]) _ = try got else try testing.expectError(error.InvalidJson, got);
    }
}

test "a delegation has a name of its own and one kind of paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Signer = try .fromSeed(a, @splat(7));
    var known: std.array_hash_map.String(zpkg.keys.Key) = .empty;
    try known.put(a, s.id, try .parse(a, s.id, s.object, .strict));
    const by: zpkg.tuf.Role = .{ .keyids = &.{s.id}, .threshold = 1 };
    const paths = "\"paths\":[\"x\"]";
    const prefixes = "\"path_hash_prefixes\":[\"0\"]";
    for ([_]struct { []const []const u8, []const u8, bool }{
        .{ &.{ "one", "two" }, paths, true },
        .{ &.{ "one", "two" }, prefixes, true },
        .{ &.{ "one", "one" }, paths, false },
        .{ &.{"root"}, paths, false },
        .{ &.{"timestamp"}, paths, false },
        .{ &.{"snapshot"}, paths, false },
        .{ &.{"targets"}, paths, false },
        .{ &.{"one"}, paths ++ "," ++ prefixes, false },
        .{ &.{"one"}, "\"terminating\":false", false },
    }) |c| {
        var roles: std.ArrayList(u8) = .empty;
        for (c[0], 0..) |name, i| for ([_][]const u8{
            if (i == 0) "" else ",", "{\"name\":\"", name, "\",\"keyids\":[\"", s.id, "\"],\"threshold\":1,", c[1], "}",
        }) |part| try roles.appendSlice(a, part);
        const bytes = try sign(a, s, &.{
            "{\"_type\":\"targets\",\"version\":1", head,            ",\"targets\":{},\"delegations\":{\"keys\":{\"", s.id,  "\":",
            try zpkg.json.canonical(a, s.object),   "},\"roles\":[", roles.items,                                     "]}}",
        });
        const got = zpkg.tuf.loadTargets(a, known, by, bytes, .strict);
        if (c[2]) try testing.expectEqual(c[0].len, (try got).delegations.len) else try testing.expectError(error.InvalidJson, got);
    }
}

test "timestamp, snapshot and targets count only when their role's key signed them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const right: zpkg.repo.RoleKeys = .{ .signers = &.{try .fromSeed(a, @splat(7))}, .threshold = 1 };
    const wrong: zpkg.repo.RoleKeys = .{ .signers = &.{try .fromSeed(a, @splat(8))}, .threshold = 1 };
    const root = try zpkg.tuf.loadRoot(a, try zpkg.repo.root(a, .{ .version = 1, .expires = now + day, .root = right, .timestamp = right, .snapshot = right, .targets = right }, &.{}), .strict);
    _ = try zpkg.tuf.loadTimestamp(a, root, try zpkg.repo.timestamp(a, 1, now + day, 1, "", right));
    _ = try zpkg.tuf.loadSnapshot(a, root, try zpkg.repo.snapshot(a, 1, now + day, 1, "", right));
    _ = try zpkg.tuf.loadTargets(a, root.keys, root.targets, try zpkg.repo.targets(a, 1, now + day, &.{}, right), .strict);
    try testing.expectError(error.Unsigned, zpkg.tuf.loadTimestamp(a, root, try zpkg.repo.timestamp(a, 1, now + day, 1, "", wrong)));
    try testing.expectError(error.Unsigned, zpkg.tuf.loadSnapshot(a, root, try zpkg.repo.snapshot(a, 1, now + day, 1, "", wrong)));
    try testing.expectError(error.Unsigned, zpkg.tuf.loadTargets(a, root.keys, root.targets, try zpkg.repo.targets(a, 1, now + day, &.{}, wrong), .strict));
}

test "every digest listed must match, and one of a known kind must be listed" {
    // FIPS 180-4's example message "abc", for SHA-256 and SHA-512.
    const h256 = try zpkg.json.unhex(32, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    const h512 = try zpkg.json.unhex(64, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f");
    var bad512 = h512;
    bad512[63] ^= 1;
    const Hashes = zpkg.tuf.Hashes;
    try (Hashes{ .sha256 = h256, .sha512 = h512 }).check("abc");
    try (Hashes{ .sha512 = h512 }).check("abc");
    try testing.expectError(error.HashMismatch, (Hashes{ .sha256 = h256, .sha512 = bad512 }).check("abc"));
    try testing.expectError(error.HashMismatch, (Hashes{ .sha512 = bad512 }).check("abc"));
    try testing.expectError(error.HashMismatch, (Hashes{}).check("abc"));
}

/// Well signed metadata; the numbers and times are the caller's.
const Publish = struct {
    timestamp: i64,
    snapshot: i64,
    listed_targets: i64,
    targets: i64,
    timestamp_days: i64 = 9,
    snapshot_days: i64 = 9,
    targets_days: i64 = 9,

    fn put(p: Publish, w: *World) !void {
        const a = w.arena.allocator();
        const by = w.repo.by;
        const t = try zpkg.repo.targets(a, p.targets, now + p.targets_days * day, w.repo.list.items, by);
        const s = try zpkg.repo.snapshot(a, p.snapshot, now + p.snapshot_days * day, p.listed_targets, t, by);
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.targets.json", .{p.listed_targets}), t);
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "{d}.snapshot.json", .{p.snapshot}), s);
        try w.repo.files.put(a, "timestamp.json", try zpkg.repo.timestamp(a, p.timestamp, now + p.timestamp_days * day, p.snapshot, s, by));
    }
};

test "stored metadata that is still the newest expires all the same" {
    for ([_]Publish{
        .{ .timestamp = 2, .snapshot = 2, .listed_targets = 2, .targets = 2, .timestamp_days = 1 },
        .{ .timestamp = 2, .snapshot = 2, .listed_targets = 2, .targets = 2, .snapshot_days = 1 },
        .{ .timestamp = 2, .snapshot = 2, .listed_targets = 2, .targets = 2, .targets_days = 1 },
    }) |p| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{lib1});
        defer w.end();
        try p.put(&w);
        _ = try w.c.refresh(w.repo.fetcher());
        _ = try w.c.refresh(w.repo.fetcher());
        w.c.now = now + 2 * day;
        try testing.expectError(error.Expired, w.c.refresh(w.repo.fetcher()));
    }
}

test "stored metadata is used only when it is what is listed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    try (Publish{ .timestamp = 2, .snapshot = 2, .listed_targets = 2, .targets = 2 }).put(&w);
    _ = try w.c.refresh(w.repo.fetcher());
    // The same version numbers, other content: the listed digests decide.
    try (Publish{ .timestamp = 3, .snapshot = 2, .listed_targets = 2, .targets = 2, .snapshot_days = 8 }).put(&w);
    try testing.expectEqual(now + 8 * day, (try w.c.refresh(w.repo.fetcher())).snapshot.expires);
    try (Publish{ .timestamp = 4, .snapshot = 4, .listed_targets = 2, .targets = 2, .targets_days = 8 }).put(&w);
    try testing.expectEqual(now + 8 * day, (try w.c.refresh(w.repo.fetcher())).targets.expires);
    // The same content, listed as another version.
    try (Publish{ .timestamp = 5, .snapshot = 5, .listed_targets = 3, .targets = 2, .targets_days = 8 }).put(&w);
    try testing.expectError(error.VersionMismatch, w.c.refresh(w.repo.fetcher()));
}

/// Targets that delegate "x" to `names` in turn; only the last of them has it.
fn delegate(w: *World, version: u64, names: []const []const u8) !void {
    const a = w.arena.allocator();
    const s = w.repo.by.signers[0];
    const v = try number(a, version);
    var roles: std.ArrayList(u8) = .empty;
    var meta: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, i| {
        for ([_][]const u8{
            if (i == 0) "" else ",", "{\"name\":\"", name, "\",\"keyids\":[\"", s.id, "\"],\"threshold\":1,\"terminating\":false,\"paths\":[\"x\"]}",
        }) |part| try roles.appendSlice(a, part);
        for ([_][]const u8{ ",\"", name, ".json\":{\"version\":1}" }) |part| try meta.appendSlice(a, part);
        const has = if (i == names.len - 1) "\"x\":{\"length\":0,\"hashes\":{\"sha256\":\"" ++ empty_sha256 ++ "\"}}" else "";
        const child = try sign(a, s, &.{ "{\"_type\":\"targets\",\"version\":1", head, ",\"targets\":{", has, "}}" });
        try w.repo.files.put(a, try std.fmt.allocPrint(a, "1.{s}.json", .{try zpkg.tuf.quote(a, name)}), child); // zig-lens-ignore: JSON-IN-FMT a file's name
    }
    const top = try sign(a, s, &.{
        "{\"_type\":\"targets\",\"version\":", v, head, ",\"targets\":{},\"delegations\":{\"keys\":{\"", s.id, "\":", try zpkg.json.canonical(a, s.object), "},\"roles\":[", roles.items, "]}}",
    });
    const snap = try sign(a, s, &.{ "{\"_type\":\"snapshot\",\"version\":", v, head, ",\"meta\":{\"targets.json\":{\"version\":", v, "}", meta.items, "}}" });
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{s}.targets.json", .{v}), top);
    try w.repo.files.put(a, try std.fmt.allocPrint(a, "{s}.snapshot.json", .{v}), snap);
    try w.repo.files.put(a, "timestamp.json", try zpkg.repo.timestamp(a, @intCast(version), now + 9 * day, @intCast(version), snap, w.repo.by));
}

test "a search for a target ends after 32 delegated roles" {
    for ([_]usize{ 32, 33 }) |count| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{lib1});
        defer w.end();
        const a = w.arena.allocator();
        const names = try a.alloc([]const u8, count);
        for (names, 0..) |*n, i| n.* = try std.fmt.allocPrint(a, "r{d}", .{i});
        try delegate(&w, 2, names);
        var u = try w.c.refresh(w.repo.fetcher());
        if (count == 32) try testing.expectEqual(0, (try u.find("x")).length) else try testing.expectError(error.TargetNotFound, u.find("x"));
    }
}

test "a role's name of any length fits a file name" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const long: [250]u8 = @splat('/');
    try delegate(&w, 2, &.{&long});
    var u = try w.c.refresh(w.repo.fetcher());
    try testing.expectEqual(0, (try u.find("x")).length);
    const files = try w.c.fs.list(w.arena.allocator(), "zpkg/meta");
    // The digest's 64 digits and ".0".
    var digests: usize = 0;
    for (files) |f| {
        try testing.expect(f.name.len <= 255);
        if (f.name.len == 66) digests += 1;
    }
    try testing.expectEqual(1, digests);
}

test "an elliptic curve key says that it is one, and only Ed25519 counts for a package repository" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const S = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const pair = try S.KeyPair.generateDeterministic(@splat(5));
    var der_buffer: [S.Signature.der_encoded_length_max]u8 = undefined;
    const sig = try std.fmt.allocPrint(a, "{x}", .{(try pair.sign("message", null)).toDer(&der_buffer)});
    // SubjectPublicKeyInfo: 1.2.840.10045.2.1 on 1.2.840.10045.3.1.7.
    const prefix = "\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x42\x00";
    var spki = (prefix ++ pair.public_key.toUncompressedSec1()).*;
    for ([_]struct { u8, bool, bool }{ .{ 1, false, true }, .{ 2, false, false }, .{ 1, true, false } }) |c| {
        spki[12] = c[0];
        var buffer: [200]u8 = undefined;
        const text = try std.mem.concat(a, u8, &.{
            "{\"keytype\":\"ecdsa\",\"scheme\":\"ecdsa-sha2-nistp256\",\"keyval\":{\"public\":\"-----BEGIN PUBLIC KEY-----\\n",
            std.base64.standard.Encoder.encode(&buffer, &spki),
            "\\n-----END PUBLIC KEY-----\\n\"}}",
        });
        const key: zpkg.keys.Key = try .parse(a, "id", try zpkg.json.parse(a, text), .{ .ed25519_only = c[1], .computed_keyids = false });
        try testing.expectEqual(c[2], key.verify(a, "message", sig));
        try testing.expectEqual(c[2], key.identity(a) != null);
    }
}

test "a package brings nothing of zpkg's own, needs each other package once, and is of a size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const File = zpkg.manifest.File;
    const Depend = zpkg.manifest.Depend;
    const half = zpkg.limits.max_package / 2;
    const b: Depend = .{ .name = "b", .version = "*" };
    const c: Depend = .{ .name = "c", .version = "*" };
    const f: File = .{ .path = "f", .kind = .file, .mode = 0o644, .size = half };
    for ([_]struct { []const Depend, []const File, bool }{
        .{ &.{ b, c }, &.{ f, .{ .path = "g", .kind = .file, .mode = 0o644, .size = half } }, true },
        .{ &.{ b, b }, &.{f}, false },
        .{ &.{}, &.{ f, .{ .path = "g", .kind = .file, .mode = 0o644, .size = half + 1 } }, false },
        .{ &.{}, &.{.{ .path = ".zpkg", .kind = .dir, .mode = 0o755 }}, false },
        .{ &.{}, &.{.{ .path = ".zpkgs", .kind = .dir, .mode = 0o755 }}, true },
    }) |t| {
        const m: zpkg.manifest.Manifest = .{ .info = .{ .name = "a", .version = "1.0.0", .arch = "any", .depends = t[0] }, .files = t[1] };
        if (t[2]) try m.check(a) else try testing.expectError(error.InvalidManifest, m.check(a));
    }
}

test "a directory's name in an archive ends in a slash" {
    for ([_]u8{ '/', 0 }) |end| {
        var h = try zpkg.tar.encodeHeader(.{ .path = "d", .kind = .dir, .mode = 0o755 });
        h[1] = end;
        zpkg.tar.writeChecksum(&h);
        var in: std.Io.Reader = .fixed(&h);
        var r: zpkg.tar.Reader = .{ .in = &in };
        if (end == '/') try testing.expectEqualStrings("d", (try r.next()).?.path) else try testing.expectError(error.BadHeader, r.next());
    }
}

test "lengths in a slot and in a state are not believed" {
    var slot: [zpkg.slots.header_len + 8]u8 = undefined;
    zpkg.slots.encode(&slot, 3, "payload");
    try testing.expectEqualStrings("payload", zpkg.slots.decode(&slot).?.payload);
    for ([_]u64{ 9, 1 << 40, std.math.maxInt(u64) }) |n| {
        std.mem.writeInt(u64, slot[16..24], n, .little);
        try testing.expect(zpkg.slots.decode(&slot) == null);
    }
    const State = zpkg.state.State;
    // A generation begins at 8; its kernel's path has its length 80 bytes on.
    var s = (State{ .target = .{ .number = 1, .kernel = .{ .path = "boot/kernel" } } }).encode();
    try testing.expectEqualStrings("boot/kernel", State.decode(&s).?.target.kernel.path);
    for ([_]u16{ zpkg.state.max_kernel_path + 1, 0xffff }) |n| {
        std.mem.writeInt(u16, s[88..90], n, .little);
        try testing.expect(State.decode(&s) == null);
    }
}

fn replace(c: *zpkg.client.Client, path: []const u8, mode: u16, bytes: []const u8) !void {
    try c.fs.unlink(path);
    try c.fs.writeNew(path, mode, bytes);
}

test "a manifest in the store is the one that was installed, and a file's mode is part of it" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"libgreet"});
    const store = (try w.c.list()).packages[0].store;
    const file = try std.fmt.allocPrint(a, "zpkg/store/{s}/lib/greet", .{store});
    try replace(&w.c, file, 0o666, "one");
    try testing.expectEqual(1, (try w.c.verify()).len);
    try replace(&w.c, file, 0o644, "one");
    try world.expectNames("libgreet 1.0.0", a, &w.c);

    const path = try std.fmt.allocPrint(a, "zpkg/store/{s}/{s}", .{ store, zpkg.manifest.member });
    const text = try world.read(&w.c, path);
    try replace(&w.c, path, 0o644, try std.mem.concat(a, u8, &.{ text, " " }));
    try testing.expectEqual(1, (try w.c.verify()).len);
}

test "a plan for /etc is carried out only as it was committed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ world.lib1, world.hello1 });
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.install(&.{"hello"});
    const pair: zpkg.slots.Pair = .{ .fs = w.c.fs, .path = zpkg.state.path, .max = zpkg.state.State.encoded_len, .fixed = zpkg.state.file_size };
    var s = try w.c.loadState();
    const plan = try std.mem.concat(a, u8, &.{ "{\"to\":", try number(a, s.target.number), ",\"actions\":[{\"path\":\"etc/old.conf\",\"do\":\"delete\"}]}" });
    try w.c.fs.writeNew("zpkg/plan/99.json", 0o644, plan);
    s.plan = 99;
    s.plan_sha256 = @splat(1);
    try pair.write(a, &s.encode());
    try testing.expectError(error.StateDamaged, w.c.remove(&.{"hello"}));
    try testing.expectEqualStrings("old", try world.read(&w.c, "etc/old.conf"));
    s.plan_sha256 = try zpkg.json.unhex(32, &zpkg.json.hexDigest(plan));
    try pair.write(a, &s.encode());
    _ = try w.c.activate();
    try testing.expectEqualStrings("(none)", try world.read(&w.c, "etc/old.conf"));
}

test "gc keeps the generation that runs when the state has gone back from it" {
    var w: World = .{ .arena = undefined };
    try world.booted(&w);
    defer w.end();
    const a = w.arena.allocator();
    _ = try w.upgrade();
    try testing.expectEqualStrings("kernel 2", try world.boot(a, &w.c));
    _ = try w.c.activate();
    try testing.expect((try w.c.rollback(null)).restart);
    _ = try w.c.collect();
    try testing.expectEqualStrings("init 2", try world.readLive(&w.c, "bin/init"));
}

test "rollback to an older generation wants its packages as they were installed" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{lib1});
    defer w.end();
    const a = w.arena.allocator();
    const first = (try w.install(&.{"libgreet"})).generation;
    const file = try std.fmt.allocPrint(a, "zpkg/store/{s}/lib/greet", .{(try w.c.list()).packages[0].store});
    try w.repo.publish(&.{lib2});
    _ = try w.upgrade();
    try w.repo.publish(&.{lib3});
    _ = try w.upgrade();
    try replace(&w.c, file, 0o644, "0ne");
    try testing.expectError(error.DatabaseDamaged, w.c.rollback(first));
    try world.expectNames("libgreet 2.0.0", a, &w.c);
    try replace(&w.c, file, 0o644, "one");
    _ = try w.c.rollback(first);
    try world.expectNames("libgreet 1.0.0", a, &w.c);
}

fn candidate(name: []const u8, version: []const u8, id: ?usize) !zpkg.resolve.Candidate {
    return .{ .info = .{ .name = name, .version = version, .arch = "any" }, .version = try zpkg.version.parse(version), .id = id };
}

test "resolver: nothing gets older, and a search without end is given up" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report: zpkg.resolve.Report = .{};
    const old = [_]zpkg.resolve.Candidate{try candidate("p", "1.0.0", 0)};
    const have = [_]zpkg.resolve.Candidate{try candidate("p", "1.1.0", null)};
    const below: zpkg.resolve.Want = .{ .name = "p", .constraint = try .parse("<1.1.0") };
    try testing.expectEqual(1, (try zpkg.resolve.resolve(a, .{ .wants = &.{below}, .available = &old, .installed = &.{} }, &report)).len);
    try testing.expectError(error.Unsatisfiable, zpkg.resolve.resolve(a, .{ .wants = &.{below}, .available = &old, .installed = &have }, &report));

    // Three versions each of eleven packages, and one that is nowhere: 3^11 ways to fail.
    var available: std.ArrayList(zpkg.resolve.Candidate) = .empty;
    var wants: std.ArrayList(zpkg.resolve.Want) = .empty;
    for (0..11) |i| {
        const name = try std.fmt.allocPrint(a, "p{d}", .{i});
        try wants.append(a, .{ .name = name, .constraint = .any });
        for ([_][]const u8{ "1.0.0", "2.0.0", "3.0.0" }, 0..) |v, n| try available.append(a, try candidate(name, v, 3 * i + n));
    }
    try wants.append(a, .{ .name = "nowhere", .constraint = .any });
    try testing.expectError(error.TooComplex, zpkg.resolve.resolve(a, .{ .wants = wants.items, .available = available.items, .installed = &.{} }, &report));
}

/// A disk for the loader that notes how much memory it is asked for.
const Disk = struct {
    a: Allocator,
    image: []u8,
    asked: usize = 0,

    fn io(d: *Disk) zpkg.boot.Io {
        return .{ .disk = .{ .ctx = d, .read = read }, .write = write, .memory = memory, .usable = usable };
    }
    fn read(ctx: *anyopaque, offset: u64, buf: []u8) bool {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        if (offset > d.image.len or buf.len > d.image.len - offset) return false;
        @memcpy(buf, d.image[@intCast(offset)..][0..buf.len]);
        return true;
    }
    fn write(_: *anyopaque, _: u64, _: []const u8) bool {
        return true;
    }
    fn usable(_: *anyopaque, _: []const u8) bool {
        return true;
    }
    fn memory(ctx: *anyopaque, len: usize) ?[]u8 {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        d.asked = @max(d.asked, len);
        return if (len > d.image.len) null else d.a.alloc(u8, len) catch null;
    }
};

test "loader: a kernel is as long as recorded, and no longer than a kernel may be" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var disk: Disk = .{ .a = a, .image = try a.dupe(u8, data.ext4_fs) };
    const volume: zpkg.ext4.Volume = try .open(disk.io().disk);
    const path = found: {
        var lines = std.mem.tokenizeScalar(u8, data.ext4_files, '\n');
        while (lines.next()) |line| {
            const p = line[0..std.mem.indexOfScalar(u8, line, ' ').?];
            if (std.mem.endsWith(u8, p, "/boot/kernel")) break :found p;
        }
        return error.NoSuchKernel;
    };
    const inode = try volume.find(path);
    const bytes = try a.alloc(u8, @intCast(inode.size));
    try volume.read(inode, 0, bytes);
    const slot: usize = @intCast(try volume.whole(try volume.find("zpkg/state.0")));
    // i_block is 40 bytes into an inode, i_size_lo 4.
    const size_at = std.mem.indexOf(u8, disk.image, &inode.map).? - 36;

    for ([_]struct { u64, u64, bool }{
        .{ inode.size, inode.size, true },
        .{ inode.size, inode.size - 1, false },
        .{ zpkg.boot.max_kernel + 1, zpkg.boot.max_kernel + 1, false },
    }) |c| {
        std.mem.writeInt(u32, disk.image[size_at..][0..4], @intCast(c[0]), .little);
        var g: zpkg.state.Generation = .{ .number = 1, .kernel = .{ .path = path, .size = c[1] } };
        std.crypto.hash.sha2.Sha256.hash(bytes[0..@intCast(@min(c[1], bytes.len))], &g.kernel.sha256, .{});
        zpkg.slots.encode(disk.image[slot..][0..zpkg.state.file_size], 9, &(zpkg.state.State{ .target = g }).encode());
        disk.asked = 0;
        const choice = zpkg.boot.choose(disk.io());
        try testing.expectEqual(c[2], choice == .kernel);
        try testing.expectEqual(if (c[2]) bytes.len else 0, disk.asked);
    }
}

/// A disk whose writes are recorded, and may be refused or cut off.
const Odd = struct {
    a: Allocator,
    image: []u8,
    slots: [2]u64,
    refuses: bool,
    /// Bytes of the next write that arrive before the power fails.
    cut: ?usize = null,
    wrong: bool = false,

    fn io(o: *Odd) zpkg.boot.Io {
        return .{ .disk = .{ .ctx = o, .read = read }, .write = write, .memory = memory, .usable = usable };
    }
    fn read(ctx: *anyopaque, offset: u64, buf: []u8) bool {
        const o: *Odd = @ptrCast(@alignCast(ctx));
        if (offset > o.image.len or buf.len > o.image.len - offset) return false;
        @memcpy(buf, o.image[@intCast(offset)..][0..buf.len]);
        return true;
    }
    fn write(ctx: *anyopaque, offset: u64, bytes: []const u8) bool {
        const o: *Odd = @ptrCast(@alignCast(ctx));
        // Only a state file, whole, that is one now, on a filesystem without the mark of damage.
        const there = o.image[@intCast(offset)..];
        if (std.mem.indexOfScalar(u64, &o.slots, offset) == null or bytes.len != zpkg.state.file_size or
            !std.mem.startsWith(u8, there, zpkg.slots.magic) or there[zpkg.slots.header_len] != zpkg.state.State.version or
            o.image[1024 + 58] & 2 != 0) o.wrong = true;
        if (o.refuses) return false;
        const n = o.cut orelse bytes.len;
        @memcpy(there[0..n], bytes[0..n]);
        return n == bytes.len;
    }
    fn memory(ctx: *anyopaque, len: usize) ?[]u8 {
        const o: *Odd = @ptrCast(@alignCast(ctx));
        return o.a.alloc(u8, len) catch null;
    }
    fn usable(_: *anyopaque, _: []const u8) bool {
        return true;
    }

    /// The state in force, by the rule in DECISIONS.md: the newest undamaged file of a known version.
    fn state(o: *Odd) ?zpkg.state.State {
        return if (o.newest()) |n| n.state else null;
    }
    fn newest(o: *Odd) ?struct { state: zpkg.state.State, seq: u64 } {
        var best: ?zpkg.state.State = null;
        var seq: u64 = 0;
        for (o.slots) |at| {
            const d = zpkg.slots.decode(o.image[@intCast(at)..][0..zpkg.state.file_size]) orelse continue;
            const s = zpkg.state.State.decode(d.payload) orelse continue;
            if (best == null or d.seq > seq) {
                best = s;
                seq = d.seq;
            }
        }
        return if (best) |b| .{ .state = b, .seq = seq } else null;
    }
};

test "loader: whatever the state files, the kernels and the disk are like" {
    var outer: std.heap.ArenaAllocator = .init(testing.allocator);
    defer outer.deinit();
    const image = try outer.allocator().dupe(u8, data.ext4_fs);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7a706b67);
    const r = prng.random();

    var o: Odd = .{ .a = arena.allocator(), .image = image, .slots = undefined, .refuses = false };
    const volume: zpkg.ext4.Volume = try .open(o.io().disk);
    for (&o.slots, [_][]const u8{ "zpkg/state.0", "zpkg/state.1" }) |*at, path| at.* = try volume.whole(try volume.find(path));
    var kernels: [2]zpkg.state.Generation = undefined;
    var found: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, data.ext4_files, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ' ');
        const path = f.next().?;
        if (found == 2 or !std.mem.endsWith(u8, path, "/boot/kernel")) continue;
        const size = try std.fmt.parseInt(u64, f.next().?, 10);
        kernels[found] = .{ .number = found + 1, .kernel = .{ .path = path, .size = size, .sha256 = try zpkg.json.unhex(32, f.next().?) } };
        found += 1;
    }
    try testing.expectEqual(2, found);

    var trials: usize = 0;
    for (0..4000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        _ = arena.reset(.retain_capacity);
        var known: usize = 0;
        for (o.slots, 0..) |at, i| {
            const file = image[@intCast(at)..][0..zpkg.state.file_size];
            var s: zpkg.state.State = .{ .target = kernels[r.uintLessThan(usize, 2)], .good = kernels[r.uintLessThan(usize, 2)] };
            if (s.target.number != s.good.number and r.boolean()) {
                s.status = .trial;
                s.tries = r.uintAtMost(u8, 3);
            }
            // As if another kernel had been installed than the one that is there.
            if (r.uintLessThan(u8, 5) == 0) s.target.kernel.sha256[0] ^= 1;
            if (r.uintLessThan(u8, 5) == 0) s.good.kernel.sha256[0] ^= 1;
            // A number stands for one generation.
            if (s.good.number == s.target.number) s.good = s.target;
            var payload = s.encode();
            const kind = r.uintLessThan(u8, 8);
            if (kind == 0) payload[0] += 1;
            zpkg.slots.encode(file, 2 * r.uintLessThan(u64, 5) + i + 1, &payload);
            switch (kind) {
                0 => {},
                1 => r.bytes(file),
                2 => file[r.uintLessThan(usize, zpkg.slots.header_len + payload.len)] ^= 0x10,
                else => known += 1,
            }
        }
        const marked = r.uintLessThan(u8, 8) == 0;
        image[1024 + 58] = if (marked) image[1024 + 58] | 2 else image[1024 + 58] & ~@as(u8, 2);
        o.refuses = r.uintLessThan(u8, 6) == 0;

        // Nobody confirms.
        var in_a_row: usize = 0;
        for (0..6) |_| {
            o.cut = if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(usize, zpkg.state.file_size) else null;
            const seq = if (o.newest()) |n| n.seq else 0;
            const before = o.state();
            const choice = zpkg.boot.choose(o.io());
            try testing.expect(!o.wrong);
            const was = before orelse {
                try testing.expectEqual(zpkg.boot.Choice.unmanaged, choice);
                break;
            };
            if (o.cut != null and !o.refuses) {
                // The power is gone: whatever was chosen did not start. Of two files the older one was
                // written, so what was in force still is, if not what follows it.
                if (known == 2) try testing.expect(o.newest().?.seq >= seq);
                known = 0;
                continue;
            }
            const chosen: ?u64 = switch (choice) {
                .unmanaged => null,
                .loaders => return error.Unexpected,
                .kernel => |k| k.generation,
            };
            if (chosen) |n| {
                // It is one that the state in force names, and what was installed under that name.
                const g = if (n == was.target.number) was.target else was.good;
                try testing.expectEqual(n, g.number);
                var sha: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(choice.kernel.image, &sha, .{});
                const other = if (was.good.number == n) was.good else g;
                try testing.expect(std.mem.eql(u8, &sha, &g.kernel.sha256) or std.mem.eql(u8, &sha, &other.kernel.sha256));
            }
            if (choice.onTrial()) {
                trials += 1;
                in_a_row += 1;
                const after = o.state().?;
                try testing.expectEqual(was.target.number, chosen.?);
                try testing.expectEqual(was.tries - 1, after.tries);
                try testing.expectEqual(after.target.number, after.booted);
            } else in_a_row = 0;
            try testing.expect(in_a_row <= zpkg.state.max_tries);
            // The known good system starts whenever it is sound.
            if (chosen == null) try testing.expect(!std.mem.eql(u8, &was.good.kernel.sha256, &kernels[@intCast(was.good.number - 1)].kernel.sha256));
        }
    }
    try testing.expect(trials > 500);
}

test "keys that crowd a few places in the map are few enough, or refused before they get there" {
    const max = zpkg.limits.max_json_keys;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The map takes a place by the low bits of this hash. All 14 that it uses for so many keys would be the worst
    // case, and take long to find; these 8 leave 64 places.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "[{\"x:\":0},{");
    var n: u64 = 0;
    var picked: usize = 0;
    while (picked < max) : (n += 1) {
        var key: [10]u8 = undefined;
        _ = try std.fmt.bufPrint(&key, "{x:0>10}", .{n});
        if (std.array_hash_map.hashString(&key) & 0xff != 0) continue;
        if (picked != 0) try text.append(a, ',');
        try text.print(a, "\"{s}\":{{\"y\":0}}", .{key}); // zig-lens-ignore: JSON-IN-FMT hexadecimal digits only
        picked += 1;
    }
    const got = try zpkg.json.parse(a, try std.mem.concat(a, u8, &.{ text.items, "}]" }));
    try testing.expectEqual(max, got.array.items[1].object.count());
    try testing.expectError(error.InvalidJson, zpkg.json.parse(a, try std.mem.concat(a, u8, &.{ text.items, ",\"one more\":0}]" })));
}

test "metadata without hashes in its parent is short, whatever the fetcher says" {
    const max = zpkg.limits.max_unhashed;
    for ([_]bool{ false, true }) |unbounded| for ([_]bool{ false, true }) |hashed| for ([_]usize{ max, max + 1 }) |length| {
        errdefer std.debug.print("unbounded {}, hashed {}, {d}\n", .{ unbounded, hashed, length });
        var w: World = .{ .arena = undefined };
        try w.start(&.{lib1});
        defer w.end();
        const a = w.arena.allocator();
        const signer = w.repo.by.signers[0];
        const long = try a.alloc(u8, length);
        @memset(long, ' ');
        const snapshot = w.repo.files.get("1.snapshot.json").?;
        @memcpy(long[0..snapshot.len], snapshot);
        try w.repo.files.put(a, "1.snapshot.json", long);
        const hashes = if (hashed) try std.mem.concat(a, u8, &.{ ",\"hashes\":{\"sha256\":\"", &zpkg.json.hexDigest(long), "\"}" }) else "";
        try w.repo.files.put(a, "timestamp.json", try sign(a, signer, &.{ "{\"_type\":\"timestamp\",\"version\":1,\"meta\":{\"snapshot.json\":{\"version\":1", hashes, "}}", head, "}" }));
        var f = w.repo.fetcher();
        const Unbounded = struct {
            var asked: usize = 0;
            fn all(ctx: *anyopaque, _: Allocator, name: []const u8, most: usize) zpkg.tuf.FetchError![]u8 {
                if (std.mem.eql(u8, name, "1.snapshot.json")) asked = most;
                const r: *world.Repo = @ptrCast(@alignCast(ctx));
                return r.a.dupe(u8, r.files.get(name) orelse return error.NotFound);
            }
        };
        if (unbounded) f.metadata = Unbounded.all;
        if (hashed or length == max) _ = try w.c.refresh(f) else try testing.expectError(error.TooLarge, w.c.refresh(f));
        if (unbounded) try testing.expectEqual(@as(usize, if (hashed) zpkg.limits.max_snapshot else max), Unbounded.asked);
    };
}

test "no repository is signed that names more packages than a client reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const by: zpkg.repo.RoleKeys = .{ .signers = &.{try .fromSeed(a, @splat(7))}, .threshold = 1 };
    const list = try a.alloc(zpkg.repo.PackageTarget, zpkg.limits.max_json_keys + 1);
    for (list, 0..) |*p, i| p.* = .{ .info = .{ .name = try std.fmt.allocPrint(a, "p{d}", .{i}), .version = "1.0.0", .arch = "any" }, .length = 1, .sha256 = @splat(0) };
    try testing.expectError(error.TooManyTargets, zpkg.repo.targets(a, 1, now, list, by));
    const most = try zpkg.repo.targets(a, 1, now, list[1..], by);
    try testing.expect(most.len <= zpkg.limits.max_targets);
    _ = try zpkg.json.parse(a, most);
}

test "a new root is for the repository of the one before" {
    const names = [_]?[]const u8{ "stable", "testing", "stabl", null };
    for (names) |here| for (names) |offered| {
        var w: World = .{ .arena = undefined };
        try w.start(&.{});
        defer w.end();
        const a = w.arena.allocator();
        const by = w.repo.by;
        var in: zpkg.repo.RootInput = .{ .version = 1, .expires = now + 1000 * day, .repository = here, .root = by, .timestamp = by, .snapshot = by, .targets = by };
        const trusted = try zpkg.tuf.loadRoot(a, try zpkg.repo.root(a, in, &.{}), .strict);
        in.version = 2;
        in.repository = offered;
        // The root keys are the same, so that the name alone decides.
        const next = zpkg.tuf.nextRoot(a, trusted, try zpkg.repo.root(a, in, &.{}), .strict);
        const same = if (here) |x| if (offered) |y| std.mem.eql(u8, x, y) else false else offered == null;
        if (same) _ = try next else try testing.expectError(error.OtherRepository, next);
    };
}

test "a root without a name is followed by others without one, and by none with a name" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{});
    defer w.end();
    const a = w.arena.allocator();
    const by = w.repo.by;
    var next: zpkg.repo.RootInput = .{ .version = 2, .expires = now + 1000 * day, .root = by, .timestamp = by, .snapshot = by, .targets = by };
    try w.repo.files.put(a, "2.root.json", try zpkg.repo.root(a, next, &.{}));
    try testing.expectEqual(2, (try w.c.refresh(w.repo.fetcher())).root.version);
    next.version = 3;
    next.repository = "stable";
    try w.repo.files.put(a, "3.root.json", try zpkg.repo.root(a, next, &.{}));
    try testing.expectError(error.OtherRepository, w.c.refresh(w.repo.fetcher()));
}

test "a machine keeps its root when it is served the next one of another repository" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{});
    defer w.end();
    const a = w.arena.allocator();
    const by = w.repo.by;
    const others: zpkg.repo.RoleKeys = .{ .signers = &.{try .fromSeed(a, @splat(0x66))}, .threshold = 1 };
    const next: zpkg.repo.RootInput = .{ .version = 2, .expires = now + 1000 * day, .repository = "testing", .root = by, .timestamp = others, .snapshot = others, .targets = others };
    try w.repo.files.put(a, "2.root.json", try zpkg.repo.root(a, next, &.{}));
    try testing.expectError(error.OtherRepository, w.c.refresh(w.repo.fetcher()));
    try testing.expect(w.repo.files.swapRemove("2.root.json"));
    try testing.expectEqual(1, (try w.c.refresh(w.repo.fetcher())).root.version);
}

test "names, link targets and descriptions have no control characters, written in two bytes either" {
    const tar = zpkg.tar;
    // U+0080, U+0085, U+009B and U+009F; next to them U+00A0 and U+00C2, which are none.
    for ([_][]const u8{ "\u{80}", "\u{85}", "\u{9b}", "\u{9f}" }) |c| {
        var buffer: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "a{s}b", .{c});
        try testing.expect(!tar.safePath(name));
        try testing.expect(!tar.safeLink("l", name));
        const info: zpkg.manifest.Info = .{ .name = "a", .version = "1.0.0", .arch = "any", .description = name };
        try testing.expectError(error.InvalidManifest, info.check());
    }
    for ([_][]const u8{ "a\u{a0}b", "a\u{c2}b", "\u{442}\u{435}\u{441}\u{442}", "\u{65e5}\u{672c}" }) |name| {
        try testing.expect(tar.safePath(name));
        try testing.expect(tar.safeLink("l", name));
        try (zpkg.manifest.Info{ .name = "a", .version = "1.0.0", .arch = "any", .description = name }).check();
    }
}

test "one package that is refused stops the whole list, and is named with its field" {
    var w: World = .{ .arena = undefined };
    try w.start(&.{ lib1, world.hello1 });
    defer w.end();
    const a = w.arena.allocator();
    w.repo.list.items[0].info.description = "a\u{9b}2Jb";
    try w.repo.publish(&.{});
    try testing.expectError(error.InvalidManifest, w.install(&.{"hello"}));
    try testing.expectEqualStrings("libgreet 1.0.0: description", w.c.refused);
    w.repo.list.items[0].info.description = "";
    try w.repo.publish(&.{});
    const at = (try w.install(&.{"hello"})).generation;
    try testing.expectEqualStrings("", w.c.refused);

    // The same in the database of what is installed.
    const path = try std.fmt.allocPrint(a, "zpkg/gen/{d}/db.json", .{at});
    const text = try zpkg.json.canonical(a, try zpkg.json.parse(a, try world.read(&w.c, path)));
    const none = "\"description\":\"\"";
    const first = std.mem.indexOf(u8, text, none).?;
    try replace(&w.c, path, 0o644, try std.mem.concat(a, u8, &.{ text[0..first], "\"description\":\"\\u009b\"", text[first + none.len ..] }));
    try testing.expectError(error.DatabaseDamaged, w.c.databaseOf(at));
    try testing.expect(std.mem.endsWith(u8, w.c.refused, " 1.0.0: description"));
    // The offered list is in order, and nothing is said of it.
    const u = try w.c.stored();
    try testing.expectEqual(2, (try w.c.available(&u)).len);
    try testing.expectEqualStrings("", w.c.refused);

    const good: zpkg.manifest.Info = .{ .name = "a", .version = "1.0.0", .arch = "any" };
    for ([_]zpkg.manifest.Info{
        .{ .name = "A", .version = "1.0.0", .arch = "any" },
        .{ .name = "a", .version = "1.0.0", .arch = "\x1b" },
        .{ .name = "a", .version = "\x1b", .arch = "any" },
        .{ .name = "a", .version = "1.0.0", .arch = "any", .description = "\x1b" },
        .{ .name = "a", .version = "1.0.0", .arch = "any", .depends = &.{.{ .name = "a", .version = "1.0.0" }} },
    }, [_][]const u8{ "name", "arch", "version", "description", "depends" }) |bad, field| {
        try testing.expectError(error.InvalidManifest, bad.check());
        try testing.expectEqualStrings(field, @tagName(bad.refused()));
    }
    try good.check();
}

test "names, link targets and descriptions have nothing that changes the order in which they are read" {
    const tar = zpkg.tar;
    for ([_][]const u8{
        "\u{61c}",  "\u{200e}", "\u{200f}", "\u{2028}", "\u{2029}", "\u{202a}", "\u{202b}", "\u{202c}",
        "\u{202d}", "\u{202e}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
    }) |c| {
        for ([_][]const u8{ "", "a" }) |before| for ([_][]const u8{ "", "b" }) |after| {
            var buffer: [8]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ before, c, after });
            try testing.expect(!tar.safePath(name));
            try testing.expect(!tar.safeLink("l", name));
            const info: zpkg.manifest.Info = .{ .name = "a", .version = "1.0.0", .arch = "any", .description = name };
            try testing.expectError(error.InvalidManifest, info.check());
        };
    }
    // Their neighbours, and letters that are written from right to left without them.
    for ([_][]const u8{ "\u{61b}", "\u{61d}", "\u{200d}", "\u{2010}", "\u{2027}", "\u{202f}", "\u{2065}", "\u{206a}", "\u{5e9}\u{5dc}" }) |name| {
        try testing.expect(tar.safePath(name));
        try testing.expect(tar.safeLink("l", name));
        try (zpkg.manifest.Info{ .name = "a", .version = "1.0.0", .arch = "any", .description = name }).check();
    }
}

test "bytes that are no UTF-8 are no JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "\x9b", "a\xc2", "\xe2\x80", "\xc0\x9b", "\xed\xa0\x80", "\\ud800" }) |bytes| {
        const text = try std.mem.concat(arena.allocator(), u8, &.{ "{\"a\":\"", bytes, "\"}" });
        try testing.expectError(error.InvalidJson, zpkg.json.parse(arena.allocator(), text));
    }
    _ = try zpkg.json.parse(arena.allocator(), "{\"a\":\"\u{9b}\"}");
}
