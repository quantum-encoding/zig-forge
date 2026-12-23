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

pub const GcpContext = struct {
    allocator: std.mem.Allocator,
    http_client: hs.HttpClient,
    provider: gcp_auth.TokenProvider,
    project_id: []const u8,

    /// Initialize GCP context via autoDetect (SA key → Metadata → ADC).
    pub fn init(
        allocator: std.mem.Allocator,
        project_id: []const u8,
        environ_map: *const std.process.Environ.Map,
    ) !GcpContext {
        var http_client = try hs.HttpClient.init(allocator);
        errdefer http_client.deinit();

        const provider = try gcp_auth.autoDetect(
            allocator,
            &http_client,
            gcp_auth.SCOPE_CLOUD_PLATFORM,
            environ_map,
        );

        return .{
            .allocator = allocator,
            .http_client = http_client,
            .provider = provider,
            .project_id = project_id,
        };
    }

    pub fn deinit(self: *GcpContext) void {
        self.provider.deinit();
        self.http_client.deinit();
    }

    /// Authenticated GET
    pub fn get(self: *GcpContext, url: []const u8) !hs.HttpClient.Response {
        return gcp_auth.apiGet(&self.provider, &self.http_client, self.allocator, url);
    }

    /// Authenticated POST
    pub fn post(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        return gcp_auth.apiPost(&self.provider, &self.http_client, self.allocator, url, body);
    }

    /// Authenticated PATCH (Firestore upsert, etc.)
    pub fn patch(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        return gcp_auth.apiPatch(&self.provider, &self.http_client, self.allocator, url, body);
    }

    /// Authenticated PATCH with a fresh HTTP connection.
    /// Avoids stale connection pool issues after GET requests.
    pub fn patchFresh(self: *GcpContext, url: []const u8, body: []const u8) !hs.HttpClient.Response {
        var fresh = hs.HttpClient.init(self.allocator) catch return error.HttpError;
        defer fresh.deinit();
        return gcp_auth.apiPatch(&self.provider, &fresh, self.allocator, url, body);
    }

    /// Authenticated DELETE
    pub fn delete(self: *GcpContext, url: []const u8) !hs.HttpClient.Response {
        return gcp_auth.apiDelete(&self.provider, &self.http_client, self.allocator, url);
    }

    /// Authenticated streaming POST — returns SSE event reader
    pub fn postStreaming(self: *GcpContext, url: []const u8, body: []const u8) !*hs.HttpClient.StreamingResponse {
        return gcp_auth.apiPostStreaming(&self.provider, &self.http_client, self.allocator, url, body);
    }
};
