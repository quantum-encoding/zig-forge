//! Bech32 as BIP 173 has it, without its limit of 90 characters: age's keys are longer.

const std = @import("std");

const alphabet = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
const checksum_length = 6;

const values = blk: {
    var t: [256]u8 = @splat(0xff);
    for (alphabet, 0..) |c, i| {
        t[c] = i;
        t[std.ascii.toUpper(c)] = i;
    }
    break :blk t;
};

pub const Error = error{
    /// Not Bech32, or a wrong checksum.
    MalformedBech32,
    NoSpaceLeft,
};

pub const Decoded = struct {
    /// Part of the text, in its own case.
    hrp: []const u8,
    data: []u8,
};

const Checksum = struct {
    state: u32 = 1,

    fn add(c: *Checksum, v: u8) void {
        const top = c.state >> 25;
        c.state = (c.state & 0x1ffffff) << 5 ^ v;
        for ([_]u32{ 0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3 }, 0..) |g, i| {
            if (top >> @intCast(i) & 1 != 0) c.state ^= g;
        }
    }

    fn addPrefix(c: *Checksum, hrp: []const u8) void {
        for (hrp) |ch| c.add(std.ascii.toLower(ch) >> 5);
        c.add(0);
        for (hrp) |ch| c.add(std.ascii.toLower(ch) & 31);
    }
};

/// Where the prefix ends, if the text is Bech32 with a right checksum. What the data
/// characters mean is up to the caller.
pub fn check(text: []const u8) Error!usize {
    var lower = false;
    var upper = false;
    for (text) |c| {
        if (c < 33 or c > 126) return error.MalformedBech32;
        lower = lower or std.ascii.isLower(c);
        upper = upper or std.ascii.isUpper(c);
    }
    if (lower and upper) return error.MalformedBech32;
    const separator = std.mem.lastIndexOfScalar(u8, text, '1') orelse return error.MalformedBech32;
    if (separator == 0 or text.len - separator - 1 < checksum_length) return error.MalformedBech32;
    var sum: Checksum = .{};
    sum.addPrefix(text[0..separator]);
    for (text[separator + 1 ..]) |c| {
        if (values[c] == 0xff) return error.MalformedBech32;
        sum.add(values[c]);
    }
    if (sum.state != 1) return error.MalformedBech32;
    return separator;
}

/// The data goes to `out`, which the caller wipes if it is secret.
pub fn decode(out: []u8, text: []const u8) Error!Decoded {
    const separator = try check(text);
    var n: usize = 0;
    var acc: u32 = 0;
    var bits: u5 = 0;
    for (text[separator + 1 .. text.len - checksum_length]) |c| {
        acc = (acc << 5 | values[c]) & 0xfff;
        bits += 5;
        if (bits >= 8) {
            bits -= 8;
            if (n == out.len) return error.NoSpaceLeft;
            out[n] = @truncate(acc >> bits);
            n += 1;
        }
    }
    if (bits >= 5 or acc & (@as(u32, 1) << bits) - 1 != 0) return error.MalformedBech32;
    return .{ .hrp = text[0..separator], .data = out[0..n] };
}

pub fn encodedLength(hrp_length: usize, data_length: usize) usize {
    return hrp_length + 1 + (data_length * 8 + 4) / 5 + checksum_length;
}

/// Lower case. `out` holds encodedLength() characters.
pub fn encode(out: []u8, hrp: []const u8, data: []const u8) []u8 {
    std.debug.assert(out.len >= encodedLength(hrp.len, data.len));
    var sum: Checksum = .{};
    sum.addPrefix(hrp);
    for (hrp, 0..) |c, i| out[i] = std.ascii.toLower(c);
    out[hrp.len] = '1';
    var n = hrp.len + 1;
    var acc: u32 = 0;
    var bits: u5 = 0;
    for (data) |b| {
        acc = (acc << 8 | b) & 0xfff;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            put(out, &n, &sum, @truncate(acc >> bits));
        }
    }
    if (bits > 0) put(out, &n, &sum, @truncate(acc << (5 - bits)));
    finish(out, &n, &sum);
    return out[0..n];
}

fn finish(out: []u8, n: *usize, sum: *Checksum) void {
    for (0..checksum_length) |_| sum.add(0);
    const s = sum.state ^ 1;
    for (0..checksum_length) |i| out[n.* + i] = alphabet[s >> @intCast(5 * (checksum_length - 1 - i)) & 31];
    n.* += checksum_length;
}

fn put(out: []u8, n: *usize, sum: *Checksum, v: u5) void {
    sum.add(v);
    out[n.*] = alphabet[v];
    n.* += 1;
}

const testing = std.testing;

// https://github.com/bitcoin/bips/blob/master/bip-0173.mediawiki, "Test vectors".
test "BIP 173: valid strings" {
    for ([_][]const u8{
        "A12UEL5L",
        "a12uel5l",
        "an83characterlonghumanreadablepartthatcontainsthenumber1andtheexcludedcharactersbio1tt5tgs",
        "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw",
        "11qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqc8247j",
        "split1checkupstagehandshakeupstreamerranterredcaperred2y9e3w",
        "?1ezyfcl",
    }) |text| {
        _ = try check(text);
        var damaged: [128]u8 = undefined;
        for (0..text.len) |i| {
            @memcpy(damaged[0..text.len], text);
            damaged[i] ^= 1;
            try testing.expectError(error.MalformedBech32, check(damaged[0..text.len]));
        }
    }
}

test "BIP 173: invalid strings" {
    // The one that is only too long for BIP 173 is not among them.
    for ([_][]const u8{
        "\x201nwldj5",
        "\x7f1axkwrx",
        "\x801eym55h",
        "pzry9x0s0muk",
        "1pzry9x0s0muk",
        "x1b4n0q5v",
        "li1dgmt3",
        "de1lg7wt\xff",
        "A1G7SGD8",
        "10a06t8",
        "1qzzfhee",
        "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sL5k7",
        "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5",
        "",
        "1",
    }) |text| try testing.expectError(error.MalformedBech32, check(text));
}

// In an address the first character is a version, so the rest is what decode() reads. The
// checksums of these cover the version too, so conversion is tested on re-encoded text.
test "BIP 173: conversion between groups of five and eight bits" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4", "751e76e8199196d454941c45d1b3a323f1433bd6" },
        .{ "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7", "1863143c14c5166804bd19203356da136c985678cd4d27a1b8c6329604903262" },
        .{ "bc1pw508d6qejxtdg4y5r3zarvary0c5xw7kw508d6qejxtdg4y5r3zarvary0c5xw7k7grplx", "751e76e8199196d454941c45d1b3a323f1433bd6751e76e8199196d454941c45d1b3a323f1433bd6" },
        .{ "BC1SW50QA3JX3S", "751e" },
        .{ "bc1zw508d6qejxtdg4y5r3zarvaryvg6kdaj", "751e76e8199196d454941c45d1b3a323" },
        .{ "tb1qqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesrxh6hy", "000000c4a5cad46221b2a187905e5266362b99d5e91c6ce24d165dab93e86433" },
    };
    for (cases) |case| {
        const separator = try check(case[0]);
        var want: [64]u8 = undefined;
        const program = try std.fmt.hexToBytes(&want, case[1]);
        var out: [128]u8 = undefined;
        const text = encode(&out, "x", program);
        try testing.expectEqualStrings("x1", text[0..2]);
        const groups = case[0][separator + 2 .. case[0].len - checksum_length];
        try testing.expect(std.ascii.eqlIgnoreCase(groups, text[2 .. text.len - checksum_length]));
        var back: [64]u8 = undefined;
        try testing.expectEqualSlices(u8, program, (try decode(&back, text)).data);
        try testing.expectError(error.NoSpaceLeft, decode(back[0 .. program.len - 1], text));
    }
}

test "bits left over must be fewer than five, and zero" {
    // BIP 173's invalid addresses for this, without the version, which is no part of the bytes,
    // and so with another checksum.
    for ([_][]const u8{
        "bc1zw508d6qejxtdg4y5r3zarvaryvqyzf3du",
        "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3pjxtptv",
    }) |address| {
        const groups = address[try check(address) + 2 .. address.len - checksum_length];
        var text: [96]u8 = undefined;
        var n: usize = 2;
        text[0..2].* = "x1".*;
        var sum: Checksum = .{};
        sum.addPrefix("x");
        for (groups) |c| put(&text, &n, &sum, @intCast(values[c]));
        finish(&text, &n, &sum);
        _ = try check(text[0..n]);
        var out: [64]u8 = undefined;
        try testing.expectError(error.MalformedBech32, decode(&out, text[0..n]));
    }
}

test "keys from the age specification" {
    var data: [64]u8 = undefined;
    const id = try decode(&data, "AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX");
    try testing.expectEqualStrings("AGE-SECRET-KEY-", id.hrp);
    const forty_twos: [32]u8 = @splat(0x42);
    try testing.expectEqualSlices(u8, &forty_twos, id.data);
    var text: [128]u8 = undefined;
    const lower = encode(&text, "AGE-SECRET-KEY-", id.data);
    try testing.expect(std.ascii.eqlIgnoreCase(lower, "AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX"));
}
