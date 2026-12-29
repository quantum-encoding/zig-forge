//! Reads the system: /proc, and what of it a program can ask the kernel for directly. Nothing here
//! needs a C library. What cannot be read is left out.

const std = @import("std");
const builtin = @import("builtin");
const tui = @import("zig_tui");
const data = @import("zmonitor_data");
const linux = std.os.linux;
const platform = tui.platform;
const proc = data.proc;
const Sample = data.sample.Sample;

const here = builtin.os.tag == .linux;
/// No file that is read is longer: one that is, is left out.
const most = 1 << 20;

pub fn readFile(a: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return platform.readFile(a, path, most) catch null;
}

/// `accounts`: the text of /etc/passwd. `scratch` is emptied after each file.
pub fn look(out: *Sample, scratch: *std.heap.ArenaAllocator, accounts: []const u8) error{OutOfMemory}!void {
    const a = scratch.allocator();
    out.at = platform.monotonicMs() * std.time.ns_per_ms;
    if (readFile(a, "/proc/stat")) |t| try out.addStat(t);
    if (readFile(a, "/proc/vitals")) |t| try out.addVitals(t);
    if (readFile(a, "/proc/diskstats")) |t| try out.addDisks(t);
    if (readFile(a, "/proc/net/dev")) |t| try out.addCards(t);
    if (readFile(a, "/proc/meminfo")) |t| {
        out.memory = proc.memory(t);
        out.cache = proc.cache(t);
    }
    if (readFile(a, "/proc/uptime")) |t| out.uptime = proc.uptime(t);
    _ = scratch.reset(.retain_capacity);
    if (here) {
        out.disk = space();
        try processes(out, scratch, accounts);
    }
}

/// Of the disk the system is on.
fn space() ?proc.Memory {
    // struct statfs on 64-bit machines: type, block size, blocks, free, free to all, ...
    var fs: [16]u64 = @splat(0);
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&fs))) != .SUCCESS) return null;
    return .{ .total = fs[1] *| fs[2], .free = fs[1] *| @min(fs[4], fs[2]) };
}

fn processes(out: *Sample, scratch: *std.heap.ArenaAllocator, accounts: []const u8) error{OutOfMemory}!void {
    const dir = linux.openat(linux.AT.FDCWD, "/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir) != .SUCCESS) return;
    defer _ = linux.close(@intCast(dir));
    var names: [8 * 1024]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(dir), &names, names.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        var at: usize = 0;
        while (at + 19 < n) {
            const len = std.mem.readInt(u16, names[at + 16 ..][0..2], .little);
            if (len < 20 or at + len > n) return;
            const name = std.mem.sliceTo(names[at + 19 .. at + len], 0);
            at += len;
            try add(out, scratch, accounts, std.fmt.parseInt(u32, name, 10) catch continue);
            _ = scratch.reset(.retain_capacity);
        }
    }
}

fn add(out: *Sample, scratch: *std.heap.ArenaAllocator, accounts: []const u8, pid: u32) error{OutOfMemory}!void {
    const a = scratch.allocator();
    // One that ends as it is looked at is left out.
    var path: [40]u8 = undefined;
    const s = proc.stat(readFile(a, std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return) orelse return) orelse return;
    const uid = proc.user(readFile(a, std.fmt.bufPrint(&path, "/proc/{d}/status", .{pid}) catch return) orelse return) orelse return;
    var number: [12]u8 = undefined;
    try out.add(.{
        .pid = s.pid,
        .started = s.started,
        .name = s.name,
        .state = s.state,
        .uid = uid,
        .owner = owner(accounts, uid) orelse std.fmt.bufPrint(&number, "{d}", .{uid}) catch "",
        .threads = s.threads,
        .ticks = s.ticks,
        .resident = s.resident_pages *| std.heap.pageSize(),
        .virtual = s.virtual_bytes,
    });
}

fn owner(accounts: []const u8, uid: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, accounts, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ':');
        const name = f.first();
        _ = f.next() orelse continue;
        if ((std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue) == uid) return name;
    }
    return if (uid == 65534) "nobody" else null;
}

/// This program's own number, to say what it costs.
pub fn self() ?u32 {
    return if (here) @intCast(linux.getpid()) else null;
}

/// Seconds since 1970, or null if the clock does not say.
pub fn clock() ?u64 {
    if (here) {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS or ts.sec < 0) return null;
        return @intCast(ts.sec);
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0 or ts.sec < 0) return null;
    return @intCast(ts.sec);
}

test "users by name, by number, and the one who is nobody" {
    const accounts = "root:x:0:0:root:/root:/bin/sh\nbroken\ntester:x:1001:1001::/home:/bin/sh\n";
    try std.testing.expectEqualStrings("tester", owner(accounts, 1001).?);
    try std.testing.expectEqualStrings("nobody", owner(accounts, 65534).?);
    try std.testing.expect(owner(accounts, 7) == null);
}

test "a plausible time" {
    try std.testing.expect(clock().? > 1577836800);
}
