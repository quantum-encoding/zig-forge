//! The zig_agent adapter against a stand-in for the runtime's C ABI: the same exported
//! symbols, answering from recorded event lines. `agent_send` / `agent_confirm` block on
//! the adapter's worker thread like the real ones; `agent_steer` and `agent_cancel` arrive
//! from the test's thread. What is checked is the adapter: worker threads, the queue,
//! the wake pipe, the JSON it sends, take-back, and the frontend running on top of it.

const std = @import("std");
const platform = @import("../platform/platform.zig");
const FfiAgent = @import("ffi_adapter.zig").FfiAgent;
const App = @import("app.zig").App;
const store_mod = @import("store.zig");
const scenarios = @import("scenarios");

const Callback = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void;

/// What the stub plays: one entry per blocking call, lines separated by '\n'. A line
/// `<hold>` blocks until cancel; `<steer>` emits a `steered` per queued steer;
/// `<linger>` returns from the call only after a while.
var script: []const []const u8 = &.{};
var next_call: usize = 0;
var last_json: [512]u8 = undefined;
var last_json_len: usize = 0;

const Stub = struct {
    cb: Callback,
    user: ?*anyopaque,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    steer_lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    steers: [8][128]u8 = undefined,
    steer_len: [8]usize = undefined,
    n_steers: usize = 0,

    fn lock(self: *Stub) void {
        while (self.steer_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn unlock(self: *Stub) void {
        self.steer_lock.store(0, .release);
    }

    fn emit(self: *Stub, line: []const u8) void {
        var buf: [4096]u8 = undefined;
        @memcpy(buf[0..line.len], line);
        buf[line.len] = 0;
        self.cb(self.user, @ptrCast(&buf));
    }

    fn play(self: *Stub) c_int {
        if (next_call >= script.len) return 1;
        const entry = script[next_call];
        next_call += 1;
        var it = std.mem.splitScalar(u8, entry, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.eql(u8, line, "<hold>")) {
                while (!self.cancelled.load(.acquire)) platform.sleepMs(1);
                self.emit("{\"type\":\"error\",\"message\":\"Cancelled.\"}");
                self.emit("{\"type\":\"done\",\"reason\":\"error\"}");
                return 4;
            }
            if (std.mem.eql(u8, line, "<linger>")) {
                platform.sleepMs(200);
                continue;
            }
            if (std.mem.eql(u8, line, "<steer>")) {
                self.lock();
                const n = self.n_steers;
                self.n_steers = 0;
                var copies: [8][128]u8 = self.steers;
                const lens = self.steer_len;
                self.unlock();
                for (0..n) |i| {
                    const l = std.json.Stringify.valueAlloc(std.heap.page_allocator, .{ .type = "steered", .content = copies[i][0..lens[i]] }, .{}) catch continue;
                    defer std.heap.page_allocator.free(l);
                    self.emit(l);
                }
                _ = &copies;
                continue;
            }
            self.emit(line);
        }
        return 0;
    }
};

var stub_storage: Stub = undefined;

export fn agent_create(config_json: [*:0]const u8, cb: Callback, user_data: ?*anyopaque) ?*anyopaque {
    _ = config_json;
    stub_storage = .{ .cb = cb, .user = user_data };
    return &stub_storage;
}

fn remember(json: [*:0]const u8) void {
    const s = std.mem.span(json);
    last_json_len = @min(s.len, last_json.len);
    @memcpy(last_json[0..last_json_len], s[0..last_json_len]);
}

export fn agent_send(h: *anyopaque, json: [*:0]const u8) c_int {
    remember(json);
    const s: *Stub = @ptrCast(@alignCast(h));
    s.cancelled.store(false, .release);
    return s.play();
}

export fn agent_confirm(h: *anyopaque, json: [*:0]const u8) c_int {
    remember(json);
    const s: *Stub = @ptrCast(@alignCast(h));
    return s.play();
}

export fn agent_steer(h: *anyopaque, text: [*:0]const u8) void {
    const s: *Stub = @ptrCast(@alignCast(h));
    const t = std.mem.span(text);
    s.lock();
    defer s.unlock();
    if (s.n_steers == s.steers.len or t.len > 128) return;
    @memcpy(s.steers[s.n_steers][0..t.len], t);
    s.steer_len[s.n_steers] = t.len;
    s.n_steers += 1;
}

export fn agent_cancel(h: *anyopaque) void {
    const s: *Stub = @ptrCast(@alignCast(h));
    s.cancelled.store(true, .release);
}

export fn agent_take_pending_steer(h: *anyopaque) ?[*:0]u8 {
    const s: *Stub = @ptrCast(@alignCast(h));
    s.lock();
    defer s.unlock();
    if (s.n_steers == 0) return null;
    var list: [8][]const u8 = undefined;
    for (0..s.n_steers) |i| list[i] = s.steers[i][0..s.steer_len[i]];
    const json = std.json.Stringify.valueAlloc(std.heap.page_allocator, list[0..s.n_steers], .{}) catch return null;
    defer std.heap.page_allocator.free(json);
    s.n_steers = 0;
    const z = std.heap.page_allocator.dupeSentinel(u8, json, 0) catch return null;
    return z.ptr;
}

export fn agent_last_error() ?[*:0]u8 {
    return null;
}

export fn agent_free_string(s: [*:0]u8) void {
    const len = std.mem.len(s);
    std.heap.page_allocator.free(s[0 .. len + 1]);
}

export fn agent_destroy(h: *anyopaque) void {
    _ = h;
}

/// Run the frontend until it is idle (real threads, real pipe), at most `ms`.
fn runUntilIdle(app: *App, agent: *FfiAgent, ms: u32) !void {
    const h = agent.agentHost();
    var waited: u32 = 0;
    while (waited < ms) : (waited += 5) {
        var fds = [1]platform.PollFd{.{ .fd = h.wakeFd().?, .events = platform.POLLIN, .revents = 0 }};
        _ = try platform.poll(&fds, 5);
        _ = h.pump(0);
        app.pumpAgent();
        if (app.phase == .idle and !agent.busy.load(.acquire)) return;
    }
    return error.Timeout;
}

test "adapter: a recorded turn through worker thread, queue and wake pipe" {
    const thinking = scenarios.get("thinking/events.jsonl");
    script = &.{thinking};
    next_call = 0;
    var store = store_mod.MemoryStore.init(std.testing.allocator);
    defer store.deinit();
    const agent = try FfiAgent.create(std.testing.allocator, "{\"default_model\":\"conf-model\",\"context_window\":100000}");
    defer agent.destroy();
    var app = App.init(std.testing.allocator, agent.agentHost(), store.store());
    defer app.deinit();
    try std.testing.expectEqual(@as(?u64, 100000), app.context_window);
    try app.composer.insert("What is 2+2?");
    app.handleEvent(.{ .key = .{ .key = .{ .special = .enter }, .modifiers = .{} } });
    try runUntilIdle(&app, agent, 2000);
    try std.testing.expectEqualStrings("{\"message\":\"What is 2+2?\"}", last_json[0..last_json_len]);
    try std.testing.expectEqual(@as(u64, 25), app.usage.?.call.?.output_tokens);
    const last = app.transcript.entries.items[app.transcript.entries.items.len - 1];
    try std.testing.expectEqualStrings("4", last.text.items);
}

test "adapter: the next call waits for one that has sent its done but not returned" {
    const turn = "{\"type\":\"session\",\"id\":\"s-1\",\"model\":\"m\"}\n{\"type\":\"text\",\"content\":\"Hi\"}\n{\"type\":\"done\",\"reason\":\"end_turn\"}\n<linger>";
    script = &.{ turn, turn };
    next_call = 0;
    const agent = try FfiAgent.create(std.testing.allocator, "{}");
    defer agent.destroy();
    const h = agent.agentHost();
    try h.startTurn(null, "one");
    while (!agent.saw_done.load(.acquire)) platform.sleepMs(1);
    try std.testing.expect(agent.busy.load(.acquire));
    try h.startTurn("s-1", "two");
    try std.testing.expectEqualStrings("{\"message\":\"two\",\"session_id\":\"s-1\"}", blk: {
        while (!agent.saw_done.load(.acquire)) platform.sleepMs(1);
        break :blk last_json[0..last_json_len];
    });
}

test "adapter: steer folds in, cancel from another thread ends the held stream" {
    script = &.{
        "{\"type\":\"session\",\"id\":\"s-1\",\"model\":\"conf-model\"}\n{\"type\":\"text\",\"content\":\"Once upon\"}\n<hold>",
        "{\"type\":\"session\",\"id\":\"s-1\",\"model\":\"conf-model\"}\n<steer>\n{\"type\":\"text\",\"content\":\"Short.\"}\n{\"type\":\"done\",\"reason\":\"end_turn\"}",
    };
    next_call = 0;
    var store = store_mod.MemoryStore.init(std.testing.allocator);
    defer store.deinit();
    const agent = try FfiAgent.create(std.testing.allocator, "{}");
    defer agent.destroy();
    var app = App.init(std.testing.allocator, agent.agentHost(), store.store());
    defer app.deinit();
    const enter = @import("../input/input.zig").Event{ .key = .{ .key = .{ .special = .enter }, .modifiers = .{} } };
    try app.composer.insert("Write a long story.");
    app.handleEvent(enter);
    // Wait for the stream to hold, then steer (queued in the runtime) and cancel.
    var waited: u32 = 0;
    while (app.transcript.entries.items.len < 2 and waited < 2000) : (waited += 5) {
        platform.sleepMs(5);
        app.pumpAgent();
    }
    try app.composer.insert("Make it short.");
    app.handleEvent(enter);
    app.handleEvent(.{ .key = .{ .key = .{ .special = .escape }, .modifiers = .{} } });
    try runUntilIdle(&app, agent, 2000);
    // Cancel left the steer unread: it came back to the composer (take-back).
    try std.testing.expectEqualStrings("Make it short.", app.composer.text.items);
    try std.testing.expectEqualStrings("s-1", app.session_id.?);
    // The next message resumes the session.
    app.handleEvent(enter);
    try runUntilIdle(&app, agent, 2000);
    try std.testing.expectEqualStrings("{\"message\":\"Make it short.\",\"session_id\":\"s-1\"}", last_json[0..last_json_len]);
}
