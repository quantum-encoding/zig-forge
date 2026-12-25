// Vertex AI Provider — multi-model gateway via GCP auth
// Routes to: Gemini (native), DeepSeek/GLM-5/Qwen (MaaS OpenAI), Codestral/Mistral (MaaS rawPredict)
// Uses gcp-auth directly — no subprocess, no SDK, pure Zig HTTP + GCP tokens.
//
// Endpoint patterns:
//   Gemini:  https://{region}-aiplatform.googleapis.com/v1/projects/{proj}/locations/{region}/publishers/google/models/{model}:generateContent
//   MaaS:    https://aiplatform.googleapis.com/v1beta1/projects/{proj}/locations/global/endpoints/openapi/chat/completions
//   Mistral: https://europe-west4-aiplatform.googleapis.com/v1/projects/{proj}/locations/europe-west4/publishers/mistralai/models/{model}:rawPredict

const std = @import("std");
const gcp = @import("gcp.zig");
const chat_mod = @import("chat.zig");
const billing = @import("billing.zig");
const hs = @import("http-sentinel");
const store_mod = @import("store/store.zig");
const types = @import("store/types.zig");
const security = @import("security.zig");
const json_util = @import("json.zig");
const router = @import("router.zig");
const ledger_mod = @import("ledger.zig");
const http = std.http;
const Response = router.Response;

const DEFAULT_REGION = "us-central1";
const MISTRAL_REGION = "europe-west4";

// ── Model Routing ───────────────────────────────────────────

const ModelRoute = enum {
    gemini, // Vertex generateContent API (GCP auth)
    maas_openai, // Global OpenAI-compatible endpoint (GCP auth)
    maas_mistral, // Regional rawPredict (GCP auth)
    dedicated, // Self-hosted on Vertex dedicated endpoint (GCP auth)
    genai, // Delegates to genai.zig (API key auth, not GCP tokens)
};

/// Dedicated endpoint registry — dynamic, managed via admin API.
/// Users deploy models on GPU clusters, register the endpoint ID here.
pub const DedicatedEndpoint = struct {
    model_name: []const u8, // e.g., "qwen3.5-35b" — what the user passes as model
    endpoint_id: []const u8, // Vertex endpoint ID from deploy response
    region: []const u8, // e.g., "europe-west4", "us-east1"
    display_name: []const u8, // e.g., "Qwen 3.5 35B on RTX 6000"
    /// Inject into request body (e.g., GLM-5.1 thinking mode)
    extra_params: ?[]const u8 = null,
    active: bool = true,
};

/// Runtime endpoint registry (thread-safe via store spinlock)
var endpoint_registry: std.ArrayListUnmanaged(DedicatedEndpoint) = .empty;
var registry_allocator: ?std.mem.Allocator = null;

const SpinLock = struct {
    state: std.atomic.Value(u32) = .init(0),
    pub fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null)
            std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};
var registry_lock: SpinLock = .{};

var registry_gcp: ?*gcp.GcpContext = null;

pub fn initRegistry(allocator: std.mem.Allocator, gcp_ctx: ?*gcp.GcpContext) void {
    registry_allocator = allocator;
    registry_gcp = gcp_ctx;

    // Load from Firestore on cold start
    if (gcp_ctx) |ctx| {
        loadEndpointsFromFirestore(allocator, ctx);
    }
}

fn loadEndpointsFromFirestore(allocator: std.mem.Allocator, ctx: *gcp.GcpContext) void {
    const url = std.fmt.allocPrint(allocator,
        "https://firestore.googleapis.com/v1/projects/{s}/databases/(default)/documents/zig_dedicated_endpoints",
        .{ctx.project_id},
    ) catch return;
    defer allocator.free(url);

    var resp = ctx.get(url) catch return;
    defer resp.deinit();
    if (resp.status != .ok) return;

    // Parse Firestore list response
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return;
    defer parsed.deinit();

    const docs = parsed.value.object.get("documents") orelse return;
    if (docs != .array) return;

    for (docs.array.items) |doc| {
        if (doc != .object) continue;
        const fields = doc.object.get("fields") orelse continue;
        if (fields != .object) continue;

        const model_name = getFirestoreStr(fields, "model_name");
        const endpoint_id = getFirestoreStr(fields, "endpoint_id");
        const region = getFirestoreStr(fields, "region");
        const display_name = getFirestoreStr(fields, "display_name");
        const extra_params = getFirestoreStr(fields, "extra_params");
        const active = getFirestoreBool(fields, "active");

        if (model_name.len == 0 or endpoint_id.len == 0) continue;

        endpoint_registry.append(allocator, .{
            .model_name = allocator.dupe(u8, model_name) catch continue,
            .endpoint_id = allocator.dupe(u8, endpoint_id) catch continue,
            .region = allocator.dupe(u8, if (region.len > 0) region else DEFAULT_REGION) catch continue,
            .display_name = allocator.dupe(u8, if (display_name.len > 0) display_name else model_name) catch continue,
            .extra_params = if (extra_params.len > 0) (allocator.dupe(u8, extra_params) catch null) else null,
            .active = active,
        }) catch continue;
    }

    std.debug.print("  Loaded {d} dedicated endpoints from Firestore\n", .{endpoint_registry.items.len});
}

fn getFirestoreStr(fields: std.json.Value, key: []const u8) []const u8 {
    if (fields != .object) return "";
    const field = fields.object.get(key) orelse return "";
    if (field != .object) return "";
    const sv = field.object.get("stringValue") orelse return "";
    if (sv == .string) return sv.string;
    return "";
}

fn getFirestoreBool(fields: std.json.Value, key: []const u8) bool {
    if (fields != .object) return true;
    const field = fields.object.get(key) orelse return true;
    if (field != .object) return true;
    const bv = field.object.get("booleanValue") orelse return true;
    if (bv == .bool) return bv.bool;
    return true;
}

/// Register a dedicated endpoint (called from admin API)
pub fn registerEndpoint(ep: DedicatedEndpoint) !void {
    const alloc = registry_allocator orelse return error.OutOfMemory;
    registry_lock.lock();
    defer registry_lock.unlock();

    // Check for duplicate model name — update if exists
    for (endpoint_registry.items) |*existing| {
        if (std.mem.eql(u8, existing.model_name, ep.model_name)) {
            existing.endpoint_id = try alloc.dupe(u8, ep.endpoint_id);
            existing.region = try alloc.dupe(u8, ep.region);
            existing.display_name = try alloc.dupe(u8, ep.display_name);
            existing.extra_params = if (ep.extra_params) |p| try alloc.dupe(u8, p) else null;
            existing.active = ep.active;
            return;
        }
    }

    // New entry
    try endpoint_registry.append(alloc, .{
        .model_name = try alloc.dupe(u8, ep.model_name),
        .endpoint_id = try alloc.dupe(u8, ep.endpoint_id),
        .region = try alloc.dupe(u8, ep.region),
        .display_name = try alloc.dupe(u8, ep.display_name),
        .extra_params = if (ep.extra_params) |p| try alloc.dupe(u8, p) else null,
        .active = ep.active,
    });

    // Persist to Firestore
    saveEndpointToFirestore(alloc, ep);
}

fn saveEndpointToFirestore(allocator: std.mem.Allocator, ep: DedicatedEndpoint) void {
    const ctx = registry_gcp orelse return;

    // model_name is the Firestore document id (a path segment in the REST URL).
    // Reject anything that isn't a safe id so a `/` or quote can't escape the
    // document path. Defense-in-depth: handleRegisterEndpoint already validates
    // it, but the pub registerEndpoint entry point could be reached elsewhere.
    if (security.validateModelName(ep.model_name) == null) return;

    const url = std.fmt.allocPrint(allocator,
        "https://firestore.googleapis.com/v1/projects/{s}/databases/(default)/documents/zig_dedicated_endpoints/{s}",
        .{ ctx.project_id, ep.model_name },
    ) catch return;
    defer allocator.free(url);

    // JSON-IN-FMT fix: stream the Firestore typed-value envelope via
    // std.json.Stringify so admin-supplied endpoint_id / region / display_name
    // / extra_params are escaped instead of raw `{s}` interpolation into the
    // document body.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeEndpointDoc(&jw, ep) catch return;

    var resp = ctx.patch(url, aw.written()) catch return;
    resp.deinit();
}

fn writeFsString(jw: *std.json.Stringify, name: []const u8, val: []const u8) !void {
    try jw.objectField(name);
    try jw.beginObject();
    try jw.objectField("stringValue");
    try jw.write(val);
    try jw.endObject();
}

fn writeEndpointDoc(jw: *std.json.Stringify, ep: DedicatedEndpoint) !void {
    try jw.beginObject();
    try jw.objectField("fields");
    try jw.beginObject();
    try writeFsString(jw, "model_name", ep.model_name);
    try writeFsString(jw, "endpoint_id", ep.endpoint_id);
    try writeFsString(jw, "region", ep.region);
    try writeFsString(jw, "display_name", if (ep.display_name.len > 0) ep.display_name else ep.model_name);
    try jw.objectField("active");
    try jw.beginObject();
    try jw.objectField("booleanValue");
    try jw.write(ep.active);
    try jw.endObject();
    if (ep.extra_params) |p| {
        try writeFsString(jw, "extra_params", p);
    }
    try jw.endObject();
    try jw.endObject();
}

/// Remove a dedicated endpoint
pub fn removeEndpoint(model_name: []const u8) void {
    registry_lock.lock();
    defer registry_lock.unlock();
    for (endpoint_registry.items, 0..) |item, i| {
        if (std.mem.eql(u8, item.model_name, model_name)) {
            _ = endpoint_registry.orderedRemove(i);
            // Delete from Firestore
            deleteEndpointFromFirestore(model_name);
            return;
        }
    }
}

fn deleteEndpointFromFirestore(model_name: []const u8) void {
    const alloc = registry_allocator orelse return;
    const ctx = registry_gcp orelse return;
    const url = std.fmt.allocPrint(alloc,
        "https://firestore.googleapis.com/v1/projects/{s}/databases/(default)/documents/zig_dedicated_endpoints/{s}",
        .{ ctx.project_id, model_name },
    ) catch return;
    defer alloc.free(url);

    var resp = ctx.delete(url) catch return;
    resp.deinit();
}

/// List all dedicated endpoints (for admin API)
pub fn listEndpoints() []const DedicatedEndpoint {
    return endpoint_registry.items;
}

fn routeModel(model: []const u8) ModelRoute {
    // Check dynamic dedicated endpoints first
    if (getDedicatedEndpoint(model) != null) return .dedicated;
    if (std.mem.startsWith(u8, model, "deepseek-ai/")) return .maas_openai;
    if (std.mem.startsWith(u8, model, "zai-org/")) return .maas_openai;
    if (std.mem.startsWith(u8, model, "qwen/")) return .maas_openai;
    if (std.mem.startsWith(u8, model, "xai/")) return .maas_openai;
    if (std.mem.startsWith(u8, model, "codestral")) return .maas_mistral;
    if (std.mem.startsWith(u8, model, "mistral-")) return .maas_mistral;
    if (std.mem.startsWith(u8, model, "gemma-")) return .genai;
    if (std.mem.startsWith(u8, model, "imagen-")) return .genai;
    return .gemini;
}

fn getDedicatedEndpoint(model: []const u8) ?DedicatedEndpoint {
    registry_lock.lock();
    defer registry_lock.unlock();
    for (endpoint_registry.items) |ep| {
        if (ep.active and std.mem.eql(u8, ep.model_name, model)) return ep;
    }
    return null;
}

fn providerName(model: []const u8) []const u8 {
    if (std.mem.startsWith(u8, model, "deepseek")) return "deepseek";
    if (std.mem.startsWith(u8, model, "zai-org/")) return "zai";
    if (std.mem.startsWith(u8, model, "qwen/")) return "qwen";
    if (std.mem.startsWith(u8, model, "xai/")) return "xai";
    if (std.mem.startsWith(u8, model, "codestral") or std.mem.startsWith(u8, model, "mistral-")) return "mistral";
    if (std.mem.startsWith(u8, model, "gemma-")) return "google-genai";
    if (std.mem.startsWith(u8, model, "imagen-")) return "google-genai";
    return "google";
}

// ── Endpoint URL builders ───────────────────────────────────

fn buildGeminiUrl(allocator: std.mem.Allocator, project: []const u8, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:generateContent",
        .{ DEFAULT_REGION, project, DEFAULT_REGION, model },
    );
}

fn buildMaasUrl(allocator: std.mem.Allocator, project: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        "https://aiplatform.googleapis.com/v1beta1/projects/{s}/locations/global/endpoints/openapi/chat/completions",
        .{project},
    );
}

fn buildDedicatedUrl(allocator: std.mem.Allocator, project: []const u8, ep: DedicatedEndpoint) ![]u8 {
    return std.fmt.allocPrint(allocator,
        "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/endpoints/{s}:predict",
        .{ ep.region, project, ep.region, ep.endpoint_id },
    );
}

fn buildGenaiUrl(allocator: std.mem.Allocator, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        "https://generativelanguage.googleapis.com/v1beta/models/{s}:generateContent",
        .{model},
    );
}

fn buildMistralUrl(allocator: std.mem.Allocator, project: []const u8, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/mistralai/models/{s}:rawPredict",
        .{ MISTRAL_REGION, project, MISTRAL_REGION, model },
    );
}

// ── Chat Request Types ──────────────────────────────────────

const VertexChatRequest = struct {
    model: []const u8,
    messages: []const Message,
    temperature: ?f64 = null,
    max_tokens: ?i32 = null,
    system_prompt: ?[]const u8 = null,
    stream: ?bool = null,
    tools: ?[]const ToolDef = null,
    tool_choice: ?[]const u8 = null, // "auto", "none", "required"
};

const ToolDef = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: ?[]const u8 = null, // JSON schema string
};

const Message = struct {
    role: []const u8,
    content: ?[]const u8 = null,
};

// ── Handler ─────────────────────────────────────────────────

pub fn handle(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    gcp_ctx: ?*gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
) Response {
    const ctx = gcp_ctx orelse {
        return .{ .status = .service_unavailable, .body =
            \\{"error":"no_gcp","message":"GCP authentication not available. Vertex AI requires GCP credentials."}
        };
    };

    // Parse request
    const body = json_util.readBody(request, allocator, security.Limits.max_chat_body) catch |err| {
        return chatError(err);
    };
    defer allocator.free(body);

    return handleBody(allocator, ctx, store, auth, io, ledger, environ_map, body);
}

/// Handle a Vertex chat request with a pre-read body.
/// Called from chat.zig when the model isn't a direct provider (GLM, Qwen, etc.).
pub fn handleParsed(
    allocator: std.mem.Allocator,
    gcp_ctx: ?*gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
    body: []const u8,
) Response {
    const ctx = gcp_ctx orelse {
        return .{ .status = .service_unavailable, .body =
            \\{"error":"no_gcp","message":"GCP authentication not available. Vertex AI requires GCP credentials."}
        };
    };
    return handleBody(allocator, ctx, store, auth, io, ledger, environ_map, body);
}

fn handleBody(
    allocator: std.mem.Allocator,
    ctx: *gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
    body: []const u8,
) Response {
    if (body.len == 0) return chatError(error.EmptyBody);

    const parsed = std.json.parseFromSlice(VertexChatRequest, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return chatError(error.OutOfMemory);
    defer parsed.deinit();
    const req = parsed.value;

    if (req.model.len == 0 or req.model.len > security.Limits.max_model_name) {
        return .{ .status = .bad_request, .body =
            \\{"error":"invalid_model","message":"Model name required"}
        };
    }

    if (@import("models.zig").rejection(req.model, io)) |refused| return refused;

    // Dynamic output capping
    var max_tokens: u32 = if (req.max_tokens) |mt|
        if (mt > 0 and mt <= @as(i32, @intCast(security.Limits.max_tokens_cap))) @intCast(mt) else 8192
    else
        8192;

    var reservation_id: ?u64 = null;
    if (store) |s| if (auth) |a| if (io) |io_handle| {
        const input_estimate = billing.estimateInputTokens(body.len);
        const result = billing.reserveWithCap(
            s, io_handle, a, req.model,
            max_tokens, input_estimate, "/qai/v1/vertex/chat",
        ) catch |err| return billing.reserveError(err);
        reservation_id = result.reservation_id;
        max_tokens = result.capped_max_tokens;
    };

    const sent_ms: ?i64 = if (io) |io_handle| types.nowMs(io_handle) else null;

    // Route and build request
    const route = routeModel(req.model);
    const result = switch (route) {
        .gemini => callGemini(allocator, ctx, req, max_tokens),
        .maas_openai, .maas_mistral => callMaas(allocator, ctx, req, max_tokens, route),
        .dedicated => callDedicated(allocator, ctx, req, max_tokens),
        .genai => callGenai(allocator, req, max_tokens, environ_map),
    };

    if (result) |resp| {
        // Commit billing
        if (reservation_id) |rid| if (store) |s| if (io) |io_handle| {
            const tier = if (auth) |a| a.account.tier else types.DevTier.free;
            const tokens = resp.tokens.orEstimate(body.len, resp.json.len);
            const charge: ?billing.Charge = billing.actualCost(req.model, tokens, tier, sent_ms) catch null;
            billing.commit(s, io_handle, rid, charge);
            if (ledger) |l| if (charge) |bill| {
                l.recordBilling(io_handle, if (auth) |a| a.account.id.slice() else "anonymous",
                    if (auth) |a| a.key.prefix.slice() else "none", bill.cost, bill.margin,
                    if (auth) |a| a.account.balance_ticks else 0,
                    "/qai/v1/vertex/chat", req.model, tokens.input, tokens.output, 0);
            };
        };

        return .{ .body = resp.json };
    } else |_| {
        // Rollback
        if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
        return .{ .status = .bad_gateway, .body =
            \\{"error":"provider_error","message":"Vertex AI request failed"}
        };
    }
}

const VertexResponse = struct {
    json: []u8,
    tokens: billing.Tokens,
};

// ── Gemini Native (generateContent) ─────────────────────────

fn callGemini(allocator: std.mem.Allocator, ctx: *gcp.GcpContext, req: VertexChatRequest, max_tokens: u32) !VertexResponse {
    const url = try buildGeminiUrl(allocator, ctx.project_id, req.model);
    defer allocator.free(url);

    // Build Gemini request payload
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    // Contents array
    try payload.appendSlice(allocator, "{\"contents\":[");
    var first = true;
    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue; // Handled separately
        if (!first) try payload.append(allocator, ',');
        first = false;

        const role = if (std.mem.eql(u8, msg.role, "assistant")) "model" else "user";
        const escaped = try chat_mod.jsonEscape(allocator, content);
        defer allocator.free(escaped);
        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"parts":[{{"text":"{s}"}}]}}
        , .{ std.json.fmt(role, .{}), escaped });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }
    try payload.appendSlice(allocator, "]");

    // System instruction
    if (req.system_prompt) |sys| {
        const sys_escaped = try chat_mod.jsonEscape(allocator, sys);
        defer allocator.free(sys_escaped);
        const sys_part = try std.fmt.allocPrint(allocator,
            \\,"systemInstruction":{{"parts":[{{"text":"{s}"}}]}}
        , .{sys_escaped});
        defer allocator.free(sys_part);
        try payload.appendSlice(allocator, sys_part);
    }

    // Generation config
    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const gen_config = try std.fmt.allocPrint(allocator,
        \\,"generationConfig":{{"temperature":{d:.2},"maxOutputTokens":{d}}}}}
    , .{ temp, max_tokens });
    defer allocator.free(gen_config);
    try payload.appendSlice(allocator, gen_config);

    // Call Vertex
    var resp = try ctx.post(url, payload.items);
    defer resp.deinit();

    if (@intFromEnum(resp.status) >= 400) return error.ApiRequestFailed;

    // Parse Gemini response
    return parseGeminiResponse(allocator, resp.body, req.model);
}

fn parseGeminiResponse(allocator: std.mem.Allocator, body: []u8, model: []const u8) !VertexResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return error.InvalidResponse;
    defer parsed.deinit();

    const obj = parsed.value.object;

    // Extract token counts (Gemini provides separate prompt/candidate counts)
    const tokens = billing.Tokens.fromGemini(obj);

    // Extract text from candidates[0].content.parts[*].text
    // Concatenate ALL text parts — thinking models put thoughts in early parts,
    // actual response in later parts. We take the LAST text part (the final answer).
    var text: []const u8 = "";
    if (obj.get("candidates")) |candidates| {
        if (candidates == .array and candidates.array.items.len > 0) {
            const candidate = candidates.array.items[0];
            if (candidate == .object) {
                if (candidate.object.get("content")) |content| {
                    if (content == .object) {
                        if (content.object.get("parts")) |parts| {
                            if (parts == .array) {
                                // Take the last text part (thinking models: last part = final answer)
                                var i = parts.array.items.len;
                                while (i > 0) {
                                    i -= 1;
                                    const part = parts.array.items[i];
                                    if (part == .object) {
                                        if (part.object.get("text")) |t| {
                                            if (t == .string and t.string.len > 0) {
                                                text = t.string;
                                                break;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    const escaped = try chat_mod.jsonEscape(allocator, text);
    defer allocator.free(escaped);

    const json = try std.fmt.allocPrint(allocator,
        \\{{"model":{f},"provider":"google","content":[{{"type":"text","text":"{s}"}}],"usage":{{"input_tokens":{d},"output_tokens":{d},"cache_read_tokens":{d}}},"stop_reason":"end_turn"}}
    , .{ std.json.fmt(model, .{}), escaped, tokens.input, tokens.output, tokens.cache_read });

    return .{ .json = json, .tokens = tokens };
}

// ── MaaS (OpenAI chat/completions + Mistral rawPredict) ─────

fn callMaas(allocator: std.mem.Allocator, ctx: *gcp.GcpContext, req: VertexChatRequest, max_tokens: u32, route: ModelRoute) !VertexResponse {
    const url = switch (route) {
        .maas_mistral => try buildMistralUrl(allocator, ctx.project_id, req.model),
        else => try buildMaasUrl(allocator, ctx.project_id),
    };
    defer allocator.free(url);

    // Build OpenAI-format payload
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    const model_escaped = try chat_mod.jsonEscape(allocator, req.model);
    defer allocator.free(model_escaped);

    try payload.appendSlice(allocator, "{\"model\":\"");
    try payload.appendSlice(allocator, model_escaped);
    try payload.appendSlice(allocator, "\",\"messages\":[");

    // System prompt (default English for Chinese models)
    const sys = req.system_prompt orelse "You are a helpful assistant. Respond in English unless the user explicitly writes in another language.";
    const sys_escaped = try chat_mod.jsonEscape(allocator, sys);
    defer allocator.free(sys_escaped);
    try payload.appendSlice(allocator, "{\"role\":\"system\",\"content\":\"");
    try payload.appendSlice(allocator, sys_escaped);
    try payload.appendSlice(allocator, "\"}");

    // Messages
    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue;

        try payload.append(allocator, ',');
        const role = if (std.mem.eql(u8, msg.role, "assistant")) "assistant" else "user";
        const msg_escaped = try chat_mod.jsonEscape(allocator, content);
        defer allocator.free(msg_escaped);

        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"content":"{s}"}}
        , .{ std.json.fmt(role, .{}), msg_escaped });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }

    // Close messages, add config
    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const config_part = try std.fmt.allocPrint(allocator,
        \\],"max_tokens":{d},"temperature":{d:.2},"stream":false}}
    , .{ max_tokens, temp });
    defer allocator.free(config_part);
    try payload.appendSlice(allocator, config_part);

    // Call Vertex MaaS
    var resp = try ctx.post(url, payload.items);
    defer resp.deinit();

    if (@intFromEnum(resp.status) >= 400) return error.ApiRequestFailed;

    // Parse OpenAI-format response
    return parseMaasResponse(allocator, resp.body, req.model);
}

fn parseMaasResponse(allocator: std.mem.Allocator, body: []u8, model: []const u8) !VertexResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return error.InvalidResponse;
    defer parsed.deinit();

    const obj = parsed.value.object;

    // Extract text from choices[0].message.content
    // Fallback chain: content → reasoning_content → choices[0].text
    // GLM-5 uses reasoning_content when in reasoning mode (content is null)
    var text: []const u8 = "";
    if (obj.get("choices")) |choices| {
        if (choices == .array and choices.array.items.len > 0) {
            const choice = choices.array.items[0];
            if (choice == .object) {
                // Standard: choices[0].message.content
                if (choice.object.get("message")) |message| {
                    if (message == .object) {
                        if (message.object.get("content")) |c| {
                            if (c == .string) text = c.string;
                        }
                        // Fallback: reasoning_content (GLM-5, DeepSeek Reasoner)
                        if (text.len == 0) {
                            if (message.object.get("reasoning_content")) |rc| {
                                if (rc == .string) text = rc.string;
                            }
                        }
                    }
                }
                // Fallback: choices[0].text (completions-style)
                if (text.len == 0) {
                    if (choice.object.get("text")) |t| {
                        if (t == .string) text = t.string;
                    }
                }
            }
        }
    }

    const tokens = billing.Tokens.fromChatCompletion(obj);

    // Extract tool_calls from choices[0].message.tool_calls
    var tool_calls_json: []u8 = "";
    var tc_alloc = false;
    if (obj.get("choices")) |choices_tc| {
        if (choices_tc == .array and choices_tc.array.items.len > 0) {
            const choice_tc = choices_tc.array.items[0];
            if (choice_tc == .object) {
                if (choice_tc.object.get("message")) |msg_tc| {
                    if (msg_tc == .object) {
                        if (msg_tc.object.get("tool_calls")) |tcs| {
                            if (tcs == .array and tcs.array.items.len > 0) {
                                var buf: std.ArrayListUnmanaged(u8) = .empty;
                                buf.appendSlice(allocator, ",\"tool_calls\":[") catch {};
                                for (tcs.array.items, 0..) |tc, i| {
                                    if (i > 0) buf.append(allocator, ',') catch continue;
                                    if (tc != .object) continue;
                                    const tc_id = if (tc.object.get("id")) |id| (if (id == .string) id.string else "") else "";
                                    const func = tc.object.get("function") orelse continue;
                                    if (func != .object) continue;
                                    const fn_name = if (func.object.get("name")) |n| (if (n == .string) n.string else "") else "";
                                    const fn_args = if (func.object.get("arguments")) |a| (if (a == .string) a.string else "{}") else "{}";
                                    const args_escaped = chat_mod.jsonEscape(allocator, fn_args) catch continue;
                                    defer allocator.free(args_escaped);
                                    const entry = std.fmt.allocPrint(allocator,
                                        \\{{"id":{f},"name":{f},"arguments":"{s}"}}
                                    , .{ std.json.fmt(tc_id, .{}), std.json.fmt(fn_name, .{}), args_escaped }) catch continue;
                                    defer allocator.free(entry);
                                    buf.appendSlice(allocator, entry) catch continue;
                                }
                                buf.append(allocator, ']') catch {};
                                tool_calls_json = buf.toOwnedSlice(allocator) catch "";
                                tc_alloc = true;
                            }
                        }
                    }
                }
                // Check stop reason for tool_use
                if (choice_tc.object.get("finish_reason")) |fr| {
                    if (fr == .string and std.mem.eql(u8, fr.string, "tool_calls")) {
                        // Will be reflected in stop_reason below
                    }
                }
            }
        }
    }
    defer if (tc_alloc) allocator.free(tool_calls_json);

    const escaped = try chat_mod.jsonEscape(allocator, text);
    defer allocator.free(escaped);

    const provider = providerName(model);
    const stop = if (tc_alloc) "tool_use" else "end_turn";
    const json = try std.fmt.allocPrint(allocator,
        \\{{"model":{f},"provider":{f},"content":[{{"type":"text","text":"{s}"}}],"usage":{{"input_tokens":{d},"output_tokens":{d},"cache_read_tokens":{d}}},"stop_reason":{f}{s}}}
    , .{ std.json.fmt(model, .{}), std.json.fmt(provider, .{}), escaped, tokens.input, tokens.output, tokens.cache_read, std.json.fmt(stop, .{}), tool_calls_json });

    return .{ .json = json, .tokens = tokens };
}

// ── Dedicated Endpoint (self-hosted on Vertex GPU cluster) ───
// Uses OpenAI chat/completions format at a private endpoint URL.
// Supports model-specific config injection (e.g., GLM-5.1 thinking mode).

fn callDedicated(allocator: std.mem.Allocator, ctx: *gcp.GcpContext, req: VertexChatRequest, max_tokens: u32) !VertexResponse {
    const ep = getDedicatedEndpoint(req.model) orelse return error.ApiRequestFailed;

    const url = try buildDedicatedUrl(allocator, ctx.project_id, ep);
    defer allocator.free(url);

    // Build OpenAI-format payload with optional extra params
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try payload.print(allocator, "{{\"model\":{f},\"messages\":[", .{std.json.fmt(req.model, .{})});

    // System prompt
    const sys = req.system_prompt orelse "You are a helpful assistant. Respond in English unless the user explicitly writes in another language.";
    try payload.print(allocator, "{{\"role\":\"system\",\"content\":{f}}}", .{std.json.fmt(sys, .{})});

    // Messages
    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        try payload.append(allocator, ',');
        const role = if (std.mem.eql(u8, msg.role, "assistant")) "assistant" else "user";
        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"content":{f}}}
        , .{ std.json.fmt(role, .{}), std.json.fmt(content, .{}) });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }

    // Close messages + config
    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const cfg = try std.fmt.allocPrint(allocator,
        \\],"max_tokens":{d},"temperature":{d:.2},"stream":false
    , .{ max_tokens, temp });
    defer allocator.free(cfg);
    try payload.appendSlice(allocator, cfg);

    // Inject model-specific extra params (e.g., GLM-5.1 thinking mode)
    if (ep.extra_params) |extra| {
        try payload.append(allocator, ',');
        try payload.appendSlice(allocator, extra);
    }

    try payload.append(allocator, '}');

    // Call dedicated endpoint
    var resp = try ctx.post(url, payload.items);
    defer resp.deinit();

    if (@intFromEnum(resp.status) >= 400) return error.ApiRequestFailed;

    // Parse OpenAI-format response (same as MaaS)
    return parseMaasResponse(allocator, resp.body, req.model);
}

// ── Google GenAI (generativelanguage.googleapis.com) ─────────
// API key auth (not GCP tokens). Used for Gemma 4, Imagen, consumer models.
// Same generateContent format as Vertex Gemini, but different auth.

fn callGenai(allocator: std.mem.Allocator, req: VertexChatRequest, max_tokens: u32, environ_map: *const std.process.Environ.Map) !VertexResponse {
    const api_key = environ_map.get("GEMINI_API_KEY") orelse
        return error.ApiRequestFailed;

    const base_url = try buildGenaiUrl(allocator, req.model);
    defer allocator.free(base_url);

    // Append API key as query param
    const url = try std.fmt.allocPrint(allocator, "{s}?key={s}", .{ base_url, api_key });
    defer allocator.free(url);

    // Build Gemini-format payload (same as Vertex generateContent)
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try payload.appendSlice(allocator, "{\"contents\":[");
    var first = true;
    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        if (!first) try payload.append(allocator, ',');
        first = false;

        const role = if (std.mem.eql(u8, msg.role, "assistant")) "model" else "user";
        const escaped = try chat_mod.jsonEscape(allocator, content);
        defer allocator.free(escaped);
        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"parts":[{{"text":"{s}"}}]}}
        , .{ std.json.fmt(role, .{}), escaped });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }
    try payload.appendSlice(allocator, "]");

    // System instruction
    if (req.system_prompt) |sys| {
        const sys_escaped = try chat_mod.jsonEscape(allocator, sys);
        defer allocator.free(sys_escaped);
        const sys_part = try std.fmt.allocPrint(allocator,
            \\,"systemInstruction":{{"parts":[{{"text":"{s}"}}]}}
        , .{sys_escaped});
        defer allocator.free(sys_part);
        try payload.appendSlice(allocator, sys_part);
    }

    // Generation config
    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const gen_config = try std.fmt.allocPrint(allocator,
        \\,"generationConfig":{{"temperature":{d:.2},"maxOutputTokens":{d}}}}}
    , .{ temp, max_tokens });
    defer allocator.free(gen_config);
    try payload.appendSlice(allocator, gen_config);

    // Call GenAI — plain HTTP POST with API key in URL (no bearer token)
    var http_client = @import("http-sentinel").HttpClient.init(allocator) catch
        return error.ApiRequestFailed;
    defer http_client.deinit();

    var resp = http_client.post(url, &.{
        .{ .name = "Content-Type", .value = "application/json" },
    }, payload.items) catch return error.ApiRequestFailed;
    defer resp.deinit();

    if (@intFromEnum(resp.status) >= 400) return error.ApiRequestFailed;

    // Same Gemini response format
    return parseGeminiResponse(allocator, resp.body, req.model);
}

// ── Vertex Streaming (SSE) ───────────────────────────────────
// POST /qai/v1/vertex/chat/stream
// Same routing as blocking, but uses streaming endpoints + SSE output.

/// Vertex streaming with pre-read body (called from router when stream:true + vertex model).
pub fn handleStreamWithBody(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    gcp_ctx: ?*gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
    body: []const u8,
) void {
    return handleStreamCore(request, allocator, gcp_ctx, store, auth, io, ledger, environ_map, body);
}

pub fn handleStream(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    gcp_ctx: ?*gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
) void {
    const body = json_util.readBody(request, allocator, security.Limits.max_chat_body) catch {
        sendSseError(request, "invalid request body");
        return;
    };
    defer allocator.free(body);
    return handleStreamCore(request, allocator, gcp_ctx, store, auth, io, ledger, environ_map, body);
}

fn handleStreamCore(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    gcp_ctx: ?*gcp.GcpContext,
    store: ?*store_mod.Store,
    auth: ?*const types.AuthContext,
    io: ?std.Io,
    _ledger: ?*ledger_mod.Ledger,
    environ_map: *const std.process.Environ.Map,
    body: []const u8,
) void {
    _ = _ledger;
    const ctx = gcp_ctx orelse {
        sendSseError(request, "GCP auth not available");
        return;
    };

    if (body.len == 0) { sendSseError(request, "empty body"); return; }

    const parsed = std.json.parseFromSlice(VertexChatRequest, allocator, body, .{
        .ignore_unknown_fields = true, .allocate = .alloc_always,
    }) catch { sendSseError(request, "invalid JSON"); return; };
    defer parsed.deinit();
    const req = parsed.value;

    var max_tokens: u32 = if (req.max_tokens) |mt|
        if (mt > 0 and mt <= @as(i32, @intCast(security.Limits.max_tokens_cap))) @intCast(mt) else 8192
    else 8192;

    if (@import("models.zig").refusal(req.model, io)) |reason| {
        sendSseError(request, reason);
        return;
    }

    // Dynamic output capping
    var reservation_id: ?u64 = null;
    if (store) |s| if (auth) |a| if (io) |io_handle| {
        const input_estimate = billing.estimateInputTokens(body.len);
        const result = billing.reserveWithCap(
            s, io_handle, a, req.model,
            max_tokens, input_estimate, "/qai/v1/vertex/chat/stream",
        ) catch |err| {
            sendSseError(request, if (err == error.UnknownModel) "model has no price here" else "insufficient balance");
            return;
        };
        reservation_id = result.reservation_id;
        max_tokens = result.capped_max_tokens;
    };

    // Start SSE response
    var stream_buf: [4096]u8 = undefined;
    var body_writer = request.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "access-control-allow-origin", .value = "*" },
            },
            .keep_alive = false,
        },
    }) catch {
        if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
        return;
    };

    const route = routeModel(req.model);
    const sent_ms: ?i64 = if (io) |io_handle| types.nowMs(io_handle) else null;

    // MaaS uses real SSE (data: prefix) → use postStreaming for token-by-token.
    // MaaS/Dedicated use real SSE. Gemini/GenAI use JSON array → blocking + SSE output.
    switch (route) {
        .maas_openai, .maas_mistral, .dedicated => {
            const sr = buildStreamingRequest(allocator, ctx, req, max_tokens, route, environ_map) catch {
                if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
                body_writer.writer.writeAll("data: {\"error\":\"request_build_failed\"}\n\n") catch {};
                body_writer.writer.writeAll("data: [DONE]\n\n") catch {};
                body_writer.end() catch {};
                return;
            };
            defer allocator.free(sr.url);
            defer allocator.free(sr.payload);

            if (ctx.postStreaming(sr.url, sr.payload)) |stream| {
                defer stream.deinit();

                var chunk_count: u32 = 0;
                var reported: billing.Tokens = .{};
                while (stream.next()) |event| {
                    if (event.done) break;
                    if (streamUsage(allocator, event.data)) |tokens| reported = tokens;
                    if (extractDelta(allocator, event.data, route)) |delta| {
                        defer allocator.free(delta);
                        if (delta.len > 0) {
                            chunk_count += 1;
                            // Audit (JSON-IN-FMT): the previous path
                            // called `chat_mod.jsonEscape` then
                            // interpolated into a JSON-shaped
                            // allocPrint. Now: stream the SSE frame
                            // directly through std.json.Stringify
                            // (escape owned by the standard library,
                            // zero intermediate allocation).
                            writeSseDataEvent(&body_writer.writer, .{
                                .delta = delta,
                                .index = chunk_count,
                            }) catch break;
                            body_writer.flush() catch break;
                        }
                    }
                }

                if (reservation_id) |rid| if (store) |s| if (io) |io_handle| {
                    const tier = if (auth) |a| a.account.tier else types.DevTier.free;
                    // Without a usage chunk: two tokens for each chunk of text.
                    const tokens = reported.orEstimate(body.len, @max(@as(usize, chunk_count) * 8, 4));
                    billing.commit(s, io_handle, rid, billing.actualCost(req.model, tokens, tier, sent_ms) catch null);
                };
            } else |_| {
                if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
                body_writer.writer.writeAll("data: {\"error\":\"streaming_failed\"}\n\n") catch {};
            }
        },
        .gemini, .genai => {
            // Gemini/GenAI return JSON array stream (not SSE format).
            // Use blocking call + output as SSE event.
            const result = switch (route) {
                .genai => callGenai(allocator, req, max_tokens, environ_map),
                else => callGemini(allocator, ctx, req, max_tokens),
            };
            if (result) |resp| {
                defer allocator.free(resp.json);
                const ev = std.fmt.allocPrint(allocator, "data: {s}\n\n", .{resp.json}) catch "";
                if (ev.len > 0) {
                    defer allocator.free(ev);
                    body_writer.writer.writeAll(ev) catch {};
                    body_writer.flush() catch {};
                }
                if (reservation_id) |rid| if (store) |s| if (io) |io_handle| {
                    const tier = if (auth) |a| a.account.tier else types.DevTier.free;
                    billing.commit(s, io_handle, rid, billing.actualCost(req.model, resp.tokens.orEstimate(body.len, resp.json.len), tier, sent_ms) catch null);
                };
            } else |_| {
                if (reservation_id) |rid| if (store) |s| if (io) |io_handle| billing.rollback(s, io_handle, rid);
                body_writer.writer.writeAll("data: {\"error\":\"provider_error\"}\n\n") catch {};
            }
        },
    }

    body_writer.writer.writeAll("data: [DONE]\n\n") catch {};
    body_writer.end() catch {};
}

const StreamReq = struct {
    url: []u8,
    payload: []u8,
    use_gcp_auth: bool,
};

fn buildStreamingRequest(
    allocator: std.mem.Allocator,
    ctx: *gcp.GcpContext,
    req: VertexChatRequest,
    max_tokens: u32,
    route: ModelRoute,
    environ_map: *const std.process.Environ.Map,
) !StreamReq {
    switch (route) {
        .gemini => {
            // Vertex streaming: streamGenerateContent
            const url = try std.fmt.allocPrint(allocator,
                "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:streamGenerateContent",
                .{ DEFAULT_REGION, ctx.project_id, DEFAULT_REGION, req.model });
            errdefer allocator.free(url);
            const payload = try buildGeminiPayload(allocator, req, max_tokens);
            return .{ .url = url, .payload = payload, .use_gcp_auth = true };
        },
        .maas_openai => {
            const url = try buildMaasUrl(allocator, ctx.project_id);
            errdefer allocator.free(url);
            const payload = try buildMaasPayload(allocator, req, max_tokens, true); // stream=true
            return .{ .url = url, .payload = payload, .use_gcp_auth = true };
        },
        .maas_mistral => {
            // Mistral streaming: streamRawPredict
            const url = try std.fmt.allocPrint(allocator,
                "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/mistralai/models/{s}:streamRawPredict",
                .{ MISTRAL_REGION, ctx.project_id, MISTRAL_REGION, req.model });
            errdefer allocator.free(url);
            const payload = try buildMaasPayload(allocator, req, max_tokens, true);
            return .{ .url = url, .payload = payload, .use_gcp_auth = true };
        },
        .dedicated => {
            const ep = getDedicatedEndpoint(req.model) orelse return error.ApiRequestFailed;
            // Dedicated endpoints use same URL for streaming (SGLang handles stream param)
            const url = try buildDedicatedUrl(allocator, ctx.project_id, ep);
            errdefer allocator.free(url);
            const payload = try buildMaasPayload(allocator, req, max_tokens, true);
            return .{ .url = url, .payload = payload, .use_gcp_auth = true };
        },
        .genai => {
            const api_key = environ_map.get("GEMINI_API_KEY") orelse return error.ApiRequestFailed;
            const url = try std.fmt.allocPrint(allocator,
                "https://generativelanguage.googleapis.com/v1beta/models/{s}:streamGenerateContent?key={s}",
                .{ req.model, api_key });
            errdefer allocator.free(url);
            const payload = try buildGeminiPayload(allocator, req, max_tokens);
            return .{ .url = url, .payload = payload, .use_gcp_auth = false };
        },
    }
}

fn buildGeminiPayload(allocator: std.mem.Allocator, req: VertexChatRequest, max_tokens: u32) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    errdefer payload.deinit(allocator);

    try payload.appendSlice(allocator, "{\"contents\":[");
    var first = true;
    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        if (!first) try payload.append(allocator, ',');
        first = false;
        const role = if (std.mem.eql(u8, msg.role, "assistant")) "model" else "user";
        const escaped = try chat_mod.jsonEscape(allocator, content);
        defer allocator.free(escaped);
        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"parts":[{{"text":"{s}"}}]}}
        , .{ std.json.fmt(role, .{}), escaped });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }
    try payload.appendSlice(allocator, "]");

    if (req.system_prompt) |sys| {
        const sp = try std.fmt.allocPrint(allocator,
            \\,"systemInstruction":{{"parts":[{{"text":{f}}}]}}
        , .{std.json.fmt(sys, .{})});
        defer allocator.free(sp);
        try payload.appendSlice(allocator, sp);
    }

    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const gc = try std.fmt.allocPrint(allocator,
        \\,"generationConfig":{{"temperature":{d:.2},"maxOutputTokens":{d}}}}}
    , .{ temp, max_tokens });
    defer allocator.free(gc);
    try payload.appendSlice(allocator, gc);

    return payload.toOwnedSlice(allocator);
}

fn buildMaasPayload(allocator: std.mem.Allocator, req: VertexChatRequest, max_tokens: u32, stream: bool) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    errdefer payload.deinit(allocator);

    try payload.print(allocator, "{{\"model\":{f},\"messages\":[", .{std.json.fmt(req.model, .{})});

    const sys = req.system_prompt orelse "You are a helpful assistant. Respond in English unless the user explicitly writes in another language.";
    try payload.print(allocator, "{{\"role\":\"system\",\"content\":{f}}}", .{std.json.fmt(sys, .{})});

    for (req.messages) |msg| {
        const content = msg.content orelse continue;
        if (std.mem.eql(u8, msg.role, "system")) continue;
        try payload.append(allocator, ',');
        const role = if (std.mem.eql(u8, msg.role, "assistant")) "assistant" else "user";
        const part = try std.fmt.allocPrint(allocator,
            \\{{"role":{f},"content":{f}}}
        , .{ std.json.fmt(role, .{}), std.json.fmt(content, .{}) });
        defer allocator.free(part);
        try payload.appendSlice(allocator, part);
    }

    const temp: f64 = if (req.temperature) |t| t else 0.7;
    const cfg = try std.fmt.allocPrint(allocator,
        \\],"max_tokens":{d},"temperature":{d:.2},"stream":{s}
    , .{ max_tokens, temp, if (stream) "true" else "false" });
    defer allocator.free(cfg);
    try payload.appendSlice(allocator, cfg);

    // Inject tools array (OpenAI function calling format)
    if (req.tools) |tools| {
        if (tools.len > 0) {
            try payload.appendSlice(allocator, ",\"tools\":[");
            for (tools, 0..) |tool, i| {
                if (i > 0) try payload.append(allocator, ',');
                const schema = tool.input_schema orelse "{}";
                // The schema is copied as it is, so it has to be one complete document.
                if (!try std.json.validate(allocator, schema)) return error.InvalidToolSchema;
                const t = try std.fmt.allocPrint(allocator,
                    \\{{"type":"function","function":{{"name":{f},"description":{f},"parameters":{s}}}}}
                , .{ std.json.fmt(tool.name, .{}), std.json.fmt(tool.description, .{}), schema });
                defer allocator.free(t);
                try payload.appendSlice(allocator, t);
            }
            try payload.appendSlice(allocator, "]");
            // Tool choice — map "any" → "required" for MaaS (OpenAI format)
            const raw_tc = req.tool_choice orelse "auto";
            const tc = if (std.mem.eql(u8, raw_tc, "any")) "required" else raw_tc;
            const tc_part = try std.fmt.allocPrint(allocator,
                \\,"tool_choice":{f}
            , .{std.json.fmt(tc, .{})});
            defer allocator.free(tc_part);
            try payload.appendSlice(allocator, tc_part);
        }
    }

    try payload.append(allocator, '}');
    return payload.toOwnedSlice(allocator);
}

/// Extract text delta from a streaming SSE JSON event.
/// Handles Gemini format (candidates[0].content.parts[*].text)
/// and OpenAI format (choices[0].delta.content).
/// The usage of a chat-completions stream comes in a chunk of its own.
fn streamUsage(allocator: std.mem.Allocator, data: []const u8) ?billing.Tokens {
    if (std.mem.indexOf(u8, data, "\"usage\"") == null) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return null;
    defer parsed.deinit();
    const root = hs.ai.common.jsonObject(parsed.value) orelse return null;
    if (hs.ai.common.jsonGetObject(root, "usage") == null) return null;
    return .fromChatCompletion(root);
}

fn extractDelta(allocator: std.mem.Allocator, data: []const u8, route: ModelRoute) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return null;
    defer parsed.deinit();
    const obj = parsed.value.object;

    switch (route) {
        .gemini, .genai => {
            // Gemini streaming: candidates[0].content.parts[*].text
            if (obj.get("candidates")) |candidates| {
                if (candidates == .array and candidates.array.items.len > 0) {
                    const c = candidates.array.items[0];
                    if (c == .object) if (c.object.get("content")) |content| {
                        if (content == .object) if (content.object.get("parts")) |parts| {
                            if (parts == .array) {
                                // Take last text part
                                var i = parts.array.items.len;
                                while (i > 0) {
                                    i -= 1;
                                    if (parts.array.items[i] == .object) {
                                        if (parts.array.items[i].object.get("text")) |t| {
                                            if (t == .string and t.string.len > 0)
                                                return allocator.dupe(u8, t.string) catch null;
                                        }
                                    }
                                }
                            }
                        };
                    };
                }
            }
            return null;
        },
        .maas_openai, .maas_mistral, .dedicated => {
            // OpenAI streaming: choices[0].delta.content
            if (obj.get("choices")) |choices| {
                if (choices == .array and choices.array.items.len > 0) {
                    const c = choices.array.items[0];
                    if (c == .object) if (c.object.get("delta")) |delta| {
                        if (delta == .object) {
                            if (delta.object.get("content")) |ct| {
                                if (ct == .string and ct.string.len > 0)
                                    return allocator.dupe(u8, ct.string) catch null;
                            }
                            // Fallback: reasoning_content (GLM-5)
                            if (delta.object.get("reasoning_content")) |rc| {
                                if (rc == .string and rc.string.len > 0)
                                    return allocator.dupe(u8, rc.string) catch null;
                            }
                        }
                    };
                }
            }
            return null;
        },
    }
}

fn sendSseError(request: *http.Server.Request, message: []const u8) void {
    var buf: [1024]u8 = undefined;
    var bw = request.respondStreaming(&buf, .{
        .respond_options = .{ .status = .bad_request, .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "access-control-allow-origin", .value = "*" },
        }, .keep_alive = false },
    }) catch return;
    // Audit (JSON-IN-FMT): the error frame is built through
    // std.json.Stringify — see writeSseDataEvent for the helper.
    // The bufPrint+format-string pattern would have honoured a
    // `"` in `message`.
    writeSseDataEvent(&bw.writer, .{ .@"error" = message }) catch {};
    bw.writer.writeAll("data: [DONE]\n\n") catch {};
    bw.end() catch {};
}

/// Emit one SSE `data: <json>\n\n` event into `writer`. Mirrors the
/// helper in stream.zig — Stringify owns the escape, no
/// intermediate allocation. The outer `data: …\n\n` framing is
/// SSE wire format, not part of the JSON payload.
fn writeSseDataEvent(writer: *std.Io.Writer, value: anytype) !void {
    try writer.writeAll("data: ");
    var jw: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try jw.write(value);
    try writer.writeAll("\n\n");
}

// ── Admin: Endpoint Management API ───────────────────────────

const RegisterEndpointRequest = struct {
    model_name: []const u8,
    endpoint_id: []const u8,
    region: []const u8,
    display_name: []const u8 = "",
    extra_params: ?[]const u8 = null,
};

/// POST /qai/v1/admin/endpoints — register a dedicated endpoint
pub fn handleRegisterEndpoint(
    request: *http.Server.Request,
    allocator: std.mem.Allocator,
    auth: ?*const types.AuthContext,
) Response {
    if (auth) |a| { if (a.account.role != .admin) return .{ .status = .forbidden, .body =
        \\{"error":"forbidden","message":"Admin required"}
    }; } else return .{ .status = .unauthorized, .body =
        \\{"error":"unauthorized"}
    };

    const parsed = json_util.parseBody(RegisterEndpointRequest, request, allocator) catch {
        return .{ .status = .bad_request, .body =
            \\{"error":"invalid_json","message":"Required: model_name, endpoint_id, region"}
        };
    };
    defer parsed.deinit();
    const req = parsed.value;

    // model_name becomes a Firestore document id (path segment) — validate it
    // at the boundary so a `/` or quote can never reach the document path.
    if (security.validateModelName(req.model_name) == null) {
        return .{ .status = .bad_request, .body =
            \\{"error":"invalid_model_name","message":"model_name may contain only letters, digits, '.', '-' and '_'"}
        };
    }

    registerEndpoint(.{
        .model_name = req.model_name,
        .endpoint_id = req.endpoint_id,
        .region = req.region,
        .display_name = if (req.display_name.len > 0) req.display_name else req.model_name,
        .extra_params = req.extra_params,
    }) catch {
        return .{ .status = .internal_server_error, .body =
            \\{"error":"internal","message":"Failed to register endpoint"}
        };
    };

    return .{ .body = std.json.Stringify.valueAlloc(allocator, .{
        .status = "registered",
        .model_name = req.model_name,
        .endpoint_id = req.endpoint_id,
        .region = req.region,
    }, .{}) catch
        \\{"status":"registered"}
    };
}

/// GET /qai/v1/admin/endpoints — list all dedicated endpoints
pub fn handleListEndpoints(
    _: *http.Server.Request,
    allocator: std.mem.Allocator,
    auth: ?*const types.AuthContext,
) Response {
    if (auth) |a| { if (a.account.role != .admin) return .{ .status = .forbidden, .body =
        \\{"error":"forbidden"}
    }; } else return .{ .status = .unauthorized, .body =
        \\{"error":"unauthorized"}
    };

    const endpoints = listEndpoints();
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);

    buf.appendSlice(allocator, "{\"endpoints\":[") catch return .{ .body = "[]" };
    for (endpoints, 0..) |ep, i| {
        if (i > 0) buf.append(allocator, ',') catch continue;
        const entry = std.fmt.allocPrint(allocator,
            \\{{"model_name":{f},"endpoint_id":{f},"region":{f},"display_name":{f},"active":{s}}}
        , .{ std.json.fmt(ep.model_name, .{}), std.json.fmt(ep.endpoint_id, .{}), std.json.fmt(ep.region, .{}), std.json.fmt(ep.display_name, .{}), if (ep.active) "true" else "false" }) catch continue;
        defer allocator.free(entry);
        buf.appendSlice(allocator, entry) catch continue;
    }
    buf.appendSlice(allocator, "]}") catch {};
    return .{ .body = buf.toOwnedSlice(allocator) catch "[]" };
}

/// DELETE /qai/v1/admin/endpoints/{model_name} — remove a dedicated endpoint
pub fn handleRemoveEndpoint(
    _: *http.Server.Request,
    allocator: std.mem.Allocator,
    auth: ?*const types.AuthContext,
    model_name: []const u8,
) Response {
    if (auth) |a| { if (a.account.role != .admin) return .{ .status = .forbidden, .body =
        \\{"error":"forbidden"}
    }; } else return .{ .status = .unauthorized, .body =
        \\{"error":"unauthorized"}
    };

    removeEndpoint(model_name);
    return .{ .body = std.fmt.allocPrint(allocator,
        \\{{"status":"removed","model_name":{f}}}
    , .{std.json.fmt(model_name, .{})}) catch
        \\{"status":"removed"}
    };
}

fn chatError(err: anyerror) Response {
    return switch (err) {
        error.EmptyBody => .{ .status = .bad_request, .body =
            \\{"error":"invalid_request","message":"Request body is empty"}
        },
        else => .{ .status = .bad_request, .body =
            \\{"error":"invalid_json","message":"Failed to parse request body"}
        },
    };
}

test "every Vertex address names the project it is given" {
    const a = std.testing.allocator;
    const ep: DedicatedEndpoint = .{ .model_name = "m", .endpoint_id = "42", .region = "europe-west4", .display_name = "" };
    const urls = [_][]u8{
        try buildGeminiUrl(a, "some-project", "gemini-x"),
        try buildMaasUrl(a, "some-project"),
        try buildDedicatedUrl(a, "some-project", ep),
        try buildMistralUrl(a, "some-project", "codestral-2"),
    };
    defer for (urls) |u| a.free(u);
    // The endpoint patterns at the top of this file.
    try std.testing.expectEqualStrings("https://us-central1-aiplatform.googleapis.com/v1/projects/some-project/locations/us-central1/publishers/google/models/gemini-x:generateContent", urls[0]);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1beta1/projects/some-project/locations/global/endpoints/openapi/chat/completions", urls[1]);
    try std.testing.expectEqualStrings("https://europe-west4-aiplatform.googleapis.com/v1/projects/some-project/locations/europe-west4/endpoints/42:predict", urls[2]);
    try std.testing.expectEqualStrings("https://europe-west4-aiplatform.googleapis.com/v1/projects/some-project/locations/europe-west4/publishers/mistralai/models/codestral-2:rawPredict", urls[3]);
}

test "tool names, descriptions and the tool choice stay inside their strings" {
    const a = std.testing.allocator;
    const quoted = "say \"hi\" \\ \n";
    const req: VertexChatRequest = .{
        .model = "org/model",
        .system_prompt = quoted,
        .messages = &.{.{ .role = "user", .content = quoted }},
        .tools = &.{.{ .name = "a\",\"x\":\"b", .description = quoted, .input_schema = "{\"type\":\"object\"}" }},
        .tool_choice = "auto\"},\"max_tokens\":{\"",
    };
    const payload = try buildMaasPayload(a, req, 64, false);
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("org/model", root.get("model").?.string);
    for (root.get("messages").?.array.items) |m| try std.testing.expectEqualStrings(quoted, m.object.get("content").?.string);
    const function = root.get("tools").?.array.items[0].object.get("function").?.object;
    try std.testing.expectEqualStrings("a\",\"x\":\"b", function.get("name").?.string);
    try std.testing.expectEqualStrings(quoted, function.get("description").?.string);
    try std.testing.expectEqualStrings("object", function.get("parameters").?.object.get("type").?.string);
    try std.testing.expectEqualStrings(req.tool_choice.?, root.get("tool_choice").?.string);
    try std.testing.expectEqual(64, root.get("max_tokens").?.integer);
}

test "a tool schema that is not one JSON document is refused" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "{", "{}}}],\"max_tokens\":9,\"x\":[{\"y\":{\"z\":{}", "{} {}" }) |schema| {
        const req: VertexChatRequest = .{
            .model = "org/model",
            .messages = &.{.{ .role = "user", .content = "x" }},
            .tools = &.{.{ .name = "t", .input_schema = schema }},
        };
        if (buildMaasPayload(a, req, 64, false)) |payload| {
            a.free(payload);
            return error.SchemaAccepted;
        } else |err| try std.testing.expectEqual(error.InvalidToolSchema, err);
    }
}

test "the Gemini payload carries text exactly once escaped" {
    const a = std.testing.allocator;
    const quoted = "say \"hi\" \\ \n\x01é";
    const payload = try buildGeminiPayload(a, .{
        .model = "gemini-x",
        .system_prompt = quoted,
        .messages = &.{ .{ .role = "user", .content = quoted }, .{ .role = "assistant", .content = quoted } },
    }, 64);
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const contents = root.get("contents").?.array.items;
    try std.testing.expectEqualStrings("user", contents[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("model", contents[1].object.get("role").?.string);
    for (contents) |c| try std.testing.expectEqualStrings(quoted, c.object.get("parts").?.array.items[0].object.get("text").?.string);
    const sys = root.get("systemInstruction").?.object.get("parts").?.array.items[0].object;
    try std.testing.expectEqualStrings(quoted, sys.get("text").?.string);
}
