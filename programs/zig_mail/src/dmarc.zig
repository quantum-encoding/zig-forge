//! DMARC, RFC 9989 (which took the place of RFC 7489): is the domain in From the one that SPF or
//! DKIM vouch for, and if not, what does that domain want done? The organizational domain is
//! found by asking the DNS up the tree, without a list of public suffixes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dns = @import("dns.zig");
const text = @import("text.zig");
const message = @import("message.zig");

pub const Policy = enum { none, quarantine, reject };

pub const Record = struct {
    p: ?Policy = null,
    sp: ?Policy = null,
    np: ?Policy = null,
    strict_dkim: bool = false,
    strict_spf: bool = false,
    psd: enum { u, y, n } = .u,
    testing: bool = false,
    /// As published: URIs separated by commas.
    rua: []const u8 = "",
    ruf: []const u8 = "",
    fo: []const u8 = "0",
    /// p, sp or np has a value that is none, and nobody is to be told (section 4.10.1).
    unusable: bool = false,

    /// Null if this is no DMARC record at all.
    pub fn parse(s: []const u8) ?Record {
        var it = std.mem.splitScalar(u8, s, ';');
        const v = pair(it.next().?) orelse return null;
        if (!std.ascii.eqlIgnoreCase(v[0], "v") or !std.mem.eql(u8, v[1], "DMARC1")) return null;
        var r: Record = .{};
        var bad = false;
        while (it.next()) |part| {
            // What cannot be read counts as not there.
            const name, const value = pair(part) orelse continue;
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(name, "p")) policy(value, &r.p, &bad) //
            else if (eq(name, "sp")) policy(value, &r.sp, &bad) //
            else if (eq(name, "np")) policy(value, &r.np, &bad) //
            else if (eq(name, "adkim")) r.strict_dkim = eq(value, "s") //
            else if (eq(name, "aspf")) r.strict_spf = eq(value, "s") //
            else if (eq(name, "t")) r.testing = eq(value, "y") //
            else if (eq(name, "psd")) r.psd = if (eq(value, "y")) .y else if (eq(value, "n")) .n else .u //
            else if (eq(name, "rua")) r.rua = value //
            else if (eq(name, "ruf")) r.ruf = value //
            else if (eq(name, "fo")) r.fo = value;
        }
        if (bad) {
            r.p = .none;
            r.sp = null;
            r.np = null;
            r.unusable = !hasUri(r.rua);
        }
        return r;
    }

    fn pair(s: []const u8) ?[2][]const u8 {
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse return null;
        const value = std.mem.trim(u8, s[eq + 1 ..], " \t");
        for (value) |c| if (c < ' ' or c >= 0x7f) return null;
        return .{ std.mem.trim(u8, s[0..eq], " \t"), value };
    }

    fn policy(value: []const u8, out: *?Policy, bad: *bool) void {
        for (std.enums.values(Policy)) |p| if (std.ascii.eqlIgnoreCase(value, @tagName(p))) {
            out.* = p;
            return;
        };
        bad.* = true;
    }

    /// A scheme, a colon and something behind it, in one of them.
    fn hasUri(s: []const u8) bool {
        var it = std.mem.splitScalar(u8, s, ',');
        next: while (it.next()) |x| {
            const uri = std.mem.trim(u8, x, " \t");
            const colon = std.mem.indexOfScalar(u8, uri, ':') orelse continue;
            if (colon == 0 or colon + 1 == uri.len or !std.ascii.isAlphabetic(uri[0])) continue;
            for (uri[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') continue :next;
            for (uri[colon..]) |c| if (c <= ' ') continue :next;
            return true;
        }
        return false;
    }
};

pub const Found = struct { domain: []const u8, record: Record };

/// The records from `domain` upwards, longest name first: at most eight questions
/// (section 4.10).
pub fn walk(a: Allocator, resolver: dns.Resolver, domain: []const u8) dns.Error![]const Found {
    var out: std.ArrayList(Found) = .empty;
    var name = domain;
    var labels = std.mem.count(u8, name, ".") + 1;
    while (true) {
        if (try fetch(a, resolver, name)) |r| {
            try out.append(a, .{ .domain = name, .record = r });
            if (r.psd != .u) break;
        }
        const drop = if (labels > 8) labels - 7 else 1;
        if (labels <= drop) break;
        name = ancestor(name, labels - drop);
        labels -= drop;
    }
    return out.items;
}

/// The last `n` labels.
fn ancestor(name: []const u8, n: usize) []const u8 {
    var i = name.len;
    for (0..n) |_| i = std.mem.lastIndexOfScalar(u8, name[0..i], '.') orelse return name;
    return name[i + 1 ..];
}

fn fetch(a: Allocator, resolver: dns.Resolver, domain: []const u8) dns.Error!?Record {
    const records = switch (try resolver.query(a, try std.mem.concat(a, u8, &.{ "_dmarc.", domain }), .txt)) {
        .no_name => return null,
        .records => |r| r,
    };
    var found: ?Record = null;
    for (records) |r| if (r == .txt) if (Record.parse(r.txt)) |x| {
        if (found != null) return null; // several count as none
        found = x;
    };
    return found;
}

/// Section 4.10.2.
fn organizational(domain: []const u8, found: []const Found) []const u8 {
    for (found) |f| switch (f.record.psd) {
        .n => return f.domain,
        .y => if (f.domain.len != domain.len) return ancestor(domain, std.mem.count(u8, f.domain, ".") + 2),
        .u => {},
    };
    return if (found.len == 0) domain else found[found.len - 1].domain;
}

pub const Status = enum { none, pass, fail, temperror, permerror };

pub const Query = struct {
    /// The domain in From, see `authorDomain`.
    author: []const u8,
    /// The domain that `spf.check` gave `pass` for, with the message's MAIL FROM. That is the HELO
    /// domain if MAIL FROM is "<>" (section 3.2.4), and only then.
    spf: ?[]const u8 = null,
    /// d= of every DKIM signature that gave `pass`.
    dkim: []const []const u8 = &.{},
};

pub const Result = struct {
    status: Status,
    /// What the domain wants done with this message. `none` unless `status` is `fail`.
    disposition: Policy = .none,
    spf_aligned: bool = false,
    dkim_aligned: bool = false,
    /// Where the record was found.
    policy_domain: []const u8 = "",
    organizational_domain: []const u8 = "",
    record: ?Record = null,
};

/// More signatures than this are not looked at.
const max_identifiers = 16;

/// Use an arena.
pub fn check(a: Allocator, resolver: dns.Resolver, q: Query) Allocator.Error!Result {
    if (!dns.isName(q.author)) return .{ .status = .permerror };
    return checkInner(a, resolver, q) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.DnsFailed => .{ .status = .temperror },
    };
}

fn checkInner(a: Allocator, resolver: dns.Resolver, q: Query) dns.Error!Result {
    const found = try walk(a, resolver, q.author);
    if (found.len == 0) return .{ .status = .none };
    const org = organizational(q.author, found);
    const at = for ([_][]const u8{ q.author, org }) |name| {
        if (for (found) |f| (if (std.ascii.eqlIgnoreCase(f.domain, name)) break f) else null) |f| break f;
    } else found[found.len - 1]; // the public suffix that ended the walk
    const record = at.record;
    var r: Result = .{ .status = .none, .policy_domain = at.domain, .organizational_domain = org, .record = record };
    if (record.unusable) return r;

    var failed = false;
    if (q.spf) |d| r.spf_aligned = aligned(a, resolver, q.author, org, d, record.strict_spf) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DnsFailed => fail: {
            failed = true;
            break :fail false;
        },
    };
    for (q.dkim[0..@min(q.dkim.len, max_identifiers)]) |d| {
        if (r.dkim_aligned) break;
        r.dkim_aligned = aligned(a, resolver, q.author, org, d, record.strict_dkim) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DnsFailed => fail: {
                failed = true;
                break :fail false;
            },
        };
    }
    if (r.spf_aligned or r.dkim_aligned) {
        r.status = .pass;
        return r;
    }
    if (failed) {
        r.status = .temperror;
        return r;
    }
    r.status = .fail;
    // Section 4.7: without p, as if it were none.
    var p = record.p orelse .none;
    if (at.domain.len != q.author.len) {
        if (record.sp) |sp| p = sp;
        if (record.np) |np| if (np != p) {
            if (try resolver.query(a, q.author, .a) == .no_name) p = np;
        };
    }
    r.disposition = if (!record.testing) p else switch (p) {
        .reject => .quarantine,
        .quarantine, .none => .none,
    };
    return r;
}

fn aligned(a: Allocator, resolver: dns.Resolver, author: []const u8, org: []const u8, identifier: []const u8, strict: bool) dns.Error!bool {
    if (!dns.isName(identifier)) return false;
    if (std.ascii.eqlIgnoreCase(author, identifier)) return true;
    // Whatever the walk would find is above or at the identifier.
    if (strict or !dns.isWithin(identifier, org)) return false;
    return std.ascii.eqlIgnoreCase(org, organizational(identifier, try walk(a, resolver, identifier)));
}

pub const AuthorError = error{ OutOfMemory, NoAuthor, ManyAuthors, BadAuthor, NeedsALabels };

/// The one domain in From. A message for which this fails has no author to check: RFC 9989
/// section 11.5 advises against delivering it as if nothing were wrong.
pub fn authorDomain(a: Allocator, root: *const message.Part) AuthorError![]const u8 {
    switch (root.count("From")) {
        0 => return error.NoAuthor,
        1 => {},
        else => return error.ManyAuthors,
    }
    // Some readers would see other fields.
    if (root.defects.bare_cr) return error.BadAuthor;
    const list = root.addresses(a, "From") catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadAuthor;
    var domain: ?[]const u8 = null;
    for (list) |x| {
        const members = switch (x) {
            .mailbox => |*m| m[0..1],
            .group => |g| g.members,
        };
        for (members) |m| {
            if (domain) |d| if (!std.ascii.eqlIgnoreCase(d, m.domain)) return error.ManyAuthors;
            domain = m.domain;
        }
    }
    const d = domain orelse return error.NoAuthor;
    if (!text.isAscii(d)) return error.NeedsALabels;
    if (!dns.isName(d) or d[0] == '[') return error.BadAuthor;
    return d;
}
