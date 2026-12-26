// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! What the batch APIs of the four services have in common.

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Json = std.json.Parsed(Value);

pub const Service = struct {
    name: []const u8,
    headers: []const std.http.Header,

    /// Posts `body`, or asks if it is null, and reads the JSON of the reply.
    pub fn call(self: Service, allocator: Allocator, url: []const u8, body: ?[]const u8) !Json {
        var response = try reply.ask(allocator, self.name, url, self.headers, body);
        defer response.deinit();
        const parsed = std.json.parseFromSlice(Value, allocator, response.body, .{ .allocate = .alloc_always }) catch return error.ParseError;
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.ParseError;
        if (reply.at(parsed.value, .{"error"})) |e| if (e != .null) {
            std.debug.print("{s} error: {f}\n", .{ self.name, reply.lines(reply.text(e, .{"message"}) orelse "without a message") });
            return error.ServerError;
        };
        return parsed;
    }

    /// The same, for an address that ends in a batch's name, and in `end`.
    pub fn callFor(self: Service, allocator: Allocator, base: []const u8, id: []const u8, end: []const u8, body: ?[]const u8) !Json {
        if (!reply.isName(id)) return error.InvalidRequest;
        const url = try std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ base, id, end });
        defer allocator.free(url);
        return self.call(allocator, url, body);
    }
};

/// A bearer key's headers, for as long as this lives.
pub const Bearer = struct {
    value: []u8,
    headers: [2]std.http.Header,

    pub fn init(allocator: Allocator, api_key: []const u8) !Bearer {
        const value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
        return .{ .value = value, .headers = .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = value },
        } };
    }

    pub fn deinit(self: Bearer, allocator: Allocator) void {
        allocator.free(self.value);
    }
};

/// What a reply says of a batch; the texts belong to the reply.
pub const Info = struct {
    id: []const u8,
    status: types.BatchStatus,
    counts: types.RequestCounts = .{},
    created_at: ?[]const u8 = null,
    ended_at: ?[]const u8 = null,
    expires_at: ?[]const u8 = null,
    results_url: ?[]const u8 = null,
    raw_status: ?[]const u8 = null,
    output_file_id: ?[]const u8 = null,

    pub fn own(self: Info, allocator: Allocator, provider: types.BatchProvider) !types.BatchInfo {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const created_at = try allocator.dupe(u8, self.created_at orelse "unknown");
        errdefer allocator.free(created_at);
        var info: types.BatchInfo = .{
            .id = id,
            .processing_status = self.status,
            .request_counts = self.counts,
            .created_at = created_at,
            .expires_at = try allocator.dupe(u8, self.expires_at orelse "unknown"),
            .provider = provider,
            .allocator = allocator,
        };
        errdefer allocator.free(info.expires_at);
        errdefer for ([_]?[]u8{ info.ended_at, info.results_url, info.raw_status, info.output_file_id }) |t| if (t) |x| allocator.free(x);
        info.ended_at = try dupe(allocator, self.ended_at);
        info.results_url = try dupe(allocator, self.results_url);
        info.raw_status = try dupe(allocator, self.raw_status);
        info.output_file_id = try dupe(allocator, self.output_file_id);
        return info;
    }
};

/// The batches of a list. One that says too little is left out.
pub fn list(allocator: Allocator, items: []const Value, provider: types.BatchProvider, read: fn (Value) ?Info) ![]types.BatchInfo {
    var infos: std.ArrayListUnmanaged(types.BatchInfo) = .empty;
    errdefer {
        for (infos.items) |*i| i.deinit();
        infos.deinit(allocator);
    }
    for (items) |item| {
        var info = try (read(item) orelse continue).own(allocator, provider);
        errdefer info.deinit();
        try infos.append(allocator, info);
    }
    return infos.toOwnedSlice(allocator);
}

pub const Results = struct {
    items: std.ArrayListUnmanaged(types.BatchResultItem) = .empty,

    pub fn deinit(self: *Results, allocator: Allocator) void {
        for (self.items.items) |*r| r.deinit();
        self.items.deinit(allocator);
    }

    pub fn add(self: *Results, allocator: Allocator, r: Result) !void {
        var item: types.BatchResultItem = .{
            .custom_id = try allocator.dupe(u8, r.id orelse "unknown"),
            .result_type = r.status,
            .input_tokens = r.input_tokens,
            .output_tokens = r.output_tokens,
            .allocator = allocator,
        };
        errdefer item.deinit();
        item.content = try dupe(allocator, r.content);
        item.model = try dupe(allocator, r.model);
        item.stop_reason = try dupe(allocator, r.stop_reason);
        item.error_type = try dupe(allocator, r.error_type);
        item.error_message = try dupe(allocator, r.error_message);
        item.image_path = try dupe(allocator, r.image);
        try self.items.append(allocator, item);
    }

    /// Each line of a file of results. A line that is no JSON is told of.
    pub fn addLines(self: *Results, allocator: Allocator, text: []const u8, read: fn (Allocator, *Results, Value) anyerror!void) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSlice(Value, allocator, trimmed, .{}) catch |err| {
                if (err == error.OutOfMemory) return err;
                std.debug.print("Warning: a line of the results is not JSON\n", .{});
                continue;
            };
            defer parsed.deinit();
            try read(allocator, self, parsed.value);
        }
    }
};

/// One result; the texts belong to the reply.
pub const Result = struct {
    id: ?[]const u8,
    status: types.ResultType = .errored,
    content: ?[]const u8 = null,
    model: ?[]const u8 = null,
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    stop_reason: ?[]const u8 = null,
    error_type: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    image: ?[]const u8 = null,
};

/// Reads a completion of the chat API.
pub fn readChat(r: *Result, body: Value) void {
    r.status = .succeeded;
    r.content = reply.text(body, .{ "choices", 0, "message", "content" });
    r.stop_reason = reply.text(body, .{ "choices", 0, "finish_reason" });
    r.model = reply.text(body, .{"model"});
    r.input_tokens = reply.count(body, .{ "usage", "prompt_tokens" });
    r.output_tokens = reply.count(body, .{ "usage", "completion_tokens" });
}

/// The texts of the parts that `list` has, a line each; null without any. The caller frees it.
pub fn joinTexts(allocator: Allocator, parts: []const Value) !?[]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts) |part| {
        const text = reply.text(part, .{"text"}) orelse continue;
        if (out.items.len > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, text);
    }
    return if (out.items.len == 0) null else try out.toOwnedSlice(allocator);
}

fn dupe(allocator: Allocator, text: ?[]const u8) !?[]u8 {
    return if (text) |t| try allocator.dupe(u8, t) else null;
}

/// A row's name: its own, or its number.
pub fn rowId(buf: *[32]u8, row: types.BatchInputRow, index: usize) ![]const u8 {
    return row.custom_id orelse try std.fmt.bufPrint(buf, "req-{d}", .{index + 1});
}

/// A number with two places: 0.7 as f32 is 0.699999988.
pub const Temperature = struct {
    value: f32,

    pub fn jsonStringify(self: Temperature, jw: anytype) !void {
        try jw.print("{d:.2}", .{self.value});
    }

    pub fn of(row: types.BatchInputRow, config: types.BatchCreateConfig) ?Temperature {
        return .{ .value = row.temperature orelse config.temperature orelse return null };
    }
};

/// Runs `read` on `json`, for the tests of the services.
pub fn testInfo(json: []const u8, read: fn (Value) ?Info) !?types.BatchInfo {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, a, json, .{});
    defer parsed.deinit();
    return try (read(parsed.value) orelse return null).own(a, .openai);
}

test "a list and results when memory ends" {
    const json =
        \\{"id":"i","message":7,"texts":[{"text":"a"},{},{"text":"b"}]}
    ;
    const run = struct {
        fn read(v: Value) ?Info {
            const id = reply.text(v, .{"id"}) orelse return null;
            return .{ .id = id, .status = .ended, .ended_at = id, .results_url = id, .raw_status = id, .output_file_id = id };
        }

        fn run(a: Allocator) !void {
            const parsed = try std.json.parseFromSlice(Value, a, json, .{});
            defer parsed.deinit();
            const infos = try list(a, &.{ parsed.value, .null, parsed.value }, .xai, read);
            defer {
                for (infos) |*i| i.deinit();
                a.free(infos);
            }
            try std.testing.expectEqual(2, infos.len);
            var results: Results = .{};
            defer results.deinit(a);
            const text = try joinTexts(a, reply.list(parsed.value, .{"texts"}));
            defer if (text) |t| a.free(t);
            try std.testing.expectEqualStrings("a\nb", text.?);
            try results.add(a, .{ .id = null, .content = text, .model = text, .error_type = text, .error_message = text, .stop_reason = text, .image = text });
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}
