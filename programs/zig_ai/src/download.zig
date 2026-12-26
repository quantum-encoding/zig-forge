//! Files that a service's reply names by their address. A reply may name any address, so a key
//! goes along only to the hosts that it belongs to, and nothing is fetched without TLS.

const std = @import("std");
const reply = @import("reply.zig");
const HttpClient = @import("http-sentinel").HttpClient;

pub const Key = struct {
    /// Names, without a port: nothing but port 443 gets the key.
    hosts: []const []const u8,
    header: std.http.Header,
    /// What else this service asks for.
    version: ?std.http.Header = null,

    fn belongsTo(self: Key, uri: std.Uri) bool {
        if (uri.port) |p| if (p != 443) return false;
        const host = switch (uri.host orelse return false) {
            inline else => |h| h,
        };
        for (self.hosts) |h| if (std.ascii.eqlIgnoreCase(h, host)) return true;
        return false;
    }
};

/// The caller owns the bytes. Should the server send us elsewhere, the client leaves the key
/// behind.
pub fn fetch(allocator: std.mem.Allocator, url: []const u8, key: Key) ![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidAddress;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null) return error.InvalidAddress;

    const identity: std.http.Header = .{ .name = "Accept-Encoding", .value = "identity" };
    const headers = [_]std.http.Header{ identity, key.header, key.version orelse identity };
    const n: usize = if (!key.belongsTo(uri)) 1 else if (key.version == null) 2 else 3;
    var client = try reply.client(allocator);
    defer client.deinit();
    var response = try client.getWithOptions(url, headers[0..n], .{ .max_body_size = 256 * 1024 * 1024 });
    defer response.deinit();
    if (response.status != .ok) {
        std.debug.print("  Download failed: HTTP {d}\n", .{@backingInt(response.status)});
        return error.DownloadFailed;
    }
    return allocator.dupe(u8, response.body);
}

test "who gets the key" {
    const key: Key = .{ .hosts = &.{ "api.example", "files.example" }, .header = .{ .name = "x-api-key", .value = "k" } };
    for ([_][]const u8{ "https://api.example/v1/x", "https://FILES.example:443/x?a=b", "https://api.example" }) |url|
        try std.testing.expect(key.belongsTo(try std.Uri.parse(url)));
    for ([_][]const u8{
        "https://elsewhere.example/",            "https://api.example.elsewhere.example/", "https://x.api.example/",
        "https://api.example:8443/",             "https://api.example@elsewhere.example/", "https://elsewhere.example/api.example",
        "https://elsewhere.example#api.example", "https://api%2eexample/",                 "https://api.example./",
    }) |url| try std.testing.expect(!key.belongsTo(std.Uri.parse(url) catch continue));
}

test "only https, and nobody's name in the address" {
    const key: Key = .{ .hosts = &.{"api.example"}, .header = .{ .name = "x-api-key", .value = "k" } };
    for ([_][]const u8{ "http://api.example/", "file:///etc/passwd", "api.example/x", "", "https://a:b@api.example/" }) |url|
        try std.testing.expectError(error.InvalidAddress, fetch(std.testing.allocator, url, key));
}
