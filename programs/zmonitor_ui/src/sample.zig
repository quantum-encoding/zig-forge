//! The system at one moment, and what two of them say of the time between.

const std = @import("std");
const proc = @import("proc.zig");

pub const Process = struct {
    pid: u32,
    started: u64,
    /// Any bytes: the program chose it.
    name: []const u8,
    state: proc.State = .sleeping,
    uid: u32,
    /// The user's name, or their number.
    owner: []const u8,
    threads: u32 = 1,
    ticks: u64 = 0,
    resident: u64 = 0,
    virtual: u64 = 0,
    /// Tenths of a percent of one processor since the sample before; null: not known.
    share: ?u32 = null,

    pub fn same(a: Process, b: Process) bool {
        return a.pid == b.pid and a.started == b.started;
    }
};

pub const Sample = struct {
    /// Holds the processes and their names.
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Process) = .empty,
    cpu: ?proc.Cpu = null,
    cpus: u32 = 1,
    memory: ?proc.Memory = null,
    /// Of the disk the system is on.
    disk: ?proc.Memory = null,
    uptime: ?u64 = null,
    /// Tenths of a percent of all processors since the sample before.
    busy: ?u32 = null,

    pub fn add(s: *Sample, p: Process) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var x = p;
        x.name = try a.dupe(u8, p.name);
        x.owner = try a.dupe(u8, p.owner);
        try s.list.append(a, x);
    }

    /// Work out the shares since `before`.
    pub fn since(s: *Sample, before: *const Sample) void {
        const now = s.cpu orelse return;
        const then = before.cpu orelse return;
        // A counter that went back is another system's, or broken.
        if (now.all <= then.all or now.busy < then.busy) return;
        const all = now.all - then.all;
        s.busy = tenths(now.busy - then.busy, all, 1);
        for (s.list.items) |*p| {
            // One that began since has done all it did since.
            const was: u64 = for (before.list.items) |b| {
                if (p.same(b)) break b.ticks;
            } else 0;
            if (p.ticks < was) continue;
            p.share = tenths(p.ticks - was, all, @max(1, s.cpus));
        }
    }
};

fn tenths(part: u64, all: u64, times: u32) u32 {
    const v = @as(u128, part) * 1000 * times / all;
    // The two are read one after the other: a little more than all is all.
    return @intCast(@min(v, 1000 * @as(u128, times)));
}

/// The last minutes, oldest first.
pub const History = struct {
    values: [size]?u32 = @splat(null),

    pub const size = 60;

    pub fn push(h: *History, v: ?u32) void {
        std.mem.copyForwards(?u32, h.values[0 .. size - 1], h.values[1..]);
        h.values[size - 1] = v;
    }
};
