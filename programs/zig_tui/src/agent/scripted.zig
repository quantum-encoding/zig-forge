//! ScriptedAgent: an AgentHost that replays recorded event sequences with controllable
//! timing. The test suite and `zigix_agent --demo` run on it; no runtime, no network.
//!
//! A script is a list of turns; each operator message plays the next one. A turn is steps:
//! - `emit`: one event line, released when its time comes (`pump`);
//! - `steer_point`: the top of a loop iteration (`03` §1.3 step 1): every queued steer is
//!   emitted as `steered` here, in typed order;
//! - `hold`: the stream stays open until cancel or interject (the `ffi_cancel` recording);
//! - `pause`: the turn ended `done awaiting_confirmation`; the operator's decision picks
//!   which recorded continuation plays.
//!
//! Recordings come from `programs/zig_agent/conformance/scenarios` (`fromRecording`). What the
//! runtime itself generates is generated here the way the spec says: cancel emits
//! `error Cancelled.` + `done error` (`03` §1.13); steers fold at steer points; an interject
//! closes surfaced tool calls with `not executed: interrupted by the operator`, then
//! `usage`, then folds the text (`03` §1.6). Card decisions go through the tier matrix
//! (`policy.zig`). Everything else is replayed as recorded, whatever the tier: the scripted
//! agent does not re-derive a recording.

const std = @import("std");
const host = @import("host.zig");
const policy = @import("policy.zig");
const platform = @import("../platform/platform.zig");

pub const Step = union(enum) {
    emit: []const u8,
    steer_point,
    hold,
    pause: Branches,
};

pub const Branches = struct {
    allow: []const Step = &.{},
    deny: []const Step = &.{},
};

pub const Turn = struct {
    steps: []const Step,
};

pub const Options = struct {
    /// Delay before a text or thinking delta, and before any other event.
    text_delay_ms: u32 = 40,
    event_delay_ms: u32 = 120,
    /// What `context_window` reports (12 §4: 200,000 for a model the runtime does not know).
    context_window: ?u64 = 200_000,
    /// Start again from the first turn after the last.
    loop_turns: bool = false,
};

/// The input-shape adapter of `conformance/README.md`: the Rust recordings carry
/// `run_command {"command": …}`; v1 takes `argv` / `pipeline`.
const input_shapes = [_][2][]const u8{
    .{ "{\"command\":\"echo hello | tr a-z A-Z\"}", "{\"pipeline\":[[\"echo\",\"hello\"],[\"tr\",\"a-z\",\"A-Z\"]]}" },
    .{ "{\"command\":\"cat missing.txt\"}", "{\"argv\":[\"cat\",\"missing.txt\"]}" },
    .{ "{\"command\":\"sleep 1\"}", "{\"argv\":[\"sleep\",\"1\"]}" },
    .{ "{\"command\":\"cat docs/a.md\"}", "{\"argv\":[\"cat\",\"docs/a.md\"]}" },
    .{ "{\"command\":\"python3 -c 'print(1)'\"}", "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}" },
    .{ "{\"command\":\"python3 -c 'print(2)'\"}", "{\"argv\":[\"python3\",\"-c\",\"print(2)\"]}" },
    .{ "{\"command\":\"mkdir out\"}", "{\"argv\":[\"mkdir\",\"out\"]}" },
};

/// Turn a recorded `events.jsonl` into steps: steer points at the top of each iteration
/// (after `session`, and before the first stream event after a tool round), recorded
/// `steered` lines become steer points (the operator types the text), a recorded
/// `error Cancelled.` + `done error` becomes a hold (cancel generates them), `run_command`
/// inputs are adapted to argv form.
pub fn fromRecording(arena: std.mem.Allocator, jsonl: []const u8) ![]Step {
    var steps: std.ArrayListUnmanaged(Step) = .empty;
    var after_tool_round = false;
    var it = std.mem.splitScalar(u8, jsonl, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        const ty = typeOf(line);
        if (std.mem.eql(u8, ty, "steered")) {
            if (steps.items.len == 0 or steps.items[steps.items.len - 1] != .steer_point) try steps.append(arena, .steer_point);
            continue;
        }
        if (std.mem.eql(u8, ty, "error") and std.mem.indexOf(u8, line, "\"message\":\"Cancelled.\"") != null) {
            try steps.append(arena, .hold);
            break;
        }
        const is_stream = std.mem.eql(u8, ty, "text") or std.mem.eql(u8, ty, "thinking") or std.mem.eql(u8, ty, "tool_start");
        if (is_stream and after_tool_round) {
            if (steps.items.len == 0 or steps.items[steps.items.len - 1] != .steer_point) try steps.append(arena, .steer_point);
        }
        if (std.mem.eql(u8, ty, "tool_result") or std.mem.eql(u8, ty, "action_resolved")) {
            after_tool_round = true;
        } else if (is_stream or std.mem.eql(u8, ty, "session")) {
            after_tool_round = false;
        }
        try steps.append(arena, .{ .emit = try adaptInput(arena, line) });
        if (std.mem.eql(u8, ty, "session")) try steps.append(arena, .steer_point);
    }
    return steps.toOwnedSlice(arena);
}

/// A turn that ends at a card: `first` ends `done awaiting_confirmation`, then the
/// operator's allow plays `allow`, a deny plays `deny`.
pub fn withDecision(arena: std.mem.Allocator, first: []const Step, allow: []const Step, deny: []const Step) ![]Step {
    const steps = try arena.alloc(Step, first.len + 1);
    @memcpy(steps[0..first.len], first);
    steps[first.len] = .{ .pause = .{ .allow = allow, .deny = deny } };
    return steps;
}

fn adaptInput(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    for (input_shapes) |pair| {
        if (std.mem.indexOf(u8, line, pair[0])) |i| {
            return std.mem.concat(arena, u8, &.{ line[0..i], pair[1], line[i + pair[0].len ..] });
        }
    }
    return line;
}

fn typeOf(line: []const u8) []const u8 {
    const key = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, key)) return "";
    const rest = line[key.len..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    return rest[0..end];
}

const Frame = struct { steps: []const Step, i: usize = 0 };

pub const ScriptedAgent = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    turns: []const Turn,
    opts: Options,
    next_turn: usize = 0,

    stack: std.ArrayListUnmanaged(Frame) = .empty,
    active: bool = false,
    blocked: enum { none, hold, pause } = .none,
    now: u64 = 0,
    due: u64 = 0,
    /// A turn started or resumed since the last pump: its first event is scheduled from
    /// the next pump's time, not from a clock reading taken while the agent was idle.
    rebase: bool = false,

    out: std.ArrayListUnmanaged([]u8) = .empty,
    out_head: usize = 0,
    handed: ?[]u8 = null,

    steers: std.ArrayListUnmanaged([]u8) = .empty,
    session_id: ?[]u8 = null,
    session_counter: u32 = 0,
    sessions: std.ArrayListUnmanaged(host.SessionInfo) = .empty,
    tier: host.Tier = .rw,
    /// Tool calls whose `tool_start` was emitted and that nothing closed yet.
    open_tools: std.ArrayListUnmanaged([2][]const u8) = .empty,
    /// Cumulative counters from the last `usage`, for the interject's own `usage`.
    last_usage: struct { tokens_in: u64 = 0, tokens_out: u64 = 0, cost: f64 = 0, model: []const u8 = "" } = .{},

    pub fn init(allocator: std.mem.Allocator, turns: []const Turn, opts: Options) ScriptedAgent {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator), .turns = turns, .opts = opts };
    }

    pub fn deinit(self: *ScriptedAgent) void {
        for (self.out.items[self.out_head..]) |l| self.allocator.free(l);
        self.out.deinit(self.allocator);
        if (self.handed) |h| self.allocator.free(h);
        for (self.steers.items) |s| self.allocator.free(s);
        self.steers.deinit(self.allocator);
        self.stack.deinit(self.allocator);
        self.sessions.deinit(self.allocator);
        self.open_tools.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Sessions the agent can list before any turn ran (a resume picker's content).
    pub fn addSession(self: *ScriptedAgent, info: host.SessionInfo) !void {
        const a = self.arena.allocator();
        try self.sessions.append(self.allocator, .{ .id = try a.dupe(u8, info.id), .model = try a.dupe(u8, info.model), .title = try a.dupe(u8, info.title) });
    }

    pub fn agentHost(self: *ScriptedAgent) host.AgentHost {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Events not yet handed out.
    pub fn queued(self: *const ScriptedAgent) usize {
        return self.out.items.len - self.out_head;
    }

    const vtable = host.AgentHost.VTable{
        .start_turn = startTurn,
        .confirm = confirm,
        .set_tier = setTier,
        .decide = decide,
        .steer = steer,
        .interject = interject,
        .cancel = cancel,
        .take_pending_steer = takePendingSteer,
        .list_sessions = listSessions,
        .next_event = nextEvent,
        .wake_fd = wakeFd,
        .pump = pump,
        .context_window = contextWindow,
    };

    fn cast(p: *anyopaque) *ScriptedAgent {
        return @ptrCast(@alignCast(p));
    }

    fn startTurn(p: *anyopaque, session: ?[]const u8, prompt: []const u8) host.Error!void {
        const self = cast(p);
        if (self.active and self.blocked != .pause) return error.Busy;
        if (self.next_turn >= self.turns.len) {
            if (!self.opts.loop_turns or self.turns.len == 0) return error.Failed;
            self.next_turn = 0;
        }
        const a = self.arena.allocator();
        if (session) |s| {
            self.session_id = a.dupe(u8, s) catch return error.OutOfMemory;
        } else {
            self.session_counter += 1;
            self.session_id = std.fmt.allocPrint(a, "00000000-0000-4000-8000-{d:0>12}", .{self.session_counter}) catch return error.OutOfMemory;
            const title = a.dupe(u8, prompt) catch return error.OutOfMemory;
            self.sessions.append(self.allocator, .{ .id = self.session_id.?, .title = title }) catch return error.OutOfMemory;
        }
        self.stack.clearRetainingCapacity();
        self.stack.append(self.allocator, .{ .steps = self.turns[self.next_turn].steps }) catch return error.OutOfMemory;
        self.next_turn += 1;
        self.active = true;
        self.blocked = .none;
        self.open_tools.clearRetainingCapacity();
        self.due = self.now + self.delayFor(self.peekLine());
        self.rebase = true;
    }

    fn confirm(p: *anyopaque, session: []const u8, action_id: []const u8, decision: host.Decision) host.Error!void {
        const self = cast(p);
        _ = session;
        _ = action_id;
        if (!self.active or self.blocked != .pause) return error.NotFound;
        const top = &self.stack.items[self.stack.items.len - 1];
        const br = top.steps[top.i].pause;
        top.i += 1;
        const steps = switch (decision) {
            .allow => br.allow,
            .deny => br.deny,
        };
        self.stack.append(self.allocator, .{ .steps = steps }) catch return error.OutOfMemory;
        self.blocked = .none;
        self.due = self.now + self.delayFor(self.peekLine());
        self.rebase = true;
    }

    fn setTier(p: *anyopaque, tier: host.Tier) void {
        cast(p).tier = tier;
    }

    fn decide(p: *anyopaque, staged: host.Staged, tier: host.Tier) host.Verdict {
        const self = cast(p);
        return policy.matrix(self.arena.allocator(), staged, tier);
    }

    fn steer(p: *anyopaque, text: []const u8) host.Error!void {
        const self = cast(p);
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        const copy = self.allocator.dupe(u8, text) catch return error.OutOfMemory;
        self.steers.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            return error.OutOfMemory;
        };
    }

    fn interject(p: *anyopaque, text: []const u8) host.Error!void {
        const self = cast(p);
        if (!self.active or self.blocked == .pause) return error.NotFound;
        // Close what the model had started, then the call's own usage.
        for (self.open_tools.items) |t| {
            const line = jsonLine(self.allocator, .{
                .type = "tool_result",
                .id = t[0],
                .name = t[1],
                .preview = "not executed: interrupted by the operator",
                .data = .{ .interrupted = true },
            }) catch return error.OutOfMemory;
            self.push(line) catch return error.OutOfMemory;
        }
        self.open_tools.clearRetainingCapacity();
        const usage = jsonLine(self.allocator, .{
            .type = "usage",
            .tokens_in = self.last_usage.tokens_in,
            .tokens_out = self.last_usage.tokens_out,
            .context_tokens = @as(u64, 0),
            .cache_read = @as(u64, 0),
            .cost_usd = self.last_usage.cost,
            .cost_is_estimate = true,
            .cost_unpriced = false,
        }) catch return error.OutOfMemory;
        self.push(usage) catch return error.OutOfMemory;
        try steer(p, text);
        // The rest of this model call is dropped: continue at the next iteration.
        self.blocked = .none;
        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            while (top.i < top.steps.len and top.steps[top.i] != .steer_point) top.i += 1;
            if (top.i < top.steps.len) break;
            _ = self.stack.pop();
        }
        if (self.stack.items.len == 0) {
            // The recording has no later iteration: fold the text and end the turn.
            self.foldSteers() catch return error.OutOfMemory;
            self.push(self.allocator.dupe(u8, "{\"type\":\"done\",\"reason\":\"end_turn\"}") catch return error.OutOfMemory) catch return error.OutOfMemory;
            self.active = false;
        }
        self.due = self.now;
    }

    fn cancel(p: *anyopaque) void {
        const self = cast(p);
        if (!self.active or self.blocked == .pause) return;
        self.stack.clearRetainingCapacity();
        self.active = false;
        self.blocked = .none;
        self.open_tools.clearRetainingCapacity();
        const e = self.allocator.dupe(u8, "{\"type\":\"error\",\"message\":\"Cancelled.\"}") catch return;
        self.push(e) catch return;
        const d = self.allocator.dupe(u8, "{\"type\":\"done\",\"reason\":\"error\"}") catch return;
        self.push(d) catch return;
    }

    fn takePendingSteer(p: *anyopaque, allocator: std.mem.Allocator) host.Error![][]u8 {
        const self = cast(p);
        const out = allocator.alloc([]u8, self.steers.items.len) catch return error.OutOfMemory;
        for (self.steers.items, 0..) |s, i| {
            out[i] = allocator.dupe(u8, s) catch return error.OutOfMemory;
            self.allocator.free(s);
        }
        self.steers.clearRetainingCapacity();
        return out;
    }

    fn listSessions(p: *anyopaque, allocator: std.mem.Allocator) host.Error![]host.SessionInfo {
        const self = cast(p);
        return allocator.dupe(host.SessionInfo, self.sessions.items) catch error.OutOfMemory;
    }

    fn nextEvent(p: *anyopaque) ?[]const u8 {
        const self = cast(p);
        if (self.handed) |h| self.allocator.free(h);
        self.handed = null;
        if (self.out_head >= self.out.items.len) {
            self.out.clearRetainingCapacity();
            self.out_head = 0;
            return null;
        }
        const line = self.out.items[self.out_head];
        self.out_head += 1;
        self.handed = line;
        return line;
    }

    fn wakeFd(_: *anyopaque) ?platform.Fd {
        return null;
    }

    fn contextWindow(p: *anyopaque) ?u64 {
        return cast(p).opts.context_window;
    }

    /// Release every event whose time has come. Returns ms until the next one.
    fn pump(p: *anyopaque, now_ms: u64) ?u64 {
        const self = cast(p);
        if (self.rebase) {
            self.rebase = false;
            if (now_ms > self.now) self.due += now_ms - self.now;
        }
        self.now = now_ms;
        self.run() catch {};
        if (!self.active or self.blocked != .none) return null;
        return if (self.due > now_ms) self.due - now_ms else 0;
    }

    fn run(self: *ScriptedAgent) !void {
        while (self.active and self.blocked == .none) {
            if (self.stack.items.len == 0) {
                self.active = false;
                return;
            }
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.i >= top.steps.len) {
                _ = self.stack.pop();
                continue;
            }
            switch (top.steps[top.i]) {
                .emit => |line| {
                    if (self.due > self.now) return;
                    top.i += 1;
                    try self.emitRecorded(line);
                    self.due += self.delayFor(self.peekLine());
                },
                .steer_point => {
                    top.i += 1;
                    try self.foldSteers();
                },
                .hold => {
                    self.blocked = .hold;
                    return;
                },
                .pause => {
                    self.blocked = .pause;
                    return;
                },
            }
        }
    }

    fn foldSteers(self: *ScriptedAgent) !void {
        for (self.steers.items) |s| {
            const line = try jsonLine(self.allocator, .{ .type = "steered", .content = s });
            try self.push(line);
            self.allocator.free(s);
        }
        self.steers.clearRetainingCapacity();
    }

    fn emitRecorded(self: *ScriptedAgent, line: []const u8) !void {
        const sid = self.session_id orelse "00000000-0000-4000-8000-000000000000";
        const out = try std.mem.replaceOwned(u8, self.allocator, line, "<UUID_1>", sid);
        try self.push(out);
        const ty = typeOf(line);
        if (std.mem.eql(u8, ty, "tool_start")) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return;
            const id = v.object.get("id") orelse return;
            const name = v.object.get("name") orelse return;
            if (id != .string or name != .string) return;
            const a = self.arena.allocator();
            try self.open_tools.append(self.allocator, .{ try a.dupe(u8, id.string), try a.dupe(u8, name.string) });
        } else if (std.mem.eql(u8, ty, "tool_result") or std.mem.eql(u8, ty, "action_staged") or
            std.mem.eql(u8, ty, "client_tool") or std.mem.eql(u8, ty, "tool_executing") or std.mem.eql(u8, ty, "usage"))
        {
            // Once usage arrives the call is over: nothing of it can be interrupted.
            self.open_tools.clearRetainingCapacity();
            if (std.mem.eql(u8, ty, "usage")) self.noteUsage(line);
        } else if (std.mem.eql(u8, ty, "done")) {
            self.open_tools.clearRetainingCapacity();
        }
    }

    fn noteUsage(self: *ScriptedAgent, line: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch return;
        const o = v.object;
        if (o.get("tokens_in")) |x| if (x == .integer) {
            self.last_usage.tokens_in = @intCast(x.integer);
        };
        if (o.get("tokens_out")) |x| if (x == .integer) {
            self.last_usage.tokens_out = @intCast(x.integer);
        };
        if (o.get("cost_usd")) |x| switch (x) {
            .float => |f| self.last_usage.cost = f,
            .integer => |i| self.last_usage.cost = @floatFromInt(i),
            else => {},
        };
    }

    fn push(self: *ScriptedAgent, line: []u8) !void {
        errdefer self.allocator.free(line);
        try self.out.append(self.allocator, line);
    }

    fn peekLine(self: *const ScriptedAgent) ?[]const u8 {
        var depth = self.stack.items.len;
        while (depth > 0) : (depth -= 1) {
            const f = self.stack.items[depth - 1];
            var i = f.i;
            while (i < f.steps.len) : (i += 1) {
                switch (f.steps[i]) {
                    .emit => |l| return l,
                    .steer_point => continue,
                    else => return null,
                }
            }
        }
        return null;
    }

    fn delayFor(self: *const ScriptedAgent, line: ?[]const u8) u64 {
        const l = line orelse return 0;
        const ty = typeOf(l);
        if (std.mem.eql(u8, ty, "text") or std.mem.eql(u8, ty, "thinking")) return self.opts.text_delay_ms;
        return self.opts.event_delay_ms;
    }
};

/// One compact JSON event line with keys in declaration order.
fn jsonLine(allocator: std.mem.Allocator, v: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, v, .{});
}

test "fromRecording places steer points and adapts run_command input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rec =
        \\{"type":"session","id":"<UUID_1>","model":"conf-model"}
        \\{"type":"tool_start","id":"call_r","name":"run_command"}
        \\{"type":"action_staged","id":"call_r","tool":"run_command","input":{"command":"python3 -c 'print(1)'"},"description":"d"}
        \\{"type":"tool_result","id":"x","name":"y","preview":"p","data":null}
        \\{"type":"steered","content":"typed by the operator"}
        \\{"type":"text","content":"Done."}
    ;
    const steps = try fromRecording(arena.allocator(), rec);
    try std.testing.expect(steps[0] == .emit);
    try std.testing.expect(steps[1] == .steer_point);
    try std.testing.expect(std.mem.indexOf(u8, steps[3].emit, "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}") != null);
    try std.testing.expect(steps[5] == .steer_point);
    try std.testing.expect(steps[6] == .emit);
    try std.testing.expectEqual(@as(usize, 7), steps.len);
}

test "scripted cancel emits what ffi_cancel recorded after the held stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rec =
        \\{"type":"session","id":"<UUID_1>","model":"conf-model"}
        \\{"type":"text","content":"Once upon"}
        \\{"type":"error","message":"Cancelled."}
        \\{"type":"done","reason":"error"}
    ;
    const steps = try fromRecording(arena.allocator(), rec);
    const turns = [_]Turn{.{ .steps = steps }};
    var agent = ScriptedAgent.init(std.testing.allocator, &turns, .{ .text_delay_ms = 0, .event_delay_ms = 0 });
    defer agent.deinit();
    const h = agent.agentHost();
    try h.startTurn(null, "Write a long story.");
    _ = h.pump(0);
    try std.testing.expectEqual(@as(usize, 2), agent.queued());
    h.cancel();
    var lines: [4][]const u8 = undefined;
    var n: usize = 0;
    var copies: [4][]u8 = undefined;
    while (h.nextEvent()) |l| : (n += 1) {
        copies[n] = try std.testing.allocator.dupe(u8, l);
        lines[n] = copies[n];
    }
    defer for (copies[0..n]) |c| std.testing.allocator.free(c);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("{\"type\":\"error\",\"message\":\"Cancelled.\"}", lines[2]);
    try std.testing.expectEqualStrings("{\"type\":\"done\",\"reason\":\"error\"}", lines[3]);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "00000000-0000-4000-8000-000000000001") != null);
}

test "steer folds at the next steer point; take-back returns what never folded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rec =
        \\{"type":"session","id":"<UUID_1>","model":"m"}
        \\{"type":"text","content":"a"}
        \\{"type":"done","reason":"end_turn"}
    ;
    const steps = try fromRecording(arena.allocator(), rec);
    const turns = [_]Turn{ .{ .steps = steps }, .{ .steps = steps } };
    var agent = ScriptedAgent.init(std.testing.allocator, &turns, .{ .text_delay_ms = 10, .event_delay_ms = 10 });
    defer agent.deinit();
    const h = agent.agentHost();
    try h.steer("before");
    try h.startTurn(null, "go");
    _ = h.pump(10); // the turn's schedule starts here: session is due at 20
    try std.testing.expect(h.nextEvent() == null);
    _ = h.pump(20);
    _ = h.nextEvent(); // session
    const st = h.nextEvent().?;
    try std.testing.expectEqualStrings("{\"type\":\"steered\",\"content\":\"before\"}", st);
    try h.steer("late");
    _ = h.pump(200);
    const back = try h.takePendingSteer(std.testing.allocator);
    defer {
        for (back) |b| std.testing.allocator.free(b);
        std.testing.allocator.free(back);
    }
    try std.testing.expectEqual(@as(usize, 1), back.len);
    try std.testing.expectEqualStrings("late", back[0]);
}
