//! Processes and system figures from /proc, for ps, pgrep, pkill, free and uptime.
//! Files used: /proc/[pid]/{stat,status,cmdline,comm,wchan}, /proc/{uptime,stat,meminfo}.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Clock ticks per second in /proc; fixed by the kernel's user interface.
pub const hz = 100;

/// The fields of /proc/[pid]/stat, numbered as in proc_pid_stat(5).
pub const Stat = struct {
    pid: i32 = 0,
    comm: []const u8 = "",
    state: u8 = '?',
    ppid: i32 = 0,
    pgrp: i32 = 0,
    session: i32 = 0,
    tty: i32 = 0,
    tpgid: i32 = -1,
    flags: u32 = 0,
    minflt: u64 = 0,
    majflt: u64 = 0,
    utime: u64 = 0,
    stime: u64 = 0,
    prio: i32 = 0,
    nice: i32 = 0,
    threads: i32 = 0,
    start: u64 = 0,
    vsize: u64 = 0,
    rss: i64 = 0,
    start_code: u64 = 0,
    end_code: u64 = 0,
    cpu: i32 = 0,
    rt_prio: u32 = 0,
    policy: u32 = 0,

    /// Null when the text is cut short. The name may itself hold spaces and
    /// parentheses, so it ends at the last ")".
    pub fn parse(t: []const u8) ?Stat {
        const open = std.mem.indexOfScalar(u8, t, '(') orelse return null;
        const close = std.mem.lastIndexOfScalar(u8, t, ')') orelse return null;
        if (close < open or open == 0) return null;
        var s: Stat = .{ .comm = t[open + 1 .. close] };
        s.pid = std.fmt.parseInt(i32, std.mem.trim(u8, t[0..open], " "), 10) catch return null;
        var it = std.mem.tokenizeAny(u8, t[close + 1 ..], " \n");
        const st = it.next() orelse return null;
        s.state = st[0];
        var n: usize = 4;
        while (it.next()) |f| : (n += 1) {
            switch (n) {
                4 => s.ppid = num(i32, f),
                5 => s.pgrp = num(i32, f),
                6 => s.session = num(i32, f),
                7 => s.tty = num(i32, f),
                8 => s.tpgid = num(i32, f),
                9 => s.flags = num(u32, f),
                10 => s.minflt = num(u64, f),
                12 => s.majflt = num(u64, f),
                14 => s.utime = num(u64, f),
                15 => s.stime = num(u64, f),
                18 => s.prio = num(i32, f),
                19 => s.nice = num(i32, f),
                20 => s.threads = num(i32, f),
                22 => s.start = num(u64, f),
                23 => s.vsize = num(u64, f),
                24 => s.rss = num(i64, f),
                26 => s.start_code = num(u64, f),
                27 => s.end_code = num(u64, f),
                39 => s.cpu = num(i32, f),
                40 => s.rt_prio = num(u32, f),
                41 => s.policy = num(u32, f),
                else => {},
            }
        }
        return if (n > 24) s else null;
    }
};

fn num(comptime T: type, s: []const u8) T {
    return std.fmt.parseInt(T, s, 10) catch 0;
}

pub const Process = struct {
    pid: i32,
    stat: Stat,
    ruid: u32 = 0,
    euid: u32 = 0,
    rgid: u32 = 0,
    egid: u32 = 0,
    /// Locked memory in kB.
    locked: u64 = 0,
    /// Resident memory in kB. The count in `stat` lags behind this one.
    rss: u64 = 0,

    /// The arguments joined by spaces, or null for a kernel thread or zombie.
    pub fn cmdline(p: *const Process) ?[]const u8 {
        var b: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&b, "/proc/{d}/cmdline", .{p.pid}) catch return null;
        const t = core.input.readFile(path) catch return null;
        var n = t.len;
        while (n > 0 and t[n - 1] == 0) n -= 1;
        if (n == 0) return null;
        for (t[0..n]) |*c| if (c.* == 0) {
            c.* = ' ';
        };
        return t[0..n];
    }

    /// Kernel function the process sleeps in; "-" when running or not told.
    pub fn wchan(p: *const Process) []const u8 {
        var b: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&b, "/proc/{d}/wchan", .{p.pid}) catch return "-";
        const t = core.input.readFile(path) catch return "-";
        return if (t.len == 0 or std.mem.eql(u8, t, "0")) "-" else t;
    }
};

/// One process, or null when it is gone.
pub fn read(pid: i32) ?Process {
    var pb: [64]u8 = undefined;
    var b: [4096]u8 = undefined;
    const t = core.input.readInto(sys.cwd, std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch return null, &b) catch return null;
    var p: Process = .{ .pid = pid, .stat = Stat.parse(t) orelse return null };
    p.stat.comm = core.dupe(p.stat.comm);
    const s = core.input.readInto(sys.cwd, std.fmt.bufPrint(&pb, "/proc/{d}/status", .{pid}) catch return null, &b) catch return null;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        var f = std.mem.tokenizeAny(u8, l, " \t");
        const k = f.next() orelse continue;
        if (std.mem.eql(u8, k, "Uid:")) {
            p.ruid = num(u32, f.next() orelse "");
            p.euid = num(u32, f.next() orelse "");
        } else if (std.mem.eql(u8, k, "Gid:")) {
            p.rgid = num(u32, f.next() orelse "");
            p.egid = num(u32, f.next() orelse "");
        } else if (std.mem.eql(u8, k, "VmLck:")) {
            p.locked = num(u64, f.next() orelse "");
        } else if (std.mem.eql(u8, k, "VmRSS:")) p.rss = num(u64, f.next() orelse "");
    }
    return p;
}

/// Every process, by ascending pid. A system without /proc is an error.
pub fn all() sys.Error![]Process {
    var d = try sys.Dir.open(sys.cwd, "/proc", .follow);
    defer d.deinit();
    var r: std.ArrayListUnmanaged(Process) = .empty;
    while (try d.nextChild()) |e| {
        const pid = std.fmt.parseInt(i32, e.name, 10) catch continue;
        if (read(pid)) |p| r.append(core.arena, p) catch core.oom();
    }
    std.mem.sort(Process, r.items, {}, struct {
        fn less(_: void, a: Process, b: Process) bool {
            return a.pid < b.pid;
        }
    }.less);
    return r.items;
}

/// Seconds since boot, in hundredths.
pub fn uptime() ?u64 {
    var b: [128]u8 = undefined;
    const t = core.input.readInto(sys.cwd, "/proc/uptime", &b) catch return null;
    const w = t[0 .. std.mem.indexOfAny(u8, t, " \n") orelse t.len];
    const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
    const whole = std.fmt.parseInt(u64, w[0..dot], 10) catch return null;
    const frac = if (w.len >= dot + 3) std.fmt.parseInt(u64, w[dot + 1 ..][0..2], 10) catch 0 else 0;
    return whole * 100 + frac;
}

/// When the system booted, in seconds since 1970.
pub fn bootTime() ?i64 {
    const t = core.input.readFile("/proc/stat") catch return null;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "btime ")) return std.fmt.parseInt(i64, l[6..], 10) catch null;
    return null;
}

/// A figure from /proc/meminfo in kB, such as "MemTotal".
pub fn meminfo(key: []const u8) ?u64 {
    const t = core.input.readFile("/proc/meminfo") catch return null;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (l.len <= key.len or l[key.len] != ':' or !std.mem.startsWith(u8, l, key)) continue;
        var f = std.mem.tokenizeScalar(u8, l[key.len + 1 ..], ' ');
        return std.fmt.parseInt(u64, f.next() orelse return null, 10) catch null;
    }
    return null;
}

/// "pts/3", "tty1", "ttyS0", or "?" for a process without a terminal.
pub fn ttyName(b: []u8, dev: i32) []const u8 {
    if (dev == 0) return "?";
    const d: u32 = @bitCast(dev);
    const major = d >> 8 & 0xfff;
    const minor = (d & 0xff) | (d >> 12 & 0xfff00);
    return (switch (major) {
        4 => if (minor < 64) std.fmt.bufPrint(b, "tty{d}", .{minor}) else std.fmt.bufPrint(b, "ttyS{d}", .{minor - 64}),
        5 => if (minor == 1) std.fmt.bufPrint(b, "console", .{}) else std.fmt.bufPrint(b, "tty", .{}),
        136...143 => std.fmt.bufPrint(b, "pts/{d}", .{(major - 136) * 256 + minor}),
        204 => if (minor >= 64) std.fmt.bufPrint(b, "ttyAMA{d}", .{minor - 64}) else std.fmt.bufPrint(b, "ttyLP{d}", .{minor}),
        229 => std.fmt.bufPrint(b, "hvc{d}", .{minor}),
        else => std.fmt.bufPrint(b, "{d},{d}", .{ major, minor }),
    }) catch "?";
}

test "stat lines" {
    // Field order from proc_pid_stat(5).
    const s = Stat.parse("812 (a) b (c) S 1 812 812 34816 900 4194560 1000 0 5 0 120 30 0 0 20 0 3 0 5000 22020096 1500 18446744073709551615 1 2 3 0 0 0 0 0 0 0 0 0 17 2 0 0\n").?;
    try std.testing.expectEqual(812, s.pid);
    try std.testing.expectEqualStrings("a) b (c", s.comm);
    try std.testing.expectEqual('S', s.state);
    try std.testing.expectEqual(1, s.ppid);
    try std.testing.expectEqual(34816, s.tty);
    try std.testing.expectEqual(900, s.tpgid);
    try std.testing.expectEqual(5, s.majflt);
    try std.testing.expectEqual(120, s.utime);
    try std.testing.expectEqual(3, s.threads);
    try std.testing.expectEqual(5000, s.start);
    try std.testing.expectEqual(1500, s.rss);
    try std.testing.expectEqual(2, s.cpu);
    for ([_][]const u8{ "", "1", "1 (x", "1 (x)", "1 (x) ", "1 (x) S 1 2", ") (", "(x) S 1" }) |t| try std.testing.expect(Stat.parse(t) == null);
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("pts/0", ttyName(&b, 34816));
    try std.testing.expectEqualStrings("tty1", ttyName(&b, 1025));
}
