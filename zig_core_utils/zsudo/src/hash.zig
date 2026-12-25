//! Checking a password against the hash in /etc/shadow.

const std = @import("std");
const yescrypt = @import("yescrypt.zig");
const shacrypt = @import("shacrypt.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const max_password = shacrypt.max_password;

/// Whether this program can check passwords against `hash`. Anything it does not know well
/// is refused, among them an empty field and one that is locked.
pub fn known(hash: []const u8) bool {
    return yescrypt.parse(hash) != null or shacrypt.parse(Sha512, hash) != null or shacrypt.parse(Sha256, hash) != null;
}

/// Whether `passwd` is the password `hash` was made from.
pub fn verify(gpa: std.mem.Allocator, hash: []const u8, passwd: []const u8) error{ Unsupported, OutOfMemory }!bool {
    if (passwd.len > max_password) return error.Unsupported;
    if (yescrypt.parse(hash)) |s| {
        var out: [yescrypt.digest_chars]u8 = undefined;
        defer std.crypto.secureZero(u8, &out);
        yescrypt.hashText(gpa, s, passwd, &out) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
        return same(&out, s.digest);
    }
    inline for (.{ Sha512, Sha256 }) |H| if (shacrypt.parse(H, hash)) |s| {
        var out: [shacrypt.Variant(H).chars]u8 = undefined;
        defer std.crypto.secureZero(u8, &out);
        try shacrypt.Variant(H).hashText(s, passwd, &out);
        return same(&out, s.digest);
    };
    return error.Unsupported;
}

/// Takes as long wherever the first difference is.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    std.mem.doNotOptimizeAway(d);
    return d == 0;
}

const testing = std.testing;

fn check(hash: []const u8, passwd: []const u8) !void {
    try testing.expect(known(hash));
    try testing.expect(try verify(testing.allocator, hash, passwd));
    var wrong: [300]u8 = undefined;
    @memcpy(wrong[0..passwd.len], passwd);
    wrong[passwd.len] = 'x';
    try testing.expect(!try verify(testing.allocator, hash, wrong[0 .. passwd.len + 1]));
    // Any changed character of the digest is noticed.
    var bent: [200]u8 = undefined;
    @memcpy(bent[0..hash.len], hash);
    const start = std.mem.lastIndexOfScalar(u8, hash, '$').? + 1;
    for ([_]usize{ start, start + 20, hash.len - 2 }) |i| {
        bent[i] = if (hash[i] == 'A') 'B' else 'A';
        try testing.expect(!try verify(testing.allocator, bent[0..hash.len], passwd));
        bent[i] = hash[i];
    }
}

test "yescrypt: the author's vectors (TESTS-OK), password 'pleaseletmein'" {
    for ([_][]const u8{
        "$y$jD5.7$LdJMENpBABJJ3hIHjB1Bi.$HboGM6qPrsK.StKYGt6KErmUYtioHreJd98oIugoNB6",
        "$y$jC4$LdJMENpBABJJ3hIHjB1B$jVg4HoqqpbmQv/NCpin.QCMagJ8o4QX7lXdzvVV0xFC",
        "$y$j91.5$LdJMENpBABJJ3hIH$ebKnn23URD5vyLgF9cP2EvVosrUXf7UErGRV0KmC6e6",
        "$y$j80$LdJMENpBABJJ3h2$ysXVVJwuaVlI1BWoEKt/Bz3WNDDmdOWz/8KTQaHL1cC",
        "$y$j5..3$LdJMENpBAB3$xi27PTUNd8NsChHeLOz85JFnUOyibRHkWzprowRlR5/",
        "$y$j4/$LdJMENpBA/$tHlkpTQ8V/eEnTVau1uW36T97LIXlfPrEzdeV5SE5K7",
        "$y$j2..1$LdJME/$iLEt6kuTwHch6XdCxtTHfsQzYwWFmpUwgl6Ax8RH4d1",
        "$y$j0/$LdJM$k7BXzSDuoGHW56SY3HxROCiA0gWRscZe2aA0q5oHPM0",
        "$y$j1../$LdJMENpBABJJ3hIHjB1Bi.$L8OQFc8mxJPd7CpUFgkS7KqJM2I9jGXu3BdqX2D.647",
        "$y$j//$LdJMENpBABJJ3hIHjB1B$U8a2MaK.yesqWySK8Owk6PWeWmp/XuagMbpP45q1/q1",
    }) |h| check(h, "pleaseletmein") catch |e| {
        std.debug.print("{s}\n", .{h});
        return e;
    };
}

test "yescrypt: the author's raw vectors" {
    const V = struct { p: []const u8, s: []const u8, n: u6, r: u32, t: u32, out: []const u8 };
    for ([_]V{
        .{ .p = "", .s = "", .n = 2, .r = 1, .t = 0, .out = "0cd5af76eb241df8119a9a122ae36920bcc7f414b9c0d58f45008060dade46b0" },
        .{ .p = "", .s = "", .n = 2, .r = 1, .t = 1, .out = "23b6adf0b60c9a997f58583d80cda48c638cdc2f289edf93a70807725a0d35c4" },
        .{ .p = "p", .s = "s", .n = 4, .r = 8, .t = 10, .out = "e1f981733a94052fcd7acb1405df0bbde8e499b6a1331b775909b48c2f516c40" },
        .{ .p = "p", .s = "s", .n = 4, .r = 8, .t = 0, .out = "c8c7ff1122b0b291c3f2608948782cd689cc45579017aaa5ff8baa74a632ec99" },
    }) |v| {
        var want: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&want, v.out);
        var got: [32]u8 = undefined;
        try yescrypt.kdf(testing.allocator, .{ .n_log2 = v.n, .r = v.r, .t = v.t }, v.p, v.s, &got);
        try testing.expectEqualSlices(u8, &want, &got);
    }
}

test "SHA-crypt: the vectors in its specification" {
    const V = struct { []const u8, []const u8 };
    for ([_]V{
        .{ "$5$saltstring$5B8vYYiY.CVt1RlTTf8KbXBH3hsxY/GNooZaBBGWEc5", "Hello world!" },
        .{ "$5$rounds=10000$saltstringsaltst$3xv.VbSHBb41AL9AvLeujZkZRBAwqFMz2.opqey6IcA", "Hello world!" },
        .{ "$5$rounds=5000$toolongsaltstrin$Un/5jzAHMgOGZ5.mWJpuVolil07guHPvOW8mGRcvxa5", "This is just a test" },
        .{ "$5$rounds=1400$anotherlongsalts$Rx.j8H.h8HjEDGomFU8bDkXm3XIUnzyxf12oP84Bnq1", "a very much longer text to encrypt.  This one even stretches over morethan one line." },
        .{ "$5$rounds=77777$short$JiO1O3ZpDAxGJeaDIuqCoEFysAe1mZNJRs3pw0KQRd/", "we have a short salt string but not a short password" },
        .{ "$5$rounds=123456$asaltof16chars..$gP3VQ/6X7UUEW3HkBn2w1/Ptq2jxPyzV/cZKmF/wJvD", "a short string" },
        .{ "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1", "Hello world!" },
        .{ "$6$rounds=10000$saltstringsaltst$OW1/O6BYHV6BcXZu8QVeXbDWra3Oeqh0sbHbbMCVNSnCM/UrjmM0Dp8vOuZeHBy/YTBmSK6H9qs/y3RnOaw5v.", "Hello world!" },
        .{ "$6$rounds=5000$toolongsaltstrin$lQ8jolhgVRVhY4b5pZKaysCLi0QBxGoNeKQzQ3glMhwllF7oGDZxUhx1yxdYcz/e1JSbq3y6JMxxl8audkUEm0", "This is just a test" },
        .{ "$6$rounds=1400$anotherlongsalts$POfYwTEok97VWcjxIiSOjiykti.o/pQs.wPvMxQ6Fm7I6IoYN3CmLs66x9t0oSwbtEW7o7UmJEiDwGqd8p4ur1", "a very much longer text to encrypt.  This one even stretches over morethan one line." },
        .{ "$6$rounds=77777$short$WuQyW2YR.hBNpjjRhpYD/ifIw05xdfeEyQoMxIXbkvr0gge1a1x3yRULJ5CCaUeOxFmtlcGZelFl5CxtgfiAc0", "we have a short salt string but not a short password" },
        .{ "$6$rounds=123456$asaltof16chars..$BtCwjqMJGx5hrJhZywWvt0RLE8uZ4oPwcelCjmw2kSYu.Ec6ycULevoBK25fs2xXgMNrCzIMVcgEJAstJeonj1", "a short string" },
    }) |v| check(v[0], v[1]) catch |e| {
        std.debug.print("{s}\n", .{v[0]});
        return e;
    };
}

test "unknown, empty, locked and costly hashes are refused" {
    const d43 = "HboGM6qPrsK.StKYGt6KErmUYtioHreJd98oIugoNB6";
    const good = "$y$j9T$LdJMENpBABJJ3hIHjB1Bi.$HboGM6qPrsK.StKYGt6KErmUYtioHreJd98oIugoNB6";
    try testing.expect(known(good));
    // The salt that the refused ones below have, and the most memory: 256 MiB.
    try testing.expect(known("$y$j9T$a.$" ++ d43));
    try testing.expect(known("$y$jDT$a.$" ++ d43));
    try testing.expect(known("$y$jCT//$a.$" ++ d43));
    for ([_][]const u8{
        "",                                 "!",                                  "*",                                                            "!!",
        "x",                                "!" ++ good,                          "!*",                                                           good ++ "x",
        good ++ "$",                        good[0 .. good.len - 1],              " " ++ good,                                                    "ab1234567890.",
        "_J9..rasmBYk8r9AiWNc",             "$1$saltstri$YMyguxXMBpd2TEZ.vS/3q1", "$2b$05$bvIG6Nmid91Mu9RcmmWZfO5HJIMCT8riNW0hEp8f6/FuA2/mHZFpe", "$7$C6..../....SodiumChloride$" ++ d43,
        "$gy$j9T$a.$" ++ d43,               "$y$",                                "$y$$$",                                                        "$y$j9T$ab$",
        // The write-once mode, a ROM, a hash upgrade, and other S-boxes.
        "$y$/A2$a.$" ++ d43,                "$y$j8567F$a.$" ++ d43,               "$y$j932.$a.$" ++ d43,                                          "$y$k9T$a.$" ++ d43,
        // N of 2^63, then an r that needs terabytes.
        "$y$jl/$a.$" ++ d43,                "$y$jFzzzzz$a.$" ++ d43,              "$y$jET$a.$" ++ d43,
            // Little memory, used for very long.
                                                   "$y$jCT/9$a.$" ++ d43,
        // One stray salt character, and stray bits.
        "$y$j9T$a$" ++ d43,                 "$y$j9T$zz$" ++ d43,                  "$6$rounds=999$a$" ++ d43 ++ d43,                               "$6$rounds=999999999$a$" ++ d43 ++ d43,
        "$6$rounds=05000$a$" ++ d43 ++ d43, "$6$rounds=$a$" ++ d43 ++ d43,        "$6$rounds=+5000$a$" ++ d43 ++ d43,                             "$6$saltsaltsaltsalts$" ++ d43 ++ d43,
        "$6$a$" ++ d43,                     "$5$a$" ++ d43 ++ "A",
    }) |h| {
        errdefer std.debug.print("accepted: {s}\n", .{h});
        try testing.expect(!known(h));
        try testing.expectError(error.Unsupported, verify(testing.allocator, h, ""));
    }
}
