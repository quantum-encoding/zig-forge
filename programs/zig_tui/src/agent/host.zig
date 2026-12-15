//! The AgentHost seam: the one interface between the terminal frontend and an agent
//! runtime, in the zig_agent spec's terms (`12-host-interface.md`, `03-loop.md`,
//! `07-permissions.md`).
//!
//! Events flow out of the runtime as the spec's wire lines (`01-events.md`); everything the
//! frontend asks for flows in through these calls. Two implementations:
//! `ScriptedAgent` (recorded event sequences, controllable timing; the test suite runs on
//! it) and the zig_agent C ABI adapter (`ffi_adapter.zig`, behind `-Dzig-agent-lib`).

const std = @import("std");
const platform = @import("../platform/platform.zig");

/// Permission tier the operator picked. `auto` is the spec's `yolo`: every staged call
/// runs without a card. The TUI cycles ro -> rw -> auto.
pub const Tier = enum {
    ro,
    rw,
    auto,

    pub fn wire(self: Tier) []const u8 {
        return switch (self) {
            .ro => "ro",
            .rw => "rw",
            .auto => "yolo",
        };
    }

    pub fn label(self: Tier) []const u8 {
        return @tagName(self);
    }

    pub fn next(self: Tier) Tier {
        return switch (self) {
            .ro => .rw,
            .rw => .auto,
            .auto => .ro,
        };
    }
};

/// The operator's answer to a staged card (`07` §1.6).
pub const Decision = union(enum) {
    allow,
    /// Reason shown to the model; null is the spec's `User rejected this action.`
    deny: ?[]const u8,
};

/// What the tier matrix (`07` §1.8, park on: a person is at the keyboard) says to do with a
/// staged card under a tier.
pub const Verdict = union(enum) {
    /// Answer it `confirm` without asking.
    confirm,
    /// Answer it `reject` with this reason without asking.
    reject: []const u8,
    /// Ask the operator; the text says why.
    ask: []const u8,
};

/// A staged card as the matrix needs it.
pub const Staged = struct {
    id: []const u8,
    tool: []const u8,
    /// The call's input, compact JSON.
    input_json: []const u8,
    description: []const u8,
};

pub const SessionInfo = struct {
    id: []const u8,
    model: []const u8 = "",
    /// The session's first operator message, as a title.
    title: []const u8 = "",
};

pub const Error = error{
    /// A turn is running (the spec's `session is busy: another turn is running`).
    Busy,
    /// No turn or no such card.
    NotFound,
    /// The runtime does not offer this call (interject is left out of zig_agent v1).
    Unsupported,
    Failed,
    OutOfMemory,
};

pub const AgentHost = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Send an operator message: on `session`, or a new session when null.
        start_turn: *const fn (*anyopaque, session: ?[]const u8, prompt: []const u8) Error!void,
        /// Answer a staged card, or hand back a client tool (`allow` with no result).
        confirm: *const fn (*anyopaque, session: []const u8, action_id: []const u8, decision: Decision) Error!void,
        /// The tier the runtime's staging fast path reads from now on (`07` §1.10).
        set_tier: *const fn (*anyopaque, tier: Tier) void,
        /// The tier matrix for one card.
        decide: *const fn (*anyopaque, staged: Staged, tier: Tier) Verdict,
        /// Queue operator text; it folds in at the top of the next iteration (`03` §1.6).
        steer: *const fn (*anyopaque, text: []const u8) Error!void,
        /// Cut the running model call and fold the text in now (`03` §1.6 interject).
        interject: *const fn (*anyopaque, text: []const u8) Error!void,
        /// Stop the running turn: `error Cancelled.` then `done error` (`03` §1.13).
        cancel: *const fn (*anyopaque) void,
        /// Take back steer text that never folded in, in typed order.
        take_pending_steer: *const fn (*anyopaque, allocator: std.mem.Allocator) Error![][]u8,
        /// Sessions the runtime can resume (the `session_log` list, `12` §1.8).
        list_sessions: *const fn (*anyopaque, allocator: std.mem.Allocator) Error![]SessionInfo,
        /// The next event line, or null when none is ready. Valid until the next call.
        next_event: *const fn (*anyopaque) ?[]const u8,
        /// A descriptor that becomes readable when events are ready, for hosts that deliver
        /// from another thread; null when `pump` drives delivery.
        wake_fd: *const fn (*anyopaque) ?platform.Fd,
        /// Let time pass (host monotonic ms). Returns ms until it next wants a call, or null.
        pump: *const fn (*anyopaque, now_ms: u64) ?u64,
        /// The context window the run is configured with, when the host knows it.
        context_window: *const fn (*anyopaque) ?u64,
    };

    pub fn startTurn(self: AgentHost, session: ?[]const u8, prompt: []const u8) Error!void {
        return self.vtable.start_turn(self.ptr, session, prompt);
    }
    pub fn confirm(self: AgentHost, session: []const u8, action_id: []const u8, decision: Decision) Error!void {
        return self.vtable.confirm(self.ptr, session, action_id, decision);
    }
    pub fn setTier(self: AgentHost, tier: Tier) void {
        self.vtable.set_tier(self.ptr, tier);
    }
    pub fn decide(self: AgentHost, staged: Staged, tier: Tier) Verdict {
        return self.vtable.decide(self.ptr, staged, tier);
    }
    pub fn steer(self: AgentHost, text: []const u8) Error!void {
        return self.vtable.steer(self.ptr, text);
    }
    pub fn interject(self: AgentHost, text: []const u8) Error!void {
        return self.vtable.interject(self.ptr, text);
    }
    pub fn cancel(self: AgentHost) void {
        self.vtable.cancel(self.ptr);
    }
    pub fn takePendingSteer(self: AgentHost, allocator: std.mem.Allocator) Error![][]u8 {
        return self.vtable.take_pending_steer(self.ptr, allocator);
    }
    pub fn listSessions(self: AgentHost, allocator: std.mem.Allocator) Error![]SessionInfo {
        return self.vtable.list_sessions(self.ptr, allocator);
    }
    pub fn nextEvent(self: AgentHost) ?[]const u8 {
        return self.vtable.next_event(self.ptr);
    }
    pub fn wakeFd(self: AgentHost) ?platform.Fd {
        return self.vtable.wake_fd(self.ptr);
    }
    pub fn pump(self: AgentHost, now_ms: u64) ?u64 {
        return self.vtable.pump(self.ptr, now_ms);
    }
    pub fn contextWindow(self: AgentHost) ?u64 {
        return self.vtable.context_window(self.ptr);
    }
};
