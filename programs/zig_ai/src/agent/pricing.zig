// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Cost of an agent session, by model name alone.

const std = @import("std");
const model_costs = @import("../model_costs.zig");

fn providerOf(model: []const u8) ?[]const u8 {
    const prefixes = [_][2][]const u8{
        .{ "claude-", "anthropic" },
        .{ "gemini-", "google" },
        .{ "grok-", "xai" },
        .{ "gpt-", "openai" },
        .{ "deepseek-", "deepseek" },
    };
    for (prefixes) |p| if (std.mem.startsWith(u8, model, p[0])) return p[1];
    return null;
}

/// Cost of a session's token totals; null when the model has no price.
pub fn calculateCost(model: []const u8, input_tokens: u32, output_tokens: u32) ?f64 {
    return model_costs.calculateTotal(providerOf(model) orelse return null, model, input_tokens, output_tokens);
}

/// Format cost as a human-readable string into a buffer
/// Returns the formatted slice
pub fn formatCost(buf: []u8, cost: f64) []const u8 {
    if (cost < 0.01) {
        // Sub-cent: show as fraction of a cent
        const cents = cost * 100.0;
        return std.fmt.bufPrint(buf, "${d:.6} ({d:.4}¢)", .{ cost, cents }) catch "?";
    } else {
        return std.fmt.bufPrint(buf, "${d:.4}", .{cost}) catch "?";
    }
}

test "session cost by model name" {
    // Sonnet 5.6: 1M in at $2, 500K out at $10.
    try std.testing.expectApproxEqAbs(@as(f64, 7.0), calculateCost("claude-sonnet-5-6", 1_000_000, 500_000).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), calculateCost("gemini-helium", 1_000_000, 0).?, 1e-9);
    try std.testing.expectEqual(null, calculateCost("claude-opus-4-1", 1, 1));
    try std.testing.expectEqual(null, calculateCost("unknown-model-xyz", 1, 1));
}
