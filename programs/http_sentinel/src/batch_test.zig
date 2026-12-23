// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! The batch executor against a loopback provider. The reply is the example
//! response of the Anthropic Messages API reference; see anthropic.zig.

const std = @import("std");
const script = @import("testing/script_server.zig");
const types = @import("batch/types.zig");
const BatchExecutor = @import("batch/executor.zig").BatchExecutor;

const gpa = std.testing.allocator;

const reply_body =
    \\{"id":"msg_013Zva2CMHLNnXjNJJKqJ2EF","type":"message","role":"assistant","content":[{"type":"text","text":"Hi! My name is Claude."}],"model":"claude-sonnet-4-5-20250929","stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":2095,"output_tokens":503}}
;
const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ reply_body.len, reply_body });

fn failure(comptime line: []const u8) script.Step {
    return .{ .respond = "HTTP/1.1 " ++ line ++ "\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" };
}

const Run = struct {
    threaded: std.Io.Threaded,
    env: std.process.Environ.Map,
    requests: [40]types.BatchRequest,
    url_buf: [64]u8,

    fn init(self: *Run) !void {
        self.threaded = .init(gpa, .{});
        self.env = .init(gpa);
        try self.env.put("ANTHROPIC_API_KEY", "test-key");
        for (&self.requests, 1..) |*r, id| r.* = .{ .id = @intCast(id), .provider = .claude, .prompt = "hello", .allocator = gpa };
    }
    fn deinit(self: *Run) void {
        self.env.deinit();
        self.threaded.deinit();
    }
    fn executor(self: *Run, server: *const script.Server, count: usize, concurrency: u32) !BatchExecutor {
        return .initWithIo(gpa, self.threaded.io(), self.requests[0..count], .{
            .input_file = "in.csv",
            .output_file = "out.csv",
            .concurrency = concurrency,
            .retry_count = 1,
            .timeout_ms = 5_000,
            .show_progress = false,
            .base_url = try std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}", .{server.port}),
        }, &self.env);
    }
};

test "BatchExecutor: every request ends as one result, under concurrency" {
    var run: Run = undefined;
    try run.init();
    defer run.deinit();
    const server = try script.Server.startOptions(gpa, run.threaded.io(), &.{&.{.{ .respond = reply }}}, true);
    defer server.finish();
    var ex = try run.executor(server, run.requests.len, 8);
    defer ex.deinit();
    try ex.execute();
    const results = try ex.getResults();
    try std.testing.expectEqual(run.requests.len, results.len);
    for (results, 1..) |r, id| {
        try std.testing.expectEqual(@as(u32, @intCast(id)), r.id);
        const response = r.response orelse {
            std.debug.print("request {d} failed: {s}\n", .{ id, r.error_message orelse "no reason given" });
            return error.RequestFailed;
        };
        try std.testing.expectEqualStrings("Hi! My name is Claude.", response);
        try std.testing.expectEqual(@as(u32, 2095), r.input_tokens);
        try std.testing.expectEqual(@as(u32, 503), r.output_tokens);
    }
    try std.testing.expectEqual(run.requests.len, server.requestCount());
}

test "BatchExecutor: repeats a request the provider refused, not one it may have billed or rejected" {
    const Case = struct { first: script.Step, sent: usize, ok: bool };
    const cases = [_]Case{
        .{ .first = failure("429 Too Many Requests"), .sent = 2, .ok = true },
        .{ .first = failure("500 Internal Server Error"), .sent = 2, .ok = true },
        .{ .first = failure("529 Overloaded"), .sent = 2, .ok = true },
        .{ .first = .drop, .sent = 1, .ok = false },
        .{ .first = failure("400 Bad Request"), .sent = 1, .ok = false },
        .{ .first = failure("401 Unauthorized"), .sent = 1, .ok = false },
    };
    for (cases) |c| {
        var run: Run = undefined;
        try run.init();
        defer run.deinit();
        const server = try script.Server.start(gpa, run.threaded.io(), &.{ &.{c.first}, &.{.{ .respond = reply }} });
        defer server.finish();
        var ex = try run.executor(server, 1, 1);
        defer ex.deinit();
        try ex.execute();
        const results = try ex.getResults();
        try std.testing.expectEqual(c.sent, server.requestCount());
        try std.testing.expectEqual(c.ok, results[0].response != null);
        try std.testing.expectEqual(c.ok, results[0].error_message == null);
        try std.testing.expectEqual(@as(u32, @intFromBool(!c.ok)), ex.failed.load(.monotonic));
    }
}

test "BatchExecutor: timeout_ms bounds a request" {
    var run: Run = undefined;
    try run.init();
    defer run.deinit();
    const server = try script.Server.startOptions(gpa, run.threaded.io(), &.{&.{.hold}}, true);
    defer server.finish();
    var ex = try run.executor(server, 1, 1);
    defer ex.deinit();
    ex.config.timeout_ms = 80;
    const started = std.Io.Timestamp.now(run.threaded.io(), .awake);
    try ex.execute();
    try std.testing.expect(started.untilNow(run.threaded.io(), .awake).toMilliseconds() < 9_000);
    try std.testing.expectEqualStrings("Timeout", (try ex.getResults())[0].error_message.?);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "BatchExecutor: a failed row carries the provider's explanation, and an unpriced model no cost" {
    var run: Run = undefined;
    try run.init();
    defer run.deinit();
    const body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"max_tokens: too large\"}}";
    const refused = std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    const server = try script.Server.start(gpa, run.threaded.io(), &.{&.{.{ .respond = refused }}});
    defer server.finish();
    var ex = try run.executor(server, 1, 1);
    defer ex.deinit();
    try ex.execute();
    const result = &(try ex.getResults())[0];
    try std.testing.expectStringStartsWith(result.error_message.?, "InvalidRequest: ");
    try std.testing.expect(std.mem.indexOf(u8, result.error_message.?, "max_tokens: too large") != null);
    try std.testing.expectEqual(null, result.cost);
    const row = try result.toCsv(gpa);
    defer gpa.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, ",0,0,,") != null);
}
