// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! OpenAI Text-to-Speech client
//! Supports gpt-4o-mini-tts, tts-1, and tts-1-hd models
//!
//! API Documentation: https://platform.openai.com/docs/guides/text-to-speech

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const types = @import("types.zig");

pub const OpenAITTSClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,

    const OPENAI_API_BASE = "https://api.openai.com/v1";
    const MAX_TEXT_LENGTH = 4096; // OpenAI limit

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !OpenAITTSClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = api_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *OpenAITTSClient) void {
        self.http_client.deinit();
    }

    /// Generate speech from text
    pub fn speak(self: *OpenAITTSClient, request: types.TTSRequest) !types.TTSResponse {
        if (request.text.len > MAX_TEXT_LENGTH) {
            return types.TTSError.TextTooLong;
        }

        const payload = try self.buildRequestPayload(request);
        defer self.allocator.free(payload);

        const audio_data = try self.makeRequest(payload);

        return types.TTSResponse{
            .audio_data = audio_data,
            .format = request.format,
            .allocator = self.allocator,
        };
    }

    /// Generate speech with default settings (coral voice, mp3 format)
    pub fn speakSimple(self: *OpenAITTSClient, text: []const u8) !types.TTSResponse {
        return self.speak(.{ .text = text });
    }

    /// Generate speech with a specific voice
    pub fn speakWithVoice(
        self: *OpenAITTSClient,
        text: []const u8,
        voice: types.Voice,
    ) !types.TTSResponse {
        return self.speak(.{ .text = text, .voice = voice });
    }

    /// Generate speech with instructions (gpt-4o-mini-tts only)
    pub fn speakWithInstructions(
        self: *OpenAITTSClient,
        text: []const u8,
        voice: types.Voice,
        instructions: []const u8,
    ) !types.TTSResponse {
        return self.speak(.{
            .text = text,
            .voice = voice,
            .model = .gpt_4o_mini_tts,
            .instructions = instructions,
        });
    }

    /// The /audio/speech body, through std.json.Stringify: `input` and
    /// `instructions` are caller text and must stay string values.
    fn buildRequestPayload(self: *OpenAITTSClient, request: types.TTSRequest) ![]u8 {
        const instructions: ?[]const u8 = if (request.model.supportsInstructions()) request.instructions else null;
        const speed: ?f32 = if (request.speed != 1.0) request.speed else null;
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .model = request.model.toString(),
            .input = request.text,
            .voice = request.voice.toString(),
            .response_format = request.format.toString(),
            .instructions = instructions,
            .speed = speed,
        }, .{ .emit_null_optional_fields = false });
    }

    fn makeRequest(self: *OpenAITTSClient, payload: []const u8) ![]u8 {
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/audio/speech",
            .{OPENAI_API_BASE},
        );
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(
            self.allocator,
            "Bearer {s}",
            .{self.api_key},
        );
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.post(endpoint, &headers, payload);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status);
        }

        // Response body is raw audio data
        return try self.allocator.dupe(u8, response.body);
    }

    fn handleErrorResponse(self: *OpenAITTSClient, status: std.http.Status) types.TTSError {
        _ = self;
        return switch (status) {
            .unauthorized, .forbidden => types.TTSError.InvalidApiKey,
            .too_many_requests => types.TTSError.RateLimitExceeded,
            .bad_request => types.TTSError.InvalidRequest,
            else => types.TTSError.ServerError,
        };
    }

    // ============================================================
    // Helper configurations
    // ============================================================

    /// Default TTS request (coral voice, mp3, gpt-4o-mini-tts)
    pub fn defaultRequest(text: []const u8) types.TTSRequest {
        return .{ .text = text };
    }

    /// High quality TTS request (tts-1-hd model)
    pub fn hdRequest(text: []const u8, voice: types.Voice) types.TTSRequest {
        return .{
            .text = text,
            .voice = voice,
            .model = .tts_1_hd,
        };
    }

    /// Low latency TTS request (tts-1 model, wav format)
    pub fn lowLatencyRequest(text: []const u8, voice: types.Voice) types.TTSRequest {
        return .{
            .text = text,
            .voice = voice,
            .model = .tts_1,
            .format = .wav,
        };
    }
};

test "OpenAITTSClient initialization" {
    const allocator = std.testing.allocator;

    var client = try OpenAITTSClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "TTSRequest defaults" {
    const req = OpenAITTSClient.defaultRequest("Hello");
    try std.testing.expectEqualStrings("Hello", req.text);
    try std.testing.expectEqual(types.Voice.coral, req.voice);
    try std.testing.expectEqual(types.TTSModel.gpt_4o_mini_tts, req.model);
    try std.testing.expectEqual(types.AudioFormat.mp3, req.format);
}

test "OpenAITTS H5: instructions with control characters stay one valid JSON string" {
    const allocator = std.testing.allocator;
    var client = try OpenAITTSClient.init(allocator, "sk-test");
    defer client.deinit();

    // The hand-rolled escaper passed CR, TAB and other control bytes through
    // raw, which is invalid JSON (RFC 8259 §7).
    const instructions = "Speak\r\n\tslowly \"calmly\" \\ \x01";
    const payload = try client.buildRequestPayload(.{
        .text = "Hello \"world\"",
        .model = .gpt_4o_mini_tts,
        .instructions = instructions,
        .speed = 1.25,
    });
    defer allocator.free(payload);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(instructions, root.get("instructions").?.string);
    try std.testing.expectEqualStrings("Hello \"world\"", root.get("input").?.string);
    try std.testing.expectEqualStrings("gpt-4o-mini-tts", root.get("model").?.string);
    try std.testing.expectEqual(@as(f64, 1.25), root.get("speed").?.float);

    // Defaults emit only the four required fields.
    const plain = try client.buildRequestPayload(.{ .text = "hi", .model = .tts_1 });
    defer allocator.free(plain);
    try std.testing.expectEqualStrings(
        \\{"model":"tts-1","input":"hi","voice":"coral","response_format":"mp3"}
    , plain);
}
