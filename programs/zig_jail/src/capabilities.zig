//! Capabilities: all are given up but for those that the profile keeps.

const std = @import("std");
const linux = std.os.linux;
const check = @import("sys.zig").check;

/// In the order of linux/capability.h: the place is the number.
const names = [_][]const u8{
    "CAP_CHOWN",            "CAP_DAC_OVERRIDE",  "CAP_DAC_READ_SEARCH",    "CAP_FOWNER",
    "CAP_FSETID",           "CAP_KILL",          "CAP_SETGID",             "CAP_SETUID",
    "CAP_SETPCAP",          "CAP_LINUX_IMMUTABLE", "CAP_NET_BIND_SERVICE", "CAP_NET_BROADCAST",
    "CAP_NET_ADMIN",        "CAP_NET_RAW",       "CAP_IPC_LOCK",           "CAP_IPC_OWNER",
    "CAP_SYS_MODULE",       "CAP_SYS_RAWIO",     "CAP_SYS_CHROOT",         "CAP_SYS_PTRACE",
    "CAP_SYS_PACCT",        "CAP_SYS_ADMIN",     "CAP_SYS_BOOT",           "CAP_SYS_NICE",
    "CAP_SYS_RESOURCE",     "CAP_SYS_TIME",      "CAP_SYS_TTY_CONFIG",     "CAP_MKNOD",
    "CAP_LEASE",            "CAP_AUDIT_WRITE",   "CAP_AUDIT_CONTROL",      "CAP_SETFCAP",
    "CAP_MAC_OVERRIDE",     "CAP_MAC_ADMIN",     "CAP_SYSLOG",             "CAP_WAKE_ALARM",
    "CAP_BLOCK_SUSPEND",    "CAP_AUDIT_READ",    "CAP_PERFMON",            "CAP_BPF",
    "CAP_CHECKPOINT_RESTORE",
};

pub fn number(name: []const u8) ?u6 {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    return null;
}

pub fn mask(keep: []const []const u8) u64 {
    var m: u64 = 0;
    for (keep) |n| m |= @as(u64, 1) << (number(n) orelse continue);
    return m;
}

const PR_CAPBSET_READ = 23;
const PR_CAPBSET_DROP = 24;
const PR_CAP_AMBIENT = 47;
const PR_CAP_AMBIENT_RAISE = 2;
const PR_CAP_AMBIENT_CLEAR_ALL = 4;

const Header = extern struct { version: u32 = 0x20080522, pid: i32 = 0 };
const Set = extern struct { effective: u32, permitted: u32, inheritable: u32 };

/// Leaves the caller, and whatever it runs, with `keep` at most.
pub fn reduce(keep: u64) !void {
    // The kernel may know capabilities that `names` doesn't.
    var i: usize = 0;
    while (@as(isize, @bitCast(linux.prctl(PR_CAPBSET_READ, i, 0, 0, 0))) >= 0) : (i += 1) {
        const kept = i < 64 and keep >> @intCast(i) & 1 == 1;
        if (!kept) _ = try check(linux.prctl(PR_CAPBSET_DROP, i, 0, 0, 0), "dropping a capability from the bounding set");
    }
    if (i == 0) return error.NoCapabilities;
    _ = try check(linux.prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0), "clearing the ambient set");

    const lo: u32 = @truncate(keep);
    const hi: u32 = @truncate(keep >> 32);
    const set = [2]Set{
        .{ .effective = lo, .permitted = lo, .inheritable = lo },
        .{ .effective = hi, .permitted = hi, .inheritable = hi },
    };
    const header: Header = .{};
    _ = try check(linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&set)), "capset");
    for (0..64) |n| if (keep >> @intCast(n) & 1 == 1) {
        _ = try check(linux.prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, n, 0, 0), "keeping a capability");
    };
}

test "numbers are those of linux/capability.h" {
    const expected = .{ .{ "CAP_CHOWN", 0 }, .{ "CAP_SETPCAP", 8 }, .{ "CAP_NET_RAW", 13 }, .{ "CAP_SYS_ADMIN", 21 }, .{ "CAP_SETFCAP", 31 }, .{ "CAP_AUDIT_READ", 37 }, .{ "CAP_CHECKPOINT_RESTORE", 40 } };
    inline for (expected) |e| try std.testing.expectEqual(@as(?u6, e[1]), number(e[0]));
    try std.testing.expectEqual(@as(?u6, null), number("CAP_X"));
    try std.testing.expectEqual(@as(u64, 1 << 13 | 1 << 40), mask(&.{ "CAP_NET_RAW", "CAP_CHECKPOINT_RESTORE" }));
}
