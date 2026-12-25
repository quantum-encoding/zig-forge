//! C2SP's CCTV vectors for age, in both directions, and the examples of the specifications.

const std = @import("std");
const testing = std.testing;
const age = @import("root.zig");
const support = @import("testing.zig");
const Vector = support.Vector;

const vectors = @import("vectors").all;

/// What a decryption came to, in the vectors' words, and everything that was handed out.
const Outcome = struct {
    expect: Vector.Expect,
    content: std.ArrayList(u8),
};

fn decrypt(gpa: std.mem.Allocator, v: *const Vector, reader: *std.Io.Reader, content: *std.ArrayList(u8)) !Vector.Expect {
    var ids: support.Identities = .{};
    defer ids.deinit(testing.allocator);
    for (v.identities.items) |text| try ids.add(testing.allocator, text);
    for (v.passphrases.items) |text| try ids.addPassphrase(testing.allocator, text);
    // Without this an armor that starts wrong would be taken for a binary file.
    const format: age.armor.Source.Format = if (v.armored) .armored else .binary;
    var d = age.Decryptor.init(gpa, reader, ids.list.items, .{ .format = format }) catch |e| return switch (e) {
        error.OutOfMemory, error.ReadFailed, error.IdentityFailed => e,
        error.NoMatch => .@"no match",
        error.HeaderNotAuthentic => .@"HMAC failure",
        error.MalformedArmor => .@"armor failure",
        else => .@"header failure",
    };
    defer d.deinit();
    while (d.next() catch |e| return switch (e) {
        error.ReadFailed => e,
        error.MalformedArmor => .@"armor failure",
        else => .@"payload failure",
    }) |piece| try content.appendSlice(testing.allocator, piece);
    try testing.expectEqual(null, try d.next());
    return .success;
}

fn expectVector(gpa: std.mem.Allocator, v: *const Vector, reader: *std.Io.Reader) !void {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    try testing.expectEqual(v.expect, try decrypt(gpa, v, reader, &content));
    if (v.payload) |want| {
        var have: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content.items, &have, .{});
        try testing.expectEqualSlices(u8, &want, &have);
    } else try testing.expectEqual(@as(usize, 0), content.items.len);
}

test "CCTV: every vector ends as it should and hands out what it should" {
    var counts: std.EnumArray(Vector.Expect, usize) = .initFill(0);
    for (vectors) |named| {
        errdefer std.debug.print("vector {s}\n", .{named[0]});
        var v: Vector = try .parse(testing.allocator, named[1]);
        defer v.deinit(testing.allocator);
        var reader: std.Io.Reader = .fixed(v.file);
        try expectVector(testing.allocator, &v, &reader);
        counts.getPtr(v.expect).* += 1;
    }
    try testing.expectEqual(@as(usize, 147), vectors.len);
    try testing.expectEqual(@as(usize, 26), counts.get(.success));
    try testing.expectEqual(@as(usize, 13), counts.get(.@"no match"));
    try testing.expectEqual(@as(usize, 1), counts.get(.@"HMAC failure"));
    try testing.expectEqual(@as(usize, 62), counts.get(.@"header failure"));
    try testing.expectEqual(@as(usize, 26), counts.get(.@"armor failure"));
    try testing.expectEqual(@as(usize, 19), counts.get(.@"payload failure"));
}

test "CCTV: the same from memory next to pages that cannot be read, a few bytes at a time" {
    if (!support.guard.supported) return error.SkipZigTest;
    inline for (.{ .end, .start }, .{ 1, 7 }) |place, size| {
        const gpa = support.guard.Place.allocator(place);
        const buffer = try gpa.alloc(u8, size);
        defer gpa.free(buffer);
        for (vectors) |named| {
            errdefer std.debug.print("vector {s}\n", .{named[0]});
            var v: Vector = try .parse(testing.allocator, named[1]);
            defer v.deinit(testing.allocator);
            const file = try gpa.dupe(u8, v.file);
            defer gpa.free(file);
            var trickle: support.Trickle = .init(file, buffer);
            try expectVector(gpa, &v, &trickle.interface);
        }
    }
}

test "CCTV: detecting the armor changes nothing for files that are well formed" {
    for (vectors) |named| {
        var v: Vector = try .parse(testing.allocator, named[1]);
        defer v.deinit(testing.allocator);
        if (v.expect != .success) continue;
        var ids: support.Identities = .{};
        defer ids.deinit(testing.allocator);
        for (v.identities.items) |text| try ids.add(testing.allocator, text);
        for (v.passphrases.items) |text| try ids.addPassphrase(testing.allocator, text);
        const plain = try age.decryptAlloc(testing.allocator, v.file, ids.list.items, .{});
        defer testing.allocator.free(plain);
        var have: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(plain, &have, .{});
        try testing.expectEqualSlices(u8, &v.payload.?, &have);
    }
}

/// The recipients of vectors that an encoder can make, in order. The testkit makes one key for
/// a recipient that has no identity in the file.
const Maker = enum { x25519, hybrid, scrypt };

// The vectors come from a program that takes its randomness from ChaCha20 with a fixed key
// (CCTV, age/internal/testkit), so an encoder with the same randomness has to write the same
// bytes. That is a test of encryption that nothing of ours has a part in.
test "CCTV: encryption writes the vectors, byte for byte" {
    const cases = [_]struct { []const u8, Maker }{
        .{ "x25519", .x25519 },                 .{ "hybrid", .hybrid },
        .{ "scrypt", .scrypt },                 .{ "stream_empty_payload", .x25519 },
        .{ "stream_last_chunk_full", .x25519 }, .{ "stream_last_chunk_full_second", .x25519 },
        .{ "stream_two_chunks", .x25519 },      .{ "stream_three_chunks", .x25519 },
        .{ "stream_257_chunks", .x25519 },      .{ "stream_257_chunks_full", .x25519 },
        .{ "stream_258_chunks", .x25519 },      .{ "armor_x25519", .x25519 },
        .{ "armor_hybrid", .hybrid },           .{ "armor_scrypt", .scrypt },
        .{ "armor_full_last_line", .x25519 },
    };
    for (cases) |case| {
        errdefer std.debug.print("vector {s}\n", .{case[0]});
        const text = for (vectors) |named| {
            if (std.mem.eql(u8, named[0], case[0])) break named[1];
        } else return error.NoSuchVector;
        var v: Vector = try .parse(testing.allocator, text);
        defer v.deinit(testing.allocator);

        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(testing.allocator);
        var reader: std.Io.Reader = .fixed(v.file);
        try testing.expectEqual(.success, try decrypt(testing.allocator, &v, &reader, &plain));

        var x: age.x25519.Recipient = undefined;
        var h: age.hybrid.Recipient = undefined;
        var s: age.scrypt.Recipient = undefined;
        const recipient = switch (case[1]) {
            .x25519 => blk: {
                x = (try age.x25519.Identity.parse(v.identities.items[0])).toRecipient();
                break :blk x.recipient();
            },
            .hybrid => blk: {
                h = (try age.hybrid.Identity.parse(v.identities.items[0])).toRecipient();
                break :blk h.recipient();
            },
            .scrypt => blk: {
                s = .{ .passphrase = v.passphrases.items[0], .work_factor = 10 };
                break :blk s.recipient();
            },
        };
        // Whatever the pieces the content comes in.
        for ([_]usize{ 1 << 30, 65536, 65537, 48, 5000 }) |step| {
            var random: support.TestkitRandom = .{ .file_key = v.file_key.? };
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var e: age.Encryptor = try .init(testing.allocator, &out.writer, &.{recipient}, random.entropy(), .{ .armor = v.armored });
            defer e.deinit();
            var rest = plain.items;
            while (rest.len > 0) {
                const n = @min(rest.len, step);
                try e.write(rest[0..n]);
                rest = rest[n..];
            }
            try e.finish();
            try testing.expectEqualSlices(u8, v.file, out.written());
        }
    }
}

test "the age specification's example keys" {
    const id: age.x25519.Identity = try .parse("AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX");
    try testing.expectEqualStrings("age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwj", &id.toRecipient().toText());
    try testing.expectEqualStrings("AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX", &id.toText());

    var lines = std.mem.tokenizeScalar(u8, @embedFile("spec-hybrid-key"), '\n');
    const secret_text = lines.next().?;
    const public_text = lines.next().?;
    const hybrid: age.hybrid.Identity = try .parse(secret_text);
    try testing.expectEqualStrings(secret_text, &hybrid.toText());
    try testing.expectEqualStrings(public_text, &hybrid.toRecipient().toText());
    try testing.expectEqualSlices(u8, &hybrid.public, &(try age.hybrid.Recipient.parse(public_text)).public);
}

test "HPKE: the published vector for MLKEM768-X25519" {
    const Json = struct {
        info: []const u8,
        ikmE: []const u8,
        ikmR: []const u8,
        skRm: []const u8,
        pkRm: []const u8,
        enc: []const u8,
        shared_secret: []const u8,
        key: []const u8,
        base_nonce: []const u8,
        first_encryption: struct { aad: []const u8, ct: []const u8, nonce: []const u8, pt: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(Json, testing.allocator, @embedFile("hpke-pq"), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value;
    const id: age.hybrid.Identity = .fromSeed(&try hex(32, v.skRm));
    try testing.expectEqualSlices(u8, &try hex(age.hybrid.public_length, v.pkRm), &id.public);
    const random = try hex(64, v.ikmE);
    const e = try age.hybrid.encapsulate(&id.public, random[32..64], random[0..32]);
    try testing.expectEqualSlices(u8, &try hex(age.hybrid.enc_length, v.enc), &e.enc);
    try testing.expectEqualSlices(u8, &try hex(32, v.shared_secret), &e.shared);
    try testing.expectEqualSlices(u8, &e.shared, &try id.decapsulate(&e.enc));
    var buf: [64]u8 = undefined;
    const k = age.hybrid.schedule(&e.shared, try std.fmt.hexToBytes(&buf, v.info));
    try testing.expectEqualSlices(u8, &try hex(32, v.key), &k.key);
    try testing.expectEqualSlices(u8, &try hex(12, v.base_nonce), &k.nonce);
}

fn hex(comptime n: usize, text: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    if ((try std.fmt.hexToBytes(&out, text)).len != n) return error.WrongLength;
    return out;
}
