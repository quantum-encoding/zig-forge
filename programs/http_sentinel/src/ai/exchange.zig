// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! What every provider client shares around its wire format: sending a JSON
//! request, turning an error response into an `AIError`, driving an event
//! stream to a definite end, and assembling an `AIResponse`.

const std = @import("std");
const common = @import("common.zig");
const HttpClient = @import("../http_client.zig").HttpClient;

/// POST `payload` and return the 200 response body (caller frees). Any other
/// status is an `AIError`, with the body kept in `last_sse_error_body`.
pub fn postJson(
    http: *HttpClient,
    config: common.RequestConfig,
    url: []const u8,
    headers: []const std.http.Header,
    payload: []const u8,
) ![]u8 {
    var response = try http.postWithOptions(url, headers, payload, .{ .timeout_ns = config.timeout_ms *| std.time.ns_per_ms });
    if (response.status == .ok) return response.body;
    defer response.deinit();
    return failure(http, response.status, response.body);
}

/// Keep `body` for the caller and return the error it stands for.
pub fn failure(http: *HttpClient, status: std.http.Status, body: []const u8) common.AIError {
    http.captureError(body);
    return errorFromResponse(status, body);
}

pub fn errorFromResponse(status: std.http.Status, body: []const u8) common.AIError {
    return switch (@intFromEnum(status)) {
        400, 422 => common.parseApiError(body),
        401, 403 => common.AIError.AuthenticationFailed,
        402 => common.AIError.QuotaExceeded,
        404 => if (std.mem.indexOf(u8, body, "model") != null) common.AIError.InvalidModel else common.AIError.ApiRequestFailed,
        408, 504 => common.AIError.RequestTimeout,
        429 => if (std.mem.indexOf(u8, body, "insufficient_quota") != null) common.AIError.QuotaExceeded else common.AIError.RateLimitExceeded,
        503, 529 => common.AIError.ServiceUnavailable,
        else => common.AIError.ApiRequestFailed,
    };
}

/// State common to every stream reader.
pub const StreamState = struct {
    callback: common.StreamEventCallback,
    context: ?*anyopaque,
    /// The callback asked to stop.
    aborted: bool = false,
    /// The stream reported an error, or memory ran out.
    failed: ?common.AIError = null,
    /// The message ended the way the protocol says it does.
    ended: bool = false,

    pub fn emit(self: *StreamState, event: common.StreamEvent) bool {
        if (self.callback(event, self.context)) return true;
        self.aborted = true;
        return false;
    }

    pub fn fail(self: *StreamState, err: common.AIError) bool {
        self.failed = err;
        return false;
    }
};

/// POST `payload` and feed the event stream to `reader`, which has a `state:
/// StreamState`, an `onEvent` SSE callback and `finish() void`, called when the
/// server closed the stream. A stream that stops before its message ended is
/// `error.StreamInterrupted`, so a cut reply is never taken for a whole one.
pub fn streamEvents(
    http: *HttpClient,
    config: common.RequestConfig,
    url: []const u8,
    headers: []const std.http.Header,
    payload: []const u8,
    reader: anytype,
) !void {
    const saved = http.request_timeout_ns;
    defer http.request_timeout_ns = saved;
    if (config.timeout_ms != 0) http.request_timeout_ns = config.timeout_ms *| std.time.ns_per_ms;

    const Reader = @TypeOf(reader.*);
    const status = try http.postSseStream(url, headers, payload, Reader.onEvent, reader);
    if (@intFromEnum(status) >= 400) return errorFromResponse(status, http.last_sse_error_body orelse "");
    const state: *StreamState = &reader.state;
    if (state.failed == null and !state.aborted and !state.ended) reader.finish();
    if (state.failed) |err| {
        if (reader.error_body) |body| http.captureError(body);
        return err;
    }
    if (!state.aborted and !state.ended) return common.AIError.StreamInterrupted;
}

/// Adapts a text-only `StreamCallback` to the event stream.
pub const TextOnly = struct {
    callback: common.StreamCallback,
    context: ?*anyopaque,

    pub fn onEvent(event: common.StreamEvent, raw: ?*anyopaque) bool {
        const self: *TextOnly = @ptrCast(@alignCast(raw orelse return false));
        return switch (event) {
            .text_delta => |d| self.callback(d.text, self.context),
            else => true,
        };
    }
};

/// A reply under construction. Everything it holds is owned.
pub const Reply = struct {
    allocator: std.mem.Allocator,
    id: ?[]u8 = null,
    text: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(common.ToolCall) = .empty,
    usage: common.UsageStats = .{},
    stop_reason: ?[]u8 = null,
    /// See `AIMessage.provider_content`.
    provider_content: ?[]u8 = null,

    pub fn deinit(self: *Reply) void {
        if (self.id) |s| self.allocator.free(s);
        self.text.deinit(self.allocator);
        for (self.tool_calls.items) |*call| call.deinit();
        self.tool_calls.deinit(self.allocator);
        if (self.stop_reason) |s| self.allocator.free(s);
        if (self.provider_content) |s| self.allocator.free(s);
    }

    pub fn setId(self: *Reply, id: []const u8) !void {
        const copy = try self.allocator.dupe(u8, id);
        if (self.id) |old| self.allocator.free(old);
        self.id = copy;
    }

    pub fn setStopReason(self: *Reply, reason: []const u8) !void {
        const copy = try self.allocator.dupe(u8, reason);
        if (self.stop_reason) |old| self.allocator.free(old);
        self.stop_reason = copy;
    }

    pub fn addToolCall(self: *Reply, id: []const u8, name: []const u8, arguments: []const u8) !void {
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const arguments_copy = try self.allocator.dupe(u8, arguments);
        errdefer self.allocator.free(arguments_copy);
        try self.tool_calls.append(self.allocator, .{
            .id = id_copy,
            .name = name_copy,
            .arguments = arguments_copy,
            .allocator = self.allocator,
        });
    }

    /// Move everything into an `AIResponse`. The reply is empty afterwards
    /// and may still be deinitialised.
    pub fn finish(self: *Reply, io: std.Io, started: std.Io.Timestamp, model: []const u8, provider: []const u8) !common.AIResponse {
        const gpa = self.allocator;
        if (self.id == null) self.id = try common.generateId(gpa, io);
        const model_copy = try gpa.dupe(u8, model);
        errdefer gpa.free(model_copy);
        const provider_copy = try gpa.dupe(u8, provider);
        errdefer gpa.free(provider_copy);
        var content: ?common.ProviderContent = null;
        if (self.provider_content) |json| content = .{ .provider = try gpa.dupe(u8, provider), .json = json };
        errdefer if (content) |c| gpa.free(c.provider);
        const text = try self.text.toOwnedSlice(gpa);
        errdefer gpa.free(text);
        const calls: ?[]common.ToolCall = if (self.tool_calls.items.len > 0) try self.tool_calls.toOwnedSlice(gpa) else null;

        const response: common.AIResponse = .{
            .message = .{
                .id = self.id.?,
                .role = .assistant,
                .content = text,
                .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
                .tool_calls = calls,
                .provider_content = content,
                .allocator = gpa,
            },
            .usage = self.usage,
            .metadata = .{
                .model = model_copy,
                .provider = provider_copy,
                .execution_time_ms = @intCast(@max(0, started.untilNow(io, .awake).toMilliseconds())),
                .stop_reason = self.stop_reason,
                .allocator = gpa,
            },
            .allocator = gpa,
        };
        self.id = null;
        self.stop_reason = null;
        self.provider_content = null;
        return response;
    }
};

/// Why a piece of a reply cannot be kept.
pub const ReadError = error{ OutOfMemory, InvalidResponse };

/// `value` as compact JSON text. Parsed JSON that nests deeper than
/// `common.max_json_depth` is `InvalidResponse`.
pub fn jsonText(allocator: std.mem.Allocator, value: anytype) ReadError![]u8 {
    const too_deep = switch (@TypeOf(value)) {
        std.json.Value => common.nestsTooDeep(&.{value}),
        []std.json.Value, []const std.json.Value => common.nestsTooDeep(value),
        else => false,
    };
    if (too_deep) return error.InvalidResponse;
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

/// Parse a response body whose top level must be an object.
pub fn parseObject(allocator: std.mem.Allocator, body: []const u8) common.AIError!std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| return switch (err) {
        error.OutOfMemory => common.AIError.OutOfMemory,
        else => common.AIError.InvalidResponse,
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return common.AIError.InvalidResponse;
    }
    return parsed;
}

test "errorFromResponse: every status of the providers' error tables has a definite meaning" {
    // https://platform.claude.com/docs/en/api/errors,
    // https://developers.openai.com/api/docs/guides/error-codes
    const Case = struct { status: u10, body: []const u8 = "", want: common.AIError };
    const cases = [_]Case{
        .{ .status = 400, .body = "{\"error\":{\"type\":\"invalid_request_error\"}}", .want = error.InvalidRequest },
        .{ .status = 401, .want = error.AuthenticationFailed },
        .{ .status = 402, .want = error.QuotaExceeded },
        .{ .status = 403, .want = error.AuthenticationFailed },
        .{ .status = 404, .body = "{\"error\":{\"type\":\"not_found_error\",\"message\":\"model: claude-nope\"}}", .want = error.InvalidModel },
        .{ .status = 429, .body = "{\"error\":{\"code\":\"rate_limit_exceeded\"}}", .want = error.RateLimitExceeded },
        .{ .status = 429, .body = "{\"error\":{\"code\":\"insufficient_quota\"}}", .want = error.QuotaExceeded },
        .{ .status = 500, .want = error.ApiRequestFailed },
        .{ .status = 503, .want = error.ServiceUnavailable },
        .{ .status = 504, .want = error.RequestTimeout },
        .{ .status = 529, .want = error.ServiceUnavailable },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, errorFromResponse(@enumFromInt(c.status), c.body));
}

test "jsonText: 100,000 levels are an error on a small stack, and parsing them needs no more" {
    const Try = struct {
        fn run(result: *anyerror!void) void {
            result.* = check();
        }
        fn check() !void {
            const gpa = std.heap.smp_allocator;
            for ([_][2][]const u8{ .{ "[", "]" }, .{ "{\"a\":[", "]}" } }) |pair| {
                var body: std.ArrayList(u8) = .empty;
                defer body.deinit(gpa);
                try body.appendSlice(gpa, "{\"a\":");
                for (0..100_000) |_| try body.appendSlice(gpa, pair[0]);
                for (0..100_000) |_| try body.appendSlice(gpa, pair[1]);
                try body.append(gpa, '}');
                const parsed = try parseObject(gpa, body.items);
                defer parsed.deinit();
                try std.testing.expectError(error.InvalidResponse, jsonText(gpa, parsed.value));
            }
        }
    };
    var result: anyerror!void = error.NotRun;
    const thread = try std.Thread.spawn(.{ .stack_size = 512 << 10 }, Try.run, .{&result});
    thread.join();
    try result;
}
