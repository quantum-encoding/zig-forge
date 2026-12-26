// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Gemini Batch API client
//! https://ai.google.dev/api/generate-content#method:-models.batchgeneratecontent
//!
//! Endpoints:
//!   POST   /v1beta/models/{model}:batchGenerateContent — Create batch
//!   GET    /v1beta/{batch_name}                        — Get status
//!   POST   /v1beta/{batch_name}:cancel                 — Cancel batch
//!   GET    /v1beta/batches                             — List batches

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const GEMINI_API = "https://generativelanguage.googleapis.com/v1beta";
pub const DEFAULT_MODEL = @import("../config.zig").Defaults.google_default;

/// Create a new Gemini batch. Returns BatchInfo with the batch name.
pub fn create(allocator: Allocator, api_key: []const u8, model: []const u8, rows: []const types.BatchInputRow, config: types.BatchCreateConfig) !types.BatchInfo {
    const payload = try buildBatchPayload(allocator, rows, config);
    defer allocator.free(payload);
    return createFromPayload(allocator, api_key, payload, model);
}

/// Create a Gemini batch from a pre-built JSON payload, in Gemini's own format.
pub fn createFromPayload(allocator: Allocator, api_key: []const u8, payload: []const u8, model: []const u8) !types.BatchInfo {
    const name = if (model.len > 0) model else DEFAULT_MODEL;
    return infoOf(allocator, try service(&headers(api_key)).callFor(allocator, GEMINI_API ++ "/models", name, ":batchGenerateContent", payload));
}

/// Get the current status of a Gemini batch.
pub fn getStatus(allocator: Allocator, api_key: []const u8, batch_name: []const u8) !types.BatchInfo {
    return infoOf(allocator, try service(&headers(api_key)).callFor(allocator, GEMINI_API, batch_name, "", null));
}

/// The results are in the reply that has the status.
pub fn getResults(allocator: Allocator, api_key: []const u8, batch_name: []const u8) ![]types.BatchResultItem {
    const parsed = try service(&headers(api_key)).callFor(allocator, GEMINI_API, batch_name, "", null);
    defer parsed.deinit();
    const info = readInfo(parsed.value) orelse return error.ParseError;
    if (info.status != .ended) return error.ResultsNotReady;
    return readResults(allocator, parsed.value);
}

/// Cancel an in-progress Gemini batch.
pub fn cancel(allocator: Allocator, api_key: []const u8, batch_name: []const u8) !types.BatchInfo {
    return infoOf(allocator, try service(&headers(api_key)).callFor(allocator, GEMINI_API, batch_name, ":cancel", ""));
}

/// List recent Gemini batches.
pub fn listBatches(allocator: Allocator, api_key: []const u8, limit: u32) ![]types.BatchInfo {
    const url = try std.fmt.allocPrint(allocator, "{s}/batches?pageSize={d}", .{ GEMINI_API, limit });
    defer allocator.free(url);
    const parsed = try service(&headers(api_key)).call(allocator, url, null);
    defer parsed.deinit();
    return api.list(allocator, reply.list(parsed.value, .{"batches"}), .gemini, readInfo);
}

const Part = struct { text: []const u8 };
const Content = struct { parts: []const Part };

/// Build the JSON payload for Gemini batch creation from parsed input rows.
pub fn buildBatchPayload(allocator: Allocator, rows: []const types.BatchInputRow, config: types.BatchCreateConfig) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try jw.beginObject();
    try jw.objectField("batch");
    try jw.beginObject();
    try jw.objectField("displayName");
    try jw.write("zig-ai-batch");
    try jw.objectField("inputConfig");
    try jw.beginObject();
    try jw.objectField("requests");
    try jw.beginObject();
    try jw.objectField("requests");
    try jw.beginArray();
    for (rows, 0..) |row, i| {
        const max_tokens = row.max_tokens orelse config.max_tokens;
        const system = row.system_prompt orelse config.system_prompt;
        var buf: [32]u8 = undefined;
        try jw.write(.{
            .request = .{
                .contents = &[_]Content{.{ .parts = &.{.{ .text = row.prompt }} }},
                .systemInstruction = @as(?Content, if (system) |s| .{ .parts = &.{.{ .text = s }} } else null),
                .generationConfig = .{ .maxOutputTokens = max_tokens, .temperature = api.Temperature.of(row, config) },
            },
            .metadata = .{ .key = try api.rowId(&buf, row, i) },
        });
    }
    try jw.endArray();
    for (0..4) |_| try jw.endObject();
    return out.toOwnedSlice();
}

fn service(h: []const std.http.Header) api.Service {
    return .{ .name = "Gemini", .headers = h };
}

fn headers(api_key: []const u8) [2]std.http.Header {
    return .{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
    };
}

fn infoOf(allocator: Allocator, parsed: api.Json) !types.BatchInfo {
    defer parsed.deinit();
    return (readInfo(parsed.value) orelse return error.ParseError).own(allocator, .gemini);
}

fn readInfo(v: Value) ?api.Info {
    const name = reply.text(v, .{"name"}) orelse return null;
    const state = reply.text(v, .{"state"}) orelse reply.text(v, .{ "metadata", "state" }) orelse "JOB_STATE_PENDING";
    const n = reply.count(v, .{ "metadata", "totalRequestCount" });
    var info: api.Info = .{
        .id = name,
        .status = .in_progress,
        .counts = .{ .processing = n },
        .created_at = reply.text(v, .{"createTime"}),
        .expires_at = reply.text(v, .{"expireTime"}),
        .ended_at = reply.text(v, .{"updateTime"}),
        .raw_status = state,
    };
    // The number of requests isn't always there; an end has at least one.
    const ended: types.RequestCounts = if (is(state, "SUCCEEDED"))
        .{ .succeeded = @max(n, 1) }
    else if (is(state, "FAILED"))
        .{ .errored = @max(n, 1) }
    else if (is(state, "CANCELLED"))
        .{ .canceled = @max(n, 1) }
    else if (is(state, "EXPIRED"))
        .{ .expired = @max(n, 1) }
    else {
        if (is(state, "CANCELLING")) info.status = .canceling;
        if (reply.isTrue(v, .{"done"})) info.status = .ended;
        return info;
    };
    info.status = .ended;
    info.counts = ended;
    return info;
}

fn is(state: []const u8, end: []const u8) bool {
    return std.mem.startsWith(u8, state, "JOB_STATE_") and std.mem.eql(u8, state["JOB_STATE_".len..], end);
}

fn readResults(allocator: Allocator, root: Value) ![]types.BatchResultItem {
    const items = found: {
        inline for (.{ .{ "response", "inlinedResponses" }, .{"inlinedResponses"}, .{"responses"} }) |path| {
            if (reply.at(root, path)) |v| break :found if (v == .array) v.array.items else return error.ParseError;
        }
        return error.ResultsNotReady;
    };
    var results: api.Results = .{};
    errdefer results.deinit(allocator);
    for (items) |entry| {
        var r: api.Result = .{ .id = reply.text(entry, .{ "metadata", "key" }) };
        const response = reply.at(entry, .{"response"}) orelse .null;
        if (response == .object) r.status = .succeeded;
        const content = try api.joinTexts(allocator, reply.list(response, .{ "candidates", 0, "content", "parts" }));
        defer if (content) |c| allocator.free(c);
        r.content = content;
        r.model = reply.text(response, .{"modelVersion"});
        r.stop_reason = reply.text(response, .{ "candidates", 0, "finishReason" });
        r.input_tokens = reply.count(response, .{ "usageMetadata", "promptTokenCount" });
        r.output_tokens = reply.count(response, .{ "usageMetadata", "candidatesTokenCount" });
        var code: [16]u8 = undefined;
        if (reply.at(entry, .{"error"})) |e| if (e == .object) {
            r.status = .errored;
            r.error_message = reply.text(e, .{"message"});
            r.error_type = try std.fmt.bufPrint(&code, "{d}", .{reply.count(e, .{"code"})});
        };
        try results.add(allocator, r);
    }
    return results.items.toOwnedSlice(allocator);
}

test "a batch's requests and results" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    const rows = [_]types.BatchInputRow{.{ .prompt = odd, .custom_id = odd, .system_prompt = odd, .allocator = a }};
    const payload = try buildBatchPayload(a, &rows, .{ .max_tokens = 5, .temperature = 0.5 });
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(Value, a, payload, .{});
    defer parsed.deinit();
    const one = reply.at(parsed.value, .{ "batch", "inputConfig", "requests", "requests", 0 }).?;
    try std.testing.expectEqualStrings(odd, reply.text(one, .{ "metadata", "key" }).?);
    try std.testing.expectEqualStrings(odd, reply.text(one, .{ "request", "contents", 0, "parts", 0, "text" }).?);
    try std.testing.expectEqualStrings(odd, reply.text(one, .{ "request", "systemInstruction", "parts", 0, "text" }).?);
    try std.testing.expectEqual(5, reply.count(one, .{ "request", "generationConfig", "maxOutputTokens" }));

    const done = try std.json.parseFromSlice(Value, a,
        \\{"name":"batches/1","metadata":{"state":"JOB_STATE_SUCCEEDED","totalRequestCount":3},"response":{"inlinedResponses":[
        \\{"metadata":{"key":"k"},"response":{"candidates":[{"content":{"parts":[{"text":"x"}]}}],"usageMetadata":{"promptTokenCount":-1}}},7,
        \\{"error":{"code":99999999999999999,"message":"m"}}]}}
    , .{});
    defer done.deinit();
    const info = readInfo(done.value).?;
    try std.testing.expectEqual(3, info.counts.succeeded);
    try std.testing.expectEqual(.ended, info.status);
    const r = try readResults(a, done.value);
    defer {
        for (r) |*i| i.deinit();
        a.free(r);
    }
    try std.testing.expectEqual(3, r.len);
    try std.testing.expectEqualStrings("x", r[0].content.?);
    try std.testing.expectEqual(.errored, r[1].result_type);
    try std.testing.expectEqualStrings("m", r[2].error_message.?);
}
