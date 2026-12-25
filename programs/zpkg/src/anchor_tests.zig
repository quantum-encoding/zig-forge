//! Tests whose inputs and expected results come from outside: see tests/vectors/SOURCES.md.

const std = @import("std");
const data = @import("testdata");
const zpkg = @import("root.zig");
const crashfs = @import("crashfs.zig");
const tar = zpkg.tar;
const testing = std.testing;

fn arenaOf() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "RFC 8032 section 7.1: public keys, signatures, verification" {
    var arena = arenaOf();
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, data.rfc8032, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        var f = std.mem.splitScalar(u8, line, ' ');
        const name = f.next().?;
        const seed = try zpkg.json.unhex(32, f.next().?);
        const public = f.next().?;
        const msg_hex = f.next().?;
        const sig_hex = f.next().?;
        const msg = try a.alloc(u8, if (msg_hex[0] == '-') 0 else msg_hex.len / 2);
        if (msg.len != 0) _ = try std.fmt.hexToBytes(msg, msg_hex);
        if (std.mem.eql(u8, name, "1024")) try testing.expectEqual(1023, msg.len);
        var sig = try zpkg.json.unhex(64, sig_hex);

        const s: zpkg.repo.Signer = try .fromSeed(a, seed);
        try testing.expectEqualStrings(public, &std.fmt.bytesToHex(s.pair.public_key.toBytes(), .lower));
        try testing.expectEqual(sig, (try s.pair.sign(msg, null)).toBytes());
        try testing.expect(zpkg.keys.verifyEd25519(public, msg, &sig));
        sig[7] ^= 1;
        try testing.expect(!zpkg.keys.verifyEd25519(public, msg, &sig));
    }
    try testing.expectEqual(5, count);
}

test "OpenSSL's signature over CPython's canonical JSON is accepted, and nothing altered is" {
    var arena = arenaOf();
    defer arena.deinit();
    const a = arena.allocator();
    const root = try zpkg.tuf.loadRoot(a, data.openssl_root, .strict);
    try testing.expectEqual(1, root.version);
    try testing.expectEqual(zpkg.time.parse("2040-01-01T00:00:00Z").?, root.expires);
    for ([_][2][]const u8{ .{ "2040", "2041" }, .{ "\"version\": 1", "\"version\": 2" }, .{ "quotes", "Quotes" } }) |c| {
        const bad = try std.mem.replaceOwned(u8, a, data.openssl_root, c[0], c[1]);
        try testing.expect(!std.mem.eql(u8, bad, data.openssl_root));
        try testing.expectError(error.Unsigned, zpkg.tuf.loadRoot(a, bad, .strict));
    }
}

test "GNU tar's archive unpacks to what CPython hashed, and building it again gives GNU tar's bytes" {
    var arena = arenaOf();
    defer arena.deinit();
    const a = arena.allocator();
    var disk: crashfs.CrashFs = try .init(a);
    const fs = disk.fs();
    var in: std.Io.Reader = .fixed(data.gnu_tar);
    const got = try zpkg.package.unpack(a, fs, &in, "out");
    try testing.expectEqualStrings("echo hello", std.mem.trim(u8, (try fs.readFile(a, "out/bin/hello", 100)).?[10..], "\n"));
    try testing.expectEqualStrings("hello", try fs.readLink(a, "out/bin/hi"));
    try testing.expectEqualStrings("hall\u{f6}\n", (try fs.readFile(a, "out/share/gr\u{fc}\u{df}e", 100)).?);
    try testing.expectEqual(0o755, (try fs.lstat("out/bin/hello")).?.mode);
    try testing.expectEqualStrings("libgreet", got.manifest.info.depends[0].name);

    // From the disk, not from the archive's manifest.
    try fs.removeTree(a, "out/.zpkg", 2);
    const files = try zpkg.package.scan(a, fs, "out");
    try testing.expectEqual(17, files.len);
    var out: std.Io.Writer.Allocating = .init(a);
    try zpkg.package.build(a, fs, "out", .{ .info = got.manifest.info, .files = files }, &out.writer);
    try testing.expectEqualSlices(u8, data.gnu_tar, out.written());
}

fn walk(bytes: []const u8) tar.Error!void {
    var in: std.Io.Reader = .fixed(bytes);
    var r: tar.Reader = .{ .in = &in };
    var buf: [100]u8 = undefined;
    while (try r.next()) |_| while (try r.read(&buf) != 0) {};
}

test "CPython's hostile archives: each is refused, for its reason, and nothing lands outside" {
    for (data.hostile) |h| {
        errdefer std.debug.print("archive: {s}\n", .{h.name});
        var arena = arenaOf();
        defer arena.deinit();
        const a = arena.allocator();
        if (walk(h.bytes)) |_| try testing.expectEqualStrings(h.reader, "ok") else |e| try testing.expectEqualStrings(h.reader, @errorName(e));

        var disk: crashfs.CrashFs = try .init(a);
        const fs = disk.fs();
        try fs.writeNew("canary", 0o644, "alive");
        try fs.mkdirNew("store");
        var in: std.Io.Reader = .fixed(h.bytes);
        if (zpkg.package.unpack(a, fs, &in, "store/new")) |_| return error.Accepted else |e| {
            // Before anything is written: a filesystem's own refusal comes too late to count on.
            for ([_][]const u8{ "write-through-link", "write-below-file", "twice-in-manifest", "unsorted-manifest", "no-parent", "replaces-manifest" }) |name|
                if (std.mem.eql(u8, h.name, name)) try testing.expectEqual(error.InvalidManifest, e);
        }
        for (try fs.list(a, "")) |e| try testing.expect(std.mem.eql(u8, e.name, "canary") or std.mem.eql(u8, e.name, "store"));
        for (try fs.list(a, "store")) |e| try testing.expectEqualStrings("new", e.name);
        try testing.expectEqualStrings("alive", (try fs.readFile(a, "canary", 9)).?);
    }
    try testing.expectEqual(63, data.hostile.len);
}

test "path patterns agree with CPython's glob, the specification's examples among them" {
    var lines = std.mem.tokenizeScalar(u8, data.globs, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        var f = std.mem.splitScalar(u8, line, ' ');
        const pattern = f.next().?;
        const path = f.next().?;
        errdefer std.debug.print("{s} on {s}\n", .{ pattern, path });
        try testing.expectEqual(f.next().?[0] == '1', zpkg.tuf.matchPath(pattern, path));
    }
    try testing.expectEqual(400, count);
}

test "semver.org 2.0.0 section 11: the precedence examples" {
    for ([_][]const []const u8{
        &.{ "1.0.0", "2.0.0", "2.1.0", "2.1.1" },
        &.{ "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0" },
    }) |chain| for (chain, 0..) |x, i| for (chain, 0..) |y, j| {
        try testing.expectEqual(std.math.order(i, j), zpkg.version.order(try zpkg.version.parse(x), try zpkg.version.parse(y)));
    };
    // Section 10: build metadata does not count.
    try testing.expectEqual(.eq, zpkg.version.order(try zpkg.version.parse("1.0.0+20130313144700"), try zpkg.version.parse("1.0.0+exp.sha.5114f85")));
    // Section 11.4: numbers as numbers, below letters, of any length.
    for ([_][2][]const u8{ .{ "1.0.0-9", "1.0.0-10" }, .{ "1.0.0-999", "1.0.0-a" }, .{ "1.0.0-7", "1.0.0-99999999999999999999a" }, .{ "1.0.0-A", "1.0.0-a" } }) |c|
        try testing.expectEqual(.lt, zpkg.version.order(try zpkg.version.parse(c[0]), try zpkg.version.parse(c[1])));
    // Section 2: no leading zeroes, three numbers.
    for ([_][]const u8{ "01.0.0", "1.0", "1", "", "1.0.0-", "1.0.0-a..b", "v1.0.0" }) |bad|
        try testing.expectError(error.InvalidVersion, zpkg.version.parse(bad));
}

test "dates: the specification's example, and instants as POSIX date gives them" {
    // `date -u -d ... +%s` (GNU coreutils) for each.
    for ([_]struct { []const u8, i64 }{
        .{ "1985-10-21T01:21:00Z", 498705660 },
        .{ "1970-01-01T00:00:00Z", 0 },
        .{ "2000-02-29T12:00:00Z", 951825600 },
        .{ "2038-01-19T03:14:08Z", 2147483648 },
        .{ "2100-03-01T00:00:00Z", 4107542400 },
    }) |c| {
        try testing.expectEqual(c[1], zpkg.time.parse(c[0]).?);
        try testing.expectEqualStrings(c[0], &zpkg.time.format(c[1]));
    }
    for ([_][]const u8{ "2100-02-29T00:00:00Z", "2023-13-01T00:00:00Z", "2023-01-01T24:00:00Z", "2023-01-01T00:00:60Z", "2023-01-01T00:00:00+00:00", "2023-01-01 00:00:00Z", "" }) |bad|
        try testing.expectEqual(null, zpkg.time.parse(bad));
}
