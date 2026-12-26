// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! What the providers of structured output have in common.

const std = @import("std");
const reply = @import("../../reply.zig");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Error = types.StructuredError;

/// JSON that is written as it is.
pub const Raw = struct {
    json: []const u8,

    pub fn jsonStringify(self: Raw, jw: anytype) !void {
        try jw.print("{s}", .{self.json});
    }
};

pub const Message = struct { role: []const u8, content: []const u8 };

/// The system's message, if there is one, and the user's.
pub fn messages(buf: *[2]Message, system: ?[]const u8, prompt: []const u8) []const Message {
    buf[1] = .{ .role = "user", .content = prompt };
    buf[0] = .{ .role = "system", .content = system orelse return buf[1..] };
    return buf;
}

pub fn payload(allocator: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
}

const Finder = fn (std.json.Value) Error![]const u8;

/// Sends the request, and returns what `find` takes from the reply.
pub fn generate(allocator: Allocator, who: []const u8, url: []const u8, headers: []const std.http.Header, body: []const u8, usage: Usage, find: Finder) !types.StructuredResponse {
    var response = try reply.ask(allocator, who, url, headers, body);
    defer response.deinit();
    return parse(allocator, response.body, usage, find);
}

/// Where a reply has its numbers of tokens.
pub const Usage = struct { object: []const u8, input: []const u8, output: []const u8 };

pub fn parse(allocator: Allocator, body: []const u8, usage: Usage, find: Finder) !types.StructuredResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.ParseError;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return Error.InvalidResponse;
    if (reply.at(root, .{"error"})) |e| if (e != .null) {
        std.debug.print("{f}\n", .{reply.lines(reply.text(e, .{"message"}) orelse "The reply is an error")});
        return Error.InvalidRequest;
    };

    const text = try find(root);
    if (!try std.json.validate(allocator, text)) return Error.InvalidResponse;

    const input = if (reply.at(root, .{usage.object})) |u| reply.count(u, .{usage.input}) else 0;
    const output = if (reply.at(root, .{usage.object})) |u| reply.count(u, .{usage.output}) else 0;
    const raw = try allocator.dupe(u8, body);
    errdefer allocator.free(raw);
    return .{
        .json_output = try allocator.dupe(u8, text),
        .raw_response = raw,
        .usage = if (reply.at(root, .{usage.object}) != null) .{ .input_tokens = input, .output_tokens = output, .total_tokens = input +| output } else null,
        .allocator = allocator,
    };
}

/// The text of a reply in the form of OpenAI's chat completions.
pub fn chatText(root: std.json.Value) Error![]const u8 {
    if (reply.text(root, .{ "choices", 0, "finish_reason" })) |reason| {
        if (std.mem.eql(u8, reason, "length")) return Error.MaxTokensExceeded;
    }
    if (reply.text(root, .{ "choices", 0, "message", "refusal" }) != null) return Error.RefusalError;
    return reply.text(root, .{ "choices", 0, "message", "content" }) orelse Error.InvalidResponse;
}

pub const chat_usage: Usage = .{ .object = "usage", .input = "prompt_tokens", .output = "completion_tokens" };

pub const odd = "a\"b\\c\nd\x01";

/// A request with characters that JSON escapes in each of its strings.
pub fn oddPayload(comptime build: anytype) !std.json.Parsed(std.json.Value) {
    const a = std.testing.allocator;
    var name = odd.*;
    var schema_json = "{\"type\":\"object\"}".*;
    const schema: types.Schema = .{ .name = &name, .description = null, .schema_json = &schema_json, .allocator = a };
    const body = try build(a, odd, types.StructuredRequest{ .prompt = odd, .system_prompt = odd, .schema = &schema, .max_tokens = 9 });
    defer a.free(body);
    return std.json.parseFromSlice(std.json.Value, a, body, .{ .allocate = .alloc_always });
}

pub fn expectText(root: std.json.Value, path: anytype, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, reply.text(root, path) orelse return error.NoText);
}

test "numbers and texts of a chat reply" {
    const a = std.testing.allocator;
    var ok = try parse(a,
        \\{"choices":[{"message":{"content":"{\"n\":1}"}}],"usage":{"prompt_tokens":-4,"completion_tokens":99999999999}}
    , chat_usage, chatText);
    defer ok.deinit();
    try std.testing.expectEqualStrings("{\"n\":1}", ok.json_output);
    try std.testing.expectEqual(0, ok.usage.?.input_tokens);
    try std.testing.expectEqual(std.math.maxInt(u32), ok.usage.?.total_tokens);
    for ([_]struct { []const u8, Error }{
        .{ "[]", Error.InvalidResponse },
        .{ "{\"choices\":[7]}", Error.InvalidResponse },
        .{ "{\"error\":{\"message\":7}}", Error.InvalidRequest },
        .{ "{\"choices\":[{\"finish_reason\":\"length\"}]}", Error.MaxTokensExceeded },
        .{ "{\"choices\":[{\"message\":{\"content\":\"no JSON\"}}]}", Error.InvalidResponse },
    }) |c| try std.testing.expectError(c[1], parse(a, c[0], chat_usage, chatText));
}
