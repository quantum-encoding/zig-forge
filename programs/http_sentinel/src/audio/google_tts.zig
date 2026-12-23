// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Google Gemini Text-to-Speech client
//! Models: see `types.GoogleTTSModel`
//!
//! API Documentation: https://ai.google.dev/gemini-api/docs/speech-generation
//!
//! Key differences from OpenAI TTS:
//! - Uses generateContent API with AUDIO response modality
//! - Output is base64-encoded: a WAV file from Gemini 3.8, PCM (24kHz, 16-bit
//!   LE, mono) from 2.5. `GoogleTTSResponse.toWav` takes either.
//! - 30 prebuilt voices with different styles
//! - Supports multi-speaker TTS (up to 2 speakers)
//! - Controllable with a style (accent, pace, mood)

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const types = @import("types.zig");
const common = @import("../ai/common.zig");
const test_server = @import("../ai/test_server.zig");

pub const GoogleTTSClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,
    /// Models endpoint root; tests point it at a loopback server.
    base_url: []const u8 = GOOGLE_API_BASE,
    /// Unix seconds, for tests; null reads the system clock.
    clock: ?i64 = null,

    const GOOGLE_API_BASE = "https://generativelanguage.googleapis.com/v1beta/models";
    const MAX_CONTEXT_TOKENS = 32000; // 32k token context window limit

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !GoogleTTSClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = api_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GoogleTTSClient) void {
        self.http_client.deinit();
    }

    /// Refuse a model its provider has shut down, before anything is sent.
    fn refuseRetired(self: *GoogleTTSClient, model: types.GoogleTTSModel) types.GoogleTTSError!void {
        const now = self.clock orelse std.Io.Timestamp.now(self.http_client.io(), .real).toSeconds();
        const message = types.Shutdown.reached(model.shutdown(), now) orelse return;
        self.http_client.captureError(message);
        return types.GoogleTTSError.ModelRetired;
    }

    /// Generate speech from text
    pub fn speak(self: *GoogleTTSClient, request: types.GoogleTTSRequest) !types.GoogleTTSResponse {
        try self.refuseRetired(request.model);
        const payload = if (request.speakers) |speakers|
            try self.buildMultiSpeakerPayload(request, speakers)
        else
            try self.buildSingleSpeakerPayload(request);
        defer self.allocator.free(payload);

        const audio_data = try self.makeRequest(request.model, payload);

        return types.GoogleTTSResponse{
            .audio_data = audio_data,
            .allocator = self.allocator,
        };
    }

    /// Generate speech with default settings (Kore voice, Gemini 3.8 Flash)
    pub fn speakSimple(self: *GoogleTTSClient, text: []const u8) !types.GoogleTTSResponse {
        return self.speak(.{ .text = text });
    }

    /// Generate speech with a specific voice
    pub fn speakWithVoice(
        self: *GoogleTTSClient,
        text: []const u8,
        voice: types.GoogleVoice,
    ) !types.GoogleTTSResponse {
        return self.speak(.{ .text = text, .voice = voice });
    }

    /// Generate multi-speaker conversation
    pub fn speakMultiSpeaker(
        self: *GoogleTTSClient,
        text: []const u8,
        speakers: []const types.SpeakerConfig,
    ) !types.GoogleTTSResponse {
        return self.speak(.{
            .text = text,
            .speakers = speakers,
        });
    }

    // Both bodies go through std.json.Stringify: text and speaker names are
    // caller-supplied and must stay string values.

    const PrebuiltVoice = struct { prebuiltVoiceConfig: struct { voiceName: []const u8 } };
    const SpeechMetadata = struct { speaker: ?[]const u8 = null, style: ?[]const u8 = null };
    const Part = struct { text: []const u8, speechMetadata: ?SpeechMetadata = null };

    /// The parts of the request (in `arena`). Gemini 3.8 reads the text out as
    /// it stands, so the speaker's name and the style go beside it, one part a
    /// turn. The 2.5 models take both in the text.
    /// https://ai.google.dev/gemini-api/docs/speech-generation
    fn partsFor(arena: std.mem.Allocator, request: types.GoogleTTSRequest) ![]const Part {
        if (!request.model.takesSpeechMetadata()) {
            const text = if (request.style) |style| try std.fmt.allocPrint(arena, "Say this in a {s} way: {s}", .{ style, request.text }) else request.text;
            return arena.dupe(Part, &.{.{ .text = text }});
        }
        const speakers = request.speakers orelse
            return arena.dupe(Part, &.{.{ .text = request.text, .speechMetadata = if (request.style) |style| .{ .style = style } else null }});

        var parts: std.ArrayList(Part) = .empty;
        var lines = std.mem.tokenizeAny(u8, request.text, "\r\n");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0) continue;
            const turn: ?Part = for (speakers) |speaker| {
                if (line.len > speaker.name.len and line[speaker.name.len] == ':' and std.mem.startsWith(u8, line, speaker.name)) break .{
                    .text = std.mem.trim(u8, line[speaker.name.len + 1 ..], " \t"),
                    .speechMetadata = .{ .speaker = speaker.name, .style = request.style },
                };
            } else null;
            if (turn) |t| {
                try parts.append(arena, t);
            } else {
                // A line without a name belongs to whoever is speaking.
                if (parts.items.len == 0) return types.GoogleTTSError.InvalidRequest;
                const last = &parts.items[parts.items.len - 1];
                last.text = try std.mem.concat(arena, u8, &.{ last.text, "\n", line });
            }
        }
        if (parts.items.len == 0) return types.GoogleTTSError.InvalidRequest;
        return parts.items;
    }

    fn buildSingleSpeakerPayload(self: *GoogleTTSClient, request: types.GoogleTTSRequest) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const parts = try partsFor(arena.allocator(), request);
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .contents = .{.{ .parts = parts }},
            .generationConfig = .{
                .responseModalities = [_][]const u8{"AUDIO"},
                .speechConfig = .{
                    .voiceConfig = PrebuiltVoice{ .prebuiltVoiceConfig = .{ .voiceName = request.voice.toString() } },
                },
            },
        }, .{ .emit_null_optional_fields = false });
    }

    fn buildMultiSpeakerPayload(
        self: *GoogleTTSClient,
        request: types.GoogleTTSRequest,
        speakers: []const types.SpeakerConfig,
    ) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const parts = try partsFor(arena.allocator(), request);
        const SpeakerVoice = struct { speaker: []const u8, voiceConfig: PrebuiltVoice };
        const configs = try self.allocator.alloc(SpeakerVoice, speakers.len);
        defer self.allocator.free(configs);
        for (speakers, configs) |speaker, *config| {
            config.* = .{
                .speaker = speaker.name,
                .voiceConfig = .{ .prebuiltVoiceConfig = .{ .voiceName = speaker.voice.toString() } },
            };
        }
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .contents = .{.{ .parts = parts }},
            .generationConfig = .{
                .responseModalities = [_][]const u8{"AUDIO"},
                .speechConfig = .{
                    .multiSpeakerVoiceConfig = .{ .speakerVoiceConfigs = configs },
                },
            },
        }, .{ .emit_null_optional_fields = false });
    }

    fn makeRequest(self: *GoogleTTSClient, model: types.GoogleTTSModel, payload: []const u8) ![]u8 {
        // Model is an enum so the URL path is compile-time safe.
        // API key travels in the x-goog-api-key header — never the URL
        // query string. Query-string keys leak to proxy logs, server
        // access logs, and any debug print of the endpoint.
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}:generateContent",
            .{ self.base_url, model.toString() },
        );
        defer self.allocator.free(endpoint);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };

        var response = try self.http_client.post(endpoint, &headers, payload);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status);
        }

        // Parse response and extract base64 audio data
        return self.parseResponse(response.body);
    }

    fn parseResponse(self: *GoogleTTSClient, response_body: []const u8) ![]u8 {
        const parsed = std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response_body,
            .{ .allocate = .alloc_always },
        ) catch {
            return types.GoogleTTSError.InvalidResponse;
        };
        defer parsed.deinit();

        // candidates[0].content.parts[0].inlineData.data, read with typed
        // accessors so a wrong JSON type is InvalidResponse, not a panic.
        const invalid = types.GoogleTTSError.InvalidResponse;
        const root = common.jsonObject(parsed.value) orelse return invalid;
        const candidates = common.jsonGetArray(root, "candidates") orelse return invalid;
        if (candidates.len == 0) return invalid;
        const candidate = common.jsonObject(candidates[0]) orelse return invalid;
        const content = common.jsonGetObject(candidate, "content") orelse return invalid;
        const parts = common.jsonGetArray(content, "parts") orelse return invalid;
        if (parts.len == 0) return invalid;
        const part = common.jsonObject(parts[0]) orelse return invalid;
        const inline_data = common.jsonGetObject(part, "inlineData") orelse return invalid;
        const base64_data = common.jsonGetString(inline_data, "data") orelse return invalid;

        // Decode base64 audio data
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(base64_data) catch
            return types.GoogleTTSError.Base64DecodeError;
        const audio_data = try self.allocator.alloc(u8, decoded_len);
        errdefer self.allocator.free(audio_data);

        std.base64.standard.Decoder.decode(audio_data, base64_data) catch
            return types.GoogleTTSError.Base64DecodeError;

        return audio_data;
    }

    fn handleErrorResponse(self: *GoogleTTSClient, status: std.http.Status) types.GoogleTTSError {
        _ = self;
        return switch (status) {
            .unauthorized, .forbidden => types.GoogleTTSError.InvalidApiKey,
            .too_many_requests => types.GoogleTTSError.RateLimitExceeded,
            .bad_request => types.GoogleTTSError.InvalidRequest,
            else => types.GoogleTTSError.ServerError,
        };
    }

    // ============================================================
    // Helper configurations
    // ============================================================

    /// Default TTS request (Kore voice, Gemini 3.8 Flash)
    pub fn defaultRequest(text: []const u8) types.GoogleTTSRequest {
        return .{ .text = text };
    }

    /// Create a conversation between two speakers
    pub fn conversationRequest(
        text: []const u8,
        speaker1_name: []const u8,
        speaker1_voice: types.GoogleVoice,
        speaker2_name: []const u8,
        speaker2_voice: types.GoogleVoice,
    ) types.GoogleTTSRequest {
        const speakers = &[_]types.SpeakerConfig{
            .{ .name = speaker1_name, .voice = speaker1_voice },
            .{ .name = speaker2_name, .voice = speaker2_voice },
        };
        return .{
            .text = text,
            .speakers = speakers,
        };
    }
};

test "GoogleTTSClient initialization" {
    const allocator = std.testing.allocator;

    var client = try GoogleTTSClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "GoogleTTSRequest defaults" {
    const req = GoogleTTSClient.defaultRequest("Hello");
    try std.testing.expectEqualStrings("Hello", req.text);
    try std.testing.expectEqual(types.GoogleVoice.kore, req.voice);
    try std.testing.expectEqual(types.GoogleTTSModel.gemini_3_8_flash_tts, req.model);
}

test "GoogleTTS H5: a speaker name cannot inject JSON into the request" {
    const allocator = std.testing.allocator;
    var client = try GoogleTTSClient.init(allocator, "AIza-test");
    defer client.deinit();

    // findings.md H5: speaker.name was interpolated with {s}, so this closed
    // the string and added a sibling voice config.
    const hostile = "Joe\",\"voiceConfig\":{\"prebuiltVoiceConfig\":{\"voiceName\":\"Evil\"}},\"x\":\"";
    const speakers = [_]types.SpeakerConfig{
        .{ .name = hostile, .voice = .kore },
        .{ .name = "Jane", .voice = .puck },
    };
    const payload = try client.buildMultiSpeakerPayload(.{ .text = "Joe: hi\nJane: \"hey\"", .model = .gemini_2_5_flash_tts, .speakers = &speakers }, &speakers);
    defer allocator.free(payload);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const configs = parsed.value.object.get("generationConfig").?.object.get("speechConfig").?.object
        .get("multiSpeakerVoiceConfig").?.object.get("speakerVoiceConfigs").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), configs.len);
    try std.testing.expectEqualStrings(hostile, configs[0].object.get("speaker").?.string);
    try std.testing.expectEqualStrings("Kore", configs[0].object.get("voiceConfig").?.object
        .get("prebuiltVoiceConfig").?.object.get("voiceName").?.string);
    try std.testing.expectEqualStrings("Joe: hi\nJane: \"hey\"", parsed.value.object.get("contents").?.array.items[0]
        .object.get("parts").?.array.items[0].object.get("text").?.string);

    const single = try client.buildSingleSpeakerPayload(.{ .text = "Say \"cheerfully\": have a wonderful day!", .voice = .kore });
    defer allocator.free(single);
    try std.testing.expectEqualStrings(
        \\{"contents":[{"parts":[{"text":"Say \"cheerfully\": have a wonderful day!"}]}],"generationConfig":{"responseModalities":["AUDIO"],"speechConfig":{"voiceConfig":{"prebuiltVoiceConfig":{"voiceName":"Kore"}}}}}
    , single);
}

test "GoogleTTS H1: API key travels in x-goog-api-key, never the URL" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    // A minimal generateContent reply carrying base64 audio ("UklGRg==" is "RIFF").
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(
        \\{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"audio/L16;codec=pcm;rate=24000","data":"UklGRg=="}}]}}]}
    ));
    defer server.deinit();

    var client = try GoogleTTSClient.init(allocator, "AIza-test-key");
    defer client.deinit();
    var base_buf: [64]u8 = undefined;
    client.base_url = try server.url(&base_buf, "/v1beta/models");

    var response = client.speakSimple("Hello") catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expectEqualStrings("RIFF", response.audio_data);
    try std.testing.expectEqualStrings("/v1beta/models/gemini-3.8-flash-tts:generateContent", server.target());
    try std.testing.expect(std.mem.indexOf(u8, server.target(), "key=") == null);
    try std.testing.expectEqualStrings("AIza-test-key", server.header("x-goog-api-key").?);
}

test "Gemini 3.8 speech: style and speaker go in speechMetadata, never into the spoken text" {
    const allocator = std.testing.allocator;
    var client = try GoogleTTSClient.init(allocator, "AIza-test");
    defer client.deinit();

    // The two REST examples of https://ai.google.dev/gemini-api/docs/speech-generation
    const single = try client.buildSingleSpeakerPayload(.{ .text = "Have a wonderful day!", .style = "cheerful and friendly" });
    defer allocator.free(single);
    try std.testing.expect(std.mem.indexOf(u8, single,
        \\"parts":[{"text":"Have a wonderful day!","speechMetadata":{"style":"cheerful and friendly"}}]
    ) != null);

    const speakers = [_]types.SpeakerConfig{ .{ .name = "Joe", .voice = .puck }, .{ .name = "Jane", .voice = .kore } };
    const talk = try client.buildMultiSpeakerPayload(.{
        .text = "Joe: How's it going today Jane?\n\nJane: Not too bad, how about you?\nReady: to test?",
        .speakers = &speakers,
    }, &speakers);
    defer allocator.free(talk);
    try std.testing.expect(std.mem.indexOf(u8, talk,
        \\"parts":[{"text":"How's it going today Jane?","speechMetadata":{"speaker":"Joe"}},{"text":"Not too bad, how about you?\nReady: to test?","speechMetadata":{"speaker":"Jane"}}]
    ) != null);
    for ([_][]const u8{ "Who is this?", "", "Bob: hi" }) |text| {
        try std.testing.expectError(error.InvalidRequest, client.buildMultiSpeakerPayload(.{ .text = text, .speakers = &speakers }, &speakers));
    }
}

test "Gemini 2.5 speech after the shutdown: ModelRetired with the reason; 3.8 goes on" {
    var client = try GoogleTTSClient.init(std.testing.allocator, "AIza-test");
    defer client.deinit();
    client.base_url = "http://127.0.0.1:1";
    client.clock = 1_801_267_200; // 2027-01-30
    for ([_]types.GoogleTTSModel{ .gemini_2_5_flash_tts, .gemini_2_5_pro_tts }) |model| {
        try std.testing.expectError(error.ModelRetired, client.speak(.{ .text = "hi", .model = model }));
    }
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "gemini-3.8-flash-tts") != null);
    try client.refuseRetired(.gemini_3_8_flash_tts);
}
