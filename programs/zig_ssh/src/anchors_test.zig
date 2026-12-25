//! Answers from outside: the RFCs and drafts, and OpenSSH's own test data. testdata/README.md
//! has the sources.

const std = @import("std");
const ssh = @import("zig_ssh");
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

inline fn hex(comptime text: []const u8) [hexLength(text)]u8 {
    return comptime decoded: {
        @setEvalBranchQuota(100_000);
        var out: [hexLength(text)]u8 = undefined;
        var digits: usize = 0;
        for (text) |c| if (c != ' ') {
            const d = std.fmt.charToDigit(c, 16) catch @compileError("not hexadecimal");
            out[digits / 2] = if (digits % 2 == 0) d << 4 else out[digits / 2] | d;
            digits += 1;
        };
        break :decoded out;
    };
}

fn hexLength(comptime text: []const u8) usize {
    @setEvalBranchQuota(100_000);
    var digits: usize = 0;
    for (text) |c| digits += @intFromBool(c != ' ');
    return digits / 2;
}

test "RFC 4251 section 5: mpint" {
    const cases = [_][2][]const u8{
        .{ &.{}, &hex("00000000") },
        .{ &.{0}, &hex("00000000") },
        .{ &hex("09a378f9b2e332a7"), &hex("0000000809a378f9b2e332a7") },
        .{ &hex("000009a378f9b2e332a7"), &hex("0000000809a378f9b2e332a7") },
        .{ &hex("80"), &hex("000000020080") },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try w.mpint(c[0]);
        try expectEqualSlices(u8, c[1], w.written());
    }
}

test "RFC 4251 section 5: name-list" {
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{}, &hex("00000000") },
        .{ &.{"zlib"}, &hex("00000004 7a6c6962") },
        .{ &.{ "zlib", "none" }, &hex("00000009 7a6c69622c6e6f6e65") },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try w.nameList(c[0]);
        try expectEqualSlices(u8, c[1], w.written());
        var r: ssh.wire.Reader = .init(c[1]);
        var it = (try r.nameList()).iterator();
        for (c[0]) |name| try expectEqualStrings(name, it.next().?);
        try expectEqual(null, it.next());
    }
    for ([_][]const u8{ ",", "a,", ",a", "a,,b", "a b", "a\x00", "a\x7f", "\x80" }) |bad| {
        var buf: [32]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        try w.string(bad);
        var r: ssh.wire.Reader = .init(w.written());
        try expectError(error.Malformed, r.nameList());
    }
}

// Appendix A of draft-ietf-sshm-chacha20-poly1305-04.
const lorem_key = hex("8bbff6855fc102338c373e73aac0c914 f076a905b2444a32eecaffeae22becc5" ++
    "e9b7a7a5825a8249346ec1c28301cf39 4543fc7569887d76e168f37562ac0740");
const lorem_clear = hex("00000048065e000000000000 00384c6f72656d20697073756d20646f6c6f7220" ++
    "73697420616d65742c20636f6e736563746574757220616469706973696369 6e6720656c69744e43e804dc6c");
const lorem_wire = hex("2c3ecce4a5bc05895bf07a7ba956b6c6 8829ac7c83b780b7000ecde745afc705" ++
    "bbc378ce03a280236b87b53bed583966 2302b164b6286a48cd1e097138e3cb90" ++
    "9b8b2b829dd18d2a35ff82d995349e85 5bf02c298ef775f2d1a7e8b8");

test "chacha20-poly1305: the draft's worked example" {
    var state: ssh.cipher.State = .init(.chacha20_poly1305, &lorem_key, &@splat(0));
    var packet = lorem_clear;
    var tag: [16]u8 = undefined;
    state.seal(7, &packet, &tag);
    try expectEqualSlices(u8, &lorem_wire, &(packet ++ tag));

    try expectEqual(0x48, state.length(7, lorem_wire[0..4].*));
    packet = lorem_wire[0..76].*;
    try state.open(7, &packet, lorem_wire[76..].*);
    try expectEqualSlices(u8, &lorem_clear, &packet);

    packet = lorem_wire[0..76].*;
    try expectError(error.CorruptPacket, state.open(8, &packet, lorem_wire[76..].*));
}

test "X25519 points of small order" {
    // From https://cr.yp.to/ecdh.html#validate.
    const points = [_][32]u8{
        hex("0000000000000000000000000000000000000000000000000000000000000000"),
        hex("0100000000000000000000000000000000000000000000000000000000000000"),
        hex("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"),
        hex("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157"),
        hex("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
        hex("edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
        hex("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
    };
    var random: @import("testing.zig").Prng = .{ .seed = 9 };
    for (points) |p| {
        var reply: ssh.kex.Reply = .{};
        try expectError(error.KeyExchangeFailed, ssh.kex.respond(.curve25519_sha256, random.entropy(), &p, &reply));
        var client: ssh.kex.Client = undefined;
        try client.start(.curve25519_sha256, random.entropy());
        try expectError(error.KeyExchangeFailed, client.finish(&p));
    }
}

test "OpenSSH's test keys: line, blob and fingerprint" {
    for ([_][2][]const u8{
        .{ @embedFile("openssh/ed25519_1.pub"), @embedFile("openssh/ed25519_1.fp") },
        .{ @embedFile("openssh/ed25519_2.pub"), @embedFile("openssh/ed25519_2.fp") },
    }) |c| {
        const key = try ssh.keys.PublicKey.fromLine(c[0]);
        try expectEqualStrings(std.mem.trim(u8, c[1], "\n"), &key.fingerprint());
        try expectEqualStrings(c[0][0..ssh.keys.PublicKey.line_length], &key.line());
    }
}
