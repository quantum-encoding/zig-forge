//! What the example clients, over TCP and over TLS, have in common: fetch every path at once
//! over one connection and print "<status> <length> <sha256>" and the trailers of each, in order.

const std = @import("std");
const http2 = @import("http2");

pub const usage = "<path>... [--post <text> | --post-bytes <n>]";

pub const options: http2.client.Options = .{ .max_response_body = 1 << 30 };

/// `args` is as in `usage`; `arena` keeps what is made of them.
pub fn run(arena: std.mem.Allocator, client: *http2.Client, scheme: []const u8, authority: []const u8, args: []const []const u8, out: *std.Io.Writer) !void {
    var body: []u8 = "";
    var paths = args;
    if (paths.len > 2 and std.mem.startsWith(u8, paths[paths.len - 2], "--post")) {
        const value = paths[paths.len - 1];
        if (std.mem.eql(u8, paths[paths.len - 2], "--post-bytes")) {
            body = try arena.alloc(u8, try std.fmt.parseInt(usize, value, 10));
            for (body, 0..) |*b, i| b.* = @truncate(i);
        } else body = try arena.dupe(u8, value);
        paths = paths[0 .. paths.len - 2];
    }
    const ids = try arena.alloc(u31, paths.len);
    for (ids, paths) |*id, path| id.* = try client.start(.{
        .method = if (body.len > 0) "POST" else "GET",
        .scheme = scheme,
        .authority = authority,
        .path = path,
        .fields = &.{.{ .name = "user-agent", .value = "zig_http2" }},
        .body = body,
    });
    for (ids) |id| {
        var response = client.finish(id) catch |e| {
            if (e == error.StreamReset) std.debug.print("reset by the server: {t}\n", .{client.last_reset});
            return e;
        };
        defer response.deinit();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(response.body, &digest, .{});
        try out.print("{d} {d} {x}\n", .{ response.status, response.body.len, &digest });
        for (response.trailers) |f| try out.print("trailer {s}: {s}\n", .{ f.name, f.value });
    }
    try client.close();
    try out.flush();
}
