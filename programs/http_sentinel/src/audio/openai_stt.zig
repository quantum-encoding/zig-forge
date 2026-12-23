// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! OpenAI Speech-to-Text client
//! Model of choice: gpt-transcribe
//!
//! API Documentation: https://platform.openai.com/docs/guides/speech-to-text

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const types = @import("types.zig");
const multipart = @import("../multipart.zig");
const common = @import("../ai/common.zig");

pub const OpenAISTTClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,
    /// Unix seconds, for tests; null reads the system clock.
    clock: ?i64 = null,
    /// API root; tests point it away from the real one.
    base_url: []const u8 = OPENAI_API_BASE,

    const OPENAI_API_BASE = "https://api.openai.com/v1";
    const MAX_FILE_SIZE = 25 * 1024 * 1024; // 25 MB limit

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !OpenAISTTClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = api_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *OpenAISTTClient) void {
        self.http_client.deinit();
    }

    /// Transcribe audio to text
    pub fn transcribe(self: *OpenAISTTClient, request: types.STTRequest) !types.STTResponse {
        try self.refuseRetired(request.model);
        if (request.audio_data.len > MAX_FILE_SIZE) {
            return types.STTError.FileTooLarge;
        }

        const response_body = try self.makeMultipartRequest(
            "/audio/transcriptions",
            request,
        );
        defer self.allocator.free(response_body);

        return self.parseResponse(response_body, request.response_format);
    }

    /// Transcribe audio file with default settings
    pub fn transcribeSimple(self: *OpenAISTTClient, audio_data: []const u8) !types.STTResponse {
        return self.transcribe(.{ .audio_data = audio_data });
    }

    /// Transcribe with a specific model
    pub fn transcribeWithModel(
        self: *OpenAISTTClient,
        audio_data: []const u8,
        model: types.STTModel,
    ) !types.STTResponse {
        return self.transcribe(.{
            .audio_data = audio_data,
            .model = model,
        });
    }

    /// Refuse a model its provider has shut down, before anything is sent.
    fn refuseRetired(self: *OpenAISTTClient, model: types.STTModel) types.STTError!void {
        const now = self.clock orelse std.Io.Timestamp.now(self.http_client.io(), .real).toSeconds();
        const message = types.Shutdown.reached(model.shutdown(), now) orelse return;
        self.http_client.captureError(message);
        return types.STTError.ModelRetired;
    }

    /// Translate audio to English (whisper-1 only). Deprecated: the endpoint
    /// and the model stop on 2027-02-26.
    pub fn translate(self: *OpenAISTTClient, audio_data: []const u8) !types.STTResponse {
        try self.refuseRetired(.whisper_1);
        if (audio_data.len > MAX_FILE_SIZE) {
            return types.STTError.FileTooLarge;
        }

        const request = types.STTRequest{
            .audio_data = audio_data,
            .model = .whisper_1, // Translation only supports whisper-1
        };

        const response_body = try self.makeMultipartRequest(
            "/audio/translations",
            request,
        );
        defer self.allocator.free(response_body);

        return self.parseResponse(response_body, request.response_format);
    }

    fn makeMultipartRequest(
        self: *OpenAISTTClient,
        endpoint_path: []const u8,
        request: types.STTRequest,
    ) ![]u8 {
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}{s}",
            .{ self.base_url, endpoint_path },
        );
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(
            self.allocator,
            "Bearer {s}",
            .{self.api_key},
        );
        defer self.allocator.free(auth_header);

        var body = try self.buildMultipartBody(request);
        defer body.deinit();

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = body.content_type },
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.post(endpoint, &headers, body.bytes);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status);
        }

        return try self.allocator.dupe(u8, response.body);
    }

    pub fn buildMultipartBody(self: *OpenAISTTClient, request: types.STTRequest) !multipart.Body {
        var temp_buf: [32]u8 = undefined;
        var parts: [6]multipart.Part = undefined;
        var n: usize = 0;

        parts[n] = .{
            .name = "file",
            .filename = request.filename,
            .content_type = "application/octet-stream",
            .data = request.audio_data,
        };
        n += 1;
        parts[n] = .{ .name = "model", .data = request.model.toString() };
        n += 1;
        parts[n] = .{ .name = "response_format", .data = request.response_format.toString() };
        n += 1;
        if (request.language) |lang| {
            parts[n] = .{
                // gpt-transcribe takes a list instead and refuses the other field.
                .name = if (request.model == .gpt_transcribe) "languages[]" else "language",
                .data = lang,
            };
            n += 1;
        }
        if (request.prompt) |prompt| {
            if (request.model.supportsPrompt()) {
                parts[n] = .{ .name = "prompt", .data = prompt };
                n += 1;
            }
        }
        if (request.temperature != 0.0) {
            parts[n] = .{
                .name = "temperature",
                .data = try std.fmt.bufPrint(&temp_buf, "{d:.2}", .{request.temperature}),
            };
            n += 1;
        }

        return multipart.build(self.allocator, self.http_client.io(), parts[0..n]);
    }

    fn parseResponse(
        self: *OpenAISTTClient,
        response_body: []const u8,
        format: types.STTResponseFormat,
    ) !types.STTResponse {
        switch (format) {
            .text, .srt, .vtt => {
                // Plain text response
                return types.STTResponse{
                    .text = try self.allocator.dupe(u8, response_body),
                    .allocator = self.allocator,
                };
            },
            .json, .verbose_json, .diarized_json => {
                // JSON response - extract text field
                const parsed = try std.json.parseFromSlice(
                    std.json.Value,
                    self.allocator,
                    response_body,
                    .{ .allocate = .alloc_always },
                );
                defer parsed.deinit();

                const root = common.jsonObject(parsed.value) orelse return types.STTError.InvalidResponse;
                const text_value = common.jsonGetString(root, "text") orelse return types.STTError.InvalidResponse;
                const text = try self.allocator.dupe(u8, text_value);
                errdefer self.allocator.free(text);

                const language: ?[]u8 = if (common.jsonGetString(root, "language")) |lang|
                    try self.allocator.dupe(u8, lang)
                else
                    null;

                const duration: ?f64 = if (root.get("duration")) |dur| switch (dur) {
                    .float => |f| f,
                    .integer => |i| @floatFromInt(i),
                    else => null,
                } else null;

                return types.STTResponse{
                    .text = text,
                    .language = language,
                    .duration = duration,
                    .allocator = self.allocator,
                };
            },
        }
    }

    fn handleErrorResponse(self: *OpenAISTTClient, status: std.http.Status) types.STTError {
        _ = self;
        return switch (status) {
            .unauthorized, .forbidden => types.STTError.InvalidApiKey,
            .too_many_requests => types.STTError.RateLimitExceeded,
            .bad_request => types.STTError.InvalidRequest,
            .payload_too_large => types.STTError.FileTooLarge,
            else => types.STTError.ServerError,
        };
    }

    // ============================================================
    // Helper configurations
    // ============================================================

    /// Default STT request (gpt-transcribe, text format)
    pub fn defaultRequest(audio_data: []const u8) types.STTRequest {
        return .{ .audio_data = audio_data };
    }

    /// Whisper request with timestamps
    pub fn whisperRequest(audio_data: []const u8) types.STTRequest {
        return .{
            .audio_data = audio_data,
            .model = .whisper_1,
            .response_format = .verbose_json,
        };
    }
};

test "OpenAISTTClient initialization" {
    const allocator = std.testing.allocator;

    var client = try OpenAISTTClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "STTRequest defaults" {
    const req = OpenAISTTClient.defaultRequest("test");
    try std.testing.expectEqual(types.STTModel.gpt_transcribe, req.model);
    try std.testing.expectEqual(types.STTResponseFormat.text, req.response_format);
}

test "OpenAISTTClient C4/L2: hostile filename stays inside its part, boundary is per-request" {
    const allocator = std.testing.allocator;
    var client = try OpenAISTTClient.init(allocator, "test-key");
    defer client.deinit();

    // findings.md C4: with the filename interpolated raw and the boundary
    // fixed, this closed the file part and added a second `model` field.
    const hostile = "poc.wav\"\r\n\r\n------ZigAudioBoundary7MA4YWxkTrZu0gW\r\n" ++
        "Content-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-evil";
    const request: types.STTRequest = .{
        .audio_data = "RIFF",
        .filename = hostile,
        .model = .whisper_1,
        .prompt = "context",
    };

    var body = try client.buildMultipartBody(request);
    defer body.deinit();
    const parts = try multipart.testing.split(allocator, body);
    defer allocator.free(parts);

    try std.testing.expectEqual(@as(usize, 4), parts.len);
    try std.testing.expectEqualStrings(
        "Content-Disposition: form-data; name=\"file\"; filename=\"poc.wav%22%0D%0A%0D%0A" ++
            "------ZigAudioBoundary7MA4YWxkTrZu0gW%0D%0AContent-Disposition: form-data; " ++
            "name=%22model%22%0D%0A%0D%0Awhisper-evil\"\r\nContent-Type: application/octet-stream",
        parts[0].headers,
    );
    try std.testing.expectEqualStrings("Content-Disposition: form-data; name=\"model\"", parts[1].headers);
    try std.testing.expectEqualStrings("whisper-1", parts[1].data);
    try std.testing.expectEqualStrings("context", parts[3].data);

    // findings.md L2: the boundary was a constant, so file bytes could be
    // crafted to close the envelope. Two bodies must not share one.
    var again = try client.buildMultipartBody(request);
    defer again.deinit();
    try std.testing.expect(!std.mem.eql(u8, body.content_type, again.content_type));
}

test "OpenAI transcription after the shutdown: whisper-1 and translation are refused, gpt-transcribe is not" {
    var client = try OpenAISTTClient.init(std.testing.allocator, "sk-test");
    defer client.deinit();
    client.base_url = "http://127.0.0.1:1";
    client.clock = 1_803_600_000; // 2027-02-26
    try std.testing.expectError(error.ModelRetired, client.transcribe(.{ .audio_data = "RIFF", .model = .whisper_1 }));
    try std.testing.expectError(error.ModelRetired, client.translate("RIFF"));
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "gpt-transcribe") != null);
    try client.refuseRetired(.gpt_transcribe);
}
