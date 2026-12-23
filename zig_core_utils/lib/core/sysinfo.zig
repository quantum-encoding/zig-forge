//! Memory, processor and load figures from /proc, for free and sys.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Figures of /proc/meminfo in kB; 0 for any that the kernel does not give.
pub const Memory = struct {
    total: u64 = 0,
    free: u64 = 0,
    available: u64 = 0,
    buffers: u64 = 0,
    /// The page cache with the kernel's reclaimable caches.
    cache: u64 = 0,
    shared: u64 = 0,
    swap_total: u64 = 0,
    swap_free: u64 = 0,
    low_total: u64 = 0,
    low_free: u64 = 0,
    high_total: u64 = 0,
    high_free: u64 = 0,
    commit_limit: u64 = 0,
    committed: u64 = 0,

    pub fn read() sys.Error!Memory {
        return parse(try core.input.readFile("/proc/meminfo"));
    }

    pub fn parse(text: []const u8) Memory {
        var m: Memory = .{};
        var cached: u64 = 0;
        var reclaimable: u64 = 0;
        var has_available = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            var f = std.mem.tokenizeAny(u8, l[colon + 1 ..], " \t");
            const v = std.fmt.parseInt(u64, f.next() orelse continue, 10) catch continue;
            const k = l[0..colon];
            const fields = .{
                .{ "MemTotal", &m.total },     .{ "MemFree", &m.free },             .{ "MemAvailable", &m.available },
                .{ "Buffers", &m.buffers },    .{ "Cached", &cached },              .{ "SReclaimable", &reclaimable },
                .{ "Shmem", &m.shared },       .{ "SwapTotal", &m.swap_total },     .{ "SwapFree", &m.swap_free },
                .{ "LowTotal", &m.low_total }, .{ "LowFree", &m.low_free },         .{ "HighTotal", &m.high_total },
                .{ "HighFree", &m.high_free }, .{ "CommitLimit", &m.commit_limit }, .{ "Committed_AS", &m.committed },
            };
            inline for (fields) |x| if (std.mem.eql(u8, k, x[0])) {
                x[1].* = v;
            };
            if (std.mem.eql(u8, k, "MemAvailable")) has_available = true;
        }
        m.cache = cached +| reclaimable;
        // Before Linux 3.14 the kernel gave no estimate.
        if (!has_available) m.available = m.free;
        // Without high memory all of it is low.
        if (m.low_total == 0) {
            m.low_total = m.total;
            m.low_free = m.free;
        }
        return m;
    }

    /// What is not available. In a container the kernel's estimate may exceed the
    /// total; then what is not free.
    pub fn used(m: *const Memory) u64 {
        return m.total -| if (m.available > m.total) m.free else m.available;
    }
};

pub const Load = struct {
    /// Over 1, 5 and 15 minutes, as the kernel prints them.
    average: [3][]const u8 = .{ "0.00", "0.00", "0.00" },
    running: u32 = 0,
    total: u32 = 0,

    pub fn read() sys.Error!Load {
        return parse(try core.input.readFile("/proc/loadavg"));
    }

    pub fn parse(text: []const u8) Load {
        var l: Load = .{};
        var it = std.mem.tokenizeAny(u8, text, " \n");
        for (&l.average) |*a| a.* = it.next() orelse return l;
        const p = it.next() orelse return l;
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse return l;
        l.running = std.fmt.parseInt(u32, p[0..slash], 10) catch 0;
        l.total = std.fmt.parseInt(u32, p[slash + 1 ..], 10) catch 0;
        return l;
    }
};

pub const Cpu = struct {
    model: []const u8 = "Unknown",
    vendor: []const u8 = "Unknown",
    mhz: f64 = 0,
    cache_kb: u64 = 0,
    /// Processor packages, at least 1.
    packages: u32 = 1,
    processors: u32 = 0,

    pub fn read() sys.Error!Cpu {
        return parse(try core.input.readFile("/proc/cpuinfo"));
    }

    pub fn parse(text: []const u8) Cpu {
        var c: Cpu = .{};
        var seen: [4]u64 = @splat(0);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const k = std.mem.trim(u8, l[0..colon], " \t");
            const v = std.mem.trim(u8, l[colon + 1 ..], " \t");
            const first = c.processors <= 1;
            if (std.mem.eql(u8, k, "processor")) c.processors += 1;
            if (std.mem.eql(u8, k, "physical id")) {
                const n = std.fmt.parseInt(u8, v, 10) catch continue;
                seen[n / 64] |= @as(u64, 1) << @intCast(n % 64);
            }
            if (!first) continue;
            if (std.mem.eql(u8, k, "model name")) c.model = v;
            if (std.mem.eql(u8, k, "vendor_id")) c.vendor = v;
            if (std.mem.eql(u8, k, "cpu MHz")) c.mhz = std.fmt.parseFloat(f64, v) catch 0;
            if (std.mem.eql(u8, k, "cache size")) {
                c.cache_kb = std.fmt.parseInt(u64, v[0 .. std.mem.indexOfScalar(u8, v, ' ') orelse v.len], 10) catch 0;
            }
        }
        var n: u32 = 0;
        for (seen) |w| n += @popCount(w);
        c.packages = @max(n, 1);
        return c;
    }
};

test "meminfo of proc(5)'s form" {
    // A Debian 13 machine; procps 4.0.4 free printed used 728924, buff/cache
    // 8585896 and available 11525624 kB for such figures.
    const m = Memory.parse("MemTotal:       12254548 kB\nMemFree:         3265764 kB\nMemAvailable:   11525624 kB\n" ++
        "Buffers:          140324 kB\nCached:          7889976 kB\nSwapCached:            0 kB\nShmem:               560 kB\n" ++
        "SReclaimable:     555596 kB\nCommitLimit:     6127272 kB\nCommitted_AS:     245944 kB\n");
    try std.testing.expectEqual(728924, m.used());
    try std.testing.expectEqual(8585896, m.buffers + m.cache);
    try std.testing.expectEqual(0, m.swap_total);
    try std.testing.expectEqual(12254548, m.low_total);
    // An estimate beyond the total, as in some containers.
    const c: Memory = .{ .total = 1000, .free = 300, .available = 5000 };
    try std.testing.expectEqual(700, c.used());
    try std.testing.expectEqual(0, Memory.parse("").used());
}

test "loadavg and cpuinfo" {
    const l = Load.parse("0.20 0.18 0.12 1/80 11206\n");
    try std.testing.expectEqualStrings("0.18", l.average[1]);
    try std.testing.expectEqual(1, l.running);
    try std.testing.expectEqual(80, l.total);
    try std.testing.expectEqual(0, Load.parse("").total);
    const c = Cpu.parse("processor\t: 0\nvendor_id\t: GenuineIntel\nmodel name\t: X @ 2.30GHz\ncpu MHz\t\t: 2304.000\ncache size\t: 24576 KB\n" ++
        "physical id\t: 0\n\nprocessor\t: 1\nphysical id\t: 1\n");
    try std.testing.expectEqualStrings("X @ 2.30GHz", c.model);
    try std.testing.expectEqual(24576, c.cache_kb);
    try std.testing.expectEqual(2, c.packages);
    try std.testing.expectEqual(2, c.processors);
}
