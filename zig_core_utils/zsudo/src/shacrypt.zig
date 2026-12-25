//! SHA-256 crypt ("$5$") and SHA-512 crypt ("$6$"), written from Ulrich Drepper's
//! specification, https://www.akkadia.org/drepper/SHA-crypt.txt. The numbers in the comments
//! are its steps.

const std = @import("std");
const wipe = std.crypto.secureZero;

/// The most rounds a hash may ask for.
pub const max_rounds = 5_000_000;
pub const max_password = 256;
const max_salt = 16;

const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

pub const Setting = struct { rounds: u32, salt: []const u8, digest: []const u8 };

/// Take "$6$[rounds=N$]salt$digest" apart. Null: not one this accepts. Hashes whose text a
/// password tool would have changed (too few rounds, too long a salt) are among those.
pub fn parse(comptime Hash: type, hash: []const u8) ?Setting {
    const v = Variant(Hash);
    if (!std.mem.startsWith(u8, hash, v.prefix)) return null;
    var it = std.mem.splitScalar(u8, hash[3..], '$');
    var salt = it.next() orelse return null;
    var rounds: u32 = 5000;
    if (std.mem.startsWith(u8, salt, "rounds=")) {
        const d = salt["rounds=".len..];
        if (d.len == 0 or d.len > 9 or d[0] == '0') return null;
        for (d) |c| if (!std.ascii.isDigit(c)) return null;
        rounds = std.fmt.parseInt(u32, d, 10) catch return null;
        if (rounds < 1000 or rounds > max_rounds) return null;
        salt = it.next() orelse return null;
    }
    const digest = it.next() orelse return null;
    if (it.next() != null or digest.len != v.chars or salt.len > max_salt) return null;
    for (salt) |c| if (!std.ascii.isPrint(c) or c == ':') return null;
    for (digest) |c| if (std.mem.indexOfScalar(u8, alphabet, c) == null) return null;
    return .{ .rounds = rounds, .salt = salt, .digest = digest };
}

pub fn Variant(comptime Hash: type) type {
    return struct {
        const size = Hash.digest_length;
        pub const prefix = if (size == 64) "$6$" else "$5$";
        pub const chars = if (size == 64) 86 else 43;

        /// The digest of `passwd` under `s`, in the text form.
        pub fn hashText(s: Setting, passwd: []const u8, out: *[chars]u8) error{Unsupported}!void {
            if (passwd.len > max_password or s.salt.len > max_salt) return error.Unsupported;
            var a: [size]u8 = undefined;
            var b: [size]u8 = undefined;
            var p: [max_password]u8 = undefined;
            var h: Hash = undefined;
            defer {
                wipe(u8, &a);
                wipe(u8, &b);
                wipe(u8, &p);
                wipe(u8, std.mem.asBytes(&h));
            }
            // 4-8: B is over the password, the salt and the password.
            h = .init(.{});
            h.update(passwd);
            h.update(s.salt);
            h.update(passwd);
            h.final(&b);
            // 1-3, 9-12
            h = .init(.{});
            h.update(passwd);
            h.update(s.salt);
            repeat(&h, &b, passwd.len);
            var n = passwd.len;
            while (n > 0) : (n >>= 1) h.update(if (n & 1 != 0) &b else passwd);
            h.final(&a);
            // 13-16: P
            h = .init(.{});
            for (0..passwd.len) |_| h.update(passwd);
            h.final(&b);
            for (p[0..passwd.len], 0..) |*c, i| c.* = b[i % size];
            // 17-20: S
            h = .init(.{});
            for (0..16 + @as(usize, a[0])) |_| h.update(s.salt);
            h.final(&b);
            var salt: [max_salt]u8 = undefined;
            for (salt[0..s.salt.len], 0..) |*c, i| c.* = b[i % size];
            // 21
            for (0..s.rounds) |i| {
                h = .init(.{});
                if (i & 1 != 0) h.update(p[0..passwd.len]) else h.update(&a);
                if (i % 3 != 0) h.update(salt[0..s.salt.len]);
                if (i % 7 != 0) h.update(p[0..passwd.len]);
                if (i & 1 != 0) h.update(&a) else h.update(p[0..passwd.len]);
                h.final(&a);
            }
            encode(&a, out);
        }

        fn repeat(h: *Hash, d: *const [size]u8, len: usize) void {
            var n = len;
            while (n > size) : (n -= size) h.update(d);
            h.update(d[0..n]);
        }

        /// 22e: groups of three bytes, a third of the digest apart, in a turning order.
        fn encode(d: *const [size]u8, out: *[chars]u8) void {
            const third = size / 3;
            const turn: usize = if (size == 64) 1 else 2;
            var o: usize = 0;
            for (0..third) |i| {
                const t = i * turn % 3;
                const x = d[i + third * (t % 3)];
                const y = d[i + third * ((t + 1) % 3)];
                const z = d[i + third * ((t + 2) % 3)];
                put(out, &o, @as(u32, x) << 16 | @as(u32, y) << 8 | z, 4);
            }
            if (size == 64) put(out, &o, d[63], 2) else put(out, &o, @as(u32, d[31]) << 8 | d[30], 3);
            std.debug.assert(o == chars);
        }

        fn put(out: *[chars]u8, o: *usize, value: u32, n: usize) void {
            var v = value;
            for (0..n) |_| {
                out[o.*] = alphabet[v & 63];
                o.* += 1;
                v >>= 6;
            }
        }
    };
}
