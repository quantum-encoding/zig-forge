// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Google Vertex AI client: Gemini, and partner models through the same
//! project.
//!
//! Locations: https://cloud.google.com/vertex-ai/generative-ai/docs/learn/locations

const std = @import("std");
const builtin = @import("builtin");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");
const generate_content = @import("generate_content.zig");

fn jsonHeaders(auth: []const u8) [2]std.http.Header {
    return .{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    };
}

pub const VertexClient = struct {
    http_client: HttpClient,
    project_id: []const u8,
    location: []const u8,
    allocator: std.mem.Allocator,
    access_token: ?[]u8 = null,
    /// Test builds only: scheme and authority that replace Google's in every
    /// endpoint, so tests can serve published responses over loopback. The
    /// field is `void` outside tests; production endpoints are always Google.
    test_api_root: TestApiRoot = if (builtin.is_test) null else {},

    const TestApiRoot = if (builtin.is_test) ?[]const u8 else void;

    /// Current Gemini models are served on the global endpoint first, and
    /// some only there.
    pub const DEFAULT_LOCATION = "global";

    /// Vertex models. Any other id can be passed in `RequestConfig.model`.
    pub const Models = struct {
        // Gemini
        pub const GEMINI_CARBON_4 = "gemini-4-carbon";
        pub const GEMINI_NEON_4 = "gemini-4-neon";
        pub const GEMINI_HELIUM = "gemini-helium";
        // Partner models, OpenAI chat completions format
        pub const DEEPSEEK_V4_1_FLASH = "deepseek-ai/deepseek-v4.1-flash-1017-maas";
        // Partner models, Mistral rawPredict
        pub const CODESTRAL_2 = "codestral-2";
        pub const MISTRAL_MEDIUM_3 = "mistral-medium-3";
    };

    /// Model routing: determines which endpoint pattern to use.
    const ModelRoute = enum { gemini, maas_openai, maas_mistral };

    fn routeModel(model: []const u8) ModelRoute {
        // MaaS OpenAI-compatible (global endpoint)
        if (std.mem.startsWith(u8, model, "deepseek-ai/")) return .maas_openai;
        if (std.mem.startsWith(u8, model, "zai-org/")) return .maas_openai;
        // MaaS Mistral (rawPredict, europe-west4)
        if (std.mem.startsWith(u8, model, "codestral")) return .maas_mistral;
        if (std.mem.startsWith(u8, model, "mistral-")) return .maas_mistral;
        // Default: Gemini generateContent
        return .gemini;
    }

    pub const Config = struct {
        project_id: []const u8,
        location: []const u8 = DEFAULT_LOCATION,
    };

    /// Defense against CWE-918 host injection. Replaces the prior
    /// character-class filter (which let `.` through and would have
    /// allowed `location = "evil.com"` to pass) with a strict
    /// allowlist of known GCP regions for `location`, and the GCP
    /// project-id shape (lowercase + digits + hyphen, 6-30 chars,
    /// must start with a letter) for `project_id`. Both helpers live
    /// in common.zig so the gemini.zig and audio/google_tts.zig
    /// clients can apply the same checks.
    pub fn init(allocator: std.mem.Allocator, config: Config) !VertexClient {
        try common.validateGcpProjectId(config.project_id);
        try common.validateGcpLocation(config.location);
        return .{
            .http_client = try HttpClient.init(allocator),
            .project_id = config.project_id,
            .location = config.location,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *VertexClient) void {
        if (self.access_token) |token| {
            self.allocator.free(token);
        }
        self.http_client.deinit();
    }

    /// Get OAuth2 access token. Tries in order:
    /// 1. Cached token (from previous call)
    /// 2. `gcp-token-refresh`
    /// 3. `gcloud auth print-access-token`
    fn getAccessToken(self: *VertexClient) ![]const u8 {
        if (self.access_token) |token| return token;

        // Try gcp-token-refresh (fast, no interactive auth)
        if (self.runTokenCommand(&.{"gcp-token-refresh"})) |token| {
            self.access_token = token;
            return token;
        }

        // Fall back to gcloud CLI
        if (self.runTokenCommand(&.{ "gcloud", "auth", "print-access-token" })) |token| {
            self.access_token = token;
            return token;
        }

        std.debug.print("Error: Cannot get GCP access token\n", .{});
        std.debug.print("\nOptions:\n", .{});
        std.debug.print("  1. export GCLOUD_ACCESS_TOKEN=$(gcp-token-refresh)\n", .{});
        std.debug.print("  2. export GCLOUD_ACCESS_TOKEN=$(gcloud auth print-access-token)\n", .{});
        std.debug.print("  3. Install gcp-token-refresh: go install github.com/quantum-encoding/gcp-token-refresh@latest\n\n", .{});
        return common.AIError.AuthenticationFailed;
    }

    /// Run a token-fetch program and capture its trimmed stdout as the
    /// access token. `argv` is executed directly (no shell), so nothing in
    /// it is ever interpreted as shell syntax; callers pass fixed literals.
    /// The program is resolved through PATH, as `gcloud` itself expects.
    fn runTokenCommand(self: *VertexClient, argv: []const []const u8) ?[]u8 {
        if (argv.len == 0) return null;

        const io = self.http_client.io();
        const result = std.process.run(self.allocator, io, .{
            .argv = argv,
        }) catch return null;
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (result.term != .exited) return null;

        // Trim whitespace/newlines
        const trimmed = std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
        if (trimmed.len == 0) return null;
        return self.allocator.dupe(u8, trimmed) catch null;
    }

    /// Send a single message
    pub fn sendMessage(
        self: *VertexClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &.{}, config);
    }

    /// Send a message after the conversation in `context`. An empty `prompt`
    /// adds nothing: the context already ends with the user's turn, as after
    /// tool results.
    pub fn sendMessageWithContext(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        try common.validateModelName(config.model);
        const route = routeModel(config.model);
        if (route != .gemini) return self.sendMaasMessage(prompt, context, config, route);

        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);
        const payload = try generate_content.buildPayload(self.allocator, "vertex", prompt, context, config);
        defer self.allocator.free(payload);
        const body = try self.makeRequest(config, "generateContent", payload);
        defer self.allocator.free(body);

        const parsed = try exchange.parseObject(self.allocator, body);
        defer parsed.deinit();
        var reply = generate_content.parseReply(self.allocator, parsed.value.object) catch |err| {
            self.http_client.captureError(body);
            return err;
        };
        defer reply.deinit();
        return reply.finish(self.http_client.io(), started, config.model, "vertex");
    }

    /// Stream the reply's text to `callback`.
    pub fn sendMessageStreaming(
        self: *VertexClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        return self.sendMessageStreamingWithContext(prompt, &.{}, config, callback, cb_context);
    }

    /// Stream the reply's text to `callback`, after a conversation.
    pub fn sendMessageStreamingWithContext(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        var text: exchange.TextOnly = .{ .callback = callback, .context = cb_context };
        return self.sendMessageStreamingWithEvents(prompt, context, config, exchange.TextOnly.onEvent, &text);
    }

    /// Stream the reply as structured events, for an agent loop. See
    /// `common.StreamEvent`; slices inside events are transient.
    pub fn sendMessageStreamingWithEvents(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        try common.validateModelName(config.model);
        // The partner models have no event-stream path here.
        if (routeModel(config.model) != .gemini) return common.AIError.ProviderUnavailable;
        const payload = try generate_content.buildPayload(self.allocator, "vertex", prompt, context, config);
        defer self.allocator.free(payload);
        const endpoint = try self.endpointUrl(config.model, "streamGenerateContent?alt=sse");
        defer self.allocator.free(endpoint);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{try self.getAccessToken()});
        defer self.allocator.free(auth);
        var reader: generate_content.StreamReader = .init(self.allocator, "vertex", callback, cb_context);
        defer reader.deinit();
        return exchange.streamEvents(&self.http_client, config, endpoint, &jsonHeaders(auth), payload, &reader);
    }

    /// Partner models: OpenAI chat completions, or Mistral's rawPredict,
    /// which takes the same body.
    fn sendMaasMessage(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        route: ModelRoute,
    ) !common.AIResponse {
        std.debug.assert(route != .gemini);
        // Refused rather than dropped: this path carries text only.
        if (config.tools != null or config.images != null or config.server_tools != null) return common.AIError.InvalidRequest;
        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("messages");
        try jw.beginArray();
        if (config.system_prompt) |system| try jw.write(.{ .role = "system", .content = system });
        for (context) |msg| {
            if (msg.tool_calls != null or msg.tool_results != null) return common.AIError.InvalidRequest;
            try jw.write(.{ .role = msg.role.toString(), .content = msg.content });
        }
        if (prompt.len > 0) try jw.write(.{ .role = "user", .content = prompt });
        try jw.endArray();
        try jw.objectField("max_tokens");
        try jw.write(config.max_tokens);
        if (config.temperature != 1.0) {
            try jw.objectField("temperature");
            try jw.write(config.temperature);
        }
        if (config.top_p != 1.0) {
            try jw.objectField("top_p");
            try jw.write(config.top_p);
        }
        try jw.endObject();

        const body = try self.makeRequest(config, "", aw.written());
        defer self.allocator.free(body);
        const parsed = try exchange.parseObject(self.allocator, body);
        defer parsed.deinit();
        const root = parsed.value.object;

        const choices = common.jsonGetArray(root, "choices") orelse return common.AIError.InvalidResponse;
        if (choices.len == 0) return common.AIError.InvalidResponse;
        const choice = common.jsonObject(choices[0]) orelse return common.AIError.InvalidResponse;
        const message = common.jsonGetObject(choice, "message") orelse return common.AIError.InvalidResponse;
        var reply: exchange.Reply = .{ .allocator = self.allocator };
        defer reply.deinit();
        try reply.text.appendSlice(self.allocator, common.jsonGetString(message, "content") orelse return common.AIError.InvalidResponse);
        if (common.jsonGetString(root, "id")) |id| try reply.setId(id);
        if (common.jsonGetString(choice, "finish_reason")) |reason| try reply.setStopReason(reason);
        if (common.jsonGetObject(root, "usage")) |usage| {
            reply.usage.input_tokens = common.jsonGetU32(usage, "prompt_tokens") orelse 0;
            reply.usage.output_tokens = common.jsonGetU32(usage, "completion_tokens") orelse 0;
            if (common.jsonGetObject(usage, "prompt_tokens_details")) |details| {
                reply.usage.cache_read_tokens = common.jsonGetU32(details, "cached_tokens") orelse 0;
            }
        }
        return reply.finish(self.http_client.io(), started, config.model, "vertex-maas");
    }

    /// The URL for `model`; `method` is the Gemini method and its query.
    fn endpointUrl(self: *VertexClient, model: []const u8, method: []const u8) ![]u8 {
        const root = if (builtin.is_test) self.test_api_root else null;
        var host_buffer: [96]u8 = undefined;
        return switch (routeModel(model)) {
            .gemini => std.fmt.allocPrint(
                self.allocator,
                "{s}/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:{s}",
                .{ root orelse try apiRoot(&host_buffer, self.location), self.project_id, self.location, model, method },
            ),
            .maas_openai => std.fmt.allocPrint(
                self.allocator,
                "{s}/v1beta1/projects/{s}/locations/global/endpoints/openapi/chat/completions",
                .{ root orelse try apiRoot(&host_buffer, "global"), self.project_id },
            ),
            .maas_mistral => std.fmt.allocPrint(
                self.allocator,
                "{s}/v1/projects/{s}/locations/europe-west4/publishers/mistralai/models/{s}:rawPredict",
                .{ root orelse try apiRoot(&host_buffer, "europe-west4"), self.project_id, model },
            ),
        };
    }

    /// Scheme and host for a location: the global endpoint and the
    /// multi-regions do not follow the regional naming.
    fn apiRoot(buffer: []u8, location: []const u8) ![]const u8 {
        if (std.mem.eql(u8, location, "global")) return "https://aiplatform.googleapis.com";
        if (std.mem.eql(u8, location, "us") or std.mem.eql(u8, location, "eu"))
            return std.fmt.bufPrint(buffer, "https://aiplatform.{s}.rep.googleapis.com", .{location});
        return std.fmt.bufPrint(buffer, "https://{s}-aiplatform.googleapis.com", .{location});
    }

    fn makeRequest(self: *VertexClient, config: common.RequestConfig, method: []const u8, payload: []const u8) ![]u8 {
        const endpoint = try self.endpointUrl(config.model, method);
        defer self.allocator.free(endpoint);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{try self.getAccessToken()});
        defer self.allocator.free(auth);
        return exchange.postJson(&self.http_client, config, endpoint, &jsonHeaders(auth), payload);
    }

    /// General-purpose work, at the model's own thinking level.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.GEMINI_HELIUM, .max_tokens = 65536 };
    }

    /// Hard problems.
    pub fn reasoningConfig() common.RequestConfig {
        return .{ .model = Models.GEMINI_CARBON_4, .max_tokens = 65536, .reasoning_effort = .high };
    }
};

test "VertexClient initialization" {
    const allocator = std.testing.allocator;

    var client = try VertexClient.init(allocator, .{
        .project_id = "test-project",
        .location = "us-central1",
    });
    defer client.deinit();

    try std.testing.expectEqualStrings("test-project", client.project_id);
    try std.testing.expectEqualStrings("us-central1", client.location);
}

test "Vertex endpoints: global, multi-region and regional hosts" {
    // https://cloud.google.com/vertex-ai/generative-ai/docs/learn/locations and
    // the multi-region hosts of
    // https://platform.claude.com/docs/en/build-with-claude/claude-models-on-google-cloud/google-managed
    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com", try VertexClient.apiRoot(&buffer, "global"));
    try std.testing.expectEqualStrings("https://aiplatform.eu.rep.googleapis.com", try VertexClient.apiRoot(&buffer, "eu"));
    try std.testing.expectEqualStrings("https://europe-west4-aiplatform.googleapis.com", try VertexClient.apiRoot(&buffer, "europe-west4"));
}

test "VertexClient C1: init refuses a location or project that would change the token's host" {
    const allocator = std.testing.allocator;
    // findings.md C1: `location` is the host-name prefix of every Gemini
    // endpoint, so each of these sent the OAuth bearer token elsewhere.
    const hostile_locations = [_][]const u8{
        "evil.attacker.com#", "evil.com:443?", "evil.com/", "us-central1.evil.com", "user@evil.com", "",
    };
    for (hostile_locations) |location| {
        try std.testing.expectError(common.AIError.InvalidRequest, VertexClient.init(allocator, .{
            .project_id = "my-project-123",
            .location = location,
        }));
    }
    const hostile_projects = [_][]const u8{ "proj/../x", "proj?alt=sse", "proj#x", "evil.com", "a" };
    for (hostile_projects) |project_id| {
        try std.testing.expectError(common.AIError.InvalidRequest, VertexClient.init(allocator, .{
            .project_id = project_id,
            .location = "us-central1",
        }));
    }
}

test "VertexClient M3: the token command is an argv, never shell text" {
    const allocator = std.testing.allocator;
    var client = try VertexClient.init(allocator, .{ .project_id = "my-project-123" });
    defer client.deinit();
    // A shell would split "a b;c" and expand "$(id)"; argv-mode exec hands
    // both to echo verbatim.
    const out = client.runTokenCommand(&.{ "echo", "a b;c", "$(id)" }) orelse return error.TestUnexpectedResult;
    defer allocator.free(out);
    try std.testing.expectEqualStrings("a b;c $(id)", out);
}

// ── Provider golden ─────────────────────────────────────────────────────
//
// Google's published example response for Vertex `generateContent`
// (testdata/README.md has the source URL), replayed over loopback through
// the test-only `test_api_root`.

const test_server = @import("test_server.zig");

test "Vertex golden: Google-published GenerateContentResponse through the Gemini route" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(@embedFile("testdata/google-send-chat-prompts-response.json")));
    defer server.deinit();

    var client = try VertexClient.init(allocator, .{ .project_id = "my-project-123", .location = "europe-west4" });
    defer client.deinit();
    client.access_token = try allocator.dupe(u8, "ya29.test-token");
    var root_buf: [64]u8 = undefined;
    client.test_api_root = try server.url(&root_buf, "");

    var response = client.sendMessage("Why is the sky blue?", .{ .model = "gemini-2.5-flash" }) catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expect(std.mem.startsWith(u8, response.message.content, "You're right to ask that! Rainbows are a beautiful"));
    try std.testing.expectEqual(@as(usize, 1178), response.message.content.len);
    try std.testing.expectEqual(@as(u32, 22), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 256), response.usage.output_tokens);

    try std.testing.expectEqualStrings(
        "/v1/projects/my-project-123/locations/europe-west4/publishers/google/models/gemini-2.5-flash:generateContent",
        server.target(),
    );
    try std.testing.expectEqualStrings("Bearer ya29.test-token", server.header("authorization").?);
}
