//! TXT records of services: key/value strings (RFC 6763 section 6).

const std = @import("std");

pub const Pair = struct {
    key: []const u8,
    /// Null when there is no `=`: the key is only present. Any bytes otherwise.
    value: ?[]const u8,
};

/// The strings of a record that have a key. A string that runs past the end stops it.
pub const Pairs = struct {
    rest: []const u8,

    pub fn next(it: *Pairs) ?Pair {
        while (it.rest.len != 0) {
            const len: usize = it.rest[0];
            if (len + 1 > it.rest.len) {
                it.rest = &.{};
                return null;
            }
            const s = it.rest[1..][0..len];
            it.rest = it.rest[len + 1 ..];
            const equals = std.mem.indexOfScalar(u8, s, '=');
            const key = s[0 .. equals orelse s.len];
            if (key.len == 0) continue;
            return .{ .key = key, .value = if (equals) |e| s[e + 1 ..] else null };
        }
        return null;
    }
};

pub fn pairs(rdata: []const u8) Pairs {
    return .{ .rest = rdata };
}

/// The first string with this key counts; case does not matter.
pub fn get(rdata: []const u8, key: []const u8) ?Pair {
    var it = pairs(rdata);
    while (it.next()) |p| if (std.ascii.eqlIgnoreCase(p.key, key)) return p;
    return null;
}

pub const Error = error{ BadKey, StringTooLong, DuplicateKey, NoSpaceLeft };

/// Record data for `strings`, each `key`, `key=` or `key=value`. No strings give one empty
/// string, as a TXT record may not be empty.
pub fn build(out: []u8, strings: []const []const u8) Error![]u8 {
    var at: usize = 0;
    for (strings) |s| {
        if (s.len > 255) return error.StringTooLong;
        const key = s[0 .. std.mem.indexOfScalar(u8, s, '=') orelse s.len];
        if (key.len == 0) return error.BadKey;
        for (key) |c| if (c < 0x20 or c > 0x7e) return error.BadKey;
        if (get(out[0..at], key) != null) return error.DuplicateKey;
        if (at + 1 + s.len > out.len) return error.NoSpaceLeft;
        out[at] = @intCast(s.len);
        @memcpy(out[at + 1 ..][0..s.len], s);
        at += 1 + s.len;
    }
    if (at == 0) {
        if (out.len == 0) return error.NoSpaceLeft;
        out[0] = 0;
        at = 1;
    }
    return out[0..at];
}

/// Whether the strings fill the record exactly.
pub fn valid(rdata: []const u8) bool {
    var at: usize = 0;
    while (at < rdata.len) at += 1 + @as(usize, rdata[at]);
    return rdata.len != 0 and at == rdata.len;
}
