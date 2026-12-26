// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! OpenAI Batch API client (text + image)
//! https://platform.openai.com/docs/guides/batch
//!
//! Workflow (two-step creation):
//!   1. Upload JSONL file via POST /v1/files (multipart, purpose=batch)
//!   2. Create batch via POST /v1/batches with {input_file_id, endpoint, completion_window}
//!
//! Endpoints:
//!   POST   /v1/files                      — Upload batch input file
//!   POST   /v1/batches                    — Create batch
//!   GET    /v1/batches/{batch_id}         — Get status
//!   POST   /v1/batches/{batch_id}/cancel  — Cancel batch
//!   GET    /v1/batches?limit=N            — List batches
//!   GET    /v1/files/{file_id}/content    — Download results

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const multipart = @import("http-sentinel").multipart;
const random = @import("../random.zig");

const OPENAI_API = "https://api.openai.com/v1";
const FILES_API = OPENAI_API ++ "/files";
const BATCHES_API = OPENAI_API ++ "/batches";
pub const DEFAULT_MODEL = @import("../config.zig").Defaults.openai_small;

/// Create a new OpenAI batch from input rows: uploads them as a JSONL file, then creates
/// the batch.
pub fn create(allocator: Allocator, api_key: []const u8, model: []const u8, rows: []const types.BatchInputRow, config: types.BatchCreateConfig) !types.BatchInfo {
    const jsonl = try buildJsonlPayload(allocator, rows, config, if (model.len > 0) model else DEFAULT_MODEL);
    defer allocator.free(jsonl);
    return createFromPayload(allocator, api_key, jsonl, model);
}

/// Create an OpenAI batch from a pre-built JSONL payload.
pub fn createFromPayload(allocator: Allocator, api_key: []const u8, payload: []const u8, model: []const u8) !types.BatchInfo {
    const file_id = try uploadFile(allocator, api_key, payload);
    defer allocator.free(file_id);
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .input_file_id = file_id,
        .endpoint = detectEndpoint(if (model.len > 0) model else DEFAULT_MODEL),
        .completion_window = "24h",
    }, .{});
    defer allocator.free(body);
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    return infoOf(allocator, try service(&auth).call(allocator, BATCHES_API, body));
}

/// Get the current status of an OpenAI batch.
pub fn getStatus(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    return infoOf(allocator, try service(&auth).callFor(allocator, BATCHES_API, batch_id, "", null));
}

/// Download batch results, from the file that the status names.
pub fn getResults(allocator: Allocator, api_key: []const u8, batch_id: []const u8) ![]types.BatchResultItem {
    var info = try getStatus(allocator, api_key, batch_id);
    defer info.deinit();
    if (info.processing_status != .ended) return error.ResultsNotReady;
    const file_id = info.output_file_id orelse return error.ResultsNotReady;
    if (!reply.isName(file_id)) return error.ParseError;

    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}/content", .{ FILES_API, file_id });
    defer allocator.free(url);
    var response = try reply.ask(allocator, "OpenAI", url, &auth.headers, null);
    defer response.deinit();
    var results: api.Results = .{};
    errdefer results.deinit(allocator);
    try results.addLines(allocator, response.body, readResult);
    return results.items.toOwnedSlice(allocator);
}

/// Cancel an in-progress OpenAI batch.
pub fn cancel(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    return infoOf(allocator, try service(&auth).callFor(allocator, BATCHES_API, batch_id, "/cancel", ""));
}

/// List recent OpenAI batches.
pub fn listBatches(allocator: Allocator, api_key: []const u8, limit: u32) ![]types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    const url = try std.fmt.allocPrint(allocator, "{s}?limit={d}", .{ BATCHES_API, limit });
    defer allocator.free(url);
    const parsed = try service(&auth).call(allocator, url, null);
    defer parsed.deinit();
    return listOf(allocator, reply.list(parsed.value, .{"data"}));
}

/// Build JSONL payload for OpenAI batch. Each line is a complete request.
/// Auto-detects endpoint from model name (text vs image vs responses API).
pub fn buildJsonlPayload(
    allocator: std.mem.Allocator,
    rows: []const types.BatchInputRow,
    config: types.BatchCreateConfig,
    model: []const u8,
) ![]u8 {
    const endpoint_url = detectEndpoint(model);
    const is_image = isImageEndpoint(endpoint_url);
    const is_responses = isResponsesEndpoint(endpoint_url);

    var payload: std.Io.Writer.Allocating = .init(allocator);
    defer payload.deinit();

    for (rows, 0..) |row, idx| {
        if (idx > 0) try payload.writer.writeByte('\n');

        const effective_model = row.model orelse model;

        var id_buf: [32]u8 = undefined;
        const custom_id = try api.rowId(&id_buf, row, idx);

        var jw: std.json.Stringify = .{ .writer = &payload.writer, .options = .{} };
        try jw.beginObject();
        try jw.objectField("custom_id");
        try jw.write(custom_id);
        try jw.objectField("method");
        try jw.write("POST");
        try jw.objectField("url");
        try jw.write(endpoint_url);
        try jw.objectField("body");
        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(effective_model);

        if (is_image) {
            try jw.objectField("prompt");
            try jw.write(row.prompt);

            const n = row.n orelse config.image_count;
            if (n != 1) {
                try jw.objectField("n");
                try jw.write(n);
            }
            if (row.size orelse config.image_size) |sz| {
                try jw.objectField("size");
                try jw.write(sz);
            }
            if (row.quality orelse config.image_quality) |q| {
                try jw.objectField("quality");
                try jw.write(q);
            }
        } else if (is_responses) {
            try jw.objectField("input");
            try jw.write(row.prompt);

            if (row.system_prompt orelse config.system_prompt) |sp| {
                try jw.objectField("instructions");
                try jw.write(sp);
            }

            try jw.objectField("max_output_tokens");
            try jw.write(row.max_tokens orelse config.max_tokens);
        } else {
            try jw.objectField("messages");
            try jw.beginArray();
            if (row.system_prompt orelse config.system_prompt) |sp| {
                try jw.write(.{ .role = "system", .content = sp });
            }
            try jw.write(.{ .role = "user", .content = row.prompt });
            try jw.endArray();

            try jw.objectField("max_tokens");
            try jw.write(row.max_tokens orelse config.max_tokens);

            if (api.Temperature.of(row, config)) |t| {
                try jw.objectField("temperature");
                try jw.write(t);
            }
        }

        try jw.endObject();
        try jw.endObject();
    }

    return payload.toOwnedSlice();
}

/// Uploads the requests, and returns the file's name.
fn uploadFile(allocator: Allocator, api_key: []const u8, jsonl: []const u8) ![]u8 {
    var bytes: [16]u8 = undefined;
    try random.fill(&bytes);
    const boundary = "zig-ai-" ++ std.fmt.bytesToHex(bytes, .lower);
    var form = try multipart.buildWithBoundary(allocator, boundary, &.{
        .{ .name = "purpose", .data = "batch" },
        .{ .name = "file", .filename = "batch_input.jsonl", .content_type = "application/jsonl", .data = jsonl },
    });
    defer form.deinit();
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    const s: api.Service = .{ .name = "OpenAI", .headers = &.{ .{ .name = "Content-Type", .value = form.content_type }, auth.headers[1] } };
    const parsed = try s.call(allocator, FILES_API, form.bytes);
    defer parsed.deinit();
    return allocator.dupe(u8, reply.text(parsed.value, .{"id"}) orelse return error.ParseError);
}

fn service(auth: *const api.Bearer) api.Service {
    return .{ .name = "OpenAI", .headers = &auth.headers };
}

fn infoOf(allocator: Allocator, parsed: api.Json) !types.BatchInfo {
    defer parsed.deinit();
    var times: Times = .{};
    return (readInfo(parsed.value, &times) orelse return error.ParseError).own(allocator, .openai);
}

fn listOf(allocator: Allocator, items: []const Value) ![]types.BatchInfo {
    var infos: std.ArrayListUnmanaged(types.BatchInfo) = .empty;
    errdefer {
        for (infos.items) |*i| i.deinit();
        infos.deinit(allocator);
    }
    for (items) |item| {
        var times: Times = .{};
        var info = try (readInfo(item, &times) orelse continue).own(allocator, .openai);
        errdefer info.deinit();
        try infos.append(allocator, info);
    }
    return infos.toOwnedSlice(allocator);
}

/// The texts of the reply's times, which are numbers of seconds.
const Times = struct {
    buf: [3][24]u8 = undefined,

    fn text(self: *Times, n: usize, v: Value, key: []const u8) ?[]const u8 {
        const seconds: i64 = switch ((if (v == .object) v.object.get(key) else null) orelse return null) {
            .integer => |i| i,
            .float => |f| std.math.lossyCast(i64, f),
            else => return null,
        };
        return std.fmt.bufPrint(&self.buf[n], "{d}", .{seconds}) catch null;
    }
};

fn readInfo(v: Value, times: *Times) ?api.Info {
    const state = reply.text(v, .{"status"}) orelse "validating";
    const total = reply.count(v, .{ "request_counts", "total" });
    const completed = reply.count(v, .{ "request_counts", "completed" });
    const failed = reply.count(v, .{ "request_counts", "failed" });
    var counts: types.RequestCounts = .{ .succeeded = completed, .errored = failed, .processing = total -| completed -| failed };
    const status = mapOpenAIStatus(state);
    if (status == .ended and completed == 0 and failed == 0) {
        const n = counts.processing;
        if (std.mem.eql(u8, state, "expired")) counts = .{ .expired = n };
        if (std.mem.eql(u8, state, "cancelled")) counts = .{ .canceled = n };
        if (std.mem.eql(u8, state, "failed")) counts = .{ .errored = n };
    }
    return .{
        .id = reply.text(v, .{"id"}) orelse return null,
        .status = status,
        .counts = counts,
        .created_at = times.text(0, v, "created_at"),
        .expires_at = times.text(1, v, "expires_at"),
        .ended_at = times.text(2, v, "completed_at"),
        .results_url = reply.text(v, .{"endpoint"}),
        .raw_status = state,
        .output_file_id = reply.text(v, .{"output_file_id"}),
    };
}

fn readResult(allocator: Allocator, results: *api.Results, v: Value) !void {
    var r: api.Result = .{ .id = reply.text(v, .{"custom_id"}) };
    var buf: [40]u8 = undefined;
    const code = reply.count(v, .{ "response", "status_code" });
    const body = reply.at(v, .{ "response", "body" }) orelse .null;
    const err = reply.at(v, .{"error"}) orelse .null;
    if (err == .object) {
        r.error_type = reply.text(err, .{"code"});
        r.error_message = reply.text(err, .{"message"});
    } else if (code != 200 and code != 0) {
        r.error_type = try std.fmt.bufPrint(&buf, "{d}", .{code});
        r.error_message = reply.text(body, .{ "error", "message" });
    } else if (body == .object) {
        api.readChat(&r, body);
        if (r.content == null) r.content = responsesText(body);
        if (r.input_tokens == 0) r.input_tokens = reply.count(body, .{ "usage", "input_tokens" });
        if (r.output_tokens == 0) r.output_tokens = reply.count(body, .{ "usage", "output_tokens" });
        if (r.content == null) if (reply.text(body, .{ "data", 0, "b64_json" })) |b64| {
            r.content = try std.fmt.bufPrint(&buf, "[IMAGE:{d}bytes]", .{b64.len});
            r.image = b64;
        };
    }
    try results.add(allocator, r);
}

/// The first text of the Responses API's output; reasoning can come before it.
fn responsesText(body: Value) ?[]const u8 {
    for (reply.list(body, .{"output"})) |item| for (reply.list(item, .{"content"})) |part| {
        if (reply.text(part, .{"text"})) |t| return t;
    };
    return null;
}

/// Auto-detect the batch endpoint from the model name.
pub fn detectEndpoint(model: []const u8) []const u8 {
    // Image models
    if (std.mem.startsWith(u8, model, "gpt-image")) return "/v1/images/generations";

    // GPT-4 takes `max_tokens` on Chat Completions; later models refuse it.
    if (std.mem.startsWith(u8, model, "gpt-4")) return "/v1/chat/completions";

    return "/v1/responses";
}

fn isImageEndpoint(endpoint: []const u8) bool {
    return std.mem.eql(u8, endpoint, "/v1/images/generations");
}

fn isResponsesEndpoint(endpoint: []const u8) bool {
    return std.mem.eql(u8, endpoint, "/v1/responses");
}

/// Map OpenAI batch status strings to unified BatchStatus.
fn mapOpenAIStatus(status: []const u8) types.BatchStatus {
    if (std.mem.eql(u8, status, "validating")) return .in_progress;
    if (std.mem.eql(u8, status, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, status, "finalizing")) return .in_progress;
    if (std.mem.eql(u8, status, "completed")) return .ended;
    if (std.mem.eql(u8, status, "failed")) return .ended;
    if (std.mem.eql(u8, status, "expired")) return .ended;
    if (std.mem.eql(u8, status, "cancelled")) return .ended;
    if (std.mem.eql(u8, status, "cancelling")) return .canceling;
    return .in_progress;
}

test "numbers of a batch, whatever they are" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, a,
        \\{"data":[{"id":"b","status":"completed","request_counts":{"total":4294967295,"completed":4294967295,"failed":4294967295},"created_at":1e300,"expires_at":-5,"completed_at":"x"},
        \\{"id":"c","status":"expired","request_counts":{"total":4,"completed":-1}},{"id":7},3]}
    , .{});
    defer parsed.deinit();
    const infos = try listOf(a, reply.list(parsed.value, .{"data"}));
    defer {
        for (infos) |*i| i.deinit();
        a.free(infos);
    }
    try std.testing.expectEqual(2, infos.len);
    try std.testing.expectEqualStrings("9223372036854775807", infos[0].created_at);
    try std.testing.expectEqual(null, infos[0].ended_at);
    try std.testing.expectEqual(0, infos[0].request_counts.processing);
    try std.testing.expectEqual(std.math.maxInt(u32), infos[0].request_counts.total());
    try std.testing.expectEqual(4, infos[1].request_counts.expired);
}

test "results of each endpoint" {
    const a = std.testing.allocator;
    var results: api.Results = .{};
    defer results.deinit(a);
    try results.addLines(a,
        \\{"custom_id":"chat","response":{"status_code":200,"body":{"choices":[{"message":{"content":"x"}}],"usage":{"prompt_tokens":1,"completion_tokens":2}}},"error":null}
        \\{"custom_id":"responses","response":{"body":{"output":[{"type":"reasoning"},{"content":[{"text":"y"}]}],"usage":{"input_tokens":3,"output_tokens":4}}}}
        \\{"custom_id":"image","response":{"body":{"data":[{"b64_json":"aaaa"}]}}}
        \\{"custom_id":"refused","response":{"status_code":400,"body":{"error":{"message":"m"}}}}
        \\{"custom_id":"failed","error":{"code":"c","message":"n"}}
    , readResult);
    const r = results.items.items;
    try std.testing.expectEqual(5, r.len);
    try std.testing.expectEqualStrings("x", r[0].content.?);
    try std.testing.expectEqualStrings("y", r[1].content.?);
    try std.testing.expectEqual(4, r[1].output_tokens);
    try std.testing.expectEqualStrings("aaaa", r[2].image_path.?);
    try std.testing.expectEqualStrings("400", r[3].error_type.?);
    try std.testing.expectEqualStrings("m", r[3].error_message.?);
    try std.testing.expectEqual(.errored, r[4].result_type);
}

test "batch endpoint: images, Chat Completions only for GPT-4, Responses for the rest" {
    try std.testing.expectEqualStrings("/v1/images/generations", detectEndpoint("gpt-image-2.6-flare"));
    try std.testing.expectEqualStrings("/v1/chat/completions", detectEndpoint("gpt-4.1-mini"));
    for ([_][]const u8{ "gpt-6-luna", "gpt-6.2-sol", "gpt-5.4", "gpt-5.2" }) |m| try std.testing.expectEqualStrings("/v1/responses", detectEndpoint(m));
}
