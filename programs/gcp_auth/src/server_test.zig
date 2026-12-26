// The endpoints against a server on loopback, which every name leads to.

const std = @import("std");
const gcp = @import("lib.zig");
const endpoint = @import("endpoint.zig");
const HttpClient = @import("http-sentinel").HttpClient;
const Server = @import("loopback").Server;
const fake_net = @import("fake_net");
const testing = std.testing;

const World = struct {
    threaded: std.Io.Threaded,
    server: *Server,
    client: HttpClient,

    var names = [_]fake_net.Answer{
        .{ .host = "metadata.google.internal", .answers = &.{&.{.{ 169, 254, 169, 254 }}} },
        .{ .host = "token.test", .answers = &.{&.{.{ 192, 0, 2, 1 }}} },
        .{ .host = "other.test", .answers = &.{&.{.{ 192, 0, 2, 2 }}} },
    };

    fn start(self: *World, answers: []const []const u8) !void {
        self.threaded = .init(testing.allocator, .{});
        self.server = try Server.start(testing.allocator, self.threaded.io(), answers);
        self.client = .initWithIo(testing.allocator, fake_net.init(self.threaded.io(), &names, self.server.port));
    }

    fn stop(self: *World) void {
        self.client.deinit();
        self.server.finish();
        self.threaded.deinit();
    }
};

const token = "{\"access_token\":\"ya29.t\",\"expires_in\":3599,\"token_type\":\"Bearer\"}";

fn answer(comptime head: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ head, body.len, body });
}

test "a token request is not sent on to where a redirect leads" {
    var w: World = undefined;
    try w.start(&.{ answer("307 Temporary Redirect\r\nLocation: http://other.test/", ""), answer("200 OK", token) });
    defer w.stop();
    try testing.expectError(error.TokenExchangeFailed, endpoint.exchangeToken(testing.allocator, &w.client, "http://token.test/token", "assertion=x", 0));
    try testing.expectEqual(1, fake_net.dialled().len);
}

test "a token answer has at most 64 KiB" {
    var w: World = undefined;
    try w.start(&.{ answer("200 OK", token), answer("200 OK", token ++ @as([64 * 1024]u8, @splat(' '))) });
    defer w.stop();
    var t = try endpoint.exchangeToken(testing.allocator, &w.client, "http://token.test/token", "a=b", 5);
    defer t.deinit();
    try testing.expectEqualStrings("ya29.t", t.access_token);
    try testing.expectEqual(3604, t.expires_at);
    try testing.expectError(error.HttpError, endpoint.exchangeToken(testing.allocator, &w.client, "http://token.test/token", "a=b", 5));
}

test "only a server that says it is the metadata server is one" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const from_google = "200 OK\r\nMetadata-Flavor: Google";
    var w: World = undefined;
    try w.start(&.{ answer("200 OK", "<html>"), answer(from_google, "my-project"), answer(from_google, token), answer("200 OK", token) });
    defer w.stop();
    try testing.expectError(error.NoCredentialsFound, gcp.autoDetect(testing.allocator, &w.client, "s", &env));
    var provider = try gcp.autoDetect(testing.allocator, &w.client, "s", &env);
    defer provider.deinit();
    try testing.expectEqualStrings("ya29.t", try provider.getToken(&w.client));

    provider.metadata.cached_token.?.expires_at = 0;
    try testing.expectError(error.MetadataUnavailable, provider.getToken(&w.client));
}

test "a server that says nothing is given up" {
    const io = testing.io;
    var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var client = try HttpClient.init(testing.allocator);
    defer client.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/", .{listener.socket.address.ip4.port});
    try testing.expect(!endpoint.isMetadataServer(&client, url));
}
