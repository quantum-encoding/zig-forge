//! helper: up to four read-only agents at once, each a `zig-agent` process of its own with its own
//! conversation. Only what each says at its end comes back. They cost money like the caller's own
//! calls, so their cost is booked on the caller's session and its ceiling is shared out.

const std = @import("std");
const json = @import("json.zig");
const tools = @import("tools.zig");
const os = @import("agent_os");
const exec = @import("exec.zig");
const builtins = @import("builtins.zig");
const permissions = @import("permissions.zig");
const workspace = @import("workspace.zig");
const Agent = @import("agent.zig").Agent;
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const spec =
    \\{"name":"helper","description":"Hand work to helper agents and get back only what each reports. Give one to four tasks; they run at the same time. A helper starts with an empty memory: it knows the working directory and what you write in its task, nothing of this conversation, so name the files, the question and the form of the answer. Helpers can read, search and outline files and run read-only commands; they cannot change anything or start helpers. Use them for separate questions that need much reading whose details you do not need to see. For something you can find in a few calls, look yourself: each helper costs as much as doing its work.","input_schema":{"type":"object","properties":{"tasks":{"type":"array","minItems":1,"maxItems":4,"items":{"type":"string"},"description":"one complete task for each helper"}},"required":["tasks"],"additionalProperties":false}}
;

/// What a helper has in common with its caller.
pub const Setup = struct {
    /// The absolute path of `zig-agent`.
    program: []const u8,
    base_url: []const u8,
    model: []const u8,
    /// The provider's key. It goes to the helper's environment, never on its command line.
    key: ?[]const u8 = null,
    api_format: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    /// The absolute path of a file of trusted certificates.
    ca_bundle: ?[]const u8 = null,
    deny: []const permissions.Rule = &.{},
    /// Of these only the ones for `web_page` go to the helper: another may let a command write.
    allow: []const permissions.Rule = &.{},
    /// Whether `web_page` may be used without a rule. Nobody is asked while a helper runs.
    web: bool = false,
};

/// The variable a helper finds the provider's key in.
const key_variable = "ZIG_AGENT_HELPER_KEY";

const Helpers = struct {
    agent: *Agent,
    ctx: *builtins.Context,
    program: []const u8,
    /// The flags every helper gets: endpoint, model, rules.
    flags: []const []const u8,
    /// `NAME=value`.
    key: ?[]const u8,
    web: bool,
};

/// The `helper` tool of `agent`; `ar` and `ctx` live as long as it does.
pub fn tool(ar: Allocator, agent: *Agent, ctx: *builtins.Context, s: Setup) !tools.Tool {
    var flags: std.ArrayList([]const u8) = .empty;
    try flags.appendSlice(ar, &.{ "--base-url", s.base_url, "--model", s.model });
    if (s.api_format) |x| try flags.appendSlice(ar, &.{ "--api-format", x });
    if (s.effort) |x| try flags.appendSlice(ar, &.{ "--effort", x });
    if (s.ca_bundle) |x| try flags.appendSlice(ar, &.{ "--ca-bundle", x });
    for (s.deny) |r| try flags.appendSlice(ar, &.{ "--deny", r.raw });
    for (s.allow) |r| if (std.mem.eql(u8, r.tool_glob, "web_page")) try flags.appendSlice(ar, &.{ "--allow", r.raw });
    if (s.key != null) try flags.appendSlice(ar, &.{ "--api-key-env", key_variable });
    const h = try ar.create(Helpers);
    h.* = .{
        .agent = agent,
        .ctx = ctx,
        .program = s.program,
        .flags = flags.items,
        .key = if (s.key) |k| try std.fmt.allocPrint(ar, "{s}={s}", .{ key_variable, k }) else null,
        .web = s.web,
    };
    const v = try json.parse(ar, spec);
    return .{
        .name = json.getStr(v, "name").?,
        .description = json.getStr(v, "description").?,
        .schema = json.get(v, "input_schema").?,
        // Helpers only read, so nobody is asked; the cost ceiling holds for them too.
        .class = .auto,
        .ctx = h,
        .vtable = &vtable,
    };
}

/// The file `name` means: a path (a relative one starts at this process's folder), else the first
/// program of that name in `path_variable`.
pub fn findProgram(ar: Allocator, path_variable: ?[]const u8, name: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const full = workspace.absolute(ar, name) catch return null;
        return if (isProgram(ar, full)) full else null;
    }
    var it = std.mem.splitScalar(u8, path_variable orelse return null, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const full = std.fmt.allocPrint(ar, "{s}/{s}", .{ dir, name }) catch return null;
        if (isProgram(ar, full)) return full;
    }
    return null;
}

fn isProgram(ar: Allocator, path: []const u8) bool {
    const st = os.fstatat(os.AT_FDCWD, ar.dupeSentinel(u8, path, 0) catch return false, true) catch return false;
    return st.kind == .file and (st.mode & 0o111) != 0;
}

const vtable: tools.VTable = .{ .execute = execute };

const most = 4;
const task_bound = 20_000;
const report_bound = 20_000;
const time_bound_s = 900;
/// The tools a helper has, of those its caller has.
const reading = [_][]const u8{ "run_command", "read_file", "glob", "grep", "list_dir", "outline", "web_page" };

const preamble = "You are a helper agent. Another agent gave you the task below and sees nothing but your final reply, so put everything it needs there, with file paths and line numbers, and no more than that. You can read but not change anything. Say plainly what you could not find out.\n\nTask:\n";

const Child = struct {
    pid: os.pid_t,
    /// Held open while the helper should go on: it stops when this closes, also if this process dies.
    hold: os.fd_t,
    out: os.fd_t,
    err: os.fd_t,
    said: std.ArrayList(u8) = .empty,
    complained: std.ArrayList(u8) = .empty,
    timed_out: bool = false,

    fn closeAll(c: *Child) void {
        for ([_]*os.fd_t{ &c.hold, &c.out, &c.err }) |fd| {
            if (fd.* >= 0) os.close(fd.*);
            fd.* = -1;
        }
    }
};

fn start(ar: Allocator, h: *const Helpers, flags: []const []const u8, task: []const u8) !Child {
    const in = try os.pipe();
    errdefer os.close(in[1]);
    defer os.close(in[0]);
    const out = try os.pipe();
    errdefer os.close(out[0]);
    defer os.close(out[1]);
    const err = try os.pipe();
    errdefer os.close(err[0]);
    defer os.close(err[1]);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(ar, try ar.dupeSentinel(u8, h.program, 0));
    for (flags) |f| try argv.append(ar, try ar.dupeSentinel(u8, f, 0));
    try argv.append(ar, try std.fmt.allocPrintSentinel(ar, "{s}{s}", .{ preamble, task }, 0));
    try argv.append(ar, null);
    const pid = try os.spawn(.{
        .argv = @ptrCast(argv.items.ptr),
        .envp = try exec.childEnv(ar, h.ctx, h.key),
        .cwd = try ar.dupeSentinel(u8, h.ctx.w.root, 0),
        .stdin = in[0],
        .stdout = out[1],
        .stderr = err[1],
    });
    return .{ .pid = pid, .hold = in[1], .out = out[0], .err = err[0] };
}

fn execute(t: *const tools.Tool, ex: *const tools.Exec, input: Value) anyerror!tools.Output {
    const h: *const Helpers = @ptrCast(@alignCast(t.ctx.?));
    const ar = ex.arena;
    const tasks = json.getArr(input, "tasks") orelse return tools.errorOutput(ar, "helper needs tasks");
    if (tasks.len == 0 or tasks.len > most) return tools.errorOutput(ar, "helper takes one to four tasks");
    for (tasks) |x| {
        if (x != .string or std.mem.trim(u8, x.string, " \t\r\n").len == 0) return tools.errorOutput(ar, "helper: a task is empty");
        if (x.string.len > task_bound) return tools.errorOutput(ar, "helper: a task is over 20000 bytes — name files instead of copying them in");
        if (std.mem.indexOfScalar(u8, x.string, 0) != null) return tools.errorOutput(ar, "helper: a task has a zero byte in it");
    }

    var flags: std.ArrayList([]const u8) = .empty;
    try flags.appendSlice(ar, h.flags);
    try flags.appendSlice(ar, &.{ "--tools", "ro", "--db", "none", "--json", "--max-iterations", "40", "--stop-with-stdin", "--cwd", h.ctx.w.root });
    var names: std.ArrayList([]const u8) = .empty;
    for (reading) |n| if (h.agent.registry.get(n) != null) try names.append(ar, n);
    try flags.appendSlice(ar, &.{ "--only-tools", try std.mem.join(ar, ",", names.items) });
    if (h.web) try flags.appendSlice(ar, &.{ "--allow", "web_page" });
    if (h.agent.opts.max_cost_usd) |most_usd| if (most_usd > 0) {
        const spent = if (h.agent.store) |s| s.totals().cost else 0;
        const each = (most_usd - spent) / @as(f64, @floatFromInt(tasks.len));
        if (each < 0.01) return tools.errorOutput(ar, "helper: too little is left of the cost ceiling — do it yourself or finish");
        try flags.appendSlice(ar, &.{ "--max-cost", try std.fmt.allocPrint(ar, "{d:.4}", .{each}) });
    };

    var children: std.ArrayList(Child) = .empty;
    defer for (children.items) |*c| c.closeAll();
    errdefer for (children.items) |c| {
        os.killGroup(c.pid);
        _ = os.waitpid(c.pid, false) catch {};
    };
    for (tasks) |x| try children.append(ar, try start(ar, h, flags.items, x.string));
    const end = try gather(ar, h, ex.cancelled, children.items, time_bound_s);
    for (children.items) |*c| {
        c.timed_out = end == .late and (c.out >= 0 or c.err >= 0);
        os.close(c.hold);
        c.hold = -1;
    }
    // One that was stopped still says what it has spent.
    if (end != .done) _ = try gather(ar, h, null, children.items, 5);
    for (children.items) |*c| {
        if (c.out >= 0 or c.err >= 0) os.killGroup(c.pid);
        _ = os.waitpid(c.pid, false) catch {};
    }
    const cancelled = end == .cancelled;

    var body: std.ArrayList(u8) = .empty;
    var reports = std.array_list.Managed(Value).init(ar);
    var cost: f64 = 0;
    for (children.items, tasks, 1..) |*c, x, n| {
        const r = read(ar, c);
        cost += r.cost;
        if (h.agent.store) |s| if (r.priced) try s.addUsage(.{
            .model = h.agent.opts.model,
            .input_tokens = r.input -| r.cached,
            .output_tokens = r.output,
            .cache_read_tokens = r.cached,
            .cache_write_tokens = 0,
            .cost_usd = r.cost,
            .estimated = false,
            .unpriced = r.unpriced,
            .lane = "helper",
        }, h.agent.host.wallMs());
        const text = if (json.charCount(r.text) > report_bound) try std.fmt.allocPrint(ar, "{s}\n…[the rest of this report was cut]", .{json.prefixChars(r.text, report_bound)}) else r.text;
        if (n > 1) try body.appendSlice(ar, "\n\n");
        try body.print(ar, "## Helper {d}\n", .{n});
        if (r.failed) |why| try body.print(ar, "FAILED: {s}\n", .{why});
        try body.appendSlice(ar, text);
        var o = json.obj(ar);
        try json.put(&o, ar, "task", .{ .string = x.string });
        try json.put(&o, ar, "report", .{ .string = text });
        try json.put(&o, ar, "cost_usd", .{ .float = r.cost });
        if (r.failed) |why| try json.put(&o, ar, "failed", .{ .string = why });
        try reports.append(.{ .object = o });
    }
    if (cancelled) return tools.errorOutput(ar, "cancelled");
    var client = json.obj(ar);
    try json.put(&client, ar, "helpers", .{ .array = reports });
    try json.put(&client, ar, "cost_usd", .{ .float = cost });
    return .{ .for_model = body.items, .for_client = .{ .object = client } };
}

/// Read until every helper has closed its output, the time is up or the turn is cancelled.
fn gather(ar: Allocator, h: *const Helpers, cancelled: ?*const std.atomic.Value(bool), children: []Child, seconds: u64) !enum { done, late, cancelled } {
    const deadline = h.ctx.mono_ns(h.ctx.clock_ctx) + seconds * std.time.ns_per_s;
    var buf: [8192]u8 = undefined;
    while (true) {
        if (cancelled) |f| if (f.load(.acquire)) return .cancelled;
        var fds: [2 * most]os.pollfd = undefined;
        var n: usize = 0;
        for (children) |c| for ([_]os.fd_t{ c.out, c.err }) |fd| if (fd >= 0) {
            fds[n] = .{ .fd = fd, .events = os.POLL.IN, .revents = 0 };
            n += 1;
        };
        if (n == 0) return .done;
        if (h.ctx.mono_ns(h.ctx.clock_ctx) >= deadline) return .late;
        if ((os.poll(fds[0..n], 200) catch 0) == 0) continue;
        for (fds[0..n]) |p| {
            if (p.revents == 0) continue;
            const got = os.read(p.fd, &buf) catch 0;
            for (children) |*c| {
                const is_out = c.out == p.fd;
                if (!is_out and c.err != p.fd) continue;
                if (got == 0) {
                    os.close(p.fd);
                    if (is_out) c.out = -1 else c.err = -1;
                } else try (if (is_out) &c.said else &c.complained).appendSlice(ar, buf[0..got]);
                break;
            }
        }
    }
}

const Report = struct {
    text: []const u8 = "",
    failed: ?[]const u8 = null,
    priced: bool = false,
    unpriced: bool = false,
    cost: f64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    cached: u64 = 0,
};

fn read(ar: Allocator, c: *const Child) Report {
    var r: Report = .{};
    const v = json.parse(ar, c.said.items) catch {
        const last = std.mem.trim(u8, json.lossy(ar, c.complained.items) catch "", " \t\r\n");
        r.failed = if (c.timed_out) "it was stopped after 15 minutes" else if (last.len > 0) json.prefixChars(last, 600) else "it ended without a report";
        return r;
    };
    r.text = json.getStr(v, "text") orelse "";
    if (json.get(v, "usage")) |u| {
        r.priced = true;
        r.unpriced = json.getBool(u, "cost_unpriced") orelse false;
        r.input = json.getU64(u, "input") orelse 0;
        r.output = json.getU64(u, "output") orelse 0;
        r.cached = json.getU64(u, "cache_read") orelse 0;
        if (json.get(u, "cost_usd")) |x| r.cost = switch (x) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => 0,
        };
    }
    if (!(json.getBool(v, "ok") orelse false)) {
        r.failed = json.getStr(v, "error") orelse "its run ended with an error";
        if (json.getArr(v, "errors")) |list| if (list.len > 0 and list[0] == .string) {
            r.failed = list[0].string;
        };
    } else if (c.timed_out) {
        r.failed = "it was stopped after 15 minutes";
    } else if (std.mem.trim(u8, r.text, " \t\r\n").len == 0) r.failed = "it ended without a report";
    return r;
}

test "a helper's result: report and cost, a failed run, no result at all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var c: Child = .{ .pid = 0, .hold = -1, .out = -1, .err = -1 };
    try c.said.appendSlice(ar, "{\"ok\":true,\"text\":\"found\",\"usage\":{\"input\":10,\"output\":2,\"cache_read\":4,\"cost_usd\":0.5,\"cost_unpriced\":false},\"errors\":[]}");
    const good = read(ar, &c);
    try std.testing.expectEqualStrings("found", good.text);
    try std.testing.expectEqual(0.5, good.cost);
    try std.testing.expectEqual(4, good.cached);
    try std.testing.expectEqual(null, good.failed);
    c.said.clearRetainingCapacity();
    try c.said.appendSlice(ar, "{\"ok\":false,\"text\":\"\",\"usage\":{\"cost_usd\":1},\"errors\":[\"api error 401\"]}");
    const bad = read(ar, &c);
    try std.testing.expectEqualStrings("api error 401", bad.failed.?);
    try std.testing.expectEqual(1, bad.cost);
    c.said.clearRetainingCapacity();
    try c.complained.appendSlice(ar, "no prompt\n");
    try std.testing.expectEqualStrings("no prompt", read(ar, &c).failed.?);
}
