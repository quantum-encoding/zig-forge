//! The JSON configuration file of `edge-proxy`.
//!
//! {
//!   "listen": { "addr": "0.0.0.0", "port": 8080 },
//!   "backends": { "api": [{ "host": "10.0.0.1", "port": 8001 }] },
//!   "routes": [
//!     { "path": "/api/", "backend": "api" }
//!   ]
//! }
//!
//! A field that is not known, a route to a backend that is not there, and a host that is
//! not an IPv4 address are errors: the proxy does not start with a file it only half read.

const std = @import("std");
const proxy = @import("lib.zig");

pub const Listen = struct {
    addr: ?[]const u8 = null,
    port: ?u16 = null,
};

pub const Server = struct {
    host: []const u8,
    port: u16,
    weight: u16 = 100,
};

pub const RouteEntry = struct {
    path: []const u8,
    backend: []const u8,
};

pub const Config = struct {
    listen: Listen = .{},
    backends: std.json.ArrayHashMap([]const Server) = .{},
    routes: []const RouteEntry = &.{},
};

/// The result points into `arena`, which must live as long as a server it is applied to.
pub fn parse(arena: std.mem.Allocator, json: []const u8) !Config {
    return std.json.parseFromSliceLeaky(Config, arena, json, .{ .allocate = .alloc_always });
}

pub fn apply(config: Config, server: *proxy.ProxyServer) !void {
    var it = config.backends.map.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.len == 0) return error.EmptyBackend;
        const pool = try server.createPool(entry.key_ptr.*);
        for (entry.value_ptr.*) |s| {
            try pool.addBackend(.{ .id = entry.key_ptr.*, .host = s.host, .port = s.port, .weight = s.weight });
        }
    }
    for (config.routes) |route| {
        const pool = server.getPool(route.backend) orelse return error.UnknownBackend;
        try server.getRouter().addPrefix(route.path, pool);
    }
}

const testing = std.testing;

fn expectRefused(expected: anyerror, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server = proxy.ProxyServer.init(testing.allocator, .{});
    defer server.deinit();
    const config = parse(arena.allocator(), json) catch |err| return testing.expectEqual(expected, err);
    try testing.expectError(expected, apply(config, &server));
}

test "backends and routes come from the file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const config = try parse(arena.allocator(),
        \\{ "listen": { "addr": "127.0.0.1", "port": 9000 },
        \\  "backends": { "api": [{ "host": "10.0.0.1", "port": 8001, "weight": 50 }, { "host": "10.0.0.2", "port": 8002 }],
        \\                "web": [{ "host": "10.0.0.3", "port": 80 }] },
        \\  "routes": [{ "path": "/api/", "backend": "api" }, { "path": "/", "backend": "web" }] }
    );
    try testing.expectEqualStrings("127.0.0.1", config.listen.addr.?);
    try testing.expectEqual(9000, config.listen.port.?);

    var server = proxy.ProxyServer.init(testing.allocator, .{});
    defer server.deinit();
    try apply(config, &server);
    const api = server.getPool("api").?;
    try testing.expectEqual(2, api.backends.items.len);
    try testing.expectEqualStrings("10.0.0.1", api.backends.items[0].config.host);
    try testing.expectEqual(8002, api.backends.items[1].config.port);

    try testing.expectEqual(50, api.backends.items[0].config.weight);
    try testing.expectEqual(api, server.getRouter().getTarget(&.{ .path = "/api/x" }).?.backend);
    try testing.expectEqual(server.getPool("web").?, server.getRouter().getTarget(&.{ .path = "/x" }).?.backend);
}

test "a file that cannot be followed is refused" {
    try expectRefused(error.UnknownBackend,
        \\{ "backends": { "a": [{ "host": "10.0.0.1", "port": 1 }] }, "routes": [{ "path": "/", "backend": "b" }] }
    );
    try expectRefused(error.MissingField,
        \\{ "routes": [{ "path": "/" }] }
    );
    try expectRefused(error.EmptyBackend,
        \\{ "backends": { "a": [] } }
    );
    try expectRefused(error.InvalidAddress,
        \\{ "backends": { "a": [{ "host": "example.com", "port": 1 }] } }
    );
    try expectRefused(error.InvalidWeight,
        \\{ "backends": { "a": [{ "host": "10.0.0.1", "port": 1, "weight": 0 }] } }
    );
    try expectRefused(error.UnknownField,
        \\{ "routes": [{ "path": "/", "wasm": "x" }] }
    );
    try expectRefused(error.UnknownField,
        \\{ "backend": {} }
    );
}
