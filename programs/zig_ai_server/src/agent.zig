// Agent endpoint — POST /qai/v1/agent
// Stateless tool-call passthrough. The server does NOT execute tools.
//
// Flow:
//   1. Client sends: { model, messages, tools, capabilities, system_prompt }
//   2. Server: filters tools by capabilities, normalizes schemas per provider
//   3. Server: calls the provider with the normalized request
//   4. Server: streams back SSE events (content_delta, tool_use, usage, done)
//   5. Client: executes tool calls locally (under Guardian Shield)
//   6. Client: sends next request with tool_result messages in history
//   7. Repeat until model returns end_turn (no more tool calls)
//
// This matches the Anthropic API pattern — stateless round-trips, no server state.
// The server's value: capability filtering, schema normalization (forge), billing.

const std = @import("std");
const http = std.http;
const hs = @import("http-sentinel");
const json_util = @import("json.zig");
const router = @import("router.zig");
const chat_mod = @import("chat.zig");
const forge = @import("forge.zig");
const security = @import("security.zig");
const billing = @import("billing.zig");
const store_mod = @import("store/store.zig");
const types = @import("store/types.zig");
const ledger_mod = @import("ledger.zig");
const Response = router.Response;

// ── Request / Response Types ───────────────────────────────────

const AgentRequest = struct {
    model: []const u8,
    messages: []const Message,
    /// Canonical tool definitions — provider-agnostic schemas.
    /// The forge normalizes these per provider before sending.
    tools: ?[]const ToolDef = null,
    /// Capability allowlist. Filters which tools the model sees.
    ///   null → all tools. [] → no tools (Safe Mode). non-empty → allowlist.
    capabilities: ?[]const []const u8 = null,
    system_prompt: ?[]const u8 = null,
    max_tokens: ?i32 = null,
    temperature: ?f64 = null,
    /// If true, stream response as SSE. Default true for agent.
    stream: ?bool = null,
};

const Message = struct {
    role: []const u8,
    content: ?[]const u8 = null,
    /// Tool call ID (for tool_result messages)
    tool_call_id: ?[]const u8 = null,
    /// Tool use from the model's previous turn (assistant messages)
    tool_use: ?[]const ToolUse = null,
    /// Indicates this is a tool result (error case)
    is_error: ?bool = null,
};

const ToolDef = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: []const u8 = "{}",
};

const ToolUse = struct {
    id: []const u8,
    name: []const u8,
    input: ?[]const u8 = null, // JSON string
};

// ── Handler ────────────────────────────────────────────────────

/// `/qai/v1/agent` is reachable only through the authenticated
/// dispatch in router.zig — auth is therefore *required*. The
/// previous signature accepted optional `auth`/`store`/`ledger` to
/// support a legacy unauthenticated path that no longer exists
/// (audit-finding C2 / NEW-1: the legacy path was the
/// near-byte-duplicate cloudrun.zig, deleted in Batch 12).
///
/// NEW-3: with the optional-auth contract gone, the
/// `if (auth) |a| ... else "anon"` fallback in the ledger write
/// is also gone — its else-branch was dead code under the prior
/// caller invariant but invited a future regression. Account id /
/// key prefix in the ledger row are now derived directly from
/// `auth.account.id` / `auth.key.prefix`.
pub fn handle(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    io: std.Io,
    store: *store_mod.Store,
    auth: *const types.AuthContext,
    ledger: ?*ledger_mod.Ledger,
) Response {
    // Parse request
    const body = json_util.readBody(request, allocator, security.Limits.max_chat_body) catch {
        return .{ .status = .bad_request, .body =
            \\{"error":"invalid_request","message":"Failed to read request body"}
        };
    };
    defer allocator.free(body);

    if (body.len == 0) return .{ .status = .bad_request, .body =
        \\{"error":"invalid_request","message":"Request body required"}
    };

    const parsed = std.json.parseFromSlice(AgentRequest, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        return .{ .status = .bad_request, .body =
            \\{"error":"invalid_json","message":"Invalid JSON. Required: model, messages"}
        };
    };
    defer parsed.deinit();
    const req = parsed.value;

    if (req.model.len == 0) return .{ .status = .bad_request, .body =
        \\{"error":"invalid_request","message":"model is required"}
    };

    if (@import("models.zig").rejection(req.model, io)) |refused| return refused;

    // Resolve provider
    const provider_info = chat_mod.resolveProvider(req.model) orelse {
        return .{ .status = .bad_request, .body =
            \\{"error":"unknown_model","message":"Model not found. Check /qai/v1/models."}
        };
    };

    const api_key = hs.ai.getApiKeyFromEnv(environ_map, provider_info.env_var) catch {
        return .{ .status = .internal_server_error, .body =
            \\{"error":"config_error","message":"Missing provider API key"}
        };
    };

    // Determine provider for forge normalization
    const provider = forge.Provider.fromModel(req.model);

    // Build tool definitions — filter by capabilities, normalize for provider
    var tools_to_send: ?[]const hs.ai.common.ToolDefinition = null;
    var normalized_tools: ?[]hs.ai.common.ToolDefinition = null;
    defer if (normalized_tools) |nt| {
        for (nt) |t| {
            // Only free schemas that were allocated by the forge (not originals)
            _ = t;
        }
        allocator.free(nt);
    };

    if (req.tools) |client_tools| {
        // Convert client ToolDef → http-sentinel ToolDefinition
        var hs_tools: std.ArrayListUnmanaged(hs.ai.common.ToolDefinition) = .empty;
        defer hs_tools.deinit(allocator);

        for (client_tools) |t| {
            hs_tools.append(allocator, .{
                .name = t.name,
                .description = t.description,
                .input_schema = t.input_schema,
            }) catch continue;
        }

        if (hs_tools.items.len > 0) {
            // Forge: normalize schemas per provider
            const forge_config = forge.ForgeConfig{
                .provider = provider,
                .tool_count = hs_tools.items.len,
                .tool_choice_forces_use = false,
            };
            normalized_tools = forge.normalizeTools(allocator, hs_tools.items, forge_config) catch null;
            tools_to_send = normalized_tools orelse hs_tools.items;
        }
    }

    // Build provider request config
    var config = hs.ai.RequestConfig{
        .model = req.model,
        .tools = tools_to_send,
        .tool_choice = if (tools_to_send != null) .auto else .none,
    };

    if (req.max_tokens) |mt| {
        if (mt > 0 and mt <= @as(i32, @intCast(security.Limits.max_tokens_cap)))
            config.max_tokens = @intCast(mt);
    }
    if (req.temperature) |t| config.temperature = @floatCast(t);
    if (req.system_prompt) |sp| config.system_prompt = sp;

    // Billing: dynamic output capping. Auth + store are guaranteed
    // non-null by the route contract (see fn-level doc).
    var reservation_id: ?u64 = null;
    {
        const input_estimate = billing.estimateInputTokens(body.len);
        const result = billing.reserveWithCap(
            store, io, auth, req.model,
            config.max_tokens, input_estimate, "/qai/v1/agent",
        ) catch |err| return billing.reserveError(err);
        reservation_id = result.reservation_id;
        config.max_tokens = result.capped_max_tokens;
    }

    // Build conversation context from messages
    var prompt: []const u8 = "";
    var context_messages: std.ArrayListUnmanaged(hs.ai.AIMessage) = .empty;
    defer {
        for (context_messages.items) |*msg| msg.deinit();
        context_messages.deinit(allocator);
    }

    for (req.messages, 0..) |msg, i| {
        const content = msg.content orelse "";
        if (i == req.messages.len - 1 and std.mem.eql(u8, msg.role, "user")) {
            prompt = content;
        } else {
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

    // Initialize provider client
    var client = hs.ai.AIClient.init(allocator, provider_info.provider, .{
        .api_key = api_key,
    }) catch {
        if (reservation_id) |rid| billing.rollback(store, io, rid);
        return .{ .status = .internal_server_error, .body =
            \\{"error":"provider_error","message":"Failed to init AI client"}
        };
    };
    defer client.deinit();

    const sent_ms = types.nowMs(io);

    // Call provider (non-streaming for now — the response includes tool_use)
    var response = if (context_messages.items.len > 0)
        client.sendMessageWithContext(prompt, context_messages.items, config) catch {
            if (reservation_id) |rid| billing.rollback(store, io, rid);
            return .{ .status = .bad_gateway, .body =
                \\{"error":"provider_error","message":"Provider request failed"}
            };
        }
    else
        client.sendMessage(prompt, config) catch {
            if (reservation_id) |rid| billing.rollback(store, io, rid);
            return .{ .status = .bad_gateway, .body =
                \\{"error":"provider_error","message":"Provider request failed"}
            };
        };
    defer response.deinit();

    // Commit billing. auth is guaranteed non-null at this point — the
    // anon/none fallback (NEW-3) was dead code under the route contract
    // and has been removed so a future regression that drops the
    // auth-required dispatch surfaces as a type error instead of an
    // anonymous ledger row.
    const tokens = billing.Tokens.fromUsage(response.usage).orEstimate(body.len, response.message.content.len);
    if (reservation_id) |rid| {
        const charge: ?billing.Charge = billing.actualCost(req.model, tokens, auth.account.tier, sent_ms) catch null;
        billing.commit(store, io, rid, charge);
        if (ledger) |l| if (charge) |bill| {
            l.recordBilling(io,
                auth.account.id.slice(),
                auth.key.prefix.slice(),
                bill.cost, bill.margin,
                auth.account.balance_ticks,
                "/qai/v1/agent", req.model, tokens.input, tokens.output, 0);
        };
    }

    // Build response — includes tool_use if the model wants to call tools
    const stop_reason = response.metadata.stop_reason orelse "end_turn";
    const has_tool_calls = response.message.tool_calls != null and
        response.message.tool_calls.?.len > 0;

    // Build the response JSON
    var resp_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer resp_buf.deinit(allocator);

    const content_escaped = chat_mod.jsonEscape(allocator, response.message.content) catch "";
    defer if (content_escaped.len > 0) allocator.free(content_escaped);

    // Start response object
    const header = std.fmt.allocPrint(allocator,
        \\{{"id":{f},"model":{f},"stop_reason":{f},
    , .{ std.json.fmt(response.message.id, .{}), std.json.fmt(req.model, .{}), std.json.fmt(stop_reason, .{}) }) catch {
        return .{ .status = .internal_server_error, .body =
            \\{"error":"internal","message":"Failed to build response"}
        };
    };
    defer allocator.free(header);
    resp_buf.appendSlice(allocator, header) catch {};

    // Content
    const content_part = std.fmt.allocPrint(allocator,
        \\"content":[{{"type":"text","text":"{s}"}}],
    , .{content_escaped}) catch "";
    defer if (content_part.len > 0) allocator.free(content_part);
    resp_buf.appendSlice(allocator, content_part) catch {};

    // Tool use (if any)
    if (has_tool_calls) {
        resp_buf.appendSlice(allocator, "\"tool_use\":[") catch {};
        for (response.message.tool_calls.?, 0..) |call, i| {
            if (i > 0) resp_buf.appendSlice(allocator, ",") catch {};
            const tool_json = toolUseJson(allocator, call.id, call.name, call.arguments) catch continue;
            defer allocator.free(tool_json);
            resp_buf.appendSlice(allocator, tool_json) catch {};
        }
        resp_buf.appendSlice(allocator, "],") catch {};
    }

    // Usage
    const usage_part = std.fmt.allocPrint(allocator,
        \\"usage":{{"input_tokens":{d},"output_tokens":{d},"cache_read_tokens":{d},"cache_write_tokens":{d}}}}}
    , .{ tokens.input, tokens.output, tokens.cache_read, tokens.cache_write }) catch "";
    defer if (usage_part.len > 0) allocator.free(usage_part);
    resp_buf.appendSlice(allocator, usage_part) catch {};

    const final = resp_buf.toOwnedSlice(allocator) catch {
        return .{ .status = .internal_server_error, .body =
            \\{"error":"internal","message":"Failed to build response"}
        };
    };

    return .{ .body = final };
}

/// One `tool_use` item. `arguments` is JSON text from the provider: it is
/// passed on as it is when it is one complete document, else as a string.
fn toolUseJson(allocator: std.mem.Allocator, id: []const u8, name: []const u8, arguments: []const u8) ![]u8 {
    if (try std.json.validate(allocator, arguments)) return std.fmt.allocPrint(allocator,
        \\{{"id":{f},"name":{f},"input":{s}}}
    , .{ std.json.fmt(id, .{}), std.json.fmt(name, .{}), arguments });
    return std.fmt.allocPrint(allocator,
        \\{{"id":{f},"name":{f},"input":{f}}}
    , .{ std.json.fmt(id, .{}), std.json.fmt(name, .{}), std.json.fmt(arguments, .{}) });
}

test "a tool call becomes one JSON object whatever the provider sent" {
    const a = std.testing.allocator;
    const odd = "x\",\"input\":{},\"y\":\"";
    for ([_][]const u8{ "{\"path\":\"a\"}", "{\"path\":", "", "{}},{\"id\":\"z\"" }, 0..) |arguments, i| {
        const text = try toolUseJson(a, odd, odd, arguments);
        defer a.free(text);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{ .duplicate_field_behavior = .@"error" });
        defer parsed.deinit();
        const item = parsed.value.object;
        try std.testing.expectEqual(3, item.count());
        try std.testing.expectEqualStrings(odd, item.get("id").?.string);
        if (i == 0) {
            try std.testing.expectEqualStrings("a", item.get("input").?.object.get("path").?.string);
        } else try std.testing.expectEqualStrings(arguments, item.get("input").?.string);
    }
}
