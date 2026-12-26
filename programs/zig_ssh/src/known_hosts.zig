//! known_hosts files (sshd(8), "SSH_KNOWN_HOSTS FILE FORMAT"): whether a host is known to have
//! a key. Lines with other kinds of keys and `@cert-authority` lines vouch for nothing here.

const std = @import("std");
const keys = @import("keys.zig");
const wire = @import("wire.zig");
const globMatches = @import("text.zig").globMatches;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;

pub const Verdict = union(enum) {
    known,
    /// Nothing is known of the host, or only `other_kinds` of keys.
    unknown: struct { other_kinds: bool },
    /// The host is known by another key. `line` is where, counted from 1.
    changed: struct { line: usize, key: keys.PublicKey },
    /// The key is marked as revoked.
    revoked: struct { line: usize },
};

pub const max_name = 300;

/// The name a host is filed under: itself, or `[host]:port` where the port is not 22. In lower
/// case.
pub fn fileName(buf: *[max_name]u8, host: []const u8, port: u16) error{NameTooLong}![]const u8 {
    const name = (if (port == 22) std.fmt.bufPrint(buf, "{s}", .{host}) else std.fmt.bufPrint(buf, "[{s}]:{d}", .{ host, port })) catch
        return error.NameTooLong;
    for (name) |*c| c.* = std.ascii.toLower(c.*);
    return name;
}

/// `name` is from `fileName`. Several lines may speak of a host: one with the right key is
/// enough, and one that revokes it outweighs them all.
pub fn check(text: []const u8, name: []const u8, key: keys.PublicKey) Verdict {
    var verdict: Verdict = .{ .unknown = .{ .other_kinds = false } };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = Line.parse(raw) orelse continue;
        if (line.marker == .cert_authority or !matches(line.hosts, name)) continue;
        if (line.key == null) {
            if (line.marker == .none and verdict == .unknown) verdict.unknown.other_kinds = true;
            continue;
        }
        const same = line.key.?.eql(key);
        switch (line.marker) {
            .revoked => if (same) return .{ .revoked = .{ .line = number } },
            .none => if (same) {
                verdict = .known;
            } else if (verdict == .unknown) {
                verdict = .{ .changed = .{ .line = number, .key = line.key.? } };
            },
            .cert_authority => {},
        }
    }
    return verdict;
}

const Line = struct {
    marker: enum { none, revoked, cert_authority },
    hosts: []const u8,
    /// Null for another kind of key.
    key: ?keys.PublicKey,

    /// Null for what is no such line.
    fn parse(raw: []const u8) ?Line {
        var fields = std.mem.tokenizeAny(u8, raw, " \t\r");
        const first = fields.next() orelse return null;
        if (first[0] == '#') return null;
        var line: Line = .{ .marker = .none, .hosts = first, .key = null };
        if (first[0] == '@') {
            if (std.mem.eql(u8, first, "@revoked")) {
                line.marker = .revoked;
            } else if (std.mem.eql(u8, first, "@cert-authority")) {
                line.marker = .cert_authority;
            } else return null;
            line.hosts = fields.next() orelse return null;
        }
        const kind = fields.next() orelse return null;
        const encoded = fields.next() orelse return null;
        if (std.mem.eql(u8, kind, keys.algorithm)) line.key = keys.PublicKey.fromBase64(encoded) catch return null;
        return line;
    }
};

fn matches(hosts: []const u8, name: []const u8) bool {
    if (hosts[0] == '|') return hashMatches(hosts, name);
    var found = false;
    var it = std.mem.splitScalar(u8, hosts, ',');
    while (it.next()) |pattern| {
        if (pattern.len == 0) continue;
        if (pattern[0] == '!') {
            if (globMatches(pattern[1..], name, .fold)) return false;
        } else if (globMatches(pattern, name, .fold)) found = true;
    }
    return found;
}

const hash_text = std.base64.standard.Encoder.calcSize(HmacSha1.mac_length);

/// `|1|salt|hash`, both of 20 bytes in base64.
fn hashMatches(text: []const u8, name: []const u8) bool {
    if (text.len != 3 + hash_text + 1 + hash_text or !std.mem.startsWith(u8, text, "|1|") or text[3 + hash_text] != '|') return false;
    var salt: [HmacSha1.mac_length]u8 = undefined;
    var hash: [HmacSha1.mac_length]u8 = undefined;
    if (!decode20(&salt, text[3..][0..hash_text]) or !decode20(&hash, text[3 + hash_text + 1 ..])) return false;
    var mac: [HmacSha1.mac_length]u8 = undefined;
    HmacSha1.create(&mac, name, &salt);
    return std.mem.eql(u8, &mac, &hash);
}

/// Without its padding a text of the same length is 21 bytes.
fn decode20(out: *[HmacSha1.mac_length]u8, text: []const u8) bool {
    const decoder = std.base64.standard.Decoder;
    if ((decoder.calcSizeForSlice(text) catch return false) != out.len) return false;
    decoder.decode(out, text) catch return false;
    return true;
}

pub const max_line = max_name + 1 + keys.PublicKey.line_length + 1;

/// A line to add for a host, its end included. With a salt the name is hashed.
pub fn newLine(buf: *[max_line]u8, name: []const u8, key: keys.PublicKey, salt: ?*const [20]u8) error{ BadName, MessageTooLong }![]const u8 {
    // What would be read as something else than a name.
    for (name) |c| if (c <= ' ' or c >= 0x7f or std.mem.indexOfScalar(u8, "*?!,|#@", c) != null) return error.BadName;
    if (name.len == 0) return error.BadName;
    var w: wire.Writer = .init(buf);
    if (salt) |s| {
        var mac: [HmacSha1.mac_length]u8 = undefined;
        HmacSha1.create(&mac, name, s);
        const encoder = std.base64.standard.Encoder;
        try w.bytes("|1|");
        _ = encoder.encode(try w.space(hash_text), s);
        try w.byte('|');
        _ = encoder.encode(try w.space(hash_text), &mac);
    } else try w.bytes(name);
    try w.byte(' ');
    try w.bytes(&key.line());
    try w.byte('\n');
    return w.written();
}
