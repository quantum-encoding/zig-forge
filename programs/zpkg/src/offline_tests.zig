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
