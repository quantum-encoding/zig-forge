//! SPF, RFC 7208: may this address send mail for this domain?

const std = @import("std");
const Allocator = std.mem.Allocator;
const dns = @import("dns.zig");
const text = @import("text.zig");

pub const Status = enum { none, neutral, pass, fail, softfail, temperror, permerror };

pub const Ip = union(enum) {
    v4: [4]u8,
    v6: [16]u8,

    /// An IPv4 address inside IPv6 (::ffff:0:0/96) counts as IPv4.
    pub fn from16(b: [16]u8) Ip {
        if (std.mem.startsWith(u8, &b, &(@as([10]u8, @splat(0)) ++ .{ 0xff, 0xff }))) return .{ .v4 = b[12..16].* };
        return .{ .v6 = b };
    }

    pub fn parse(s: []const u8) error{BadIp}!Ip {
        if (parse4(s)) |b| return .{ .v4 = b };
        return from16(parse6(s) orelse return error.BadIp);
    }

    /// RFC 5952.
    pub fn format(ip: Ip, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const b = switch (ip) {
            .v4 => |b| return w.print("{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }),
            .v6 => |b| b,
        };
        var best: usize = 8;
        var best_len: usize = 1; // a single zero group is written out
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            const start = i;
            while (i < 8 and b[2 * i] == 0 and b[2 * i + 1] == 0) i += 1;
            if (i - start > best_len) {
                best = start;
                best_len = i - start;
            }
        }
        i = 0;
        while (i < 8) {
            if (i == best) {
                try w.writeAll("::");
                i += best_len;
                continue;
            }
            if (i != 0 and i != best + best_len) try w.writeByte(':');
            try w.print("{x}", .{std.mem.readInt(u16, b[2 * i ..][0..2], .big)});
            i += 1;
        }
    }
};

fn parse4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&out) |*o| o.* = @intCast(decimal(it.next() orelse return null, 255) orelse return null);
    return if (it.next() == null) out else null;
}

fn parse6(s: []const u8) ?[16]u8 {
    var out: [16]u8 = @splat(0);
    var n: usize = 0;
    var gap: ?usize = null;
    var rest = s;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
    }
    while (rest.len != 0) {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        if (end == rest.len and std.mem.indexOfScalar(u8, part, '.') != null) {
            if (n > 12) return null;
            out[n..][0..4].* = parse4(part) orelse return null;
            n += 4;
            break;
        }
        if (part.len == 0 or part.len > 4 or n == 16) return null;
        var v: u16 = 0;
        for (part) |c| v = v << 4 | (std.fmt.charToDigit(c, 16) catch return null);
        std.mem.writeInt(u16, out[n..][0..2], v, .big);
        n += 2;
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
        if (rest.len == 0) return null;
        if (rest[0] == ':') {
            if (gap != null) return null;
            gap = n;
            rest = rest[1..];
        }
    }
    const g = gap orelse return if (n == 16) out else null;
    if (n == 16) return null;
    std.mem.copyBackwards(u8, out[16 - (n - g) ..], out[g..n]);
    @memset(out[g .. 16 - (n - g)], 0);
    return out;
}

/// Without leading zeros.
fn decimal(s: []const u8, max: u32) ?u32 {
    if (s.len == 0 or s.len > 3 or s.len > 1 and s[0] == '0') return null;
    var v: u32 = 0;
    for (s) |c| v = v * 10 + (std.fmt.charToDigit(c, 10) catch return null);
    return if (v <= max) v else null;
}

pub const Query = struct {
    ip: Ip,
    /// What the client said in HELO or EHLO.
    helo: []const u8,
    /// The address in MAIL FROM. Empty for "<>", and then `helo` is what is checked.
    mail_from: []const u8 = "",
    /// This host's name, for explanations.
    receiver: []const u8 = "unknown",
    /// Unix time, for explanations.
    now: i64 = 0,
};

pub const Result = struct {
    status: Status,
    /// The one that was checked; empty if there is none.
    domain: []const u8 = "",
    /// For `fail`, if the domain has one. Printable ASCII, written by a stranger.
    explanation: ?[]const u8 = null,
};

/// Of terms that ask the DNS, section 4.6.4.
const max_lookups = 10;
const max_void_lookups = 2;
/// Of address records for one mx or ptr.
const max_hosts = 10;
const max_expanded = 1 << 16;

/// Use an arena. No more than 11 records, 10 terms with lookups and 10 hosts for each are asked for.
pub fn check(a: Allocator, resolver: dns.Resolver, q: Query) Allocator.Error!Result {
    const at = std.mem.lastIndexOfScalar(u8, q.mail_from, '@');
    var domain = if (q.mail_from.len == 0) q.helo else if (at) |i| q.mail_from[i + 1 ..] else q.mail_from;
    const local = if (at) |i| (if (i == 0) "postmaster" else q.mail_from[0..i]) else "postmaster";
    domain = withoutDot(domain);
    if (!isDomain(domain)) return .{ .status = .none };
    var c: Checker = .{ .a = a, .resolver = resolver, .q = q, .local = local, .origin = domain };
    const status = c.host(domain, false) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TempError => .temperror,
        error.PermError => .permerror,
    };
    return .{ .status = status, .domain = domain, .explanation = if (status == .fail) c.explanation else null };
}

fn withoutDot(s: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, s, ".")) s[0 .. s.len - 1] else s;
}

fn isDomain(s: []const u8) bool {
    return dns.isName(s) and std.mem.indexOfScalar(u8, s, '.') != null and s[0] != '[';
}

const Mechanism = enum { all, include, a, mx, ptr, ip4, ip6, exists };

const Term = struct {
    kind: Mechanism,
    qualifier: Status,
    /// Not expanded.
    domain: ?[]const u8 = null,
    network: Ip = undefined,
    prefix4: u8 = 32,
    prefix6: u8 = 128,
};

const Record = struct {
    terms: []const Term,
    redirect: ?[]const u8 = null,
    exp: ?[]const u8 = null,

    /// `s` is what follows the version.
    fn parse(a: Allocator, s: []const u8) (Allocator.Error || error{PermError})!Record {
        var terms: std.ArrayList(Term) = .empty;
        var r: Record = .{ .terms = &.{} };
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |t| {
            const end = std.mem.indexOfAny(u8, t, "=:/") orelse t.len;
            if (end != t.len and t[end] == '=') {
                const name = t[0..end];
                const value = t[end + 1 ..];
                if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return error.PermError;
                for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.PermError;
                const known = if (std.ascii.eqlIgnoreCase(name, "redirect")) &r.redirect else if (std.ascii.eqlIgnoreCase(name, "exp")) &r.exp else {
                    _ = try Macros.scan(value, .unknown);
                    continue;
                };
                if (known.* != null) return error.PermError;
                try domainSpec(value);
                known.* = value;
            } else try terms.append(a, try term(t));
        }
        r.terms = terms.items;
        return r;
    }

    fn term(t: []const u8) error{PermError}!Term {
        var s = t;
        const qualifier: Status = switch (s[0]) {
            '-' => .fail,
            '~' => .softfail,
            '?' => .neutral,
            else => .pass,
        };
        if (qualifier != .pass or s[0] == '+') s = s[1..];
        const end = std.mem.indexOfAny(u8, s, ":/") orelse s.len;
        var name: [7]u8 = undefined;
        if (end > name.len) return error.PermError;
        const kind = std.meta.stringToEnum(Mechanism, std.ascii.lowerString(&name, s[0..end])) orelse return error.PermError;
        var out: Term = .{ .kind = kind, .qualifier = qualifier };
        var rest = s[end..];
        switch (kind) {
            .all => return if (rest.len == 0) out else error.PermError,
            .ip4, .ip6 => {
                if (rest.len == 0 or rest[0] != ':') return error.PermError;
                const slash = std.mem.indexOfScalar(u8, rest, '/');
                const address = rest[1 .. slash orelse rest.len];
                const max: u8 = if (kind == .ip4) 32 else 128;
                const n: u8 = if (slash) |i| @intCast(decimal(rest[i + 1 ..], max) orelse return error.PermError) else max;
                if (kind == .ip4) {
                    out.network = .{ .v4 = parse4(address) orelse return error.PermError };
                    out.prefix4 = n;
                } else {
                    out.network = .{ .v6 = parse6(address) orelse return error.PermError };
                    out.prefix6 = n;
                }
                return out;
            },
            .a, .mx => {
                if (cutPrefix(rest, "//")) |x| {
                    out.prefix6 = @intCast(decimal(x[1], 128) orelse return error.PermError);
                    rest = x[0];
                }
                if (cutPrefix(rest, "/")) |x| {
                    out.prefix4 = @intCast(decimal(x[1], 32) orelse return error.PermError);
                    rest = x[0];
                }
            },
            .include, .exists => if (rest.len == 0) return error.PermError,
            .ptr => {},
        }
        if (rest.len == 0) return out;
        if (rest[0] != ':') return error.PermError;
        try domainSpec(rest[1..]);
        out.domain = rest[1..];
        return out;
    }

    /// What is before and after the last `mark`, if only digits follow it.
    fn cutPrefix(s: []const u8, mark: []const u8) ?[2][]const u8 {
        const i = std.mem.lastIndexOf(u8, s, mark) orelse return null;
        const digits = s[i + mark.len ..];
        if (digits.len == 0) return null;
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        return .{ s[0..i], digits };
    }

    fn domainSpec(s: []const u8) error{PermError}!void {
        const tail = try Macros.scan(s, .domain);
        if (tail == s.len) return if (s.len == 0) error.PermError;
        const end = withoutDot(s[tail..]);
        const dot = std.mem.lastIndexOfScalar(u8, end, '.') orelse return error.PermError;
        const label = end[dot + 1 ..];
        if (label.len == 0 or label[0] == '-' or label[label.len - 1] == '-') return error.PermError;
        var digits = true;
        for (label) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return error.PermError;
            if (!std.ascii.isDigit(c)) digits = false;
        }
        if (digits) return error.PermError;
    }
};

const Macros = struct {
    s: []const u8,
    i: usize = 0,

    const Use = enum { domain, unknown, explanation };
    const Item = union(enum) {
        literal: u8,
        macro: struct { letter: u8, digits: usize, reverse: bool, delimiters: []const u8 },
        space,
        url_space,
        percent,
    };

    fn next(m: *Macros, use: Use) error{PermError}!?Item {
        if (m.i == m.s.len) return null;
        const c = m.s[m.i];
        m.i += 1;
        if (c != '%') {
            if (c > ' ' and c < 0x7f or c == ' ' and use == .explanation) return .{ .literal = c };
            return error.PermError;
        }
        if (m.i == m.s.len) return error.PermError;
        m.i += 1;
        switch (m.s[m.i - 1]) {
            '%' => return .percent,
            '_' => return .space,
            '-' => return .url_space,
            '{' => {},
            else => return error.PermError,
        }
        const end = std.mem.indexOfScalarPos(u8, m.s, m.i, '}') orelse return error.PermError;
        const in = m.s[m.i..end];
        m.i = end + 1;
        if (in.len == 0) return error.PermError;
        switch (std.ascii.toLower(in[0])) {
            's', 'l', 'o', 'd', 'i', 'p', 'h', 'v' => {},
            'c', 'r', 't' => if (use == .domain) return error.PermError,
            else => return error.PermError,
        }
        var i: usize = 1;
        var n: usize = 0;
        while (i < in.len and std.ascii.isDigit(in[i])) : (i += 1) n = @min(n * 10 + (in[i] - '0'), 1000);
        if (i > 1 and n == 0) return error.PermError;
        const reverse = i < in.len and (in[i] == 'r' or in[i] == 'R');
        if (reverse) i += 1;
        for (in[i..]) |d| if (std.mem.indexOfScalar(u8, ".-+,/_=", d) == null) return error.PermError;
        return .{ .macro = .{ .letter = in[0], .digits = n, .reverse = reverse, .delimiters = in[i..] } };
    }

    /// Checks everything and returns where the literal text at the end starts.
    fn scan(s: []const u8, use: Use) error{PermError}!usize {
        var m: Macros = .{ .s = s };
        var tail: usize = 0;
        while (try m.next(use)) |item| if (item != .literal) {
            tail = m.i;
        };
        return tail;
    }
};

const Checker = struct {
    a: Allocator,
    resolver: dns.Resolver,
    q: Query,
    local: []const u8,
    origin: []const u8,
    lookups: usize = 0,
    void_lookups: usize = 0,
    validated: ?[]const []const u8 = null,
    explanation: ?[]const u8 = null,

    const Error = error{ OutOfMemory, TempError, PermError };

    fn host(c: *Checker, domain: []const u8, included: bool) Error!Status {
        if (!isDomain(domain)) return .none;
        var found: ?[]const u8 = null;
        for (try c.ask(domain, .txt)) |r| {
            if (r != .txt) continue;
            const s = r.txt;
            if (!std.ascii.startsWithIgnoreCase(s, "v=spf1") or s.len > 6 and s[6] != ' ') continue;
            if (found != null) return error.PermError;
            found = s[6..];
        }
        const record = try Record.parse(c.a, found orelse return .none);
        for (record.terms) |t| {
            if (!try c.matches(t, domain)) continue;
            if (t.qualifier == .fail and !included) if (record.exp) |e| {
                c.explanation = c.explain(e, domain) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
            };
            return t.qualifier;
        }
        const next = record.redirect orelse return .neutral;
        for (record.terms) |t| std.debug.assert(t.kind != .all); // it matches
        try c.count();
        const status = try c.host(try c.target(next, domain), included);
        return if (status == .none) error.PermError else status;
    }

    fn matches(c: *Checker, t: Term, domain: []const u8) Error!bool {
        switch (t.kind) {
            .all => return true,
            .ip4, .ip6 => return c.within(t.network, t),
            else => try c.count(),
        }
        const name = if (t.domain) |d| try c.target(d, domain) else domain;
        switch (t.kind) {
            .include => return switch (try c.host(name, true)) {
                .pass => true,
                .none => error.PermError,
                else => false,
            },
            .a => {
                const records = try c.ask(name, c.kind());
                try c.countVoid(records);
                return c.anyWithin(records, t);
            },
            .mx => {
                const records = try c.ask(name, .mx);
                try c.countVoid(records);
                if (records.len > max_hosts) return error.PermError;
                for (records) |r| if (r == .mx and c.anyWithin(try c.ask(withoutDot(r.mx.host), c.kind()), t)) return true;
                return false;
            },
            .exists => {
                const records = try c.ask(name, .a);
                try c.countVoid(records);
                return records.len != 0;
            },
            .ptr => {
                for (try c.names()) |n| if (dns.isWithin(n, name)) return true;
                return false;
            },
            .all, .ip4, .ip6 => unreachable,
        }
    }

    fn kind(c: *const Checker) dns.Type {
        return if (c.q.ip == .v4) .a else .aaaa;
    }

    fn count(c: *Checker) error{PermError}!void {
        c.lookups += 1;
        if (c.lookups > max_lookups) return error.PermError;
    }

    fn countVoid(c: *Checker, records: []const dns.Record) error{PermError}!void {
        c.void_lookups += @intFromBool(records.len == 0);
        if (c.void_lookups > max_void_lookups) return error.PermError;
    }

    fn ask(c: *Checker, name: []const u8, t: dns.Type) Error![]const dns.Record {
        const answer = c.resolver.query(c.a, name, t) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.TempError;
        return switch (answer) {
            .no_name => &.{},
            .records => |r| r,
        };
    }

    fn anyWithin(c: *const Checker, records: []const dns.Record, t: Term) bool {
        for (records) |r| if (switch (r) {
            .a => |b| c.within(.{ .v4 = b }, t),
            .aaaa => |b| c.within(.{ .v6 = b }, t),
            else => false,
        }) return true;
        return false;
    }

    fn within(c: *const Checker, network: Ip, t: Term) bool {
        return switch (network) {
            .v4 => |n| c.q.ip == .v4 and samePrefix(&n, &c.q.ip.v4, t.prefix4),
            .v6 => |n| c.q.ip == .v6 and samePrefix(&n, &c.q.ip.v6, t.prefix6),
        };
    }

    fn samePrefix(x: []const u8, y: []const u8, bits: usize) bool {
        for (x, y, 0..) |p, r, i| {
            const left = bits -| i * 8;
            if (left == 0) return true;
            const mask: u8 = if (left >= 8) 0xff else @truncate(@as(u16, 0xff00) >> @intCast(left));
            if ((p ^ r) & mask != 0) return false;
        }
        return true;
    }

    /// The names of the client whose addresses lead back to it, section 5.5.
    fn names(c: *Checker) Error![]const []const u8 {
        if (c.validated) |v| return v;
        var out: std.ArrayList([]const u8) = .empty;
        const reversed = try c.value('i', "");
        const name = try c.join(reversed, 0, true, ".");
        const zone = if (c.q.ip == .v4) ".in-addr.arpa" else ".ip6.arpa";
        const records = c.ask(try std.mem.concat(c.a, u8, &.{ name, zone }), .ptr) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => &.{},
        };
        for (records[0..@min(records.len, max_hosts)]) |r| {
            if (r != .ptr) continue;
            const n = withoutDot(r.ptr);
            const addresses = c.ask(n, c.kind()) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (c.anyWithin(addresses, .{ .kind = .ptr, .qualifier = .pass })) try out.append(c.a, n);
        }
        c.validated = out.items;
        return out.items;
    }

    /// A domain-spec expanded, cut to what fits in a name.
    fn target(c: *Checker, spec: []const u8, domain: []const u8) Error![]const u8 {
        var s = withoutDot(try c.expand(spec, domain, .domain));
        while (s.len > 253) s = s[(std.mem.indexOfScalar(u8, s, '.') orelse return "") + 1 ..];
        return s;
    }

    fn explain(c: *Checker, spec: []const u8, domain: []const u8) Error!?[]const u8 {
        const records = try c.ask(try c.target(spec, domain), .txt);
        if (records.len != 1 or records[0] != .txt) return null;
        const s = try c.expand(records[0].txt, domain, .explanation);
        // Addresses and names from the session may hold anything.
        for (s) |b| if (b < ' ' or b >= 0x7f) return null;
        return s;
    }

    fn expand(c: *Checker, s: []const u8, domain: []const u8, use: Macros.Use) Error![]const u8 {
        var out: text.List = .empty;
        var m: Macros = .{ .s = s };
        while (try m.next(use)) |item| {
            if (out.items.len > max_expanded) return error.PermError;
            switch (item) {
                .literal => |b| try out.append(c.a, b),
                .percent => try out.append(c.a, '%'),
                .space => try out.append(c.a, ' '),
                .url_space => try out.appendSlice(c.a, "%20"),
                .macro => |x| {
                    var v = try c.value(std.ascii.toLower(x.letter), domain);
                    if (x.digits != 0 or x.reverse or x.delimiters.len != 0) v = try c.join(v, x.digits, x.reverse, if (x.delimiters.len == 0) "." else x.delimiters);
                    if (std.ascii.isLower(x.letter)) try out.appendSlice(c.a, v) else for (v) |b| switch (b) {
                        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => try out.append(c.a, b),
                        else => try out.print(c.a, "%{X:0>2}", .{b}),
                    };
                },
            }
        }
        return out.items;
    }

    fn join(c: *Checker, v: []const u8, digits: usize, reverse: bool, delimiters: []const u8) Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitAny(u8, v, delimiters);
        while (it.next()) |p| try parts.append(c.a, p);
        if (reverse) std.mem.reverse([]const u8, parts.items);
        const n = parts.items.len;
        return std.mem.join(c.a, ".", parts.items[if (digits == 0 or digits > n) 0 else n - digits..]);
    }

    fn value(c: *Checker, letter: u8, domain: []const u8) Error![]const u8 {
        return switch (letter) {
            's' => std.mem.concat(c.a, u8, &.{ c.local, "@", c.origin }),
            'l' => c.local,
            'o' => c.origin,
            'd' => domain,
            'h' => c.q.helo,
            'v' => if (c.q.ip == .v4) "in-addr" else "ip6",
            'r' => c.q.receiver,
            't' => std.fmt.allocPrint(c.a, "{d}", .{c.q.now}),
            'c' => std.fmt.allocPrint(c.a, "{f}", .{c.q.ip}),
            'i' => {
                if (c.q.ip == .v4) return std.fmt.allocPrint(c.a, "{f}", .{c.q.ip});
                const out = try c.a.alloc(u8, 63);
                const hex = "0123456789abcdef";
                for (c.q.ip.v6, 0..) |b, i| {
                    out[4 * i] = hex[b >> 4];
                    out[4 * i + 1] = '.';
                    out[4 * i + 2] = hex[b & 15];
                    if (i != 15) out[4 * i + 3] = '.';
                }
                return out;
            },
            'p' => {
                const all = try c.names();
                for (all) |n| if (std.ascii.eqlIgnoreCase(n, domain)) return n;
                for (all) |n| if (dns.isWithin(n, domain)) return n;
                return if (all.len != 0) all[0] else "unknown";
            },
            else => unreachable, // `Macros` lets no other through
        };
    }
};

test "addresses" {
    const t = std.testing;
    // Examples of RFC 4291 section 2.2 and RFC 5952.
    for ([_][2][]const u8{
        .{ "2001:DB8:0:0:8:800:200C:417A", "2001:db8::8:800:200c:417a" }, .{ "FF01:0:0:0:0:0:0:101", "ff01::101" },
        .{ "0:0:0:0:0:0:0:1", "::1" },                                    .{ "::", "::" },
        .{ "0:0:0:0:0:0:13.1.68.3", "::d01:4403" },                       .{ "::FFFF:129.144.52.38", "129.144.52.38" },
        .{ "2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1" },              .{ "2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1" },
        .{ "2001:0:0:1:0:0:0:1", "2001:0:0:1::1" },                       .{ "1::", "1::" },
        .{ "192.0.2.1", "192.0.2.1" },
    }) |c| {
        var buf: [60]u8 = undefined;
        try t.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{try Ip.parse(c[0])}));
    }
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4.5", "1.2.3.256", "01.2.3.4", ":", ":::", "1:", ":1", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "12345::", "g::", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3", "1:2:3:4:5:6:7::8", "1:2:3:4:5:6:7:8::" }) |bad| try t.expectError(error.BadIp, Ip.parse(bad));
}
