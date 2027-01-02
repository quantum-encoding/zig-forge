//! The agent and its loop (spec 03): one turn from `session` to `done`.
//! Single-threaded: model calls, tool rounds and heartbeats run on the
//! caller's thread. Only `steer` and `cancel` may be called from another
//! host thread while a turn runs.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const events = @import("events.zig");
const stream = @import("stream.zig");
const dialects = @import("dialects.zig");
const endpoint = @import("endpoint.zig");
const host_mod = @import("host.zig");
const tools = @import("tools.zig");
const schema = @import("schema.zig");
const session = @import("session.zig");
const pricing = @import("pricing.zig");
const compaction = @import("compaction.zig");
const permissions = @import("permissions.zig");
const guard = @import("guard.zig");
const os = @import("agent_os");
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Event = events.Event;

pub const Options = struct {
    endpoint: dialects.Endpoint,
    model: []const u8,
    scope: []const u8 = "cli",
    system_prompt: ?[]const u8 = null,
    max_iterations: ?u32 = null,
    max_output_tokens: u64 = 128_000,
    /// Operator window for the run's model; also the cap.
    context_window: ?u64 = null,
    /// The host registry's window for the model.
    registry_window: ?u64 = null,
    max_cost_usd: ?f64 = null,
    token_budget: ?u64 = null,
    effort: ?[]const u8 = null,
    ending_nudges: u32 = 2,
    client_compaction: bool = true,
    knobs: compaction.Knobs = .{},
    /// A flat-fee lane: calls book $0 (spec 09 §1.7).
    subscription: bool = false,
    probe_windows: bool = true,
    first_event_timeout_ms: u64 = 900_000,
    idle_timeout_ms: u64 = 300_000,
    /// The workdir as the harness-state line shows it.
    workdir_display: ?[]const u8 = null,
};

pub const Outcome = struct {
    /// The last `done` reason, or null when no loop ran.
    reason: ?[]const u8 = null,
    errored: bool = false,
    cancelled: bool = false,
};

pub const ClientResult = struct { for_model: []const u8, for_client: ?Value = null };

pub const Decision = union(enum) {
    confirm: struct { edited_input: ?Value = null, client_result: ?ClientResult = null },
    reject: struct { reason: ?[]const u8 = null },
};

pub const ConfirmOutcome = struct {
    /// Actions of the turn still pending after this one.
    remaining: usize,
    outcome: Outcome,
};

pub const Error = error{ MessageRequired, Busy, UnknownAction, ActionResolved, ScopeMismatch, Storage, OutOfMemory };

const abandoned_payload = "{\"error\":\"This action was never decided: the host stopped, or the turn was torn down, before anyone answered the approval. It was NOT run. Call it again if it is still needed.\",\"abandoned\":true,\"not_run\":true}";
const continued_reason = "User continued the conversation without confirming this action.";
const rejected_reason = "User rejected this action.";

pub const Agent = struct {
    gpa: Allocator,
    host: host_mod.Host,
    opts: Options,
    registry: tools.Registry = .{},
    rules: permissions.Rules = .{},
    /// For the yolo fast path at staging time.
    tier: permissions.Tier = .none,
    arena_state: std.heap.ArenaAllocator,
    store: ?*session.Session = null,
    /// What another thread may touch.
    cancel_flag: std.atomic.Value(bool) = .init(false),
    wake: [2]os.fd_t = .{ -1, -1 },
    steer_lock: std.atomic.Value(bool) = .init(false),
    steer_q: std.ArrayList([]u8) = .empty,
    busy: std.atomic.Value(bool) = .init(false),
    // process memory, shared by every run on this agent
    meters: std.StringHashMapUnmanaged(compaction.Meter) = .empty,
    window_override: ?u64 = null,
    served_alloc: ?u64 = null,
    probe_asks: u32 = 0,
    probe_found: bool = false,
    last_error: ?[]u8 = null,
    /// Canonical workdir, for path rule spellings.
    workdir: ?[]const u8 = null,
    window_source: []const u8 = "",

    pub fn create(gpa: Allocator, host: host_mod.Host, opts: Options) !*Agent {
        const a = try gpa.create(Agent);
        a.* = .{ .gpa = gpa, .host = host, .opts = opts, .arena_state = std.heap.ArenaAllocator.init(gpa) };
        a.wake = os.pipe() catch .{ -1, -1 };
        return a;
    }

    pub fn destroy(a: *Agent) void {
        if (a.wake[0] >= 0) os.close(a.wake[0]);
        if (a.wake[1] >= 0) os.close(a.wake[1]);
        for (a.steer_q.items) |s| a.gpa.free(s);
        a.steer_q.deinit(a.gpa);
        if (a.last_error) |e| a.gpa.free(e);
        a.arena_state.deinit();
        a.gpa.destroy(a);
    }

    pub fn arena(a: *Agent) Allocator {
        return a.arena_state.allocator();
    }

    pub fn addTool(a: *Agent, t: tools.Tool) !void {
        try a.registry.add(a.arena(), t);
    }

    fn setError(a: *Agent, comptime fmt: []const u8, args: anytype) void {
        if (a.last_error) |e| a.gpa.free(e);
        a.last_error = std.fmt.allocPrint(a.gpa, fmt, args) catch null;
    }

    // ------------------------------------------------------------------ cross-thread

    fn lockSteer(a: *Agent) void {
        while (a.steer_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlockSteer(a: *Agent) void {
        a.steer_lock.store(false, .release);
    }

    /// Queue operator text for the top of the next iteration. Blank is ignored.
    /// Stop when `fd` closes or has something to read, as if `cancel` were called.
    pub fn stopWith(a: *Agent, fd: os.fd_t) void {
        if (a.wake[0] >= 0) os.close(a.wake[0]);
        if (a.wake[1] >= 0) os.close(a.wake[1]);
        a.wake = .{ fd, -1 };
    }

    pub fn steer(a: *Agent, text: []const u8) void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
        const copy = a.gpa.dupe(u8, text) catch return;
        a.lockSteer();
        defer a.unlockSteer();
        a.steer_q.append(a.gpa, copy) catch a.gpa.free(copy);
    }

    /// Take back queued steers in typed order (owned by `gpa`).
    pub fn takePendingSteer(a: *Agent, gpa: Allocator) ![][]u8 {
        a.lockSteer();
        defer a.unlockSteer();
        const out = try gpa.alloc([]u8, a.steer_q.items.len);
        for (a.steer_q.items, 0..) |s, i| {
            out[i] = try gpa.dupe(u8, s);
            a.gpa.free(s);
        }
        a.steer_q.clearRetainingCapacity();
        return out;
    }

    fn drainSteers(a: *Agent, arena_: Allocator) ![][]const u8 {
        a.lockSteer();
        defer a.unlockSteer();
        const out = try arena_.alloc([]const u8, a.steer_q.items.len);
        for (a.steer_q.items, 0..) |s, i| {
            out[i] = try arena_.dupe(u8, s);
            a.gpa.free(s);
        }
        a.steer_q.clearRetainingCapacity();
        return out;
    }

    /// Stop the running turn at its next poll point (thread-safe).
    pub fn cancel(a: *Agent) void {
        a.cancel_flag.store(true, .release);
        if (a.wake[1] >= 0) _ = os.write(a.wake[1], "x") catch {};
    }

    fn clearCancel(a: *Agent) void {
        a.cancel_flag.store(false, .release);
        if (a.wake[0] < 0) return;
        var buf: [64]u8 = undefined;
        while (os.readable(a.wake[0], 0)) _ = os.read(a.wake[0], &buf) catch break;
    }

    pub fn cancelled(a: *Agent) bool {
        return a.cancel_flag.load(.acquire);
    }

    // ------------------------------------------------------------------ events

    pub fn emit(a: *Agent, ev: Event) void {
        var o = json.Out.init(a.gpa);
        defer o.deinit();
        events.serialize(&o, ev) catch return;
        a.host.events.deliver(a.host.events.ctx, &ev, o.items());
    }

    // ------------------------------------------------------------------ sessions

    pub fn sessionId(a: *const Agent) ?[]const u8 {
        return if (a.store) |s| s.id else null;
    }

    /// Open (or create) the session a send names; null mints a fresh one.
    pub fn openSession(a: *Agent, id: ?[]const u8) Error!*session.Session {
        if (id) |want| if (a.store) |s| if (std.mem.eql(u8, s.id, want)) return s;
        if (id == null) if (a.store) |s| return s;
        const ar = a.arena();
        if (id) |want| if (a.host.session_log) |log| if (log.exists(log.ctx, want)) {
            const bytes = log.read_all(log.ctx, ar, want) catch return error.Storage;
            const s = session.Session.load(ar, bytes, log) catch return error.Storage;
            if (!std.mem.eql(u8, s.scope, a.opts.scope)) return error.ScopeMismatch;
            a.store = s;
            return s;
        };
        var buf: [36]u8 = undefined;
        const new_id: []const u8 = id orelse blk: {
            a.host.uuid(&buf);
            break :blk &buf;
        };
        a.store = session.Session.create(ar, new_id, a.opts.scope, a.opts.model, a.host.session_log, a.host.wallMs()) catch return error.Storage;
        return a.store.?;
    }

    fn meter(a: *Agent) *compaction.Meter {
        const key = std.fmt.allocPrint(a.arena(), "{s}\x00{s}", .{ a.store.?.id, a.store.?.model }) catch return &dummy_meter;
        const gop = a.meters.getOrPut(a.arena(), key) catch return &dummy_meter;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    /// The window `W` for the model (spec 08 §1.8).
    fn window(a: *const Agent) u64 {
        if (a.window_override) |w| return if (a.opts.context_window) |cap| @min(w, cap) else w;
        if (a.opts.context_window) |w| return w;
        if (a.opts.registry_window) |w| return w;
        return 200_000;
    }

    // ------------------------------------------------------------------ the send door

    /// Run one operator message. Host-level refusals return an error (no
    /// events); everything else ends in `done`.
    pub fn send(a: *Agent, session_id: ?[]const u8, text: []const u8) Error!Outcome {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            a.setError("Message required", .{});
            return error.MessageRequired;
        }
        if (a.busy.swap(true, .acq_rel)) {
            a.setError("session is busy: another turn is running", .{});
            return error.Busy;
        }
        defer a.busy.store(false, .release);
        a.clearCancel();
        const s = a.openSession(session_id) catch |e| {
            a.setError("{s}", .{switch (e) {
                error.ScopeMismatch => "session id already exists under a different scope",
                else => "storage: could not open the session",
            }});
            return e;
        };
        var turn_arena = std.heap.ArenaAllocator.init(a.gpa);
        defer turn_arena.deinit();
        const ta = turn_arena.allocator();
        const now = a.host.wallMs();
        // Dangling cards: rejected, then paired.
        const pend = s.pending(ta) catch return error.OutOfMemory;
        if (pend.len > 0) {
            const client = try reasonObject(a.arena(), continued_reason);
            for (pend) |p| s.resolveAction(p.id, .rejected, try json.stringify(a.arena(), client), client, null, now) catch return error.Storage;
            a.appendResultsFor(s, now) catch return error.Storage;
        }
        a.repairUnpaired(s, now) catch return error.Storage;
        const content = try a.arena().alloc(types.Block, 1);
        content[0] = .{ .text = .{ .text = try a.arena().dupe(u8, std.mem.trim(u8, text, " \t\r\n")) } };
        _ = s.appendRow(.user, content, now) catch return error.Storage;
        a.emit(.{ .session = .{ .id = s.id, .model = s.model } });
        a.preflightEstimate(content);
        var run: Run = .{ .agent = a, .s = s, .arena = ta, .operator_text_start = true };
        const out = run.loop();
        s.sync();
        return out;
    }

    fn preflightEstimate(a: *Agent, content: []const types.Block) void {
        var tmp = std.heap.ArenaAllocator.init(a.gpa);
        defer tmp.deinit();
        const js = types.blocksJson(tmp.allocator(), content) catch return;
        const tokens = pricing.estimateTokens(json.charCount(js));
        const rates = pricing.lookup(a.store.?.model, pricing.sellerForUrl(a.opts.endpoint.base_url), a.today(tmp.allocator())) orelse return;
        const approx = @as(f64, @floatFromInt(tokens)) * rates.input / 1_000_000.0;
        if (approx > 0.10) a.emit(.{ .estimate = .{ .input_tokens = tokens, .approx_cost = approx } });
    }

    pub fn today(a: *Agent, ar: Allocator) []const u8 {
        const secs = a.host.clock.wall_ns(a.host.clock.ctx) / std.time.ns_per_s;
        const es = std.time.epoch.EpochSeconds{ .secs = secs };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        return std.fmt.allocPrint(ar, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch "1970-01-01";
    }

    /// The tool results for the latest assistant row's calls, from the ledger.
    fn appendResultsFor(a: *Agent, s: *session.Session, now: u64) !void {
        const last = s.lastAssistant() orelse return;
        var ids: std.ArrayList([]const u8) = .empty;
        for (last.content) |b| if (b == .tool_use) try ids.append(a.arena(), b.tool_use.id);
        if (ids.items.len == 0) return;
        const blocks = try s.resultsFor(a.arena(), ids.items);
        _ = try s.appendRow(.user, blocks, now);
    }

    /// Insert results right after the latest assistant row for calls with
    /// no result anywhere later (spec 10 §1.3 step 2).
    fn repairUnpaired(a: *Agent, s: *session.Session, now: u64) !void {
        const last = s.lastAssistant() orelse return;
        var missing: std.ArrayList([]const u8) = .empty;
        for (last.content) |b| if (b == .tool_use) {
            var found = false;
            for (s.rows.items) |r| if (r.seq > last.seq) for (r.content) |rb| if (rb == .tool_result and std.mem.eql(u8, rb.tool_result.tool_use_id, b.tool_use.id)) {
                found = true;
            };
            if (!found) try missing.append(a.arena(), b.tool_use.id);
        };
        if (missing.items.len == 0) return;
        const blocks = try s.resultsFor(a.arena(), missing.items);
        try s.insertRow(last.seq + 0.5, .user, blocks, now);
    }

    // ------------------------------------------------------------------ the confirm door

    pub fn confirm(a: *Agent, session_id: []const u8, action_id: []const u8, decision: Decision) Error!ConfirmOutcome {
        if (a.busy.swap(true, .acq_rel)) {
            a.setError("session is busy: another turn is running", .{});
            return error.Busy;
        }
        defer a.busy.store(false, .release);
        a.clearCancel();
        const s = a.openSession(session_id) catch {
            a.setError("Unknown action", .{});
            return error.UnknownAction;
        };
        const act = s.actions.get(action_id) orelse {
            a.setError("Unknown action", .{});
            return error.UnknownAction;
        };
        if (act.status != .pending) {
            a.setError("Action already {s}", .{@tagName(act.status)});
            return error.ActionResolved;
        }
        var turn_arena = std.heap.ArenaAllocator.init(a.gpa);
        defer turn_arena.deinit();
        const ta = turn_arena.allocator();
        const ar = a.arena();
        const now = a.host.wallMs();
        const tool = a.registry.get(act.tool);
        switch (decision) {
            .reject => |r| {
                const reason = if (r.reason) |x| blk: {
                    const t = std.mem.trim(u8, x, " \t\r\n");
                    break :blk if (t.len == 0) rejected_reason else t;
                } else rejected_reason;
                const client = try reasonObject(ar, try ar.dupe(u8, reason));
                s.resolveAction(action_id, .rejected, try json.stringify(ar, client), client, null, now) catch return error.Storage;
                a.emit(.{ .action_resolved = .{ .id = action_id, .decision = "reject", .result = client } });
            },
            .confirm => |c| {
                var input = if (c.edited_input) |e| try json.deepCopy(ar, e) else act.input;
                if (tool) |t| input = schema.coerce(ar, t.schema, input) catch input;
                const prim = a.primaryFor(ta, act.tool, tool, input);
                const rd = permissions.decide(ta, a.rules, act.tool, prim) catch .none;
                if (rd == .deny) {
                    var o = json.obj(ar);
                    try json.put(&o, ar, "denied_by_rule", .{ .string = try ar.dupe(u8, rd.deny) });
                    try json.put(&o, ar, "reason", .{ .string = rejected_reason });
                    const client: Value = .{ .object = o };
                    s.resolveAction(action_id, .rejected, rejected_reason, client, c.edited_input, now) catch return error.Storage;
                    a.emit(.{ .action_resolved = .{ .id = action_id, .decision = "reject", .result = client } });
                } else {
                    var out: tools.Output = undefined;
                    if (tool != null and tool.?.class == .client) {
                        if (c.client_result) |cr| {
                            const fc: Value = if (cr.for_client) |x| try json.deepCopy(ar, x) else blk: {
                                var o = json.obj(ar);
                                try json.put(&o, ar, "ok", .{ .bool = true });
                                break :blk .{ .object = o };
                            };
                            out = .{ .for_model = try ar.dupe(u8, cr.for_model), .for_client = fc };
                        } else out = try tools.errorOutput(ar, "no client result");
                    } else if (tool) |t| {
                        out = a.executeChecked(ar, t, input) catch try tools.errorOutput(ar, "execution failed");
                    } else {
                        out = try tools.errorOutput(ar, try tools.unknownToolMessage(ar, &(try a.offered(ar)), act.tool));
                    }
                    s.resolveAction(action_id, .confirmed, out.for_model, out.for_client, c.edited_input, now) catch return error.Storage;
                    a.emit(.{ .action_resolved = .{ .id = action_id, .decision = "confirm", .result = out.for_client } });
                }
            },
        }
        const pend = s.pending(ta) catch return error.OutOfMemory;
        if (pend.len > 0) {
            s.sync();
            return .{ .remaining = pend.len, .outcome = .{} };
        }
        a.appendResultsFor(s, now) catch return error.Storage;
        a.emit(.{ .session = .{ .id = s.id, .model = s.model } });
        var run: Run = .{ .agent = a, .s = s, .arena = ta, .resumed = true };
        run.rebuildCounters();
        const out = run.loop();
        s.sync();
        return .{ .remaining = 0, .outcome = out };
    }

    /// Resolve every pending action of the session as abandoned (host teardown).
    pub fn abandonPending(a: *Agent) void {
        const s = a.store orelse return;
        var tmp = std.heap.ArenaAllocator.init(a.gpa);
        defer tmp.deinit();
        const pend = s.pending(tmp.allocator()) catch return;
        const ar = a.arena();
        const client = json.parse(ar, abandoned_payload) catch return;
        for (pend) |p| s.resolveAction(p.id, .abandoned, abandoned_payload, client, null, a.host.wallMs()) catch {};
        s.sync();
    }

    /// Schema, vet, then execute (a confirmed call re-runs the checks).
    fn executeChecked(a: *Agent, ar: Allocator, t: *const tools.Tool, input_in: Value) !tools.Output {
        var input = schema.coerce(ar, t.schema, input_in) catch input_in;
        if (try schema.validate(ar, t.name, t.schema, input)) |msg| return tools.errorOutput(ar, msg);
        if (t.vtable.vet) |vet| if (try vet(t, ar, &input)) |msg| return tools.errorOutput(ar, msg);
        const exec = t.vtable.execute orelse return tools.errorOutput(ar, try std.fmt.allocPrint(ar, "{s} executes in the embedding app; no client result was posted back", .{t.name}));
        const ex: tools.Exec = .{ .arena = ar, .ctx = t.ctx, .cancelled = &a.cancel_flag };
        return exec(t, &ex, input);
    }

    pub fn primaryFor(a: *Agent, ar: Allocator, name: []const u8, tool: ?*const tools.Tool, input: Value) permissions.Primary {
        const key = if (tool) |t| t.primary_arg else null;
        if (std.mem.eql(u8, name, "run_command") or std.mem.eql(u8, name, "run_in_background")) {
            const stages = argvStages(ar, input) catch &.{};
            return .{ .kind = .shell, .value = permissions.display(ar, stages) catch "", .stages = stages };
        }
        const k = key orelse return .{ .kind = .none };
        const v = json.getStr(input, k) orelse "";
        const path_tools = [_][]const u8{ "read_file", "write_file", "edit_file", "list_dir", "grep", "glob", "outline" };
        for (path_tools) |p| if (std.mem.eql(u8, p, name)) return .{ .kind = .path, .value = v, .workdir = a.workdirCanonical() };
        if (tool) |t| if (t.vtable == &@import("webpage.zig").vtable) return .{ .kind = .url, .value = v };
        return .{ .kind = .declared, .value = v };
    }

    /// The tools the model is offered: those a deny rule refuses for every call are left out.
    fn offered(a: *Agent, ar: Allocator) !tools.Registry {
        var out: tools.Registry = .{};
        for (a.registry.list.items) |t| {
            if (permissions.deniesEveryCall(a.rules, t.name, t.primary_arg != null or std.mem.eql(u8, t.name, "run_command"))) continue;
            try out.list.append(ar, t);
        }
        return out;
    }

    fn workdirCanonical(a: *Agent) ?[]const u8 {
        return a.workdir;
    }
};

var dummy_meter: compaction.Meter = .{};

pub fn reasonObject(ar: Allocator, reason: []const u8) !Value {
    var o = json.obj(ar);
    try json.put(&o, ar, "rejected", .{ .bool = true });
    try json.put(&o, ar, "reason", .{ .string = reason });
    return .{ .object = o };
}

/// The argv stages of a `run_command` input (`argv` or `pipeline`).
pub fn argvStages(ar: Allocator, input: Value) ![]const []const []const u8 {
    var out: std.ArrayList([]const []const u8) = .empty;
    if (json.getArr(input, "argv")) |argv| {
        try out.append(ar, try strings(ar, argv));
    } else if (json.getArr(input, "pipeline")) |p| {
        for (p) |st| if (st == .array) try out.append(ar, try strings(ar, st.array.items));
    }
    return out.toOwnedSlice(ar);
}

fn strings(ar: Allocator, vs: []const Value) ![]const []const u8 {
    const out = try ar.alloc([]const u8, vs.len);
    for (vs, 0..) |v, i| out[i] = if (v == .string) v.string else "";
    return out;
}

const ending_bodies = struct {
    const empty_reasoned = "Your last reply ended after its reasoning, with no answer and no tool call, so nothing ran. If the task is not finished, continue now with a tool call. If it is, give your final answer as text.";
    const empty = "Your last reply was empty: no answer and no tool call, so nothing ran. If the task is not finished, continue now with a tool call. If it is, give your final answer as text.";
    const unparsed = "Your last reply wrote a tool call as text (such as <tool_call> or <function=...>) that could not be read, so nothing ran. Make the call through the tools interface, with complete arguments. If you were only showing an example, give your final answer again without it.";
    const unparsed_reasoning = "Your reasoning drafted a tool call, but your reply made none, so nothing ran. Make the call now through the tools interface, or give your final answer.";
    const cut_reasoning = "Your last reply spent the whole output limit reasoning, with no answer and no tool call, so nothing ran, and that reasoning was set aside. Take the next concrete step now with a tool call, and keep your reasoning short.";
};

fn hasMarkup(s: []const u8) bool {
    for ([_][]const u8{ "<tool_call>", "<function=", "<invoke ", "<invoke>", "<parameter=" }) |m| if (std.mem.indexOf(u8, s, m) != null) return true;
    return false;
}

const CallOk = struct { final: stream.Final, ttft_ms: ?u64, duration_ms: u64 };
const CallResult = union(enum) {
    ok: CallOk,
    api: struct { status: u16, body: []const u8, text: []const u8 },
    failed: []const u8,
    cancelled,
};

/// One run of the loop (a send, or a resume after the last card).
const Run = struct {
    agent: *Agent,
    s: *session.Session,
    arena: Allocator,
    iter: u32 = 0,
    resumed: bool = false,
    operator_text_start: bool = false,
    first_iteration: bool = true,
    seen: std.StringHashMapUnmanaged(u32) = .empty,
    since_progress: std.StringHashMapUnmanaged(u32) = .empty,
    reported_cleared: std.StringHashMapUnmanaged(void) = .empty,
    clips_used: u32 = 0,
    turn_cap: ?u64 = null,
    /// The provider refused the reasoning replayed to it earlier in this run.
    reasoning_refused: bool = false,

    fn emit(r: *Run, ev: Event) void {
        r.agent.emit(ev);
    }

    fn done(r: *Run, reason: []const u8, errored: bool) Outcome {
        r.emit(.{ .done = .{ .reason = reason } });
        return .{ .reason = reason, .errored = errored };
    }

    fn fail(r: *Run, reason: []const u8, msg: []const u8) Outcome {
        r.emit(.{ .@"error" = .{ .message = msg } });
        return r.done(reason, true);
    }

    fn cancelOut(r: *Run) Outcome {
        r.emit(.{ .@"error" = .{ .message = "Cancelled." } });
        r.emit(.{ .done = .{ .reason = "error" } });
        return .{ .reason = "error", .errored = true, .cancelled = true };
    }

    /// Rows since the operator's last message (resume counters, nudges).
    fn sinceOperator(r: *Run) []const session.Row {
        const rows = r.s.rows.items;
        var i = rows.len;
        while (i > 0) {
            i -= 1;
            const m: types.Message = .{ .role = rows[i].role, .content = rows[i].content };
            if (types.isOperatorMessage(m)) return rows[i + 1 ..];
        }
        return rows;
    }

    fn rebuildCounters(r: *Run) void {
        var n: u32 = 0;
        var prev_assistant = false;
        for (r.sinceOperator()) |row| {
            if (row.role == .assistant) n += 1;
            if (row.role == .system and !prev_assistant) {
                const t = types.joinText(r.arena, row.content) catch "";
                if (std.mem.startsWith(u8, t, "<reply-incomplete>")) n += 1;
            }
            if (row.role == .system) {
                const t = types.joinText(r.arena, row.content) catch "";
                if (std.mem.startsWith(u8, t, "<output-limit>")) r.clips_used += 1;
            }
            prev_assistant = row.role == .assistant;
        }
        r.iter = n;
        // loop-guard maps from the epoch's assistant rows since the operator
        for (r.sinceOperator()) |row| if (row.role == .assistant and types.hasToolUse(row.content)) {
            _ = r.countCalls(row.content, true) catch {};
        };
    }

    fn nudgesUsed(r: *Run) u32 {
        var n: u32 = 0;
        for (r.sinceOperator()) |row| if (row.role == .system) {
            const t = types.joinText(r.arena, row.content) catch "";
            if (std.mem.startsWith(u8, t, "<reply-incomplete>")) n += 1;
        };
        return n;
    }

    fn appendSystem(r: *Run, text: []const u8) !void {
        const blocks = try r.agent.arena().alloc(types.Block, 1);
        blocks[0] = .{ .text = .{ .text = try r.agent.arena().dupe(u8, text) } };
        _ = try r.s.appendRow(.system, blocks, r.agent.host.wallMs());
    }

    fn loop(r: *Run) Outcome {
        return r.loopInner() catch |e| switch (e) {
            error.OutOfMemory => r.fail("error", "out of memory"),
            else => r.fail("error", "storage: the session log could not be written"),
        };
    }

    fn loopInner(r: *Run) !Outcome {
        const a = r.agent;
        const max = a.opts.max_iterations;
        while (true) {
            if (max) |m| if (r.iter >= m) return r.done("max_iterations", false);
            // 1. steers
            const steers = try a.drainSteers(r.arena);
            for (steers) |t| {
                const blocks = try a.arena().alloc(types.Block, 1);
                blocks[0] = .{ .text = .{ .text = try a.arena().dupe(u8, t) } };
                _ = try r.s.appendRow(.user, blocks, a.host.wallMs());
                r.emit(.{ .steered = .{ .content = t } });
            }
            if (a.cancelled()) return r.cancelOut();
            // 2-3. budgets
            const tot = r.s.totals();
            if (a.opts.token_budget) |b| if (b > 0 and tot.tokens_out >= b)
                return r.fail("budget", "Session token budget reached — raise it in Settings to continue.");
            if (a.opts.max_cost_usd) |c| if (c > 0 and tot.cost >= c) {
                const msg = try std.fmt.allocPrint(r.arena, "Session cost ceiling reached (${d:.4} of ${d:.2}) — raise --max-cost / AGENT_MAX_COST_USD to continue.", .{ tot.cost, c });
                return r.fail("budget", msg);
            };
            // 5. served-window probe, first iteration of the run
            if (r.first_iteration and a.opts.probe_windows and a.opts.endpoint.dialect == .openai_chat and selfHosted(a.opts.endpoint.base_url)) try r.probe();
            // 6. history and compaction
            var hist = try r.s.history(r.arena);
            const m = a.meter();
            if (a.opts.client_compaction and !r.first_iteration) {
                switch (try r.cliff(hist, m)) {
                    .none => {},
                    .compacted => hist = try r.s.history(r.arena),
                    .cancelled => return r.cancelOut(),
                }
            }
            var est = try compaction.estHistory(r.arena, hist);
            if (a.opts.client_compaction) try r.tier1(hist, &est, m);
            // 9. the request
            const last = if (max) |mx| r.iter == mx - 1 else false;
            var cap = @min(a.opts.max_output_tokens, pricing.outputCeiling(r.s.model) orelse a.opts.max_output_tokens);
            if (r.turn_cap) |t| cap = @min(cap, t);
            const anchored = m.anchor != null or a.served_alloc != null;
            const max_tokens = clamp(cap, m.projected(est), a.window(), anchored);
            if (a.served_alloc) |w| {
                const fixed = r.fixedChars() / 4;
                if (w < fixed + 2048) return r.fail("context_exceeded", try tooSmall(r.arena, w, fixed, r.windowSource()));
            }
            const req: dialects.Request = .{
                .model = r.s.model,
                .system = a.opts.system_prompt,
                .messages = hist,
                .tools = try r.toolSpecs(),
                .tool_choice_none = last,
                .max_tokens = max_tokens,
                .effort = a.opts.effort,
            };
            r.first_iteration = false;
            const res = try r.callModel(req, false);
            const call = switch (res) {
                .cancelled => return r.cancelOut(),
                .failed => |t| return r.fail("error", t),
                .api => |e| {
                    if (a.opts.client_compaction) if (try compaction.contextOverflow(r.arena, e.body)) |ov| {
                        switch (try r.overflowRecover(hist, ov.limit)) {
                            .compacted => {
                                r.iter += 1;
                                continue;
                            },
                            .cancelled => return r.cancelOut(),
                            .none => {},
                        }
                    };
                    return r.fail("error", e.text);
                },
                .ok => |ok| ok,
            };
            const fin = call.final;
            // 12. persist
            const only_reasoning = blk: {
                for (fin.blocks) |b| if (b != .thinking) break :blk false;
                break :blk fin.blocks.len > 0;
            };
            const cut = if (fin.stop_reason) |sr| std.mem.eql(u8, sr, "max_tokens") else false;
            var row_seq: ?f64 = null;
            if (fin.blocks.len > 0 and !(cut and only_reasoning)) {
                const blocks = try copyBlocks(a.arena(), fin.blocks);
                row_seq = try r.s.appendRow(.assistant, blocks, a.host.wallMs());
            }
            // 13. usage
            try r.account(fin, call, row_seq, est, false);
            // 15. truncation detection
            if (a.served_alloc) |w| {
                const prompt = fin.usage.prompt_count;
                const total = r.fixedChars() / 4 + (try r.messageChars(hist)) / 4;
                if (prompt + 1 >= w or (total > w and prompt < total / 2)) {
                    const fixed = r.fixedChars() / 4;
                    if (w < fixed + 2048) return r.fail("context_exceeded", try tooSmall(r.arena, w, fixed, r.windowSource()));
                    return r.fail("context_exceeded", try std.fmt.allocPrint(r.arena, "The server cut this prompt to fit its {d}-token window ({d} tokens arrived) — the start of the conversation, the instructions included, was dropped without an error. Compact the conversation or start a new chat.", .{ w, prompt }));
                }
            }
            // 16. stop reasons
            const stop = fin.stop_reason orelse "end_turn";
            if (std.mem.eql(u8, stop, "refusal")) {
                r.emit(.{ .refusal = .{ .message = "The model declined this request for safety reasons.", .category = null } });
                return r.done("refusal", false);
            }
            if (std.mem.eql(u8, stop, "model_context_window_exceeded"))
                return r.fail("context_exceeded", "This conversation has outgrown the model's context window. Start a new chat — I can carry a summary over.");
            var calls: std.ArrayList(types.ToolUse) = .empty;
            for (fin.blocks) |b| if (b == .tool_use) try calls.append(r.arena, b.tool_use);
            if (cut) {
                if (calls.items.len == 0 and fin.clipped.len == 0) {
                    const has_text = blk: {
                        for (fin.blocks) |b| if (b == .text and std.mem.trim(u8, b.text.text, " \t\r\n").len > 0) break :blk true;
                        break :blk false;
                    };
                    if (!has_text and only_reasoning and r.nudgesUsed() < a.opts.ending_nudges) {
                        try r.nudge(ending_bodies.cut_reasoning);
                        r.iter += 1;
                        continue;
                    }
                    return r.done("max_tokens", false);
                }
                for (fin.clipped) |c| {
                    var o = json.obj(r.arena);
                    try json.put(&o, r.arena, "clipped", .{ .bool = true });
                    r.emit(.{ .tool_result = .{ .id = c.id, .name = c.name, .preview = "not executed: clipped by the output-token limit", .data = .{ .object = o } } });
                }
                if (r.clips_used >= 3) return r.done("max_tokens", false);
                r.clips_used += 1;
                const ar = a.arena();
                var co = json.obj(ar);
                try json.put(&co, ar, "clipped", .{ .bool = true });
                const msg = "Not executed: the response hit the output-token limit before the tool chain could run.";
                for (calls.items) |c| {
                    try r.s.recordAction(c.id, c.name, c.input, .rejected, msg, .{ .object = co }, a.host.wallMs());
                    r.emit(.{ .tool_result = .{ .id = c.id, .name = c.name, .preview = msg, .data = .{ .object = co } } });
                }
                if (calls.items.len > 0) try a.appendResultsFor(r.s, a.host.wallMs());
                try r.appendSystem("<output-limit>Your previous message was clipped by the output-token limit before its tool calls could run. Nothing was executed. Re-issue the work in smaller pieces — split large file writes into several smaller writes or edits, and don't restate long content you already have.</output-limit>");
                r.iter += 1;
                continue;
            }
            // 17. no tool calls: the ending guard
            if (calls.items.len == 0) {
                if (try r.endingGuard(fin.blocks)) {
                    r.iter += 1;
                    continue;
                }
                return r.done("end_turn", false);
            }
            // 18-19. loop guard counts and the tool round
            const verdicts = try r.countCalls(fin.blocks, false);
            switch (try r.toolRound(calls.items, verdicts)) {
                .paused => return r.done("awaiting_confirmation", false),
                .cancelled => return r.cancelOut(),
                .appended => {},
            }
            // 21-22. loop-guard stop and warning
            var all_rejected = true;
            var warn: std.ArrayList([]const u8) = .empty;
            for (verdicts.items) |v| {
                if (v.reject == null) all_rejected = false;
                if (v.warn) {
                    var dup = false;
                    for (warn.items) |w| if (std.mem.eql(u8, w, v.name)) {
                        dup = true;
                    };
                    if (!dup) try warn.append(r.arena, v.name);
                }
            }
            if (all_rejected) return r.fail("loop_detected", "The agent kept repeating identical tool calls and made no progress; stopping.");
            if (warn.items.len > 0) {
                std.mem.sort([]const u8, warn.items, {}, struct {
                    fn lt(_: void, x: []const u8, y: []const u8) bool {
                        return std.mem.order(u8, x, y) == .lt;
                    }
                }.lt);
                try r.appendSystem(try std.fmt.allocPrint(r.arena, "<loop-guard>You have called {s} with byte-identical input 3 times this turn — the result does not change on repetition. If the earlier output is gone from context it may have been compacted; otherwise change the input, use a different tool, or explain what is blocking you.</loop-guard>", .{try std.mem.join(r.arena, ", ", warn.items)}));
            }
            r.iter += 1;
        }
    }

    fn nudge(r: *Run, body: []const u8) !void {
        const k = r.nudgesUsed() + 1;
        try r.appendSystem(try std.fmt.allocPrint(r.arena, "<reply-incomplete>{s} (Retry {d} of {d}.)</reply-incomplete>", .{ body, k, r.agent.opts.ending_nudges }));
    }

    /// The ending guard (spec 03 §1.8). True when a nudge was appended.
    fn endingGuard(r: *Run, blocks: []const types.Block) !bool {
        const a = r.agent;
        if (a.opts.ending_nudges == 0 or r.nudgesUsed() >= a.opts.ending_nudges) return false;
        const text = try types.joinText(r.arena, blocks);
        const thinking = try types.joinThinking(r.arena, blocks);
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (hasMarkup(text)) {
            try r.nudge(ending_bodies.unparsed);
            return true;
        }
        if (trimmed.len == 0) {
            if (hasMarkup(thinking)) {
                try r.nudge(ending_bodies.unparsed_reasoning);
            } else if (std.mem.trim(u8, thinking, " \t\r\n").len > 0) {
                try r.nudge(ending_bodies.empty_reasoned);
            } else {
                try r.nudge(ending_bodies.empty);
            }
            return true;
        }
        if (trimmed[trimmed.len - 1] == ':') {
            const line_start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
            const line = json.prefixChars(std.mem.trim(u8, trimmed[line_start..], " \t"), 80);
            try r.nudge(try std.fmt.allocPrint(r.arena, "Your last reply announced a next step (\"{s}\") but made no tool call, so nothing ran. Do that step now with a tool call, or give your final answer.", .{line}));
            return true;
        }
        return false;
    }

    fn toolSpecs(r: *Run) ![]const dialects.ToolSpec {
        const a = r.agent;
        var out: std.ArrayList(dialects.ToolSpec) = .empty;
        for ((try a.offered(r.arena)).list.items) |t| {
            try out.append(r.arena, .{ .name = t.name, .description = t.description, .schema = t.schema });
        }
        return out.toOwnedSlice(r.arena);
    }

    fn fixedChars(r: *Run) usize {
        const a = r.agent;
        var o = json.Out.init(r.arena);
        if (a.opts.system_prompt) |s| o.str(s) catch {};
        for (a.registry.list.items) |t| {
            o.str(t.name) catch {};
            o.str(t.description) catch {};
            o.value(t.schema) catch {};
        }
        return json.charCount(o.items());
    }

    fn messageChars(r: *Run, hist: []const types.Message) !usize {
        var n: usize = 0;
        for (hist) |m| n += json.charCount(try types.blocksJson(r.arena, m.content));
        return n;
    }

    fn windowSource(r: *Run) []const u8 {
        return r.agent.window_source;
    }

    // ------------------------------------------------------------------ usage

    fn account(r: *Run, fin: stream.Final, call: CallOk, row_seq: ?f64, est_sent: u64, is_compaction: bool) !void {
        const a = r.agent;
        const u = fin.usage;
        const seller = if (a.opts.endpoint.dialect == .quantum) pricing.Seller.none else pricing.sellerForUrl(a.opts.endpoint.base_url);
        const rates = pricing.lookup(r.s.model, seller, a.today(r.arena));
        const b = pricing.bill(u, rates, a.opts.subscription);
        const lane: ?[]const u8 = if (a.opts.endpoint.dialect == .quantum) "quantum" else if (seller == .none) null else @tagName(seller);
        try r.s.addUsage(.{
            .model = r.s.model,
            .input_tokens = u.fresh_input,
            .output_tokens = u.output,
            .cache_read_tokens = u.cache_read,
            .cache_write_tokens = u.cache_write,
            .cost_usd = b.cost,
            .estimated = b.estimate,
            .unpriced = b.unpriced,
            .lane = lane,
            .row_seq = row_seq,
            .duration_ms = call.duration_ms,
            .stop_reason = fin.stop_reason,
            .ttft_ms = call.ttft_ms,
            .reasoning_tokens = u.reasoning,
            .compaction = is_compaction,
        }, a.host.wallMs());
        if (u.prompt_count > 0 and !is_compaction) a.meter().observe(u.prompt_count, est_sent);
        if (is_compaction) return;
        const tot = r.s.totals();
        r.emit(.{ .usage = .{
            .tokens_in = tot.tokens_in,
            .tokens_out = tot.tokens_out,
            .context_tokens = u.promptSize(),
            .cache_read = u.cache_read,
            .cost_usd = tot.cost,
            .cost_is_estimate = b.estimate,
            .cost_unpriced = b.unpriced,
            .ttft_ms = call.ttft_ms,
            .call = .{
                .model = r.s.model,
                .input_tokens = u.fresh_input,
                .cache_read = u.cache_read,
                .cache_write = u.cache_write,
                .output_tokens = u.output,
                .reasoning_tokens = u.reasoning,
                .cost_usd = b.cost,
                .duration_ms = call.duration_ms,
                .stop_reason = fin.stop_reason,
                .prefill_tokens = u.prefill_tokens,
                .prefill_ms = u.prefill_ms,
                .gen_tokens = u.gen_tokens,
                .gen_ms = u.gen_ms,
            },
        } });
    }

    // ------------------------------------------------------------------ model calls

    const Exchange = struct {
        run: *Run,
        dialect: dialects.Dialect,
        acc: *stream.Accumulator,
        decoder: *dialects.Decoder,
        status: u16 = 0,
        reason: []const u8 = "",
        retry_after: ?u64 = null,
        request_id: ?[]const u8 = null,
        body: std.ArrayList(u8) = .empty,
        decode_failed: bool = false,
        silent: bool,
        sent_ns: u64,
        last_beat_ns: u64,

        fn sink(ex: *Exchange) host_mod.HttpSink {
            return .{ .ctx = ex, .head = onHead, .data = onData, .tick = onTick };
        }

        fn onHead(ctx: *anyopaque, status: u16, reason: []const u8, retry_after: ?u64, request_id: ?[]const u8) void {
            const ex: *Exchange = @ptrCast(@alignCast(ctx));
            ex.status = status;
            ex.reason = ex.run.arena.dupe(u8, reason) catch "";
            ex.retry_after = retry_after;
            ex.request_id = if (request_id) |x| ex.run.arena.dupe(u8, x) catch null else null;
        }

        fn onData(ctx: *anyopaque, bytes: []const u8) bool {
            const ex: *Exchange = @ptrCast(@alignCast(ctx));
            if (ex.status < 200 or ex.status >= 300) {
                if (ex.body.items.len < 64 * 1024) ex.body.appendSlice(ex.run.arena, bytes) catch {};
                return true;
            }
            const more = ex.decoder.feed(bytes) catch {
                ex.decode_failed = true;
                return false;
            };
            return more and !ex.run.agent.cancelled();
        }

        fn onTick(ctx: *anyopaque) void {
            const ex: *Exchange = @ptrCast(@alignCast(ctx));
            if (ex.silent) return;
            const a = ex.run.agent;
            const now = a.host.monoNs();
            const since = ex.acc.last_content_ns orelse ex.sent_ns;
            const from = @max(since, ex.last_beat_ns);
            if (now -| from < 2000 * std.time.ns_per_ms) return;
            ex.last_beat_ns = now;
            const quiet_ms = (now -| since) / std.time.ns_per_ms;
            const streamed = ex.acc.streamed_chars / 4;
            var est: u64 = 0;
            if (ex.acc.first_content_ns) |first| if (streamed > 0) {
                const span = (ex.acc.last_content_ns.? -| first);
                if (span < std.time.ns_per_s or streamed < 8) {
                    est = streamed;
                } else {
                    const span_s = @as(f64, @floatFromInt(span)) / 1e9;
                    const quiet_s = @as(f64, @floatFromInt(now -| ex.acc.last_content_ns.?)) / 1e9;
                    est = streamed + @as(u64, @intFromFloat(@floor(@as(f64, @floatFromInt(streamed)) / span_s * quiet_s)));
                }
            };
            a.emit(.{ .generating = .{ .quiet_ms = quiet_ms, .after = ex.acc.last_kind, .est_tokens = est } });
        }
    };

    fn liveEmit(ctx: *anyopaque, ev: Event) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.emit(ev);
    }
    fn liveSilent(_: *anyopaque, _: Event) void {}
    fn liveNow(ctx: *anyopaque) u64 {
        const r: *Run = @ptrCast(@alignCast(ctx));
        return r.agent.host.monoNs();
    }
    fn liveRandom(ctx: *anyopaque, buf: []u8) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.agent.host.fill(buf);
    }

    /// Wait `ms`, waking early on cancel. False when cancelled.
    fn sleepCancellable(r: *Run, ms: u64) bool {
        const a = r.agent;
        const end = a.host.monoNs() + ms * std.time.ns_per_ms;
        while (true) {
            if (a.cancelled()) return false;
            const now = a.host.monoNs();
            if (now >= end) return true;
            const left: i32 = @intCast(@min(200, (end - now) / std.time.ns_per_ms + 1));
            if (a.wake[0] >= 0) {
                if (os.readable(a.wake[0], left)) return false;
            } else os.sleepMs(@intCast(left));
        }
    }

    fn backoffMs(r: *Run, k: u32) u64 {
        const capped: u64 = @min(500 * (@as(u64, 1) << @intCast(@min(k, 10))), 8000);
        var b: [8]u8 = undefined;
        r.agent.host.fill(&b);
        const jitter = std.mem.readInt(u64, &b, .little) % @max(1, capped / 2);
        return capped / 2 + jitter;
    }

    /// Send, stream and retry one model call (spec 04 §1.7).
    fn callModel(r: *Run, req_in: dialects.Request, silent: bool) !CallResult {
        const a = r.agent;
        const ep = a.opts.endpoint;
        var req = req_in;
        req.origin = try endpoint.origin(r.arena, ep.dialect, ep.base_url);
        req.first_party = endpoint.isAnthropic(ep.base_url);
        req.replay_reasoning = !r.reasoning_refused;
        var body = try dialects.encode(r.arena, ep.dialect, req);
        const url = try dialects.url(r.arena, ep, req.model);
        var sends: u32 = 0;
        var restarts: u32 = 0;
        var replays: u32 = 0;
        const first_send = a.host.monoNs();
        while (true) {
            if (a.cancelled()) return .cancelled;
            var idem: [36]u8 = undefined;
            a.host.uuid(&idem);
            const hdrs = try dialects.headers(r.arena, ep, try r.arena.dupe(u8, &idem));
            const hh = try r.arena.alloc(host_mod.Header, hdrs.len);
            for (hdrs, 0..) |h, i| hh[i] = .{ .name = h.name, .value = h.value };
            var acc = stream.Accumulator.init(r.arena, .{ .ctx = r, .emit = if (silent) liveSilent else liveEmit, .now_ns = liveNow, .random = liveRandom });
            acc.origin = req.origin;
            var dec = dialects.Decoder.init(ep.dialect, &acc, a.host.clock.wall_ns(a.host.clock.ctx));
            const sent = a.host.monoNs();
            var ex: Exchange = .{ .run = r, .dialect = ep.dialect, .acc = &acc, .decoder = &dec, .silent = silent, .sent_ns = sent, .last_beat_ns = sent };
            const control: host_mod.Control = .{ .cancelled = &a.cancel_flag, .wake_fd = if (a.wake[0] >= 0) a.wake[0] else null };
            const hreq: host_mod.HttpRequest = .{
                .url = url,
                .headers = hh,
                .body = body,
                .first_byte_timeout_ms = a.opts.first_event_timeout_ms,
                .idle_timeout_ms = a.opts.idle_timeout_ms,
                .control = &control,
            };
            var detail: [256]u8 = @splat(0);
            const sk = ex.sink();
            sends += 1;
            var transport_err: ?[]const u8 = null;
            a.host.http.stream(a.host.http.ctx, &hreq, &sk, &detail) catch |e| switch (e) {
                error.Cancelled => return .cancelled,
                error.SendFailed => {
                    if (a.cancelled()) return .cancelled;
                    return .{ .failed = try std.fmt.allocPrint(r.arena, "http: error sending request for url ({s}): {s}", .{ url, std.mem.sliceTo(&detail, 0) }) };
                },
                error.OutOfMemory => return error.OutOfMemory,
                error.Timeout => transport_err = try std.fmt.allocPrint(r.arena, "stream: no data from the provider for {d}s", .{(if (acc.count == 0) a.opts.first_event_timeout_ms else a.opts.idle_timeout_ms) / 1000}),
                error.Transport => transport_err = try std.fmt.allocPrint(r.arena, "http: {s}", .{std.mem.sliceTo(&detail, 0)}),
            };
            if (a.cancelled()) return .cancelled;
            if (ex.status != 0 and (ex.status < 200 or ex.status >= 300)) {
                const err_body = try json.lossy(r.arena, ex.body.items);
                const retryable = ex.status == 429 or (ex.status >= 500 and ex.status <= 599);
                if (retryable and sends < 7) {
                    const first_line = if (std.mem.indexOfScalar(u8, err_body, '\n')) |i| err_body[0..i] else err_body;
                    const reason = try std.fmt.allocPrint(r.arena, "HTTP {d}: {s}", .{ ex.status, json.prefixChars(first_line, 160) });
                    r.emit(.{ .retry = .{ .phase = "establish", .attempt = sends, .reason = reason } });
                    const wait: u64 = if (ex.retry_after) |s| @as(u64, @min(s, 60)) * 1000 else r.backoffMs(sends - 1);
                    if (!r.sleepCancellable(wait)) return .cancelled;
                    r.iter += 1;
                    continue;
                }
                if (ex.status == 400 and req.replay_reasoning and refusedReasoning(ep.dialect, err_body)) {
                    r.reasoning_refused = true;
                    req.replay_reasoning = false;
                    body = try dialects.encode(r.arena, ep.dialect, req);
                    r.emit(.{ .retry = .{ .phase = "establish", .attempt = sends, .reason = "the provider refused earlier reasoning; the request is sent again without it" } });
                    continue;
                }
                return .{ .api = .{ .status = ex.status, .body = err_body, .text = try dialects.apiError(r.arena, ep.dialect, ex.status, ex.reason, err_body, ex.request_id) } };
            }
            if (transport_err == null and !ex.decode_failed) {
                dec.end() catch {
                    ex.decode_failed = true;
                };
            }
            if (acc.complete and acc.err == null and transport_err == null and !ex.decode_failed) {
                const end = a.host.monoNs();
                const fin = try acc.finish();
                return .{ .ok = .{
                    .final = fin,
                    .ttft_ms = if (acc.first_content_ns) |t| (t -| sent) / std.time.ns_per_ms else null,
                    .duration_ms = (end -| first_send) / std.time.ns_per_ms,
                } };
            }
            const why: []const u8 = acc.err orelse transport_err orelse if (acc.count == 0) "connection closed before the first event" else "stream: stream ended before message_stop";
            if (acc.count == 0) {
                if (restarts >= 3) return .{ .failed = why };
                restarts += 1;
                r.emit(.{ .retry = .{ .phase = "stream", .attempt = restarts, .reason = why } });
                if (!r.sleepCancellable(r.backoffMs(restarts - 1))) return .cancelled;
            } else {
                if (replays >= 3) return .{ .failed = why };
                replays += 1;
                if (!silent) for (acc.slots.items) |s| if (s.kind == .tool_use) {
                    var o = json.obj(r.arena);
                    try json.put(&o, r.arena, "replayed", .{ .bool = true });
                    r.emit(.{ .tool_result = .{ .id = s.id, .name = s.name, .preview = "not executed: the stream dropped and the request was sent again", .data = .{ .object = o } } });
                };
                r.emit(.{ .retry = .{ .phase = "stream_replay", .attempt = replays, .reason = try std.fmt.allocPrint(r.arena, "the stream dropped after {d} events ({s}); the partial reply is discarded and the request sent again", .{ acc.count, why }) } });
                if (!r.sleepCancellable(r.backoffMs(replays - 1))) return .cancelled;
            }
            r.iter += 1;
        }
    }

    // ------------------------------------------------------------------ loop guard

    const CallVerdict = struct { name: []const u8, reject: ?u32 = null, warn: bool = false };

    fn countCalls(r: *Run, blocks: []const types.Block, rebuild: bool) !std.ArrayList(CallVerdict) {
        var out: std.ArrayList(CallVerdict) = .empty;
        var fps: std.ArrayList([]const u8) = .empty;
        for (blocks) |b| if (b == .tool_use) {
            try fps.append(r.arena, try std.fmt.allocPrint(r.agent.arena(), "{s}\x00{s}", .{ b.tool_use.name, try json.stringify(r.arena, b.tool_use.input) }));
        };
        var progress = false;
        for (fps.items) |fp| if (!r.seen.contains(fp)) {
            progress = true;
        };
        if (progress) r.since_progress.clearRetainingCapacity();
        var i: usize = 0;
        for (blocks) |b| if (b == .tool_use) {
            const fp = fps.items[i];
            i += 1;
            const g1 = try r.seen.getOrPut(r.agent.arena(), fp);
            g1.value_ptr.* = if (g1.found_existing) g1.value_ptr.* + 1 else 1;
            const g2 = try r.since_progress.getOrPut(r.agent.arena(), fp);
            g2.value_ptr.* = if (g2.found_existing) g2.value_ptr.* + 1 else 1;
            var v: CallVerdict = .{ .name = b.tool_use.name };
            if (!rebuild) {
                if (g2.value_ptr.* >= 5) v.reject = g2.value_ptr.* else if (g2.value_ptr.* == 3) v.warn = true;
            }
            try out.append(r.arena, v);
        };
        return out;
    }

    fn clearLoopGuard(r: *Run) void {
        r.seen.clearRetainingCapacity();
        r.since_progress.clearRetainingCapacity();
    }

    // ------------------------------------------------------------------ tool rounds

    const RoundEnd = enum { paused, appended, cancelled };

    fn toolResult(r: *Run, id: []const u8, name: []const u8, out: tools.Output) void {
        r.emit(.{ .tool_result = .{ .id = id, .name = name, .preview = json.prefixChars(out.for_model, 400), .data = out.for_client } });
    }

    fn toolRound(r: *Run, calls: []const types.ToolUse, verdicts: std.ArrayList(CallVerdict)) !RoundEnd {
        const a = r.agent;
        const ar = a.arena();
        const now = a.host.wallMs();
        const Queued = struct { call: types.ToolUse, input: Value, tool: ?*const tools.Tool };
        var queued: std.ArrayList(Queued) = .empty;
        var paused = false;
        for (calls, 0..) |c, i| {
            const v = verdicts.items[i];
            if (v.reject) |n| {
                const msg = try std.fmt.allocPrint(ar, "Loop guard: this exact {s} call (byte-identical input) has been issued {d} times this turn. The result has not changed, so it was not executed. Change the input, use a different tool, or explain what is blocking you.", .{ c.name, n });
                var o = json.obj(ar);
                try json.put(&o, ar, "loop_guard", .{ .bool = true });
                try json.put(&o, ar, "repeats", .{ .integer = n });
                try r.s.recordAction(c.id, c.name, c.input, .rejected, msg, .{ .object = o }, now);
                r.toolResult(c.id, c.name, .{ .for_model = msg, .for_client = .{ .object = o } });
                continue;
            }
            if (json.get(c.input, "__unparsed_arguments__")) |marker| {
                const msg = try tools.unparsedMessage(ar, c.name, marker);
                try r.refuse(c, msg, now);
                continue;
            }
            const tool = a.registry.get(c.name) orelse {
                try queued.append(r.arena, .{ .call = c, .input = c.input, .tool = null });
                continue;
            };
            var input = try schema.coerce(ar, tool.schema, c.input);
            if (try schema.validate(ar, tool.name, tool.schema, input)) |msg| {
                try r.refuse(c, msg, now);
                continue;
            }
            if (tool.vtable.vet) |vet| if (try vet(tool, ar, &input)) |msg| {
                try r.refuse(c, msg, now);
                continue;
            };
            const prim = a.primaryFor(r.arena, c.name, tool, input);
            const rd = try permissions.decide(r.arena, a.rules, c.name, prim);
            const fast = tool.class == .confirm and (rd == .allow or (a.tier == .yolo and rd == .none));
            if (tool.class == .client) {
                if (tool.client_confirm) {
                    try r.stage(c, tool, input, now);
                } else {
                    try r.s.recordAction(c.id, c.name, input, .pending, null, null, now);
                    r.emit(.{ .client_tool = .{ .id = c.id, .tool = c.name, .input = input } });
                }
                paused = true;
                continue;
            }
            if (tool.class == .confirm and !fast) {
                try r.stage(c, tool, input, now);
                paused = true;
                continue;
            }
            if (rd == .deny) {
                var o = json.obj(ar);
                try json.put(&o, ar, "denied_by_rule", .{ .string = rd.deny });
                try json.put(&o, ar, "reason", .{ .string = rejected_reason });
                try r.s.recordAction(c.id, c.name, input, .rejected, rejected_reason, .{ .object = o }, now);
                r.toolResult(c.id, c.name, .{ .for_model = rejected_reason, .for_client = .{ .object = o } });
                continue;
            }
            try queued.append(r.arena, .{ .call = c, .input = input, .tool = tool });
        }
        for (queued.items) |q| {
            if (a.cancelled()) return .cancelled;
            r.emit(.{ .tool_executing = .{ .id = q.call.id, .name = q.call.name, .input = q.input } });
            const out: tools.Output = if (q.tool) |t| blk: {
                const exec = t.vtable.execute orelse break :blk try tools.errorOutput(ar, try std.fmt.allocPrint(ar, "{s} executes in the embedding app; no client result was posted back", .{t.name}));
                const ex: tools.Exec = .{ .arena = ar, .ctx = t.ctx, .cancelled = &a.cancel_flag };
                break :blk exec(t, &ex, q.input) catch |e| try tools.errorOutput(ar, @errorName(e));
            } else try tools.errorOutput(ar, try tools.unknownToolMessage(ar, &(try a.offered(ar)), q.call.name));
            if (a.cancelled()) return .cancelled;
            try r.s.recordAction(q.call.id, q.call.name, q.input, .auto, out.for_model, out.for_client, a.host.wallMs());
            r.toolResult(q.call.id, q.call.name, out);
        }
        if (paused) return .paused;
        try a.appendResultsFor(r.s, a.host.wallMs());
        return .appended;
    }

    fn refuse(r: *Run, c: types.ToolUse, msg: []const u8, now: u64) !void {
        const ar = r.agent.arena();
        var o = json.obj(ar);
        try json.put(&o, ar, "error", .{ .string = msg });
        try r.s.recordAction(c.id, c.name, c.input, .rejected, msg, .{ .object = o }, now);
        r.toolResult(c.id, c.name, .{ .for_model = msg, .for_client = .{ .object = o } });
    }

    fn stage(r: *Run, c: types.ToolUse, tool: *const tools.Tool, input: Value, now: u64) !void {
        const desc = try tools.describe(r.agent.arena(), tool, input);
        try r.s.recordAction(c.id, c.name, input, .pending, null, null, now);
        r.emit(.{ .action_staged = .{ .id = c.id, .tool = c.name, .input = input, .description = desc } });
    }

    // ------------------------------------------------------------------ compaction

    const Compacted = enum { none, compacted, cancelled };

    fn epochRows(r: *Run) ![]types.Message {
        var out: std.ArrayList(types.Message) = .empty;
        var seqs: std.ArrayList(f64) = .empty;
        _ = &seqs;
        for (r.s.rows.items) |row| {
            if (r.s.before_seq) |b| if (row.seq < b) continue;
            try out.append(r.arena, .{ .role = row.role, .content = row.content });
        }
        return out.toOwnedSlice(r.arena);
    }

    fn epochSeqs(r: *Run) ![]f64 {
        var out: std.ArrayList(f64) = .empty;
        for (r.s.rows.items) |row| {
            if (r.s.before_seq) |b| if (row.seq < b) continue;
            try out.append(r.arena, row.seq);
        }
        return out.toOwnedSlice(r.arena);
    }

    fn atPhaseBoundary(r: *Run, hist: []const types.Message) bool {
        if (hist.len < 3) return false;
        const newest = hist[hist.len - 1];
        if (types.isOperatorMessage(newest)) return true;
        var i = hist.len;
        while (i > 0) {
            i -= 1;
            if (hist[i].role != .assistant) continue;
            const blocks = hist[i].content;
            var any_build = false;
            var all_ok = true;
            var only_cmd = true;
            for (blocks) |b| if (b == .tool_use) {
                if (std.mem.eql(u8, b.tool_use.name, "todo_write")) return true;
                if (!std.mem.eql(u8, b.tool_use.name, "run_command")) {
                    only_cmd = false;
                    continue;
                }
                const res = if (i + 1 < hist.len) findResult(hist[i + 1].content, b.tool_use.id) else null;
                const ok = if (res) |x| (std.mem.eql(u8, x, "exit 0") or std.mem.startsWith(u8, x, "exit 0\n")) else false;
                if (!ok) all_ok = false;
                const stages = argvStages(r.arena, b.tool_use.input) catch &.{};
                const line = permissions.display(r.arena, stages) catch "";
                if (compaction.buildOrTest(line)) any_build = true;
            };
            return only_cmd and all_ok and any_build;
        }
        return false;
    }

    fn findResult(blocks: []const types.Block, id: []const u8) ?[]const u8 {
        for (blocks) |b| if (b == .tool_result and std.mem.eql(u8, b.tool_result.tool_use_id, id)) return if (b.tool_result.is_error) null else b.tool_result.content;
        return null;
    }

    fn harnessLine(r: *Run) ![]const u8 {
        return std.fmt.allocPrint(r.arena, "- workdir: {s} (each foreground command starts here)", .{r.agent.opts.workdir_display orelse "."});
    }

    /// Tier 2 (spec 08 §1.5).
    fn cliff(r: *Run, hist: []const types.Message, m: *compaction.Meter) !Compacted {
        const a = r.agent;
        const w = a.window();
        const kb = compaction.bound(a.opts.knobs, w);
        const est = try compaction.estHistory(r.arena, hist);
        const projected = m.projected(est);
        const anchored = m.anchor != null;
        const trigger = if (anchored) (projected >= kb.hard or (projected >= kb.soft and r.atPhaseBoundary(hist))) else projected >= w;
        if (!trigger) return .none;
        if (a.opts.max_iterations) |mx| if (mx -| r.iter < 3) return .none;
        const rows = try r.epochRows();
        const us = try compaction.units(r.arena, rows);
        if (us.len < 2) return .none;
        const est_rows = try compaction.estHistory(r.arena, rows);
        const keep_est = @min(est_rows, m.unitsFor(est_rows, kb.keep_tokens));
        const first_kept = try compaction.planKeep(r.arena, rows, us, kb.keep_turns, keep_est);
        // The summary request: the session's next request plus the instruction.
        var msgs: std.ArrayList(types.Message) = .empty;
        try msgs.appendSlice(r.arena, hist);
        const ib = try r.arena.alloc(types.Block, 1);
        ib[0] = .{ .text = .{ .text = compaction.cliff_instruction } };
        try msgs.append(r.arena, .{ .role = .user, .content = ib });
        var cap = @min(kb.summary_max, pricing.outputCeiling(r.s.model) orelse kb.summary_max);
        cap = clamp(cap, projected, w, anchored or a.served_alloc != null);
        const req: dialects.Request = .{ .model = r.s.model, .system = a.opts.system_prompt, .messages = msgs.items, .tools = try r.toolSpecs(), .tool_choice_none = true, .max_tokens = cap, .effort = a.opts.effort };
        var handoff: ?[]const u8 = null;
        switch (try r.callModel(req, true)) {
            .cancelled => return .cancelled,
            .ok => |ok| {
                try r.account(ok.final, ok, null, est, true);
                handoff = try compaction.handoffText(r.arena, ok.final.blocks);
            },
            else => {},
        }
        if (handoff == null) handoff = try r.condensedDraft(rows, us, first_kept, kb);
        return r.applyCompaction(rows, us, first_kept, handoff, projected, kb, w);
    }

    /// The condensed draft (spec 08 §1.5): a separate, tool-less request.
    fn condensedDraft(r: *Run, rows: []const types.Message, us: []const compaction.Unit, first_kept: usize, kb: compaction.Bounded) !?[]const u8 {
        _ = first_kept;
        const a = r.agent;
        var opener: []const u8 = "Conversation to summarize for the handoff:";
        if (r.s.summary) |prev| opener = try std.fmt.allocPrint(r.arena, "{s}\n\n[Earlier epoch summary to carry forward:]\n{s}", .{ opener, json.prefixChars(prev, 24_000) });
        var chosen: std.ArrayList(usize) = .empty;
        var budget: u64 = 0;
        var k = us.len;
        while (k > 0) {
            k -= 1;
            const e = try compaction.unitEst(r.arena, rows, us[k]);
            if (budget + e > 36_000) break;
            budget += e;
            try chosen.append(r.arena, k);
        }
        // the task unit too
        for (us, 0..) |u, i| {
            if (rows[u.start].role == .user and !types.hasToolResult(rows[u.start].content)) {
                var have = false;
                for (chosen.items) |c| if (c == i) {
                    have = true;
                };
                if (!have) try chosen.append(r.arena, i);
                break;
            }
        }
        std.mem.sort(usize, chosen.items, {}, std.sort.asc(usize));
        var msgs: std.ArrayList(types.Message) = .empty;
        const ob = try r.arena.alloc(types.Block, 1);
        ob[0] = .{ .text = .{ .text = opener } };
        try msgs.append(r.arena, .{ .role = .user, .content = ob });
        for (chosen.items, 0..) |ci, n| {
            const u = us[ci];
            for (rows[u.start..u.end]) |row| {
                if (row.role == .system) {
                    const t = try types.joinText(r.arena, row.content);
                    const b = try r.arena.alloc(types.Block, 1);
                    b[0] = .{ .text = .{ .text = try std.fmt.allocPrint(r.arena, "<system-context>{s}</system-context>", .{t}) } };
                    try msgs.append(r.arena, .{ .role = .user, .content = b });
                } else try msgs.append(r.arena, row);
            }
            // a final anchor unit with no result is dropped
            if (n == chosen.items.len - 1 and rows[u.end - 1].role == .assistant and types.hasToolUse(rows[u.end - 1].content)) _ = msgs.pop();
        }
        // blank all but the newest 6 results
        var total: usize = 0;
        for (msgs.items) |m| for (m.content) |b| if (b == .tool_result) {
            total += 1;
        };
        var idx: usize = 0;
        for (msgs.items) |*m| {
            const nb = try r.arena.dupe(types.Block, m.content);
            for (nb) |*b| if (b.* == .tool_result) {
                if (idx + 6 < total) b.tool_result.content = compaction.placeholder;
                idx += 1;
            };
            m.content = nb;
        }
        const cap = @max(1024, kb.summary_max);
        const req: dialects.Request = .{ .model = r.s.model, .system = compaction.handoff_system, .messages = msgs.items, .max_tokens = cap };
        _ = a;
        switch (try r.callModel(req, true)) {
            .ok => |ok| return compaction.handoffText(r.arena, ok.final.blocks),
            else => return null,
        }
    }

    fn applyCompaction(r: *Run, rows: []const types.Message, us: []const compaction.Unit, first_kept: usize, handoff: ?[]const u8, tokens_before: u64, kb: compaction.Bounded, w: u64) !Compacted {
        const a = r.agent;
        const seqs = try r.epochSeqs();
        var pins = compaction.pinsFrom(r.s.summary);
        if (pins.task == null) pins.task = try compaction.taskText(r.arena, rows[0..us[first_kept].start]);
        const summary = if (handoff) |h|
            try compaction.composeHandoff(r.arena, pins, try r.harnessLine(), r.s.model, h)
        else
            try compaction.composeStub(r.arena, pins, r.s.summary, rows[0..us[first_kept].start], us[0..first_kept]);
        const boundary = seqs[us[first_kept].start];
        try r.s.setEpoch(boundary, try a.arena().dupe(u8, summary), a.host.wallMs());
        const m = a.meter();
        m.anchor = null;
        r.clearLoopGuard();
        r.turn_cap = null;
        const after = @min(kb.keep_tokens, tokens_before) + compaction.estChars(json.charCount(summary));
        r.emit(.{ .compaction = .{ .dropped_units = first_kept, .tokens_before = tokens_before, .tokens_after = after, .handoff = handoff != null, .context_window = w } });
        return .compacted;
    }

    /// Overflow recovery (spec 08 §1.11).
    fn overflowRecover(r: *Run, hist: []const types.Message, limit: ?u64) !Compacted {
        _ = hist;
        const a = r.agent;
        if (limit) |l| a.window_override = if (a.opts.context_window) |cap| @min(l, cap) else l;
        const w = a.window();
        const kb = compaction.bound(a.opts.knobs, w);
        const rows = try r.epochRows();
        const us = try compaction.units(r.arena, rows);
        if (us.len < 2) return .none;
        const first_kept = try compaction.planKeep(r.arena, rows, us, kb.keep_turns, kb.keep_tokens);
        var before = try compaction.estHistory(r.arena, rows);
        if (r.s.summary) |s| before += compaction.estChars(json.charCount(s));
        const handoff = try r.condensedDraft(rows, us, first_kept, kb);
        if (a.cancelled()) return .cancelled;
        return r.applyCompaction(rows, us, first_kept, handoff, before, kb, w);
    }

    /// Tier 1 (spec 08 §1.6) on the request history in place.
    fn tier1(r: *Run, hist: []types.Message, est: *u64, m: *compaction.Meter) !void {
        const a = r.agent;
        const w = a.window();
        const kb = compaction.bound(a.opts.knobs, w);
        const fits = if (m.anchor != null) w - kb.rr else w;
        const projected = m.projected(est.*);
        if (projected <= fits) return;
        const target = m.unitsFor(est.*, kb.hard);
        // copy the blocks so blanking edits only this request
        for (hist) |*msg| msg.content = try r.arena.dupe(types.Block, msg.content);
        const cleared = try compaction.blank(r.arena, hist, est.*, target);
        var new_est = try compaction.estHistory(r.arena, hist);
        if (m.projected(new_est) > fits) {
            for (hist) |*msg| for (msg.content) |*b| if (b.* == .tool_result) {
                if (new_est <= target) break;
                const n = json.charCount(b.tool_result.content);
                if (n <= 4000) continue;
                const keep = @max(4000, n -| @as(usize, @intCast((new_est - target) * 4)));
                b.tool_result.content = try compaction.sliceHeadTail(r.arena, b.tool_result.content, keep);
                new_est = try compaction.estHistory(r.arena, hist);
            };
        }
        var fresh: std.ArrayList([]const u8) = .empty;
        for (cleared) |id| if (!r.reported_cleared.contains(id)) {
            try r.reported_cleared.put(a.arena(), try a.arena().dupe(u8, id), {});
            try fresh.append(r.arena, id);
        };
        if (cleared.len > 0) r.clearLoopGuard();
        if (fresh.items.len > 0) r.emit(.{ .tool_results_cleared = .{ .cleared_ids = fresh.items, .kept_recent = 6, .tokens_before = projected, .tokens_after = m.projected(new_est), .context_window = w } });
        est.* = new_est;
    }

    // ------------------------------------------------------------------ served-window probe

    const ProbeSink = struct {
        body: std.ArrayList(u8) = .empty,
        status: u16 = 0,
        arena: Allocator,
        fn head(ctx: *anyopaque, status: u16, _: []const u8, _: ?u64, _: ?[]const u8) void {
            const p: *ProbeSink = @ptrCast(@alignCast(ctx));
            p.status = status;
        }
        fn data(ctx: *anyopaque, bytes: []const u8) bool {
            const p: *ProbeSink = @ptrCast(@alignCast(ctx));
            if (p.body.items.len < 1 << 20) p.body.appendSlice(p.arena, bytes) catch return false;
            return true;
        }
        fn tick(_: *anyopaque) void {}
    };

    fn probeGet(r: *Run, method: []const u8, url: []const u8, body: []const u8) ?Value {
        const a = r.agent;
        var ps: ProbeSink = .{ .arena = r.arena };
        const control: host_mod.Control = .{ .cancelled = &a.cancel_flag, .wake_fd = if (a.wake[0] >= 0) a.wake[0] else null };
        const hdrs = [_]host_mod.Header{.{ .name = "content-type", .value = "application/json" }};
        const hreq: host_mod.HttpRequest = .{ .method = method, .url = url, .headers = if (std.mem.eql(u8, method, "POST")) &hdrs else &.{}, .body = body, .first_byte_timeout_ms = 3000, .idle_timeout_ms = 3000, .total_timeout_ms = 3000, .control = &control };
        const sk: host_mod.HttpSink = .{ .ctx = &ps, .head = ProbeSink.head, .data = ProbeSink.data, .tick = ProbeSink.tick };
        var detail: [256]u8 = undefined;
        a.host.http.stream(a.host.http.ctx, &hreq, &sk, &detail) catch return null;
        if (ps.status < 200 or ps.status >= 300) return null;
        return json.parse(r.arena, ps.body.items) catch null;
    }

    /// Ask a self-hosted server for the window it serves (spec 08 §1.8).
    fn probe(r: *Run) !void {
        const a = r.agent;
        if (a.probe_found or a.probe_asks >= 3) return;
        a.probe_asks += 1;
        const base = std.mem.trimEnd(u8, a.opts.endpoint.base_url, "/");
        const origin = if (std.mem.endsWith(u8, base, "/v1")) base[0 .. base.len - 3] else base;
        const model = r.s.model;
        var found: ?struct { tokens: u64, source: []const u8 } = null;
        if (r.probeGet("GET", try std.fmt.allocPrint(r.arena, "{s}/api/ps", .{origin}), "")) |v| {
            if (json.getArr(v, "models")) |ms| for (ms) |e| {
                const name = json.getStr(e, "name") orelse json.getStr(e, "model") orelse continue;
                const matches = std.mem.eql(u8, name, model) or (std.mem.endsWith(u8, name, ":latest") and std.mem.eql(u8, name[0 .. name.len - 7], model));
                if (matches) if (json.getU64(e, "context_length")) |n| if (n > 0) {
                    found = .{ .tokens = n, .source = "ollama /api/ps" };
                };
            };
        }
        if (found == null) if (r.probeGet("GET", try std.fmt.allocPrint(r.arena, "{s}/models", .{base}), "")) |v| {
            if (json.getArr(v, "data")) |ds| for (ds) |e| {
                if (!std.mem.eql(u8, json.getStr(e, "id") orelse "", model)) continue;
                if (json.getU64(e, "max_model_len")) |n| if (n > 0) {
                    found = .{ .tokens = n, .source = "vllm /v1/models" };
                };
            };
        };
        if (found == null) if (r.probeGet("GET", try std.fmt.allocPrint(r.arena, "{s}/props", .{origin}), "")) |v| {
            const n = if (json.get(v, "default_generation_settings")) |d| json.getU64(d, "n_ctx") else null;
            if (n orelse json.getU64(v, "n_ctx")) |x| if (x > 0) {
                found = .{ .tokens = x, .source = "llama.cpp /props" };
            };
        };
        const f = found orelse return;
        a.probe_found = true;
        const tokens = if (a.opts.context_window) |cap| @min(f.tokens, cap) else f.tokens;
        a.served_alloc = f.tokens;
        a.window_source = f.source;
        const prev = a.window();
        if (tokens != prev) {
            a.window_override = tokens;
            r.emit(.{ .context_window = .{ .model = model, .tokens = tokens, .previous = prev, .source = f.source } });
        }
    }
};

/// A 400 about replayed reasoning: its signature does not verify for this
/// key, model or history.
fn refusedReasoning(d: dialects.Dialect, body: []const u8) bool {
    const mark: []const []const u8 = switch (d) {
        .messages => &.{"`signature` in `thinking`"},
        .responses => &.{ "invalid_encrypted_content", "encrypted content" },
        .interactions => &.{ "thought signature", "thought_signature" },
        else => return false,
    };
    for (mark) |m| if (std.ascii.findIgnoreCase(body, m) != null) return true;
    return false;
}

fn selfHosted(url: []const u8) bool {
    var rest = url;
    if (std.mem.startsWith(u8, rest, "http://")) rest = rest[7..] else if (std.mem.startsWith(u8, rest, "https://")) rest = rest[8..];
    const end = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
    const h = rest[0..end];
    if (std.mem.eql(u8, h, "localhost") or std.mem.endsWith(u8, h, ".localhost") or std.mem.endsWith(u8, h, ".local") or std.mem.endsWith(u8, h, ".lan") or std.mem.endsWith(u8, h, ".internal") or std.mem.endsWith(u8, h, ".ts.net")) return true;
    if (std.mem.indexOfScalar(u8, h, '.') == null) return true;
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, h, '.');
    var n: usize = 0;
    while (it.next()) |p| {
        if (n >= 4) return false;
        parts[n] = std.fmt.parseInt(u8, p, 10) catch return false;
        n += 1;
    }
    if (n != 4) return false;
    return parts[0] == 127 or parts[0] == 10 or (parts[0] == 172 and parts[1] >= 16 and parts[1] <= 31) or (parts[0] == 192 and parts[1] == 168) or (parts[0] == 169 and parts[1] == 254) or (parts[0] == 100 and parts[1] >= 64 and parts[1] <= 127);
}

/// The window clamp of `max_tokens` (spec 08 §1.7).
pub fn clamp(m: u64, projected: u64, w: u64, anchored: bool) u64 {
    if (!anchored or w < 8192) return m;
    const room = w -| projected -| 2048;
    return std.math.clamp(room, @min(4096, m), m);
}

fn tooSmall(ar: Allocator, w: u64, fixed: u64, source: []const u8) ![]const u8 {
    const ways = if (std.mem.startsWith(u8, source, "ollama")) "Use a model or server with a larger window, switch tools off, or raise OLLAMA_CONTEXT_LENGTH on the machine running Ollama." else "Use a model or server with a larger window, or switch tools off.";
    return std.fmt.allocPrint(ar, "This server is serving a {d}-token context window, but this agent's instructions and tools alone take about {d} tokens, so it needs at least ~{d}K. {s}", .{ w, fixed, (fixed + 2048 + 999) / 1000, ways });
}

fn dupeOpt(ar: Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |x| try ar.dupe(u8, x) else null;
}

fn copyBlocks(ar: Allocator, blocks: []const types.Block) ![]types.Block {
    const out = try ar.alloc(types.Block, blocks.len);
    for (blocks, 0..) |b, i| out[i] = switch (b) {
        .text => |t| .{ .text = .{ .text = try ar.dupe(u8, t.text), .signature = try dupeOpt(ar, t.signature), .origin = try dupeOpt(ar, t.origin), .phase = try dupeOpt(ar, t.phase) } },
        .thinking => |t| .{ .thinking = .{ .thinking = try ar.dupe(u8, t.thinking), .signature = try dupeOpt(ar, t.signature), .origin = try dupeOpt(ar, t.origin), .item = if (t.item) |v| try json.deepCopy(ar, v) else null } },
        .tool_use => |t| .{ .tool_use = .{ .id = try ar.dupe(u8, t.id), .name = try ar.dupe(u8, t.name), .input = try json.deepCopy(ar, t.input), .signature = try dupeOpt(ar, t.signature), .local_id = t.local_id, .origin = try dupeOpt(ar, t.origin) } },
        .tool_result => |t| .{ .tool_result = .{ .tool_use_id = try ar.dupe(u8, t.tool_use_id), .content = try ar.dupe(u8, t.content), .is_error = t.is_error } },
        .other => |v| .{ .other = try json.deepCopy(ar, v) },
    };
    return out;
}
