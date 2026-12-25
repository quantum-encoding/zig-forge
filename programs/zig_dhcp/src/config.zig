//! The server's configuration file (TOML). Unknown keys are errors: a misspelt one would
//! silently do nothing.

const std = @import("std");
const toml = @import("zig_toml");
const dhcp = @import("zig_dhcp");
const ip4 = dhcp.ip4;
const server = dhcp.server;
const v6 = dhcp.v6;
const Allocator = std.mem.Allocator;

pub const Config = struct {
    /// There when there are subnets of the kind.
    lease_file: []const u8 = "",
    lease_file6: []const u8 = "",
    /// Give up root for this id once everything is open.
    user: ?u32 = null,
    /// By link number, as in `Subnet.link`.
    interfaces: []const []const u8,
    interfaces6: []const []const u8,
    subnets: []const server.Subnet,
    subnets6: []const v6.server.Subnet,
    /// The DHCPv6 server's identifier; without one, it is made of a MAC address.
    duid: ?[]const u8 = null,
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
    try r.known(&root, &.{ "lease_file", "lease_file6", "user", "duid", "subnet", "subnet6" });
    var c: Config = .{ .interfaces = undefined, .interfaces6 = undefined, .subnets = undefined, .subnets6 = undefined };
    c.subnets, c.interfaces = try tables(r, &root, "subnet", server.Subnet, subnet);
    c.subnets6, c.interfaces6 = try tables(r, &root, "subnet6", v6.server.Subnet, subnet6);
    fault.where = "file";
    if (c.subnets.len + c.subnets6.len == 0) return r.bad("subnet");
    // Behind relays only, there is still an interface to listen on.
    if ((c.subnets.len != 0 and c.interfaces.len == 0) or (c.subnets6.len != 0 and c.interfaces6.len == 0)) return r.bad("interface");
    if (c.subnets.len != 0) c.lease_file = try r.string(&root, "lease_file") orelse return r.bad("lease_file");
    if (c.subnets6.len != 0) {
        c.lease_file6 = try r.string(&root, "lease_file6") orelse return r.bad("lease_file6");
        // Each server drops the records of the other when it writes its file anew.
        if (std.mem.eql(u8, c.lease_file, c.lease_file6)) return r.bad("lease_file6");
    }
    c.user = try r.number(u32, &root, "user");
    c.duid = try hex(r, &root, "duid");
    return c;
}

fn tables(r: Reader, root: *const toml.Table, key: []const u8, comptime T: type, read: *const fn (Reader, *toml.Table, *std.ArrayList([]const u8)) Error!T) Error!struct { []const T, []const []const u8 } {
    const all = try r.list(root, key);
    const out = try r.a.alloc(T, all.len);
    var interfaces: std.ArrayList([]const u8) = .empty;
    for (all, out, 0..) |v, *s, i| {
        r.fault.where = try std.fmt.allocPrint(r.a, "{s} {d}", .{ key, i + 1 });
        if (v != .table) return r.bad(key);
        s.* = try read(r, v.table, &interfaces);
    }
    return .{ out, interfaces.items };
}

/// The number of the interface, adding it to the list.
fn linkOf(r: Reader, t: *const toml.Table, interfaces: *std.ArrayList([]const u8)) Error!?u32 {
    const name = try r.string(t, "interface") orelse return null;
    for (interfaces.items, 0..) |have, i| if (std.mem.eql(u8, have, name)) return @intCast(i);
    try interfaces.append(r.a, name);
    return @intCast(interfaces.items.len - 1);
}

fn subnet(r: Reader, t: *toml.Table, interfaces: *std.ArrayList([]const u8)) Error!server.Subnet {
    try r.known(t, &.{ "interface", "network", "server", "relays", "ranges", "host", "known_only", "authoritative", "lease", "min_lease", "max_lease", "crowded_lease", "routers", "dns", "ntp", "routes", "domain", "search", "mtu", "option" });
    var s: server.Subnet = .{
        .net = try r.one(ip4.Net, t, "network", ip4.Net.parse) orelse return r.bad("network"),
        .server = try r.one(ip4.Address, t, "server", ip4.Address.parse) orelse return r.bad("server"),
    };
    s.relays = try r.each(ip4.Address, t, "relays", ip4.Address.parse);
    // With relays, the interface is only where to listen.
    const link = try linkOf(r, t, interfaces);
    if (s.relays.len == 0) s.link = link;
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

    s.extra = try options(r, t, server.Extra);
    return s;
}

fn options(r: Reader, t: *const toml.Table, comptime Extra: type) Error![]const Extra {
    const extras = try r.list(t, "option");
    const extra = try r.a.alloc(Extra, extras.len);
    for (extras, extra) |v, *x| {
        if (v != .table) return r.bad("option");
        try r.known(v.table, &.{ "code", "hex", "text" });
        const data = try hex(r, v.table, "hex") orelse try r.string(v.table, "text") orelse return r.bad("option");
        x.* = .{ .code = try r.number(@FieldType(Extra, "code"), v.table, "code") orelse return r.bad("code"), .data = data };
    }
    return extra;
}

/// "2001:db8::1000-2001:db8::1fff"
fn range6(s: []const u8) error{InvalidAddress}!v6.server.Range {
    const dash = std.mem.indexOfScalar(u8, s, '-') orelse return error.InvalidAddress;
    return .{ .first = try .parse(s[0..dash]), .last = try .parse(s[dash + 1 ..]) };
}
/// "2001:db8:8000::/40 56": prefixes of length 56 out of the first.
fn delegation(s: []const u8) error{InvalidAddress}!v6.server.Delegation {
    const space = std.mem.indexOfScalar(u8, s, ' ') orelse return error.InvalidAddress;
    return .{ .from = try .parse(s[0..space]), .len = std.fmt.parseInt(u8, s[space + 1 ..], 10) catch return error.InvalidAddress };
}

fn subnet6(r: Reader, t: *toml.Table, interfaces: *std.ArrayList([]const u8)) Error!v6.server.Subnet {
    try r.known(t, &.{ "interface", "network", "relays", "ranges", "delegations", "host", "known_only", "authoritative", "rapid_commit", "preference", "lease", "preferred", "crowded_lease", "max_leases", "dns", "search", "refresh", "option" });
    var s: v6.server.Subnet = .{ .net = try r.one(v6.Prefix, t, "network", v6.Prefix.parse) orelse return r.bad("network") };
    s.relays = try r.each(v6.Address, t, "relays", v6.Address.parse);
    const link = try linkOf(r, t, interfaces);
    if (s.relays.len == 0) s.link = link;
    s.ranges = try r.each(v6.server.Range, t, "ranges", range6);
    s.delegations = try r.each(v6.server.Delegation, t, "delegations", delegation);
    s.known_only = try r.boolean(t, "known_only", s.known_only);
    s.authoritative = try r.boolean(t, "authoritative", s.authoritative);
    s.rapid_commit = try r.boolean(t, "rapid_commit", s.rapid_commit);
    if (try r.number(u8, t, "preference")) |v| s.preference = v;
    if (try r.number(u32, t, "lease")) |v| {
        s.lease = v;
        s.crowded_lease = @min(s.crowded_lease, v);
    }
    s.preferred = try r.number(u32, t, "preferred");
    if (try r.number(u32, t, "crowded_lease")) |v| s.crowded_lease = v;
    if (try r.number(u32, t, "max_leases")) |v| s.max_leases = v;
    if (try r.number(u32, t, "refresh")) |v| s.refresh = v;
    s.dns = try r.each(v6.Address, t, "dns", v6.Address.parse);
    s.search = try r.each([]const u8, t, "search", asIs);
    const hosts = try r.list(t, "host");
    const out = try r.a.alloc(v6.server.Host, hosts.len);
    for (hosts, out) |v, *h| {
        if (v != .table) return r.bad("host");
        try r.known(v.table, &.{ "duid", "address", "prefix" });
        h.* = .{
            .duid = try hex(r, v.table, "duid") orelse return r.bad("duid"),
            .address = try r.one(v6.Address, v.table, "address", v6.Address.parse),
            .prefix = try r.one(v6.Prefix, v.table, "prefix", v6.Prefix.parse),
        };
    }
    s.hosts = out;
    s.extra = try options(r, t, v6.server.Extra);
    return s;
}

fn hex(r: Reader, t: *const toml.Table, key: []const u8) Error!?[]const u8 {
    const text = try r.string(t, key) orelse return null;
    if (text.len % 2 != 0) return r.bad(key);
    const out = try r.a.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(out, text) catch return r.bad(key);
}
