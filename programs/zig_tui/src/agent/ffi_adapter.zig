//! The zig_agent adapter: an AgentHost over the runtime's C ABI (`include/zig_agent.h`, the
//! calls `programs/zig_agent/conformance/harness/ffi_driver.c` makes). The test suite links
//! an in-tree stub instead of the runtime.
//!
//! `agent_send` and `agent_confirm` block until the turn's `done`, so each runs on a worker
//! thread. The runtime's event callback copies each event line into a queue and writes one
//! byte to a pipe; the frontend's poll loop watches that pipe (`wake_fd`) and drains the
//! queue on its own thread. `agent_steer` and `agent_cancel` are called straight from the
//! frontend's thread, which the runtime allows (`03` §1.6, §1.13).
//!
//! The FFI engine has no tier (`07` §1.10): the host answers every card itself, so
//! `decide` is the matrix in `policy.zig` and `set_tier` only changes what it reads.
//! Interject is left out of the runtime's v1, so `interject` is `error.Unsupported`.

const std = @import("std");
const host = @import("host.zig");
const policy = @import("policy.zig");
const platform = @import("../platform/platform.zig");

const Callback = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void;

extern fn agent_create(config_json: [*:0]const u8, cb: Callback, user_data: ?*anyopaque) ?*anyopaque;
extern fn agent_send(h: *anyopaque, json: [*:0]const u8) c_int;
extern fn agent_confirm(h: *anyopaque, json: [*:0]const u8) c_int;
extern fn agent_steer(h: *anyopaque, text: [*:0]const u8) void;
extern fn agent_cancel(h: *anyopaque) void;
extern fn agent_take_pending_steer(h: *anyopaque) ?[*:0]u8;
extern fn agent_last_error() ?[*:0]u8;
extern fn agent_free_string(s: [*:0]u8) void;
extern fn agent_destroy(h: *anyopaque) void;

/// A lock for the event queue: the runtime's thread pushes, the UI thread pops, both
/// briefly. (No std mutex is common to Zig 0.16 and 0.17 without an Io instance.)
const SpinLock = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn lock(self: *SpinLock) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinLock) void {
        self.state.store(0, .release);
    }
};

pub const FfiAgent = struct {
    gpa: std.mem.Allocator,
    handle: *anyopaque,
    lock: SpinLock = .{},
    queue: std.ArrayListUnmanaged([]u8) = .empty,
    head: usize = 0,
    handed: ?[]u8 = null,
    wake: [2]platform.Fd,
    worker: ?std.Thread = null,
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The running call delivered its `done`.
    saw_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    tier: host.Tier = .rw,
    window: ?u64 = null,
    arena: std.heap.ArenaAllocator,

    pub fn create(gpa: std.mem.Allocator, config_json: []const u8) !*FfiAgent {
        const self = try gpa.create(FfiAgent);
        errdefer gpa.destroy(self);
        const wake = try platform.pipe();
        self.* = .{
            .gpa = gpa,
            .handle = undefined,
            .wake = wake,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        const z = try gpa.dupeSentinel(u8, config_json, 0);
        defer gpa.free(z);
        self.handle = agent_create(z, onEvent, self) orelse {
            platform.close(wake[0]);
            platform.close(wake[1]);
            return error.AgentCreateFailed;
        };
        self.window = contextWindowOf(self.arena.allocator(), config_json);
        return self;
    }

    /// Why `create` failed, in the runtime's words.
    pub fn lastError(buf: []u8) ?[]const u8 {
        const e = agent_last_error() orelse return null;
        defer agent_free_string(e);
        const s = std.mem.span(e);
        const n = @min(s.len, buf.len);
        @memcpy(buf[0..n], s[0..n]);
        return buf[0..n];
    }

    pub fn destroy(self: *FfiAgent) void {
        if (self.busy.load(.acquire)) agent_cancel(self.handle);
        if (self.worker) |w| w.join();
        agent_destroy(self.handle);
        for (self.queue.items[self.head..]) |l| self.gpa.free(l);
        self.queue.deinit(self.gpa);
        if (self.handed) |h| self.gpa.free(h);
        platform.close(self.wake[0]);
        platform.close(self.wake[1]);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    pub fn agentHost(self: *FfiAgent) host.AgentHost {
        return .{ .ptr = self, .vtable = &vtable };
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

    fn cast(p: *anyopaque) *FfiAgent {
        return @ptrCast(@alignCast(p));
    }

    fn onEvent(user: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
        const self: *FfiAgent = @ptrCast(@alignCast(user orelse return));
        const line = std.mem.span(json);
        // A sink never blocks the loop and never fails it (01 §1): on OOM the event drops.
        const copy = self.gpa.dupe(u8, line) catch return;
        if (std.mem.startsWith(u8, line, "{\"type\":\"done\"")) self.saw_done.store(true, .release);
        self.lock.lock();
        self.queue.append(self.gpa, copy) catch {
            self.lock.unlock();
            self.gpa.free(copy);
            return;
        };
        self.lock.unlock();
        platform.writeAll(self.wake[1], "e") catch {};
    }

    fn push(self: *FfiAgent, line: []const u8) void {
        const copy = self.gpa.dupe(u8, line) catch return;
        self.lock.lock();
        self.queue.append(self.gpa, copy) catch self.gpa.free(copy);
        self.lock.unlock();
        platform.writeAll(self.wake[1], "e") catch {};
    }

    const Call = enum { send, confirm };

    fn work(self: *FfiAgent, call: Call, json: [:0]u8) void {
        defer self.gpa.free(json);
        const rc = switch (call) {
            .send => agent_send(self.handle, json),
            .confirm => agent_confirm(self.handle, json),
        };
        if (rc != 0 and !self.saw_done.load(.acquire)) {
            // Refused before the loop ran (no events): keep the frontend's turn state whole
            // with the terminal pair a host failure gets (01 §1).
            var msg: []const u8 = "the runtime refused the call";
            const err = agent_last_error();
            if (err) |e| msg = std.mem.span(e);
            const line = std.json.Stringify.valueAlloc(self.gpa, .{ .type = "error", .message = msg }, .{}) catch null;
            if (err) |e| agent_free_string(e);
            if (line) |l| {
                self.push(l);
                self.gpa.free(l);
            }
            self.push("{\"type\":\"done\",\"reason\":\"error\"}");
        }
        self.busy.store(false, .release);
    }

    fn spawn(self: *FfiAgent, call: Call, json: []const u8) host.Error!void {
        // After its `done` a call only has to return; the join below waits for that.
        if (self.busy.load(.acquire) and !self.saw_done.load(.acquire)) return error.Busy;
        if (self.worker) |w| w.join();
        self.worker = null;
        const z = self.gpa.dupeSentinel(u8, json, 0) catch return error.OutOfMemory;
        self.saw_done.store(false, .release);
        self.busy.store(true, .release);
        self.worker = std.Thread.spawn(.{}, work, .{ self, call, z }) catch {
            self.busy.store(false, .release);
            self.gpa.free(z);
            return error.Failed;
        };
    }

    fn startTurn(p: *anyopaque, session: ?[]const u8, prompt: []const u8) host.Error!void {
        const self = cast(p);
        const json = if (session) |s|
            std.json.Stringify.valueAlloc(self.gpa, .{ .message = prompt, .session_id = s }, .{})
        else
            std.json.Stringify.valueAlloc(self.gpa, .{ .message = prompt }, .{});
        const j = json catch return error.OutOfMemory;
        defer self.gpa.free(j);
        return self.spawn(.send, j);
    }

    fn confirm(p: *anyopaque, session: []const u8, action_id: []const u8, decision: host.Decision) host.Error!void {
        const self = cast(p);
        const j = switch (decision) {
            .allow => std.json.Stringify.valueAlloc(self.gpa, .{
                .session_id = session,
                .action_id = action_id,
                .decision = .{ .type = "confirm" },
            }, .{}),
            .deny => |reason| if (reason) |r| std.json.Stringify.valueAlloc(self.gpa, .{
                .session_id = session,
                .action_id = action_id,
                .decision = .{ .type = "reject", .reason = r },
            }, .{}) else std.json.Stringify.valueAlloc(self.gpa, .{
                .session_id = session,
                .action_id = action_id,
                .decision = .{ .type = "reject" },
            }, .{}),
        } catch return error.OutOfMemory;
        defer self.gpa.free(j);
        return self.spawn(.confirm, j);
    }

    fn setTier(p: *anyopaque, tier: host.Tier) void {
        cast(p).tier = tier;
    }

    fn decide(p: *anyopaque, staged: host.Staged, tier: host.Tier) host.Verdict {
        return policy.matrix(cast(p).arena.allocator(), staged, tier);
    }

    fn steer(p: *anyopaque, text: []const u8) host.Error!void {
        const self = cast(p);
        const z = self.gpa.dupeSentinel(u8, text, 0) catch return error.OutOfMemory;
        defer self.gpa.free(z);
        agent_steer(self.handle, z);
    }

    fn interject(_: *anyopaque, _: []const u8) host.Error!void {
        return error.Unsupported;
    }

    fn cancel(p: *anyopaque) void {
        agent_cancel(cast(p).handle);
    }

    /// `agent_take_pending_steer` returns a JSON array of strings (or null for none).
    fn takePendingSteer(p: *anyopaque, allocator: std.mem.Allocator) host.Error![][]u8 {
        const self = cast(p);
        const raw = agent_take_pending_steer(self.handle) orelse return allocator.alloc([]u8, 0) catch error.OutOfMemory;
        defer agent_free_string(raw);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), std.mem.span(raw), .{}) catch return error.Failed;
        if (v != .array) return error.Failed;
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        for (v.array.items) |item| {
            if (item != .string) continue;
            out.append(allocator, allocator.dupe(u8, item.string) catch return error.OutOfMemory) catch return error.OutOfMemory;
        }
        return out.toOwnedSlice(allocator) catch error.OutOfMemory;
    }

    fn listSessions(_: *anyopaque, allocator: std.mem.Allocator) host.Error![]host.SessionInfo {
        return allocator.alloc(host.SessionInfo, 0) catch error.OutOfMemory;
    }

    fn nextEvent(p: *anyopaque) ?[]const u8 {
        const self = cast(p);
        if (self.handed) |h| self.gpa.free(h);
        self.handed = null;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.head >= self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
            return null;
        }
        const line = self.queue.items[self.head];
        self.head += 1;
        self.handed = line;
        return line;
    }

    fn wakeFd(p: *anyopaque) ?platform.Fd {
        return cast(p).wake[0];
    }

    /// Empty the wake pipe (poll said it is readable, or it is empty and poll says so).
    fn pump(p: *anyopaque, _: u64) ?u64 {
        const self = cast(p);
        var fds = [1]platform.PollFd{.{ .fd = self.wake[0], .events = platform.POLLIN, .revents = 0 }};
        while ((platform.poll(&fds, 0) catch 0) > 0 and fds[0].revents & platform.POLLIN != 0) {
            var buf: [256]u8 = undefined;
            const n = platform.read(self.wake[0], &buf) catch break;
            if (n < buf.len) break;
        }
        return null;
    }

    fn contextWindow(p: *anyopaque) ?u64 {
        return cast(p).window;
    }

    fn contextWindowOf(arena: std.mem.Allocator, config_json: []const u8) ?u64 {
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, config_json, .{}) catch return null;
        if (v != .object) return null;
        const w = v.object.get("context_window") orelse return null;
        return if (w == .integer and w.integer > 0) @intCast(w.integer) else null;
    }
};
