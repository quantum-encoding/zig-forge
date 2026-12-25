//! What /proc says, taken apart. A program chooses its own name, so nothing in one may be taken
//! for a field. What is missing or no number is null, never nought.

const std = @import("std");

pub const State = enum { running, sleeping, waiting, stopped, zombie, other };

pub const Stat = struct {
    pid: u32,
    /// As it is, at most 15 bytes of anything. In the text given.
    name: []const u8,
    state: State,
    parent: u32,
    /// User and system time, in ticks.
    ticks: u64,
    threads: u32,
    /// Ticks from boot to its start. With `pid`, what tells one process from another that got its
    /// number later.
    started: u64,
    virtual_bytes: u64,
    resident_pages: u64,
};

/// /proc/PID/stat (proc_pid_stat(5)).
pub fn stat(text: []const u8) ?Stat {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    // The last one: a name may have parentheses of its own, and no field after it has.
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (close < open) return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    const state = it.next() orelse return null;
    // Fields 4 to 24.
    var f: [21][]const u8 = undefined;
    for (&f) |*x| x.* = it.next() orelse return null;
    return .{
        .pid = number(u32, std.mem.trim(u8, text[0..open], " ")) orelse return null,
        .name = text[open + 1 .. close],
        .state = switch (state[0]) {
            'R' => .running,
            'S', 'I' => .sleeping,
            'D' => .waiting,
            'T', 't' => .stopped,
            'Z', 'X' => .zombie,
            else => .other,
        },
        .parent = number(u32, f[0]) orelse return null,
        .ticks = (number(u64, f[10]) orelse return null) +| (number(u64, f[11]) orelse return null),
        .threads = number(u32, f[16]) orelse return null,
        .started = number(u64, f[18]) orelse return null,
        .virtual_bytes = number(u64, f[19]) orelse return null,
        .resident_pages = number(u64, f[20]) orelse return null,
    };
}

/// The real user in /proc/PID/status.
pub fn user(text: []const u8) ?u32 {
    // "Name:" is the first line, and a name with a line break has it escaped.
    var it = std.mem.tokenizeAny(u8, field(text, "Uid") orelse return null, " \t");
    return number(u32, it.next() orelse return null);
}

pub const Cpu = struct {
    busy: u64 = 0,
    all: u64 = 0,
};

/// The first line of /proc/stat: all processors together, since boot. Null too if this system does
/// not count: all noughts.
pub fn cpu(text: []const u8) ?Cpu {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    if (!std.mem.eql(u8, it.next() orelse return null, "cpu")) return null;
    var c: Cpu = .{};
    // user nice system idle iowait irq softirq steal; what guests used is in user and nice already.
    for (0..8) |i| {
        const v = number(u64, it.next() orelse if (i < 4) return null else break) orelse return null;
        c.all +|= v;
        if (i != 3 and i != 4) c.busy +|= v;
    }
    return if (c.all == 0) null else c;
}

pub fn cpus(text: []const u8) u32 {
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| n += @intFromBool(l.len > 3 and std.mem.startsWith(u8, l, "cpu") and std.ascii.isDigit(l[3]));
    return @max(1, n);
}

pub const Memory = struct { total: u64, free: u64 };

/// Bytes, from /proc/meminfo. `free` is what programs could have without swapping.
pub fn memory(text: []const u8) ?Memory {
    const total = kilobytes(text, "MemTotal") orelse return null;
    const free = kilobytes(text, "MemAvailable") orelse kilobytes(text, "MemFree") orelse return null;
    return .{ .total = total, .free = @min(free, total) };
}

/// Seconds since boot, from /proc/uptime.
pub fn uptime(text: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, text, " .\n");
    return number(u64, it.next() orelse return null);
}

fn field(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, name) and l.len > name.len and l[name.len] == ':') return l[name.len + 1 ..];
    }
    return null;
}

fn kilobytes(text: []const u8, name: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, field(text, name) orelse return null, " \t");
    const n = number(u64, it.next() orelse return null) orelse return null;
    if (!std.mem.eql(u8, it.next() orelse return null, "kB")) return null;
    return n *| 1024;
}

/// Digits and nothing else.
fn number(comptime T: type, s: []const u8) ?T {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}
