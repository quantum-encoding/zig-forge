//! SurrealDB HTTP Client
//!
//! Handles HTTP communication with SurrealDB, including query execution
//! and response parsing. Same pattern as zig-code-query-native/src/surreal.zig.

const std = @import("std");
const http = std.http;
const zig_inflate = @import("zig_inflate");
const types = @import("types.zig");
const Config = types.Config;

pub const SurrealError = error{
    ConnectionFailed,
    QueryFailed,
    ParseError,
    HttpError,
    OutOfMemory,
    InvalidResponse,
};

/// Most decoded bytes a query may return.
const max_response = 10 * 1024 * 1024;

const HttpClient = struct {
    allocator: std.mem.Allocator,
    io_threaded: *std.Io.Threaded,
    client: http.Client,

    fn init(allocator: std.mem.Allocator, environ: std.process.Environ) !HttpClient {
        const io_threaded = try allocator.create(std.Io.Threaded);
        io_threaded.* = std.Io.Threaded.init(allocator, .{ .environ = environ });
        const io = io_threaded.io();

        return .{
            .allocator = allocator,
            .io_threaded = io_threaded,
            .client = http.Client{
                .allocator = allocator,
                .io = io,
            },
        };
    }

    fn deinit(self: *HttpClient) void {
        self.client.deinit();
        self.io_threaded.deinit();
        self.allocator.destroy(self.io_threaded);
    }

    fn post(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8) ![]u8 {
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

        return zig_inflate.readHttpBody(self.allocator, &response, max_response);
    }
};

/// SurrealDB client wrapping HTTP communication and query execution.
pub const SurrealClient = struct {
    allocator: std.mem.Allocator,
    config: Config,
    http_client: HttpClient,

    pub fn init(allocator: std.mem.Allocator, cfg: Config, environ: std.process.Environ) !SurrealClient {
        return .{
            .allocator = allocator,
            .config = cfg,
            .http_client = try HttpClient.init(allocator, environ),
        };
    }

    pub fn deinit(self: *SurrealClient) void {
        self.http_client.deinit();
    }

    /// Execute a raw SQL query and return the JSON response string.
    /// Caller owns the returned slice.
    pub fn executeQuery(self: *SurrealClient, sql: []const u8) ![]const u8 {
        const full_query = try std.fmt.allocPrint(self.allocator, "USE NS {s} DB {s}; {s}", .{
            self.config.ns,
            self.config.db,
            sql,
        });
        defer self.allocator.free(full_query);

        const headers: []const http.Header = &.{
            .{ .name = "Authorization", .value = self.config.auth },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = "text/plain" },
        };

        const body = self.http_client.post(self.config.url, headers, full_query) catch return SurrealError.ConnectionFailed;
        return body;
    }
};

test "a damaged or truncated reply is an error, never handed to the parser" {
    const canned = zig_inflate.testing;
    var client = try HttpClient.init(std.testing.allocator, .empty);
    defer client.deinit();
    var server: canned.Server = undefined;
    try server.start(client.io_threaded.io(), &.{ canned.good, canned.damaged, canned.truncated_gzip, canned.truncated_plain });
    defer server.finish();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/sql", .{server.port});
    const good = try client.post(url, &.{}, "INFO FOR DB");
    defer std.testing.allocator.free(good);
    try std.testing.expectEqualStrings(canned.plaintext, good);
    try std.testing.expectError(error.ChecksumMismatch, client.post(url, &.{}, "INFO FOR DB"));
    try std.testing.expectError(error.Truncated, client.post(url, &.{}, "INFO FOR DB"));
    try std.testing.expectError(error.IncompleteBody, client.post(url, &.{}, "INFO FOR DB"));
}
