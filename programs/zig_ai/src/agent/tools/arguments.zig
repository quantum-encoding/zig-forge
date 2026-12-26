// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! What a model gives a tool, by the type that the tool needs. A model writes whatever it
//! likes, so any other type is an error and never a crash.

const std = @import("std");

const Value = std.json.Value;
const Error = error{InvalidArguments};

pub fn object(v: Value) Error!std.json.ObjectMap {
    return if (v == .object) v.object else error.InvalidArguments;
}

/// Without a zero byte, at which the system would end a path or an argument.
pub fn string(v: Value) Error![]const u8 {
    if (v != .string or std.mem.indexOfScalar(u8, v.string, 0) != null) return error.InvalidArguments;
    return v.string;
}

pub fn text(v: Value) Error![]const u8 {
    return if (v == .string) v.string else error.InvalidArguments;
}

pub fn boolean(v: Value) Error!bool {
    return if (v == .bool) v.bool else error.InvalidArguments;
}

pub fn integer(comptime T: type, v: Value) Error!T {
    if (v != .integer) return error.InvalidArguments;
    return std.math.cast(T, v.integer) orelse error.InvalidArguments;
}

/// The caller owns the list and each string.
pub fn strings(allocator: std.mem.Allocator, v: Value) ![]const []const u8 {
    if (v != .array) return error.InvalidArguments;
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    for (v.array.items) |item| {
        const s = try allocator.dupe(u8, try string(item));
        errdefer allocator.free(s);
        try out.append(allocator, s);
    }
    return out.toOwnedSlice(allocator);
}

/// The arguments for a person who has to decide: one line for each, and nothing in them that
/// the terminal would act on. Of a file's new content only the start is shown, with its size.
/// Null if they are no arguments.
pub fn describe(allocator: std.mem.Allocator, json: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = parsed.value.object.iterator();
    while (it.next()) |e| {
        try out.appendSlice(allocator, "  ");
        try appendPlain(allocator, &out, e.key_ptr.*);
        try out.appendSlice(allocator, ": ");
        if (e.value_ptr.* == .string) {
            const s = e.value_ptr.string;
            const max = 500;
            if (std.mem.eql(u8, e.key_ptr.*, "content") and s.len > max) {
                try appendPlain(allocator, &out, s[0..max]);
                try out.print(allocator, " ... ({d} bytes in all)", .{s.len});
            } else try appendPlain(allocator, &out, s);
        } else {
            const s = try std.json.Stringify.valueAlloc(allocator, e.value_ptr.*, .{});
            defer allocator.free(s);
            try appendPlain(allocator, &out, s);
        }
        try out.append(allocator, '\n');
    }
    return try out.toOwnedSlice(allocator);
}

/// Appends `s` with every control character, and those that hide or turn text, as an escape.
pub fn appendPlain(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.print(allocator, "{f}", .{line(s)});
}

/// What a model wrote, for the terminal: `{f}` prints it with escapes as `appendPlain` does.
pub fn line(s: []const u8) Plain {
    return .{ .text = s, .lines = false };
}

/// The same, with tabs and new lines as they are.
pub fn lines(s: []const u8) Plain {
    return .{ .text = s, .lines = true };
}

pub const Plain = struct {
    text: []const u8,
    lines: bool,

    pub fn format(self: Plain, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = self.text;
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
            const char: ?u21 = if (n > 0 and i + n <= s.len) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
            if (char) |c| {
                const plain = switch (c) {
                    '\t', '\n' => self.lines,
                    0...8, 0xb...0x1f, 0x7f...0x9f, 0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff, 0xe0000...0xe0fff => false,
                    else => true,
                };
                if (plain) {
                    try out.writeAll(s[i..][0..n]);
                } else if (c == '\n') try out.writeAll("\\n") else try out.print("\\u{{{x}}}", .{c});
                i += n;
            } else {
                try out.print("\\x{x:0>2}", .{s[i]});
                i += 1;
            }
        }
    }
};

test "what a person is shown" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "{\"path\":\"a\",\"n\":3}", "  path: a\n  n: 3\n" },
        .{ "{\"command\":\"ls \\u001b[2K\\rx\\nAllow\"}", "  command: ls \\u{1b}[2K\\u{d}x\\nAllow\n" },
        .{ "{\"reason\":\"\\u202egnp \\u009bé\"}", "  reason: \\u{202e}gnp \\u{9b}é\n" },
        .{ "{\"a\\u0007\":[\"\\u001b\"]}", "  a\\u{7}: [\"\\u001b\"]\n" },
    };
    for (cases) |c| {
        const got = (try describe(a, c[0])).?;
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
    try std.testing.expectEqual(null, try describe(a, "{\"path\":"));
    try std.testing.expectEqual(null, try describe(a, "[]"));

    // The path is shown however long the content before it is.
    const long: [3000]u8 = @splat('x');
    const json = try std.fmt.allocPrint(a, "{{\"content\":\"{s}\",\"path\":\"/etc/x\"}}", .{long});
    defer a.free(json);
    const got = (try describe(a, json)).?;
    defer a.free(got);
    try std.testing.expect(std.mem.endsWith(u8, got, "xxx ... (3000 bytes in all)\n  path: /etc/x\n"));
    try std.testing.expect(got.len < 600);
}

test "bytes that are no text" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try appendPlain(a, &out, "a\xff\xc3");
    try std.testing.expectEqualStrings("a\\xff\\xc3", out.items);
}

test "a model's text on the terminal" {
    const a = std.testing.allocator;
    const got = try std.fmt.allocPrint(a, "{f}|{f}", .{ lines("a\n\tb\r\x1b[2J\u{9b}\u{202e}é"), line("a\n\tb") });
    defer a.free(got);
    try std.testing.expectEqualStrings("a\n\tb\\u{d}\\u{1b}[2J\\u{9b}\\u{202e}é|a\\n\\u{9}b", got);
}
