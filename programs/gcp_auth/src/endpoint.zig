// The token endpoint and the metadata server: what is asked of them, and how much of an answer and
// of time they get.

const std = @import("std");
const HttpClient = @import("http-sentinel").HttpClient;
const Token = @import("lib.zig").Token;

/// No redirects: a 307 would take the signed assertion or the refresh token to another server.
const token_request: HttpClient.RequestOptions = .{
    .max_redirects = 0,
    .max_body_size = 64 * 1024,
    .timeout_ns = 30 * std.time.ns_per_s,
};

/// The server is on this machine, or there is none.
const probe_request: HttpClient.RequestOptions = .{
    .max_redirects = 0,
    .max_body_size = 64 * 1024,
    .timeout_ns = 3 * std.time.ns_per_s,
};

pub fn exchangeToken(allocator: std.mem.Allocator, client: *HttpClient, url: []const u8, body: []const u8, now: i64) !Token {
    var options = token_request;
    const headers = [_]std.http.Header{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }};
    var response = while (true) {
        break client.postWithOptions(url, &headers, body, options) catch |err| {
            if (withoutDeadline(err, &options)) continue;
            return if (err == error.OutOfMemory) error.OutOfMemory else error.HttpError;
        };
    };
    defer response.deinit();
    defer std.crypto.secureZero(u8, response.body);
    if (response.status != .ok) return error.TokenExchangeFailed;
    return parseTokenResponse(allocator, response.body, now);
}

pub fn metadataToken(allocator: std.mem.Allocator, client: *HttpClient, url: []const u8, now: i64) !Token {
    var response = metadata(client, url, token_request) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.MetadataUnavailable;
    defer response.deinit();
    defer std.crypto.secureZero(u8, response.body);
    return parseTokenResponse(allocator, response.body, now);
}

pub fn isMetadataServer(client: *HttpClient, url: []const u8) bool {
    var response = metadata(client, url, probe_request) catch return false;
    response.deinit();
    return true;
}

/// An answer 200 that says it is from the metadata server. Other networks answer too: with the page
/// of a hotel's network, or for every name that does not exist.
fn metadata(client: *HttpClient, url: []const u8, how: HttpClient.RequestOptions) !HttpClient.FullResponse {
    const flavor = "Metadata-Flavor";
    var options = how;
    var response = while (true) {
        break client.getFull(url, &.{.{ .name = flavor, .value = "Google" }}, options) catch |err| {
            if (withoutDeadline(err, &options)) continue;
            return err;
        };
    };
    errdefer response.deinit();
    if (response.status != .ok) return error.MetadataUnavailable;
    if (!std.mem.eql(u8, response.header(flavor) orelse "", "Google")) return error.MetadataUnavailable;
    return response;
}

/// An Io of a single thread has no deadlines. It says so before anything is sent.
fn withoutDeadline(err: anyerror, options: *HttpClient.RequestOptions) bool {
    if (err != error.ConcurrencyUnavailable or options.timeout_ns == 0) return false;
    options.timeout_ns = 0;
    return true;
}

/// Parse an OAuth2 token response (RFC 6749, 5.1). `expires_in` is kept within `[0, 7200]`: Google's
/// tokens last an hour, and a larger number would keep a dead token in the cache.
/// `error.InvalidTokenResponse` if there is no `access_token` of visible characters in it, or it is
/// not a bearer token.
pub fn parseTokenResponse(allocator: std.mem.Allocator, body: []const u8, now: i64) !Token {
    const parsed = std.json.parseFromSlice(TokenResponse, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidTokenResponse;
    defer parsed.deinit();

    const tr = parsed.value;
    if (tr.access_token != .string) return error.InvalidTokenResponse;
    const text = tr.access_token.string;
    defer std.crypto.secureZero(u8, @constCast(text));
    if (text.len == 0) return error.InvalidTokenResponse;
    // It becomes part of a header.
    for (text) |c| if (c <= ' ' or c >= 0x7f) return error.InvalidTokenResponse;
    if (tr.token_type) |kind| if (!std.ascii.eqlIgnoreCase(kind, "Bearer")) return error.InvalidTokenResponse;

    return .{
        .access_token = try allocator.dupe(u8, text),
        .expires_at = now +| std.math.clamp(tr.expires_in orelse 3600, 0, 7200),
        .allocator = allocator,
    };
}

const TokenResponse = struct {
    // Not `[]const u8`, which std.json also reads from an array of numbers.
    access_token: std.json.Value,
    expires_in: ?i64 = null,
    token_type: ?[]const u8 = null,
};
