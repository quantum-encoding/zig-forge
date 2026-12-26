// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Anthropic Message Batches API client
//! https://docs.anthropic.com/en/api/creating-message-batches
//!
//! Endpoints:
//!   POST   /v1/messages/batches            — Create batch
//!   GET    /v1/messages/batches/{id}       — Get status
//!   GET    /v1/messages/batches/{id}/results — Stream results (JSONL)
//!   POST   /v1/messages/batches/{id}/cancel  — Cancel batch
//!   GET    /v1/messages/batches            — List batches

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const download = @import("../download.zig");

const BATCHES_API = "https://api.anthropic.com/v1/messages/batches";
const ANTHROPIC_VERSION = "2023-06-01";

/// Create a new message batch. Returns BatchInfo with the batch ID.
pub fn create(allocator: Allocator, api_key: []const u8, payload: []const u8) !types.BatchInfo {
    return infoOf(allocator, try service(&headers(api_key)).call(allocator, BATCHES_API, payload));
}

/// Get the current status of a batch.
pub fn getStatus(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    return infoOf(allocator, try service(&headers(api_key)).callFor(allocator, BATCHES_API, batch_id, "", null));
}

/// Download batch results. The batch must have status "ended".
pub fn getResults(allocator: Allocator, api_key: []const u8, batch_id: []const u8) ![]types.BatchResultItem {
    var info = try getStatus(allocator, api_key, batch_id);
    defer info.deinit();
    if (info.processing_status != .ended) return error.ResultsNotReady;

    const lines = try download.fetch(allocator, info.results_url orelse return error.ResultsNotReady, .{
        .hosts = &.{"api.anthropic.com"},
        .header = .{ .name = "x-api-key", .value = api_key },
        .version = .{ .name = "anthropic-version", .value = ANTHROPIC_VERSION },
    });
    defer allocator.free(lines);
    var results: api.Results = .{};
    errdefer results.deinit(allocator);
    try results.addLines(allocator, lines, readResult);
    return results.items.toOwnedSlice(allocator);
}

/// Cancel an in-progress batch.
pub fn cancel(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    return infoOf(allocator, try service(&headers(api_key)).callFor(allocator, BATCHES_API, batch_id, "/cancel", ""));
}

/// List recent batches.
pub fn listBatches(allocator: Allocator, api_key: []const u8, limit: u32) ![]types.BatchInfo {
    const url = try std.fmt.allocPrint(allocator, "{s}?limit={d}", .{ BATCHES_API, limit });
    defer allocator.free(url);
    const parsed = try service(&headers(api_key)).call(allocator, url, null);
    defer parsed.deinit();
    return api.list(allocator, reply.list(parsed.value, .{"data"}), .anthropic, readInfo);
}

/// Build the JSON payload for batch creation from parsed input rows.
pub fn buildBatchPayload(allocator: Allocator, rows: []const types.BatchInputRow, config: types.BatchCreateConfig) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try jw.beginObject();
    try jw.objectField("requests");
    try jw.beginArray();
    for (rows, 0..) |row, i| {
        var buf: [32]u8 = undefined;
        try jw.write(.{ .custom_id = try api.rowId(&buf, row, i), .params = .{
            .model = row.model orelse config.model,
            .max_tokens = row.max_tokens orelse config.max_tokens,
            .temperature = api.Temperature.of(row, config),
            .system = row.system_prompt orelse config.system_prompt,
            .messages = .{.{ .role = "user", .content = row.prompt }},
        } });
    }
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn service(h: []const std.http.Header) api.Service {
    return .{ .name = "Claude", .headers = h };
}

fn headers(api_key: []const u8) [3]std.http.Header {
    return .{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-api-key", .value = api_key },
        .{ .name = "anthropic-version", .value = ANTHROPIC_VERSION },
    };
}

fn infoOf(allocator: Allocator, parsed: api.Json) !types.BatchInfo {
    defer parsed.deinit();
    return (readInfo(parsed.value) orelse return error.ParseError).own(allocator, .anthropic);
}

fn readInfo(v: Value) ?api.Info {
    return .{
        .id = reply.text(v, .{"id"}) orelse return null,
        .status = types.BatchStatus.fromString(reply.text(v, .{"processing_status"}) orelse return null) orelse return null,
        .counts = .{
            .processing = reply.count(v, .{ "request_counts", "processing" }),
            .succeeded = reply.count(v, .{ "request_counts", "succeeded" }),
            .errored = reply.count(v, .{ "request_counts", "errored" }),
            .canceled = reply.count(v, .{ "request_counts", "canceled" }),
            .expired = reply.count(v, .{ "request_counts", "expired" }),
        },
        .created_at = reply.text(v, .{"created_at"}),
        .ended_at = reply.text(v, .{"ended_at"}),
        .expires_at = reply.text(v, .{"expires_at"}),
        .results_url = reply.text(v, .{"results_url"}),
    };
}

fn readResult(allocator: Allocator, results: *api.Results, v: Value) !void {
    var r: api.Result = .{ .id = reply.text(v, .{"custom_id"}) };
    r.status = types.ResultType.fromString(reply.text(v, .{ "result", "type" }) orelse "") orelse .errored;
    var content: ?[]u8 = null;
    defer if (content) |c| allocator.free(c);
    switch (r.status) {
        .succeeded => {
            const message = reply.at(v, .{ "result", "message" }) orelse .null;
            content = try api.joinTexts(allocator, reply.list(message, .{"content"}));
            r.content = content;
            r.model = reply.text(message, .{"model"});
            r.stop_reason = reply.text(message, .{"stop_reason"});
            r.input_tokens = reply.count(message, .{ "usage", "input_tokens" });
            r.output_tokens = reply.count(message, .{ "usage", "output_tokens" });
        },
        .errored => {
            const outer = reply.at(v, .{ "result", "error" }) orelse .null;
            r.error_type = reply.text(outer, .{ "error", "type" }) orelse reply.text(outer, .{"type"});
            r.error_message = reply.text(outer, .{ "error", "message" }) orelse reply.text(outer, .{"message"});
        },
        .canceled, .expired => {},
    }
    try results.add(allocator, r);
}

test "a batch's requests and results" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    const rows = [_]types.BatchInputRow{ .{ .prompt = odd, .temperature = 0.7, .allocator = a }, .{ .prompt = "p", .model = odd, .custom_id = odd, .system_prompt = odd, .allocator = a } };
    const payload = try buildBatchPayload(a, &rows, .{ .model = "m", .max_tokens = 5 });
    defer a.free(payload);
    try std.testing.expect(std.mem.startsWith(u8, payload,
        \\{"requests":[{"custom_id":"req-1","params":{"model":"m","max_tokens":5,"temperature":0.70,"messages":[{"role":"user","content":"a\"b\\c\nd"}]}},
    ));
    const parsed = try std.json.parseFromSlice(Value, a, payload, .{});
    defer parsed.deinit();
    const second = reply.at(parsed.value, .{ "requests", 1 }).?;
    try std.testing.expectEqualStrings(odd, reply.text(second, .{"custom_id"}).?);
    for ([_][]const u8{ "model", "system" }) |k| try std.testing.expectEqualStrings(odd, second.object.get("params").?.object.get(k).?.string);

    var results: api.Results = .{};
    defer results.deinit(a);
    try results.addLines(a,
        \\{"custom_id":"a","result":{"type":"succeeded","message":{"model":"m","content":[{"text":"x"},{"text":"y"}],"usage":{"input_tokens":-1,"output_tokens":7}}}}
        \\no JSON
        \\{"custom_id":7,"result":{"type":"errored","error":{"type":"error","error":{"type":"t","message":"m"}}}}
        \\[]
    , readResult);
    const r = results.items.items;
    try std.testing.expectEqual(3, r.len);
    try std.testing.expectEqualStrings("x\ny", r[0].content.?);
    try std.testing.expectEqual(0, r[0].input_tokens);
    try std.testing.expectEqualStrings("t", r[1].error_type.?);
    try std.testing.expectEqual(.errored, r[2].result_type);
}
