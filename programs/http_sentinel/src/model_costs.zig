// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! What a request cost, from the providers' published standard prices in
//! `model_costs.csv` (USD per million tokens, read 2026-12-23):
//!
//! - https://platform.claude.com/docs/en/about-claude/pricing
//! - https://developers.openai.com/api/docs/pricing
//! - https://ai.google.dev/gemini-api/docs/pricing
//! - https://docs.grok.com/developers/pricing
//! - https://api-docs.deepseek.com/quick_start/pricing
//!
//! A model that is not in the table has no price: null, never zero. Batch,
//! priority, regional and tool-call charges are not modelled.

const std = @import("std");
const UsageStats = @import("ai/common.zig").UsageStats;

const table = @embedFile("model_costs.csv");

pub const Rates = struct {
    input: f64,
    output: f64,
    cache_write: f64,
    cache_read: f64,
};

pub const ModelCost = struct {
    provider: []const u8,
    model: []const u8,
    rates: Rates,
    /// The rates of a request whose whole prompt is longer than `above`.
    long: ?struct { above: u32, rates: Rates } = null,
    /// The table has the highest price: DeepSeek halves it off peak, and
    /// Google halves Gemini 3.8 and 3.6 Flash through 2026-12-31.
    peak: bool = false,
};

pub const Cost = struct {
    usd: f64,
    /// False when `usd` is the most it can have been, because the price
    /// depends on the time and only the highest one is in the table.
    exact: bool,
};

/// The price of `model`, matched exactly, or as a dated snapshot of a listed
/// one (`claude-haiku-4-5-20251001`). Nothing looser: a model with a similar
/// name can cost ten times as much.
pub fn getCostForModel(provider: []const u8, model: []const u8) ?ModelCost {
    var it = rows();
    while (it.next()) |row| {
        if (std.mem.eql(u8, row.provider, provider) and isSnapshotOf(model, row.model)) return row;
    }
    return null;
}

/// Every model in the table, grouped by provider.
pub fn rows() Rows {
    var lines = std.mem.tokenizeScalar(u8, table, '\n');
    _ = lines.next();
    return .{ .lines = lines };
}

pub const Rows = struct {
    lines: std.mem.TokenIterator(u8, .scalar),

    pub fn next(self: *Rows) ?ModelCost {
        while (self.lines.next()) |line| {
            if (parseRow(line)) |row| return row;
        }
        return null;
    }
};

/// `name`, `name-YYYYMMDD` or `name-YYYY-MM-DD`.
fn isSnapshotOf(model: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, model, name)) return false;
    const rest = model[name.len..];
    if (rest.len == 0) return true;
    if (rest[0] != '-') return false;
    var digits: usize = 0;
    for (rest[1..], 0..) |c, i| {
        if (std.ascii.isDigit(c)) {
            digits += 1;
        } else if (c != '-' or rest.len != 11 or (i != 4 and i != 7)) return false;
    }
    return digits == 8;
}

fn parseRow(line: []const u8) ?ModelCost {
    var columns: [12][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, line, ',');
    for (&columns) |*c| c.* = it.next() orelse return null;
    if (it.next() != null) return null;
    var row: ModelCost = .{
        .provider = columns[0],
        .model = columns[1],
        .rates = parseRates(columns[2..6]) orelse return null,
        .peak = std.mem.eql(u8, columns[11], "peak"),
    };
    if (columns[6].len > 0) row.long = .{
        .above = std.fmt.parseInt(u32, columns[6], 10) catch return null,
        .rates = parseRates(columns[7..11]) orelse return null,
    };
    return row;
}

fn parseRates(columns: []const []const u8) ?Rates {
    var n: [4]f64 = undefined;
    for (&n, columns) |*out, text| out.* = std.fmt.parseFloat(f64, text) catch return null;
    return .{ .input = n[0], .output = n[1], .cache_write = n[2], .cache_read = n[3] };
}

/// Cost of one request, or null when the model has no known price.
pub fn calculateCost(provider: []const u8, model: []const u8, usage: UsageStats) ?Cost {
    const cost = getCostForModel(provider, model) orelse return null;
    const rates = if (cost.long) |long| (if (usage.input_tokens > long.above) long.rates else cost.rates) else cost.rates;
    const uncached = usage.input_tokens -| usage.cache_read_tokens -| usage.cache_creation_tokens;
    const micro_usd = @as(f64, @floatFromInt(uncached)) * rates.input +
        @as(f64, @floatFromInt(usage.cache_read_tokens)) * rates.cache_read +
        @as(f64, @floatFromInt(usage.cache_creation_tokens)) * rates.cache_write +
        @as(f64, @floatFromInt(usage.output_tokens)) * rates.output;
    return .{ .usd = micro_usd / 1_000_000, .exact = !cost.peak };
}

test "every row of the table parses, once per model" {
    var lines = std.mem.tokenizeScalar(u8, table, '\n');
    _ = lines.next();
    var row_key: [128]u8 = undefined;
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const row = parseRow(line) orelse {
            std.debug.print("bad row: {s}\n", .{line});
            return error.BadRow;
        };
        try std.testing.expectEqual(1, std.mem.count(u8, table, try std.fmt.bufPrint(&row_key, "\n{s},{s},", .{ row.provider, row.model })));
        try std.testing.expect(row.rates.cache_read <= row.rates.input and row.rates.input <= row.rates.output);
    }
    try std.testing.expect(count > 30);
}

test "Anthropic's worked example: 50,000 in, 15,000 out on Opus 5.6, without and with cache reads" {
    // https://platform.claude.com/docs/en/about-claude/pricing#worked-example,
    // less its session-runtime line: $0.20 + $0.30, and $0.04 + $0.008 + $0.30.
    const plain = calculateCost("anthropic", "claude-opus-5-6", .{ .input_tokens = 50_000, .output_tokens = 15_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), plain.usd, 1e-9);
    try std.testing.expect(plain.exact);
    const cached = calculateCost("anthropic", "claude-opus-5-6", .{ .input_tokens = 50_000, .cache_read_tokens = 40_000, .output_tokens = 15_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.348), cached.usd, 1e-9);
}

test "long prompts: the higher price covers the whole request, past the published threshold" {
    // OpenAI, gpt-6.3-astra: "Above 272,000 input tokens, long-context rates
    // apply to the entire request": $16 in, $60 out.
    const at = calculateCost("openai", "gpt-6.3-astra", .{ .input_tokens = 272_000, .output_tokens = 1_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2.176 + 0.04), at.usd, 1e-9);
    const over = calculateCost("openai", "gpt-6.3-astra", .{ .input_tokens = 272_001, .output_tokens = 1_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 4.352016 + 0.06), over.usd, 1e-9);
    // xAI, grok-4.7: from 200k prompt tokens on, $4 in, $12 out.
    try std.testing.expectApproxEqAbs(@as(f64, 0.399998), calculateCost("xai", "grok-4.7", .{ .input_tokens = 199_999 }).?.usd, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), calculateCost("xai", "grok-4.7", .{ .input_tokens = 200_000 }).?.usd, 1e-9);
    // Claude Haiku 5.5: "over 100,000 tokens".
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), calculateCost("anthropic", "claude-haiku-5-5", .{ .input_tokens = 100_000 }).?.usd, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0500005), calculateCost("anthropic", "claude-haiku-5-5", .{ .input_tokens = 100_001 }).?.usd, 1e-9);
}

test "a price that depends on the hour is an upper bound and says so" {
    const c = calculateCost("deepseek", "deepseek-flash", .{ .input_tokens = 1_000_000, .output_tokens = 1_000_000 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), c.usd, 1e-9);
    try std.testing.expect(!c.exact);
}

test "an unknown model has no price; a dated snapshot has its model's" {
    for ([_][]const u8{ "claude-opus-5-7", "claude-opus-5-6-fast", "claude-opus", "claude-opus-5-6-2026", "", "gpt-6.3-astra" }) |model|
        try std.testing.expectEqual(null, calculateCost("anthropic", model, .{ .input_tokens = 1 }));
    try std.testing.expectEqual(null, calculateCost("nobody", "claude-opus-5-6", .{ .input_tokens = 1 }));
    try std.testing.expectEqualStrings("claude-haiku-4-5", getCostForModel("anthropic", "claude-haiku-4-5-20251001").?.model);
    try std.testing.expectEqualStrings("gpt-6-luna", getCostForModel("openai", "gpt-6-luna-2026-11-02").?.model);
}

test "rows: the whole table, each found again by name" {
    var it = rows();
    var count: usize = 0;
    while (it.next()) |row| : (count += 1) {
        try std.testing.expectEqualStrings(row.model, getCostForModel(row.provider, row.model).?.model);
    }
    try std.testing.expectEqual(std.mem.count(u8, table, "\n") - 1, count);
}
