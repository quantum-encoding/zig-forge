// What a request costs, against examples worked out by hand from the
// providers' own pages. Amounts are ticks: 10_000 ticks are a millionth of a
// dollar, so a price of $2 per million tokens is 20_000 ticks a token.

const std = @import("std");
const testing = std.testing;
const billing = @import("billing.zig");
const models = @import("models.zig");
const types = @import("store/types.zig");
const integration = @import("integration_test.zig");
const Tokens = billing.Tokens;

/// 2026-12-23 is a Wednesday.
const wednesday: i64 = 1_798_000_000_000 - @mod(1_798_000_000_000, std.time.ms_per_day);
const hour = std.time.ms_per_hour;

fn cost(model: []const u8, tokens: Tokens, at_ms: ?i64) !i64 {
    return (try billing.actualCost(model, tokens, .free, at_ms)).cost;
}

fn object(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
}

test "Anthropic's worked example: 50,000 in and 15,000 out on Opus 5.6, plain and with 40,000 read from the cache" {
    // https://platform.claude.com/docs/en/about-claude/pricing
    // $0.20 + $0.30; then $0.04 + $0.008 + $0.30.
    try testing.expectEqual(5_000_000_000, try cost("claude-opus-5-6", .{ .input = 50_000, .output = 15_000 }, null));
    try testing.expectEqual(3_480_000_000, try cost("claude-opus-5-6", .{ .input = 50_000, .output = 15_000, .cache_read = 40_000 }, null));
}

test "Anthropic: a cache write costs 1.25 times plain input" {
    // 1,000 plain at $4, 2,000 written at $5: $0.004 + $0.010.
    try testing.expectEqual(140_000_000, try cost("claude-opus-5-6", .{ .input = 3_000, .cache_write = 2_000 }, null));
}

test "OpenAI's usage example: 12,000 in, of which 4,000 read and 7,000 written" {
    // https://developers.openai.com/api/docs/guides/prompt-caching: "1,000
    // input tokens are ordinary input: 12000 - 4000 - 7000". On GPT-6.2 Sol,
    // with 30-minute writes: $0.002 + $0.0004 + $0.0175.
    try testing.expectEqual(199_000_000, try cost("gpt-6.2-sol", .{ .input = 12_000, .cache_read = 4_000, .cache_write = 7_000 }, null));
}

test "xAI's usage example, as chat completions report it" {
    // https://docs.grok.com/developers/advanced-api-usage/prompt-caching/usage-and-pricing
    const reply = try object(
        \\{"usage":{"prompt_tokens":125,"completion_tokens":48,"total_tokens":173,"prompt_tokens_details":{"text_tokens":125,"cached_tokens":98},"completion_tokens_details":{"reasoning_tokens":0}}}
    );
    defer reply.deinit();
    const tokens: Tokens = .fromChatCompletion(reply.value.object);
    try testing.expectEqual(Tokens{ .input = 125, .output = 48, .cache_read = 98 }, tokens);
    // 27 at $2, 98 at $0.50, 48 at $6: 54 + 49 + 288 millionths.
    try testing.expectEqual(3_910_000, try cost("grok-4.7", tokens, null));
}

test "chat completions: reasoning found only in the total is billed, and hostile counts are not" {
    const reply = try object("{\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":115}}");
    defer reply.deinit();
    try testing.expectEqual(Tokens{ .input = 10, .output = 105 }, Tokens.fromChatCompletion(reply.value.object));
    const hostile = try object("{\"usage\":{\"prompt_tokens\":-4,\"completion_tokens\":99999999999,\"prompt_tokens_details\":[]}}");
    defer hostile.deinit();
    try testing.expectEqual(Tokens{}, Tokens.fromChatCompletion(hostile.value.object));
}

test "DeepSeek's usage example: cached tokens come on top of the reported input, and the hour decides the price" {
    // https://api-docs.deepseek.com/guides/anthropic_api: input_tokens 2912,
    // cache_read_input_tokens 256, output_tokens 52. http_sentinel adds the
    // cached part back, so the whole prompt is 3,168.
    const tokens: Tokens = .fromUsage(.{ .input_tokens = 3_168, .cache_read_tokens = 256, .output_tokens = 52 });
    // At peak: 2912 x 1.32 + 256 x 0.044 + 52 x 3.96 = 4061.024 millionths.
    try testing.expectEqual(40_610_240, try cost("deepseek-v4-pro", tokens, wednesday + 7 * hour));
    try testing.expectEqual(20_305_120, try cost("deepseek-v4-pro", tokens, wednesday + 12 * hour));
    // Without a time, the most it can be.
    try testing.expectEqual(40_610_240, try cost("deepseek-v4-pro", tokens, null));
}

test "DeepSeek's peak hours: 01:00-04:00 and 06:00-10:00 UTC, Monday to Friday" {
    const d: models.Discount = .deepseek_off_peak;
    const Case = struct { h: i64, off_peak: bool };
    for ([_]Case{ .{ .h = 0, .off_peak = true }, .{ .h = 1, .off_peak = false }, .{ .h = 3, .off_peak = false }, .{ .h = 4, .off_peak = true }, .{ .h = 5, .off_peak = true }, .{ .h = 6, .off_peak = false }, .{ .h = 9, .off_peak = false }, .{ .h = 10, .off_peak = true }, .{ .h = 23, .off_peak = true } }) |c| {
        try testing.expectEqual(c.off_peak, d.applies(wednesday + c.h * hour));
        try testing.expectEqual(c.off_peak, d.applies(wednesday + (c.h + 1) * hour - 1));
    }
    const day = std.time.ms_per_day;
    try testing.expect(!d.applies(wednesday - 2 * day + 7 * hour)); // Monday
    try testing.expect(!d.applies(wednesday + 2 * day + 7 * hour)); // Friday
    try testing.expect(d.applies(wednesday + 3 * day + 7 * hour)); // Saturday
    try testing.expect(d.applies(wednesday + 4 * day + 7 * hour)); // Sunday
}

test "Gemini: the prompt count includes cached tokens, thoughts are output, tool prompts are input" {
    // https://ai.google.dev/api/generate-content#UsageMetadata
    const reply = try object(
        \\{"usageMetadata":{"promptTokenCount":5000,"cachedContentTokenCount":4096,"candidatesTokenCount":200,"thoughtsTokenCount":300,"toolUsePromptTokenCount":100,"totalTokenCount":5600}}
    );
    defer reply.deinit();
    const tokens: Tokens = .fromGemini(reply.value.object);
    try testing.expectEqual(Tokens{ .input = 5_100, .output = 500, .cache_read = 4_096 }, tokens);
    // 1,004 at $1.50, 4,096 at $0.075, 500 at $7.50: 1506 + 307.2 + 3750.
    try testing.expectEqual(55_632_000, try cost("gemini-helium", tokens, null));
}

test "Gemini 3.8 Flash is half price until the end of 2026, Pacific time" {
    const tokens: Tokens = .{ .input = 1_000_000 };
    const end = comptime models.dateMs("2027-01-01") + 8 * hour;
    try testing.expectEqual(7_500_000_000, try cost("gemini-3.8-flash", tokens, end - 1));
    try testing.expectEqual(15_000_000_000, try cost("gemini-3.8-flash", tokens, end));
}

test "long prompts: the higher rates cover the whole request, from each provider's own threshold" {
    // Haiku 5.5: "for prompts up to 100,000 tokens", then five times as much.
    try testing.expectEqual(100_000_000, try cost("claude-haiku-5-5", .{ .input = 100_000 }, null));
    try testing.expectEqual(500_005_000, try cost("claude-haiku-5-5", .{ .input = 100_001 }, null));
    // xAI: "requests whose prompt reaches" 200k. Cached tokens count.
    try testing.expectEqual(199_998 * 5_000 + 20_000, try cost("grok-4.7", .{ .input = 199_999, .cache_read = 199_998 }, null));
    try testing.expectEqual(200_000 * 10_000 + 120_000, try cost("grok-4.7", .{ .input = 200_000, .cache_read = 200_000, .output = 1 }, null));
    // OpenAI: "Above 272,000 input tokens, including cached input".
    try testing.expectEqual(272_000 * 20_000 + 100_000, try cost("gpt-6.2-sol", .{ .input = 272_000, .output = 1 }, null));
    try testing.expectEqual(272_001 * 40_000 + 150_000, try cost("gpt-6.2-sol", .{ .input = 272_001, .output = 1 }, null));
}

test "a provider without a cached rate bills cached and written tokens as plain input" {
    try testing.expectEqual(
        try cost("gpt-5.4-pro", .{ .input = 1_000 }, null),
        try cost("gpt-5.4-pro", .{ .input = 1_000, .cache_read = 600, .cache_write = 300 }, null),
    );
}

test "impossible counts: never negative, never more than the whole prompt at the dearest rate, no overflow" {
    const max = std.math.maxInt(u32);
    try testing.expectEqual(100 * 2_000, try cost("claude-opus-5-6", .{ .input = 100, .cache_read = max }, null));
    try testing.expectEqual(100 * 2_000, try cost("claude-opus-5-6", .{ .input = 100, .cache_read = max, .cache_write = max }, null));
    try testing.expectEqual(0, try cost("claude-opus-5-6", .{ .cache_read = 5, .cache_write = 5 }, null));
    const most = try billing.actualCost("gpt-5.5-pro", .{ .input = max, .output = max }, .free, null);
    try testing.expect(most.cost > 0 and most.margin > 0 and most.total() > most.cost);
}

test "a fraction of a tick is rounded up, once" {
    const rates: models.Rates = .{ .input = 1, .output = 1, .cached = 1, .cache_write = 1 };
    try testing.expectEqual(1, billing.tokenTicks(rates, .{ .input = 1, .output = 1 }));
    try testing.expectEqual(1, billing.tokenTicks(rates, .{ .input = 999_999, .output = 1 }));
    try testing.expectEqual(2, billing.tokenTicks(rates, .{ .input = 1_000_000, .output = 1 }));
    try testing.expectEqual(0, billing.tokenTicks(rates, .{}));
}

test "a model without token prices is an error: unknown, image, speech" {
    for ([_][]const u8{ "no-such-model", "grok-imagine-image", "grok-tts", "gemini-2.5-flash-image", "text-embedding-3-small", "" }) |id| {
        try testing.expectError(error.UnknownModel, billing.actualCost(id, .{ .input = 1_000 }, .free, null));
        try testing.expectError(error.UnknownModel, billing.calculateCap(id, 100, 100, 1_000_000_000, .free));
    }
    try testing.expectEqual(std.http.Status.bad_request, billing.reserveError(error.UnknownModel).status);
    try testing.expectEqual(std.http.Status.payment_required, billing.reserveError(error.InsufficientBalance).status);
}

test "a reply without usage is estimated from its size" {
    try testing.expectEqual(Tokens{ .input = 100, .output = 25 }, (Tokens{}).orEstimate(400, 100));
    try testing.expectEqual(Tokens{ .input = 7, .output = 3, .cache_read = 2 }, (Tokens{ .input = 7, .output = 3, .cache_read = 2 }).orEstimate(400, 100));
    try testing.expectEqual(Tokens{ .input = 100 }, (Tokens{}).orEstimate(400, 0));
}

test "the reservation covers a prompt that turns out to be all cache writes, at the peak price" {
    const tokens: Tokens = .{ .input = 10_000, .output = 1_000, .cache_write = 10_000 };
    for ([_][]const u8{ "claude-opus-5-6", "gpt-6.2-sol", "deepseek-flash", "gemini-3.8-flash", "claude-haiku-5-5" }) |id| {
        const cap = (try billing.calculateCap(id, 1_000, 10_000, 1_000_000_000_000, .pro)).?;
        try testing.expectEqual(1_000, cap.capped_max_tokens);
        try testing.expect(cap.reservation_ticks >= (try billing.actualCost(id, tokens, .pro, wednesday + 7 * hour)).total());
    }
}

test "settling: the charge comes off the balance once, and a missing charge keeps the reservation" {
    var fx = try integration.TestFixture.init(testing.allocator, "settle");
    defer fx.deinit();
    const auth = fx.authContext();
    const start = auth.account.balance_ticks;
    const first = try billing.reserveWithCap(&fx.store, fx.io(), &auth, "claude-opus-5-6", 1_000, 2_000, "/t");
    const charge = try billing.actualCost("claude-opus-5-6", .{ .input = 2_000, .output = 500, .cache_read = 1_500 }, .free, null);
    // 500 x $4 + 1,500 x $0.20 + 500 x $20 = 12,300 millionths, and 30%.
    try testing.expectEqual(billing.Charge{ .cost = 123_000_000, .margin = 36_900_000 }, charge);
    billing.commit(&fx.store, fx.io(), first.reservation_id, charge);
    const settled = fx.store.accounts.getPtr(fx.account_id).?.balance_ticks;
    try testing.expectEqual(start - 159_900_000, settled);

    const second = try billing.reserveWithCap(&fx.store, fx.io(), &auth, "claude-opus-5-6", 1_000, 2_000, "/t");
    const held = fx.store.accounts.getPtr(fx.account_id).?.balance_ticks;
    try testing.expect(held < settled);
    billing.commit(&fx.store, fx.io(), second.reservation_id, null);
    try testing.expectEqual(held, fx.store.accounts.getPtr(fx.account_id).?.balance_ticks);
    try testing.expectEqual(null, fx.store.getReservation(second.reservation_id));
}

test "retired names: refused from their date with the replacement named, usable before" {
    const stop = comptime models.dateMs("2027-01-06");
    for ([_][]const u8{ "tts-1", "tts-1-hd", "gpt-4o-mini-tts" }) |id| {
        try testing.expectEqual(null, models.rejectionAt(id, stop - 1));
        const refused = models.rejectionAt(id, stop).?;
        try testing.expectEqual(std.http.Status.bad_request, refused.status);
        const body = try object(refused.body);
        defer body.deinit();
        try testing.expectEqualStrings("model_retired", body.value.object.get("error").?.string);
        try testing.expectEqualStrings("grok-tts", body.value.object.get("replacement").?.string);
    }
    const chat = try object(models.rejectionAt("deepseek-chat", wednesday).?.body);
    defer chat.deinit();
    try testing.expectEqualStrings("deepseek-chat was retired by its provider on 2026-07-24. Use deepseek-flash.", chat.value.object.get("message").?.string);
    const unknown = try object(models.rejectionAt("no-such-model", wednesday).?.body);
    defer unknown.deinit();
    try testing.expectEqualStrings("unknown_model", unknown.value.object.get("error").?.string);
    try testing.expectEqual(null, models.rejectionAt("claude-opus-5-6", wednesday));
}

test "an alias the provider still serves costs what the provider charges for it" {
    const tokens: Tokens = .{ .input = 10_000, .output = 1_000, .cache_read = 5_000 };
    for ([_][2][]const u8{
        .{ "grok-4-1-fast-reasoning", "grok-4.3" },
        .{ "grok-4-1-fast-non-reasoning", "grok-4.3" },
        .{ "deepseek-v4-flash", "deepseek-flash" },
        .{ "gemini-2.5-flash", "gemini-3.5-flash-lite" },
        .{ "gemini-2.5-pro", "gemini-3.8-flash" },
        .{ "gemini-4-argon", "gemini-4-carbon" },
    }) |pair| for ([_]?i64{ null, wednesday + 12 * hour }) |at| {
        try testing.expectEqual(try cost(pair[1], tokens, at), try cost(pair[0], tokens, at));
    };
}

test "the tables: rates in order, long rates above short ones, names once, replacements listed" {
    for (models.models, 0..) |m, i| {
        errdefer std.debug.print("models.csv: {s}\n", .{m.api_model_id});
        for (models.models[0..i]) |other| try testing.expect(!std.mem.eql(u8, other.api_model_id, m.api_model_id));
        try testing.expect(m.margin_bps >= 0 and m.margin_bps < 10_000);
        try testing.expect(models.Route.fromString(m.route) != .unknown);
        try testing.expect(m.per_unit_ticks > 0 or m.input_ticks_per_million > 0);
        if (std.mem.eql(u8, m.category, "Text")) _ = try models.getPricing(m.api_model_id);
        const short = models.ratesFor(m, 0, null);
        try testing.expect(short.cached <= short.input and short.cache_write >= short.input);
        // Whole ticks per token, so nothing is ever rounded.
        for ([_]i64{ short.input, short.output, short.cached, short.cache_write }) |r| try testing.expectEqual(0, @mod(r, 2_000_000));
        const long = models.ratesFor(m, std.math.maxInt(u32), null);
        try testing.expect(long.input >= short.input and long.output >= short.output and long.cached >= short.cached and long.cache_write >= short.cache_write);
    }
    for (models.retired_models, 0..) |r, i| {
        errdefer std.debug.print("retired_models.csv: {s}\n", .{r.id});
        for (models.retired_models[0..i]) |other| try testing.expect(!std.mem.eql(u8, other.id, r.id));
        // A listed model is not retired yet; a retired one names a listed model.
        if (models.getModel(r.id) != null) try testing.expect(r.stopped_ms > wednesday);
        const body = try object(r.body);
        defer body.deinit();
        if (body.value.object.get("replacement").? == .string) {
            const replacement = body.value.object.get("replacement").?.string;
            try testing.expect(models.getModel(replacement) != null);
            try testing.expectEqual(null, models.rejectionAt(replacement, r.stopped_ms));
        }
    }
}

test "the model list gives a deprecated model's shutdown date, and only a deprecated one's" {
    defer models.deinitModelParameters();
    const text = try models.buildModelsJson(testing.allocator);
    defer testing.allocator.free(text);
    const body = try object(text);
    defer body.deinit();
    try testing.expectEqual(2.0, body.value.object.get("models").?.array.items[0].object.get("input_per_million").?.float);
    const pricing = try models.buildPricingJson(testing.allocator);
    defer testing.allocator.free(pricing);
    const prices = try object(pricing);
    defer prices.deinit();
    try testing.expectEqual(2.0, prices.value.object.get("pricing").?.array.items[0].object.get("input_per_million").?.float);
    var deprecated: usize = 0;
    for (body.value.object.get("models").?.array.items) |entry| {
        const id = entry.object.get("id").?.string;
        const date = if (entry.object.get("deprecated_until")) |d| d.string else null;
        if (date != null) deprecated += 1;
        for ([_][]const u8{ "tts-1", "tts-1-hd", "gpt-4o-mini-tts" }) |voice| {
            if (std.mem.eql(u8, id, voice)) {
                try testing.expectEqualStrings("2027-01-06", date.?);
                try testing.expect(entry.object.get("parameters") != null);
            }
        }
        if (std.mem.eql(u8, id, "grok-tts") or std.mem.eql(u8, id, "claude-opus-5-6")) try testing.expectEqual(null, date);
    }
    try testing.expect(deprecated > 3);
    // Google's older preview voice goes the same way.
    const refused = try object(models.rejectionAt("gemini-3.1-flash-tts-preview", comptime models.dateMs("2027-01-30")).?.body);
    defer refused.deinit();
    try testing.expectEqualStrings("gemini-3.8-flash-tts", refused.value.object.get("replacement").?.string);
}
