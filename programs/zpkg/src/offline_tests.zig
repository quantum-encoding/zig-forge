//! What a signer refuses to sign. The keys are throwaway ones.

const std = @import("std");
const zpkg = @import("root.zig");
const testing = std.testing;
const offline = zpkg.offline;
const Target = zpkg.repo.PackageTarget;

const day = 86400;
const now = 1_800_000_000;

fn package(name: []const u8, version: []const u8, arch: []const u8, content: u8) Target {
    return .{ .info = .{ .name = name, .version = version, .arch = arch, .description = "A package" }, .length = 100, .sha256 = @splat(content) };
}

const one = package("one", "1.0.0", "any", 1);
const two = package("two", "1.0.0", "x86_64", 2);
const one_next = package("one", "2.0.0", "any", 3);

fn proposed(a: std.mem.Allocator, list: []const Target) ![]u8 {
    return offline.proposal(a, 5, now + 90 * day, list);
}

test "what is new is told apart from what was signed before" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blame: ?zpkg.manifest.Info = null;
    const first = try offline.review(a, try proposed(a, &.{ one, two }), &.{}, &blame);
    try testing.expectEqual(2, first.new.len);
    const next = try offline.review(a, try proposed(a, &.{ one, two, one_next }), &.{ two, one }, &blame);
    try testing.expectEqual(3, next.list.len);
    try testing.expectEqual(1, next.new.len);
    try testing.expectEqualStrings("2.0.0", next.new[0].info.version);
    try testing.expectEqualSlices(u8, &one_next.sha256, &next.new[0].sha256);
    // A renewal: the same packages, and a later end.
    try testing.expectEqual(0, (try offline.review(a, try proposed(a, &.{ one, two }), &.{ one, two }, &blame)).new.len);
    try testing.expectEqual(null, blame);
}

test "nothing signed before may be missing or different" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blame: ?zpkg.manifest.Info = null;
    try testing.expectError(error.TargetRemoved, offline.review(a, try proposed(a, &.{two}), &.{ one, two }, &blame));
    try testing.expectEqualStrings("one", blame.?.name);
    var content = one;
    content.sha256[31] ^= 1;
    var length = one;
    length.length += 1;
    var system = one;
    system.info.system = true;
    var depends = one;
    depends.info.depends = &.{.{ .name = "two", .version = "*" }};
    var description = one;
    description.info.description = "Another";
    for ([_]Target{ content, length, system, depends, description }) |changed| {
        blame = null;
        try testing.expectError(error.TargetChanged, offline.review(a, try proposed(a, &.{ changed, two }), &.{ one, two }, &blame));
        try testing.expectEqualStrings("one", blame.?.name);
    }
}

test "a second package cannot call itself a version that is there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blame: ?zpkg.manifest.Info = null;
    // "any" and an architecture reach the same machine; two architectures do not.
    const other = package("one", "1.0.0", "x86_64", 9);
    try testing.expectError(error.VersionExists, offline.review(a, try proposed(a, &.{ one, other }), &.{one}, &blame));
    try testing.expectError(error.VersionExists, offline.review(a, try proposed(a, &.{ one, other }), &.{}, &blame));
    const arm = package("two", "1.0.0", "aarch64", 9);
    try testing.expectEqual(1, (try offline.review(a, try proposed(a, &.{ two, arm }), &.{two}, &blame)).new.len);
}

/// `text` with `from`, which is in it once, replaced.
fn with(a: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
    try testing.expectEqual(1, std.mem.count(u8, text, from));
    return std.mem.replaceOwned(u8, a, text, from, to);
}

test "a proposal says nothing but its packages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blame: ?zpkg.manifest.Info = null;
    const good = try zpkg.json.canonical(a, try zpkg.json.parse(a, try proposed(a, &.{one})));
    _ = try offline.review(a, good, &.{}, &blame);

    // A key that could sign packages of its own ever after.
    const key: zpkg.repo.Signer = try .fromSeed(a, @splat(0x55));
    const object = try zpkg.json.canonical(a, key.object);
    const delegation = try std.fmt.allocPrint(a,
        \\"_type":"targets","delegations":{{"keys":{{"{s}":{s}}},"roles":[{{"keyids":["{s}"],"name":"x","paths":["*/*"],"terminating":false,"threshold":1}}]}}
    , .{ key.id, object, key.id });
    const target = "\"custom\":{\"zpkg\":";
    for ([_][2][]const u8{
        .{ "\"_type\":\"targets\"", delegation },
        .{ "\"_type\":\"targets\"", "\"_type\":\"targets\",\"note\":\"x\"" },
        .{ target, "\"note\":1," ++ target },
        .{ target, "\"custom\":{\"note\":1,\"zpkg\":" },
        .{ "\"system\":false", "\"note\":1,\"system\":false" },
        .{ "\"one/one-1.0.0-any.zpk\"", "\"one/one-1.0.1-any.zpk\"" },
        .{ "\"spec_version\":\"1.0.", "\"spec_version\":\"1.9." },
    }) |change|
        try testing.expectError(error.NotPlain, offline.review(a, try with(a, good, change[0], change[1]), &.{}, &blame));
    try testing.expectError(error.NotAPackage, offline.review(a, try with(a, good, "\"zpkg\"", "\"other\""), &.{}, &blame));
}

test "the signer has every new package, and no other" {
    var blame: ?zpkg.manifest.Info = null;
    try offline.inHand(&.{ one, two }, &.{ two, one }, &blame);
    try offline.inHand(&.{}, &.{}, &blame);
    try testing.expectEqual(null, blame);
    try testing.expectError(error.NotInHand, offline.inHand(&.{ one, two }, &.{one}, &blame));
    try testing.expectEqualStrings("two", blame.?.name);
    var other = two;
    other.sha256[0] ^= 1;
    try testing.expectError(error.NotInHand, offline.inHand(&.{two}, &.{other}, &blame));
    try testing.expectError(error.NotProposed, offline.inHand(&.{one}, &.{ one, two }, &blame));
}

test "a root names keys that are elsewhere, and only those present sign it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x: zpkg.repo.Signer = try .fromSeed(a, @splat(0x11));
    const y: zpkg.repo.Signer = try .fromSeed(a, @splat(0x22));
    const z: zpkg.repo.Public = .{ .id = (try zpkg.repo.Signer.fromSeed(a, @splat(0x33))).id, .object = (try zpkg.repo.Signer.fromSeed(a, @splat(0x33))).object };
    const other: zpkg.repo.RoleKeys = .{ .signers = &.{}, .threshold = 1, .absent = &.{z} };
    var in: zpkg.repo.RootInput = .{
        .version = 1,
        .expires = now + day,
        .root = .{ .signers = &.{ x, y }, .threshold = 2, .absent = &.{z} },
        .timestamp = other,
        .snapshot = other,
        .targets = other,
    };
    const root = try zpkg.tuf.loadRoot(a, try zpkg.repo.root(a, in, &.{}), .strict);
    try testing.expectEqual(3, root.root.keyids.len);
    try testing.expectEqualStrings(z.id, root.targets.keyids[0]);
    in.root = .{ .signers = &.{x}, .threshold = 2, .absent = &.{z} };
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, try zpkg.repo.root(a, in, &.{}), .strict));
}

test "the digest is of the repository, the list and its number" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try offline.digest(a, "stable", 5, &.{ one, two });
    try testing.expectEqualStrings(&d, &try offline.digest(a, "stable", 5, &.{ two, one }));
    try testing.expect(!std.mem.eql(u8, &d, &try offline.digest(a, "stable", 6, &.{ one, two })));
    try testing.expect(!std.mem.eql(u8, &d, &try offline.digest(a, "testing", 5, &.{ one, two })));
    var words = two;
    words.info.description = "Another";
    try testing.expect(!std.mem.eql(u8, &d, &try offline.digest(a, "stable", 5, &.{ one, words })));
}

test "the version that a new one takes the place of" {
    const old = [_]Target{ package("one", "9.0.0", "any", 1), package("one", "10.0.0", "any", 2), package("one", "11.0.0", "aarch64", 3) };
    try testing.expectEqualStrings("10.0.0", (try offline.highest(&old, package("one", "12.0.0", "x86_64", 4).info)).?);
    try testing.expectEqualStrings("11.0.0", (try offline.highest(&old, package("one", "12.0.0", "any", 4).info)).?);
    try testing.expectEqual(null, try offline.highest(&old, two.info));
    try testing.expect(try offline.lower("9.0.0", "10.0.0") and !try offline.lower("10.0.0", "10.0.0"));
}

fn half(a: std.mem.Allocator, seed: u8) !zpkg.repo.Public {
    const s: zpkg.repo.Signer = try .fromSeed(a, @splat(seed));
    return .{ .id = s.id, .object = s.object };
}

fn draftOf(a: std.mem.Allocator, version: i64, name: ?[]const u8, seeds: []const u8, threshold: usize) ![]u8 {
    const keys = try a.alloc(zpkg.repo.Public, seeds.len);
    for (seeds, keys) |s, *k| k.* = try half(a, s);
    return draftWith(a, version, name, keys, threshold, .{ 0x70, 0x71, 0x72 });
}

fn draftWith(a: std.mem.Allocator, version: i64, name: ?[]const u8, keys: []const zpkg.repo.Public, threshold: usize, others: [3]u8) ![]u8 {
    var by: [3]zpkg.repo.RoleKeys = undefined;
    for (others, &by) |seed, *k| k.* = .{ .signers = &.{}, .threshold = 1, .absent = try a.dupe(zpkg.repo.Public, &.{try half(a, seed)}) };
    return offline.draftRoot(a, .{ .version = version, .expires = now + day, .repository = name, .root = .{ .signers = &.{}, .threshold = threshold, .absent = keys }, .timestamp = by[0], .snapshot = by[1], .targets = by[2] });
}

test "no key has two roles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = [_]zpkg.repo.Public{ try half(a, 1), try half(a, 2) };
    _ = try offline.reviewRoot(a, try draftWith(a, 1, "stable", &root, 2, .{ 3, 4, 5 }));
    for ([_][3]u8{ .{ 3, 4, 3 }, .{ 3, 3, 4 }, .{ 3, 4, 1 }, .{ 2, 3, 4 } }) |others|
        try testing.expectError(error.TwoRoles, offline.reviewRoot(a, try draftWith(a, 1, "stable", &root, 2, others)));
}

test "a key in common is found however it is written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try offline.reviewRoot(a, try draftOf(a, 1, "stable", &.{ 1, 2 }, 2));
    var y = try offline.reviewRoot(a, try draftWith(a, 1, "testing", &.{try half(a, 4)}, 1, .{ 5, 6, 7 }));
    try testing.expectEqual(null, offline.shared(a, x, y));
    const id = (try half(a, 2)).id;
    var capitals = x.keys.get(id).?;
    capitals.public = try std.ascii.allocUpperString(a, capitals.public);
    try y.keys.put(a, "another id", capitals);
    try testing.expectEqualStrings(id, offline.shared(a, x, y).?);
}

test "a root is signed by one key after the other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const draft = try draftOf(a, 1, "stable", &.{ 1, 2, 3 }, 2);
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, draft, .strict));
    const first = try zpkg.repo.cosign(a, draft, try .fromSeed(a, @splat(1)));
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, first, .strict));
    try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, try zpkg.repo.cosign(a, first, try .fromSeed(a, @splat(1))), .strict));
    const both = try zpkg.repo.cosign(a, first, try .fromSeed(a, @splat(3)));
    const root = try zpkg.tuf.loadRoot(a, both, .strict);
    try testing.expectEqualStrings("stable", root.repository.?);
    // What is shown and signed stays the same whoever has signed already.
    try testing.expectEqualStrings(&try offline.rootDigest(a, draft), &try offline.rootDigest(a, both));
}

test "a draft of a root says nothing else, and follows the one before" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try zpkg.json.canonical(a, try zpkg.json.parse(a, try draftOf(a, 1, "stable", &.{ 1, 2 }, 2)));
    const one_ = try offline.reviewRoot(a, bytes);
    for ([_][2][]const u8{
        .{ "\"_type\":\"root\"", "\"_type\":\"root\",\"note\":1" },
        .{ "\"consistent_snapshot\":true", "\"consistent_snapshot\":false" },
        .{ "\"threshold\":2", "\"threshold\":3" },
        .{ "\"stable\"", "\"Stable\"" },
    }) |change| try testing.expectError(error.NotPlain, offline.reviewRoot(a, try with(a, bytes, change[0], change[1])));

    const next = try offline.reviewRoot(a, try draftOf(a, 2, "stable", &.{ 1, 2 }, 2));
    try offline.follows(null, one_);
    try offline.follows(one_, next);
    try testing.expectError(error.VersionMismatch, offline.follows(null, next));
    try testing.expectError(error.VersionMismatch, offline.follows(one_, one_));
    try testing.expectError(error.OtherRepository, offline.follows(one_, try offline.reviewRoot(a, try draftOf(a, 2, "testing", &.{ 1, 2 }, 2))));
    try testing.expectError(error.NoName, offline.follows(null, try offline.reviewRoot(a, try draftOf(a, 1, null, &.{1}, 1))));
}

test "a repository's name can be shown on a terminal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [257]u8 = @splat('a');
    for ([_][]const u8{ "", &long, "a\x1b[2Jb", "a\nb", "a\x7fb", "a\u{80}b", "a\u{9b}2Jb", "a\u{202e}b", "\u{442}\u{435}\u{441}\u{442}" }) |name| {
        const draft = try draftOf(a, 1, name, &.{1}, 1);
        try testing.expectError(error.NotShowable, zpkg.tuf.readRoot(a, draft));
        try testing.expectError(error.NotShowable, zpkg.tuf.loadRoot(a, try zpkg.repo.cosign(a, draft, try .fromSeed(a, @splat(1))), .strict));
    }
    for ([_][]const u8{ "stable", "Zigix, stable", "~", long[0..256] }) |name|
        try testing.expectEqualStrings(name, (try zpkg.tuf.readRoot(a, try draftOf(a, 1, name, &.{1}, 1))).repository.?);
}

test "a role's key ids can be shown on a terminal, each as one word" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try zpkg.json.canonical(a, try zpkg.json.parse(a, try draftOf(a, 1, "stable", &.{1}, 1)));
    const own = try std.mem.concat(a, u8, &.{ "[\"", (try half(a, 1)).id, "\"" });
    const long: [257]u8 = @splat('a');
    // An id that no key has. Nobody signed this: it is what a person is shown before signing.
    for ([_][]const u8{ "", &long, "\\u001b[2J", "a\\nb", "a  NEW", "\\u007f", "\u{9b}2J", "\u{e9}" }) |id|
        try testing.expectError(error.NotShowable, zpkg.tuf.readRoot(a, try with(a, plain, own, try std.mem.concat(a, u8, &.{ own, ",\"", id, "\"" }))));
    for ([_][]const u8{ "!", "~", "key-1", long[0..256] }) |id|
        try testing.expectEqual(2, (try zpkg.tuf.readRoot(a, try with(a, plain, own, try std.mem.concat(a, u8, &.{ own, ",\"", id, "\"" })))).root.keyids.len);
}
