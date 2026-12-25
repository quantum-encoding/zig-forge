//! Limits, damage and failures: what the vectors do not have.

const std = @import("std");
const testing = std.testing;
const age = @import("root.zig");
const support = @import("testing.zig");
const guard = support.guard;

/// Base64 of 32 bytes, and of 16.
const sealed_body = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const a_salt = "AAAAAAAAAAAAAAAAAAAAAA";

const io_random = age.Entropy.fromIo(&testing.io);

const Key = struct {
    id: age.x25519.Identity,
    to: age.x25519.Recipient,

    fn make() !Key {
        const id: age.x25519.Identity = try .generate(io_random);
        return .{ .id = id, .to = id.toRecipient() };
    }
};

fn file(k: *const Key, plain: []const u8, options: age.Encryptor.Options) ![]u8 {
    return age.encryptAlloc(testing.allocator, plain, &.{k.to.recipient()}, io_random, options);
}

fn expectDecryptError(want: anyerror, text: []const u8, ids: []const age.Identity, options: age.Decryptor.Options) !void {
    if (age.decryptAlloc(testing.allocator, text, ids, options)) |plain| {
        testing.allocator.free(plain);
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(want, e);
}

/// A header with these stanzas and a MAC that is right for the key "YELLOW SUBMARINE".
fn withStanzas(stanzas: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try w.writer.writeAll(age.header.intro);
    try w.writer.writeAll(stanzas);
    try age.header.writeEnd(&w, "YELLOW SUBMARINE");
    return w.toOwnedSlice();
}

test "every cut and every flipped bit of a small file is noticed, and nothing is handed out" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |armored| {
        const whole = try file(&k, "content", .{ .armor = armored });
        defer gpa.free(whole);
        for (0..whole.len) |n| {
            // Armor may lack its last line feed.
            if (armored and n == whole.len - 1) continue;
            if (age.decryptAlloc(gpa, whole[0..n], &.{k.id.identity()}, .{})) |plain| {
                gpa.free(plain);
                return error.CutNotNoticed;
            } else |_| {}
        }
        for (0..whole.len * 8) |bit| {
            whole[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            defer whole[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            if (age.decryptAlloc(gpa, whole, &.{k.id.identity()}, .{})) |plain| {
                defer gpa.free(plain);
                // White space after the armor may be any.
                if (!armored or bit / 8 != whole.len - 1) return error.ChangeNotNoticed;
                try testing.expectEqualStrings("content", plain);
            } else |_| {}
        }
    }
}

test "damage in a later chunk hands out the chunks before it, and then the same error for good" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    const plain = try gpa.alloc(u8, 3 * 65536 + 5);
    defer gpa.free(plain);
    for (plain, 0..) |*b, i| b.* = @truncate(i *% 31 >> 3);
    const whole = try file(&k, plain, .{});
    defer gpa.free(whole);
    whole[whole.len - 50_000] ^= 1;
    var in: std.Io.Reader = .fixed(whole);
    var d: age.Decryptor = try .init(gpa, &in, &.{k.id.identity()}, .{});
    defer d.deinit();
    try testing.expectEqualSlices(u8, plain[0..65536], (try d.next()).?);
    try testing.expectEqualSlices(u8, plain[65536..][0..65536], (try d.next()).?);
    try testing.expectError(error.PayloadNotAuthentic, d.next());
    try testing.expectError(error.PayloadNotAuthentic, d.next());
}

test "chunks that change places, are left out or come twice" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    const plain = try gpa.alloc(u8, 4 * 65536);
    defer gpa.free(plain);
    @memset(plain, 'x');
    const whole = try file(&k, plain, .{});
    defer gpa.free(whole);
    const sealed = 65536 + 16;
    const start = whole.len - 4 * sealed;
    const orders = [_][]const u2{ &.{ 1, 0, 2, 3 }, &.{ 0, 2, 3 }, &.{ 0, 1, 1, 2, 3 }, &.{ 0, 1, 2 }, &.{3}, &.{ 0, 1, 2, 3, 3 } };
    for (orders) |order| {
        var other: std.ArrayList(u8) = .empty;
        defer other.deinit(gpa);
        try other.appendSlice(gpa, whole[0..start]);
        for (order) |i| try other.appendSlice(gpa, whole[start + @as(usize, i) * sealed ..][0..sealed]);
        try testing.expect(std.meta.isError(age.decryptAlloc(gpa, other.items, &.{k.id.identity()}, .{})));
    }
}

test "errors say what is wrong" {
    const k: Key = try .make();
    const ids = [_]age.Identity{k.id.identity()};
    try expectDecryptError(error.NotAnAgeFile, "", &ids, .{});
    try expectDecryptError(error.NotAnAgeFile, "\x7fELF and so on, without any line feed at all", &ids, .{});
    try expectDecryptError(error.NotAnAgeFile, "short", &ids, .{});
    try expectDecryptError(error.TruncatedHeader, "age-encryption.org/v1", &ids, .{});
    try expectDecryptError(error.UnsupportedVersion, "age-encryption.org/v2\n-> X\n\n", &ids, .{});
    try expectDecryptError(error.UnsupportedVersion, "age-encryption.org/v1234\n", &ids, .{});
    try expectDecryptError(error.MalformedHeader, "age-encryption.org/v1\n--- " ++ sealed_body ++ "\n", &ids, .{});
    const whole = try file(&k, "text", .{});
    defer testing.allocator.free(whole);
    try expectDecryptError(error.NoMatch, whole, &.{}, .{});
    const other: Key = try .make();
    try expectDecryptError(error.NoMatch, whole, &.{other.id.identity()}, .{});
    try expectDecryptError(error.MalformedArmor, whole, &ids, .{ .format = .armored });
}

test "characters of arguments, and what is no text at all" {
    const k: Key = try .make();
    const ids = [_]age.Identity{k.id.identity()};
    for ([_]struct { []const u8, anyerror }{
        .{ "-> other !~\n\n", error.NoMatch },               .{ "-> other \x7f\n\n", error.MalformedHeader },
        .{ "-> other \xc3\xa9\n\n", error.MalformedHeader }, .{ "-> other \x1f\n\n", error.MalformedHeader },
    }) |case| {
        const text = try withStanzas(case[0]);
        defer testing.allocator.free(text);
        try expectDecryptError(case[1], text, &ids, .{});
    }
    // Known by its first bytes, however long it is.
    const long = try testing.allocator.alloc(u8, 3 << 20);
    defer testing.allocator.free(long);
    @memset(long, 'A');
    try expectDecryptError(error.NotAnAgeFile, long, &ids, .{});
}

test "a body ends with a short line, which may be empty" {
    // The age specification, "Recipient stanza".
    for ([_]struct { usize, []const u8 }{
        .{ 0, "-> t\n\n" },
        .{ 3, "-> t\nAAAA\n" },
        .{ 48, "-> t\nAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n\n" },
        .{ 49, "-> t\nAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\nAA\n" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const zeros: [49]u8 = @splat(0);
        try age.header.writeStanza(&out.writer, &.{"t"}, zeros[0..case[0]]);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "header limits: bytes, stanzas, arguments" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    const ids = [_]age.Identity{k.id.identity()};
    var endless: support.Trickle = undefined;
    var buffer: [4096]u8 = undefined;
    const noise = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(noise);
    @memset(noise, 'A');
    @memcpy(noise[0..25], "age-encryption.org/v1\n-> ");
    endless = .init(noise, &buffer);
    try testing.expectError(error.HeaderTooLarge, age.Decryptor.init(gpa, &endless.interface, &ids, .{}));
    // It stopped at the limit.
    try testing.expect(endless.at <= (2 << 20) + buffer.len + 4099);

    for ([_]struct { usize, anyerror }{ .{ 1024, error.NoMatch }, .{ 1025, error.HeaderTooLarge } }) |case| {
        var stanzas: std.ArrayList(u8) = .empty;
        defer stanzas.deinit(gpa);
        for (0..case[0]) |_| try stanzas.appendSlice(gpa, "-> other\n\n");
        const text = try withStanzas(stanzas.items);
        defer gpa.free(text);
        try expectDecryptError(case[1], text, &ids, .{});
    }
    for ([_]struct { usize, anyerror }{ .{ 128, error.NoMatch }, .{ 129, error.HeaderTooLarge } }) |case| {
        var stanza: std.ArrayList(u8) = .empty;
        defer stanza.deinit(gpa);
        try stanza.appendSlice(gpa, "-> other");
        for (0..case[0]) |_| try stanza.appendSlice(gpa, " a");
        try stanza.appendSlice(gpa, "\n\n");
        const text = try withStanzas(stanza.items);
        defer gpa.free(text);
        try expectDecryptError(case[1], text, &ids, .{});
    }
}

test "white space around the armor is allowed up to its limit" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    const armored = try file(&k, "text", .{ .armor = true });
    defer gpa.free(armored);
    for ([_]struct { usize, usize, bool }{ .{ 1024, 0, true }, .{ 1025, 0, false }, .{ 0, 1024, true }, .{ 0, 1025, false } }) |case| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendNTimes(gpa, '\n', case[0]);
        try text.appendSlice(gpa, armored);
        try text.appendNTimes(gpa, ' ', case[1]);
        if (case[2]) {
            const plain = try age.decryptAlloc(gpa, text.items, &.{k.id.identity()}, .{});
            defer gpa.free(plain);
            try testing.expectEqualStrings("text", plain);
        } else try expectDecryptError(error.MalformedArmor, text.items, &.{k.id.identity()}, .{});
    }
}

test "white space on the armor's own first line is not around it" {
    const k: Key = try .make();
    const gpa = testing.allocator;
    const armored = try file(&k, "text", .{ .armor = true });
    defer gpa.free(armored);
    for ([_][]const u8{ " ", "\n ", "\t", "x\n" }) |before| {
        const text = try std.mem.concat(gpa, u8, &.{ before, armored });
        defer gpa.free(text);
        try expectDecryptError(error.MalformedArmor, text, &.{k.id.identity()}, .{ .format = .armored });
    }
}

test "scrypt: the work limit holds before any work, and a wrong passphrase is no match" {
    const gpa = testing.allocator;
    const to: age.scrypt.Recipient = .{ .passphrase = "right", .work_factor = 11 };
    const whole = try age.encryptAlloc(gpa, "text", &.{to.recipient()}, io_random, .{});
    defer gpa.free(whole);
    const right: age.scrypt.Identity = .{ .passphrase = "right", .max_work_factor = 11 };
    const plain = try age.decryptAlloc(gpa, whole, &.{right.identity()}, .{});
    defer gpa.free(plain);
    try testing.expectEqualStrings("text", plain);
    const lazy: age.scrypt.Identity = .{ .passphrase = "right", .max_work_factor = 10 };
    try expectDecryptError(error.WorkFactorTooHigh, whole, &.{lazy.identity()}, .{});
    const wrong: age.scrypt.Identity = .{ .passphrase = "wrong" };
    try expectDecryptError(error.NoMatch, whole, &.{wrong.identity()}, .{});
    // No limit goes over 30, and a body that cannot be right costs no work.
    const generous: age.scrypt.Identity = .{ .passphrase = "right", .max_work_factor = 63 };
    const salt = "-> scrypt " ++ a_salt;
    for ([_]struct { []const u8, anyerror }{
        .{ salt ++ " 31\n" ++ sealed_body ++ "\n", error.WorkFactorTooHigh },
        .{ salt ++ " 64\n" ++ sealed_body ++ "\n", error.WorkFactorTooHigh },
        .{ salt ++ " 99999999999999999999\n" ++ sealed_body ++ "\n", error.WorkFactorTooHigh },
        .{ salt ++ " 30\nAAAA\n", error.InvalidStanza },
        .{ salt ++ " 1_0\n" ++ sealed_body ++ "\n", error.InvalidStanza },
    }) |case| {
        const text = try withStanzas(case[0]);
        defer gpa.free(text);
        try expectDecryptError(case[1], text, &.{generous.identity()}, .{});
    }
}

test "a scrypt stanza beside others is refused whoever decrypts" {
    const gpa = testing.allocator;
    const k: Key = try .make();
    var stanzas: std.Io.Writer.Allocating = .init(gpa);
    defer stanzas.deinit();
    const r = k.to.recipient();
    try r.wrapFn(r.context, gpa, io_random, "YELLOW SUBMARINE", &stanzas.writer);
    try stanzas.writer.writeAll("-> scrypt " ++ a_salt ++ " 10\n" ++ sealed_body ++ "\n");
    const text = try withStanzas(stanzas.written());
    defer gpa.free(text);
    try expectDecryptError(error.InvalidStanza, text, &.{k.id.identity()}, .{});
}

test "recipients that cannot share a file, and none" {
    const gpa = testing.allocator;
    const k: Key = try .make();
    const h: age.hybrid.Identity = try .generate(io_random);
    const hr = h.toRecipient();
    const s: age.scrypt.Recipient = .{ .passphrase = "p", .work_factor = 1 };
    const x = k.to.recipient();
    const incompatible = [_][]const age.Recipient{
        &.{ x, hr.recipient() }, &.{ hr.recipient(), x },            &.{ x, s.recipient() },
        &.{ s.recipient(), x },  &.{ s.recipient(), s.recipient() }, &.{ hr.recipient(), s.recipient() },
    };
    for (incompatible) |rs| try testing.expectError(error.IncompatibleRecipients, age.encryptAlloc(gpa, "", rs, io_random, .{}));
    try testing.expectError(error.NoRecipients, age.encryptAlloc(gpa, "", &.{}, io_random, .{}));

    const both = try age.encryptAlloc(gpa, "text", &.{ hr.recipient(), hr.recipient() }, io_random, .{});
    defer gpa.free(both);
    const plain = try age.decryptAlloc(gpa, both, &.{ k.id.identity(), h.identity() }, .{});
    defer gpa.free(plain);
    try testing.expectEqualStrings("text", plain);
}

test "keys that are not keys" {
    const k: Key = try .make();
    const id = k.id.toText();
    const to = k.to.toText();
    try testing.expectError(error.MalformedKey, age.x25519.Identity.parse(&to));
    try testing.expectError(error.MalformedKey, age.x25519.Recipient.parse(&id));
    try testing.expectError(error.MalformedKey, age.hybrid.Identity.parse(&id));
    try testing.expectError(error.MalformedKey, age.hybrid.Recipient.parse(&to));
    var lower: [id.len]u8 = undefined;
    try testing.expectError(error.MalformedKey, age.x25519.Identity.parse(std.ascii.lowerString(&lower, &id)));
    var buf: [128]u8 = undefined;
    for ([_]usize{ 0, 31 }) |n| {
        try testing.expectError(error.MalformedKey, age.x25519.Recipient.parse(age.bech32.encode(&buf, "age", k.to.public[0..n])));
    }
    // A point of low order: nothing can be encrypted to it.
    const zero: age.x25519.Recipient = try .parse(age.bech32.encode(&buf, "age", &@as([32]u8, @splat(0))));
    try testing.expectError(error.InvalidRecipient, age.encryptAlloc(testing.allocator, "", &.{zero.recipient()}, io_random, .{}));
    // Coefficients over ML-KEM's modulus.
    var big: [age.hybrid.Recipient.text_length]u8 = undefined;
    const h: age.hybrid.Identity = try .generate(io_random);
    try testing.expectError(error.MalformedKey, age.hybrid.Recipient.parse(age.bech32.encode(&big, "age1pr", &h.public)));
    try testing.expectError(error.MalformedKey, age.hybrid.Recipient.parse(age.bech32.encode(&big, "age1pq", h.public[0 .. h.public.len - 1])));
    const all_ones: [age.hybrid.public_length]u8 = @splat(0xff);
    try testing.expectError(error.MalformedKey, age.hybrid.Recipient.parse(age.bech32.encode(&big, "age1pq", &all_ones)));
    try testing.expectError(error.InvalidRecipient, age.encryptAlloc(testing.allocator, "", &.{(age.scrypt.Recipient{ .passphrase = "" }).recipient()}, io_random, .{}));
}

test "failing readers, writers and randomness" {
    const gpa = testing.allocator;
    const k: Key = try .make();
    const plain: [70_000]u8 = @splat('p');
    const whole = try file(&k, &plain, .{});
    defer gpa.free(whole);
    for ([_]usize{ 0, 10, 100, 200, 60_000, whole.len }) |at| {
        var buffer: [64]u8 = undefined;
        var in: support.Trickle = .init(whole, &buffer);
        in.fail_at = at;
        var d = age.Decryptor.init(gpa, &in.interface, &.{k.id.identity()}, .{}) catch |e| {
            try testing.expectEqual(error.ReadFailed, e);
            continue;
        };
        defer d.deinit();
        // Never taken for the end of the file.
        while (d.next()) |piece| {
            if (piece == null) return error.FailureNotReported;
        } else |e| try testing.expectEqual(error.ReadFailed, e);
    }
    var small: [100_000]u8 = undefined;
    for ([_]usize{ 0, 50, 300, 66_000 }) |room| {
        var out: std.Io.Writer = .fixed(small[0..room]);
        var e = age.Encryptor.init(gpa, &out, &.{k.to.recipient()}, io_random, .{}) catch |err| {
            try testing.expectEqual(error.WriteFailed, err);
            continue;
        };
        defer e.deinit();
        const written = e.write(&plain);
        try testing.expectError(error.WriteFailed, e.finish());
        if (std.meta.isError(written)) try testing.expectError(error.WriteFailed, e.finish());
    }
    const Dry = struct {
        fn fill(_: ?*const anyopaque, _: []u8) age.Entropy.Error!void {
            return error.EntropyUnavailable;
        }
    };
    try testing.expectError(error.EntropyUnavailable, age.encryptAlloc(gpa, "", &.{k.to.recipient()}, .{ .fillFn = Dry.fill }, .{}));
}

test "after a failed write nothing follows, even if the writer works again" {
    const Flaky = struct {
        calls: usize = 0,
        interface: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const f: *@This() = @fieldParentPtr("interface", w);
            f.calls += 1;
            // The header and the nonce, and then the first chunk.
            if (f.calls == 3) return error.WriteFailed;
            var n: usize = 0;
            for (data) |d| n += d.len;
            return n + (splat - 1) * data[data.len - 1].len;
        }
    };
    const k: Key = try .make();
    var out: Flaky = .{};
    var e: age.Encryptor = try .init(testing.allocator, &out.interface, &.{k.to.recipient()}, io_random, .{});
    defer e.deinit();
    const plain: [70_000]u8 = @splat('p');
    try testing.expectError(error.WriteFailed, e.write(&plain));
    try testing.expectError(error.WriteFailed, e.write("more"));
    try testing.expectError(error.WriteFailed, e.finish());
    try testing.expectEqual(@as(usize, 3), out.calls);
}

test "nothing can be written after the end" {
    const k: Key = try .make();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var e: age.Encryptor = try .init(testing.allocator, &out.writer, &.{k.to.recipient()}, io_random, .{});
    defer e.deinit();
    try e.write("text");
    try e.finish();
    const n = out.written().len;
    try testing.expectError(error.WriteFailed, e.write("more"));
    try testing.expectError(error.WriteFailed, e.finish());
    try testing.expectEqual(n, out.written().len);
}

test "as many recipients as readers take, and no more" {
    const gpa = testing.allocator;
    const k: Key = try .make();
    const all: [1025]age.Recipient = @splat(k.to.recipient());
    const whole = try age.encryptAlloc(gpa, "text", all[0..1024], io_random, .{});
    defer gpa.free(whole);
    const plain = try age.decryptAlloc(gpa, whole, &.{k.id.identity()}, .{});
    defer gpa.free(plain);
    try testing.expectError(error.TooManyRecipients, age.encryptAlloc(gpa, "text", &all, io_random, .{}));
    // A thousand post-quantum stanzas have too many bytes.
    const h: age.hybrid.Identity = try .generate(io_random);
    const hr = h.toRecipient();
    const Big = struct {
        fn wrap(_: *const anyopaque, _: std.mem.Allocator, _: age.Entropy, _: *const age.FileKey, w: *std.Io.Writer) age.WrapError!void {
            try age.header.writeStanza(w, &.{"big"}, &@as([3000]u8, @splat(1)));
        }
    };
    const big: [600]age.Recipient = @splat(.{ .context = &hr, .mixing = .post_quantum, .wrapFn = Big.wrap });
    try testing.expectError(error.TooManyRecipients, age.encryptAlloc(gpa, "text", &big, io_random, .{}));
}

test "running out of memory anywhere" {
    const k: Key = try .make();
    const Run = struct {
        fn both(gpa: std.mem.Allocator, key: *const Key) !void {
            const s: age.scrypt.Recipient = .{ .passphrase = "p", .work_factor = 1 };
            const sid: age.scrypt.Identity = .{ .passphrase = "p" };
            for ([_]age.Recipient{ key.to.recipient(), s.recipient() }) |r| {
                const whole = try age.encryptAlloc(gpa, "some content", &.{r}, io_random, .{ .armor = true });
                defer gpa.free(whole);
                const plain = try age.decryptAlloc(gpa, whole, &.{ key.id.identity(), sid.identity() }, .{});
                gpa.free(plain);
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.both, .{&k});
}

/// Fills the stack below with a pattern, so that what is found there later is new.
noinline fn paint() void {
    var below: [512 << 10]u8 = undefined;
    @memset(@as([]volatile u8, &below), 0xa5);
}

/// How far down the bytes are, if they are there.
noinline fn findBelow(needle: []const u8) ?usize {
    // With safety checks, `undefined` would overwrite what is to be found.
    @setRuntimeSafety(false);
    var below: [512 << 10]u8 = undefined;
    const p: [*]volatile u8 = &below;
    var i: usize = 0;
    outer: while (i + needle.len <= below.len) : (i += 1) {
        for (needle, 0..) |b, j| if (p[i + j] != b) continue :outer;
        return below.len - i;
    }
    return null;
}

/// What a run keeps for the search; not on the stack.
const Traces = struct {
    var file_key: [16]u8 = undefined;
    var payload_key: [32]u8 = undefined;
};

noinline fn leave(pattern: []const u8) void {
    var frame: [age.secret.burn_depth / 2]u8 = undefined;
    const p: [*]volatile u8 = &frame;
    for (0..frame.len) |i| p[i] = pattern[i % pattern.len];
}

test "burnStack erases what a function left" {
    Traces.payload_key = "a pattern that nothing else has..".*[0..32].*;
    paint();
    leave(&Traces.payload_key);
    // Otherwise the search would prove nothing.
    try testing.expect(findBelow(&Traces.payload_key) != null);
    leave(&Traces.payload_key);
    age.secret.burnStack();
    try testing.expectEqual(null, findBelow(&Traces.payload_key));
}

test "keys are gone from the stack when decryption begins and from memory when it ends" {
    // The file keys of the vectors are known, so they can be looked for.
    const gpa = testing.allocator;
    @memcpy(&Traces.file_key, "YELLOW SUBMARINE");
    for ([_][]const u8{ "x25519", "hybrid", "scrypt" }) |name| {
        errdefer std.debug.print("vector {s}\n", .{name});
        const text = for (@import("vectors").all) |v| {
            if (std.mem.eql(u8, v[0], name)) break v[1];
        } else unreachable;
        var v: support.Vector = try .parse(gpa, text);
        defer v.deinit(gpa);
        var ids: support.Identities = .{};
        defer ids.deinit(gpa);
        for (v.identities.items) |t| try ids.add(gpa, t);
        for (v.passphrases.items) |t| try ids.addPassphrase(gpa, t);
        const d = try gpa.create(age.Decryptor);
        defer gpa.destroy(d);
        paint();
        try begin(d, v.file, ids.list.items);
        Traces.payload_key = d.buffers.key;
        try testing.expectEqual(null, findBelow(&Traces.file_key));
        try testing.expectEqual(null, findBelow(&Traces.payload_key));
        paint();
        try readAll(d);
        try testing.expectEqual(null, findBelow(&Traces.payload_key));
        try testing.expect(std.mem.allEqual(u8, &d.buffers.key, 0));
        d.deinit();
    }
}

test "keys are gone from the stack after encryption" {
    const Held = struct {
        var random: support.TestkitRandom = undefined;
        var out: std.Io.Writer.Discarding = undefined;
        var recipient: age.Recipient = undefined;
        /// Two chunks, so that the first is sealed by `write`.
        const text: [70_000]u8 = @splat('p');

        noinline fn seal(finish: bool) !void {
            var e: age.Encryptor = try .init(testing.allocator, &out.writer, &.{recipient}, random.entropy(), .{});
            defer e.deinit();
            try e.write(&text);
            @memcpy(&Traces.payload_key, &e.secrets.key);
            if (finish) try e.finish();
        }
    };
    const x: Key = try .make();
    const h: age.hybrid.Identity = try .generate(io_random);
    const hr = h.toRecipient();
    const s: age.scrypt.Recipient = .{ .passphrase = "p", .work_factor = 1 };
    @memcpy(&Traces.file_key, "YELLOW SUBMARINE");
    for ([_]age.Recipient{ x.to.recipient(), hr.recipient(), s.recipient() }) |r| {
        Held.random = .{ .file_key = Traces.file_key };
        Held.out = .init(&.{});
        Held.recipient = r;
        for ([_]bool{ true, false }) |finish| {
            paint();
            try Held.seal(finish);
            try testing.expectEqual(null, findBelow(&Traces.file_key));
            try testing.expectEqual(null, findBelow(&Traces.payload_key));
        }
    }
}

test "keys are gone from the stack after finish, also when it fails" {
    const Held = struct {
        var e: age.Encryptor = undefined;
        var failed: bool = undefined;

        noinline fn finish() void {
            failed = if (e.finish()) false else |_| true;
        }
    };
    const k: Key = try .make();
    for ([_]bool{ false, true }) |fails| {
        var buf: [1000]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        Held.e = try .init(testing.allocator, &out, &.{k.to.recipient()}, io_random, .{});
        defer Held.e.deinit();
        try Held.e.write("some text");
        @memcpy(&Traces.payload_key, &Held.e.secrets.key);
        if (fails) out.buffer = buf[0..out.end];
        paint();
        Held.finish();
        // Before `deinit`, which erases too.
        try testing.expectEqual(null, findBelow(&Traces.payload_key));
        try testing.expectEqual(fails, Held.failed);
    }
}

noinline fn begin(d: *age.Decryptor, text: []const u8, ids: []const age.Identity) !void {
    const Held = struct {
        var in: std.Io.Reader = undefined;
    };
    Held.in = .fixed(text);
    d.* = try .init(testing.allocator, &Held.in, ids, .{});
}

noinline fn readAll(d: *age.Decryptor) !void {
    while (try d.next()) |_| {}
}
