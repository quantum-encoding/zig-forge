//! A suspended function activation: generators, async functions, async generators and module
//! bodies. While suspended it owns a copy of its frame and stack slice.
const std = @import("std");
const heap = @import("heap.zig");
const v = @import("value.zig");
const Object = @import("object.zig").Object;
const Frame = @import("vm.zig").Frame;
const Value = v.Value;

pub const Mode = enum { next, throw, @"return" };

pub const Coroutine = struct {
    pub const Kind = enum { generator, async_fn, async_generator, module };
    pub const State = enum { start, suspended, running, awaiting_return, done };
    pub const Request = struct { mode: Mode, value: Value, promise: *Object };

    kind: Kind,
    state: State = .start,
    /// Why the last run stopped.
    signal: enum { none, yield, await, done } = .none,
    /// The yielded value is already an iterator result (`yield*`).
    raw: bool = false,
    frame: Frame,
    stack: []Value = &.{},
    /// Offset of the instruction that suspended.
    suspend_pc: u32 = 0,
    /// async functions and modules: settled when the body completes.
    promise: ?*Object = null,
    /// Module bodies: the module to notify.
    owner: ?*@import("module.zig").Module = null,
    /// async generators: suspended at a yield, not an await.
    yielded: bool = false,
    /// async generators: calls waiting their turn.
    queue: std.ArrayList(Request) = .empty,
    /// The oldest request still waiting; those before it are settled.
    queue_head: usize = 0,

    pub fn waiting(c: *const Coroutine) []Request {
        return c.queue.items[c.queue_head..];
    }

    pub fn popRequest(c: *Coroutine) Request {
        const r = c.queue.items[c.queue_head];
        c.queue_head += 1;
        const left = c.waiting();
        // Moving the rest down once half is settled keeps each pop constant on average.
        if (left.len <= c.queue_head) {
            std.mem.copyForwards(Request, c.queue.items[0..left.len], left);
            c.queue.shrinkRetainingCapacity(left.len);
            c.queue_head = 0;
        }
        return r;
    }

    pub fn trace(c: *Coroutine, h: *heap.Heap) void {
        if (c.state != .running and c.state != .done) c.frame.trace(h);
        for (c.stack) |x| h.visitValue(x);
        if (c.promise) |p| h.visit(&p.cell);
        if (c.owner) |m| h.visit(&m.cell);
        for (c.waiting()) |r| {
            h.visitValue(r.value);
            h.visit(&r.promise.cell);
        }
    }

    pub fn deinit(c: *Coroutine, gpa: std.mem.Allocator) void {
        gpa.free(c.stack);
        c.queue.deinit(gpa);
    }
};
