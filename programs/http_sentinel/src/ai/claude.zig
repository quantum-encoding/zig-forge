// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Claude (Anthropic) AI client
//! High-level wrapper around the Anthropic API client

const std = @import("std");
const anthropic = @import("anthropic.zig");
const common = @import("common.zig");

pub const ClaudeClient = struct {
    client: anthropic.AnthropicClient,

    pub const DEFAULT_BASE_URL = "https://api.anthropic.com";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// Claude models. Any other id can be passed in `RequestConfig.model`.
    /// Retirement dates:
    /// https://platform.claude.com/docs/en/about-claude/model-deprecations
    pub const Models = struct {
        /// The most capable widely released model.
        pub const FABLE_5_2 = "claude-fable-5-2";
        /// The default for most work. Needs 30-day data retention;
        /// `OPUS_5_5` does not.
        pub const OPUS_5_6 = "claude-opus-5-6";
        pub const OPUS_5_5 = "claude-opus-5-5";
        pub const SONNET_5_6 = "claude-sonnet-5-6";
        pub const SONNET_5_5 = "claude-sonnet-5-5";
        /// The fastest and cheapest.
        pub const HAIKU_5_5 = "claude-haiku-5-5";
    };

    /// Initialize Claude client with API key
    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !ClaudeClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !ClaudeClient {
        return .{
            .client = try anthropic.AnthropicClient.init(allocator, .{
                .api_key = config.api_key,
                .base_url = config.base_url,
                .provider_name = "claude",
            }),
        };
    }

    pub fn deinit(self: *ClaudeClient) void {
        self.client.deinit();
    }

    /// Send a single message to Claude
    pub fn sendMessage(
        self: *ClaudeClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.client.sendMessage(prompt, config);
    }

    /// Send a message with conversation context
    pub fn sendMessageWithContext(
        self: *ClaudeClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.client.sendMessageWithContext(prompt, context, config);
    }

    /// Most work, at the model's own reasoning effort.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.OPUS_5_6, .max_tokens = 65536 };
    }

    /// Quick answers at the lowest cost.
    pub fn fastConfig() common.RequestConfig {
        return .{ .model = Models.HAIKU_5_5, .max_tokens = 65536 };
    }

    /// The most demanding work.
    pub fn deepConfig() common.RequestConfig {
        return .{ .model = Models.FABLE_5_2, .max_tokens = 128000, .reasoning_effort = .high };
    }
};

test "ClaudeClient initialization" {
    const allocator = std.testing.allocator;

    var client = try ClaudeClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("claude", client.client.provider_name);
}

test "Claude config helpers name active models" {
    // Active on https://platform.claude.com/docs/en/about-claude/model-deprecations
    // (read 2026-12-22), none to retire before October 2027.
    try std.testing.expectEqualStrings("claude-opus-5-6", ClaudeClient.defaultConfig().model);
    try std.testing.expectEqualStrings("claude-haiku-5-5", ClaudeClient.fastConfig().model);
    try std.testing.expectEqualStrings("claude-fable-5-2", ClaudeClient.deepConfig().model);
}
