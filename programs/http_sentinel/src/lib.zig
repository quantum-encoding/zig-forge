// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
// 
// Licensed under the MIT License. See LICENSE file for details.

const std = @import("std");

// Core HTTP client
pub const HttpClient = @import("http_client.zig").HttpClient;

// Destination classification (SSRF): IANA special-purpose ranges, WHATWG
// numeric hosts, resolve-and-check.
pub const net_policy = @import("net_policy.zig");

// Server-sent events parser (WHATWG HTML event-stream rules).
pub const sse = @import("sse.zig");

/// multipart/form-data request bodies (RFC 7578).
pub const multipart = @import("multipart.zig");

// Trust anchors from PEM in memory, no filesystem access.
pub const ca = @import("ca.zig");

// Client pool: one borrower per client, connections kept between borrowers.
pub const client_pool = @import("pool/client_pool.zig");

// Retry policy, backoff, circuit breaker and rate limit
pub const retry = @import("retry/retry.zig");

// Manifest engine: many requests from JSON Lines, results as JSON Lines
pub const engine = struct {
    pub const core = @import("engine/core.zig");
    pub const manifest = @import("engine/manifest.zig");
};

// Error definitions
pub const errors = @import("errors.zig");

// Encoding utilities (Base64)
pub const encoding = struct {
    pub const base64 = @import("encoding/base64.zig");
};

// AI provider clients (Claude, DeepSeek, Gemini, Grok, Vertex)
pub const ai = @import("ai.zig");

// Published model prices
pub const model_costs = @import("model_costs.zig");

// Audio/TTS clients (OpenAI, Google)
pub const audio = @import("audio/mod.zig");

// Batch processing (CSV batch/parallel prompts)
pub const batch = @import("batch.zig");

// Re-export main types for convenience
pub const ClientPool = client_pool.ClientPool;
pub const RetryEngine = retry.RetryEngine;
pub const HttpError = errors.HttpError;

// AI exports
pub const AIClient = ai.AIClient;
pub const ClaudeClient = ai.ClaudeClient;
pub const DeepSeekClient = ai.DeepSeekClient;
pub const GeminiClient = ai.GeminiClient;
pub const GrokClient = ai.GrokClient;
pub const OpenAIClient = ai.OpenAIClient;
pub const VertexClient = ai.VertexClient;
pub const CloudflareClient = ai.CloudflareClient;
pub const ResponseManager = ai.ResponseManager;

// Audio/TTS/STT exports
pub const OpenAITTSClient = audio.OpenAITTSClient;
pub const OpenAISTTClient = audio.OpenAISTTClient;
pub const GoogleTTSClient = audio.GoogleTTSClient;

test {
    std.testing.refAllDecls(@This());
    // Every source file, so its tests run under `zig build test` whether or
    // not a public decl reaches it.
    _ = @import("http_client.zig");
    _ = @import("net_policy.zig");
    _ = @import("sse.zig");
    _ = @import("runtime.zig");
    _ = @import("http_date.zig");
    _ = @import("ca.zig");
    _ = @import("multipart.zig");
    _ = @import("pool/client_pool.zig");
    _ = @import("retry/retry.zig");
    _ = @import("errors.zig");
    _ = @import("encoding/base64.zig");
    _ = @import("ai.zig");
    _ = @import("ai/anthropic.zig");
    _ = @import("ai/claude.zig");
    _ = @import("ai/cloudflare.zig");
    _ = @import("ai/common.zig");
    _ = @import("ai/exchange.zig");
    _ = @import("ai/generate_content.zig");
    _ = @import("ai/responses.zig");
    _ = @import("ai/deepseek.zig");
    _ = @import("ai/elevenlabs.zig");
    _ = @import("ai/gemini.zig");
    _ = @import("ai/grok.zig");
    _ = @import("ai/heygen.zig");
    _ = @import("ai/meshy.zig");
    _ = @import("ai/openai.zig");
    _ = @import("ai/response_manager.zig");
    _ = @import("ai/vertex.zig");
    _ = @import("audio/mod.zig");
    _ = @import("audio/google_tts.zig");
    _ = @import("audio/openai_stt.zig");
    _ = @import("audio/openai_tts.zig");
    _ = @import("audio/types.zig");
    _ = @import("batch.zig");
    _ = @import("batch/csv_parser.zig");
    _ = @import("batch/executor.zig");
    _ = @import("batch/types.zig");
    _ = @import("batch/writer.zig");
    _ = @import("model_costs.zig");
    _ = @import("engine/core.zig");
    _ = @import("engine/manifest.zig");
}