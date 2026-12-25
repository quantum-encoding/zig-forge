//! Runs the decoder's jobs on a std.Io implementation's threads. Kept out of the core, which
//! knows only the `Executor` interface.

const std = @import("std");
const decoder = @import("av1/decoder.zig");

pub const IoExecutor = struct {
    io: std.Io,
    workers: usize,

    /// `workers` tasks run at a time, the calling thread included.
    pub fn init(io: std.Io, workers: usize) IoExecutor {
        return .{ .io = io, .workers = @max(workers, 1) };
    }

    /// The pointer must stay valid for as long as the decoder uses the executor.
    pub fn executor(self: *IoExecutor) decoder.Executor {
        return .{ .context = self, .workers = self.workers, .runFn = run };
    }

    const Shared = struct {
        next: std.atomic.Value(usize) = .init(0),
        count: usize,
        arg: *anyopaque,
        job: decoder.Executor.Job,

        fn work(s: *Shared, worker: usize) void {
            while (true) {
                const i = s.next.fetchAdd(1, .monotonic);
                if (i >= s.count) return;
                s.job(s.arg, worker, i);
            }
        }
    };

    fn run(context: *anyopaque, count: usize, arg: *anyopaque, job: decoder.Executor.Job) void {
        const self: *IoExecutor = @ptrCast(@alignCast(context));
        var shared: Shared = .{ .count = count, .arg = arg, .job = job };
        var group: std.Io.Group = .init;
        for (1..@min(self.workers, count)) |w| group.async(self.io, Shared.work, .{ &shared, w });
        shared.work(0);
        // A cancelled wait must not leave tasks running on this stack frame.
        group.await(self.io) catch group.cancel(self.io);
    }
};
