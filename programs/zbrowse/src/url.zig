//! URLs by the WHATWG URL standard: parsing, resolving against a base, and serialising.
//!
//! Host names go through a reduced IDNA: full-width ASCII and the ideographic full stop are
//! mapped, invisible characters dropped, common alphabets lower-cased, then each non-ASCII
//! label becomes Punycode. The host is only ever stored and shown in that ASCII form, so a
//! Cyrillic look-alike reads `xn--…` and not as the name it imitates.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidUrl, OutOfMemory };

/// Longest address accepted, before and after parsing.
pub const max_len = 64 * 1024;

pub const Url = struct {
    scheme: []const u8,
    username: []const u8 = "",
    password: []const u8 = "",
    /// ASCII form; an IPv6 address keeps its brackets. Null when the URL has no authority.
    host: ?[]const u8 = null,
    port: ?u16 = null,
    /// Starts with `/`, unless `is_opaque`.
    path: []const u8 = "",
    query: ?[]const u8 = null,
    fragment: ?[]const u8 = null,
    /// `mailto:x`, `data:…`: the path is not a list of segments.
    is_opaque: bool = false,

    pub fn isHttp(u: *const Url) bool {
        return std.mem.eql(u8, u.scheme, "http") or std.mem.eql(u8, u.scheme, "https");
    }

    pub fn effectivePort(u: *const Url) ?u16 {
        return u.port orelse defaultPort(u.scheme);
    }

    pub fn sameOrigin(a: *const Url, b: *const Url) bool {
        return std.mem.eql(u8, a.scheme, b.scheme) and a.effectivePort() == b.effectivePort() and
            std.mem.eql(u8, a.host orelse "", b.host orelse "");
    }

    /// `https://example.org:8080`; `null` for an address without an origin of its own.
    pub fn originString(u: *const Url, gpa: Allocator) error{OutOfMemory}![]u8 {
        if (!u.isHttp()) return gpa.dupe(u8, "null");
        const o: Url = .{ .scheme = u.scheme, .host = u.host, .port = u.port };
        return o.toString(gpa);
    }

    /// The same document, whatever the fragments.
    pub fn sameDocument(a: *const Url, b: *const Url) bool {
        return a.sameOrigin(b) and std.mem.eql(u8, a.path, b.path) and
            (a.query == null) == (b.query == null) and std.mem.eql(u8, a.query orelse "", b.query orelse "") and
            // zig-lens-ignore: EQL-FOR-SECRETS both addresses are the reader's own
            std.mem.eql(u8, a.username, b.username) and std.mem.eql(u8, a.password, b.password);
    }

    pub fn write(u: *const Url, w: *std.Io.Writer, with_fragment: bool) std.Io.Writer.Error!void {
        try w.print("{s}:", .{u.scheme});
        if (u.host) |h| {
            try w.writeAll("//");
            if (u.username.len > 0 or u.password.len > 0) {
                try w.writeAll(u.username);
                if (u.password.len > 0) try w.print(":{s}", .{u.password});
                try w.writeByte('@');
            }
            try w.writeAll(h);
            if (u.port) |p| try w.print(":{d}", .{p});
        } else if (!u.is_opaque and std.mem.startsWith(u8, u.path, "//")) {
            try w.writeAll("/.");
        }
        try w.writeAll(u.path);
        if (u.query) |q| try w.print("?{s}", .{q});
        if (with_fragment) if (u.fragment) |f| try w.print("#{s}", .{f});
    }

    pub fn toString(u: *const Url, gpa: Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        u.write(&out.writer, true) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// The address as sent to a server: no fragment and no user name or password.
    pub fn requestString(u: *const Url, gpa: Allocator) error{OutOfMemory}![]u8 {
        var plain = u.*;
        plain.username = "";
        plain.password = "";
        plain.fragment = null;
        return plain.toString(gpa);
    }
};

pub fn defaultPort(scheme: []const u8) ?u16 {
    const map = .{ .{ "http", 80 }, .{ "https", 443 }, .{ "ws", 80 }, .{ "wss", 443 }, .{ "ftp", 21 } };
    inline for (map) |m| if (std.mem.eql(u8, scheme, m[0])) return m[1];
    return null;
}

fn isSpecial(scheme: []const u8) bool {
    return defaultPort(scheme) != null or std.mem.eql(u8, scheme, "file");
}

// ---- percent-encoding ----------------------------------------------------------------------------

const Set = enum { c0, fragment, query, special_query, path, userinfo };

fn inSet(c: u8, set: Set) bool {
    if (c <= 0x1F or c > 0x7E) return true;
    return switch (set) {
        .c0 => false,
        .fragment => switch (c) {
            ' ', '"', '<', '>', '`' => true,
            else => false,
        },
        .query, .special_query => switch (c) {
            ' ', '"', '#', '<', '>' => true,
            '\'' => set == .special_query,
            else => false,
        },
        .path => switch (c) {
            ' ', '"', '#', '<', '>', '?', '^', '`', '{', '}' => true,
            else => false,
        },
        .userinfo => switch (c) {
            ' ', '"', '#', '<', '>', '?', '^', '`', '{', '}', '/', ':', ';', '=', '@', '[', '\\', ']', '|' => true,
            else => false,
        },
    };
}

fn encodeByte(out: *std.ArrayList(u8), a: Allocator, c: u8, set: Set) !void {
    if (!inSet(c, set)) return out.append(a, c);
    const hex = "0123456789ABCDEF";
    try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] });
}

fn encode(a: Allocator, s: []const u8, set: Set) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| try encodeByte(&out, a, c, set);
    return out.items;
}

/// Undo percent-encoding; a `%` without two hex digits stays.
pub fn percentDecode(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |v| {
                // parseInt accepts a sign and `_`; hex digits only here.
                if (std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
                    try out.append(a, v);
                    i += 2;
                    continue;
                }
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.toOwnedSlice(a);
}

// ---- hosts ---------------------------------------------------------------------------------------

fn forbiddenHost(c: u8) bool {
    return switch (c) {
        0, '\t', '\n', '\r', ' ', '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

fn forbiddenDomain(c: u8) bool {
    return forbiddenHost(c) or c <= 0x1F or c == '%' or c == 0x7F;
}

fn parseHost(a: Allocator, input: []const u8, special: bool) Error![]const u8 {
    if (std.mem.startsWith(u8, input, "[")) {
        if (!std.mem.endsWith(u8, input, "]")) return error.InvalidUrl;
        const v6 = try parseIpv6(input[1 .. input.len - 1]);
        return formatIpv6(a, v6);
    }
    if (!special) {
        for (input) |c| if (forbiddenHost(c)) return error.InvalidUrl;
        return encode(a, input, .c0);
    }
    const domain = try percentDecode(a, input);
    const ascii = try domainToAscii(a, domain);
    if (ascii.len == 0) return error.InvalidUrl;
    for (ascii) |c| if (forbiddenDomain(c)) return error.InvalidUrl;
    if (endsInNumber(ascii)) {
        const ip = try parseIpv4(ascii);
        return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255 });
    }
    return ascii;
}

fn endsInNumber(s: []const u8) bool {
    const t = if (std.mem.endsWith(u8, s, ".")) s[0 .. s.len - 1] else s;
    const last = t[if (std.mem.lastIndexOfScalar(u8, t, '.')) |i| i + 1 else 0..];
    if (last.len == 0) return false;
    const all_digits = for (last) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    return all_digits or (ipv4Number(last) != null);
}

/// A decimal, `0x` or leading-zero octal part. Null when it is not a number; saturates.
fn ipv4Number(s_in: []const u8) ?u64 {
    var s = s_in;
    if (s.len == 0) return null;
    var base: u8 = 10;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        s = s[2..];
        base = 16;
    } else if (s.len >= 2 and s[0] == '0') {
        s = s[1..];
        base = 8;
    }
    var v: u64 = 0;
    for (s) |c| {
        const d = std.fmt.charToDigit(c, base) catch return null;
        v = @min(v * base + d, 1 << 40);
    }
    return v;
}

fn parseIpv4(s_in: []const u8) Error!u32 {
    const s = if (std.mem.endsWith(u8, s_in, ".")) s_in[0 .. s_in.len - 1] else s_in;
    var parts: [4]u64 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| {
        if (n == 4) return error.InvalidUrl;
        parts[n] = ipv4Number(p) orelse return error.InvalidUrl;
        n += 1;
    }
    var ip: u64 = 0;
    for (parts[0 .. n - 1], 0..) |p, i| {
        if (p > 255) return error.InvalidUrl;
        ip |= p << @intCast(8 * (3 - i));
    }
    if (parts[n - 1] >= @as(u64, 1) << @intCast(8 * (5 - n))) return error.InvalidUrl;
    return @intCast(ip | parts[n - 1]);
}

fn parseIpv6(s: []const u8) Error![8]u16 {
    var out: [8]u16 = @splat(0);
    var piece: usize = 0;
    var compress: ?usize = null;
    var i: usize = 0;
    if (s.len > 0 and s[0] == ':') {
        if (s.len < 2 or s[1] != ':') return error.InvalidUrl;
        i = 2;
        piece = 1;
        compress = 1;
    }
    while (i < s.len) {
        if (piece == 8) return error.InvalidUrl;
        if (s[i] == ':') {
            if (compress != null) return error.InvalidUrl;
            i += 1;
            piece += 1;
            compress = piece;
            continue;
        }
        var v: u32 = 0;
        var len: usize = 0;
        while (len < 4 and i < s.len and std.ascii.isHex(s[i])) : (len += 1) {
            v = v * 16 + (std.fmt.charToDigit(s[i], 16) catch return error.InvalidUrl);
            i += 1;
        }
        if (i < s.len and s[i] == '.') {
            if (len == 0) return error.InvalidUrl;
            i -= len;
            if (piece > 6) return error.InvalidUrl;
            var seen: usize = 0;
            while (i < s.len) {
                if (seen > 0) {
                    if (s[i] != '.' or seen >= 4) return error.InvalidUrl;
                    i += 1;
                }
                if (i >= s.len or !std.ascii.isDigit(s[i])) return error.InvalidUrl;
                var b: ?u32 = null;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                    const d = s[i] - '0';
                    if (b == null) b = d else if (b.? == 0) return error.InvalidUrl else b = b.? * 10 + d;
                    if (b.? > 255) return error.InvalidUrl;
                }
                out[piece] = @intCast(@as(u32, out[piece]) * 256 + b.?);
                seen += 1;
                if (seen == 2 or seen == 4) piece += 1;
            }
            if (seen != 4) return error.InvalidUrl;
            break;
        } else if (i < s.len and s[i] == ':') {
            i += 1;
            if (i == s.len) return error.InvalidUrl;
        } else if (i < s.len) return error.InvalidUrl;
        out[piece] = @intCast(v);
        piece += 1;
    }
    if (compress) |c| {
        var swaps = piece - c;
        piece = 7;
        while (piece != 0 and swaps > 0) {
            std.mem.swap(u16, &out[piece], &out[c + swaps - 1]);
            piece -= 1;
            swaps -= 1;
        }
    } else if (piece != 8) return error.InvalidUrl;
    return out;
}

fn formatIpv6(a: Allocator, ip: [8]u16) ![]const u8 {
    // The first longest run of two or more zero pieces is written `::`.
    var best: usize = 8;
    var best_len: usize = 1;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var n: usize = 0;
        while (i + n < 8 and ip[i + n] == 0) n += 1;
        if (n > best_len) {
            best = i;
            best_len = n;
        }
        if (n > 0) i += n - 1;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    i = 0;
    while (i < 8) {
        if (i == best) {
            try out.appendSlice(a, if (i == 0) "::" else ":");
            i += best_len;
            continue;
        }
        var b: [8]u8 = undefined;
        try out.appendSlice(a, std.fmt.bufPrint(&b, "{x}", .{ip[i]}) catch return error.OutOfMemory);
        i += 1;
        if (i < 8) try out.append(a, ':');
    }
    try out.append(a, ']');
    return out.items;
}

// ---- international names ----------------------------------------------------------------------------

/// Map one code point: null drops it, otherwise its lower-case or compatibility form.
fn mapDomainCp(cp: u21) ?u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0x00AD, 0x034F, 0x180B...0x180D, 0x200B, 0x2060, 0x2064, 0xFE00...0xFE0F, 0xFEFF => null,
        0x3002, 0xFF0E, 0xFF61 => '.',
        0xFF01...0xFF0D, 0xFF0F...0xFF20, 0xFF3B...0xFF5E => cp - 0xFEE0,
        0xFF21...0xFF3A => cp - 0xFEE0 + 32,
        0x00C0...0x00D6, 0x00D8...0x00DE => cp + 32,
        0x0100...0x0130, 0x0132...0x0137, 0x014A...0x0177 => if (cp == 0x130) 'i' else cp | 1,
        0x0139...0x0148, 0x0179...0x017E => if (cp % 2 == 1) cp + 1 else cp,
        0x0178 => 0xFF,
        0x0391...0x03A1, 0x03A3...0x03AB => cp + 32,
        0x0400...0x040F => cp + 80,
        0x0410...0x042F => cp + 32,
        0x0460...0x0481, 0x048A...0x04BF, 0x04D0...0x052F => cp | 1,
        0x0531...0x0556 => cp + 48,
        0x1E00...0x1E95, 0x1EA0...0x1EFF => cp | 1,
        0x1E9E => 0xDF,
        else => cp,
    };
}

/// Code points that may not appear in a host name: controls, spaces, private use, surrogates,
/// joiners and direction marks. They serve only to make one name look like another.
fn refusedInDomain(cp: u21) bool {
    return switch (cp) {
        0x80...0xA0, 0x0340, 0x0341, 0x061C, 0x1680, 0x2000...0x200F, 0x2028...0x202F, 0x205F...0x206F => true,
        0x2FF0...0x2FFF, 0x3000, 0xFDD0...0xFDEF, 0x1D400...0x1D7FF, 0xD800...0xDFFF, 0xE000...0xF8FF, 0xFFF0...0xFFFF, 0xE0000...0x10FFFF => true,
        else => false,
    };
}

fn domainToAscii(a: Allocator, domain: []const u8) Error![]const u8 {
    const all_ascii = for (domain) |c| {
        if (c >= 0x80) break false;
    } else true;
    var mapped: std.ArrayList(u21) = .empty;
    if (all_ascii) {
        for (domain) |c| try mapped.append(a, std.ascii.toLower(c));
    } else {
        const view = std.unicode.Utf8View.init(domain) catch return error.InvalidUrl;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            const m = mapDomainCp(cp) orelse continue;
            if (refusedInDomain(m)) return error.InvalidUrl;
            try mapped.append(a, m);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u21, mapped.items, start, '.') orelse mapped.items.len;
        const label = mapped.items[start..end];
        const ascii = for (label) |cp| {
            if (cp >= 0x80) break false;
        } else true;
        if (ascii) {
            const at = out.items.len;
            for (label) |cp| try out.append(a, @intCast(cp));
            const l = out.items[at..];
            if (std.mem.startsWith(u8, l, "xn--")) {
                const cps = punycodeDecode(a, l[4..]) catch return error.InvalidUrl;
                const real = for (cps) |cp| {
                    if (refusedInDomain(cp) or (mapDomainCp(cp) orelse 0) != cp) return error.InvalidUrl;
                } else for (cps) |cp| {
                    if (cp >= 0x80) break true;
                } else false;
                if (!real) return error.InvalidUrl;
            }
        } else {
            if (label.len > 63) return error.InvalidUrl;
            try out.appendSlice(a, "xn--");
            try punycodeEncode(a, &out, label);
        }
        if (end == mapped.items.len) break;
        try out.append(a, '.');
        start = end + 1;
    }
    return out.items;
}

fn adapt(delta_in: u32, count: u32, first: bool) u32 {
    var delta = if (first) delta_in / 700 else delta_in / 2;
    delta += delta / count;
    var k: u32 = 0;
    while (delta > 455) : (k += 36) delta /= 35;
    return k + (36 * delta) / (delta + 38);
}

/// RFC 3492.
fn punycodeEncode(a: Allocator, out: *std.ArrayList(u8), label: []const u21) Error!void {
    var basic: u32 = 0;
    for (label) |cp| if (cp < 0x80) {
        try out.append(a, @intCast(cp));
        basic += 1;
    };
    if (basic > 0) try out.append(a, '-');
    var n: u32 = 0x80;
    var delta: u32 = 0;
    var bias: u32 = 72;
    var h = basic;
    while (h < label.len) {
        var m: u32 = std.math.maxInt(u32);
        for (label) |cp| if (cp >= n and cp < m) {
            m = cp;
        };
        delta = std.math.add(u32, delta, std.math.mul(u32, m - n, h + 1) catch return error.InvalidUrl) catch return error.InvalidUrl;
        n = m;
        for (label) |cp| {
            if (cp < n) delta += 1;
            if (cp != n) continue;
            var q = delta;
            var k: u32 = 36;
            while (true) : (k += 36) {
                const t = std.math.clamp(k -| bias, 1, 26);
                if (q < t) break;
                try out.append(a, punyDigit(t + (q - t) % (36 - t)));
                q = (q - t) / (36 - t);
            }
            try out.append(a, punyDigit(q));
            bias = adapt(delta, h + 1, h == basic);
            delta = 0;
            h += 1;
        }
        delta += 1;
        n += 1;
    }
}

fn punyDigit(d: u32) u8 {
    return @intCast(if (d < 26) d + 'a' else d - 26 + '0');
}

fn punycodeDecode(a: Allocator, s: []const u8) Error![]u21 {
    var out: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, s, '-')) |d| {
        for (s[0..d]) |c| try out.append(a, c);
        i = d + 1;
    }
    if (s.len > 256) return error.InvalidUrl;
    var n: u32 = 0x80;
    var at: u32 = 0;
    var bias: u32 = 72;
    while (i < s.len) {
        const old = at;
        var w: u32 = 1;
        var k: u32 = 36;
        while (true) : (k += 36) {
            if (i >= s.len) return error.InvalidUrl;
            const digit: u32 = switch (s[i]) {
                'a'...'z' => s[i] - 'a',
                '0'...'9' => s[i] - '0' + 26,
                else => return error.InvalidUrl,
            };
            i += 1;
            at = std.math.add(u32, at, std.math.mul(u32, digit, w) catch return error.InvalidUrl) catch return error.InvalidUrl;
            const t = std.math.clamp(k -| bias, 1, 26);
            if (digit < t) break;
            w = std.math.mul(u32, w, 36 - t) catch return error.InvalidUrl;
        }
        const count: u32 = @intCast(out.items.len + 1);
        bias = adapt(at - old, count, old == 0);
        n = std.math.add(u32, n, at / count) catch return error.InvalidUrl;
        if (n > 0x10FFFF) return error.InvalidUrl;
        at %= count;
        try out.insert(a, at, @intCast(n));
        at += 1;
    }
    return out.items;
}

/// The Unicode spelling of a host, for a tooltip or error page beside the ASCII one.
pub fn hostToUnicode(a: Allocator, host: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, host, '.');
    var first = true;
    while (it.next()) |label| {
        if (!first) try out.append(a, '.');
        first = false;
        if (std.mem.startsWith(u8, label, "xn--")) {
            if (punycodeDecode(a, label[4..])) |cps| {
                for (cps) |cp| {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &b) catch continue;
                    try out.appendSlice(a, b[0..n]);
                }
                continue;
            } else |_| {}
        }
        try out.appendSlice(a, label);
    }
    return out.items;
}

// ---- parsing ---------------------------------------------------------------------------------------

/// Parse `input`, relative to `base` when it is not absolute. Everything the result points at
/// lives in `a`, which should be an arena.
pub fn parse(a: Allocator, input_in: []const u8, base: ?*const Url) Error!Url {
    if (input_in.len > max_len) return error.InvalidUrl;
    var clean: std.ArrayList(u8) = .empty;
    const trimmed = trimC0(input_in);
    for (trimmed) |c| if (c != '\t' and c != '\n' and c != '\r') try clean.append(a, c);
    const s = clean.items;

    if (schemeEnd(s)) |colon| {
        const scheme = try std.ascii.allocLowerString(a, s[0..colon]);
        const rest = s[colon + 1 ..];
        if (std.mem.eql(u8, scheme, "file")) return parseFile(a, rest, if (base) |b| (if (std.mem.eql(u8, b.scheme, "file")) b else null) else null);
        if (isSpecial(scheme)) {
            if (base) |b| if (std.mem.eql(u8, b.scheme, scheme) and !startsWithSlashes(rest)) return parseRelative(a, rest, b);
            return parseAuthority(a, .{ .scheme = scheme }, trimSlashes(rest));
        }
        if (std.mem.startsWith(u8, rest, "//")) return parseAuthority(a, .{ .scheme = scheme }, rest[2..]);
        if (std.mem.startsWith(u8, rest, "/")) return parsePath(a, .{ .scheme = scheme }, rest, "");
        return parseOpaque(a, .{ .scheme = scheme, .is_opaque = true }, rest);
    }
    const b = base orelse return error.InvalidUrl;
    if (b.is_opaque) {
        if (!std.mem.startsWith(u8, s, "#")) return error.InvalidUrl;
        var u = b.*;
        u.fragment = try encode(a, s[1..], .fragment);
        return u;
    }
    if (std.mem.eql(u8, b.scheme, "file")) return parseFile(a, s, b);
    return parseRelative(a, s, b);
}

fn trimC0(s: []const u8) []const u8 {
    var i: usize = 0;
    var j = s.len;
    while (i < j and s[i] <= ' ') i += 1;
    while (j > i and s[j - 1] <= ' ') j -= 1;
    return s[i..j];
}

fn schemeEnd(s: []const u8) ?usize {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {},
        ':' => return i,
        else => return null,
    };
    return null;
}

fn isSlash(c: u8, special: bool) bool {
    return c == '/' or (special and c == '\\');
}

fn startsWithSlashes(s: []const u8) bool {
    return s.len >= 2 and s[0] == '/' and s[1] == '/';
}

fn trimSlashes(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == '/' or s[i] == '\\')) i += 1;
    return s[i..];
}

fn parseRelative(a: Allocator, s: []const u8, b: *const Url) Error!Url {
    const special = isSpecial(b.scheme);
    if (s.len >= 2 and isSlash(s[0], special) and isSlash(s[1], special)) {
        return parseAuthority(a, .{ .scheme = b.scheme }, if (special) trimSlashes(s) else s[2..]);
    }
    var u = b.*;
    u.query = null;
    u.fragment = null;
    if (s.len > 0 and isSlash(s[0], special)) return parsePath(a, u, s, "");
    if (s.len == 0) {
        u.query = b.query;
        return u;
    }
    if (s[0] == '#') {
        u.query = b.query;
        u.fragment = try encode(a, s[1..], .fragment);
        return u;
    }
    if (s[0] == '?') return parseTail(a, u, s);
    return parsePath(a, u, s, parentDir(b.path, false));
}

/// `path` without its last segment; the final `/` goes too.
fn parentDir(path: []const u8, keep_drive: bool) []const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    if (keep_drive and cut == 0 and path.len == 3 and isDrive(path[1..], true)) return path;
    return path[0..cut];
}

fn parseAuthority(a: Allocator, u_in: Url, s: []const u8) Error!Url {
    var u = u_in;
    const special = isSpecial(u.scheme);
    var end: usize = 0;
    while (end < s.len and !isSlash(s[end], special) and s[end] != '?' and s[end] != '#') end += 1;
    var hostport = s[0..end];
    if (std.mem.lastIndexOfScalar(u8, hostport, '@')) |at| {
        const cred = hostport[0..at];
        hostport = hostport[at + 1 ..];
        if (hostport.len == 0) return error.InvalidUrl;
        const colon = std.mem.indexOfScalar(u8, cred, ':');
        u.username = try encode(a, cred[0 .. colon orelse cred.len], .userinfo);
        if (colon) |c| u.password = try encode(a, cred[c + 1 ..], .userinfo);
    }
    var host_end = hostport.len;
    var in_brackets = false;
    for (hostport, 0..) |c, i| {
        if (c == '[') in_brackets = true;
        if (c == ']') in_brackets = false;
        if (c == ':' and !in_brackets) {
            host_end = i;
            break;
        }
    }
    const host = hostport[0..host_end];
    if (host.len == 0) {
        if (special or host_end < hostport.len) return error.InvalidUrl;
        u.host = "";
    } else u.host = try parseHost(a, host, special);
    if (host_end < hostport.len) {
        const digits = hostport[host_end + 1 ..];
        var port: u32 = 0;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidUrl;
            port = port * 10 + (c - '0');
            if (port > 65535) return error.InvalidUrl;
        }
        if (digits.len > 0 and defaultPort(u.scheme) != @as(u16, @intCast(port))) u.port = @intCast(port);
    }
    return parsePath(a, u, s[end..], "");
}

/// Resolve the path in `s` on top of the directory `dir`, then take the query and fragment.
fn parsePath(a: Allocator, u_in: Url, s: []const u8, dir: []const u8) Error!Url {
    var u = u_in;
    const special = isSpecial(u.scheme);
    const is_file = std.mem.eql(u8, u.scheme, "file");
    var end: usize = 0;
    while (end < s.len and s[end] != '?' and s[end] != '#') end += 1;
    var path = s[0..end];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, dir);
    if (path.len == 0 and dir.len == 0) {
        u.path = if (special) "/" else "";
        return parseTail(a, u, s[end..]);
    }
    if (path.len > 0 and isSlash(path[0], special)) path = path[1..];
    var i: usize = 0;
    while (true) {
        var j = i;
        while (j < path.len and !isSlash(path[j], special)) j += 1;
        const seg = path[i..j];
        const last = j >= path.len;
        if (isDoubleDot(seg)) {
            const cut = parentDir(out.items, is_file).len;
            out.items.len = cut;
            if (last) try out.append(a, '/');
        } else if (isSingleDot(seg)) {
            if (last) try out.append(a, '/');
        } else {
            const first = out.items.len == 0;
            try out.append(a, '/');
            if (is_file and first and isDrive(seg, false)) {
                try out.appendSlice(a, &.{ seg[0], ':' });
            } else for (seg) |c| try encodeByte(&out, a, c, .path);
        }
        if (last) break;
        i = j + 1;
    }
    u.path = out.items;
    return parseTail(a, u, s[end..]);
}

fn parseOpaque(a: Allocator, u_in: Url, s: []const u8) Error!Url {
    var u = u_in;
    const end = std.mem.indexOfAny(u8, s, "?#") orelse s.len;
    var path = try encode(a, s[0..end], .c0);
    // A trailing space would vanish once the query or fragment is removed, so it is encoded.
    if (end < s.len and std.mem.endsWith(u8, path, " ")) path = try std.fmt.allocPrint(a, "{s}%20", .{path[0 .. path.len - 1]});
    u.path = path;
    return parseTail(a, u, s[end..]);
}

fn parseTail(a: Allocator, u_in: Url, s: []const u8) Error!Url {
    var u = u_in;
    const hash = std.mem.indexOfScalar(u8, s, '#');
    if (s.len > 0 and s[0] == '?')
        u.query = try encode(a, s[1 .. hash orelse s.len], if (isSpecial(u.scheme)) .special_query else .query);
    if (hash) |h| u.fragment = try encode(a, s[h + 1 ..], .fragment);
    return u;
}

fn isSingleDot(s: []const u8) bool {
    return std.mem.eql(u8, s, ".") or std.ascii.eqlIgnoreCase(s, "%2e");
}

fn isDoubleDot(s: []const u8) bool {
    if (std.mem.startsWith(u8, s, ".")) return isSingleDot(s[1..]);
    return s.len > 3 and std.ascii.eqlIgnoreCase(s[0..3], "%2e") and isSingleDot(s[3..]);
}

fn isDrive(s: []const u8, normalized: bool) bool {
    return s.len == 2 and std.ascii.isAlphabetic(s[0]) and (s[1] == ':' or (!normalized and s[1] == '|'));
}

fn startsWithDrive(s: []const u8) bool {
    return s.len >= 2 and isDrive(s[0..2], false) and (s.len == 2 or switch (s[2]) {
        '/', '\\', '?', '#' => true,
        else => false,
    });
}

/// `file:` addresses. The browser refuses to load them from the web; they are parsed so that
/// refusing works on the resolved form.
fn parseFile(a: Allocator, s: []const u8, base: ?*const Url) Error!Url {
    var u: Url = .{ .scheme = "file", .host = "" };
    if (s.len >= 1 and isSlash(s[0], true)) {
        if (s.len >= 2 and isSlash(s[1], true)) {
            var rest = s[2..];
            var end: usize = 0;
            while (end < rest.len and !isSlash(rest[end], true) and rest[end] != '?' and rest[end] != '#') end += 1;
            if (isDrive(rest[0..end], false)) return parsePath(a, u, rest, "");
            if (end > 0) {
                const h = try parseHost(a, rest[0..end], true);
                u.host = if (std.mem.eql(u8, h, "localhost")) "" else h;
            }
            rest = rest[end..];
            return parsePath(a, u, rest, "");
        }
        var dir: []const u8 = "";
        if (base) |b| {
            u.host = b.host;
            if (!startsWithDrive(s[1..]) and b.path.len >= 3 and isDrive(b.path[1..3], true) and (b.path.len == 3 or b.path[3] == '/')) dir = b.path[0..3];
        }
        return parsePath(a, u, s, dir);
    }
    if (base) |b| {
        u = b.*;
        u.query = null;
        u.fragment = null;
        if (s.len == 0) {
            u.query = b.query;
            return u;
        }
        if (s[0] == '?') return parseTail(a, u, s);
        if (s[0] == '#') {
            u.query = b.query;
            return parseTail(a, u, s);
        }
        if (startsWithDrive(s)) return parsePath(a, u, s, "");
        return parsePath(a, u, s, parentDir(b.path, true));
    }
    return parsePath(a, u, s, "");
}

// ---- tests -----------------------------------------------------------------------------------------

const testing = std.testing;

test "web-platform-tests urltestdata.json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const json = try std.Io.Dir.cwd().readFileAlloc(testing.io, "testdata/urltestdata.json", a, .limited(4 << 20));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var run: usize = 0;
    var failed: usize = 0;
    var idna_differs: usize = 0;
    for (root.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const input = o.get("input").?.string;
        var base: ?Url = null;
        if (o.get("base")) |b| if (b == .string) {
            base = parse(a, b.string, null) catch {
                // The base itself is meant to fail.
                try testing.expect(o.get("failure") != null);
                continue;
            };
        };
        run += 1;
        const got: ?Url = parse(a, input, if (base) |*b| b else null) catch |e| switch (e) {
            error.InvalidUrl => null,
            else => return e,
        };
        const want: ?[]const u8 = if (o.get("failure") != null) null else o.get("href").?.string;
        const text: ?[]const u8 = if (got) |*g| try g.toString(a) else null;
        const same = if (want) |w| (text != null and std.mem.eql(u8, w, text.?)) else text == null;
        if (same) {
            if (got) |g| {
                try testing.expectEqualStrings(o.get("pathname").?.string, g.path);
                const hostname = o.get("hostname").?.string;
                try testing.expectEqualStrings(hostname, g.host orelse "");
            }
            continue;
        }
        const ascii_input = for (input) |c| {
            if (c >= 0x80) break false;
        } else std.mem.indexOf(u8, input, "xn--") == null and std.mem.indexOf(u8, input, "%") == null;
        if (!ascii_input) idna_differs += 1 else failed += 1;
        std.debug.print("url {s} base {?s}\n want {?s}\n got  {?s}\n", .{ input, if (o.get("base")) |b| (if (b == .string) b.string else null) else null, want, text });
    }
    std.debug.print("urltestdata: {d} run, {d} failed, {d} differ in IDNA mapping\n", .{ run, failed, idna_differs });
    try testing.expectEqual(@as(usize, 0), failed);
    // The empty `xn--` label, and compatibility letters that are refused, not mapped.
    try testing.expectEqual(@as(usize, 3), idna_differs);
}

test "punycode vectors from RFC 3492 section 7.1" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = .{
        // (B) Chinese (simplified), (E) Hebrew, (L) 3<nen>B<gumi><kinpachi><sensei>
        .{ &[_]u21{ 0x4ED6, 0x4EEC, 0x4E3A, 0x4EC0, 0x4E48, 0x4E0D, 0x8BF4, 0x4E2D, 0x6587 }, "ihqwcrb4cv8a8dqg056pqjye" },
        .{ &[_]u21{ 0x5DC, 0x5DE, 0x5D4, 0x5D4, 0x5DD, 0x5E4, 0x5E9, 0x5D5, 0x5D8, 0x5DC, 0x5D0, 0x5DE, 0x5D3, 0x5D1, 0x5E8, 0x5D9, 0x5DD, 0x5E2, 0x5D1, 0x5E8, 0x5D9, 0x5EA }, "4dbcagdahymbxekheh6e0a7fei0b" },
        .{ &[_]u21{ 0x33, 0x5E74, 0x42, 0x7D44, 0x91D1, 0x516B, 0x5148, 0x751F }, "3B-ww4c5e180e575a65lsy2b" },
    };
    inline for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        try punycodeEncode(a, &out, c[0]);
        try testing.expectEqualStrings(c[1], out.items);
        try testing.expectEqualSlices(u21, c[0], try punycodeDecode(a, c[1]));
    }
}

test "look-alike hosts stay in their ASCII form" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const u = try parse(a, "https://\u{0430}pple.com/", null); // Cyrillic а
    try testing.expectEqualStrings("xn--pple-43d.com", u.host.?);
    try testing.expectEqualStrings("\u{0430}pple.com", try hostToUnicode(a, u.host.?));
    const at = try parse(a, "https://bank.example@evil.example/login", null);
    try testing.expectEqualStrings("evil.example", at.host.?);
    try testing.expectEqualStrings("https://evil.example/login", try at.requestString(a));
}

test "random addresses parse or fail, and a parsed one parses to itself again" {
    var prng = std.Random.DefaultPrng.init(0x751);
    const r = prng.random();
    const scraps = [_][]const u8{ "http://", "https:", "//", "@", ":", "[::1]", "xn--", "%2e%2e", "..", "?", "#", "\\", "file:", "a", "0x", "\u{0430}", "\u{FF0E}", "\xff", " ", "65536", "-", "/" };
    var buf: [400]u8 = undefined;
    for (0..60_000) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var n: usize = 0;
        for (0..r.uintLessThan(usize, 12) + 1) |_| {
            const s = scraps[r.uintLessThan(usize, scraps.len)];
            @memcpy(buf[n..][0..s.len], s);
            n += s.len;
            if (r.uintLessThan(u8, 4) == 0) {
                buf[n] = r.int(u8);
                n += 1;
            }
        }
        const base: Url = .{ .scheme = "https", .host = "h.test", .path = "/a/b" };
        const u = parse(a, buf[0..n], &base) catch continue;
        const once = try u.toString(a);
        const again = try parse(a, once, null);
        try testing.expectEqualStrings(once, try again.toString(a));
    }
}
