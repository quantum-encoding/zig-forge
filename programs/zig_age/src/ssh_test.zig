//! Files that age 1.4.0 wrote (tools/make-age-files.sh) for OpenSSH's published test keys.

const std = @import("std");
const testing = std.testing;
const age = @import("root.zig");
const files = @import("age140");

const Identity = age.ssh_ed25519.Identity;
const Recipient = age.ssh_ed25519.Recipient;
const io_random = age.Entropy.fromIo(&testing.io);
/// ../zig_ssh/testdata. The first is there with and without a passphrase.
const keys = struct {
    const plain = @embedFile("ssh-key");
    const locked = @embedFile("ssh-key-pw");
    const public = @embedFile("ssh-key.pub");
    const gcm = @embedFile("ssh-key-gcm");
    const gcm_public = @embedFile("ssh-key-gcm.pub");
};
const password = "mekmitasdigoat";

fn expectContent(text: []const u8, id: age.Identity) !void {
    const plain = try age.decryptAlloc(testing.allocator, text, &.{id}, .{});
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings(files.content, plain);
}

test "ssh-ed25519: files of age 1.4.0" {
    const gpa = testing.allocator;
    const id: Identity = try .fromFile(gpa, keys.plain, null);
    const locked: Identity = try .fromFile(gpa, keys.locked, password);
    const gcm: Identity = try .fromFile(gpa, keys.gcm, password);
    for ([_]Identity{ id, locked }) |i| try expectContent(files.@"ed25519_1.age", i.identity());
    try expectContent(files.@"ed25519_gcm.age", gcm.identity());
    for ([_]Identity{ id, locked, gcm }) |i| try expectContent(files.@"all.age", i.identity());
    try testing.expectError(error.NoMatch, age.decryptAlloc(gpa, files.@"ed25519_1.age", &.{gcm.identity()}, .{}));
}

test "ssh-ed25519: public keys, from both files" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{ .{ keys.plain, keys.public }, .{ keys.locked, keys.public }, .{ keys.gcm, keys.gcm_public } }) |pair| {
        const line = std.mem.trimEnd(u8, pair[1], "\n");
        const r: Recipient = try .parse(line);
        try testing.expectEqualStrings(line[0..Recipient.text_length], &r.toText());
        const same = try Identity.recipientOfFile(gpa, pair[0]);
        try testing.expectEqualSlices(u8, &r.ed25519, &same.ed25519);
        // The scalar belongs to the point.
        const id: Identity = try .fromFile(gpa, pair[0], password);
        try testing.expectEqualSlices(u8, &r.montgomery, &@import("wrap.zig").publicKey(&id.scalar));
    }
}

test "ssh-ed25519: encryption, also beside others" {
    const gpa = testing.allocator;
    const id: Identity = try .fromFile(gpa, keys.plain, null);
    const to = id.toRecipient();
    const x: age.x25519.Identity = try .generate(io_random);
    const xr = x.toRecipient();
    const text = try age.encryptAlloc(gpa, files.content, &.{ xr.recipient(), to.recipient() }, io_random, .{});
    defer gpa.free(text);
    try expectContent(text, id.identity());
    try expectContent(text, x.identity());
    const h: age.hybrid.Identity = try .generate(io_random);
    const hr = h.toRecipient();
    try testing.expectError(error.IncompatibleRecipients, age.encryptAlloc(gpa, "", &.{ hr.recipient(), to.recipient() }, io_random, .{}));
}

test "ssh-ed25519: public keys that are not" {
    const line = std.mem.trimEnd(u8, keys.public, "\n");
    const n = Recipient.text_length;
    for (0..n) |cut| try testing.expectError(error.MalformedKey, Recipient.parse(line[0..cut]));
    _ = try Recipient.parse(line[0..n]);
    var buf: [128]u8 = undefined;
    const Case = struct { usize, u8 };
    // In the type, in the lengths, and padding where a character has to be.
    for ([_]Case{ .{ 0, 'S' }, .{ 4, 'E' }, .{ 12, 'B' }, .{ 17, 'B' }, .{ 34, 'I' }, .{ n - 1, '=' }, .{ n - 1, ' ' }, .{ 40, '-' } }) |c| {
        @memcpy(buf[0..n], line[0..n]);
        buf[c[0]] = c[1];
        try testing.expectError(error.MalformedKey, Recipient.parse(buf[0..n]));
    }
    // Longer than a key is.
    for ([_][]const u8{ "A", "AAAA", "AA==", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }) |more| {
        const long = try std.mem.concat(testing.allocator, u8, &.{ line[0..n], more });
        defer testing.allocator.free(long);
        try testing.expectError(error.MalformedKey, Recipient.parse(long));
    }
    // Points of low order, and what is no point.
    const encoder = std.base64.standard.Encoder;
    for ([_]u8{ 0, 1, 2 }) |first| {
        var blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20".* ++ @as([32]u8, @splat(0));
        blob[19] = first;
        @memcpy(buf[0..12], "ssh-ed25519 ");
        const bad = buf[0 .. 12 + encoder.encode(buf[12..], &blob).len];
        try testing.expectError(error.MalformedKey, Recipient.parse(bad));
    }
}

test "ssh-ed25519: private key files that cannot be read" {
    const gpa = testing.allocator;
    try testing.expectError(error.PassphraseNeeded, Identity.fromFile(gpa, keys.locked, null));
    try testing.expectError(error.WrongPassphrase, Identity.fromFile(gpa, keys.locked, "Throwaway"));
    try testing.expectError(error.NotAKey, Identity.fromFile(gpa, keys.public, null));
    for (0..keys.plain.len) |n| if (Identity.fromFile(gpa, keys.plain[0..n], null)) |_| {
        // Without the line feed at the end it is whole.
        try testing.expectEqual(keys.plain.len - 1, n);
    } else |_| {};
}

test "ssh-ed25519: stanzas that are wrong, and those that are another's" {
    const gpa = testing.allocator;
    const id: Identity = try .fromFile(gpa, keys.plain, null);
    const to = id.toRecipient();
    const name = to.fingerprint();
    const share = "ABBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA";
    const good = age.Stanza{ .type = "ssh-ed25519", .args = &.{ &name, share }, .body = &@as([32]u8, @splat(1)) };
    var key: age.FileKey = undefined;
    const unwrap = struct {
        fn f(i: *const Identity, s: age.Stanza, out: *age.FileKey) !bool {
            return i.identity().unwrap(testing.allocator, &.{s}, out);
        }
    }.f;
    // The name fits, the body does not: with four bytes of a hash that is another key's.
    try testing.expect(!try unwrap(&id, good, &key));
    var s = good;
    s.body = "short";
    try testing.expect(!try unwrap(&id, s, &key));
    s = good;
    s.type = "ssh-ed25518";
    s.args = &.{};
    try testing.expect(!try unwrap(&id, s, &key));
    s = good;
    s.args = &.{ "AAAAAA", share };
    try testing.expect(!try unwrap(&id, s, &key));
    // The shape has to be right for others too.
    for ([_][]const []const u8{ &.{&name}, &.{ &name, share, "x" }, &.{ "AAAAAA", share[1..] }, &.{ &name, share[1..] ++ "=" }, &.{ &name, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" } }) |args| {
        s.args = args;
        try testing.expectError(error.InvalidStanza, unwrap(&id, s, &key));
    }
    try testing.expect(try to.named(&.{ .{ .type = "x", .args = &.{}, .body = "" }, good }));
    try testing.expect(!try to.named(&.{.{ .type = "ssh-ed25519", .args = &.{ "AAAAAA", share }, .body = "" }}));
}
