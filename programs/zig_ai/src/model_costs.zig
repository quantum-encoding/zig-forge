// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Costs in USD, from http_sentinel's price table. A model that is not in the
//! table has no price: null, never zero.

const std = @import("std");
const hs = @import("http-sentinel");

const table = hs.model_costs;
pub const ModelCost = table.ModelCost;
pub const rows = table.rows;
pub const UsageStats = hs.ai.common.UsageStats;

/// Cost of one request. Pass `cache_read_tokens` and `cache_creation_tokens`
/// where they are known: they are part of `input_tokens` and priced apart.
pub fn calculateCost(provider: []const u8, model: []const u8, usage: UsageStats) ?f64 {
    const cost = table.calculateCost(provider, model, usage) orelse return null;
    return cost.usd;
}

/// Cost of several requests from their totals. Uses the short-prompt rates,
/// since no one prompt's length is known.
pub fn calculateTotal(provider: []const u8, model: []const u8, input_tokens: u64, output_tokens: u64) ?f64 {
    const entry = table.getCostForModel(provider, model) orelse return null;
    return (@as(f64, @floatFromInt(input_tokens)) * entry.rates.input +
        @as(f64, @floatFromInt(output_tokens)) * entry.rates.output) / 1_000_000;
}

/// For the C API, which has no optional: NaN when the model has no price.
pub fn costOrNan(provider: []const u8, model: []const u8, input_tokens: u32, output_tokens: u32) f64 {
    return calculateCost(provider, model, .{ .input_tokens = input_tokens, .output_tokens = output_tokens }) orelse std.math.nan(f64);
}

/// "$0.0123", or "unknown (no price for this model)".
pub fn format(buffer: []u8, cost: ?f64) []const u8 {
    const usd = cost orelse return "unknown (no price for this model)";
    return std.fmt.bufPrint(buffer, "${d:.6}", .{usd}) catch "?";
}

test "a request, a run of requests, and a model without a price" {
    // Sonnet 5.6: $2 in, $10 out, $0.10 cached, per million.
    try std.testing.expectApproxEqAbs(@as(f64, 12.0), calculateCost("anthropic", "claude-sonnet-5-6", .{ .input_tokens = 1_000_000, .output_tokens = 1_000_000 }).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), calculateCost("anthropic", "claude-sonnet-5-6", .{ .input_tokens = 1_000_000, .cache_read_tokens = 1_000_000 }).?, 1e-9);
    // Many short Haiku prompts are not one long one.
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), calculateTotal("anthropic", "claude-haiku-5-5", 1_000_000, 0).?, 1e-9);
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "no-such-model", "deepseek-chat", "gpt-5" }) |id| {
        try std.testing.expectEqual(null, calculateCost("openai", id, .{ .input_tokens = 1 }));
        try std.testing.expect(std.math.isNan(costOrNan("openai", id, 1, 1)));
    }
    try std.testing.expectEqualStrings("unknown (no price for this model)", format(&buffer, null));
    try std.testing.expectEqualStrings("$0.250000", format(&buffer, 0.25));
}
