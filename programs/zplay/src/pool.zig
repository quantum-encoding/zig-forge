//! Threads that share a loop: `run` calls a function once for each index and returns when all
//! are done. The calling thread works too, so a pool of 1 starts no thread.

const std = @import("std");
const builtin = @import("builtin");

pub const Pool = struct {
    threads: []std.Thread,
    gpa: std.mem.Allocator,
    mutex: std.c.pthread_mutex_t = .{},
    work: std.c.pthread_cond_t = .{},
    idle: std.c.pthread_cond_t = .{},
    job: Job = undefined,
    /// Counts jobs, so a worker that finished one does not start it again.
    generation: u64 = 0,
    busy: usize = 0,
    stopping: bool = false,

    const Job = struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, usize) void,
        count: usize,
        next: std.atomic.Value(usize),

        fn drain(j: *Job) void {
            while (true) {
                const i = j.next.fetchAdd(1, .monotonic);
                if (i >= j.count) return;
                j.call(j.ctx, i);
            }
        }
    };

    /// `total` threads work on each loop, the caller's among them. The pool must not move.
    pub fn init(p: *Pool, gpa: std.mem.Allocator, total: usize) !void {
        p.* = .{ .threads = try gpa.alloc(std.Thread, @max(total, 1) - 1), .gpa = gpa };
        var started: usize = 0;
        errdefer p.stop(started);
        while (started < p.threads.len) : (started += 1) p.threads[started] = try std.Thread.spawn(.{}, worker, .{p});
    }

    pub fn deinit(p: *Pool) void {
        p.stop(p.threads.len);
    }

    fn stop(p: *Pool, started: usize) void {
        _ = std.c.pthread_mutex_lock(&p.mutex);
        p.stopping = true;
        _ = std.c.pthread_cond_broadcast(&p.work);
        _ = std.c.pthread_mutex_unlock(&p.mutex);
        for (p.threads[0..started]) |t| t.join();
        p.gpa.free(p.threads);
    }

    pub fn size(p: *const Pool) usize {
        return p.threads.len + 1;
    }

    /// Call `f(ctx, i)` for every i below `count`, in any order, on any of the threads.
    pub fn run(p: *Pool, count: usize, ctx: anytype, comptime f: fn (@TypeOf(ctx), usize) void) void {
        const Ctx = @TypeOf(ctx);
        const thunk = struct {
            fn call(o: *anyopaque, i: usize) void {
                f(@as(*const Ctx, @ptrCast(@alignCast(o))).*, i);
            }
        };
        var held = ctx;
        _ = std.c.pthread_mutex_lock(&p.mutex);
        p.job = .{ .ctx = @ptrCast(&held), .call = thunk.call, .count = count, .next = .init(0) };
        p.generation += 1;
        p.busy = p.threads.len;
        _ = std.c.pthread_cond_broadcast(&p.work);
        _ = std.c.pthread_mutex_unlock(&p.mutex);
        p.job.drain();
        _ = std.c.pthread_mutex_lock(&p.mutex);
        while (p.busy != 0) _ = std.c.pthread_cond_wait(&p.idle, &p.mutex);
        _ = std.c.pthread_mutex_unlock(&p.mutex);
    }

    fn worker(p: *Pool) void {
        // Frames are what the user is waiting for: prefer the performance cores.
        if (builtin.os.tag == .macos) _ = std.c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0);
        var seen: u64 = 0;
        _ = std.c.pthread_mutex_lock(&p.mutex);
        while (true) {
            while (p.generation == seen and !p.stopping) _ = std.c.pthread_cond_wait(&p.work, &p.mutex);
            if (p.stopping) break;
            seen = p.generation;
            _ = std.c.pthread_mutex_unlock(&p.mutex);
            p.job.drain();
            _ = std.c.pthread_mutex_lock(&p.mutex);
            p.busy -= 1;
            if (p.busy == 0) _ = std.c.pthread_cond_signal(&p.idle);
        }
        _ = std.c.pthread_mutex_unlock(&p.mutex);
    }
};

test "every index runs once, over many jobs" {
    var p: Pool = undefined;
    try p.init(std.testing.allocator, 3);
    defer p.deinit();
    var hits: [257]std.atomic.Value(u32) = undefined;
    for (&hits) |*h| h.* = .init(0);
    const add = struct {
        fn f(h: *[257]std.atomic.Value(u32), i: usize) void {
            _ = h[i].fetchAdd(1, .monotonic);
        }
    }.f;
    for (0..200) |_| p.run(hits.len, &hits, add);
    p.run(0, &hits, add);
    for (&hits) |*h| try std.testing.expectEqual(@as(u32, 200), h.load(.monotonic));
}
