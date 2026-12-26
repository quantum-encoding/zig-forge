// GCP Context — TokenProvider + HttpClient for Firestore/BigQuery
// On Cloud Run: MetadataProvider (auto-tokens from metadata server)
// Locally: ServiceAccountProvider via GOOGLE_APPLICATION_CREDENTIALS env var
// Fallback: ADC from gcloud auth application-default login

const std = @import("std");
const gcp_auth = @import("gcp-auth");
const hs = @import("http-sentinel");

/// Holds the ID of the Google Cloud project, as for Google's own tools.
pub const PROJECT_VARIABLE = "GOOGLE_CLOUD_PROJECT";

/// The project to use. There is no default: a wrong one would mix up the data and the
/// bills of two projects. The ID becomes part of URLs, so nothing else may be in it.
pub fn projectFrom(environ_map: *const std.process.Environ.Map) error{ ProjectNotSet, ProjectInvalid }![]const u8 {
    const id = environ_map.get(PROJECT_VARIABLE) orelse return error.ProjectNotSet;
    if (id.len == 0) return error.ProjectNotSet;
    // 6 to 30 letters, digits and hyphens; older ones have a domain and a colon in front.
    const name = if (std.mem.indexOfScalar(u8, id, ':')) |c| id[c + 1 ..] else id;
    if (name.len < 6 or name.len > 30 or id.len > 100) return error.ProjectInvalid;
    if (!std.ascii.isLower(name[0]) or name[name.len - 1] == '-') return error.ProjectInvalid;
    for (id, 0..) |c, i| {
        const in_domain = i < id.len - name.len;
        const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or (in_domain and (c == '.' or c == ':'));
        if (!ok) return error.ProjectInvalid;
    }
    return id;
}

test "the project comes from the environment, and only a proper ID" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.ProjectNotSet, projectFrom(&env));
    try env.put(PROJECT_VARIABLE, "");
    try std.testing.expectError(error.ProjectNotSet, projectFrom(&env));
    for ([_][]const u8{ "my-project-123", "example.com:my-project" }) |id| {
        try env.put(PROJECT_VARIABLE, id);
        try std.testing.expectEqualStrings(id, try projectFrom(&env));
    }
    for ([_][]const u8{ "short", "My-Project", "1-project", "project-", "a/../b-project", "project?x=1", "project id", "a:b:project", "this-one-is-longer-than-thirty-letters" }) |id| {
        try env.put(PROJECT_VARIABLE, id);
        try std.testing.expectError(error.ProjectInvalid, projectFrom(&env));
    }
}

/// For all threads of the server. A token provider and an HTTP client each serve one thread at a time.
pub const GcpContext = struct {
    allocator: std.mem.Allocator,
    clients: hs.ClientPool,
    provider: gcp_auth.TokenProvider,
    project_id: []const u8,
    /// Guards `provider` and `failed_at`.
    lock: std.Io.Mutex = .init,
    failed_at: ?i64 = null,

    /// While Google's servers do not answer, one request in so many seconds waits for them. The
    /// others would wait in turn, each for as long as the first.
    const seconds_between_failures = 5;

    /// Initialize GCP context via autoDetect (credentials file → metadata → ADC).
    pub fn init(
        allocator: std.mem.Allocator,
        project_id: []const u8,
        environ_map: *const std.process.Environ.Map,
    ) !GcpContext {
        var clients: hs.ClientPool = .init(allocator, .{});
        errdefer clients.deinit();
        const client = try clients.acquire();
        defer clients.release(client);

        return .{
            .provider = try gcp_auth.autoDetect(allocator, client, gcp_auth.SCOPE_CLOUD_PLATFORM, environ_map),
            .allocator = allocator,
            .clients = clients,
            .project_id = project_id,
        };
    }

    pub fn deinit(self: *GcpContext) void {
        self.provider.deinit();
        self.clients.deinit();
    }

    /// A copy: the provider frees its own when another thread renews it.
    fn token(self: *GcpContext, client: *hs.HttpClient) ![]u8 {
        const io = self.clients.io;
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.failed_at) |at| {
            if (gcp_auth.epochSeconds(io) -| at < seconds_between_failures) return error.TokenUnavailable;
        }
        const current = self.provider.getToken(client) catch |err| {
            self.failed_at = gcp_auth.epochSeconds(io);
            return err;
        };
        self.failed_at = null;
        return self.allocator.dupe(u8, current);
    }

    fn Answer(comptime call: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(call)).@"fn".return_type.?).error_union.payload;
    }

    /// `call` is one of gcp_auth's `api…` functions, `rest` what it takes after the allocator.
    fn authorized(self: *GcpContext, client: *hs.HttpClient, comptime call: anytype, rest: anytype) anyerror!Answer(call) {
        const copy = try self.token(client);
        defer {
            std.crypto.secureZero(u8, copy);
            self.allocator.free(copy);
        }
        var held: gcp_auth.TokenProvider = .{ .static_token = .init(copy) };
        return @call(.auto, call, .{ &held, client, self.allocator } ++ rest);
    }

    fn pooled(self: *GcpContext, comptime call: anytype, rest: anytype) anyerror!Answer(call) {
        const client = try self.clients.acquire();
        defer self.clients.release(client);
        return self.authorized(client, call, rest);
    }

    /// Authenticated GET
    pub fn get(self: *GcpContext, url: []const u8) !hs.HttpClient.Response {
        return self.pooled(gcp_auth.apiGet, .{url});
    }

    /// Authenticated POST
    pub fn post(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        return self.pooled(gcp_auth.apiPost, .{ url, body });
    }

    /// Authenticated PATCH (Firestore upsert, etc.)
    pub fn patch(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        return self.pooled(gcp_auth.apiPatch, .{ url, body });
    }

    /// Authenticated PATCH with a fresh HTTP connection.
    /// Avoids stale connection pool issues after GET requests.
    pub fn patchFresh(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        var fresh: hs.HttpClient = .initWithIo(self.allocator, self.clients.io);
        defer fresh.deinit();
        return self.authorized(&fresh, gcp_auth.apiPatch, .{ url, body });
    }

    /// Authenticated DELETE
    pub fn delete(self: *GcpContext, url: []const u8) !hs.HttpClient.Response {
        return self.pooled(gcp_auth.apiDelete, .{url});
    }

    /// Authenticated streaming POST. The response is read whole, and does not need the client.
    pub fn postStreaming(self: *GcpContext, url: []const u8, body: []const u8) !*hs.HttpClient.StreamingResponse {
        return self.pooled(gcp_auth.apiPostStreaming, .{ url, body });
    }
};

test "a thread has its own copy of the token" {
    const a = std.testing.allocator;
    var ctx: GcpContext = .{
        .allocator = a,
        .clients = .initWithIo(a, std.testing.io, .{}),
        .provider = .{ .static_token = .init("ya29.test") },
        .project_id = "test-project",
    };
    defer ctx.clients.deinit();
    const client = try ctx.clients.acquire();
    defer ctx.clients.release(client);
    const mine = try ctx.token(client);
    defer a.free(mine);
    try std.testing.expectEqualStrings("ya29.test", mine);
    try std.testing.expect(mine.ptr != ctx.provider.static_token.token.ptr);
}
