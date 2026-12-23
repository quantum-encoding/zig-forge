// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! DeepSeek AI client
//! Uses Anthropic API compatibility layer
//!
//! DeepSeek supports Anthropic's API format at:
//! https://api.deepseek.com/anthropic
//!
//! Reference: https://api-docs.deepseek.com/guides/anthropic_api

const std = @import("std");
const anthropic = @import("anthropic.zig");
const common = @import("common.zig");

pub const DeepSeekClient = struct {
    client: anthropic.AnthropicClient,

    pub const DEFAULT_BASE_URL = "https://api.deepseek.com/anthropic";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// DeepSeek models. Both think before answering unless told not to.
    pub const Models = struct {
        pub const FLASH = "deepseek-flash";
        pub const V4_PRO = "deepseek-v4-pro";
    };

    /// Initialize DeepSeek client with API key
    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !DeepSeekClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !DeepSeekClient {
        return .{
            .client = try anthropic.AnthropicClient.init(allocator, .{
                .api_key = config.api_key,
                .base_url = config.base_url,
                .provider_name = "deepseek",
            }),
        };
    }

    pub fn deinit(self: *DeepSeekClient) void {
        self.client.deinit();
    }

    /// Send a single message to DeepSeek
    pub fn sendMessage(
        self: *DeepSeekClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.client.sendMessage(prompt, config);
    }

    /// Send a message with conversation context
    pub fn sendMessageWithContext(
        self: *DeepSeekClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.client.sendMessageWithContext(prompt, context, config);
    }

    /// Everyday work.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.FLASH, .max_tokens = 65536 };
    }

    /// Hard problems.
    pub fn reasoningConfig() common.RequestConfig {
        return .{ .model = Models.V4_PRO, .max_tokens = 65536, .reasoning_effort = .high };
    }
};

test "DeepSeekClient initialization" {
    const allocator = std.testing.allocator;

    var client = try DeepSeekClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("deepseek", client.client.provider_name);
    try std.testing.expectEqualStrings(
        "https://api.deepseek.com/anthropic",
        client.client.base_url,
    );
}

test "DeepSeek config helpers name the served models" {
    // https://api-docs.deepseek.com/quick_start/pricing. Its Anthropic endpoint
    // answers 400 to an unknown name that does not start with "claude".
    try std.testing.expectEqualStrings("deepseek-flash", DeepSeekClient.defaultConfig().model);
    try std.testing.expectEqualStrings("deepseek-v4-pro", DeepSeekClient.reasoningConfig().model);
}
