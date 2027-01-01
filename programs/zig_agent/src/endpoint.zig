//! Which wire a base URL speaks (spec 05 §8): the provider's host picks the
//! dialect, the default path and the environment variable its key is read
//! from, so a host program switches provider by switching the URL.

const std = @import("std");
const dialects = @import("dialects.zig");
const Dialect = dialects.Dialect;
const Allocator = std.mem.Allocator;

const Provider = struct {
    host: []const u8,
    dialect: Dialect,
    /// Used when the URL carries no path of its own.
    path: []const u8,
    key_env: []const u8,
    name: []const u8,
};

const providers = [_]Provider{
    .{ .host = "api.anthropic.com", .dialect = .messages, .path = "", .key_env = "ANTHROPIC_API_KEY", .name = "anthropic" },
    .{ .host = "api.openai.com", .dialect = .responses, .path = "/v1", .key_env = "OPENAI_API_KEY", .name = "openai" },
    .{ .host = "generativelanguage.googleapis.com", .dialect = .interactions, .path = "/v1beta", .key_env = "GEMINI_API_KEY", .name = "gemini" },
    .{ .host = "api.quantumencoding.ai", .dialect = .quantum, .path = "", .key_env = "QUANTUM_API_KEY", .name = "qai" },
    .{ .host = "api.x.ai", .dialect = .responses, .path = "/v1", .key_env = "XAI_API_KEY", .name = "xai" },
    .{ .host = "api.grok.com", .dialect = .responses, .path = "/v1", .key_env = "XAI_API_KEY", .name = "xai" },
    .{ .host = "api.deepseek.com", .dialect = .openai_chat, .path = "", .key_env = "DEEPSEEK_API_KEY", .name = "deepseek" },
    .{ .host = "api.z.ai", .dialect = .openai_chat, .path = "/api/paas/v4", .key_env = "ZAI_API_KEY", .name = "zai" },
    .{ .host = "api.moonshot.ai", .dialect = .openai_chat, .path = "/v1", .key_env = "MOONSHOT_API_KEY", .name = "moonshot" },
    .{ .host = "dashscope.aliyuncs.com", .dialect = .openai_chat, .path = "/compatible-mode/v1", .key_env = "DASHSCOPE_API_KEY", .name = "dashscope" },
    .{ .host = "dashscope-intl.aliyuncs.com", .dialect = .openai_chat, .path = "/compatible-mode/v1", .key_env = "DASHSCOPE_API_KEY", .name = "dashscope" },
    .{ .host = "ollama.com", .dialect = .openai_chat, .path = "/v1", .key_env = "OLLAMA_API_KEY", .name = "ollama" },
};

/// An endpoint path that names its wire, whatever the host.
const endings = [_]struct { path: []const u8, dialect: Dialect }{
    .{ .path = "/chat/completions", .dialect = .openai_chat },
    .{ .path = "/responses", .dialect = .responses },
    .{ .path = "/messages", .dialect = .messages },
    .{ .path = "/interactions", .dialect = .interactions },
    .{ .path = "/qai/v1/chat", .dialect = .quantum },
};

pub const Resolved = struct {
    dialect: Dialect,
    /// The base the dialect appends its endpoint path to.
    base_url: []const u8,
    /// Where this provider's key is kept; null for a host the table does not name.
    key_env: ?[]const u8,
    /// Null for a host the table does not name.
    provider: ?[]const u8,
};

/// The variable an endpoint's key is read from when the host names none. An
/// unknown host is sent a key only on the wires whose tools share one variable
/// by convention; the others need it named.
pub fn keyVar(r: Resolved) ?[]const u8 {
    return r.key_env orelse switch (r.dialect) {
        .openai_chat => "OPENAI_API_KEY",
        .quantum => "QUANTUM_API_KEY",
        .generate_content => "GEMINI_API_KEY",
        .messages, .responses, .interactions => null,
    };
}

pub const Error = error{ BadUrl, OutOfMemory };

const Split = struct { origin: []const u8, host: []const u8, path: []const u8, https: bool };

fn split(url: []const u8) ?Split {
    const https = std.ascii.startsWithIgnoreCase(url, "https://");
    const start: usize = if (https) 8 else if (std.ascii.startsWithIgnoreCase(url, "http://")) 7 else return null;
    const rest = url[start..];
    const end = std.mem.indexOfAny(u8, rest, "/?#\\") orelse rest.len;
    const authority = rest[0..end];
    // `https://api.openai.com@elsewhere/` goes to `elsewhere`; no endpoint needs it.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return null;
    // A query or fragment would swallow the endpoint path.
    if (std.mem.indexOfAny(u8, rest[end..], "?#\\") != null) return null;
    const host = if (authority.len > 0 and authority[0] == '[')
        authority[0 .. (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1]
    else
        authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse authority.len];
    if (host.len == 0) return null;
    return .{ .origin = url[0 .. start + end], .host = host, .path = std.mem.trimEnd(u8, rest[end..], "/"), .https = https };
}

/// Resolve `url`. `explicit` overrides the wire the URL names.
pub fn resolve(arena: Allocator, url: []const u8, explicit: ?Dialect) Error!Resolved {
    const s = split(std.mem.trim(u8, url, " \t\r\n")) orelse return error.BadUrl;
    var known: ?Provider = null;
    // A provider is only itself over TLS.
    if (s.https) for (providers) |p| if (std.ascii.eqlIgnoreCase(s.host, p.host)) {
        known = p;
    };
    var path = s.path;
    var named: ?Dialect = null;
    for (endings) |e| if (std.mem.endsWith(u8, path, e.path)) {
        named = e.dialect;
        path = path[0 .. path.len - e.path.len];
        break;
    };
    if (named == null and std.mem.endsWith(u8, path, "/anthropic")) named = .messages;
    const dialect = explicit orelse named orelse if (known) |k| k.dialect else .openai_chat;
    if (path.len == 0 and named == null) if (known) |k| {
        path = k.path;
    };
    return .{
        .dialect = dialect,
        .base_url = try std.mem.concat(arena, u8, &.{ s.origin, path }),
        .key_env = if (known) |k| k.key_env else null,
        .provider = if (known) |k| k.name else null,
    };
}

/// Who produced a signed block: signatures and encrypted reasoning are replayed
/// only to the wire and host that issued them.
pub fn origin(arena: Allocator, dialect: Dialect, url: []const u8) ![]const u8 {
    const host = if (split(url)) |s| s.host else url;
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ @tagName(dialect), try std.ascii.allocLowerString(arena, host) });
}

/// Anthropic's own API, which takes fields that compatible servers may refuse.
pub fn isAnthropic(url: []const u8) bool {
    const s = split(url) orelse return false;
    return s.https and std.ascii.eqlIgnoreCase(s.host, "api.anthropic.com");
}

fn expect(url: []const u8, explicit: ?Dialect, dialect: Dialect, base: []const u8, key_env: ?[]const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try resolve(a.allocator(), url, explicit);
    try std.testing.expectEqual(dialect, r.dialect);
    try std.testing.expectEqualStrings(base, r.base_url);
    if (key_env) |k| try std.testing.expectEqualStrings(k, r.key_env.?) else try std.testing.expect(r.key_env == null);
}

// The endpoint URLs are the vendors' own (the curl examples of their API docs).
test "the base URL names the wire" {
    try expect("https://api.anthropic.com", null, .messages, "https://api.anthropic.com", "ANTHROPIC_API_KEY");
    try expect("https://api.anthropic.com/v1/messages", null, .messages, "https://api.anthropic.com/v1", "ANTHROPIC_API_KEY");
    try expect("https://api.openai.com/", null, .responses, "https://api.openai.com/v1", "OPENAI_API_KEY");
    try expect("https://api.openai.com/v1/chat/completions", null, .openai_chat, "https://api.openai.com/v1", "OPENAI_API_KEY");
    try expect("https://generativelanguage.googleapis.com", null, .interactions, "https://generativelanguage.googleapis.com/v1beta", "GEMINI_API_KEY");
    try expect("https://generativelanguage.googleapis.com/v1beta", .generate_content, .generate_content, "https://generativelanguage.googleapis.com/v1beta", "GEMINI_API_KEY");
    try expect("https://api.quantumencoding.ai", null, .quantum, "https://api.quantumencoding.ai", "QUANTUM_API_KEY");
    try expect("https://api.deepseek.com", null, .openai_chat, "https://api.deepseek.com", "DEEPSEEK_API_KEY");
    try expect("https://api.deepseek.com/anthropic", null, .messages, "https://api.deepseek.com/anthropic", "DEEPSEEK_API_KEY");
    try expect("http://127.0.0.1:11434/v1", null, .openai_chat, "http://127.0.0.1:11434/v1", null);
    try expect("http://127.0.0.1:8000/v1/responses", null, .responses, "http://127.0.0.1:8000/v1", null);
}

test "a provider's key stays with the provider" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", keyVar(try resolve(ar, "https://api.anthropic.com", null)).?);
    try std.testing.expectEqualStrings("DEEPSEEK_API_KEY", keyVar(try resolve(ar, "https://api.deepseek.com/anthropic", null)).?);
    for ([_][]const u8{ "https://example.net/v1/messages", "https://example.net/v1/responses", "https://example.net/v1beta/interactions" }) |u|
        try std.testing.expect(keyVar(try resolve(ar, u, null)) == null);
}

test "a look-alike host is not the provider" {
    try expect("https://api.openai.com.example.net/v1", null, .openai_chat, "https://api.openai.com.example.net/v1", null);
    try expect("http://api.anthropic.com", null, .openai_chat, "http://api.anthropic.com", null);
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    for ([_][]const u8{ "https://api.openai.com@example.net/", "https://api.openai.com\\@example.net/", "ftp://api.openai.com", "https://", "https://api.openai.com/v1?x=", "https://api.openai.com/v1#x" }) |u|
        try std.testing.expectError(error.BadUrl, resolve(a.allocator(), u, null));
    try std.testing.expect(!isAnthropic("https://api.anthropic.com.example.net"));
}
