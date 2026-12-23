// Billing — two-phase commit with dynamic output capping
// RESERVE → Provider Call → COMMIT or ROLLBACK
// Never call a provider without a balance reservation.
// Integer ticks only. Fail-closed on all errors.
//
// Dynamic Output Capping:
//   Instead of failing when the user can't afford worst-case output,
//   we calculate affordable_output_tokens and cap max_tokens to that.
//   The provider enforces the cap; we refund unused reservation on commit.

const std = @import("std");
const Io = std.Io;
const store_mod = @import("store/store.zig");
const types = @import("store/types.zig");
const models_mod = @import("models.zig");
const hs = @import("http-sentinel");
const common = hs.ai.common;

// ── Token usage ────────────────────────────────────────────────

/// The tokens of one request, as every charge is computed from. Providers
/// differ in what their input count covers; here `input` is always the whole
/// prompt, and `cache_read` and `cache_write` are parts of it.
pub const Tokens = struct {
    input: u32 = 0,
    /// Everything billed as output, reasoning included.
    output: u32 = 0,
    cache_read: u32 = 0,
    cache_write: u32 = 0,

    /// From an http_sentinel reply, which already counts this way for every
    /// provider: Anthropic's `input_tokens` leaves cached tokens out and
    /// they are added back; OpenAI's and xAI's includes them.
    pub fn fromUsage(usage: common.UsageStats) Tokens {
        return .{
            .input = usage.input_tokens,
            .output = usage.output_tokens,
            .cache_read = usage.cache_read_tokens,
            .cache_write = usage.cache_creation_tokens,
        };
    }

    /// From a `generateContent` reply. `promptTokenCount` includes the cached
    /// part; thoughts are billed as output but counted apart.
    /// https://ai.google.dev/api/generate-content#UsageMetadata
    pub fn fromGemini(root: std.json.ObjectMap) Tokens {
        const usage = common.jsonGetObject(root, "usageMetadata") orelse return .{};
        const total = common.jsonGetU32(usage, "totalTokenCount") orelse 0;
        const prompt = common.jsonGetU32(usage, "promptTokenCount");
        const candidates = common.jsonGetU32(usage, "candidatesTokenCount");
        if (prompt == null and candidates == null) {
            const output = @divFloor(total, 3);
            return .{ .input = total - output, .output = output };
        }
        return .{
            .input = (prompt orelse 0) +| (common.jsonGetU32(usage, "toolUsePromptTokenCount") orelse 0),
            .output = (candidates orelse 0) +| (common.jsonGetU32(usage, "thoughtsTokenCount") orelse 0),
            .cache_read = common.jsonGetU32(usage, "cachedContentTokenCount") orelse 0,
        };
    }

    /// From a chat-completions reply (OpenAI and the models that copy it).
    /// `prompt_tokens` includes `cached_tokens`. Reasoning can be missing from
    /// `completion_tokens` but not from `total_tokens`.
    /// https://docs.grok.com/developers/advanced-api-usage/prompt-caching/usage-and-pricing
    pub fn fromChatCompletion(root: std.json.ObjectMap) Tokens {
        const usage = common.jsonGetObject(root, "usage") orelse return .{};
        const input = common.jsonGetU32(usage, "prompt_tokens") orelse 0;
        var out: Tokens = .{ .input = input, .output = common.jsonGetU32(usage, "completion_tokens") orelse 0 };
        if (common.jsonGetU32(usage, "total_tokens")) |total| out.output = @max(out.output, total -| input);
        if (common.jsonGetObject(usage, "prompt_tokens_details")) |details| {
            out.cache_read = common.jsonGetU32(details, "cached_tokens") orelse 0;
            out.cache_write = common.jsonGetU32(details, "cache_write_tokens") orelse 0;
        }
        return out;
    }

    /// A count the provider left out is estimated from the size of the text,
    /// so that a reply without usage is not free.
    pub fn orEstimate(self: Tokens, request_bytes: usize, reply_bytes: usize) Tokens {
        var out = self;
        if (out.input == 0) out.input = estimateInputTokens(request_bytes);
        if (out.output == 0 and reply_bytes > 0) out.output = estimateInputTokens(reply_bytes);
        return out;
    }
};

// ── Pricing Helpers ────────────────────────────────────────────

/// Ticks for `tokens` at each rate, rounded up to a whole tick once, at the
/// end. Exact for every listed price.
pub fn tokenTicks(rates: models_mod.Rates, tokens: Tokens) i64 {
    // The parts cannot add up to more than the whole, whatever was reported.
    const read = @min(tokens.cache_read, tokens.input);
    const written = @min(tokens.cache_write, tokens.input - read);
    const plain = tokens.input - read - written;
    const scaled = @as(i128, plain) * rates.input +
        @as(i128, read) * rates.cached +
        @as(i128, written) * rates.cache_write +
        @as(i128, tokens.output) * rates.output;
    const ticks = @divFloor(scaled + 999_999, 1_000_000);
    return @intCast(std.math.clamp(ticks, 0, max_ticks));
}

/// Far above any real charge, and low enough that adding a margin to it
/// cannot overflow.
const max_ticks: i64 = std.math.maxInt(i64) / 16;

fn marginOn(cost: i64, tier: types.DevTier) i64 {
    return @intCast(@divFloor(@as(i128, cost) * tier.marginBps(), 10_000));
}

/// Estimate input tokens from message payload size (~4 chars/token for English).
pub fn estimateInputTokens(messages_byte_len: usize) u32 {
    return @intCast(std.math.clamp(messages_byte_len / 4, 1, std.math.maxInt(u32)));
}

// ── Dynamic Output Capping ─────────────────────────────────────

/// Result of the dynamic capping calculation.
pub const BillingCap = struct {
    /// max_tokens to send to the provider (capped to what the user can afford)
    capped_max_tokens: u32,
    /// Total ticks to reserve (input estimate + capped output)
    reservation_ticks: i64,
    /// Estimated input cost in ticks
    input_cost_ticks: i64,
};

/// Calculate affordable output tokens and the reservation amount.
/// Never fails due to balance — instead caps output to what the user can afford.
/// Returns null only if the user can't afford even 1 output token (truly broke).
pub fn calculateCap(
    model: []const u8,
    requested_max_tokens: u32,
    estimated_input_tokens: u32,
    balance_ticks: i64,
    tier: types.DevTier,
) !?BillingCap {
    const model_entry = try models_mod.getPricing(model);
    // The list price: the hour the provider will bill is not known yet.
    const rates = models_mod.ratesFor(model_entry, estimated_input_tokens, null);

    // The whole prompt may turn out to be a cache write, which can cost more
    // than plain input.
    const raw_input_cost = tokenTicks(rates, .{
        .input = estimated_input_tokens,
        .cache_write = if (rates.cache_write > rates.input) estimated_input_tokens else 0,
    });
    const input_cost = raw_input_cost + marginOn(raw_input_cost, tier);

    // Remaining balance after input
    const remaining = balance_ticks - input_cost;
    if (remaining <= 0) return null; // can't even afford the input

    // Affordable output tokens (accounting for margin)
    const raw_per_token = tokenTicks(rates, .{ .output = 1 });
    const output_cost_per_token = raw_per_token + marginOn(raw_per_token, tier);
    const affordable_output: u32 = @intCast(@min(
        @divFloor(remaining, output_cost_per_token),
        std.math.maxInt(u32),
    ));

    if (affordable_output == 0) return null; // can't afford even 1 output token

    // Cap to the lesser of requested and affordable
    const capped: u32 = @min(requested_max_tokens, affordable_output);

    // Reservation = input cost + capped output cost (with margin)
    const reservation = input_cost + @as(i64, capped) * output_cost_per_token;

    return .{
        .capped_max_tokens = capped,
        .reservation_ticks = @max(reservation, 1000), // minimum 1000 ticks
        .input_cost_ticks = input_cost,
    };
}

// ── Reserve / Commit / Rollback ────────────────────────────────

/// Reserve balance with dynamic output capping.
/// Returns (reservation_id, capped_max_tokens) or error if truly broke.
pub fn reserveWithCap(
    store: *store_mod.Store,
    io: Io,
    auth: *const types.AuthContext,
    model: []const u8,
    requested_max_tokens: u32,
    estimated_input_tokens: u32,
    endpoint: []const u8,
) !struct { reservation_id: u64, capped_max_tokens: u32 } {
    const cap = (try calculateCap(
        model,
        requested_max_tokens,
        estimated_input_tokens,
        auth.account.balance_ticks,
        auth.account.tier,
    )) orelse return error.InsufficientBalance;

    const rid = try store.reserve(
        io,
        auth.account.id.slice(),
        auth.key_hash,
        cap.reservation_ticks,
        endpoint,
        model,
    );

    return .{
        .reservation_id = rid,
        .capped_max_tokens = cap.capped_max_tokens,
    };
}

/// Why a reservation failed, as a response.
pub fn reserveError(err: anyerror) @import("router.zig").Response {
    return switch (err) {
        error.UnknownModel => .{ .status = .bad_request, .body =
            \\{"error":"unknown_model","message":"This model has no per-token price here. Check /qai/v1/models."}
        },
        error.InsufficientBalance => .{ .status = .payment_required, .body =
            \\{"error":"insufficient_balance","message":"Not enough balance for this request"}
        },
        else => .{ .status = .internal_server_error, .body =
            \\{"error":"internal","message":"Could not reserve balance"}
        },
    };
}

/// Legacy estimate (kept for tests and estimation display). Returns
/// 0 for unknown models — the caller should have already rejected
/// unknown models via getPricing or getModel before reaching here.
/// Returning 0 instead of guessing keeps callers' "min reservation"
/// floor in effect rather than silently overcharging.
pub fn estimateCost(model: []const u8, max_tokens: u32) i64 {
    const pricing = models_mod.getPricing(model) catch return 0;
    return tokenTicks(models_mod.ratesFor(pricing, max_tokens / 2, null), .{ .input = max_tokens / 2, .output = max_tokens });
}

/// What one request costs: the provider's price, and the tier's margin on it.
pub const Charge = struct {
    cost: i64,
    margin: i64,

    pub fn total(self: Charge) i64 {
        return self.cost + self.margin;
    }
};

/// The charge for `tokens` of `model`, sent at `at_ms` (Unix milliseconds;
/// null for the list price). A model without a price is an error, never free.
pub fn actualCost(model: []const u8, tokens: Tokens, tier: types.DevTier, at_ms: ?i64) models_mod.PricingError!Charge {
    const entry = try models_mod.getPricing(model);
    const cost = tokenTicks(models_mod.ratesFor(entry, tokens.input, at_ms), tokens);
    return .{ .cost = cost, .margin = marginOn(cost, tier) };
}

/// Settle a reservation after a successful provider call. Without a charge,
/// because the model has no price, the whole reservation is kept: the
/// provider has been paid by then.
pub fn commit(store: *store_mod.Store, io: Io, reservation_id: u64, charge: ?Charge) void {
    const settled = charge orelse Charge{
        .cost = (store.getReservation(reservation_id) orelse return).amount_ticks,
        .margin = 0,
    };
    store.commitReservation(io, reservation_id, settled.cost, settled.margin) catch {};
}

/// Rollback billing on provider failure.
pub fn rollback(
    store: *store_mod.Store,
    io: Io,
    reservation_id: u64,
) void {
    store.rollbackReservation(io, reservation_id);
}
