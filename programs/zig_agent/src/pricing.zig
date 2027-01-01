//! Usage money (spec 09): the seller named by the lane, the price lookup on
//! a reduced compiled rate card, and the bill for one call. The card carries
//! the rows spec 09 §1.4 lists as the ones a v1 user hits (every model a
//! golden uses among them); `DECISIONS.md` records the choice.

const std = @import("std");
const types = @import("types.zig");

pub const Seller = enum { none, anthropic, openai, xai, deepseek, zai, gemini, dashscope, vertex, cloudflare, moonshot, ollama };

pub const Rates = struct {
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    /// The rates of a whole request whose prompt, cached tokens included, is over `above`.
    long: ?Long = null,
};

pub const Long = struct { above: u64, input: f64, output: f64, cache_read: f64, cache_write: f64 };

const Route = enum { direct, google_genai, vertex_maas, vertex_native, cloudflare };

const Row = struct {
    id: []const u8,
    provider: []const u8,
    route: Route,
    rates: Rates,
    /// Lane `google-genai` exception (input, output, cached).
    lane: ?Rates = null,
};

const G = "Google";
const rows = [_]Row{
    // Gemini (maker route google-genai; no published cache write)
    .{ .id = "gemini-4-hydrogen", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.075 } },
    .{ .id = "gemini-4-neon", .provider = G, .route = .google_genai, .rates = .{ .input = 3, .output = 15, .cache_read = 0.15 } },
    .{ .id = "gemini-4-argon", .provider = G, .route = .google_genai, .rates = .{ .input = 4, .output = 20, .cache_read = 0.2 }, .lane = .{ .input = 2, .output = 10, .cache_read = 0.1 } },
    .{ .id = "gemini-4-carbon", .provider = G, .route = .google_genai, .rates = .{ .input = 4, .output = 20, .cache_read = 0.2 }, .lane = .{ .input = 2, .output = 10, .cache_read = 0.1 } },
    .{ .id = "gemini-3.6-flash", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 }, .lane = .{ .input = 0.75, .output = 3.75, .cache_read = 0.075 } },
    .{ .id = "gemini-3.7-flash", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 }, .lane = .{ .input = 0.75, .output = 3.75, .cache_read = 0.075 } },
    .{ .id = "gemini-3.8-flash", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 }, .lane = .{ .input = 0.75, .output = 3.75, .cache_read = 0.075 } },
    .{ .id = "gemini-3.5-flash", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 9, .cache_read = 0.15 } },
    .{ .id = "gemini-3.5-flash-lite", .provider = G, .route = .google_genai, .rates = .{ .input = 0.3, .output = 2.5, .cache_read = 0.03 } },
    .{ .id = "gemini-3.1-flash-lite", .provider = G, .route = .google_genai, .rates = .{ .input = 0.25, .output = 1.5, .cache_read = 0.025 } },
    .{ .id = "gemini-3.1-pro-preview", .provider = G, .route = .google_genai, .rates = .{ .input = 2, .output = 12, .cache_read = 0.2 } },
    .{ .id = "gemini-3-flash-preview", .provider = G, .route = .google_genai, .rates = .{ .input = 0.5, .output = 3, .cache_read = 0.05 } },
    .{ .id = "gemini-2.5-pro", .provider = G, .route = .google_genai, .rates = .{ .input = 1.25, .output = 10, .cache_read = 0.125 } },
    .{ .id = "gemini-2.5-flash", .provider = G, .route = .google_genai, .rates = .{ .input = 0.3, .output = 2.5, .cache_read = 0.03 } },
    .{ .id = "gemini-2.5-flash-lite", .provider = G, .route = .google_genai, .rates = .{ .input = 0.1, .output = 0.4, .cache_read = 0.01 } },
    .{ .id = "gemini-flash-latest", .provider = G, .route = .google_genai, .rates = .{ .input = 1.5, .output = 9, .cache_read = 0.15 } },
    .{ .id = "gemini-flash-lite-latest", .provider = G, .route = .google_genai, .rates = .{ .input = 0.25, .output = 1.5, .cache_read = 0.025 } },
    // DeepSeek
    .{ .id = "deepseek-chat", .provider = "DeepSeek", .route = .direct, .rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.006 } },
    .{ .id = "deepseek-reasoner", .provider = "DeepSeek", .route = .direct, .rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.006 } },
    .{ .id = "deepseek-flash", .provider = "DeepSeek", .route = .direct, .rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.006 } },
    .{ .id = "deepseek-v4-flash", .provider = "DeepSeek", .route = .direct, .rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.006 } },
    .{ .id = "deepseek-v4-pro", .provider = "DeepSeek", .route = .direct, .rates = .{ .input = 1.32, .output = 3.96, .cache_read = 0.044 } },
    .{ .id = "deepseek-ai/deepseek-v4.1-flash-maas", .provider = "DeepSeek", .route = .vertex_maas, .rates = .{ .input = 0.3, .output = 1.2, .cache_read = 0.03 } },
    // GLM
    .{ .id = "glm-5.3", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.4, .output = 4.4, .cache_read = 0.26 } },
    .{ .id = "glm-5.3-flash", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.15, .output = 0.5, .cache_read = 0.03 } },
    .{ .id = "glm-5.2", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.4, .output = 4.4 } },
    .{ .id = "glm-5.1", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.4, .output = 4.4 } },
    .{ .id = "glm-5-turbo", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.2, .output = 4 } },
    .{ .id = "glm-5", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1, .output = 3.2 } },
    .{ .id = "glm-5v-turbo", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.2, .output = 4 } },
    .{ .id = "glm-4.7", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.6, .output = 2.2 } },
    .{ .id = "glm-4.6", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.6, .output = 2.2 } },
    .{ .id = "glm-4.5", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.6, .output = 2.2 } },
    .{ .id = "glm-4.7-flashx", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.07, .output = 0.4 } },
    .{ .id = "glm-4.6v", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.3, .output = 0.9 } },
    .{ .id = "glm-4.6v-flashx", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.04, .output = 0.4 } },
    .{ .id = "glm-4.5-air", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.2, .output = 1.1 } },
    .{ .id = "glm-4.5-airx", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 1.1, .output = 4.5 } },
    .{ .id = "glm-4.5-x", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 2.2, .output = 8.9 } },
    .{ .id = "glm-4-32b-0414-128k", .provider = "Z.ai", .route = .direct, .rates = .{ .input = 0.14, .output = 0.14 } },
    // Qwen
    .{ .id = "qwen3.8-max-0902", .provider = "Qwen", .route = .direct, .rates = .{ .input = 2, .output = 6, .cache_read = 0.25 } },
    .{ .id = "qwen4-max", .provider = "Qwen", .route = .direct, .rates = .{ .input = 1.5, .output = 4.5, .cache_read = 0.075 } },
    .{ .id = "qwen3.8-flash", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.15, .output = 0.47, .cache_read = 0.016 } },
    .{ .id = "qwen3.7-plus", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.4, .output = 1.6, .cache_read = 0.04 } },
    .{ .id = "qwen3.6-flash", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.25, .output = 1.5, .cache_read = 0.025 } },
    .{ .id = "qwen3-coder-plus", .provider = "Qwen", .route = .direct, .rates = .{ .input = 1, .output = 5, .cache_read = 0.1 } },
    .{ .id = "qwen3-coder-flash", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.3, .output = 1.5, .cache_read = 0.03 } },
    .{ .id = "qwen-turbo", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.05, .output = 0.2, .cache_read = 0.005 } },
    .{ .id = "qwen-vl-max", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.8, .output = 3.2, .cache_read = 0.08 } },
    .{ .id = "qwen3.5-omni-plus", .provider = "Qwen", .route = .direct, .rates = .{ .input = 1.4, .output = 8.3 } },
    .{ .id = "qwen3.5-omni-flash", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.4, .output = 2.2 } },
    .{ .id = "qwen3-omni-flash", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.43, .output = 3.06 } },
    .{ .id = "qwen-omni-turbo", .provider = "Qwen", .route = .direct, .rates = .{ .input = 0.07, .output = 0.63 } },
    .{ .id = "dashscope-glm-5.2", .provider = "Qwen", .route = .direct, .rates = .{ .input = 1.4, .output = 4.4 } },
    // Cloudflare resale
    .{ .id = "@cf/zai-org/glm-5.2", .provider = "Cloudflare", .route = .cloudflare, .rates = .{ .input = 1.4, .output = 4.4, .cache_read = 0.26 } },
    .{ .id = "@cf/google/gemma-4-26b-a4b-it", .provider = "Cloudflare", .route = .cloudflare, .rates = .{ .input = 0.1, .output = 0.3 } },
    .{ .id = "@cf/meta/llama-3.3-70b-instruct-fp8-fast", .provider = "Cloudflare", .route = .cloudflare, .rates = .{ .input = 0.293, .output = 2.253 } },
    .{ .id = "@cf/nvidia/nemotron-3-120b-a12b", .provider = "Cloudflare", .route = .cloudflare, .rates = .{ .input = 0.5, .output = 1.5 } },
    .{ .id = "@cf/moonshotai/kimi-k2.6", .provider = "Cloudflare", .route = .cloudflare, .rates = .{ .input = 0.95, .output = 4, .cache_read = 0.16 } },
    // Other makers the goldens name
    .{ .id = "gpt-6-astra", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 10, .output = 50, .cache_read = 1, .cache_write = 12.5, .long = openaiLong(20, 75, 2, 25) } },
    .{ .id = "gpt-6.3-astra", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 8, .output = 40, .cache_read = 0.4, .cache_write = 10, .long = openaiLong(16, 60, 0.8, 20) } },
    .{ .id = "gpt-6.2-astra", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 8, .output = 40, .cache_read = 0.4, .cache_write = 10, .long = openaiLong(16, 60, 0.8, 20) } },
    .{ .id = "gpt-6.2-sol", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 2, .output = 10, .cache_read = 0.1, .cache_write = 2.5, .long = openaiLong(4, 15, 0.2, 5) } },
    .{ .id = "gpt-6.1-sol", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 2, .output = 10, .cache_read = 0.1, .cache_write = 2.5, .long = openaiLong(4, 15, 0.2, 5) } },
    .{ .id = "gpt-6.1-terra", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 1, .output = 5, .cache_read = 0.05, .cache_write = 1.25, .long = openaiLong(2, 7.5, 0.1, 2.5) } },
    .{ .id = "gpt-5.6-luna", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 0.2, .output = 1.2, .cache_read = 0.02, .cache_write = 0.25, .long = openaiLong(0.4, 1.8, 0.04, 0.5) } },
    .{ .id = "gpt-5.4-mini", .provider = "OpenAI", .route = .direct, .rates = .{ .input = 0.75, .output = 4.5, .cache_read = 0.075 } },
    .{ .id = "claude-haiku-5-5", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 0.1, .output = 0.5, .cache_read = 0.01, .cache_write = 0.125, .long = .{ .above = 100_000, .input = 0.5, .output = 2.5, .cache_read = 0.05, .cache_write = 0.625 } } },
    .{ .id = "claude-opus-5-5", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 4, .output = 20, .cache_read = 0.2, .cache_write = 5 } },
    .{ .id = "claude-opus-5-6", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 4, .output = 20, .cache_read = 0.2, .cache_write = 5 } },
    .{ .id = "claude-sonnet-5-6", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 2, .output = 10, .cache_read = 0.1, .cache_write = 2.5 } },
    .{ .id = "claude-fable-5-2", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 8, .output = 40, .cache_read = 0.2, .cache_write = 10 } },
    .{ .id = "claude-fable-5-1", .provider = "Anthropic", .route = .direct, .rates = .{ .input = 10, .output = 50, .cache_read = 0.25, .cache_write = 12.5 } },
    .{ .id = "grok-4.7", .provider = "xAI", .route = .direct, .rates = .{ .input = 2, .output = 6, .cache_read = 0.5 } },
};

fn openaiLong(input: f64, output: f64, cache_read: f64, cache_write: f64) Long {
    return .{ .above = 272_000, .input = input, .output = output, .cache_read = cache_read, .cache_write = cache_write };
}

const DashRow = struct { id: []const u8, rates: Rates };
const dashscope_rates = [_]DashRow{
    .{ .id = "qwen4-max", .rates = .{ .input = 1.5, .output = 4.5, .cache_read = 0.075, .cache_write = 1.875 } },
    .{ .id = "qwen3.8-max", .rates = .{ .input = 2, .output = 6, .cache_read = 0.25, .cache_write = 2.5 } },
    .{ .id = "qwen3.8-flash", .rates = .{ .input = 0.15, .output = 0.47, .cache_read = 0.016, .cache_write = 0.2 } },
    .{ .id = "qwen3.8-27b", .rates = .{ .input = 0.5, .output = 3, .cache_read = 0.1 } },
    .{ .id = "qwen3-coder-next", .rates = .{ .input = 0.8, .output = 4 } },
    .{ .id = "glm-5.3", .rates = .{ .input = 1.4, .output = 4.4, .cache_read = 0.26 } },
    .{ .id = "glm-5.2", .rates = .{ .input = 1.4, .output = 4.4, .cache_read = 0.28 } },
    .{ .id = "glm-5.2-fast", .rates = .{ .input = 2.8, .output = 8.8, .cache_read = 0.56 } },
    .{ .id = "glm-5.1", .rates = .{ .input = 1.4, .output = 4.4, .cache_read = 0.26 } },
    .{ .id = "kimi-k3", .rates = .{ .input = 3, .output = 15, .cache_read = 0.3 } },
    .{ .id = "deepseek-v4-pro", .rates = .{ .input = 2.4, .output = 4.8, .cache_read = 0.2 } },
};

const aliases = [_][2][]const u8{
    .{ "gemini-pro-latest", "gemini-3.1-pro-preview" },
    .{ "deepseek-latest", "deepseek-v4-pro" },
    .{ "glm-latest", "glm-5.3" },
    .{ "qwen3.8-max", "qwen3.8-max-0902" },
    .{ "qwen3.8-max-2026-09-02", "qwen3.8-max-0902" },
    .{ "gpt-latest", "gpt-6-astra" },
};

const Scheduled = struct { id: []const u8, from: []const u8, rates: Rates };
const schedule = [_]Scheduled{
    .{ .id = "gemini-4-argon", .from = "2026-12-01", .rates = .{ .input = 4, .output = 20, .cache_read = 0.2 } },
    .{ .id = "gemini-4-carbon", .from = "2026-12-01", .rates = .{ .input = 4, .output = 20, .cache_read = 0.2 } },
    .{ .id = "gemini-3.6-flash", .from = "2027-01-01", .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 } },
    .{ .id = "gemini-3.7-flash", .from = "2027-01-01", .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 } },
    .{ .id = "gemini-3.8-flash", .from = "2027-01-01", .rates = .{ .input = 1.5, .output = 7.5, .cache_read = 0.15 } },
};

/// The seller a base URL names (spec 09 §1.5).
pub fn sellerForUrl(url: []const u8) Seller {
    var buf: [512]u8 = undefined;
    const n = @min(url.len, buf.len);
    const low = std.ascii.lowerString(buf[0..n], url[0..n]);
    const has = struct {
        fn f(h: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, h, needle) != null;
        }
    }.f;
    if (has(low, "dashscope") or has(low, "maas.aliyuncs.com")) return .dashscope;
    if (has(low, "api.deepseek.com")) return .deepseek;
    if (has(low, "api.x.ai") or has(low, "api.grok.com")) return .xai;
    if (has(low, "anthropic.com")) return .anthropic;
    if (has(low, "api.openai.com")) return .openai;
    if (has(low, "aiplatform.googleapis.com")) return .vertex;
    if (has(low, "generativelanguage.googleapis.com")) return .gemini;
    if (has(low, "api.z.ai")) return .zai;
    if (has(low, "moonshot")) return .moonshot;
    if (has(low, "cloudflare.com")) return .cloudflare;
    if (has(low, "ollama.com") or isLocalHost(low)) return .ollama;
    return .none;
}

fn isLocalHost(url: []const u8) bool {
    var rest = url;
    if (std.mem.startsWith(u8, rest, "http://")) rest = rest[7..] else if (std.mem.startsWith(u8, rest, "https://")) rest = rest[8..];
    var host: []const u8 = undefined;
    if (rest.len > 0 and rest[0] == '[') {
        const e = std.mem.indexOfScalar(u8, rest, ']') orelse rest.len;
        host = rest[1..e];
    } else {
        const e = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
        host = rest[0..e];
    }
    const eql = std.mem.eql;
    return eql(u8, host, "localhost") or eql(u8, host, "127.0.0.1") or eql(u8, host, "0.0.0.0") or eql(u8, host, "::1") or std.mem.endsWith(u8, host, ".localhost");
}

/// trim, lowercase, drop `:cloud`, keep the part after the last `/`, drop one dated pin.
pub fn normalise(buf: []u8, model: []const u8) []const u8 {
    const t = std.mem.trim(u8, model, " \t\r\n");
    const n = @min(t.len, buf.len);
    var s: []const u8 = std.ascii.lowerString(buf[0..n], t[0..n]);
    if (std.mem.endsWith(u8, s, ":cloud")) s = s[0 .. s.len - 6];
    if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| s = s[i + 1 ..];
    if (s.len > 11 and isDatedDash(s[s.len - 11 ..])) return s[0 .. s.len - 11];
    if (s.len > 9 and (s[s.len - 9] == '-' or s[s.len - 9] == '@') and allDigits(s[s.len - 8 ..])) return s[0 .. s.len - 9];
    if (s.len > 5 and s[s.len - 5] == '-' and allDigits(s[s.len - 4 ..])) return s[0 .. s.len - 5];
    return s;
}

fn isDatedDash(s: []const u8) bool {
    // -YYYY-MM-DD
    return s[0] == '-' and allDigits(s[1..5]) and s[5] == '-' and allDigits(s[6..8]) and s[8] == '-' and allDigits(s[9..11]);
}

fn allDigits(s: []const u8) bool {
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return s.len > 0;
}

fn makerFor(seller: Seller) ?[]const u8 {
    return switch (seller) {
        .anthropic => "Anthropic",
        .openai => "OpenAI",
        .xai => "xAI",
        .deepseek => "DeepSeek",
        .zai => "Z.ai",
        .gemini => G,
        else => null,
    };
}

fn isMaker(r: Route) bool {
    return r == .direct or r == .google_genai;
}

/// The price of `model` on `seller`, or null (unpriced). `today` is the
/// host's UTC date `YYYY-MM-DD`.
pub fn lookup(model: []const u8, seller_in: Seller, today: []const u8) ?Rates {
    const seller: Seller = if (seller_in == .ollama) .none else seller_in;
    var canonical: []const u8 = model;
    for (aliases) |al| if (std.mem.eql(u8, model, al[0])) {
        canonical = al[1];
    };
    var kb: [256]u8 = undefined;
    const key = normalise(&kb, canonical);
    var chosen: ?Row = null;
    var use_lane = false;
    switch (seller) {
        .dashscope => {
            for (dashscope_rates) |d| {
                var nb: [256]u8 = undefined;
                if (std.mem.eql(u8, normalise(&nb, d.id), key)) return d.rates;
            }
            chosen = firstMaker(key, "Qwen");
        },
        .vertex => {
            var vb: [300]u8 = undefined;
            const vkey = std.fmt.bufPrint(&vb, "vertex-{s}", .{key}) catch key;
            for (rows) |r| {
                var nb: [256]u8 = undefined;
                if (std.mem.eql(u8, normalise(&nb, r.id), vkey)) {
                    chosen = r;
                    break;
                }
            }
            if (chosen == null) for (rows) |r| if ((r.route == .vertex_maas or r.route == .vertex_native) and std.mem.eql(u8, r.id, canonical)) {
                chosen = r;
                break;
            };
            if (chosen == null) chosen = firstMaker(key, G);
        },
        .cloudflare => {
            for (rows) |r| if (r.route == .cloudflare and std.mem.eql(u8, r.id, canonical)) return applySchedule(r, r.rates, today);
            return null;
        },
        .none => {
            for (rows) |r| {
                var nb: [256]u8 = undefined;
                if (isMaker(r.route) and std.mem.eql(u8, normalise(&nb, r.id), key)) {
                    chosen = r;
                    break;
                }
            }
        },
        .moonshot, .ollama => return null,
        else => {
            chosen = firstMaker(key, makerFor(seller).?);
            use_lane = seller == .gemini;
        },
    }
    const row = chosen orelse return null;
    var base = row.rates;
    var lane = row.lane;
    for (schedule) |s| if (std.mem.eql(u8, s.id, row.id) and std.mem.order(u8, today, s.from) != .lt) {
        base.input = s.rates.input;
        base.output = s.rates.output;
        if (s.rates.cache_read) |c| base.cache_read = c;
        if (lane) |*l| {
            l.input = s.rates.input;
            l.output = s.rates.output;
            if (s.rates.cache_read) |c| l.cache_read = c;
        }
    };
    if (use_lane) if (lane) |l| {
        const ratio = if (base.input > 0) l.input / base.input else 1;
        return .{
            .input = l.input,
            .output = l.output,
            .cache_read = l.cache_read orelse base.cache_read,
            .cache_write = if (base.cache_write) |w| w * ratio else null,
        };
    };
    return base;
}

fn applySchedule(_: Row, r: Rates, _: []const u8) Rates {
    return r;
}

fn firstMaker(key: []const u8, provider: []const u8) ?Row {
    for (rows) |r| {
        var nb: [256]u8 = undefined;
        if (isMaker(r.route) and std.mem.eql(u8, r.provider, provider) and std.mem.eql(u8, normalise(&nb, r.id), key)) return r;
    }
    return null;
}

/// Model output ceilings the host registry would supply (the rows goldens pin).
pub fn outputCeiling(model: []const u8) ?u64 {
    if (std.mem.eql(u8, model, "gemini-3.8-flash")) return 65536;
    return null;
}

pub const Bill = struct { cost: f64, estimate: bool, unpriced: bool };

/// Decide one call's bill (spec 09 §1.6), the formula in its exact order.
pub fn bill(u: types.Usage, rates: ?Rates, subscription: bool) Bill {
    if (subscription) return .{ .cost = 0, .estimate = true, .unpriced = false };
    if (u.cost_ticks) |t| return .{ .cost = t / 10_000_000_000.0, .estimate = false, .unpriced = false };
    const r = rates orelse return .{ .cost = 0, .estimate = true, .unpriced = true };
    return .{ .cost = formula(u, r), .estimate = true, .unpriced = false };
}

pub fn formula(u: types.Usage, short: Rates) f64 {
    var r = short;
    if (short.long) |l| if (u.fresh_input + u.cache_read + u.cache_write > l.above) {
        r = .{ .input = l.input, .output = l.output, .cache_read = l.cache_read, .cache_write = l.cache_write };
    };
    const fresh: f64 = @floatFromInt(u.fresh_input);
    const cr: f64 = @floatFromInt(u.cache_read);
    const cw: f64 = @floatFromInt(u.cache_write);
    const out: f64 = @floatFromInt(u.output);
    const cost = fresh * r.input + cr * (r.cache_read orelse r.input) + cw * (r.cache_write orelse r.input * 1.25) + out * r.output;
    return cost / 1_000_000.0;
}

/// ceil(chars / 3.8), the estimate every pre-flight and compaction decision uses.
pub fn estimateTokens(chars: usize) u64 {
    const f: f64 = @as(f64, @floatFromInt(chars)) / 3.8;
    return @intFromFloat(@ceil(f));
}

test "worked examples of spec 09" {
    const deepseek = lookup("deepseek-chat", sellerForUrl("http://127.0.0.1:5/v1"), "2026-12-15").?;
    const a = formula(.{ .fresh_input = 1000, .cache_read = 4000, .cache_write = 600, .output = 7 }, deepseek);
    try std.testing.expectEqual(@as(f64, 0.0005574), a);
    const astra = lookup("gpt-6-astra", .ollama, "2026-12-15").?;
    try std.testing.expectEqual(@as(f64, 0.0825), formula(.{ .fresh_input = 2000, .cache_read = 10000, .cache_write = 1000, .output = 800 }, astra));
    const flash = lookup("gemini-3.8-flash", .none, "2026-12-15").?;
    try std.testing.expectEqual(@as(f64, 0.0010002000000000001), formula(.{ .fresh_input = 432, .cache_read = 2048, .output = 6 }, flash));
    try std.testing.expect(lookup("conf-model", .ollama, "2026-12-15") == null);
    try std.testing.expect(lookup("deepseek-v4-pro", .zai, "2026-12-15") == null);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("claude-haiku-4-5", normalise(&b, "claude-haiku-4-5-20251001"));
    try std.testing.expectEqualStrings("glm-5.3", normalise(&b, "ZHIPU/GLM-5.3"));
    try std.testing.expectEqualStrings("gpt-4o", normalise(&b, "gpt-4o-2024-08-06"));
    try std.testing.expectEqualStrings("qwen3.8-max", normalise(&b, "qwen3.8-max-0902"));
    try std.testing.expectEqualStrings("gemma3:1b", normalise(&b, "gemma3:1b"));
    try std.testing.expectEqual(@as(u64, 10534), estimateTokens(40028));
}

test "a prompt over the threshold is billed at the long rates, cached tokens counted" {
    const near = std.testing.expectApproxEqAbs;
    const haiku = lookup("claude-haiku-5-5", .anthropic, "2027-01-01").?;
    try near(@as(f64, 0.0105), formula(.{ .fresh_input = 100_000, .output = 1000 }, haiku), 1e-12);
    try near(@as(f64, 0.0525005), formula(.{ .fresh_input = 100_001, .output = 1000 }, haiku), 1e-12);
    try near(@as(f64, 0.0005 + 0.0045 + 0.00625 + 0.0025), formula(.{ .fresh_input = 1000, .cache_read = 90_000, .cache_write = 10_000, .output = 1000 }, haiku), 1e-12);
    const astra = lookup("gpt-6.3-astra", .openai, "2027-01-01").?;
    try near(@as(f64, 2.176 + 0.04), formula(.{ .fresh_input = 272_000, .output = 1000 }, astra), 1e-12);
    try near(@as(f64, 0.016 + 0.24 + 0.06), formula(.{ .fresh_input = 1000, .cache_read = 300_000, .output = 1000 }, astra), 1e-12);
    try std.testing.expect(lookup("gpt-5.4-mini", .openai, "2027-01-01") != null);
}
