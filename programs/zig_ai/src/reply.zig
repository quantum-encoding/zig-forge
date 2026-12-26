// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! What a server answered, by the kind that is needed. A server can answer anything, so
//! whatever is of another kind counts as not there, and never crashes.

const std = @import("std");
const HttpClient = @import("http-sentinel").HttpClient;
const arguments = @import("agent/tools/arguments.zig");

const Value = std.json.Value;

/// The value at `path`, a tuple of names and places: `.{ "choices", 0, "message" }`.
pub fn at(from: Value, path: anytype) ?Value {
    var v = from;
    inline for (path) |step| {
        if (comptime @typeInfo(@TypeOf(step)) == .comptime_int) {
            if (v != .array or v.array.items.len <= step) return null;
            v = v.array.items[step];
        } else {
            if (v != .object) return null;
            v = v.object.get(step) orelse return null;
        }
    }
    return v;
}

pub fn text(from: Value, path: anytype) ?[]const u8 {
    const v = at(from, path) orelse return null;
    return if (v == .string) v.string else null;
}

/// Empty if there is no list.
pub fn list(from: Value, path: anytype) []const Value {
    const v = at(from, path) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

/// A number of tokens or things: 0 if there is none, and at most what fits.
pub fn count(from: Value, path: anytype) u32 {
    const v = at(from, path) orelse return 0;
    return if (v == .integer) std.math.lossyCast(u32, v.integer) else 0;
}

pub fn isTrue(from: Value, path: anytype) bool {
    const v = at(from, path) orelse return false;
    return v == .bool and v.bool;
}

/// For the terminal: on one line, or with its own new lines, and nothing that the terminal
/// would act on.
pub const line = arguments.line;
pub const lines = arguments.lines;

/// A column of a table: on one line, and filled up with spaces to `width` characters.
pub fn padded(s: []const u8, width: usize) Padded {
    return .{ .text = s, .width = width };
}

pub const Padded = struct {
    text: []const u8,
    width: usize,

    pub fn format(self: Padded, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try line(self.text).format(out);
        try out.splatByteAll(' ', self.width -| (std.unicode.utf8CountCodepoints(self.text) catch self.text.len));
    }
};

/// The longest that one reply may take, from the request to its last byte: a server that sends
/// a little now and then would hold us for good.
pub const longest_ms = 30 * std.time.ms_per_min;

pub fn client(allocator: std.mem.Allocator) !HttpClient {
    var c = try HttpClient.init(allocator);
    c.request_timeout_ns = longest_ms * std.time.ns_per_ms;
    return c;
}

/// An error's text, as much of it as a person reads.
pub fn failed(who: []const u8, status: std.http.Status, body: []const u8) void {
    std.debug.print("{s} error: HTTP {d}\n{f}\n", .{ who, @backingInt(status), lines(body[0..@min(body.len, 4000)]) });
}

/// Sends `payload`, or asks if it is null. Any answer but a good one is shown, and an error.
pub fn ask(allocator: std.mem.Allocator, who: []const u8, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8) !HttpClient.Response {
    var c = try client(allocator);
    defer c.deinit();
    var response = if (payload) |p| try c.post(url, headers, p) else try c.get(url, headers);
    switch (response.status) {
        .ok, .created, .accepted => return response,
        else => |status| {
            defer response.deinit();
            failed(who, status, response.body);
            return error.ApiError;
        },
    }
}

/// Whether a name that a server gave can go into the path of the next request, and stays there.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > 512 or name[0] == '/' or std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '/', ':', '~' => {},
        else => return false,
    };
    return true;
}

/// Writes a reply to the file that the user named.
pub fn save(path: []const u8, content: []const u8) !void {
    const path_z = try std.posix.toPosixPath(path);
    const file = std.c.fopen(&path_z, "w") orelse return error.FileOpenFailed;
    const written = std.c.fwrite(content.ptr, 1, content.len, file);
    if (std.c.fclose(file) != 0 or written != content.len) return error.WriteError;
}

/// JSON that is also plain text for the terminal.
pub fn printJson(allocator: std.mem.Allocator, value: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{ .escape_unicode = true });
    defer allocator.free(json);
    std.debug.print("{s}\n", .{json});
}

test "names that stay in the path" {
    for ([_][]const u8{ "v1_abc-D", "models/m/operations/o.1", "interactions/x" }) |n| try std.testing.expect(isName(n));
    for ([_][]const u8{ "", "/x", "a/../b", "a?b=c", "a b", "a#b", "a%2e", "a\r\n", "@host" }) |n| try std.testing.expect(!isName(n));
}

test "a reply of any kind" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Value, a,
        \\{"a":[{"b":"c"},7],"n":-1,"m":4294967296,"f":1e300,"ok":7,"t":true,"z":null}
    , .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("c", text(v, .{ "a", 0, "b" }).?);
    try std.testing.expectEqual(null, text(v, .{ "a", 1, "b" }));
    try std.testing.expectEqual(null, text(v, .{ "a", 2 }));
    try std.testing.expectEqual(null, text(v, .{ "a", "b" }));
    try std.testing.expectEqual(null, text(v, .{ 0, "a" }));
    try std.testing.expectEqual(null, text(v, .{"n"}));
    try std.testing.expectEqual(2, list(v, .{"a"}).len);
    try std.testing.expectEqual(0, list(v, .{"n"}).len);
    try std.testing.expectEqual(0, count(v, .{"n"}));
    try std.testing.expectEqual(std.math.maxInt(u32), count(v, .{"m"}));
    try std.testing.expectEqual(0, count(v, .{"f"}));
    try std.testing.expectEqual(7, count(v, .{ "a", 1 }));
    try std.testing.expect(isTrue(v, .{"t"}));
    try std.testing.expect(!isTrue(v, .{"ok"}));
    for ([_]Value{ .null, .{ .integer = 1 }, .{ .string = "s" }, .{ .bool = true } }) |other| {
        try std.testing.expectEqual(null, at(other, .{"a"}));
        try std.testing.expectEqual(null, at(other, .{0}));
    }
}
