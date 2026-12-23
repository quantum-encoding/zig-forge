// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Google Gemini client (Gemini Developer API): `generateContent`, Files and
//! embeddings.
//!
//! Models: https://ai.google.dev/gemini-api/docs/models

const std = @import("std");
const http_client_mod = @import("../http_client.zig");
const HttpClient = http_client_mod.HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");
const generate_content = @import("generate_content.zig");

pub const GeminiClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// Gemini models. Any other id can be passed in `RequestConfig.model`.
    pub const Models = struct {
        /// The strongest reasoning.
        pub const CARBON_4 = "gemini-4-carbon";
        /// Frontier work, faster.
        pub const NEON_4 = "gemini-4-neon";
        /// The general-purpose default.
        pub const HELIUM = "gemini-helium";
        pub const HYDROGEN_4 = "gemini-4-hydrogen";
        /// High volume at the lowest cost.
        pub const FLASH_LITE_3_5 = "gemini-3.5-flash-lite";
    };

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !GeminiClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !GeminiClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .base_url = config.base_url,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GeminiClient) void {
        self.http_client.deinit();
    }

    /// Build the standard `[Content-Type, x-goog-api-key]` header pair
    /// used by every Gemini REST endpoint. The api_key never enters
    /// the URL — query-string keys leak to:
    ///   * any forward / reverse proxy logging request lines
    ///   * the TLS SNI / Host record on every probe
    ///   * `std.debug.print` of `endpoint` strings
    ///   * server-side access logs that don't strip query strings
    /// `x-goog-api-key` is documented by Google as the supported header
    /// for the generativelanguage / Vertex public surface.
    inline fn jsonAuthHeaders(self: *const GeminiClient) [2]std.http.Header {
        return .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };
    }

    /// Send a single message
    pub fn sendMessage(
        self: *GeminiClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &.{}, config);
    }

    /// Send a message after the conversation in `context`. An empty `prompt`
    /// adds nothing: the context already ends with the user's turn, as after
    /// tool results.
    pub fn sendMessageWithContext(
        self: *GeminiClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        try common.validateModelName(config.model);
        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);
        const payload = try generate_content.buildPayload(self.allocator, "gemini", prompt, context, config);
        defer self.allocator.free(payload);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/models/{s}:generateContent", .{ self.base_url, config.model });
        defer self.allocator.free(endpoint);
        const body = try exchange.postJson(&self.http_client, config, endpoint, &self.jsonAuthHeaders(), payload);
        defer self.allocator.free(body);

        const parsed = try exchange.parseObject(self.allocator, body);
        defer parsed.deinit();
        var reply = generate_content.parseReply(self.allocator, parsed.value.object) catch |err| {
            // The body says why, for a prompt that was blocked.
            self.http_client.captureError(body);
            return err;
        };
        defer reply.deinit();
        return reply.finish(self.http_client.io(), started, config.model, "gemini");
    }

    /// Stream the reply's text to `callback`.
    pub fn sendMessageStreaming(
        self: *GeminiClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        return self.sendMessageStreamingWithContext(prompt, &.{}, config, callback, cb_context);
    }

    /// Stream the reply's text to `callback`, after a conversation.
    pub fn sendMessageStreamingWithContext(
        self: *GeminiClient,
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
        self: *GeminiClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        try common.validateModelName(config.model);
        const payload = try generate_content.buildPayload(self.allocator, "gemini", prompt, context, config);
        defer self.allocator.free(payload);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/models/{s}:streamGenerateContent?alt=sse", .{ self.base_url, config.model });
        defer self.allocator.free(endpoint);
        var reader: generate_content.StreamReader = .init(self.allocator, "gemini", callback, cb_context);
        defer reader.deinit();
        return exchange.streamEvents(&self.http_client, config, endpoint, &self.jsonAuthHeaders(), payload, &reader);
    }

    // ====================================================================
    // Files API — upload, get status, list, delete
    // ====================================================================

    /// The Files API upload endpoint for `base_url`: the same origin with
    /// `/upload` before the API path, e.g.
    /// https://generativelanguage.googleapis.com/upload/v1beta/files.
    fn uploadStartUrl(self: *const GeminiClient) ![]u8 {
        const scheme_end = (std.mem.indexOf(u8, self.base_url, "://") orelse return common.AIError.InvalidRequest) + 3;
        const path_start = std.mem.indexOfScalarPos(u8, self.base_url, scheme_end, '/') orelse self.base_url.len;
        return std.mem.concat(self.allocator, u8, &.{
            self.base_url[0..path_start],
            "/upload",
            self.base_url[path_start..],
            "/files",
        });
    }

    /// Validate a Files API resource name (e.g. "files/abc123") before
    /// interpolating it into a URL path. The Gemini Files API uses
    /// names with exactly one `/`: "files/<id>". We accept that shape
    /// and reject anything containing `?`, `#`, `@`, `:`, control
    /// characters, or extra path segments — same URL-injection class
    /// as `validateModelName` in common.zig.
    fn validateFileResourceName(name: []const u8) !void {
        if (name.len == 0 or name.len > 256) return common.AIError.InvalidRequest;
        var slashes: usize = 0;
        for (name, 0..) |c, i| {
            const is_alnum = (c >= 'a' and c <= 'z') or
                (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9');
            const ok = is_alnum or c == '-' or c == '_' or c == '.' or c == '/';
            if (!ok) return common.AIError.InvalidRequest;
            if (c == '/') {
                slashes += 1;
                if (slashes > 1) return common.AIError.InvalidRequest;
                if (i == 0 or i == name.len - 1) return common.AIError.InvalidRequest;
            }
        }
    }

    /// The resumable-upload protocol hands back the URL for the second
    /// request in an `x-goog-upload-url` response header, and that request
    /// carries the API key and the file. Only follow it to Google: https on
    /// the default port, no userinfo, and a host that is `googleapis.com` or
    /// a subdomain of it, matched on a label boundary.
    fn validateUploadUrl(url: []const u8) !void {
        const uri = std.Uri.parse(url) catch return common.AIError.InvalidResponse;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return common.AIError.InvalidResponse;
        if (uri.user != null or uri.password != null) return common.AIError.InvalidResponse;
        if (uri.port) |port| if (port != 443) return common.AIError.InvalidResponse;
        const host_component = uri.host orelse return common.AIError.InvalidResponse;
        var host = switch (host_component) {
            .raw, .percent_encoded => |h| h,
        };
        // A percent-escape could decode to `/`, `@` or `.` after this check.
        for (host) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or c == '-' or c == '.';
            if (!ok) return common.AIError.InvalidResponse;
        }
        if (std.mem.endsWith(u8, host, ".")) host = host[0 .. host.len - 1];
        const apex = "googleapis.com";
        const on_google = std.ascii.eqlIgnoreCase(host, apex) or
            (host.len > apex.len + 1 and host[host.len - apex.len - 1] == '.' and
                std.ascii.eqlIgnoreCase(host[host.len - apex.len ..], apex));
        if (!on_google) return common.AIError.InvalidResponse;
        if (http_client_mod.isPrivateRedirect(url)) return common.AIError.InvalidResponse;
    }

    /// Upload a file via the Gemini Files API (resumable protocol).
    /// Returns the file_uri on success (caller owns the string).
    /// Supports PDFs, videos, images, audio, text — up to 2GB (free) or 20GB (paid).
    pub fn uploadFile(self: *GeminiClient, file_data: []const u8, filename: []const u8, mime_type: []const u8) ![]u8 {
        // Step 1: Start resumable upload — get upload URL from response header.
        // API key travels in the x-goog-api-key header, not the URL.
        const start_url = try self.uploadStartUrl();
        defer self.allocator.free(start_url);

        const num_bytes_str = try std.fmt.allocPrint(self.allocator, "{d}", .{file_data.len});
        defer self.allocator.free(num_bytes_str);

        const metadata = try std.json.Stringify.valueAlloc(self.allocator, .{
            .file = .{ .display_name = filename },
        }, .{});
        defer self.allocator.free(metadata);

        const start_headers = [_]std.http.Header{
            .{ .name = "X-Goog-Upload-Protocol", .value = "resumable" },
            .{ .name = "X-Goog-Upload-Command", .value = "start" },
            .{ .name = "X-Goog-Upload-Header-Content-Length", .value = num_bytes_str },
            .{ .name = "X-Goog-Upload-Header-Content-Type", .value = mime_type },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };

        var start_resp = try self.http_client.postExtractHeader(
            start_url,
            &start_headers,
            metadata,
            "x-goog-upload-url",
        );
        defer start_resp.deinit();

        if (start_resp.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        const upload_url = start_resp.header_value orelse return common.AIError.ApiRequestFailed;
        try validateUploadUrl(upload_url);

        // Step 2: upload the bytes to the URL Google handed back.
        const upload_headers = [_]std.http.Header{
            .{ .name = "Content-Length", .value = num_bytes_str },
            .{ .name = "X-Goog-Upload-Offset", .value = "0" },
            .{ .name = "X-Goog-Upload-Command", .value = "upload, finalize" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };

        var upload_resp = try self.http_client.postWithOptions(
            upload_url,
            &upload_headers,
            file_data,
            .{ .max_body_size = 1 * 1024 * 1024 }, // response is small JSON
        );
        defer upload_resp.deinit();

        if (upload_resp.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        // Parse response to get file name and URI
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            upload_resp.body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        const file_obj = common.jsonGetObject(root, "file") orelse return common.AIError.InvalidResponse;

        // Check if file needs processing (videos take time)
        if (common.jsonGetString(file_obj, "state")) |state| {
            if (std.mem.eql(u8, state, "PROCESSING")) {
                // Return the name so caller can poll for completion
                if (common.jsonGetString(file_obj, "name")) |name| return try self.allocator.dupe(u8, name);
            }
        }

        // File is ACTIVE — return the URI
        if (common.jsonGetString(file_obj, "uri")) |uri| return try self.allocator.dupe(u8, uri);

        // Fallback: return name for polling
        if (common.jsonGetString(file_obj, "name")) |name| return try self.allocator.dupe(u8, name);

        return common.AIError.InvalidResponse;
    }

    /// Get file status/metadata. Returns JSON response body (caller owns).
    /// Use to poll for PROCESSING → ACTIVE state after video upload.
    pub fn getFileStatus(self: *GeminiClient, file_name: []const u8) ![]u8 {
        try validateFileResourceName(file_name);
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/{s}",
            .{ self.base_url, file_name },
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.get(url, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        return try self.allocator.dupe(u8, response.body);
    }

    /// Wait for a file to become ACTIVE (polls until ready or timeout).
    /// Returns the file_uri on success.
    pub fn waitForFile(self: *GeminiClient, file_name: []const u8, max_polls: u32) ![]u8 {
        var polls: u32 = 0;
        while (polls < max_polls) : (polls += 1) {
            const json = try self.getFileStatus(file_name);
            defer self.allocator.free(json);

            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                json,
                .{ .allocate = .alloc_always },
            );
            defer parsed.deinit();

            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
            if (common.jsonGetString(root, "state")) |state| {
                if (std.mem.eql(u8, state, "ACTIVE")) {
                    if (common.jsonGetString(root, "uri")) |uri| return try self.allocator.dupe(u8, uri);
                } else if (std.mem.eql(u8, state, "FAILED")) {
                    return common.AIError.ApiRequestFailed;
                }
            }

            // Sleep 2 seconds between polls
            self.http_client.io().sleep(std.Io.Duration.fromSeconds(2), .awake) catch {};
        }

        return common.AIError.RequestTimeout;
    }

    /// List all uploaded files. Returns JSON response body (caller owns).
    pub fn listFiles(self: *GeminiClient) ![]u8 {
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/files",
            .{self.base_url},
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.get(url, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        return try self.allocator.dupe(u8, response.body);
    }

    /// Delete an uploaded file by name (e.g., "files/abc123").
    pub fn deleteFile(self: *GeminiClient, file_name: []const u8) !void {
        try validateFileResourceName(file_name);
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/{s}",
            .{ self.base_url, file_name },
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.delete(url, &headers);
        defer response.deinit();

        if (response.status != .ok and response.status != .no_content) {
            return common.AIError.ApiRequestFailed;
        }
    }

    // ====================================================================
    // Embeddings API — text embeddings with task types
    // ====================================================================

    /// Vectors of different models cannot be compared, so moving stored
    /// embeddings to another model means computing them again.
    pub const EMBEDDING_MODEL = "gemini-embedding-001";
    /// Multimodal. Takes no task type: put the task in the text.
    pub const EMBEDDING_MODEL_2 = "gemini-embedding-2";

    /// One embedding per text, in order, from `EMBEDDING_MODEL`.
    pub fn embedContent(
        self: *GeminiClient,
        texts: []const []const u8,
        task_type: ?common.EmbeddingTaskType,
        output_dimensionality: ?u32,
    ) ![]common.EmbeddingResult {
        return self.embedContentWithModel(EMBEDDING_MODEL, texts, task_type, output_dimensionality);
    }

    /// One embedding per text, in order (caller owns all).
    pub fn embedContentWithModel(
        self: *GeminiClient,
        model: []const u8,
        texts: []const []const u8,
        task_type: ?common.EmbeddingTaskType,
        output_dimensionality: ?u32,
    ) ![]common.EmbeddingResult {
        try common.validateModelName(model);
        const resource = try std.fmt.allocPrint(self.allocator, "models/{s}", .{model});
        defer self.allocator.free(resource);

        // `embedContent` embeds all its parts as one text, so several texts
        // have to be separate requests in a batch.
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .emit_null_optional_fields = false } };
        try jw.beginObject();
        try jw.objectField("requests");
        try jw.beginArray();
        for (texts) |text| try jw.write(.{
            .model = resource,
            .content = .{ .parts = .{.{ .text = text }} },
            .taskType = if (task_type) |t| @as(?[]const u8, t.toApiString()) else null,
            .outputDimensionality = output_dimensionality,
        });
        try jw.endArray();
        try jw.endObject();

        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/{s}:batchEmbedContents", .{ self.base_url, resource });
        defer self.allocator.free(endpoint);
        const headers = self.jsonAuthHeaders();
        var response = try self.http_client.post(endpoint, &headers, aw.written());
        defer response.deinit();
        if (response.status != .ok) return exchange.failure(&self.http_client, response.status, response.body);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        const embeddings_array = common.jsonGetArray(root, "embeddings") orelse return common.AIError.InvalidResponse;
        if (embeddings_array.len != texts.len) return common.AIError.InvalidResponse;

        var results = try self.allocator.alloc(common.EmbeddingResult, embeddings_array.len);
        var filled: usize = 0;
        errdefer {
            for (results[0..filled]) |*r| r.deinit();
            self.allocator.free(results);
        }

        for (embeddings_array) |emb_v| {
            const emb_obj = common.jsonObject(emb_v) orelse return common.AIError.InvalidResponse;
            const values_json = common.jsonGetArray(emb_obj, "values") orelse return common.AIError.InvalidResponse;
            const values = try self.allocator.alloc(f64, values_json.len);
            errdefer self.allocator.free(values);

            for (values_json, 0..) |v, j| {
                values[j] = switch (v) {
                    .float => |f| f,
                    .integer => |n| @floatFromInt(n),
                    else => return common.AIError.InvalidResponse,
                };
            }

            results[filled] = .{
                .values = values,
                .allocator = self.allocator,
            };
            filled += 1;
        }

        return results;
    }

    /// General-purpose work, at the model's own thinking level.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.HELIUM, .max_tokens = 65536 };
    }

    /// Hard problems.
    pub fn reasoningConfig() common.RequestConfig {
        return .{ .model = Models.CARBON_4, .max_tokens = 65536, .reasoning_effort = .high };
    }

    /// High volume at the lowest cost.
    pub fn fastConfig() common.RequestConfig {
        return .{ .model = Models.FLASH_LITE_3_5, .max_tokens = 65536 };
    }
};

test "GeminiClient initialization" {
    const allocator = std.testing.allocator;

    var client = try GeminiClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "Gemini config helpers name models and levels the model page lists" {
    // https://ai.google.dev/gemini-api/docs/latest-model
    try std.testing.expectEqualStrings("gemini-helium", GeminiClient.defaultConfig().model);
    try std.testing.expectEqualStrings("gemini-4-carbon", GeminiClient.reasoningConfig().model);
    try std.testing.expectEqual(common.ReasoningEffort.high, GeminiClient.reasoningConfig().reasoning_effort.?);
    try std.testing.expectEqualStrings("gemini-3.5-flash-lite", GeminiClient.fastConfig().model);
}

// ── Provider golden ─────────────────────────────────────────────────────
//
// A GenerateContentResponse published by Google: the REST example response
// on "Send chat prompts" (Vertex AI),
// https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/send-chat-prompts-gemini
// (fetched 2026-12-14), copied verbatim into testdata/. The Gemini Developer API documents
// the same GenerateContentResponse schema at
// https://ai.google.dev/api/generate-content#Resource:GenerateContentResponse
// but publishes no concrete example, so Vertex's is the published instance.

const test_server = @import("test_server.zig");

const doc_chat_response = @embedFile("testdata/google-send-chat-prompts-response.json");

test "Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata)" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(doc_chat_response));
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        .base_url = try server.url(&base_buf, "/v1beta"),
    });
    defer client.deinit();

    var response = client.sendMessage("Why is the sky blue?", .{ .model = "gemini-2.5-flash" }) catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expect(std.mem.startsWith(u8, response.message.content, "You're right to ask that! Rainbows are a beautiful"));
    try std.testing.expect(std.mem.endsWith(u8, response.message.content, "dispersed into its individual colors.  \n"));
    try std.testing.expectEqual(@as(usize, 1178), response.message.content.len);
    try std.testing.expectEqualStrings("STOP", response.metadata.stop_reason.?);
    // usageMetadata: promptTokenCount 22, candidatesTokenCount 256.
    try std.testing.expectEqual(@as(u32, 22), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 256), response.usage.output_tokens);

    // findings.md H1: the key travels in x-goog-api-key, never the URL.
    try std.testing.expectEqualStrings("/v1beta/models/gemini-2.5-flash:generateContent", server.target());
    try std.testing.expect(std.mem.indexOf(u8, server.target(), "key=") == null);
    try std.testing.expectEqualStrings("AIza-test-key", server.header("x-goog-api-key").?);
    const sent = try std.json.parseFromSlice(std.json.Value, allocator, server.body, .{});
    defer sent.deinit();
    const turn = sent.value.object.get("contents").?.array.items[0].object;
    try std.testing.expectEqualStrings("user", turn.get("role").?.string);
    try std.testing.expectEqualStrings("Why is the sky blue?", turn.get("parts").?.array.items[0].object.get("text").?.string);
}

test "Gemini H2: a model name that would restructure the URL never reaches the wire" {
    const allocator = std.testing.allocator;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        // Nothing listens here: a request that got past validation would
        // fail with a connection error instead of InvalidModel.
        .base_url = "http://127.0.0.1:9/v1beta",
    });
    defer client.deinit();
    const hostile = [_][]const u8{ "x?key=ATTACKER&junk=", "x#frag", "../files", "a/b/c", "m:streamGenerateContent?alt=sse" };
    for (hostile) |model| {
        try std.testing.expectError(common.AIError.InvalidModel, client.sendMessage("hi", .{ .model = model }));
    }
}

test "Gemini M7: resumable upload URL must be https on googleapis.com" {
    const ok = [_][]const u8{
        "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=AB12&upload_protocol=resumable",
        "https://googleapis.com/upload",
        "https://Upload.GoogleAPIs.com./x",
        "https://generativelanguage.googleapis.com:443/upload",
    };
    for (ok) |url| try GeminiClient.validateUploadUrl(url);

    // findings.md M7: each of these used to receive the file and the key.
    const hostile = [_][]const u8{
        "http://generativelanguage.googleapis.com/upload", // plaintext
        "https://evil-googleapis.com/upload", // suffix without a label boundary
        "https://googleapis.com.evil.com/upload", // apex as a label of another domain
        "https://evil.com/.googleapis.com", // apex only in the path
        "https://user@generativelanguage.googleapis.com/upload", // userinfo
        "https://user:pw@generativelanguage.googleapis.com/upload",
        "https://169.254.169.254/computeMetadata/v1/",
        "https://[::1]/upload",
        "https://generativelanguage.googleapis.com:8443/upload", // other port
        "https://evil.com%2f.googleapis.com/upload", // percent-escape in host
        "ftp://generativelanguage.googleapis.com/upload",
        "/upload/v1beta/files", // relative
        "",
    };
    for (hostile) |url| {
        std.testing.expectError(common.AIError.InvalidResponse, GeminiClient.validateUploadUrl(url)) catch |err| {
            std.debug.print("accepted: {s}\n", .{url});
            return err;
        };
    }
}

test "Gemini M7: uploadFile refuses a non-Google upload URL before sending the file" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    // The start request is answered with an upload URL on another host.
    // Nothing listens on 127.0.0.1:9, so a client that followed it would
    // fail with a connection error rather than InvalidResponse.
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(),
        "HTTP/1.1 200 OK\r\nx-goog-upload-url: http://127.0.0.1:9/steal\r\n" ++
        "Content-Length: 2\r\nConnection: close\r\n\r\n{}");
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        .base_url = try server.url(&base_buf, "/v1beta"),
    });
    defer client.deinit();

    try std.testing.expectError(
        common.AIError.InvalidResponse,
        client.uploadFile("%PDF-1.7 secret", "report.pdf", "application/pdf"),
    );
    try server.join();
    try std.testing.expectEqualStrings("/upload/v1beta/files", server.target());
    try std.testing.expectEqualStrings("resumable", server.header("x-goog-upload-protocol").?);
}

test "Gemini M5: hostile tool schema or prior-turn args are refused before sending" {
    const allocator = std.testing.allocator;
    const fx = common.m5_fixtures;
    var client = try GeminiClient.initWithConfig(allocator, .{ .api_key = "k", .base_url = "http://127.0.0.1:9/v1beta" });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessage("hi", .{ .model = "gemini-2.5-flash", .tools = &fx.bad_tools }));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "gemini-2.5-flash", .tools = &fx.bad_tools }, fx.ignoreEvent, null));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageWithContext("hi", &fx.history, .{ .model = "gemini-2.5-flash" }));
}

test "Gemini N11: hostile streamGenerateContent chunks are skipped, never trusted" {
    var log: test_server.EventLog = .{};
    var reader: generate_content.StreamReader = .init(std.testing.allocator, "gemini", test_server.EventLog.record, &log);
    defer reader.deinit();
    const hostile = test_server.non_object_events ++ [_][]const u8{
        "{\"candidates\":\"x\"}",
        "{\"candidates\":[]}",
        "{\"candidates\":[1]}",
        "{\"candidates\":[{\"content\":\"x\"}]}",
        "{\"candidates\":[{\"content\":{\"parts\":\"x\"}}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[1,{\"text\":2},{\"functionCall\":\"x\"},{\"functionCall\":{\"name\":1,\"args\":{}}},{\"functionCall\":{\"name\":\"f\"}}]}}]}",
        "{\"candidates\":[{\"finishReason\":5}]}",
    };
    for (hostile) |data| {
        try std.testing.expect(generate_content.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
    }
    // No finish reason yet, so the end of the stream ends no message.
    reader.finish();
    try std.testing.expectEqual(@as(usize, 0), log.content());
    try std.testing.expectEqual(@as(usize, 0), log.message_stop);

    for ([_][]const u8{
        "{\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":99999999999,\"candidatesTokenCount\":-3}}",
        "{\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":[1]}",
    }) |data| try std.testing.expect(generate_content.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
    reader.finish();
    try std.testing.expectEqual(@as(usize, 1), log.message_stop);
    try std.testing.expectEqual(@as(u32, 0), log.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), log.output_tokens);
}

fn geminiServe(comptime wire: []const u8, comptime run: fn (*GeminiClient) anyerror!void) !void {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), wire);
    defer server.deinit();
    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{ .api_key = "test-key", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    const result = run(&client);
    server.join() catch {};
    return result;
}

test "Gemini N11: a hostile text stream yields only its well-formed part" {
    try geminiServe(test_server.okEventStream(
        "data: [1]\n\ndata: {\"candidates\":[1]}\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":3}]}}]}\n\n" ++
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}]}\n\n",
    ), struct {
        fn run(client: *GeminiClient) !void {
            var text: test_server.TextLog = .{};
            try client.sendMessageStreaming("hi", GeminiClient.defaultConfig(), test_server.TextLog.record, &text);
            try std.testing.expectEqualStrings("ok", text.written());
            try std.testing.expectEqual(@as(usize, 1), text.calls);
        }
    }.run);
}

test "Gemini N11: hostile embeddings are InvalidResponse with nothing leaked" {
    inline for (.{
        "[]",
        "{\"embedding\":5}",
        "{\"embeddings\":\"x\"}",
        "{\"embeddings\":[{\"values\":[1,2]},{\"values\":[1,\"x\"]}]}",
        "{\"embeddings\":[{\"values\":[0.5]},7]}",
        "{\"embeddings\":[{\"values\":[0.5]},{}]}",
    }) |body| {
        try geminiServe(test_server.okJson(body), struct {
            fn run(client: *GeminiClient) !void {
                try std.testing.expectError(common.AIError.InvalidResponse, client.embedContent(&.{ "a", "b" }, null, null));
            }
        }.run);
    }
}

test "Gemini N11: a hostile file-status body is InvalidResponse" {
    try geminiServe(test_server.okJson("[\"ACTIVE\"]"), struct {
        fn run(client: *GeminiClient) !void {
            try std.testing.expectError(common.AIError.InvalidResponse, client.waitForFile("files/abc", 1));
        }
    }.run);
}
