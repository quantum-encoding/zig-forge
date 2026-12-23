// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! The Responses API, as OpenAI and xAI serve it: request bodies, reply
//! parsing and the event stream.
//!
//! - https://developers.openai.com/api/reference/resources/responses/methods/create
//! - https://docs.grok.com/developers/rest-api-reference/inference/responses

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

pub const Flavour = enum {
    openai,
    xai,

    /// `AIResponse.metadata.provider`, and the tag on replayable turns.
    pub fn provider(self: Flavour) []const u8 {
        return switch (self) {
            .openai => "openai",
            .xai => "grok",
        };
    }
};

/// The request body (caller frees). An empty `prompt` with no attachments
/// adds nothing after `context`.
pub fn buildPayload(
    allocator: std.mem.Allocator,
    flavour: Flavour,
    prompt: []const u8,
    context: []const common.AIMessage,
    config: common.RequestConfig,
    stream: bool,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    const images = config.images orelse &.{};
    const files = config.file_ids orelse &.{};
    const attachments = images.len + files.len > 0;

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(config.model);

    // xAI refuses `instructions` next to `previous_response_id`.
    const system_in_input = flavour == .xai;
    if (config.system_prompt) |system| if (!system_in_input) {
        try jw.objectField("instructions");
        try jw.write(system);
    };

    try jw.objectField("input");
    if (context.len == 0 and !attachments and !(system_in_input and config.system_prompt != null)) {
        try jw.write(prompt);
    } else {
        try jw.beginArray();
        if (system_in_input) if (config.system_prompt) |system| try jw.write(.{ .role = "system", .content = system });
        for (context) |msg| try writeMessage(allocator, &jw, flavour, msg);
        if (attachments) {
            try writeAttachments(allocator, &jw, prompt, images, files);
        } else if (prompt.len > 0) {
            try jw.write(.{ .role = "user", .content = prompt });
        }
        try jw.endArray();
    }

    try writeTools(allocator, &jw, flavour, config);

    if (config.reasoning_effort) |effort| {
        try jw.objectField("reasoning");
        try jw.write(.{ .effort = effort.toString() });
    }
    try jw.objectField("max_output_tokens");
    try jw.write(config.max_tokens);
    if (flavour == .openai and config.verbosity != .medium) {
        try jw.objectField("text");
        try jw.write(.{ .verbosity = config.verbosity.toString() });
    }
    if (config.temperature != 1.0) {
        try jw.objectField("temperature");
        try jw.write(config.temperature);
    }
    if (config.top_p != 1.0) {
        try jw.objectField("top_p");
        try jw.write(config.top_p);
    }
    if (config.previous_response_id) |id| {
        try jw.objectField("previous_response_id");
        try jw.write(id);
    }
    if (config.store) |store| {
        try jw.objectField("store");
        try jw.write(store);
    }
    if (config.server_max_turns) |turns| if (flavour == .xai) {
        try jw.objectField("max_turns");
        try jw.write(turns);
    };
    if (config.parallel_tool_calls) |parallel| {
        try jw.objectField("parallel_tool_calls");
        try jw.write(parallel);
    }
    if (config.include) |include| if (include.len > 0) {
        try jw.objectField("include");
        try jw.write(include);
    };
    if (stream) {
        try jw.objectField("stream");
        try jw.write(true);
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

fn writeAttachments(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    prompt: []const u8,
    images: []const common.ImageInput,
    files: []const []const u8,
) !void {
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write("user");
    try jw.objectField("content");
    try jw.beginArray();
    if (prompt.len > 0) try jw.write(.{ .type = "input_text", .text = prompt });
    for (files) |id| try jw.write(.{ .type = "input_file", .file_id = id });
    for (images) |img| {
        const is_image = std.mem.startsWith(u8, img.media_type, "image/");
        if (img.url) |url| {
            if (is_image) {
                try jw.write(.{ .type = "input_image", .image_url = url });
            } else {
                try jw.write(.{ .type = "input_file", .file_url = url });
            }
            continue;
        }
        const data = try img.toImageUrl(allocator);
        defer allocator.free(data);
        if (is_image) {
            try jw.write(.{ .type = "input_image", .image_url = data });
        } else {
            try jw.write(.{ .type = "input_file", .filename = "attachment", .file_data = data });
        }
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeMessage(allocator: std.mem.Allocator, jw: *std.json.Stringify, flavour: Flavour, msg: common.AIMessage) !void {
    if (msg.replay(flavour.provider())) |json| return common.writeJsonElements(allocator, jw, json);
    if (msg.tool_calls != null and msg.tool_calls.?.len > 0) {
        if (msg.content.len > 0) try jw.write(.{ .role = "assistant", .content = msg.content });
        for (msg.tool_calls.?) |call| {
            // `arguments` is JSON text inside a JSON string. Refuse what is
            // not one object rather than send the model garbage.
            try checkObject(allocator, call.arguments);
            const arguments = if (std.mem.trim(u8, call.arguments, " \t\r\n").len == 0) "{}" else call.arguments;
            try jw.write(.{ .type = "function_call", .call_id = call.id, .name = call.name, .arguments = arguments });
        }
        return;
    }
    if (msg.tool_results != null and msg.tool_results.?.len > 0) {
        // The API has no error flag on a result; its text has to say so.
        for (msg.tool_results.?) |result| try jw.write(.{ .type = "function_call_output", .call_id = result.tool_call_id, .output = result.content });
        if (msg.content.len > 0) try jw.write(.{ .role = "user", .content = msg.content });
        return;
    }
    try jw.write(.{ .role = if (msg.role == .tool) "user" else msg.role.toString(), .content = msg.content });
}

fn checkObject(allocator: std.mem.Allocator, text: []const u8) !void {
    var discard_buffer: [64]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_buffer);
    var jw: std.json.Stringify = .{ .writer = &discard.writer };
    try common.writeJsonObject(allocator, &jw, text);
}

fn writeTools(allocator: std.mem.Allocator, jw: *std.json.Stringify, flavour: Flavour, config: common.RequestConfig) !void {
    const functions = config.tools orelse &.{};
    const server = config.server_tools orelse &.{};
    const mcp = config.mcp_tools orelse &.{};
    const collections = config.collection_ids orelse &.{};
    if (functions.len + server.len + mcp.len + collections.len == 0) return;

    try jw.objectField("tools");
    try jw.beginArray();
    for (server) |tool| switch (tool) {
        .web_search => try jw.write(.{ .type = "web_search" }),
        .code_interpreter => switch (flavour) {
            .xai => try jw.write(.{ .type = "code_interpreter" }),
            .openai => try jw.write(.{ .type = "code_interpreter", .container = .{ .type = "auto" } }),
        },
        .x_search => {
            if (flavour != .xai) return common.AIError.InvalidRequest;
            try jw.write(.{ .type = "x_search" });
        },
        .google_search, .url_context, .google_maps => return common.AIError.InvalidRequest,
    };
    for (functions) |tool| {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("function");
        try jw.objectField("name");
        try jw.write(tool.name);
        try jw.objectField("description");
        try jw.write(tool.description);
        // Caller-supplied JSON text: parsed and re-emitted, never spliced.
        try jw.objectField("parameters");
        try common.writeJsonObject(allocator, jw, tool.input_schema);
        if (flavour == .openai) {
            // Required by the API. Strict mode refuses schemas with optional
            // properties, which callers' schemas have.
            try jw.objectField("strict");
            try jw.write(false);
        }
        try jw.endObject();
    }
    for (mcp) |server_config| {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("mcp");
        try jw.objectField("server_url");
        try jw.write(server_config.server_url);
        // Required by both APIs.
        try jw.objectField("server_label");
        try jw.write(server_config.server_label orelse "mcp");
        if (server_config.server_description) |text| {
            try jw.objectField("server_description");
            try jw.write(text);
        }
        if (server_config.authorization) |token| {
            try jw.objectField("authorization");
            try jw.write(token);
        }
        if (server_config.allowed_tool_names) |names| {
            try jw.objectField("allowed_tools");
            try jw.write(names);
        }
        try jw.endObject();
    }
    if (collections.len > 0) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("file_search");
        try jw.objectField("vector_store_ids");
        try jw.write(collections);
        if (config.collection_max_results != 10) {
            try jw.objectField("max_num_results");
            try jw.write(config.collection_max_results);
        }
        try jw.endObject();
    }
    try jw.endArray();

    const choice = config.tool_choice orelse return;
    try jw.objectField("tool_choice");
    switch (choice) {
        .auto, .required, .none => try jw.write(@tagName(choice)),
        .validated => try jw.write("required"),
        .function => try jw.write(.{
            .type = "function",
            .name = config.tool_choice_function orelse return common.AIError.InvalidRequest,
        }),
    }
}

// ---------------------------------------------------------------------------
// Reply
// ---------------------------------------------------------------------------

fn readUsage(response: std.json.ObjectMap) common.UsageStats {
    const usage = common.jsonGetObject(response, "usage") orelse return .{};
    var out: common.UsageStats = .{
        .input_tokens = common.jsonGetU32(usage, "input_tokens") orelse 0,
        .output_tokens = common.jsonGetU32(usage, "output_tokens") orelse 0,
    };
    // xAI's `output_tokens` can leave reasoning out while `total_tokens`
    // counts it, and it is billed as output.
    if (common.jsonGetU32(usage, "total_tokens")) |total| out.output_tokens = @max(out.output_tokens, total -| out.input_tokens);
    if (common.jsonGetObject(usage, "input_tokens_details")) |details| {
        out.cache_read_tokens = common.jsonGetU32(details, "cached_tokens") orelse 0;
        out.cache_creation_tokens = common.jsonGetU32(details, "cache_write_tokens") orelse 0;
    }
    if (common.jsonGetObject(usage, "output_tokens_details")) |details| {
        out.reasoning_tokens = common.jsonGetU32(details, "reasoning_tokens") orelse 0;
    }
    return out;
}

/// `status`, or for an incomplete response the reason it stopped.
fn stopReason(response: std.json.ObjectMap) ?[]const u8 {
    const status = common.jsonGetString(response, "status") orelse return null;
    if (std.mem.eql(u8, status, "incomplete")) {
        if (common.jsonGetObject(response, "incomplete_details")) |details| {
            if (common.jsonGetString(details, "reason")) |reason| return reason;
        }
    }
    return status;
}

/// Whether an output item says something the portable fields do not.
fn needsReplay(item: std.json.ObjectMap) bool {
    const kind = common.jsonGetString(item, "type") orelse return false;
    return !std.mem.eql(u8, kind, "message") and !std.mem.eql(u8, kind, "function_call");
}

/// Append the text of a `message` item. A refusal is what the model said.
fn appendText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), item: std.json.ObjectMap) !bool {
    var refused = false;
    for (common.jsonGetArray(item, "content") orelse return false) |value| {
        const part = common.jsonObject(value) orelse continue;
        const kind = common.jsonGetString(part, "type") orelse continue;
        if (std.mem.eql(u8, kind, "output_text")) {
            try out.appendSlice(allocator, common.jsonGetString(part, "text") orelse continue);
        } else if (std.mem.eql(u8, kind, "refusal")) {
            try out.appendSlice(allocator, common.jsonGetString(part, "refusal") orelse continue);
            refused = true;
        }
    }
    return refused;
}

/// Parse a response object. `output` items other than text and function
/// calls (reasoning, server-side tool calls) are kept for replay only.
pub fn parseReply(allocator: std.mem.Allocator, root: std.json.ObjectMap) !exchange.Reply {
    if (common.jsonGetString(root, "status")) |status| {
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled")) return common.AIError.ApiRequestFailed;
    }
    const output = common.jsonGetArray(root, "output") orelse return common.AIError.InvalidResponse;
    var reply: exchange.Reply = .{ .allocator = allocator, .usage = readUsage(root) };
    errdefer reply.deinit();
    if (common.jsonGetString(root, "id")) |id| try reply.setId(id);
    if (stopReason(root)) |reason| try reply.setStopReason(reason);

    var replay = false;
    for (output) |value| {
        const item = common.jsonObject(value) orelse continue;
        const kind = common.jsonGetString(item, "type") orelse continue;
        if (needsReplay(item)) replay = true;
        if (std.mem.eql(u8, kind, "message")) {
            if (try appendText(allocator, &reply.text, item)) try reply.setStopReason("refusal");
        } else if (std.mem.eql(u8, kind, "function_call")) {
            const call_id = common.jsonGetString(item, "call_id") orelse continue;
            const name = common.jsonGetString(item, "name") orelse continue;
            const arguments = common.jsonGetString(item, "arguments") orelse continue;
            try reply.addToolCall(call_id, name, arguments);
        }
    }
    const incomplete = if (common.jsonGetString(root, "status")) |s| std.mem.eql(u8, s, "incomplete") else false;
    if (reply.text.items.len == 0 and reply.tool_calls.items.len == 0 and !incomplete) return common.AIError.InvalidResponse;
    if (replay) reply.provider_content = try exchange.jsonText(allocator, root.get("output").?);
    return reply;
}

// ---------------------------------------------------------------------------
// Stream
// ---------------------------------------------------------------------------

/// Turns a Responses event stream into `StreamEvent`s.
pub const StreamReader = struct {
    state: exchange.StreamState,
    flavour: Flavour,
    arena: std.heap.ArenaAllocator,
    /// Finished output items, for replay.
    items: std.ArrayList(std.json.Value) = .empty,
    /// Output indices whose text or arguments have arrived as deltas.
    streamed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Output indices announced as function calls.
    calls: std.AutoHashMapUnmanaged(u32, void) = .empty,
    refused: bool = false,
    error_body: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, flavour: Flavour, callback: common.StreamEventCallback, context: ?*anyopaque) StreamReader {
        return .{
            .state = .{ .callback = callback, .context = context },
            .flavour = flavour,
            .arena = .init(allocator),
        };
    }

    pub fn deinit(self: *StreamReader) void {
        self.arena.deinit();
    }

    pub fn onEvent(event: HttpClient.SseEvent, raw: ?*anyopaque) bool {
        const self: *StreamReader = @ptrCast(@alignCast(raw orelse return false));
        if (event.done) {
            // The [DONE] sentinel: the server says the stream is whole.
            if (!self.state.ended) self.end(null) catch return self.state.fail(common.AIError.OutOfMemory);
            return false;
        }
        return self.handle(event.data) catch self.state.fail(common.AIError.OutOfMemory);
    }

    /// Unknown events, and known ones with a field missing or mistyped, are
    /// skipped.
    fn handle(self: *StreamReader, data: []const u8) error{OutOfMemory}!bool {
        const a = self.arena.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return true,
        };
        const obj = common.jsonObject(value) orelse return true;
        const kind = common.jsonGetString(obj, "type") orelse return true;
        const index = common.jsonGetU32(obj, "output_index") orelse 0;

        if (std.mem.eql(u8, kind, "response.output_text.delta") or std.mem.eql(u8, kind, "response.refusal.delta")) {
            const text = common.jsonGetString(obj, "delta") orelse return true;
            if (std.mem.eql(u8, kind, "response.refusal.delta")) self.refused = true;
            try self.streamed.put(a, index, {});
            return self.state.emit(.{ .text_delta = .{ .index = index, .text = text } });
        }
        if (std.mem.eql(u8, kind, "response.output_item.added")) {
            const item = common.jsonGetObject(obj, "item") orelse return true;
            return self.startCall(index, item);
        }
        if (std.mem.eql(u8, kind, "response.function_call_arguments.delta")) {
            const partial = common.jsonGetString(obj, "delta") orelse return true;
            try self.streamed.put(a, index, {});
            return self.state.emit(.{ .tool_input_delta = .{ .index = index, .partial_json = partial } });
        }
        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            const item = common.jsonGetObject(obj, "item") orelse return true;
            try self.items.append(a, .{ .object = item });
            return self.finishItem(index, item);
        }
        if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            try self.end(common.jsonGetObject(obj, "response"));
            return false;
        }
        if (std.mem.eql(u8, kind, "response.failed") or std.mem.eql(u8, kind, "error")) {
            self.error_body = try a.dupe(u8, data);
            const response = common.jsonGetObject(obj, "response");
            const details = if (response) |r| common.jsonGetObject(r, "error") else obj;
            const code = if (details) |d| common.jsonGetString(d, "code") orelse "" else "";
            return self.state.fail(if (std.mem.eql(u8, code, "rate_limit_exceeded"))
                common.AIError.RateLimitExceeded
            else if (std.mem.eql(u8, code, "insufficient_quota"))
                common.AIError.QuotaExceeded
            else
                common.AIError.ApiRequestFailed);
        }
        return true;
    }

    fn startCall(self: *StreamReader, index: u32, item: std.json.ObjectMap) error{OutOfMemory}!bool {
        const kind = common.jsonGetString(item, "type") orelse return true;
        if (!std.mem.eql(u8, kind, "function_call") or self.calls.contains(index)) return true;
        const call_id = common.jsonGetString(item, "call_id") orelse return true;
        const name = common.jsonGetString(item, "name") orelse return true;
        try self.calls.put(self.arena.allocator(), index, {});
        return self.state.emit(.{ .tool_use_start = .{ .index = index, .id = call_id, .name = name } });
    }

    /// A finished item repeats everything in it. A server may send short
    /// calls and texts only here, with no deltas before.
    fn finishItem(self: *StreamReader, index: u32, item: std.json.ObjectMap) error{OutOfMemory}!bool {
        const kind = common.jsonGetString(item, "type") orelse return true;
        const is_call = std.mem.eql(u8, kind, "function_call");
        if (!is_call and !std.mem.eql(u8, kind, "message")) return true;
        if (is_call and !try self.startCall(index, item)) return false;
        if (is_call and !self.calls.contains(index)) return true;
        if (!self.streamed.contains(index)) {
            if (is_call) {
                if (common.jsonGetString(item, "arguments")) |arguments| {
                    if (!self.state.emit(.{ .tool_input_delta = .{ .index = index, .partial_json = arguments } })) return false;
                }
            } else {
                var text: std.ArrayList(u8) = .empty;
                if (try appendText(self.arena.allocator(), &text, item)) self.refused = true;
                if (text.items.len > 0 and !self.state.emit(.{ .text_delta = .{ .index = index, .text = text.items } })) return false;
            }
        }
        return self.state.emit(.{ .block_stop = .{ .index = index } });
    }

    /// The server closed the stream without the closing event.
    pub fn finish(_: *StreamReader) void {}

    fn end(self: *StreamReader, response: ?std.json.ObjectMap) error{OutOfMemory}!void {
        self.state.ended = true;
        const usage: common.UsageStats = if (response) |r| readUsage(r) else .{};
        var replay = false;
        for (self.items.items) |item| {
            if (needsReplay(item.object)) replay = true;
        }
        _ = self.state.emit(.{ .message_stop = .{
            .stop_reason = if (self.refused) "refusal" else if (response) |r| stopReason(r) else null,
            .input_tokens = usage.input_tokens,
            .output_tokens = usage.output_tokens,
            .usage = usage,
            .provider = self.flavour.provider(),
            .provider_content = if (replay) try exchange.jsonText(self.arena.allocator(), self.items.items) else null,
        } });
    }
};
