// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Google Vertex AI client
//! Uses gcloud OAuth2 authentication for enterprise-grade AI
//!
//! Prerequisites: gcloud CLI installed and authenticated
//! - gcloud auth login
//! - gcloud auth application-default login

const std = @import("std");
const builtin = @import("builtin");

/// Pure Zig timer using Io.Timestamp (no libc)
const Timer = struct {
    start_ts: std.Io.Timestamp,
    io: std.Io,

    pub fn start(io: std.Io) Timer {
        return .{ .start_ts = std.Io.Timestamp.now(io, .awake), .io = io };
    }

    pub fn read(self: *const Timer) u64 {
        const elapsed = self.start_ts.untilNow(self.io, .awake);
        const ns = elapsed.toNanoseconds();
        return if (ns > 0) @intCast(ns) else 0;
    }
};

/// Get current Unix timestamp in seconds (pure Zig via Io)
fn getCurrentTimestamp(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");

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

    const VERTEX_API_BASE = "https://us-central1-aiplatform.googleapis.com/v1";
    const DEFAULT_LOCATION = "us-central1";
    const MAX_TURNS = 100;

    /// Available Vertex AI models
    pub const Models = struct {
        // Gemini (native Vertex generateContent)
        pub const GEMINI_PRO_2_5 = "gemini-2.5-pro";
        pub const GEMINI_FLASH_2_5 = "gemini-2.5-flash";
        pub const GEMINI_FLASH_LITE_2_5 = "gemini-2.5-flash-lite";
        pub const GEMINI_PRO_3 = "gemini-3-pro-preview";
        pub const GEMINI_FLASH_3 = "gemini-3-flash-preview";

        // MaaS — OpenAI chat/completions format (global endpoint)
        pub const DEEPSEEK_V3_2 = "deepseek-ai/deepseek-v3.2-maas";
        pub const DEEPSEEK_OCR = "deepseek-ai/deepseek-ocr-maas";
        pub const GLM_5 = "zai-org/glm-5-maas";

        // MaaS — Mistral rawPredict (europe-west4)
        pub const CODESTRAL_2 = "codestral-2";
        pub const MISTRAL_MEDIUM_3 = "mistral-medium-3";
        pub const MISTRAL_SMALL = "mistral-small-2503";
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

        var io_threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer io_threaded.deinit();
        const io = io_threaded.io();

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
        return self.sendMessageWithContext(prompt, &[_]common.AIMessage{}, config);
    }

    /// Send a message with conversation context
    pub fn sendMessageWithContext(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        const route = routeModel(config.model);

        // MaaS models use OpenAI or Mistral format
        if (route == .maas_openai or route == .maas_mistral) {
            return self.sendMaasMessage(prompt, context, config, route);
        }

        // Gemini native format below
        var timer = Timer.start(self.http_client.io());
        const token = try self.getAccessToken();

        var contents: std.ArrayList(u8) = .empty;
        defer contents.deinit(self.allocator);

        try contents.appendSlice(self.allocator, "[");

        for (context, 0..) |msg, i| {
            if (i > 0) try contents.appendSlice(self.allocator, ",");
            try self.appendMessage(&contents, msg);
        }

        if (context.len > 0) try contents.appendSlice(self.allocator, ",");
        // Append the current user prompt as a Vertex Content object via
        // std.json.Stringify on a temporary buffer.
        {
            var prompt_aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer prompt_aw.deinit();
            var prompt_jw: std.json.Stringify = .{ .writer = &prompt_aw.writer, .options = .{} };
            try prompt_jw.beginObject();
            try prompt_jw.objectField("role");
            try prompt_jw.write("user");
            try prompt_jw.objectField("parts");
            try prompt_jw.beginArray();
            try prompt_jw.beginObject();
            try prompt_jw.objectField("text");
            try prompt_jw.write(prompt);
            try prompt_jw.endObject();
            try prompt_jw.endArray();
            try prompt_jw.endObject();
            try contents.appendSlice(self.allocator, prompt_aw.written());
        }

        try contents.appendSlice(self.allocator, "]");

        var turn_count: u32 = 0;

        while (turn_count < config.max_turns) : (turn_count += 1) {
            const payload = try self.buildRequestPayload(contents.items, config);
            defer self.allocator.free(payload);

            const response = try self.makeRequest(config.model, token, payload);
            defer self.allocator.free(response);

            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                response,
                .{ .allocate = .alloc_always },
            );
            defer parsed.deinit();

            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;

            // usageMetadata reports the prompt and candidate counts separately.
            var input_tokens: u32 = 0;
            var output_tokens: u32 = 0;
            if (common.jsonGetObject(root, "usageMetadata")) |usage| {
                const prompt_tokens = common.jsonGetU32(usage, "promptTokenCount");
                const candidate_tokens = common.jsonGetU32(usage, "candidatesTokenCount");
                if (prompt_tokens != null or candidate_tokens != null) {
                    input_tokens = prompt_tokens orelse 0;
                    output_tokens = candidate_tokens orelse 0;
                } else if (common.jsonGetU32(usage, "totalTokenCount")) |total| {
                    output_tokens = total;
                }
            }

            const candidates = common.jsonGetArray(root, "candidates") orelse
                return common.AIError.InvalidResponse;
            if (candidates.len == 0) return common.AIError.InvalidResponse;
            const candidate = common.jsonObject(candidates[0]) orelse
                return common.AIError.InvalidResponse;
            const content = common.jsonGetObject(candidate, "content") orelse
                return common.AIError.InvalidResponse;
            const parts = common.jsonGetArray(content, "parts") orelse
                return common.AIError.InvalidResponse;

            // Check for function calls
            var has_function_call = false;
            for (parts) |part_value| {
                const part = common.jsonObject(part_value) orelse continue;
                if (part.get("functionCall") != null) {
                    has_function_call = true;
                    break;
                }
            }

            if (has_function_call) {
                // Extract function call details from response
                var func_result: std.ArrayList(u8) = .empty;
                defer func_result.deinit(self.allocator);

                for (parts) |part_value| {
                    const part = common.jsonObject(part_value) orelse continue;
                    if (common.jsonGetObject(part, "functionCall")) |fc| {
                        const func_name = common.jsonGetString(fc, "name") orelse "unknown";
                        // Build a text representation of the function call for the response
                        // In production, this would dispatch to actual tool implementations
                        if (func_result.items.len > 0) {
                            try func_result.appendSlice(self.allocator, "\n");
                        }
                        try func_result.appendSlice(self.allocator, "[Function call: ");
                        try func_result.appendSlice(self.allocator, func_name);

                        // Include arguments if available
                        if (common.jsonGetObject(fc, "args")) |args| {
                            try func_result.appendSlice(self.allocator, "(");
                            // Serialize args object keys as parameter hints
                            var args_iter = args.iterator();
                            var first = true;
                            while (args_iter.next()) |entry| {
                                if (!first) try func_result.appendSlice(self.allocator, ", ");
                                first = false;
                                try func_result.appendSlice(self.allocator, entry.key_ptr.*);
                                try func_result.appendSlice(self.allocator, "=...");
                            }
                            try func_result.appendSlice(self.allocator, ")");
                        }

                        try func_result.appendSlice(self.allocator, "]");
                    }
                }

                // If we only have function calls with no text, return the function call description
                if (func_result.items.len > 0) {
                    const elapsed_ns = timer.read();
                    return common.AIResponse{
                        .message = .{
                            .id = try common.generateId(self.allocator, self.http_client.io()),
                            .role = .assistant,
                            .content = try func_result.toOwnedSlice(self.allocator),
                            .timestamp = getCurrentTimestamp(self.http_client.io()),
                            .allocator = self.allocator,
                        },
                        .usage = .{
                            .input_tokens = input_tokens,
                            .output_tokens = output_tokens,
                        },
                        .metadata = .{
                            .model = try self.allocator.dupe(u8, config.model),
                            .provider = try self.allocator.dupe(u8, "vertex"),
                            .turns_used = turn_count + 1,
                            .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                            .allocator = self.allocator,
                        },
                    };
                }
            }

            // Extract text response
            var text_content: std.ArrayList(u8) = .empty;
            defer text_content.deinit(self.allocator);

            for (parts) |part_value| {
                const part = common.jsonObject(part_value) orelse continue;
                if (common.jsonGetString(part, "text")) |text| {
                    if (text_content.items.len > 0) {
                        try text_content.appendSlice(self.allocator, "\n");
                    }
                    try text_content.appendSlice(self.allocator, text);
                }
            }

            if (text_content.items.len == 0) {
                return common.AIError.InvalidResponse;
            }

            const elapsed_ns = timer.read();

            return common.AIResponse{
                .message = .{
                    .id = try common.generateId(self.allocator, self.http_client.io()),
                    .role = .assistant,
                    .content = try text_content.toOwnedSlice(self.allocator),
                    .timestamp = getCurrentTimestamp(self.http_client.io()),
                    .allocator = self.allocator,
                },
                .usage = .{
                    .input_tokens = input_tokens,
                    .output_tokens = output_tokens,
                },
                .metadata = .{
                    .model = try self.allocator.dupe(u8, config.model),
                    .provider = try self.allocator.dupe(u8, "vertex"),
                    .turns_used = turn_count + 1,
                    .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                    .allocator = self.allocator,
                },
            };
        }

        return common.AIError.MaxTurnsReached;
    }

    /// Send message via MaaS (OpenAI chat/completions or Mistral rawPredict format)
    fn sendMaasMessage(
        self: *VertexClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        route: ModelRoute,
    ) !common.AIResponse {
        var timer = Timer.start(self.http_client.io());
        const token = try self.getAccessToken();

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);

        try jw.objectField("messages");
        try jw.beginArray();
        if (config.system_prompt) |system| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("system");
            try jw.objectField("content");
            try jw.write(system);
            try jw.endObject();
        }
        for (context) |msg| {
            const role_str: []const u8 = switch (msg.role) {
                .user => "user",
                .assistant => "assistant",
                .system => "system",
                .tool => "tool",
            };
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(role_str);
            try jw.objectField("content");
            try jw.write(msg.content);
            try jw.endObject();
        }
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("content");
        try jw.write(prompt);
        try jw.endObject();
        try jw.endArray();

        try jw.objectField("max_tokens");
        try jw.write(config.max_tokens);
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.endObject();

        _ = route; // Both maas_openai and maas_mistral use this format
        const response = try self.makeRequest(config.model, token, aw.written());
        defer self.allocator.free(response);

        // Parse OpenAI-style response
        const parsed = try std.json.parseFromSlice(
            std.json.Value, self.allocator, response, .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        // choices[0].message.content
        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        const choices = common.jsonGetArray(root, "choices") orelse return common.AIError.InvalidResponse;
        if (choices.len == 0) return common.AIError.InvalidResponse;
        const choice = common.jsonObject(choices[0]) orelse return common.AIError.InvalidResponse;
        const message = common.jsonGetObject(choice, "message") orelse return common.AIError.InvalidResponse;
        const text = common.jsonGetString(message, "content") orelse return common.AIError.InvalidResponse;

        var input_tokens: u32 = 0;
        var output_tokens: u32 = 0;
        if (common.jsonGetObject(root, "usage")) |usage| {
            if (common.jsonGetU32(usage, "prompt_tokens")) |n| input_tokens = n;
            if (common.jsonGetU32(usage, "completion_tokens")) |n| output_tokens = n;
        }

        const elapsed_ns = timer.read();

        return common.AIResponse{
            .message = .{
                .id = try common.generateId(self.allocator, self.http_client.io()),
                .role = .assistant,
                .content = try self.allocator.dupe(u8, text),
                .timestamp = getCurrentTimestamp(self.http_client.io()),
                .allocator = self.allocator,
            },
            .usage = .{
                .input_tokens = input_tokens,
                .output_tokens = output_tokens,
            },
            .metadata = .{
                .model = try self.allocator.dupe(u8, config.model),
                .provider = try self.allocator.dupe(u8, "vertex-maas"),
                .turns_used = 1,
                .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                .allocator = self.allocator,
            },
        };
    }

    fn buildRequestPayload(
        self: *VertexClient,
        contents: []const u8,
        config: common.RequestConfig,
    ) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();

        // `contents` is already a serialised JSON array — splice raw.
        try jw.objectField("contents");
        try jw.beginWriteRaw();
        try aw.writer.writeAll(contents);
        jw.endWriteRaw();

        if (config.system_prompt) |system| {
            try jw.objectField("systemInstruction");
            try jw.beginObject();
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(system);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }

        try jw.objectField("generationConfig");
        try jw.beginObject();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("maxOutputTokens");
        try jw.write(config.max_tokens);
        try jw.objectField("topP");
        try jw.write(config.top_p);
        try jw.endObject();

        try jw.endObject();
        return aw.toOwnedSlice();
    }

    fn makeRequest(
        self: *VertexClient,
        model: []const u8,
        access_token: []const u8,
        payload: []const u8,
    ) ![]u8 {
        // Model name is caller-controlled and lands in the URL path.
        // Validate before interpolation — see common.validateModelName.
        try common.validateModelName(model);

        const route = routeModel(model);
        const endpoint = switch (route) {
            .gemini => try std.fmt.allocPrint(
                self.allocator,
                "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:generateContent",
                .{ self.location, self.project_id, self.location, model },
            ),
            .maas_openai => try std.fmt.allocPrint(
                self.allocator,
                "https://aiplatform.googleapis.com/v1beta1/projects/{s}/locations/global/endpoints/openapi/chat/completions",
                .{self.project_id},
            ),
            .maas_mistral => try std.fmt.allocPrint(
                self.allocator,
                "https://europe-west4-aiplatform.googleapis.com/v1/projects/{s}/locations/europe-west4/publishers/mistralai/models/{s}:rawPredict",
                .{ self.project_id, model },
            ),
        };
        defer self.allocator.free(endpoint);
        var target: []const u8 = endpoint;
        var redirected: ?[]u8 = null;
        defer if (redirected) |r| self.allocator.free(r);
        if (builtin.is_test) {
            if (self.test_api_root) |root| {
                const path_at = std.mem.indexOfScalarPos(u8, endpoint, "https://".len, '/') orelse
                    return common.AIError.InvalidRequest;
                redirected = try std.mem.concat(self.allocator, u8, &.{ root, endpoint[path_at..] });
                target = redirected.?;
            }
        }

        const auth_header = try std.fmt.allocPrint(
            self.allocator,
            "Bearer {s}",
            .{access_token},
        );
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.post(target, &headers, payload);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        return try self.allocator.dupe(u8, response.body);
    }

    fn handleErrorResponse(
        self: *VertexClient,
        status: std.http.Status,
        body: []const u8,
    ) common.AIError {
        _ = self;

        return switch (status) {
            .unauthorized, .forbidden => common.AIError.AuthenticationFailed,
            .too_many_requests => common.AIError.RateLimitExceeded,
            .bad_request => common.parseApiError(body),
            else => common.AIError.ApiRequestFailed,
        };
    }

    /// Write a single Vertex/Gemini Content object (role + parts[]) via
    /// the supplied std.json.Stringify writer. The writer must already be
    /// inside an array context.
    fn writeMessage(self: *VertexClient, jw: *std.json.Stringify, msg: common.AIMessage) !void {
        _ = self;
        const role: []const u8 = switch (msg.role) {
            .user => "user",
            .assistant => "model",
            else => "user",
        };
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write(role);
        try jw.objectField("parts");
        try jw.beginArray();
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(msg.content);
        try jw.endObject();
        try jw.endArray();
        try jw.endObject();
    }

    /// Old-API wrapper for back-compat — wraps writeMessage onto a buffer.
    fn appendMessage(self: *VertexClient, writer: *std.ArrayList(u8), msg: common.AIMessage) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
        try self.writeMessage(&jw, msg);
        try writer.appendSlice(self.allocator, aw.written());
    }

    /// Helper: Create default config for Gemini Pro on Vertex
    pub fn defaultConfig() common.RequestConfig {
        return .{
            .model = Models.GEMINI_PRO_2_5,
            .max_tokens = 65536,
            .temperature = 0.7,
        };
    }

    /// Helper: Create config for fast responses
    pub fn fastConfig() common.RequestConfig {
        return .{
            .model = Models.GEMINI_FLASH_2_5,
            .max_tokens = 65536,
            .temperature = 0.7,
        };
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

test "VertexClient config helpers" {
    const default_cfg = VertexClient.defaultConfig();
    try std.testing.expectEqualStrings(VertexClient.Models.GEMINI_PRO_2_5, default_cfg.model);

    const fast_cfg = VertexClient.fastConfig();
    try std.testing.expectEqualStrings(VertexClient.Models.GEMINI_FLASH_2_5, fast_cfg.model);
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
