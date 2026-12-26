//! Key files, known_hosts and the agent, against files, keys and rules of OpenSSH's.

const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const key_file = ssh.key_file;
const known_hosts = ssh.known_hosts;
const PublicKey = ssh.keys.PublicKey;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const plain = @embedFile("openssh/ed25519_1");
const under_ctr = @embedFile("openssh/ed25519_1_pw");
const under_gcm = @embedFile("keygen/ed25519_gcm");
const password = "mekmitasdigoat";

fn expectKey(file: []const u8, pass: ?[]const u8, public_line: []const u8, comment: ?[]const u8) !void {
    const public: PublicKey = try .fromLine(public_line);
    var loaded = try key_file.parse(gpa, file, pass);
    defer loaded.deinit(gpa);
    try expectEqual(public, loaded.key.publicKey());
    try expectEqual(public, try key_file.publicKey(gpa, file));
    if (comment) |c| try expectEqualStrings(c, loaded.comment);
}

test "keys written by ssh-keygen" {
    try expectKey(plain, null, @embedFile("openssh/ed25519_1.pub"), "ED25519 test key #1");
    try expectKey(@embedFile("openssh/ed25519_2"), null, @embedFile("openssh/ed25519_2.pub"), "ED25519 test key #1");
    try expectKey(under_ctr, password, @embedFile("openssh/ed25519_1.pub"), null);
    try expectKey(under_gcm, password, @embedFile("keygen/ed25519_gcm.pub"), "gcm");
    // A passphrase for a key without one is not needed, and does no harm.
    try expectKey(plain, "x", @embedFile("openssh/ed25519_1.pub"), null);
}

test "passphrases" {
    for ([_][]const u8{ under_ctr, under_gcm }) |file| {
        try expectError(error.PassphraseNeeded, key_file.parse(gpa, file, null));
        try expectError(error.PassphraseNeeded, key_file.parse(gpa, file, ""));
        try expectError(error.WrongPassphrase, key_file.parse(gpa, file, "mekmitasdigoaT"));
    }
}

/// A file's bytes, to be changed and put in armour again.
const Raw = struct {
    bytes: [512]u8,
    len: usize,

    fn of(file: []const u8) !Raw {
        var r: Raw = undefined;
        const from = std.mem.indexOfScalar(u8, file, '\n').?;
        const to = std.mem.lastIndexOf(u8, file, "\n-----END").?;
        r.len = try std.base64.standard.decoderWithIgnore("\n").decode(&r.bytes, file[from..to]);
        return r;
    }

    fn parse(r: *const Raw, pass: ?[]const u8) !void {
        var text: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        try w.writeAll("-----BEGIN OPENSSH PRIVATE KEY-----\n");
        try w.printBase64(r.bytes[0..r.len]);
        try w.writeAll("\n-----END OPENSSH PRIVATE KEY-----\n");
        var loaded = try key_file.parse(gpa, w.buffered(), pass);
        loaded.deinit(gpa);
    }
};

test "damaged keys" {
    const whole: Raw = try .of(plain);
    try whole.parse(null);
    for (0..whole.len) |n| {
        var r = whole;
        r.len = n;
        try expect(std.meta.isError(r.parse(null)));
    }
    // Every bit counts but those of the comment.
    const comment = std.mem.indexOf(u8, whole.bytes[0..whole.len], "ED25519 test key #1").?;
    for (0..whole.len * 8) |bit| {
        if (bit / 8 >= comment and bit / 8 < comment + "ED25519 test key #1".len) continue;
        var r = whole;
        r.bytes[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try expect(std.meta.isError(r.parse(null)));
    }
    try expectError(error.NotAKey, key_file.parse(gpa, "", null));
    try expectError(error.NotAKey, key_file.parse(gpa, "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA", null));
    try expectError(error.NotAKey, key_file.parse(gpa, "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n", null));
    // Two keys that are swapped into one file.
    const second: Raw = try .of(@embedFile("openssh/ed25519_2"));
    var mixed = whole;
    const at = std.mem.indexOf(u8, whole.bytes[0..whole.len], "ssh-ed25519").? + 11;
    @memcpy(mixed.bytes[at..][0..36], second.bytes[at..][0..36]);
    try expectError(error.NotAKey, mixed.parse(null));
}

test "the work a key file may ask for is bounded" {
    var r: Raw = try .of(under_ctr);
    // The options: a salt of 16 bytes, and the rounds.
    const rounds = std.mem.indexOf(u8, &r.bytes, "bcrypt").? + 6 + 4 + 4 + 16;
    try expectEqual(16, std.mem.readInt(u32, r.bytes[rounds..][0..4], .big));
    std.mem.writeInt(u32, r.bytes[rounds..][0..4], key_file.max_rounds + 1, .big);
    try expectError(error.TooManyRounds, r.parse(password));
    std.mem.writeInt(u32, r.bytes[rounds..][0..4], 0, .big);
    try expectError(error.NotAKey, r.parse(password));
}

test "keys written here" {
    var random: helpers.Prng = .{ .seed = 9 };
    var key: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    for ([_][]const u8{ "", "open sesame" }) |pass| {
        for ([_][]const u8{ "", "a", "me@here", "seven bytes" }) |comment| {
            const file = try key_file.write(gpa, random.entropy(), &key, comment, pass, 1);
            defer gpa.free(file);
            const line = key.publicKey().line();
            try expectKey(file, pass, &line, comment);
            if (pass.len != 0) try expectError(error.WrongPassphrase, key_file.parse(gpa, file, "x"));
        }
    }
}

// ---- known_hosts ----

const hosts = @embedFile("openssh/known_hosts");
/// The keys "ED25519 #1" to "#6" of that file.
const numbered = [_][]const u8{
    "AAAAC3NzaC1lZDI1NTE5AAAAIK9ks7jkua5YWIwByRnnnc6UPJQWI75O0e/UJdPYU1JI",
    "AAAAC3NzaC1lZDI1NTE5AAAAIIBp6PVW0z2o9C4Ukv/JOgmK7QMFe1pD1s3ADFF7IQob",
    "AAAAC3NzaC1lZDI1NTE5AAAAIBlYfExtYZAPqYvYdrlpGlSWhh/XNHcH3v3c2JzsVNbB",
    "AAAAC3NzaC1lZDI1NTE5AAAAIDFP8L9REfN/iYy1KIRtFqSCn3V2+vOCpoZYENFGLdOF",
    "AAAAC3NzaC1lZDI1NTE5AAAAINf63qSV8rD57N+digID8t28WVhd3Yf2K2UhaoG8TsWQ",
    "AAAAC3NzaC1lZDI1NTE5AAAAIPLW0ZwCkRQldpLa4I5BpwGa/om+WE6OgC8jdVqakt0Z",
};

fn number(n: usize) !PublicKey {
    return .fromBase64(numbered[n - 1]);
}

const Verdict = std.meta.Tag(known_hosts.Verdict);

test "OpenSSH's known_hosts" {
    // As regress/unittests/hostkeys/test_iterate.c has it.
    const known = [_]struct { []const u8, []const usize }{
        .{ "sisyphus.example.com", &.{ 1, 3, 5 } },
        .{ "prometheus.example.com", &.{ 2, 3, 6 } },
        .{ "192.0.2.1", &.{ 2, 3, 6 } },
        .{ "2001:db8::1", &.{ 2, 3, 6 } },
        .{ "other.example.com", &.{3} },
        .{ "tiresias.example.org", &.{} },
        .{ "example.com", &.{} },
    };
    for (known) |k| for (1..7) |n| {
        const verdict: Verdict = known_hosts.check(hosts, k[0], try number(n));
        const wanted: Verdict = if (std.mem.indexOfScalar(usize, k[1], n) != null)
            .known
        else if (n == 4 and std.mem.eql(u8, k[0], "sisyphus.example.com"))
            .revoked
        else if (k[1].len == 0) .unknown else .changed;
        try expectEqual(wanted, verdict);
    };
    const changed = known_hosts.check(hosts, "prometheus.example.com", try number(1)).changed;
    try expectEqual(8, changed.line);
    try expectEqual(try number(2), changed.key);
}

test "patterns" {
    // From OpenSSH's regress/unittests/match/tests.c.
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "", "", true },           .{ "", "aaa", false },  .{ "aaa", "", false },  .{ "aaa", "aaaa", false },  .{ "aaaa", "aaa", false },
        .{ "", "*", true },          .{ "a", "?", true },    .{ "aa", "a?", true },  .{ "a", "*", true },        .{ "aa", "a*", true },
        .{ "aa", "?*", true },       .{ "aa", "**", true },  .{ "aa", "?a", true },  .{ "aa", "*a", true },      .{ "ba", "a?", false },
        .{ "ba", "a*", false },      .{ "ab", "?a", false }, .{ "ab", "*a", false },
        // More than one way to go on after a star.
        .{ "aabaab", "*ab", true }, .{ "aabaac", "*ab", false },
        .{ "abcabd", "a*b?", true },
    };
    for (cases) |c| try expectEqual(c[2], ssh.text.globMatches(c[1], c[0], .exact));
    // Many stars must not take for ever.
    try expect(!ssh.text.globMatches("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", "a" ++ @as([250]u8, @splat('a')), .exact));
}

fn verdictOf(comptime format: []const u8, name: []const u8, n: usize) !known_hosts.Verdict {
    const one = "ssh-ed25519 " ++ numbered[0];
    const two = "ssh-ed25519 " ++ numbered[1];
    var buf: [2048]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, format, .{ .one = one, .two = two });
    return known_hosts.check(text, name, try number(n));
}

test "lines of known_hosts" {
    // An exception outweighs what else the line says.
    try expectEqual(.unknown, @as(Verdict, try verdictOf("*.a,!b.a {[one]s}\n#{[two]s}", "b.a", 1)));
    try expectEqual(.known, @as(Verdict, try verdictOf("*.a,!b.a {[one]s}\n#{[two]s}", "c.a", 1)));
    // One right key is enough, wherever it stands.
    try expectEqual(.known, @as(Verdict, try verdictOf("a {[two]s}\na {[one]s}", "a", 1)));
    try expectEqual(.known, @as(Verdict, try verdictOf("a {[one]s}\r\na {[two]s}\r\n", "a", 1)));
    // A revoked key is one even if the host has it too.
    for ([_]usize{ 1, 2 }) |line| {
        const verdict = if (line == 1) try verdictOf("@revoked * {[one]s}\na {[one]s}\n{[two]s}", "a", 1) else try verdictOf("a {[one]s}\n@revoked * {[one]s}\n{[two]s}", "a", 1);
        try expectEqual(line, verdict.revoked.line);
    }
    // That another key is revoked says nothing of this one.
    try expectEqual(.unknown, @as(Verdict, try verdictOf("@revoked a {[two]s}\n#{[one]s}", "a", 1)));
    // An authority's key is no host's.
    try expectEqual(.unknown, @as(Verdict, try verdictOf("@cert-authority a {[one]s}\n#{[two]s}", "a", 1)));
    // The port is part of the name.
    try expectEqual(.unknown, @as(Verdict, try verdictOf("a {[one]s}\n#{[two]s}", "[a]:2222", 1)));
    try expectEqual(.known, @as(Verdict, try verdictOf("[a]:2222 {[one]s}\n#{[two]s}", "[a]:2222", 1)));
    try expectEqual(.changed, @as(Verdict, try verdictOf("[a]:2222 {[one]s}\n#{[two]s}", "[a]:2222", 2)));
    try expect((try verdictOf("a ssh-rsa AAAA\n#{[one]s}{[two]s}", "a", 1)).unknown.other_kinds);

    var buf: [known_hosts.max_name]u8 = undefined;
    try expectEqualStrings("[host.example]:2222", try known_hosts.fileName(&buf, "Host.Example", 2222));
    try expectEqualStrings("host.example", try known_hosts.fileName(&buf, "Host.Example", 22));
    try expectError(error.NameTooLong, known_hosts.fileName(&buf, &@as([300]u8, @splat('a')), 2222));
}

test "lines to add" {
    var buf: [known_hosts.max_line]u8 = undefined;
    const key = try number(6);
    try expectEqualStrings("[a]:22022 ssh-ed25519 " ++ numbered[5] ++ "\n", try known_hosts.newLine(&buf, "[a]:22022", key, null));
    // Line 24 of OpenSSH's file: its salt gives its hash.
    var salt: [20]u8 = undefined;
    try std.base64.standard.Decoder.decode(&salt, "OCcBfGc/b9+ip+W6Gp+3ftdluO4=");
    try expectEqualStrings("|1|OCcBfGc/b9+ip+W6Gp+3ftdluO4=|VbrKUdzOOtIBOOmEE+jlK4SD3Xc= ssh-ed25519 " ++ numbered[5] ++ "\n", try known_hosts.newLine(&buf, "prometheus.example.com", key, &salt));
    for ([_][]const u8{ "", "a b", "a\nb", "*", "a,b", "!a", "|1|", "#a", "@revoked", "a\x00" }) |name|
        try expectError(error.BadName, known_hosts.newLine(&buf, name, key, null));
}

// ---- the agent ----

test "agent" {
    const key: ssh.keys.PrivateKey = try .fromSeed(@splat(3));
    const blob = key.publicKey().blob();
    var buf: [1280]u8 = undefined;
    var w: ssh.wire.Writer = .init(&buf);
    try w.byte(12);
    try w.int(2);
    try w.string("\x00\x00\x00\x07ssh-rsa");
    try w.string("another kind");
    try w.string(&blob);
    try w.string("mine");
    var it: ssh.agent.Identities = try .init(w.written());
    const id = (try it.next()).?;
    try expectEqual(key.publicKey(), id.key);
    try expectEqualStrings("mine", id.comment);
    try expectEqual(null, try it.next());
    for (0..w.pos) |n| {
        var cut = ssh.agent.Identities.init(w.written()[0..n]) catch continue;
        while (cut.next() catch continue) |_| {}
        return error.CutListAccepted;
    }
    try expectError(error.Refused, ssh.agent.Identities.init(&.{5}));

    // draft-ietf-sshm-ssh-agent section 3.6: byte 13, string key, string data, uint32 flags.
    var out: [1280]u8 = undefined;
    const request = try ssh.agent.signRequest(&out, key.publicKey(), "data");
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\x44\x0d\x00\x00\x00\x33" ++ blob ++ "\x00\x00\x00\x04data\x00\x00\x00\x00", request);

    const sig = try key.signer().sign("data");
    const answer = "\x0e\x00\x00\x00\x53" ++ ssh.keys.signatureBlob(sig);
    try expectEqual(sig, try ssh.agent.readSignature(answer, key.publicKey(), "data"));
    try expectError(error.BadSignature, ssh.agent.readSignature(answer, key.publicKey(), "datA"));
    try expectError(error.Refused, ssh.agent.readSignature(&.{5}, key.publicKey(), "data"));
    try expectError(error.TooLong, ssh.agent.answerLength(@splat(0xff)));
    try expectError(error.Malformed, ssh.agent.answerLength(@splat(0)));
}

test "text for a terminal" {
    const text = ssh.text;
    for ([_][3][]const u8{
        .{ "plain é 漢", "plain é 漢", "plain é 漢" },
        .{ "\x1b]0;t\x07", "\\x1b]0;t\\x07", "\\x1b]0;t\\x07" },
        .{ "a\r\nb\tc", "a\\x0d\\x0ab\\x09c", "a\nb\tc" },
        .{ "good\rbad", "good\\x0dbad", "good\\x0dbad" },
        // A C1 control, as UTF-8 and as a byte.
        .{ "\xc2\x9b2J\x9b", "\\xc2\\x9b2J\\x9b", "\\xc2\\x9b2J\\x9b" },
        // Right to left.
        .{ "\xe2\x80\xaetxt", "\\xe2\\x80\\xaetxt", "\\xe2\\x80\\xaetxt" },
        // A soft hyphen, and a letter among the tags; an emoji keeps its selector.
        .{ "a\u{ad}b\u{e0041}", "a\\xc2\\xadb\\xf3\\xa0\\x81\\x81", "a\\xc2\\xadb\\xf3\\xa0\\x81\\x81" },
        .{ "\u{2764}\u{fe0f}", "\u{2764}\u{fe0f}", "\u{2764}\u{fe0f}" },
        .{ "\x7f\x00\xff\xe2\x82", "\\x7f\\x00\\xff\\xe2\\x82", "\\x7f\\x00\\xff\\xe2\\x82" },
    }) |c| {
        var buf: [200]u8 = undefined;
        try expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{text.shown(c[0])}));
        try expectEqualStrings(c[2], try std.fmt.bufPrint(&buf, "{f}", .{text.shownLines(c[0])}));
    }
}

test "a hashed name whose salt or hash is a byte too long" {
    const key = ssh.keys.PublicKey{ .bytes = @splat(7) };
    const good = "F1E1KeoE/eEWhi10WpGv4OdiO6Y=";
    const long = "F1E1KeoE/eEWhi10WpGv4OdiO6YA";
    var buf: [200]u8 = undefined;
    for ([_][2][]const u8{ .{ long, good }, .{ good, long }, .{ long, long } }) |f| {
        const line = try std.fmt.bufPrint(&buf, "|1|{s}|{s} {s}\n", .{ f[0], f[1], key.line() });
        try std.testing.expect(ssh.known_hosts.check(line, "h", key) == .unknown);
    }
}
