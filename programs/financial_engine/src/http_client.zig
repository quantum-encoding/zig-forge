const std = @import("std");
const http = std.http;
const zig_inflate = @import("zig_inflate");

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that financial_engine needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

/// Most decoded bytes a reply may hold.
const max_response = 10 * 1024 * 1024;

pub const HttpClient = struct {
    allocator: std.mem.Allocator,
    client: http.Client,
    threaded: std.Io.Threaded,

    pub fn init(allocator: std.mem.Allocator) HttpClient {
        return .{
            .allocator = allocator,
            // An Io points at its `Threaded`, and this struct is returned by
            // value: each call sets `io` from where the struct lives then.
            .client = http.Client{ .allocator = allocator, .io = undefined },
            .threaded = .init_single_threaded,
        };
    }

    pub fn deinit(self: *HttpClient) void {
        self.client.io = self.threaded.io();
        self.client.deinit();
    }

    pub const Response = struct {
        status: http.Status,
        body: []u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Response) void {
            self.allocator.free(self.body);
        }
    };

    pub fn post(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
    ) !Response {
        self.client.io = self.threaded.io();
        const uri = try std.Uri.parse(url);

        var req = try self.client.request(.POST, uri, .{
            .extra_headers = headers,
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try req.connection.?.flush();

        var response = try req.receiveHead(&.{});

        const body_slice = try zig_inflate.readHttpBody(self.allocator, &response, max_response);

        return Response{
            .status = response.head.status,
            .body = body_slice,
            .allocator = self.allocator,
        };
    }

    pub fn get(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
    ) !Response {
        self.client.io = self.threaded.io();
        const uri = try std.Uri.parse(url);

        var req = try self.client.request(.GET, uri, .{
            .extra_headers = headers,
        });
        defer req.deinit();

        try req.sendBodiless();

        var response = try req.receiveHead(&.{});

        const body_slice = try zig_inflate.readHttpBody(self.allocator, &response, max_response);

        return Response{
            .status = response.head.status,
            .body = body_slice,
            .allocator = self.allocator,
        };
    }

    pub fn delete(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
    ) !Response {
        self.client.io = self.threaded.io();
        const uri = try std.Uri.parse(url);

        var req = try self.client.request(.DELETE, uri, .{
            .extra_headers = headers,
        });
        defer req.deinit();

        try req.sendBodiless();

        var response = try req.receiveHead(&.{});

        const body_slice = try zig_inflate.readHttpBody(self.allocator, &response, max_response);

        return Response{
            .status = response.head.status,
            .body = body_slice,
            .allocator = self.allocator,
        };
    }
};

test "a damaged or truncated reply is an error, never a result" {
    const canned = zig_inflate.testing;
    const gpa = std.testing.allocator;
    var client: HttpClient = .init(gpa);
    defer client.deinit();
    var server: canned.Server = undefined;
    try server.start(std.testing.io, &.{ canned.good, canned.damaged, canned.truncated_gzip, canned.truncated_plain, canned.damaged });
    defer server.finish();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/v2/orders", .{server.port});
    var good = try client.get(url, &.{});
    defer good.deinit();
    try std.testing.expectEqualStrings(canned.plaintext, good.body);
    try std.testing.expectError(error.ChecksumMismatch, client.post(url, &.{}, "{}"));
    try std.testing.expectError(error.Truncated, client.get(url, &.{}));
    try std.testing.expectError(error.IncompleteBody, client.get(url, &.{}));
    try std.testing.expectError(error.ChecksumMismatch, client.delete(url, &.{}));
}
