//! The LUKS anti-forensic splitter (LUKS1 specification, section 2.4): a key is spread over
//! thousands of stripes so that losing any one of them destroys it.
const std = @import("std");
const Hash = @import("hash.zig").Hash;
const Entropy = @import("storage.zig").Entropy;
const max_key = @import("secret.zig").max_key_size;

pub const stripes = 4000;

/// Bytes on disk for a split key, rounded up to whole 512-byte sectors.
pub fn splitSize(key_len: usize) usize {
    return std.mem.alignForward(usize, key_len * stripes, 512);
}

fn diffuse(hash: Hash, block: []u8) void {
    var digest: [Hash.max_digest]u8 = undefined;
    defer std.crypto.secureZero(u8, &digest);
    const n = hash.digestLength();
    var i: usize = 0;
    var counter: u32 = 0;
    while (i < block.len) : (counter += 1) {
        const part = block[i..@min(i + n, block.len)];
        var be: [4]u8 = undefined;
        std.mem.writeInt(u32, &be, counter, .big);
        const d = hash.digest(&.{ &be, part }, &digest);
        @memcpy(part, d[0..part.len]);
        i += part.len;
    }
}

fn xorInto(dst: []u8, src: []const u8) void {
    for (dst, src) |*d, s| d.* ^= s;
}

/// Split `key` (1..64 bytes) over `stripes` stripes. `out` is `splitSize(key.len)` bytes; the
/// tail after the last stripe is zeroed.
pub fn split(hash: Hash, key: []const u8, out: []u8, entropy: Entropy) Entropy.Error!void {
    std.debug.assert(key.len > 0 and key.len <= max_key and out.len >= key.len * stripes);
    var acc: [max_key]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &acc);
    const a = acc[0..key.len];
    const body = (stripes - 1) * key.len;
    try entropy.fill(out[0..body]);
    for (0..stripes - 1) |i| {
        xorInto(a, out[i * key.len ..][0..key.len]);
        diffuse(hash, a);
    }
    for (out[body..][0..key.len], a, key) |*o, x, k| o.* = x ^ k;
    @memset(out[body + key.len ..], 0);
}

/// Recover a key split by `split`. Any input merges to something; only the volume key digest
/// says whether it is the key.
pub fn merge(hash: Hash, material: []const u8, key_out: []u8) void {
    const n = key_out.len;
    std.debug.assert(n > 0 and n <= max_key and material.len >= n * stripes);
    var acc: [max_key]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &acc);
    const a = acc[0..n];
    for (0..stripes - 1) |i| {
        xorInto(a, material[i * n ..][0..n]);
        diffuse(hash, a);
    }
    for (key_out, a, material[(stripes - 1) * n ..][0..n]) |*o, x, m| o.* = x ^ m;
}
