// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! One-shot loopback HTTP/1.1 server for provider-adapter tests. It accepts a
//! single connection, records the request head and body, and replies with a
//! canned response, so a test can drive a client's public API end to end
//! against provider-published bytes with no network and no API key.

const std = @import("std");

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    response: []const u8,
    head: []u8 = &.{},
    body: []u8 = &.{},
    failed: ?anyerror = null,
    thread: ?std.Thread = null,

    /// Listen on an ephemeral loopback port and serve `response` (the full
    /// wire bytes: status line, headers, body) to the first connection.
    /// `self` must not move until `join`.
    pub fn start(self: *Server, allocator: std.mem.Allocator, io: std.Io, response: []const u8) !void {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .listener = try address.listen(io, .{ .reuse_address = true }),
            .port = 0,
            .response = response,
        };
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// `http://127.0.0.1:<port>` followed by `path`.
    pub fn url(self: *const Server, buf: []u8, path: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    /// Wait for the exchange to finish; returns the server's own error, if any.
    pub fn join(self: *Server) !void {
        if (self.thread) |t| t.join();
        self.thread = null;
        if (self.failed) |err| return err;
    }

    pub fn deinit(self: *Server) void {
        if (self.thread) |t| t.join();
        self.listener.deinit(self.io);
        self.allocator.free(self.head);
        self.allocator.free(self.body);
    }

    /// The request-target from the request line (path and query).
    pub fn target(self: *const Server) []const u8 {
        const line_end = std.mem.indexOf(u8, self.head, "\r\n") orelse return "";
        var parts = std.mem.splitScalar(u8, self.head[0..line_end], ' ');
        _ = parts.next();
        return parts.next() orelse "";
    }

    /// Value of the first request header named `name` (case-insensitive).
    pub fn header(self: *const Server, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }

    fn run(self: *Server) void {
        self.serve() catch |err| {
            self.failed = err;
        };
    }

    fn serve(self: *Server) !void {
        const stream = try self.listener.accept(self.io);
        defer stream.close(self.io);

        var read_buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var head: std.ArrayList(u8) = .empty;
        errdefer head.deinit(self.allocator);
        var content_length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try head.appendSlice(self.allocator, line);
            if (line.len <= 2) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) {
                const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r\n");
                content_length = try std.fmt.parseInt(usize, value, 10);
            }
        }
        self.head = try head.toOwnedSlice(self.allocator);
        self.body = try reader.interface.readAlloc(self.allocator, content_length);

        var write_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
    }
};

/// A `200 OK` response carrying `body` as `application/json`, closing the
/// connection afterwards.
pub fn okJson(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{body.len},
    ) ++ body;
}

/// A `200 OK` `text/event-stream` response carrying `body`, closing the
/// connection afterwards.
pub fn okEventStream(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{body.len},
    ) ++ body;
}

const common = @import("common.zig");

/// Counts what a tool-aware stream handler emits (`common.StreamEventCallback`).
pub const EventLog = struct {
    text: usize = 0,
    tool_start: usize = 0,
    input_delta: usize = 0,
    block_stop: usize = 0,
    message_stop: usize = 0,
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    stop_reason_seen: bool = false,

    pub fn record(ev: common.StreamEvent, ctx: ?*anyopaque) bool {
        const log: *EventLog = @ptrCast(@alignCast(ctx orelse return false));
        switch (ev) {
            .text_delta => log.text += 1,
            .tool_use_start => log.tool_start += 1,
            .tool_input_delta => log.input_delta += 1,
            .block_stop => log.block_stop += 1,
            .message_stop => |m| {
                log.message_stop += 1;
                log.input_tokens = m.input_tokens;
                log.output_tokens = m.output_tokens;
                log.stop_reason_seen = m.stop_reason != null;
            },
        }
        return true;
    }

    /// Events that carry content: text, tool starts, tool input.
    pub fn content(log: EventLog) usize {
        return log.text + log.tool_start + log.input_delta;
    }
};

/// Collects the text a `common.StreamCallback` receives.
pub const TextLog = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    calls: usize = 0,

    pub fn record(text: []const u8, ctx: ?*anyopaque) bool {
        const log: *TextLog = @ptrCast(@alignCast(ctx orelse return false));
        log.calls += 1;
        const n = @min(text.len, log.buf.len - log.len);
        @memcpy(log.buf[log.len..][0..n], text[0..n]);
        log.len += n;
        return true;
    }

    pub fn written(log: *const TextLog) []const u8 {
        return log.buf[0..log.len];
    }
};

/// Event payloads that are valid JSON but not the object every provider's
/// stream sends. A handler must skip each one.
pub const non_object_events = [_][]const u8{ "[]", "[1,{\"type\":\"x\"}]", "1", "-1e300", "\"text\"", "null", "true" };

/// Responses API (OpenAI, xAI) stream events with each field the handlers
/// read mistyped. None may produce content.
pub const responses_hostile_events = [_][]const u8{
    "{\"type\":1}",
    "{\"type\":[\"response.output_text.delta\"]}",
    "{\"type\":\"response.output_text.delta\",\"delta\":5}",
    "{\"type\":\"response.output_text.delta\",\"delta\":{\"text\":\"x\"}}",
    "{\"type\":\"response.output_item.added\",\"item\":\"x\"}",
    "{\"type\":\"response.output_item.added\",\"item\":[1]}",
    "{\"type\":\"response.output_item.added\",\"item\":{\"type\":7}}",
    "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"call_id\":1,\"name\":\"f\"}}",
    "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":null}}",
    "{\"type\":\"response.function_call_arguments.delta\",\"delta\":[]}",
};

/// `response.completed` events with a mistyped or out-of-range `response`,
/// `status` or `usage`: each must still end the message, with zero tokens
/// and no stop reason.
pub const responses_completed_hostile = [_][]const u8{
    "{\"type\":\"response.completed\",\"response\":\"x\"}",
    "{\"type\":\"response.completed\",\"response\":{\"status\":5,\"usage\":[]}}",
    "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":-1,\"output_tokens\":99999999999}}}",
    "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":1e300,\"output_tokens\":\"9\"}}}",
};

/// A Responses API body whose fields are mistyped everywhere except one
/// `output_text` part ("ok") and one top-level citation. Out-of-range usage
/// and annotation indices are integers past u32.
pub const responses_hostile_body =
    \\{"id":7,"status":[],"usage":{"input_tokens":"x","output_tokens":99999999999},
    \\"output":[1,{"type":2},{"type":"message","content":"x"},
    \\{"type":"message","content":[1,{"type":"output_text","text":5},
    \\{"type":"output_text","text":"ok","annotations":[1,{"type":"url_citation","url":"https://a.example/",
    \\"start_index":99999999999,"end_index":-5}]}]}],
    \\"citations":[1,"https://b.example/"]}
;

/// Function-call items with mistyped call_id / arguments; only `h` is valid.
pub const responses_hostile_tool_body =
    \\{"output":[{"type":"function_call","call_id":1,"name":"f","arguments":"{}"},
    \\{"type":"function_call","call_id":"c","name":"g","arguments":{}},
    \\{"type":"function_call","call_id":"d","name":"h","arguments":"{\"a\":1}"},
    \\"function_call"],"usage":{"input_tokens":-4,"output_tokens":[]}}
;
