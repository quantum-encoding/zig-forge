// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Externally-anchored regression tests for HttpClient.head status reporting.
//
// A loopback listener replays byte-for-byte status lines taken from the RFC
// that defines each code, then asserts `head()` reports exactly that status.
// The inputs (wire bytes) and the expected outputs (status codes) both come
// from the specs below, not from this codebase — these are external anchors,
// not roundtrips.
//
// External anchors:
//   * RFC 9110 §15.3.1  — 200 OK
//   * RFC 9110 §15.3.5  — 204 No Content
//   * RFC 9110 §15.5.2  — 401 Unauthorized
//   * RFC 9110 §15.5.5  — 404 Not Found
//   * RFC 9110 §15.5.16 — 415 Unsupported Media Type
//   * RFC 9110 §15.6.1  — 500 Internal Server Error
//   * RFC 9110 §15.6.4  — 503 Service Unavailable
//   * RFC 9110 §9.3.2   — a HEAD response carries the header section the
//                         equivalent GET would have sent, including
//                         Content-Length, but MUST NOT carry a body. The
//                         404/503 vectors below therefore advertise a
//                         Content-Length the server never sends, which is
//                         the exact shape a health check sees in the wild.
//
// The bug these pin: `head()` returned a hardcoded `.status = .ok` and
// discarded the parsed response head, so every consumer using it for a
// health check saw a fake 200 no matter what the server said.

const std = @import("std");
const HttpClient = @import("http_client.zig").HttpClient;
const loopback = @import("testing/loopback.zig");

/// One replayed server response: the literal wire bytes, and the status the
/// client must report for them.
const Vector = struct {
    name: []const u8,
    wire: []const u8,
    expect: std.http.Status,
};

const vectors = [_]Vector{
    .{
        .name = "RFC 9110 §15.3.1 200 OK",
        .wire = "HTTP/1.1 200 OK\r\nContent-Length: 1024\r\nContent-Type: text/plain\r\n\r\n",
        .expect = .ok,
    },
    .{
        .name = "RFC 9110 §15.3.5 204 No Content",
        .wire = "HTTP/1.1 204 No Content\r\n\r\n",
        .expect = .no_content,
    },
    .{
        .name = "RFC 9110 §15.5.2 401 Unauthorized",
        .wire = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\nContent-Length: 0\r\n\r\n",
        .expect = .unauthorized,
    },
    .{
        .name = "RFC 9110 §15.5.5 404 Not Found",
        .wire = "HTTP/1.1 404 Not Found\r\nContent-Length: 57\r\nContent-Type: text/html\r\n\r\n",
        .expect = .not_found,
    },
    .{
        .name = "RFC 9110 §15.5.16 415 Unsupported Media Type",
        .wire = "HTTP/1.1 415 Unsupported Media Type\r\nContent-Length: 0\r\n\r\n",
        .expect = .unsupported_media_type,
    },
    .{
        .name = "RFC 9110 §15.6.1 500 Internal Server Error",
        .wire = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n",
        .expect = .internal_server_error,
    },
    .{
        .name = "RFC 9110 §15.6.4 503 Service Unavailable",
        .wire = "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 120\r\nContent-Length: 19\r\n\r\n",
        .expect = .service_unavailable,
    },
};

test "HEAD reports the server's real status, not a hardcoded 200" {
    const allocator = std.testing.allocator;

    var io_threaded = std.Io.Threaded.init(allocator, .{});
    defer io_threaded.deinit();
    const io = io_threaded.io();

    for (vectors) |vector| {
        const server = try loopback.Server.start(allocator, io, &.{vector.wire});
        defer server.finish();

        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/health", .{server.port});

        var client = HttpClient.initWithIo(allocator, io);
        defer client.deinit();

        var response = client.head(url, &.{}) catch |err| {
            std.debug.print("FAIL: {s} — head() errored: {t}\n", .{ vector.name, err });
            return err;
        };
        defer response.deinit();
        server.join();

        if (server.failed) |err| {
            std.debug.print("FAIL: {s} — replay server errored: {t}\n", .{ vector.name, err });
            return err;
        }
        try std.testing.expectEqualStrings("HEAD /health HTTP/1.1", loopback.requestLine(server.request(0).?));

        std.testing.expectEqual(vector.expect, response.status) catch |err| {
            std.debug.print(
                "FAIL: {s} — expected {d}, got {d}\n",
                .{ vector.name, @intFromEnum(vector.expect), @intFromEnum(response.status) },
            );
            return err;
        };
        // RFC 9110 §9.3.2: no body accompanies a HEAD response, even when the
        // header section advertises a Content-Length.
        try std.testing.expectEqual(@as(usize, 0), response.body.len);
    }
}
