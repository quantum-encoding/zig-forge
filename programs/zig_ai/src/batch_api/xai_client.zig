// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! xAI Batch API client (Grok models)
//! https://docs.grok.com/developers/advanced-api-usage/batch-api
//!
//! Workflow (two-step REST creation):
//!   1. Create batch: POST /v1/batches with {"name":"..."}
//!   2. Add requests: POST /v1/batches/{id}/requests with {"batch_requests":[...]}
//!   3. Poll status:  GET /v1/batches/{id}
//!   4. Get results:  GET /v1/batches/{id}/results (paginated)
//!   5. Cancel:       POST /v1/batches/{id}:cancel (colon syntax!)
//!   6. List:         GET /v1/batches?limit=N

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const BATCHES_API = "https://api.grok.com/v1/batches";
pub const DEFAULT_MODEL = @import("../config.zig").Defaults.xai_default;

/// The most pages of results, of 1000 each: a server that always names another has no end.
const max_pages = 1000;

/// Create a new xAI batch from input rows: an empty one by name, then its requests.
pub fn create(allocator: Allocator, api_key: []const u8, model: []const u8, rows: []const types.BatchInputRow, config: types.BatchCreateConfig) !types.BatchInfo {
    const payload = try buildBatchRequests(allocator, rows, config, if (model.len > 0) model else DEFAULT_MODEL);
    defer allocator.free(payload);
    return createFromPayload(allocator, api_key, payload, model);
}

/// Create an xAI batch from a JSON object with "batch_requests"; each has its own model.
pub fn createFromPayload(allocator: Allocator, api_key: []const u8, payload: []const u8, _: []const u8) !types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    var name_buf: [64]u8 = undefined;
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .name = try std.fmt.bufPrint(&name_buf, "zig-ai-batch-{d}", .{ts.sec}) }, .{});
    defer allocator.free(body);

    const created = try service(&auth).call(allocator, BATCHES_API, body);
    defer created.deinit();
    const id = reply.text(created.value, .{"batch_id"}) orelse return error.ParseError;
    const added = try service(&auth).callFor(allocator, BATCHES_API, id, "/requests", payload);
    added.deinit();
    return getStatus(allocator, api_key, id);
}

/// Get the current status of an xAI batch.
pub fn getStatus(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    return infoOf(allocator, try service(&auth).callFor(allocator, BATCHES_API, batch_id, "", null));
}

/// Download batch results, page by page.
pub fn getResults(allocator: Allocator, api_key: []const u8, batch_id: []const u8) ![]types.BatchResultItem {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    var results: api.Results = .{};
    errdefer results.deinit(allocator);
    var end = try allocator.dupe(u8, "/results?limit=1000");
    defer allocator.free(end);
    for (0..max_pages) |_| {
        const page = try service(&auth).callFor(allocator, BATCHES_API, batch_id, end, null);
        defer page.deinit();
        for (reply.list(page.value, .{"results"})) |item| try results.add(allocator, readResult(item));
        const token = reply.text(page.value, .{"pagination_token"}) orelse "";
        if (token.len == 0) return results.items.toOwnedSlice(allocator);
        const next = try nextPage(allocator, token);
        // zig-lens-ignore: EQL-FOR-SECRETS a page's token, compared with the one before it
        if (std.mem.eql(u8, next, end)) {
            allocator.free(next);
            return error.ParseError;
        }
        allocator.free(end);
        end = next;
    }
    return error.TooManyPages;
}

fn nextPage(allocator: Allocator, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "/results?limit=1000&pagination_token={f}", .{std.fmt.alt(std.Uri.Component{ .raw = token }, .formatEscaped)});
}

/// Cancel an in-progress xAI batch, with a colon and not a slash.
pub fn cancel(allocator: Allocator, api_key: []const u8, batch_id: []const u8) !types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    return infoOf(allocator, try service(&auth).callFor(allocator, BATCHES_API, batch_id, ":cancel", ""));
}

/// List recent xAI batches.
pub fn listBatches(allocator: Allocator, api_key: []const u8, limit: u32) ![]types.BatchInfo {
    const auth = try api.Bearer.init(allocator, api_key);
    defer auth.deinit(allocator);
    const url = try std.fmt.allocPrint(allocator, "{s}?limit={d}", .{ BATCHES_API, limit });
    defer allocator.free(url);
    const parsed = try service(&auth).call(allocator, url, null);
    defer parsed.deinit();
    return api.list(allocator, reply.list(parsed.value, .{"batches"}), .xai, readInfo);
}

/// Build the batch_requests JSON body from CSV rows.
/// Each request wraps the prompt in xAI's chat_get_completion format.
fn buildBatchRequests(
    allocator: std.mem.Allocator,
    rows: []const types.BatchInputRow,
    config: types.BatchCreateConfig,
    model: []const u8,
) ![]u8 {
    var payload: std.Io.Writer.Allocating = .init(allocator);
    defer payload.deinit();
    var jw: std.json.Stringify = .{ .writer = &payload.writer, .options = .{} };
    try jw.beginObject();
    try jw.objectField("batch_requests");
    try jw.beginArray();

    for (rows, 0..) |row, idx| {
        const effective_model = row.model orelse model;
        var id_buf: [32]u8 = undefined;
        const custom_id = try api.rowId(&id_buf, row, idx);

        try jw.beginObject();
        try jw.objectField("batch_request_id");
        try jw.write(custom_id);
        try jw.objectField("batch_request");
        try jw.beginObject();
        try jw.objectField("chat_get_completion");
        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(effective_model);

        try jw.objectField("messages");
        try jw.beginArray();
        if (row.system_prompt orelse config.system_prompt) |sp| {
            try jw.write(.{ .role = "system", .content = sp });
        }
        try jw.write(.{ .role = "user", .content = row.prompt });
        try jw.endArray();

        const max_tokens = row.max_tokens orelse config.max_tokens;
        if (max_tokens != 64000) {
            try jw.objectField("max_tokens");
            try jw.write(max_tokens);
        }

        if (api.Temperature.of(row, config)) |t| {
            try jw.objectField("temperature");
            try jw.write(t);
        }

        try jw.endObject();
        try jw.endObject();
        try jw.endObject();
    }

    try jw.endArray();
    try jw.endObject();
    return payload.toOwnedSlice();
}

fn service(auth: *const api.Bearer) api.Service {
    return .{ .name = "Grok", .headers = &auth.headers };
}

fn infoOf(allocator: Allocator, parsed: api.Json) !types.BatchInfo {
    defer parsed.deinit();
    return (readInfo(parsed.value) orelse return error.ParseError).own(allocator, .xai);
}

/// xAI names no status: it follows from the numbers.
fn readInfo(v: Value) ?api.Info {
    const pending = reply.count(v, .{ "state", "num_pending" });
    const cancelled = reply.text(v, .{"cancel_time"}) != null;
    const status: types.BatchStatus, const raw: []const u8 = if (cancelled)
        if (pending > 0) .{ .canceling, "cancelling" } else .{ .ended, "cancelled" }
    else if (pending > 0)
        .{ .in_progress, "in_progress" }
    else if (reply.count(v, .{ "state", "num_requests" }) > 0)
        .{ .ended, "completed" }
    else
        .{ .in_progress, "created" };
    return .{
        .id = reply.text(v, .{"batch_id"}) orelse return null,
        .status = status,
        .counts = .{
            .processing = pending,
            .succeeded = reply.count(v, .{ "state", "num_success" }),
            .errored = reply.count(v, .{ "state", "num_error" }),
            .canceled = reply.count(v, .{ "state", "num_cancelled" }),
        },
        .created_at = reply.text(v, .{"create_time"}),
        .expires_at = reply.text(v, .{"expire_time"}),
        .results_url = reply.text(v, .{"name"}),
        .raw_status = raw,
    };
}

fn readResult(item: Value) api.Result {
    var r: api.Result = .{ .id = reply.text(item, .{"batch_request_id"}) };
    const completion = reply.at(item, .{ "batch_result", "response", "chat_get_completion" }) orelse return r;
    if (completion == .object) api.readChat(&r, completion);
    return r;
}

test "the token of the next page is one value" {
    const a = std.testing.allocator;
    const url = try nextPage(a, "a&limit=1#x y/?=%\r\n");
    defer a.free(url);
    const value = url[std.mem.lastIndexOfScalar(u8, url, '=').? + 1 ..];
    try std.testing.expectEqualStrings("a%26limit%3D1%23x%20y%2F%3F%3D%25%0D%0A", value);
}

test "the status follows from the numbers" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"batch_id\":\"b\"}", "created" },
        .{ "{\"batch_id\":\"b\",\"state\":{\"num_requests\":2,\"num_pending\":1}}", "in_progress" },
        .{ "{\"batch_id\":\"b\",\"state\":{\"num_requests\":2,\"num_pending\":-1}}", "completed" },
        .{ "{\"batch_id\":\"b\",\"cancel_time\":\"t\"}", "cancelled" },
    }) |c| {
        var info = (try api.testInfo(c[0], readInfo)).?;
        defer info.deinit();
        try std.testing.expectEqualStrings(c[1], info.raw_status.?);
    }
    try std.testing.expectEqual(null, try api.testInfo("{\"batch_id\":7}", readInfo));
}
