//! The conversation as the frontend shows it, built from the event stream: operator
//! messages, streamed prose and thinking, tool cards and their results, steers, and notices.
//! Text deltas append to the entry they continue, so a reply streams into one block.

const std = @import("std");
const ev = @import("event.zig");
const policy = @import("policy.zig");

pub const Kind = enum { user, assistant, thinking, steered, queued_steer, info, warn, err, tool };

pub const ToolState = enum {
    /// The model is still writing the call's input.
    streaming,
    executing,
    /// Staged behind a card, waiting for a decision.
    staged,
    /// Handed to the host (a client tool).
    client,
    done,
    failed,
    /// A card answered confirm.
    allowed,
    /// A card answered reject.
    denied,
    /// Never ran: interrupted, replayed, clipped.
    not_run,
};

pub const Tool = struct {
    id: []u8,
    name: []u8,
    /// Compact JSON of the input, once known.
    input: ?[]u8 = null,
    /// `run_command`'s display string (argv / pipeline joined), once known.
    command: ?[]u8 = null,
    /// What the call is about: the input's `path`, `url` or `pattern`.
    path: ?[]u8 = null,
    chars: u64 = 0,
    state: ToolState = .streaming,
    /// The card's description (`action_staged`).
    description: ?[]u8 = null,
    /// What the model was sent (`tool_result.preview`) or the resolved result's text.
    preview: ?[]u8 = null,
    /// `data.status` of a command result.
    exit_status: ?i64 = null,
    /// How the card was answered and by whom ("allowed by tier auto", the matrix's reason).
    note: ?[]u8 = null,
};

pub const Entry = struct {
    kind: Kind,
    text: std.ArrayListUnmanaged(u8) = .empty,
    tool: ?*Tool = null,
};

pub const Transcript = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    /// Bumped on every change, so a view can tell whether to lay out again.
    version: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Transcript {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.entries.items) |*e| self.freeEntry(e);
        self.entries.deinit(self.allocator);
    }

    fn freeEntry(self: *Transcript, e: *Entry) void {
        e.text.deinit(self.allocator);
        if (e.tool) |t| {
            const a = self.allocator;
            a.free(t.id);
            a.free(t.name);
            inline for (.{ "input", "command", "path", "description", "preview", "note" }) |f| {
                if (@field(t, f)) |s| a.free(s);
            }
            a.destroy(t);
        }
    }

    /// Append an entry of `kind` holding `text`.
    pub fn add(self: *Transcript, kind: Kind, text: []const u8) !void {
        var e = Entry{ .kind = kind };
        try e.text.appendSlice(self.allocator, text);
        errdefer e.text.deinit(self.allocator);
        try self.entries.append(self.allocator, e);
        self.version += 1;
    }

    pub fn addFmt(self: *Transcript, kind: Kind, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(s);
        try self.add(kind, s);
    }

    /// Text that continues the last entry when it is the same kind, else starts one.
    fn appendText(self: *Transcript, kind: Kind, text: []const u8) !void {
        if (self.entries.items.len > 0) {
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.kind == kind) {
                try last.text.appendSlice(self.allocator, text);
                self.version += 1;
                return;
            }
        }
        try self.add(kind, text);
    }

    pub fn findTool(self: *Transcript, id: []const u8) ?*Tool {
        var i = self.entries.items.len;
        while (i > 0) : (i -= 1) {
            if (self.entries.items[i - 1].tool) |t| {
                if (std.mem.eql(u8, t.id, id)) return t;
            }
        }
        return null;
    }

    fn toolFor(self: *Transcript, id: []const u8, name: []const u8) !*Tool {
        if (self.findTool(id)) |t| return t;
        const t = try self.allocator.create(Tool);
        errdefer self.allocator.destroy(t);
        t.* = .{ .id = try self.allocator.dupe(u8, id), .name = try self.allocator.dupe(u8, name) };
        try self.entries.append(self.allocator, .{ .kind = .tool, .tool = t });
        return t;
    }

    fn setStr(self: *Transcript, slot: *?[]u8, value: []const u8) !void {
        if (slot.*) |old| self.allocator.free(old);
        slot.* = try self.allocator.dupe(u8, value);
    }

    fn setInput(self: *Transcript, t: *Tool, input: std.json.Value) !void {
        if (input == .null) return;
        const json = try ev.compactJson(self.allocator, input);
        if (t.input) |old| self.allocator.free(old);
        t.input = json;
        if (try policy.displayCommand(self.allocator, input)) |cmd| {
            if (t.command) |old| self.allocator.free(old);
            t.command = cmd;
        }
        if (input == .object) {
            if (input.object.get("path")) |p| if (p == .string) try self.setStr(&t.path, p.string);
            if (input.object.get("url")) |p| if (p == .string) try self.setStr(&t.path, p.string);
            if (input.object.get("pattern")) |p| if (p == .string and t.path == null) try self.setStr(&t.path, p.string);
        }
    }

    pub fn setNote(self: *Transcript, t: *Tool, note: []const u8) !void {
        try self.setStr(&t.note, note);
        self.version += 1;
    }

    /// Apply one event to the transcript. Turn control (cards, done) is the app's.
    pub fn apply(self: *Transcript, e: ev.Event) !void {
        self.version += 1;
        switch (e) {
            .text => |t| try self.appendText(.assistant, t),
            .thinking => |t| try self.appendText(.thinking, t),
            .steered => |t| {
                // The queued line it came from (if this frontend typed it) becomes the fold.
                var i = self.entries.items.len;
                while (i > 0) : (i -= 1) {
                    const q = &self.entries.items[i - 1];
                    if (q.kind == .queued_steer and std.mem.eql(u8, q.text.items, t)) {
                        var moved = self.entries.orderedRemove(i - 1);
                        moved.kind = .steered;
                        try self.entries.append(self.allocator, moved);
                        return;
                    }
                }
                try self.add(.steered, t);
            },
            .tool_start => |s| _ = try self.toolFor(s.id, s.name),
            .tool_input_progress => |p| {
                const t = try self.toolFor(p.id, p.name);
                t.chars = p.chars;
                if (p.path) |path| try self.setStr(&t.path, path);
            },
            .tool_executing => |x| {
                const t = try self.toolFor(x.id, x.name);
                t.state = .executing;
                try self.setInput(t, x.input);
            },
            .tool_result => |r| {
                const t = try self.toolFor(r.id, r.name);
                if (try helperReports(self.allocator, r.data)) |text| {
                    if (t.preview) |old| self.allocator.free(old);
                    t.preview = text;
                } else try self.setStr(&t.preview, r.preview);
                t.state = classifyResult(r.preview, r.data);
                if (r.data == .object) {
                    if (r.data.object.get("status")) |s| if (s == .integer) {
                        t.exit_status = s.integer;
                    };
                }
            },
            .action_staged => |s| {
                const t = try self.toolFor(s.id, s.tool);
                t.state = .staged;
                try self.setInput(t, s.input);
                try self.setStr(&t.description, s.description);
            },
            .client_tool => |c| {
                const t = try self.toolFor(c.id, c.tool);
                t.state = .client;
                try self.setInput(t, c.input);
            },
            .action_resolved => |r| {
                const t = self.findTool(r.id) orelse return;
                const rejected = std.mem.eql(u8, r.decision, "reject");
                t.state = if (rejected) .denied else .allowed;
                if (r.result != .null) {
                    const text = try resultText(self.allocator, r.result);
                    if (t.preview) |old| self.allocator.free(old);
                    t.preview = text;
                    if (r.result == .object) {
                        if (r.result.object.get("status")) |s| if (s == .integer) {
                            t.exit_status = s.integer;
                        };
                    }
                }
            },
            .retry => |r| try self.addFmt(.warn, "retrying ({s}, attempt {d}): {s}", .{ r.phase, r.attempt, r.reason }),
            .estimate => |x| try self.addFmt(.info, "estimated input {d} tokens, about ${d}", .{ x.input_tokens, x.approx_cost }),
            .context_window => |c| try self.addFmt(.info, "context window of {s} is {d} tokens (was {d}; {s})", .{ c.model, c.tokens, c.previous, c.source }),
            .tool_results_cleared => |c| try self.addFmt(.info, "cleared {d} old tool results: {d} -> {d} tokens", .{ c.cleared, c.tokens_before, c.tokens_after }),
            .compaction => |c| try self.addFmt(.info, "compacted {d} units: {d} -> {d} tokens", .{ c.dropped_units, c.tokens_before, c.tokens_after }),
            .refusal => |r| try self.addFmt(.warn, "refused: {s}", .{r.message}),
            .@"error" => |m| try self.add(.err, m),
            // Nothing runs after a turn: a call without a result was cut off.
            .done => for (self.entries.items) |x| if (x.tool) |t| switch (t.state) {
                .streaming, .executing => {
                    t.state = .not_run;
                    try self.setStr(&t.preview, "stopped");
                },
                else => {},
            },
            else => {},
        }
    }
};

/// The start of what each helper reported, a line for each; null for any other result.
fn helperReports(allocator: std.mem.Allocator, data: std.json.Value) !?[]u8 {
    if (data != .object) return null;
    const list = data.object.get("helpers") orelse return null;
    if (list != .array) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (list.array.items, 1..) |h, n| {
        if (h != .object) continue;
        const failed = h.object.get("failed");
        const said = failed orelse h.object.get("report") orelse continue;
        if (said != .string) continue;
        const text = std.mem.trim(u8, said.string, " \t\r\n");
        const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        var end = @min(line.len, 200);
        while (end > 0 and end < line.len and line[end] & 0xC0 == 0x80) end -= 1;
        const s = try std.fmt.allocPrint(allocator, "{s}{d}: {s}{s}{s}", .{ if (out.items.len > 0) "\n" else "", n, if (failed != null) "failed: " else "", line[0..end], if (end < text.len) " \u{2026}" else "" });
        defer allocator.free(s);
        try out.appendSlice(allocator, s);
    }
    return try out.toOwnedSlice(allocator);
}

/// A result the model reads as a failure: an `{"error": …}` payload, a nonzero exit, a
/// call that never ran.
fn classifyResult(preview: []const u8, data: std.json.Value) ToolState {
    if (data == .object) {
        const o = data.object;
        inline for (.{ "interrupted", "replayed", "clipped", "loop_guard", "denied_by_rule" }) |k| {
            if (o.get(k) != null) return .not_run;
        }
        if (o.get("error") != null) return .failed;
        if (o.get("status")) |s| if (s == .integer and s.integer != 0) return .failed;
    }
    if (std.mem.startsWith(u8, preview, "{\"error\"")) return .failed;
    return .done;
}

/// Readable text of an `action_resolved.result`: a command's output, a rejection's reason,
/// else the compact JSON.
fn resultText(allocator: std.mem.Allocator, v: std.json.Value) ![]u8 {
    if (v == .object) {
        const o = v.object;
        if (o.get("output")) |out| if (out == .string) {
            const status = if (o.get("status")) |s| (if (s == .integer) s.integer else 0) else 0;
            return std.fmt.allocPrint(allocator, "exit {d}\n{s}", .{ status, out.string });
        };
        if (o.get("reason")) |r| if (r == .string) return allocator.dupe(u8, r.string);
    }
    if (v == .string) return allocator.dupe(u8, v.string);
    return ev.compactJson(allocator, v);
}

test "text deltas stream into one entry; a tool round splits them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t = Transcript.init(std.testing.allocator);
    defer t.deinit();
    const lines = [_][]const u8{
        "{\"type\":\"text\",\"content\":\"Hello\"}",
        "{\"type\":\"text\",\"content\":\" there.\"}",
        "{\"type\":\"tool_start\",\"id\":\"c1\",\"name\":\"read_file\"}",
        "{\"type\":\"tool_executing\",\"id\":\"c1\",\"name\":\"read_file\",\"input\":{\"path\":\"notes.txt\"}}",
        "{\"type\":\"tool_result\",\"id\":\"c1\",\"name\":\"read_file\",\"preview\":\"alpha\",\"data\":{\"path\":\"notes.txt\"}}",
        "{\"type\":\"text\",\"content\":\"Done.\"}",
    };
    for (lines) |l| try t.apply(try ev.parse(arena.allocator(), l));
    try std.testing.expectEqual(@as(usize, 3), t.entries.items.len);
    try std.testing.expectEqualStrings("Hello there.", t.entries.items[0].text.items);
    const tool = t.entries.items[1].tool.?;
    try std.testing.expectEqual(ToolState.done, tool.state);
    try std.testing.expectEqualStrings("notes.txt", tool.path.?);
}

test "a call cut off by the end of its turn is stopped, not running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t = Transcript.init(std.testing.allocator);
    defer t.deinit();
    for ([_][]const u8{
        "{\"type\":\"tool_executing\",\"id\":\"a\",\"name\":\"grep\",\"input\":{\"pattern\":\"x\"}}",
        "{\"type\":\"action_staged\",\"id\":\"b\",\"tool\":\"run_command\",\"input\":{\"argv\":[\"ls\"]},\"description\":\"d\"}",
        "{\"type\":\"done\",\"reason\":\"cancelled\"}",
    }) |l| try t.apply(try ev.parse(arena.allocator(), l));
    try std.testing.expectEqual(ToolState.not_run, t.entries.items[0].tool.?.state);
    try std.testing.expectEqualStrings("stopped", t.entries.items[0].tool.?.preview.?);
    try std.testing.expectEqual(ToolState.staged, t.entries.items[1].tool.?.state);
}

test "a resolved card carries the command's output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t = Transcript.init(std.testing.allocator);
    defer t.deinit();
    const lines = [_][]const u8{
        "{\"type\":\"action_staged\",\"id\":\"call_r\",\"tool\":\"run_command\",\"input\":{\"argv\":[\"python3\",\"-c\",\"print(1)\"]},\"description\":\"d\"}",
        "{\"type\":\"action_resolved\",\"id\":\"call_r\",\"decision\":\"confirm\",\"result\":{\"command\":\"python3 -c 'print(1)'\",\"status\":0,\"output\":\"1\\n\",\"timed_out\":false}}",
    };
    for (lines) |l| try t.apply(try ev.parse(arena.allocator(), l));
    const tool = t.entries.items[0].tool.?;
    try std.testing.expectEqual(ToolState.allowed, tool.state);
    try std.testing.expectEqualStrings("python3 -c 'print(1)'", tool.command.?);
    try std.testing.expectEqualStrings("exit 0\n1\n", tool.preview.?);
}
