//! The tool contract (spec 06): what a tool declares, the registry, the
//! unknown-tool answer, and the two views of a result.

const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const Output = struct {
    /// What the model reads.
    for_model: []const u8,
    /// What the host sees (never sent to the model).
    for_client: Value,

    pub fn isError(o: Output) bool {
        return o.for_client == .object and o.for_client.object.get("error") != null;
    }
};

/// `{"error": msg}` for both views.
pub fn errorOutput(arena: Allocator, msg: []const u8) !Output {
    var o = json.obj(arena);
    try json.put(&o, arena, "error", .{ .string = msg });
    const v: Value = .{ .object = o };
    return .{ .for_model = try json.stringify(arena, v), .for_client = v };
}

/// A plain-JSON result: both views carry the same value.
pub fn jsonOutput(arena: Allocator, v: Value) !Output {
    return .{ .for_model = try json.stringify(arena, v), .for_client = v };
}

pub const Class = enum { auto, confirm, client };

/// What execution may touch besides its input.
pub const Exec = struct {
    arena: Allocator,
    ctx: ?*anyopaque,
    /// The cancel flag; long tools poll it.
    cancelled: *const std.atomic.Value(bool),
};

pub const VTable = struct {
    /// One line for the approval card.
    describe: ?*const fn (tool: *const Tool, arena: Allocator, input: Value) anyerror![]const u8 = null,
    /// Settle a schema-valid input before staging or running: a refusal text,
    /// or null to accept (the input may be rewritten in place).
    vet: ?*const fn (tool: *const Tool, arena: Allocator, input: *Value) anyerror!?[]const u8 = null,
    execute: ?*const fn (tool: *const Tool, ex: *const Exec, input: Value) anyerror!Output = null,
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema: Value,
    class: Class = .auto,
    parallel_safe: bool = false,
    /// The input key a permission rule's argument glob applies to.
    primary_arg: ?[]const u8 = null,
    /// A host client tool staged behind a card before it runs.
    client_confirm: bool = false,
    /// A fixed approval-card line (host client tools).
    fixed_describe: ?[]const u8 = null,
    ctx: ?*anyopaque = null,
    vtable: *const VTable = &.{},
};

pub const Registry = struct {
    list: std.ArrayList(Tool) = .empty,

    /// Insertion order; a second tool with an existing name replaces the
    /// first in its position; an empty name is ignored.
    pub fn add(r: *Registry, gpa: Allocator, t: Tool) !void {
        if (t.name.len == 0) return;
        for (r.list.items) |*x| if (std.mem.eql(u8, x.name, t.name)) {
            x.* = t;
            return;
        };
        try r.list.append(gpa, t);
    }

    pub fn get(r: *const Registry, name: []const u8) ?*const Tool {
        for (r.list.items) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    pub fn names(r: *const Registry, arena: Allocator) ![]const []const u8 {
        const out = try arena.alloc([]const u8, r.list.items.len);
        for (r.list.items, 0..) |t, i| out[i] = t.name;
        return out;
    }
};

/// The description line for a card or the audit trail.
pub fn describe(arena: Allocator, t: *const Tool, input: Value) ![]const u8 {
    if (t.fixed_describe) |d| return d;
    if (t.vtable.describe) |f| return f(t, arena, input);
    if (t.class == .client) return std.fmt.allocPrint(arena, "{s} {s}", .{ t.name, try json.stringify(arena, input) });
    return t.name;
}

fn lower(arena: Allocator, s: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp: u21 = if (i + l <= s.len) std.unicode.utf8Decode(s[i .. i + l]) catch s[i] else s[i];
        try out.append(arena, if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp);
        i += if (i + l <= s.len) l else 1;
    }
    return out.toOwnedSlice(arena);
}

fn levenshtein(arena: Allocator, a: []const u21, b: []const u21) !usize {
    var prev = try arena.alloc(usize, b.len + 1);
    var cur = try arena.alloc(usize, b.len + 1);
    for (prev, 0..) |*x, j| x.* = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        std.mem.swap([]usize, &prev, &cur);
    }
    return prev[b.len];
}

/// `Unknown tool: <name> — …` with near-miss suggestions and the roster.
pub fn unknownToolMessage(arena: Allocator, r: *const Registry, name: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(arena, "Unknown tool: {s} — nothing by that name is offered here.", .{name});
    if (r.list.items.len == 0) {
        try o.appendSlice(arena, " No tools are registered in this session.");
        return o.toOwnedSlice(arena);
    }
    const budget = @max(name.len / 4, 2);
    const Cand = struct { d: usize, n: []const u8 };
    var cands: std.ArrayList(Cand) = .empty;
    const ln = try lower(arena, name);
    for (r.list.items) |t| {
        const d = try levenshtein(arena, ln, try lower(arena, t.name));
        if (d <= budget) try cands.append(arena, .{ .d = d, .n = t.name });
    }
    std.mem.sort(Cand, cands.items, {}, struct {
        fn lt(_: void, x: Cand, y: Cand) bool {
            if (x.d != y.d) return x.d < y.d;
            return std.mem.order(u8, x.n, y.n) == .lt;
        }
    }.lt);
    if (cands.items.len > 0) {
        try o.appendSlice(arena, " Closest real tools: ");
        for (cands.items[0..@min(3, cands.items.len)], 0..) |c, i| {
            if (i > 0) try o.appendSlice(arena, ", ");
            try o.appendSlice(arena, c.n);
        }
        try o.append(arena, '.');
    }
    try o.appendSlice(arena, " Available: ");
    const shown = @min(60, r.list.items.len);
    for (r.list.items[0..shown], 0..) |t, i| {
        if (i > 0) try o.appendSlice(arena, ", ");
        try o.appendSlice(arena, t.name);
    }
    if (r.list.items.len > shown) try o.appendSlice(arena, ", …");
    try o.append(arena, '.');
    return o.toOwnedSlice(arena);
}

/// `<name> was not run: its arguments were not valid JSON (…)`.
pub fn unparsedMessage(arena: Allocator, name: []const u8, marker: Value) ![]const u8 {
    const err = json.getStr(marker, "error") orelse "";
    const received = json.getStr(marker, "received") orelse "";
    const cut = json.getBool(marker, "received_cut") orelse false;
    return std.fmt.allocPrint(arena, "{s} was not run: its arguments were not valid JSON ({s}). Arguments as received{s}: {s}\nSend the call again with valid JSON arguments: escape quotes, backslashes and newlines inside strings. For long text, make several smaller edits.", .{ name, err, if (cut) " (start)" else "", received });
}

test "unknown tool names the near miss" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r: Registry = .{};
    for ([_][]const u8{ "run_command", "read_file", "write_file", "edit_file", "glob", "grep", "list_dir" }) |n| try r.add(a, .{ .name = n, .description = "", .schema = .null });
    const msg = try unknownToolMessage(a, &r, "read_fil");
    try std.testing.expectEqualStrings("Unknown tool: read_fil — nothing by that name is offered here. Closest real tools: read_file. Available: run_command, read_file, write_file, edit_file, glob, grep, list_dir.", msg);
}
