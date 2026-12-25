//! The server's configuration file (TOML). Unknown keys are errors: a misspelt one would
//! silently do nothing.

const std = @import("std");
const toml = @import("zig_toml");
const dhcp = @import("zig_dhcp");
const ip4 = dhcp.ip4;
const server = dhcp.server;
const Allocator = std.mem.Allocator;

pub const Config = struct {
    lease_file: []const u8,
    /// Give up root for this id once everything is open.
    user: ?u32 = null,
    /// By link number, as in `Subnet.link`.
    interfaces: []const []const u8,
    subnets: []const server.Subnet,
};

/// Where and what, for the message.
pub const Fault = struct { where: []const u8 = "", key: []const u8 = "" };

pub const Error = error{ BadConfig, OutOfMemory };

const Reader = struct {
    a: Allocator,
    fault: *Fault,

    fn bad(r: Reader, key: []const u8) Error {
        r.fault.key = key;
        return error.BadConfig;
    }
    fn known(r: Reader, t: *toml.Table, keys: []const []const u8) Error!void {
        var it = t.iterator();
        next: while (it.next()) |e| {
            for (keys) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) continue :next;
            return r.bad(try r.a.dupe(u8, e.key_ptr.*));
        }
    }
    fn string(r: Reader, t: *const toml.Table, key: []const u8) Error!?[]const u8 {
        const v = t.get(key) orelse return null;
        return if (v == .string) v.string else r.bad(key);
    }
    fn boolean(r: Reader, t: *const toml.Table, key: []const u8, default: bool) Error!bool {
        const v = t.get(key) orelse return default;
        return if (v == .boolean) v.boolean else r.bad(key);
    }
    fn number(r: Reader, comptime T: type, t: *const toml.Table, key: []const u8) Error!?T {
        const v = t.get(key) orelse return null;
        if (v != .integer) return r.bad(key);
        return std.math.cast(T, v.integer) orelse r.bad(key);
    }
    fn list(r: Reader, t: *const toml.Table, key: []const u8) Error![]toml.Value {
        const v = t.get(key) orelse return &.{};
        return if (v == .array) v.array.items.items else r.bad(key);
    }
    /// A list of strings, each read by `parse`.
    fn each(r: Reader, comptime T: type, t: *const toml.Table, key: []const u8, read: *const fn ([]const u8) error{InvalidAddress}!T) Error![]const T {
        const items = try r.list(t, key);
        const out = try r.a.alloc(T, items.len);
        for (items, out) |v, *o| {
            if (v != .string) return r.bad(key);
            o.* = read(v.string) catch return r.bad(key);
        }
        return out;
    }
    fn one(r: Reader, comptime T: type, t: *const toml.Table, key: []const u8, read: *const fn ([]const u8) error{InvalidAddress}!T) Error!?T {
        const v = try r.string(t, key) orelse return null;
        return read(v) catch return r.bad(key);
    }
};

fn asIs(s: []const u8) error{InvalidAddress}![]const u8 {
    return s;
}
/// "192.0.2.10-192.0.2.99"
fn range(s: []const u8) error{InvalidAddress}!server.Range {
    const dash = std.mem.indexOfScalar(u8, s, '-') orelse return error.InvalidAddress;
    return .{ .first = try .parse(s[0..dash]), .last = try .parse(s[dash + 1 ..]) };
}
/// "10.0.0.0/8 192.0.2.1"
fn route(s: []const u8) error{InvalidAddress}!dhcp.message.Route {
    const space = std.mem.indexOfScalar(u8, s, ' ') orelse return error.InvalidAddress;
    return .{ .to = try .parse(s[0..space]), .via = try .parse(s[space + 1 ..]) };
}

pub fn parse(a: Allocator, text: []const u8, fault: *Fault) Error!Config {
    const r: Reader = .{ .a = a, .fault = fault };
    fault.* = .{ .where = "file" };
    var root = toml.parseToml(a, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else r.bad(@errorName(e));
    try r.known(&root, &.{ "lease_file", "user", "subnet" });
    const tables = try r.list(&root, "subnet");
    if (tables.len == 0) return r.bad("subnet");
    const subnets = try a.alloc(server.Subnet, tables.len);
    var interfaces: std.ArrayList([]const u8) = .empty;
    for (tables, subnets, 0..) |v, *s, i| {
        fault.where = try std.fmt.allocPrint(a, "subnet {d}", .{i + 1});
        if (v != .table) return r.bad("subnet");
        s.* = try subnet(r, v.table, &interfaces);
    }
    fault.where = "file";
    // Behind relays only, there is still an interface to listen on.
    if (interfaces.items.len == 0) return r.bad("interface");
    return .{
        .lease_file = try r.string(&root, "lease_file") orelse return r.bad("lease_file"),
        .user = try r.number(u32, &root, "user"),
        .interfaces = interfaces.items,
        .subnets = subnets,
    };
}

fn subnet(r: Reader, t: *toml.Table, interfaces: *std.ArrayList([]const u8)) Error!server.Subnet {
    try r.known(t, &.{ "interface", "network", "server", "relays", "ranges", "host", "known_only", "authoritative", "lease", "min_lease", "max_lease", "crowded_lease", "routers", "dns", "ntp", "routes", "domain", "search", "mtu", "option" });
    var s: server.Subnet = .{
        .net = try r.one(ip4.Net, t, "network", ip4.Net.parse) orelse return r.bad("network"),
        .server = try r.one(ip4.Address, t, "server", ip4.Address.parse) orelse return r.bad("server"),
    };
    s.relays = try r.each(ip4.Address, t, "relays", ip4.Address.parse);
    if (try r.string(t, "interface")) |name| {
        const link = for (interfaces.items, 0..) |have, i| {
            if (std.mem.eql(u8, have, name)) break i;
        } else blk: {
            try interfaces.append(r.a, name);
            break :blk interfaces.items.len - 1;
        };
        // With relays, the interface is only where to listen.
        if (s.relays.len == 0) s.link = @intCast(link);
    }
    s.ranges = try r.each(server.Range, t, "ranges", range);
    s.known_only = try r.boolean(t, "known_only", s.known_only);
    s.authoritative = try r.boolean(t, "authoritative", s.authoritative);
    if (try r.number(u32, t, "lease")) |v| {
        s.lease = v;
        s.min_lease = @min(s.min_lease, v);
        s.max_lease = @max(s.max_lease, v);
        s.crowded_lease = @min(s.crowded_lease, v);
    }
    if (try r.number(u32, t, "min_lease")) |v| s.min_lease = v;
    if (try r.number(u32, t, "max_lease")) |v| s.max_lease = v;
    if (try r.number(u32, t, "crowded_lease")) |v| s.crowded_lease = v;
    s.routers = try r.each(ip4.Address, t, "routers", ip4.Address.parse);
    s.dns = try r.each(ip4.Address, t, "dns", ip4.Address.parse);
    s.ntp = try r.each(ip4.Address, t, "ntp", ip4.Address.parse);
    s.routes = try r.each(dhcp.message.Route, t, "routes", route);
    s.domain = try r.string(t, "domain");
    s.search = try r.each([]const u8, t, "search", asIs);
    s.mtu = try r.number(u16, t, "mtu");

    const hosts = try r.list(t, "host");
    const out = try r.a.alloc(server.Host, hosts.len);
    for (hosts, out) |v, *h| {
        if (v != .table) return r.bad("host");
        try r.known(v.table, &.{ "mac", "identifier", "address", "name" });
        h.* = .{
            .mac = try r.one(ip4.Mac, v.table, "mac", ip4.parseMac),
            .identifier = try hex(r, v.table, "identifier"),
            .address = try r.one(ip4.Address, v.table, "address", ip4.Address.parse) orelse return r.bad("address"),
            .name = try r.string(v.table, "name"),
        };
    }
    s.hosts = out;

    const extras = try r.list(t, "option");
    const extra = try r.a.alloc(server.Extra, extras.len);
    for (extras, extra) |v, *x| {
        if (v != .table) return r.bad("option");
        try r.known(v.table, &.{ "code", "hex", "text" });
        const data = try hex(r, v.table, "hex") orelse try r.string(v.table, "text") orelse return r.bad("option");
        x.* = .{ .code = try r.number(u8, v.table, "code") orelse return r.bad("code"), .data = data };
    }
    s.extra = extra;
    return s;
}

fn hex(r: Reader, t: *const toml.Table, key: []const u8) Error!?[]const u8 {
    const text = try r.string(t, key) orelse return null;
    if (text.len % 2 != 0) return r.bad(key);
    const out = try r.a.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(out, text) catch return r.bad(key);
}
