// GCP Auth — Pure Zig Google Cloud authentication library.
//
// Provides OAuth2 token acquisition for GCP services via multiple strategies:
//   - Service Account (JWT assertion with RS256 signing)
//   - Application Default Credentials (refresh token exchange)
//   - Metadata Server (GCE/Cloud Run instance identity)
//   - Static Token (testing / manual injection)
//
// Every Google Cloud API is just REST with `Authorization: Bearer {token}`.
// This library handles getting and refreshing that token.

const std = @import("std");
const http_sentinel = @import("http-sentinel");
const HttpClient = http_sentinel.HttpClient;

pub const rsa = @import("rsa.zig");
pub const jwt = @import("jwt.zig");
const endpoint = @import("endpoint.zig");
pub const parseTokenResponse = endpoint.parseTokenResponse;

const TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token";
const METADATA_TOKEN_URL = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token";
const METADATA_PROJECT_URL = "http://metadata.google.internal/computeMetadata/v1/project/project-id";

/// Allowed token endpoint hostnames. Prevents SSRF via attacker-controlled
/// token_uri in service account JSON redirecting signed JWTs to arbitrary URLs.
/// These are compared EXACTLY against the parsed URI authority host (never as a
/// substring) — see `isAllowedTokenUri`.
const allowed_token_hosts = [_][]const u8{
    "oauth2.googleapis.com",
    "accounts.google.com",
};

/// Default scope covering most GCP services.
pub const SCOPE_CLOUD_PLATFORM = "https://www.googleapis.com/auth/cloud-platform";

/// Get current epoch seconds from an Io handle (real/wall-clock time).
pub fn epochSeconds(io: std.Io) i64 {
    const ts = io.vtable.now(io.userdata, .real);
    return @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_s));
}

pub const Token = struct {
    access_token: []u8,
    expires_at: i64, // epoch seconds
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Token) void {
        std.crypto.secureZero(u8, self.access_token);
        self.allocator.free(self.access_token);
    }

    pub fn isExpired(self: *const Token, now_epoch: i64) bool {
        // Refresh 60 seconds before actual expiry.
        // Use saturating subtraction to prevent underflow when expires_at is
        // near i64 min (which would wrap to a huge positive, making an expired
        // token appear valid).
        const threshold = @max(self.expires_at -| 60, std.math.minInt(i64));
        return now_epoch >= threshold;
    }
};

/// Puts what `fetched` has in the cache. When that failed, the old token goes on for as long as it
/// is good: it is renewed a minute before its end.
fn renewed(cached: *?Token, fetched: anytype, now: i64) ![]const u8 {
    const new = fetched catch |err| {
        if (cached.*) |*old| if (now < old.expires_at) return old.access_token;
        return err;
    };
    if (cached.*) |*old| old.deinit();
    cached.* = new;
    return cached.*.?.access_token;
}

pub const TokenError = error{
    TokenExchangeFailed,
    MetadataUnavailable,
    InvalidTokenResponse,
    InvalidCredentials,
    NoCredentialsFound,
    HttpError,
    OutOfMemory,
};

/// A cached, auto-refreshing token source. For one thread at a time: a refresh frees the token
/// that another thread may still be reading.
pub const TokenProvider = union(enum) {
    service_account: ServiceAccountProvider,
    adc: ADCProvider,
    metadata: MetadataProvider,
    static_token: StaticProvider,

    /// Get a valid access token, refreshing if expired.
    /// The returned token string is borrowed — valid until the next getToken() call or deinit().
    pub fn getToken(self: *TokenProvider, client: *HttpClient) ![]const u8 {
        const io = client.io();
        return switch (self.*) {
            .service_account => |*p| p.getToken(client, io),
            .adc => |*p| p.getToken(client, io),
            .metadata => |*p| p.getToken(client, io),
            .static_token => |*p| p.getToken(),
        };
    }

    /// Get the authorization header value ("Bearer {token}").
    /// Caller owns the returned string.
    pub fn getAuthHeader(self: *TokenProvider, allocator: std.mem.Allocator, client: *HttpClient) ![]u8 {
        const token = try self.getToken(client);
        return std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    }

    pub fn deinit(self: *TokenProvider) void {
        switch (self.*) {
            .service_account => |*p| p.deinit(),
            .adc => |*p| p.deinit(),
            .metadata => |*p| p.deinit(),
            .static_token => {},
        }
    }
};

// ============================================================================
// Service Account Provider — JWT assertion flow
// ============================================================================

pub const ServiceAccountProvider = struct {
    allocator: std.mem.Allocator,
    client_email: []u8,
    private_key: rsa.RsaPrivateKey,
    token_uri: []u8,
    scope: []u8,
    cached_token: ?Token,

    pub fn fromJson(allocator: std.mem.Allocator, json_bytes: []const u8, scope: []const u8) !ServiceAccountProvider {
        const parsed = std.json.parseFromSlice(ServiceAccountJson, allocator, json_bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.InvalidCredentials;
        defer parsed.deinit();

        const sa = parsed.value;
        // Of the parser's arena, which does not wipe what it frees.
        defer std.crypto.secureZero(u8, @constCast(sa.private_key));

        const private_key = rsa.parsePrivateKeyPem(allocator, sa.private_key) catch return error.InvalidCredentials;
        errdefer {
            var pk = private_key;
            pk.deinit();
        }

        const client_email = try allocator.dupe(u8, sa.client_email);
        errdefer allocator.free(client_email);

        // Validate token_uri against allowlist to prevent SSRF.
        // An attacker-controlled SA JSON could redirect the signed JWT assertion
        // to an arbitrary URL, leaking credentials or hitting internal services.
        const raw_uri = sa.token_uri orelse TOKEN_ENDPOINT;
        if (!isAllowedTokenUri(raw_uri)) return error.InvalidCredentials;

        const token_uri = try allocator.dupe(u8, raw_uri);
        errdefer allocator.free(token_uri);

        const scope_owned = try allocator.dupe(u8, scope);

        return .{
            .allocator = allocator,
            .client_email = client_email,
            .private_key = private_key,
            .token_uri = token_uri,
            .scope = scope_owned,
            .cached_token = null,
        };
    }

    pub fn fromFile(allocator: std.mem.Allocator, path: []const u8, scope: []const u8) !ServiceAccountProvider {
        // Pure Zig file read via std.Io.Dir (no std.fs, no libc)
        var io_threaded: std.Io.Threaded = .init(allocator, .{});
        const io = io_threaded.io();
        const json_bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch
            return error.NoCredentialsFound;
        defer wipeAndFree(allocator, json_bytes);

        return fromJson(allocator, json_bytes, scope);
    }

    pub fn getToken(self: *ServiceAccountProvider, client: *HttpClient, io: std.Io) ![]const u8 {
        const now = epochSeconds(io);
        if (self.cached_token) |*t| {
            if (!t.isExpired(now)) return t.access_token;
        }

        const fetched = self.fetch(client, now);
        return renewed(&self.cached_token, fetched, epochSeconds(io));
    }

    fn fetch(self: *ServiceAccountProvider, client: *HttpClient, now: i64) !Token {
        const assertion = try jwt.createSignedJwt(self.allocator, &self.private_key, .{
            .issuer = self.client_email,
            .scope = self.scope,
            .audience = self.token_uri,
        }, now);
        defer wipeAndFree(self.allocator, assertion);

        const body = try std.fmt.allocPrint(self.allocator,
            "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion={s}",
            .{assertion},
        );
        defer wipeAndFree(self.allocator, body);
        return endpoint.exchangeToken(self.allocator, client, self.token_uri, body, now);
    }

    pub fn deinit(self: *ServiceAccountProvider) void {
        if (self.cached_token) |*t| t.deinit();
        self.private_key.deinit();
        self.allocator.free(self.client_email);
        self.allocator.free(self.token_uri);
        self.allocator.free(self.scope);
    }
};

const ServiceAccountJson = struct {
    client_email: []const u8,
    private_key: []const u8,
    token_uri: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
};

// ============================================================================
// ADC Provider — Application Default Credentials (refresh token)
// ============================================================================

pub const ADCProvider = struct {
    allocator: std.mem.Allocator,
    client_id: []u8,
    client_secret: []u8,
    refresh_token: []u8,
    cached_token: ?Token,

    /// Load ADC from the standard well-known location.
    /// Uses environ_map for HOME lookup (pure Zig, no std.process.getEnvVarOwned).
    pub fn init(allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map) !ADCProvider {
        const home = if (environ_map) |em| em.get("HOME") orelse return error.NoCredentialsFound else return error.NoCredentialsFound;

        const path = try std.fmt.allocPrint(allocator, "{s}/.config/gcloud/application_default_credentials.json", .{home});
        defer allocator.free(path);

        return initFromFile(allocator, path);
    }

    pub fn initFromFile(allocator: std.mem.Allocator, path: []const u8) !ADCProvider {
        // Pure Zig file read via std.Io.Dir
        var io_threaded: std.Io.Threaded = .init(allocator, .{});
        const io = io_threaded.io();
        const json_bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch
            return error.NoCredentialsFound;
        defer wipeAndFree(allocator, json_bytes);

        return initFromJson(allocator, json_bytes);
    }

    pub fn initFromJson(allocator: std.mem.Allocator, json_bytes: []const u8) !ADCProvider {
        const parsed = std.json.parseFromSlice(ADCJson, allocator, json_bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.InvalidCredentials;
        defer parsed.deinit();

        const adc = parsed.value;
        defer for ([_][]const u8{ adc.client_secret, adc.refresh_token }) |secret| std.crypto.secureZero(u8, @constCast(secret));

        const client_id = try allocator.dupe(u8, adc.client_id);
        errdefer allocator.free(client_id);
        const client_secret = try allocator.dupe(u8, adc.client_secret);
        errdefer wipeAndFree(allocator, client_secret);
        const refresh_token = try allocator.dupe(u8, adc.refresh_token);

        return .{
            .allocator = allocator,
            .client_id = client_id,
            .client_secret = client_secret,
            .refresh_token = refresh_token,
            .cached_token = null,
        };
    }

    pub fn getToken(self: *ADCProvider, client: *HttpClient, io: std.Io) ![]const u8 {
        const now = epochSeconds(io);
        if (self.cached_token) |*t| {
            if (!t.isExpired(now)) return t.access_token;
        }

        const fetched = self.fetch(client, now);
        return renewed(&self.cached_token, fetched, epochSeconds(io));
    }

    fn fetch(self: *ADCProvider, client: *HttpClient, now: i64) !Token {
        const body = try self.form();
        defer wipeAndFree(self.allocator, body);
        return endpoint.exchangeToken(self.allocator, client, TOKEN_ENDPOINT, body, now);
    }

    /// The caller owns it, and wipes it.
    pub fn form(self: *const ADCProvider) ![]u8 {
        const id = try jwt.urlEncode(self.allocator, self.client_id);
        defer self.allocator.free(id);
        const secret = try jwt.urlEncode(self.allocator, self.client_secret);
        defer wipeAndFree(self.allocator, secret);
        const refresh = try jwt.urlEncode(self.allocator, self.refresh_token);
        defer wipeAndFree(self.allocator, refresh);
        return std.fmt.allocPrint(self.allocator, "client_id={s}&client_secret={s}&refresh_token={s}&grant_type=refresh_token", .{ id, secret, refresh });
    }

    pub fn deinit(self: *ADCProvider) void {
        if (self.cached_token) |*t| t.deinit();
        self.allocator.free(self.client_id);
        // Zero secrets before freeing — prevents recovery from heap forensics
        std.crypto.secureZero(u8, self.client_secret);
        self.allocator.free(self.client_secret);
        std.crypto.secureZero(u8, self.refresh_token);
        self.allocator.free(self.refresh_token);
    }
};

const ADCJson = struct {
    client_id: []const u8,
    client_secret: []const u8,
    refresh_token: []const u8,
};

// ============================================================================
// Metadata Provider — GCE/Cloud Run metadata server
// ============================================================================

pub const MetadataProvider = struct {
    allocator: std.mem.Allocator,
    cached_token: ?Token,

    pub fn init(allocator: std.mem.Allocator) MetadataProvider {
        return .{
            .allocator = allocator,
            .cached_token = null,
        };
    }

    pub fn getToken(self: *MetadataProvider, client: *HttpClient, io: std.Io) ![]const u8 {
        const now = epochSeconds(io);
        if (self.cached_token) |*t| {
            if (!t.isExpired(now)) return t.access_token;
        }

        const fetched = endpoint.metadataToken(self.allocator, client, METADATA_TOKEN_URL, now);
        return renewed(&self.cached_token, fetched, epochSeconds(io));
    }

    pub fn deinit(self: *MetadataProvider) void {
        if (self.cached_token) |*t| t.deinit();
    }
};

// ============================================================================
// Static Provider — for testing or manual token injection
// ============================================================================

pub const StaticProvider = struct {
    token: []const u8,

    pub fn init(token: []const u8) StaticProvider {
        return .{ .token = token };
    }

    pub fn getToken(self: *StaticProvider) ![]const u8 {
        return self.token;
    }
};

// ============================================================================
// Auto-detection
// ============================================================================

/// Detect credentials in priority order:
/// 1. The file that GOOGLE_APPLICATION_CREDENTIALS names, of a service account or a user. When it is
///    not there or not usable that is an error, as in Google's libraries: whoever names a file does
///    not want to be somebody else.
/// 2. GCP metadata server (Cloud Run / GCE)
/// 3. Application Default Credentials (~/.config/gcloud/...)
pub fn autoDetect(allocator: std.mem.Allocator, client: *HttpClient, scope: []const u8, environ_map: ?*const std.process.Environ.Map) !TokenProvider {
    if (environ_map) |em| {
        if (em.get("GOOGLE_APPLICATION_CREDENTIALS")) |path| {
            if (path.len > 0) return fromCredentialsFile(allocator, path, scope);
        }
    }

    if (endpoint.isMetadataServer(client, METADATA_PROJECT_URL)) {
        return .{ .metadata = MetadataProvider.init(allocator) };
    }

    // 3. Application Default Credentials
    {
        const adc = ADCProvider.init(allocator, environ_map) catch |err| switch (err) {
            error.NoCredentialsFound, error.InvalidCredentials => null,
            else => return err,
        };
        if (adc) |provider| return .{ .adc = provider };
    }

    return error.NoCredentialsFound;
}

fn fromCredentialsFile(allocator: std.mem.Allocator, path: []const u8, scope: []const u8) !TokenProvider {
    var io_threaded: std.Io.Threaded = .init(allocator, .{});
    const json_bytes = std.Io.Dir.cwd().readFileAlloc(io_threaded.io(), path, allocator, .limited(1024 * 1024)) catch
        return error.NoCredentialsFound;
    defer wipeAndFree(allocator, json_bytes);
    return fromCredentials(allocator, json_bytes, scope);
}

fn fromCredentials(allocator: std.mem.Allocator, json_bytes: []const u8, scope: []const u8) !TokenProvider {
    const kind = std.json.parseFromSlice(struct { type: []const u8 }, allocator, json_bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidCredentials;
    defer kind.deinit();
    if (std.mem.eql(u8, kind.value.type, "service_account"))
        return .{ .service_account = try ServiceAccountProvider.fromJson(allocator, json_bytes, scope) };
    if (std.mem.eql(u8, kind.value.type, "authorized_user"))
        return .{ .adc = try ADCProvider.initFromJson(allocator, json_bytes) };
    return error.InvalidCredentials;
}

// ============================================================================
// Shared helpers
// ============================================================================

fn wipeAndFree(allocator: std.mem.Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    allocator.free(secret);
}

/// Validate that a token URI points to a known Google endpoint.
///
/// SECURITY: The URI is parsed with `std.Uri` and its authority *host* is
/// compared EXACTLY (case-insensitive) against the allowlist. A substring /
/// `indexOf` match is unsafe — it accepts SSRF payloads such as
/// `https://evil.com/?x=://oauth2.googleapis.com/` (the allowed token appears
/// in the query string) or `https://oauth2.googleapis.com@evil.com/` (the
/// allowed name is smuggled into userinfo), causing the signed JWT assertion to
/// be POSTed to the attacker host. See CLAUDE.md anti-pattern class #5.
pub fn isAllowedTokenUri(uri: []const u8) bool {
    const parsed = std.Uri.parse(uri) catch return false;

    // Scheme must be exactly https (RFC 3986 §3.1: scheme is case-insensitive).
    if (!std.ascii.eqlIgnoreCase(parsed.scheme, "https")) return false;

    // Extract the percent-decoded authority host. A URI with no host
    // (e.g. `https:///token`, an opaque or relative reference) is rejected.
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    // Zig 0.17 moved std.Uri.getHost to std.Io.net.HostName.fromUri.
    const HostName = std.Io.net.HostName;
    const host_name = if (@hasDecl(HostName, "fromUri"))
        HostName.fromUri(parsed, &host_buf)
    else
        parsed.getHost(&host_buf);
    const host = (host_name catch return false).bytes;

    for (allowed_token_hosts) |allowed| {
        if (std.ascii.eqlIgnoreCase(host, allowed)) return true;
    }
    return false;
}

// ============================================================================
// Convenience: GCP API client helper
// ============================================================================

/// Helper for making authenticated GCP API calls.
/// Usage:
///   var auth = try gcp.autoDetect(allocator, &client, gcp.SCOPE_CLOUD_PLATFORM);
///   defer auth.deinit();
///
///   // Firebase REST API
///   var resp = try gcp.apiGet(&auth, &client, allocator,
///       "https://firestore.googleapis.com/v1/projects/my-proj/databases/(default)/documents/users/abc");
///
///   // BigQuery insert
///   var resp = try gcp.apiPost(&auth, &client, allocator,
///       "https://bigquery.googleapis.com/bigquery/v2/projects/my-proj/datasets/ds/tables/t/insertAll",
///       body_json);
pub fn apiGet(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
) !HttpClient.Response {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.get(url, &.{
        .{ .name = "Authorization", .value = auth_header },
    });
}

pub fn apiPost(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
) !HttpClient.Response {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.post(url, &.{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/json" },
    }, body);
}

/// Authenticated streaming POST — returns SSE event reader for real-time token streaming.
/// Caller MUST call response.deinit() when done.
pub fn apiPostStreaming(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
) !*HttpClient.StreamingResponse {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.postStreaming(url, &.{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "text/event-stream" },
    }, body);
}

pub fn apiPut(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
) !HttpClient.Response {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.put(url, &.{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/json" },
    }, body);
}

pub fn apiPatch(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
) !HttpClient.Response {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.patch(url, &.{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Content-Type", .value = "application/json" },
    }, body);
}

pub fn apiDelete(
    auth: *TokenProvider,
    client: *HttpClient,
    allocator: std.mem.Allocator,
    url: []const u8,
) !HttpClient.Response {
    const token = try auth.getToken(client);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    return client.delete(url, &.{
        .{ .name = "Authorization", .value = auth_header },
    });
}

test {
    std.testing.refAllDecls(@This());
}

test "a failed renewal leaves the old token for as long as it is good" {
    const a = std.testing.allocator;
    const failed: anyerror!Token = error.TokenExchangeFailed;
    var cached: ?Token = .{ .access_token = try a.dupe(u8, "old"), .expires_at = 1000, .allocator = a };
    defer if (cached) |*t| t.deinit();
    try std.testing.expectEqualStrings("old", try renewed(&cached, failed, 999));
    try std.testing.expectError(error.TokenExchangeFailed, renewed(&cached, failed, 1000));
    const fresh: anyerror!Token = .{ .access_token = try a.dupe(u8, "new"), .expires_at = 2000, .allocator = a };
    try std.testing.expectEqualStrings("new", try renewed(&cached, fresh, 1000));
}

test "the file that is named decides who we are" {
    const a = std.testing.allocator;
    var client = try HttpClient.init(a);
    defer client.deinit();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("GOOGLE_APPLICATION_CREDENTIALS", "/dev/null/not-there.json");
    try std.testing.expectError(error.NoCredentialsFound, autoDetect(a, &client, "s", &env));
    try env.put("GOOGLE_APPLICATION_CREDENTIALS", "/dev/null");
    try std.testing.expectError(error.InvalidCredentials, autoDetect(a, &client, "s", &env));

    for ([_][]const u8{ "{}", "{\"type\":\"external_account\"}", "{\"type\":\"service_account\"}", "{\"type\":\"authorized_user\"}" }) |json| {
        try std.testing.expectError(error.InvalidCredentials, fromCredentials(a, json, "s"));
    }
    var user = try fromCredentials(a, "{\"type\":\"authorized_user\",\"client_id\":\"i\",\"client_secret\":\"c\",\"refresh_token\":\"r\"}", "s");
    defer user.deinit();
    try std.testing.expect(user == .adc);
}

fn loadUser(allocator: std.mem.Allocator) !void {
    var user = try ADCProvider.initFromJson(allocator, "{\"client_id\":\"i\",\"client_secret\":\"c\",\"refresh_token\":\"r\"}");
    defer user.deinit();
    allocator.free(try user.form());
}

test "no allocation that fails leaks" {
    // initFromJson says InvalidCredentials for want of memory in the parser as well.
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = n });
        loadUser(failing.allocator()) catch {
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            continue;
        };
        break;
    }
}
