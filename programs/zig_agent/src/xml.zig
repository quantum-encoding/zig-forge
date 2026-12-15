//! Tool calls a model wrote as text (spec 04 §1.5): Claude-style `<invoke>`,
//! Qwen-style `<function=…>`, Hermes `<tool_call>` JSON. Values come back as
//! strings; schema coercion makes them usable.

const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;

pub const Call = struct { name: []const u8, input: json.Value };

/// Calls found in `text`, first shape that yields any. Memory in `arena`.
pub fn recover(arena: Allocator, text: []const u8) ![]Call {
    var out: std.ArrayList(Call) = .empty;
    try claude(arena, text, &out);
    if (out.items.len == 0 and std.mem.indexOf(u8, text, "<function=") != null) try qwen(arena, text, &out);
    if (out.items.len == 0 and std.mem.indexOf(u8, text, "<tool_call>") != null) try hermes(arena, text, &out);
    return out.toOwnedSlice(arena);
}

fn decodeEntities(arena: Allocator, s: []const u8) ![]u8 {
    var cur = try arena.dupe(u8, s);
    const pairs = [_][2][]const u8{
        .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&apos;", "'" }, .{ "&amp;", "&" },
    };
    for (pairs) |p| cur = try std.mem.replaceOwned(u8, arena, cur, p[0], p[1]);
    return cur;
}

/// Parse `name = "v"` / `name='v'` inside a tag; returns the value.
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |at| {
        i = at + name.len;
        if (at > 0 and !std.ascii.isWhitespace(tag[at - 1])) continue;
        var j = i;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or (tag[j] != '"' and tag[j] != '\'')) continue;
        const q = tag[j];
        const end = std.mem.indexOfScalarPos(u8, tag, j + 1, q) orelse return null;
        return tag[j + 1 .. end];
    }
    return null;
}

fn claude(arena: Allocator, text: []const u8, out: *std.ArrayList(Call)) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "<invoke")) |start| {
        const after = start + "<invoke".len;
        if (after < text.len and !std.ascii.isWhitespace(text[after]) and text[after] != '>') {
            pos = after;
            continue;
        }
        const tag_end = std.mem.indexOfScalarPos(u8, text, after, '>') orelse return;
        const name_raw = attr(text[after..tag_end], "name") orelse {
            pos = tag_end + 1;
            continue;
        };
        const close = std.mem.indexOfPos(u8, text, tag_end + 1, "</invoke>") orelse return;
        const body = text[tag_end + 1 .. close];
        var input = json.obj(arena);
        var p: usize = 0;
        while (std.mem.indexOfPos(u8, body, p, "<parameter")) |ps| {
            const pa = ps + "<parameter".len;
            const pt_end = std.mem.indexOfScalarPos(u8, body, pa, '>') orelse break;
            const key_raw = attr(body[pa..pt_end], "name") orelse {
                p = pt_end + 1;
                continue;
            };
            const pc = std.mem.indexOfPos(u8, body, pt_end + 1, "</parameter>") orelse break;
            const val = try decodeEntities(arena, body[pt_end + 1 .. pc]);
            try json.put(&input, arena, try decodeEntities(arena, key_raw), .{ .string = val });
            p = pc + "</parameter>".len;
        }
        try out.append(arena, .{ .name = try decodeEntities(arena, name_raw), .input = .{ .object = input } });
        pos = close + "</invoke>".len;
    }
}

fn unquote(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\''))) return t[1 .. t.len - 1];
    return t;
}

fn qwen(arena: Allocator, text: []const u8, out: *std.ArrayList(Call)) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "<function=")) |start| {
        const ns = start + "<function=".len;
        const ne = std.mem.indexOfScalarPos(u8, text, ns, '>') orelse return;
        const close = std.mem.indexOfPos(u8, text, ne + 1, "</function>") orelse return;
        const body = text[ne + 1 .. close];
        var input = json.obj(arena);
        var p: usize = 0;
        while (std.mem.indexOfPos(u8, body, p, "<parameter=")) |ps| {
            const ks = ps + "<parameter=".len;
            const ke = std.mem.indexOfScalarPos(u8, body, ks, '>') orelse break;
            const pc = std.mem.indexOfPos(u8, body, ke + 1, "</parameter>") orelse break;
            var v = body[ke + 1 .. pc];
            if (v.len > 0 and v[0] == '\n') v = v[1..];
            if (v.len > 0 and v[v.len - 1] == '\n') v = v[0 .. v.len - 1];
            try json.put(&input, arena, try arena.dupe(u8, unquote(body[ks..ke])), .{ .string = try arena.dupe(u8, v) });
            p = pc + "</parameter>".len;
        }
        try out.append(arena, .{ .name = try arena.dupe(u8, unquote(text[ns..ne])), .input = .{ .object = input } });
        pos = close + "</function>".len;
    }
}

fn hermes(arena: Allocator, text: []const u8, out: *std.ArrayList(Call)) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "<tool_call>")) |start| {
        const bs = start + "<tool_call>".len;
        const close = std.mem.indexOfPos(u8, text, bs, "</tool_call>") orelse return;
        pos = close + "</tool_call>".len;
        const v = json.parse(arena, std.mem.trim(u8, text[bs..close], " \t\r\n")) catch continue;
        if (v != .object) continue;
        const name = json.getStr(v, "name") orelse continue;
        const args = json.get(v, "arguments") orelse json.get(v, "parameters");
        const input: json.Value = blk: {
            const a = args orelse break :blk json.emptyObject(arena);
            switch (a) {
                .object => break :blk a,
                .string => |s| {
                    const inner = json.parse(arena, s) catch continue;
                    if (inner != .object) continue;
                    break :blk inner;
                },
                .null => break :blk json.emptyObject(arena),
                else => continue,
            }
        };
        try out.append(arena, .{ .name = name, .input = input });
    }
}

test "claude-style invoke with entities" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const calls = try recover(a.allocator(), "I will read it.\n<invoke name=\"read_file\">\n<parameter name=\"path\">notes&amp;lt;.txt</parameter>\n</invoke>");
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("read_file", calls[0].name);
    try std.testing.expectEqualStrings("notes&lt;.txt", json.getStr(calls[0].input, "path").?);
}

test "qwen and hermes shapes" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const q = try recover(a.allocator(), "<function=glob>\n<parameter=pattern>\n*.md\n</parameter>\n</function>");
    try std.testing.expectEqualStrings("*.md", json.getStr(q[0].input, "pattern").?);
    const h = try recover(a.allocator(), "<tool_call>{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"x\\\"}\"}</tool_call>");
    try std.testing.expectEqualStrings("x", json.getStr(h[0].input, "pattern").?);
}
