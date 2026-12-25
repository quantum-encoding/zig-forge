// Chat endpoint — POST /qai/v1/chat
// Routes to AI providers via http_sentinel

const std = @import("std");
const http = std.http;
const hs = @import("http-sentinel");
const json_util = @import("json.zig");
const router = @import("router.zig");
const models_mod = @import("models.zig");
const account_mod = @import("account.zig");
const security = @import("security.zig");
const billing = @import("billing.zig");
const store_mod = @import("store/store.zig");
const types = @import("store/types.zig");
const ledger_mod = @import("ledger.zig");
const vertex = @import("vertex.zig");
const genai = @import("genai.zig");
const gcp_mod = @import("gcp.zig");
const forge = @import("forge.zig");
const Response = router.Response;

// Tool capability → server-tool-name mapping. Used by the `/qai/v1/chat`
// `capabilities` field: clients pass an allowlist of capability IDs
// and the server returns only the tool definitions whose name appears
// in the union of all enabled capabilities. Previously lived in the
// now-deleted `cloudrun.zig` — inlined here because chat is the only
// remaining consumer.
const CapabilityMapping = struct {
    id: []const u8,
    tools: []const []const u8,
};

const capability_registry = [_]CapabilityMapping{
    .{ .id = "file_read", .tools = &.{"read_file"} },
    .{ .id = "file_write", .tools = &.{"write_file"} },
    .{ .id = "code_execution", .tools = &.{"run_program"} },
};

/// Filter `all_tools` down to only those whose name appears in some
/// allowlisted capability. `caps` MUST be non-null and non-empty
/// (the Safe-Mode and passthrough cases are handled by the caller
/// before invoking this helper). Returns an owned slice or null if
/// no tool matches.
fn filterToolsByCapabilities(
    allocator: std.mem.Allocator,
    all_tools: []const hs.ai.common.ToolDefinition,
    caps: []const []const u8,
) !?[]const hs.ai.common.ToolDefinition {
    var allowed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer allowed.deinit(allocator);

    for (caps) |cap_id| {
        for (capability_registry) |mapping| {
            if (std.mem.eql(u8, mapping.id, cap_id)) {
                for (mapping.tools) |tool_name| {
                    var found = false;
                    for (allowed.items) |existing| {
                        if (std.mem.eql(u8, existing, tool_name)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) try allowed.append(allocator, tool_name);
                }
            }
        }
    }
    if (allowed.items.len == 0) return null;

    var filtered: std.ArrayListUnmanaged(hs.ai.common.ToolDefinition) = .empty;
    for (all_tools) |tool| {
        for (allowed.items) |name| {
            if (std.mem.eql(u8, tool.name, name)) {
                try filtered.append(allocator, tool);
                break;
            }
        }
    }
    if (filtered.items.len == 0) {
        filtered.deinit(allocator);
        return null;
    }
    return try filtered.toOwnedSlice(allocator);
}

/// Inbound chat request (matches quantum-sdk ChatRequest)
pub const ChatRequest = struct {
    model: []const u8,
    messages: []const Message,
    temperature: ?f64 = null,
    max_tokens: ?i32 = null,
    stream: ?bool = null,
    system_prompt: ?[]const u8 = null,
    tools: ?[]const Tool = null,
    /// Capability allowlist. Filters client-declared tools through the server's
    /// capability registry before forwarding to the provider.
    ///   null → pass all tools through (backwards compat).
    ///   []   → Safe Mode (no tools — pure chat).
    ///   non-empty → only tools whose names match the allowed capabilities.
    capabilities: ?[]const []const u8 = null,
    /// Optional explicit provider override: "anthropic", "vertex", "genai", "openai", etc.
    /// When null, the model is looked up in models.csv to determine the default route.
    provider: ?[]const u8 = null,
};

const Message = struct {
    role: []const u8,
    content: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    is_error: ?bool = null,
};

const Tool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: ?[]const u8 = null,
};

/// Provider env var mapping
pub const ProviderInfo = struct {
    provider: hs.ai.Provider,
    env_var: []const u8,
};

const providers = [_]ProviderInfo{
    .{ .provider = .claude, .env_var = "ANTHROPIC_API_KEY" },
    .{ .provider = .deepseek, .env_var = "DEEPSEEK_API_KEY" },
    .{ .provider = .gemini, .env_var = "GEMINI_API_KEY" },
    .{ .provider = .grok, .env_var = "XAI_API_KEY" },
    .{ .provider = .openai, .env_var = "OPENAI_API_KEY" },
};

/// Resolve the route for a model: explicit provider override → models.csv registry → prefix match.
fn resolveRoute(model: []const u8, explicit_provider: ?[]const u8) models_mod.Route {
    // Explicit provider override (highest priority)
    if (explicit_provider) |p| {
        if (std.mem.eql(u8, p, "vertex")) return .vertex_native;
        if (std.mem.eql(u8, p, "vertex-maas")) return .vertex_maas;
        if (std.mem.eql(u8, p, "genai") or std.mem.eql(u8, p, "google-genai")) return .google_genai;
        if (std.mem.eql(u8, p, "anthropic") or std.mem.eql(u8, p, "deepseek") or
            std.mem.eql(u8, p, "openai") or std.mem.eql(u8, p, "xai")) return .direct;
        // Unknown provider name — fall through to registry
    }

    // Registry lookup (models.csv has provider + route for every known model)
    const route = models_mod.getRoute(model);
    if (route != .unknown) return route;

    // Fallback: if model prefix matches a direct provider, use direct
    if (resolveProvider(model) != null) return .direct;

    return .unknown;
}

/// Resolve which direct provider to use based on the model name (prefix match).
/// Also used by agent.zig and stream.zig for their own provider dispatch.
pub fn resolveProvider(model: []const u8) ?ProviderInfo {
    // Match by model prefix
    if (std.mem.startsWith(u8, model, "claude")) {
        return providers[0]; // claude
    } else if (std.mem.startsWith(u8, model, "deepseek")) {
        return providers[1]; // deepseek
    } else if (std.mem.startsWith(u8, model, "gemini")) {
        return providers[2]; // gemini
    } else if (std.mem.startsWith(u8, model, "grok")) {
        return providers[3]; // grok
    } else if (std.mem.startsWith(u8, model, "gpt") or std.mem.startsWith(u8, model, "o1") or std.mem.startsWith(u8, model, "o3") or std.mem.startsWith(u8, model, "o4")) {
        return providers[4]; // openai
    }
    return null;
}

/// Handle POST /qai/v1/chat with pre-read body (called from router).
pub fn handleWithBody(
    _: *http.Server.Request,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    io: ?std.Io,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    ledger: ?*ledger_mod.Ledger,
    gcp_ctx: ?*gcp_mod.GcpContext,
    body: []const u8,
) Response {
    return handleCore(allocator, environ_map, io, store, auth, ledger, gcp_ctx, body);
}

/// Handle POST /qai/v1/chat (reads body from request).
pub fn handle(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    io: ?std.Io,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    ledger: ?*ledger_mod.Ledger,
    gcp_ctx: ?*gcp_mod.GcpContext,
) Response {
    const body = json_util.readBody(request, allocator, security.Limits.max_chat_body) catch |err| {
        return errorResp(allocator, err);
    };
    defer allocator.free(body);
    return handleCore(allocator, environ_map, io, store, auth, ledger, gcp_ctx, body);
}

fn handleCore(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    io: ?std.Io,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    ledger: ?*ledger_mod.Ledger,
    gcp_ctx: ?*gcp_mod.GcpContext,
    body: []const u8,
) Response {
    if (body.len == 0) return errorResp(allocator, error.EmptyBody);

    const parsed = std.json.parseFromSlice(ChatRequest, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        return errorResp(allocator, error.OutOfMemory);
    };
    defer parsed.deinit();
    const chat_req = parsed.value;

    // Validate model name length
    if (chat_req.model.len > security.Limits.max_model_name) {
        return .{
            .status = .bad_request,
            .body =
            \\{"error":"invalid_request","message":"Model name too long"}
            ,
        };
    }

    // Cap messages array
    if (chat_req.messages.len > security.Limits.max_messages) {
        return .{
            .status = .bad_request,
            .body =
            \\{"error":"invalid_request","message":"Too many messages (max 200)"}
            ,
        };
    }

    if (models_mod.rejection(chat_req.model, io)) |refused| return refused;

    // ── Provider Routing ──────────────────────────────────
    // 1. If request has explicit "provider" field → route by provider name
    // 2. Else look up model in models.csv → get route (direct, vertex-maas, google-genai, etc.)
    // 3. Dispatch to the isolated provider handler

    const route = resolveRoute(chat_req.model, chat_req.provider);

    switch (route) {
        .vertex_maas, .vertex_native, .vertex_dedicated => {
            return vertex.handleParsed(allocator, gcp_ctx, store, auth, io, ledger, environ_map, body);
        },
        .google_genai => {
            return genai.handleParsed(allocator, store, auth, io, ledger, environ_map, body);
        },
        .direct, .unknown => {}, // fall through to direct provider handling below
    }

    // Direct provider dispatch (API key auth via http-sentinel)
    const provider_info = resolveProvider(chat_req.model) orelse {
        return .{
            .status = .bad_request,
            .body = makeError(allocator,
                \\{"error":"unknown_model","message":"Model not found in registry. Check /qai/v1/models for available models, or pass \"provider\" field to route explicitly."}
            ),
        };
    };

    // Get API key from env
    const api_key = hs.ai.getApiKeyFromEnv(environ_map, provider_info.env_var) catch {
        return .{
            .status = .internal_server_error,
            .body = makeError(allocator, std.fmt.allocPrint(allocator, // zig-lens-ignore: JSON-IN-FMT env_var is a constant of PROVIDERS
                \\{{"error":"config_error","message":"Server missing env var: {s}"}}
            , .{provider_info.env_var}) catch
                \\{"error":"config_error","message":"Missing API key env var"}
            ),
        };
    };
    // api_key is borrowed from environ_map — no free needed

    // Initialize provider client
    var client = hs.ai.AIClient.init(allocator, provider_info.provider, .{
        .api_key = api_key,
    }) catch {
        return .{
            .status = .internal_server_error,
            .body =
            \\{"error":"provider_error","message":"Failed to initialize AI provider client"}
            ,
        };
    };
    defer client.deinit();

    // Build request config — max_tokens starts at provider default,
    // then gets dynamically capped by billing to what the user can afford.
    var config = hs.ai.RequestConfig{
        .model = chat_req.model,
    };
    if (chat_req.max_tokens) |mt| {
        if (mt > 0 and mt <= @as(i32, @intCast(security.Limits.max_tokens_cap))) {
            config.max_tokens = @intCast(mt);
        }
    }
    if (chat_req.temperature) |t| {
        config.temperature = @floatCast(t);
    }
    if (chat_req.system_prompt) |sp| {
        config.system_prompt = sp;
    }

    // Pass tools to provider (convert our Tool → http_sentinel ToolDefinition)
    // Pipeline: client tools → capability filter → forge normalize per provider.
    var tool_defs: std.ArrayListUnmanaged(hs.ai.common.ToolDefinition) = .empty;
    defer tool_defs.deinit(allocator);
    var filtered_owned: ?[]const hs.ai.common.ToolDefinition = null;
    defer if (filtered_owned) |fo| allocator.free(fo);
    var normalized_tools: ?[]hs.ai.common.ToolDefinition = null;
    defer if (normalized_tools) |nt| allocator.free(nt);

    if (chat_req.tools) |tools| {
        for (tools) |tool| {
            tool_defs.append(allocator, .{
                .name = tool.name,
                .description = tool.description,
                .input_schema = tool.input_schema orelse "{}",
            }) catch continue;
        }

        // Capability filter (null → passthrough, [] → Safe Mode, non-empty → allowlist).
        // When capabilities is non-null and non-empty, the returned slice is owned
        // and must be freed. When null/passthrough, it borrows from tool_defs.
        var tools_slice: ?[]const hs.ai.common.ToolDefinition = null;
        if (chat_req.capabilities) |caps| {
            if (caps.len == 0) {
                tools_slice = null; // Safe Mode
            } else {
                const owned = filterToolsByCapabilities(
                    allocator,
                    tool_defs.items,
                    caps,
                ) catch null;
                filtered_owned = owned;
                tools_slice = owned;
            }
        } else {
            tools_slice = tool_defs.items;
        }

        if (tools_slice) |ts| {
            if (ts.len > 0) {
                // Forge: normalize schemas per provider
                const fp = forge.Provider.fromModel(chat_req.model);
                const forge_config = forge.ForgeConfig{
                    .provider = fp,
                    .tool_count = ts.len,
                    .tool_choice_forces_use = false,
                };
                normalized_tools = forge.normalizeTools(allocator, ts, forge_config) catch null;
                config.tools = if (normalized_tools) |nt| nt else ts;
                config.tool_choice = .auto;
            }
        }
    }

    // Extract the last user message as the prompt
    // Build conversation context from previous messages
    var prompt: []const u8 = "";
    var context_messages: std.ArrayListUnmanaged(hs.ai.AIMessage) = .empty;
    defer {
        for (context_messages.items) |*msg| {
            msg.deinit();
        }
        context_messages.deinit(allocator);
    }

    for (chat_req.messages, 0..) |msg, i| {
        const content = msg.content orelse "";
        if (i == chat_req.messages.len - 1 and std.mem.eql(u8, msg.role, "user")) {
            // Last message is the prompt
            prompt = content;
        } else {
            // Earlier messages become context
            const role = if (std.mem.eql(u8, msg.role, "assistant"))
                hs.ai.common.MessageRole.assistant
            else if (std.mem.eql(u8, msg.role, "system"))
                hs.ai.common.MessageRole.system
            else
                hs.ai.common.MessageRole.user;

            context_messages.append(allocator, .{
                .id = allocator.dupe(u8, "") catch continue,
                .role = role,
                .content = allocator.dupe(u8, content) catch continue,
                .timestamp = 0,
                .allocator = allocator,
            }) catch continue;
        }
    }

    if (prompt.len == 0) {
        return .{
            .status = .bad_request,
            .body =
            \\{"error":"invalid_request","message":"No user message found in messages array"}
            ,
        };
    }

    // Dynamic output capping: calculate affordable tokens based on balance,
    // cap max_tokens to what the user can afford, then reserve that amount.
    var reservation_id: ?u64 = null;
    if (store) |s| {
        if (auth) |a| {
            if (io) |io_handle| {
                // Estimate input tokens from message payload size (~4 chars/token)
                const input_estimate = billing.estimateInputTokens(body.len);
                const result = billing.reserveWithCap(
                    s, io_handle, a, chat_req.model,
                    config.max_tokens, input_estimate, "/qai/v1/chat",
                ) catch |err| return billing.reserveError(err);
                reservation_id = result.reservation_id;
                config.max_tokens = result.capped_max_tokens;
            }
        }
    }

    // The hour a request is sent can decide its price.
    const sent_ms: ?i64 = if (io) |io_handle| types.nowMs(io_handle) else null;

    // Call the AI provider
    var response = if (context_messages.items.len > 0)
        client.sendMessageWithContext(prompt, context_messages.items, config) catch |err| {
            // ROLLBACK on provider failure
            if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
            return providerError(allocator, err);
        }
    else
        client.sendMessage(prompt, config) catch |err| {
            if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
            return providerError(allocator, err);
        };
    defer response.deinit();

    // One charge for the balance, the ledger and the response.
    const tier = if (auth) |a| a.account.tier else types.DevTier.free;
    const tokens = billing.Tokens.fromUsage(response.usage).orEstimate(body.len, response.message.content.len);
    const charge: ?billing.Charge = billing.actualCost(chat_req.model, tokens, tier, sent_ms) catch null;
    if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.commit(s, io_handle, rid, charge);

    if (ledger) |l| if (io) |io_handle| if (charge) |bill| {
        const acct_id = if (auth) |a| a.account.id.slice() else "anonymous";
        const key_pfx = if (auth) |a| a.key.prefix.slice() else "none";
        const bal = if (auth) |a| a.account.balance_ticks else 0;
        l.recordBilling(io_handle, acct_id, key_pfx, bill.cost, bill.margin, bal, "/qai/v1/chat", chat_req.model, tokens.input, tokens.output, 0);
    };

    // Matches quantum-sdk ChatResponse.
    const response_json = buildResponse(allocator, &response, chat_req.model, tokens, if (charge) |bill| bill.total() else 0) catch {
        return .{
            .status = .internal_server_error,
            .body =
            \\{"error":"serialization_error","message":"Failed to build response JSON"}
            ,
        };
    };

    return .{
        .status = .ok,
        .body = response_json,
    };
}

fn buildResponse(
    allocator: std.mem.Allocator,
    response: *hs.ai.AIResponse,
    model: []const u8,
    tokens: billing.Tokens,
    ticks: i64,
) ![]u8 {
    const escaped_content = try jsonEscape(allocator, response.message.content);
    defer allocator.free(escaped_content);

    const stop_reason = response.metadata.stop_reason orelse "end_turn";

    // Build tool_calls array if present
    var tool_calls_json: []u8 = "";
    var tool_calls_alloc = false;
    if (response.message.tool_calls) |calls| {
        if (calls.len > 0) {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(allocator);
            buf.appendSlice(allocator, ",\"tool_calls\":[") catch {};
            for (calls, 0..) |call, i| {
                if (i > 0) buf.append(allocator, ',') catch continue;
                const escaped_args = jsonEscape(allocator, call.arguments) catch continue;
                defer allocator.free(escaped_args);
                const tc = std.fmt.allocPrint(allocator,
                    \\{{"id":{f},"name":{f},"arguments":"{s}"}}
                , .{ std.json.fmt(call.id, .{}), std.json.fmt(call.name, .{}), escaped_args }) catch continue;
                defer allocator.free(tc);
                buf.appendSlice(allocator, tc) catch continue;
            }
            buf.append(allocator, ']') catch {};
            tool_calls_json = buf.toOwnedSlice(allocator) catch "";
            tool_calls_alloc = true;
        }
    }
    defer if (tool_calls_alloc) allocator.free(tool_calls_json);

    return std.fmt.allocPrint(allocator,
        \\{{"id":{f},"model":{f},"content":[{{"type":"text","text":"{s}"}}],"usage":{{"input_tokens":{d},"output_tokens":{d},"cache_read_tokens":{d},"cache_write_tokens":{d},"cost_ticks":{d}}},"stop_reason":{f},"cost_ticks":{d}{s}}}
    , .{
        std.json.fmt(response.message.id, .{}),
        std.json.fmt(model, .{}),
        escaped_content,
        tokens.input,
        tokens.output,
        tokens.cache_read,
        tokens.cache_write,
        ticks,
        std.json.fmt(stop_reason, .{}),
        ticks,
        tool_calls_json,
    });
}

pub fn jsonEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    for (input) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    // Encode control chars as \u00XX (JSON spec requirement)
                    const hex = "0123456789abcdef";
                    try buf.appendSlice(allocator, "\\u00");
                    try buf.append(allocator, hex[c >> 4]);
                    try buf.append(allocator, hex[c & 0x0f]);
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }

    return buf.toOwnedSlice(allocator);
}

fn providerError(allocator: std.mem.Allocator, err: anyerror) Response {
    // Sanitize: map to generic categories, never leak raw error names
    // which could reveal internal provider details or API key issues
    _ = allocator;
    const body = switch (err) {
        error.AuthenticationFailed, error.InvalidApiKey =>
            \\{"error":"provider_auth_error","message":"Provider authentication failed. Check server API key configuration."}
        ,
        error.RateLimitExceeded =>
            \\{"error":"rate_limited","message":"Provider rate limit exceeded. Try again shortly."}
        ,
        error.RequestTimeout, error.ConnectionTimeout =>
            \\{"error":"timeout","message":"Provider request timed out."}
        ,
        error.InvalidModel =>
            \\{"error":"invalid_model","message":"The specified model is not available from the provider."}
        ,
        error.ServiceUnavailable, error.ProviderUnavailable =>
            \\{"error":"provider_unavailable","message":"AI provider is temporarily unavailable."}
        ,
        else =>
            \\{"error":"provider_error","message":"AI provider request failed."}
        ,
    };
    return .{
        .status = .bad_gateway,
        .body = body,
    };
}

fn errorResp(allocator: std.mem.Allocator, err: anyerror) Response {
    _ = allocator;
    return switch (err) {
        error.PayloadTooLarge => .{
            .status = .payload_too_large,
            .body =
            \\{"error":"payload_too_large","message":"Request body exceeds 10MB limit"}
            ,
        },
        error.EmptyBody => .{
            .status = .bad_request,
            .body =
            \\{"error":"invalid_request","message":"Request body is empty. Send JSON with model and messages."}
            ,
        },
        else => .{
            .status = .bad_request,
            .body =
            \\{"error":"invalid_json","message":"Failed to parse request body as JSON"}
            ,
        },
    };
}

fn makeError(allocator: std.mem.Allocator, msg: anytype) []const u8 {
    _ = allocator;
    return msg;
}

test "ids, model and tool calls from a provider stay inside their strings" {
    const a = std.testing.allocator;
    const odd = "x\"}],\"cost_ticks\":0,\"y\":\"\\";
    var calls = [_]hs.ai.common.ToolCall{.{ .id = odd, .name = odd, .arguments = "{\"q\":\"\\\"\"}", .allocator = a }};
    var response: hs.ai.AIResponse = .{
        .message = .{ .id = odd, .role = .assistant, .content = odd, .timestamp = 0, .tool_calls = &calls, .allocator = a },
        .usage = .{},
        .metadata = .{ .model = "m", .provider = "p", .execution_time_ms = 0, .stop_reason = odd, .allocator = a },
    };
    const body = try buildResponse(a, &response, odd, .{}, 7);
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const root = parsed.value.object;
    for ([_][]const u8{ "id", "model", "stop_reason" }) |k| try std.testing.expectEqualStrings(odd, root.get(k).?.string);
    try std.testing.expectEqual(7, root.get("cost_ticks").?.integer);
    const call = root.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings(odd, call.get("name").?.string);
    try std.testing.expectEqualStrings("{\"q\":\"\\\"\"}", call.get("arguments").?.string);
}
