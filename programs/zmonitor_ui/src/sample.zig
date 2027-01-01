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

/// One processor. What is null is not counted.
pub const Core = struct {
    cpu: ?proc.Cpu = null,
    /// Nanoseconds since boot in which it waited for the kernel's lock.
    lock_wait: ?u64 = null,
    kilohertz: ?u64 = null,
    celsius: ?u64 = null,
    /// How many programs wait for it.
    queue: ?u64 = null,
};

/// How a disk is, by its own word. What is null it does not say.
pub const Health = struct {
    name: []const u8,
    celsius: ?u64 = null,
    /// Of a hundred: how much of the writing that it was made for is done. It may be more.
    worn: ?u64 = null,
    /// What it could not read or write, since it was made.
    errors: ?u64 = null,
};

/// Processors, disks and network cards that are looked at.
pub const most_cpus = 256;
pub const most_devices = 16;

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
    /// When, in nanoseconds of a clock that only goes on.
    at: ?u64 = null,
    cores: []Core = &.{},
    /// When the counts of /proc/vitals were taken, by the same clock.
    vitals_at: ?u64 = null,
    /// How many programs wait for a processor now, if there is one queue for all.
    queue: ?u64 = null,
    /// Degrees Celsius.
    chipset: ?u64 = null,
    /// What the processor takes, in whole watts.
    watts: ?u64 = null,
    healths: []Health = &.{},
    cache: ?u64 = null,
    disks: ?[]proc.Disk = null,
    cards: ?[]proc.Card = null,
    /// Tenths of a percent of all processors since the sample before.
    busy: ?u32 = null,

    pub fn add(s: *Sample, p: Process) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var x = p;
        x.name = try a.dupe(u8, p.name);
        x.owner = try a.dupe(u8, p.owner);
        try s.list.append(a, x);
    }

    fn coreAt(s: *Sample, n: usize) error{OutOfMemory}!?*Core {
        if (n >= most_cpus) return null;
        if (n >= s.cores.len) {
            const more = try s.arena.allocator().alloc(Core, n + 1);
            @memcpy(more[0..s.cores.len], s.cores);
            @memset(more[s.cores.len..], .{});
            s.cores = more;
        }
        return &s.cores[n];
    }

    /// /proc/stat.
    pub fn addStat(s: *Sample, text: []const u8) error{OutOfMemory}!void {
        s.cpu = proc.cpu(text);
        s.cpus = proc.cpus(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            const n, const c = proc.core(l) orelse continue;
            (try s.coreAt(n) orelse continue).cpu = c;
        }
    }

    /// /proc/vitals. A name that is not known here is passed over.
    pub fn addVitals(s: *Sample, text: []const u8) error{OutOfMemory}!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "at_ns ")) s.vitals_at = std.fmt.parseInt(u64, l[6..], 10) catch null;
            if (std.mem.startsWith(u8, l, "queue ")) s.queue = std.fmt.parseInt(u64, l[6..], 10) catch null;
            if (std.mem.startsWith(u8, l, "chipset.celsius ")) s.chipset = std.fmt.parseInt(u64, l[16..], 10) catch null;
            if (std.mem.startsWith(u8, l, "package.watts ")) s.watts = std.fmt.parseInt(u64, l[14..], 10) catch null;
            if (std.mem.startsWith(u8, l, "disk.")) try s.addHealth(l[5..]);
            const n, const name, const v = proc.vital(l) orelse continue;
            const c = try s.coreAt(n) orelse continue;
            const to = if (std.mem.eql(u8, name, "lock_wait_ns")) &c.lock_wait else if (std.mem.eql(u8, name, "khz")) &c.kilohertz else if (std.mem.eql(u8, name, "celsius")) &c.celsius else if (std.mem.eql(u8, name, "queue")) &c.queue else continue;
            to.* = v;
        }
    }

    /// "sda.celsius 41".
    fn addHealth(s: *Sample, line: []const u8) error{OutOfMemory}!void {
        const blank = std.mem.indexOfScalar(u8, line, ' ') orelse return;
        const dot = std.mem.lastIndexOfScalar(u8, line[0..blank], '.') orelse return;
        const v = std.fmt.parseInt(u64, line[blank + 1 ..], 10) catch return;
        const name = line[0..dot];
        const h = for (s.healths) |*h| {
            if (std.mem.eql(u8, h.name, name)) break h;
        } else new: {
            if (s.healths.len == most_devices) return;
            const a = s.arena.allocator();
            const more = try a.alloc(Health, s.healths.len + 1);
            @memcpy(more[0..s.healths.len], s.healths);
            more[s.healths.len] = .{ .name = try a.dupe(u8, name) };
            s.healths = more;
            break :new &more[more.len - 1];
        };
        const what = line[dot + 1 .. blank];
        if (std.mem.eql(u8, what, "celsius")) h.celsius = v;
        if (std.mem.eql(u8, what, "worn")) h.worn = v;
        if (std.mem.eql(u8, what, "errors")) h.errors = v;
    }
    pub fn health(s: *const Sample, disk: []const u8) ?Health {
        for (s.healths) |h| if (std.mem.eql(u8, h.name, disk)) return h;
        return null;
    }

    /// /proc/diskstats: whole disks, and none that never did anything.
    pub fn addDisks(s: *Sample, text: []const u8) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var list: std.ArrayList(proc.Disk) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        lines: while (lines.next()) |l| {
            var d = proc.disk(l) orelse continue;
            if (d.reads == 0 and d.writes == 0 or list.items.len == most_devices) continue;
            for (list.items) |x| if (proc.partOf(d.name, x.name)) continue :lines;
            d.name = try a.dupe(u8, d.name);
            try list.append(a, d);
        }
        s.disks = list.items;
    }

    /// /proc/net/dev, but for the one that a system has to talk to itself.
    pub fn addCards(s: *Sample, text: []const u8) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var list: std.ArrayList(proc.Card) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            var c = proc.card(l) orelse continue;
            if (std.mem.eql(u8, c.name, "lo") or list.items.len == most_devices) continue;
            c.name = try a.dupe(u8, c.name);
            try list.append(a, c);
        }
        s.cards = list.items;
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
