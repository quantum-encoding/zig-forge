//! MTA-STS (RFC 8461): whether a domain wants its mail delivered over authenticated TLS only.
//! Fetching the policy over HTTPS and keeping it for `max_age` are the caller's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dns = @import("dns.zig");
const text = @import("text.zig");

/// The id of the domain's policy, which changes with the policy. Null: the domain has none, but
/// a policy that was fetched before is good until it expires (section 5.1).
pub fn find(a: Allocator, resolver: dns.Resolver, domain: []const u8) dns.Error!?[]const u8 {
    if (!dns.isName(domain)) return null;
    const records = switch (try resolver.query(a, try std.mem.concat(a, u8, &.{ "_mta-sts.", domain }), .txt)) {
        .no_name => return null,
        .records => |r| r,
    };
    var found: ?[]const u8 = null;
    for (records) |r| {
        if (r != .txt or !isVersion(r.txt)) continue;
        if (found != null) return null;
        found = r.txt;
    }
    return parseRecord(found orelse return null);
}

fn isVersion(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "v=STSv1")) return false;
    return std.mem.startsWith(u8, std.mem.trimStart(u8, s["v=STSv1".len..], " \t"), ";");
}

fn parseRecord(s: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, s, ';');
    _ = it.next();
    var id: ?[]const u8 = null;
    while (it.next()) |part| {
        const field = std.mem.trim(u8, part, " \t");
        if (field.len == 0) {
            if (it.peek() != null) return null;
            break;
        }
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        const value = field[eq + 1 ..];
        if (!isFieldName(field[0..eq]) or value.len == 0) return null;
        for (value) |c| if (c <= ' ' or c >= 0x7f or c == '=') return null;
        if (id != null or !std.mem.eql(u8, field[0..eq], "id")) continue;
        if (value.len > 32) return null;
        for (value) |c| if (!std.ascii.isAlphanumeric(c)) return null;
        id = value;
    }
    return id;
}

fn isFieldName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

/// Where the policy is. The answer counts only with status 200 and a certificate for that host;
/// redirects must not be followed (section 3.3).
pub fn url(a: Allocator, domain: []const u8) (Allocator.Error || error{BadName})![]const u8 {
    if (!@import("dkim.zig").isHost(domain)) return error.BadName;
    return std.mem.concat(a, u8, &.{ "https://mta-sts.", domain, "/.well-known/mta-sts.txt" });
}

pub const Mode = enum {
    /// Deliver to hosts of the policy, with TLS and a certificate that holds, or not at all.
    enforce,
    /// Deliver anyway.
    testing,
    /// As if there were no policy.
    none,
};

pub const Policy = struct {
    mode: Mode,
    /// Seconds from the time it was fetched.
    max_age: u32,
    mx: []const []const u8,

    pub const max_len = 64 << 10;
    const max_age_limit = 31_557_600;

    pub fn parse(a: Allocator, body: []const u8) (Allocator.Error || error{BadPolicy})!Policy {
        if (body.len > max_len or !std.unicode.utf8ValidateSlice(body)) return error.BadPolicy;
        var version = false;
        var mode: ?Mode = null;
        var max_age: ?u32 = null;
        var mx: std.ArrayList([]const u8) = .empty;
        var at: usize = 0;
        while (at < body.len) {
            const l = text.lineAt(body, at);
            at = l.next;
            const s = std.mem.trimEnd(u8, l.text, " \t");
            if (s.len == 0 and at == body.len) break; // an empty line at the end is about
            const colon = std.mem.indexOfScalar(u8, s, ':') orelse return error.BadPolicy;
            const name = s[0..colon];
            const value = std.mem.trimStart(u8, s[colon + 1 ..], " \t");
            if (!isFieldName(name) or value.len == 0 or text.hasControl(value)) return error.BadPolicy;
            const eq = std.mem.eql;
            if (eq(u8, name, "version")) {
                if (!version and !eq(u8, value, "STSv1")) return error.BadPolicy;
                version = true;
            } else if (eq(u8, name, "mode")) {
                if (mode == null) mode = std.meta.stringToEnum(Mode, value) orelse return error.BadPolicy;
            } else if (eq(u8, name, "max_age")) {
                if (max_age != null) continue;
                if (value.len > 10) return error.BadPolicy;
                for (value) |c| if (!std.ascii.isDigit(c)) return error.BadPolicy;
                max_age = @min(max_age_limit, std.fmt.parseInt(u64, value, 10) catch return error.BadPolicy);
            } else if (eq(u8, name, "mx")) {
                const host = if (std.mem.startsWith(u8, value, "*.")) value[2..] else value;
                if (!@import("dkim.zig").isHost(host)) return error.BadPolicy;
                try mx.append(a, value);
            }
        }
        const m = mode orelse return error.BadPolicy;
        if (!version or mx.items.len == 0 and m != .none) return error.BadPolicy;
        return .{ .mode = m, .max_age = max_age orelse return error.BadPolicy, .mx = mx.items };
    }

    /// Whether the policy names this MX host (section 4.1). With `enforce`, others must not get
    /// the message, nor may one without TLS or without a certificate for `host`.
    pub fn allows(p: *const Policy, host: []const u8) bool {
        const h = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
        for (p.mx) |m| {
            if (std.mem.startsWith(u8, m, "*.")) {
                const dot = std.mem.indexOfScalar(u8, h, '.') orelse continue;
                if (dot != 0 and std.ascii.eqlIgnoreCase(h[dot + 1 ..], m[2..])) return true;
            } else if (std.ascii.eqlIgnoreCase(h, m)) return true;
        }
        return false;
    }
};

const t = std.testing;

test "RFC 8461 sections 3.1 and 3.2" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "v=STSv1; id=20160831085700Z;";
    const Zone = @import("zone.zig").Zone;
    const Entry = @import("zone.zig").Entry;
    const Case = struct { []const []const u8, ?[]const u8 };
    for ([_]Case{
        .{ &.{good}, "20160831085700Z" },
        .{ &.{ "v=spf1", good, "v=STSv1" }, "20160831085700Z" },
        .{ &.{"v=STSv1 ;x_y=1; id=a ; id=b"}, "a" },
        .{ &.{ good, good }, null },
        .{ &.{"v=STSv1;"}, null },
        .{ &.{"v=STSv12; id=1"}, null },
        .{ &.{"V=STSv1; id=1"}, null },
        .{ &.{"id=1; v=STSv1"}, null },
        .{ &.{"v=STSv1; id=1;; x=y"}, null },
        .{ &.{"v=STSv1; id="}, null },
        .{ &.{"v=STSv1; id=a-b"}, null },
        .{ &.{"v=STSv1; id=1; x"}, null },
        .{ &.{"v=STSv1; id=123456789012345678901234567890123"}, null },
        .{ &.{}, null },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const entries = try a.alloc(Entry, c[0].len);
        for (entries, c[0]) |*e, s| e.* = .{ .name = "_mta-sts.example.com", .data = .{ .record = .{ .txt = s } } };
        var zone: Zone = .{ .entries = entries };
        const id = try find(a, zone.resolver(), "example.com");
        if (c[1]) |want| try t.expectEqualStrings(want, id.?) else try t.expectEqual(null, id);
    }
    try t.expectEqualStrings("https://mta-sts.example.com/.well-known/mta-sts.txt", try url(a, "example.com"));
    try t.expectError(error.BadName, url(a, "example.com/x"));

    const p: Policy = try .parse(a, "version: STSv1\r\nmode: enforce\r\nmx: mail.example.com\r\nmx: *.example.net\r\nmx: backupmx.example.com\r\nmax_age: 604800\r\n");
    try t.expect(p.mode == .enforce and p.max_age == 604800 and p.mx.len == 3);
    for ([_][]const u8{ "mail.example.com", "MAIL.example.com.", "x.example.net" }) |h| try t.expect(p.allows(h));
    for ([_][]const u8{ "example.net", "a.b.example.net", ".example.net", "xmail.example.com", "example.com", "", "*.example.net.x" }) |h| try t.expect(!p.allows(h));

    const q: Policy = try .parse(a, "mode:none\nversion:STSv1 \nx: \xc3\xa9\nmax_age:9999999999\nmode: enforce\n\n");
    try t.expect(q.mode == .none and q.max_age == 31_557_600);
    for ([_][]const u8{
        "",                                                                        "version: STSv1\nmode: enforce\nmax_age: 1",
        "version: STSv2\nmode: none\nmax_age: 1",                                  "mode: none\nmax_age: 1",
        "version: STSv1\nmax_age: 1\nmx: a.b",                                     "version: STSv1\nmode: Enforce\nmax_age: 1\nmx: a.b",
        "version: STSv1\nmode: enforce\nmx: a.b",                                  "version: STSv1\nmode: none\nmax_age: -1",
        "version: STSv1\nmode: none\nmax_age: 99999999999",                        "version: STSv1\nmode: enforce\nmax_age: 1\nmx: *",
        "version: STSv1\nmode: enforce\nmax_age: 1\nmx: a.*.b",                    "version: STSv1\n\nmode: none\nmax_age: 1",
        "<html>",                                                                  "version: STSv1\nmode: none\nmax_age: 1\nx: \x01",
        "version: STSv1\nmode: none\nmax_age: 1\n" ++ @as([65536]u8, @splat('x')),
    }, 0..) |bad, i| {
        errdefer std.debug.print("policy {d}\n", .{i});
        try t.expectError(error.BadPolicy, Policy.parse(a, bad));
    }
}
