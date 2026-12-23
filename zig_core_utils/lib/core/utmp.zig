//! Login records on Linux, read from the file itself: musl's functions for them
//! are stubs that find nobody. Many systems no longer keep this file; then there
//! are no records, which is not an error.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

/// The record glibc and login programs write. Processors that also run 32-bit
/// programs in the same system (x86_64) keep 32-bit times.
pub const Record = extern struct {
    ut_type: i16,
    ut_pid: i32,
    ut_line: [32]u8,
    ut_id: [4]u8,
    ut_user: [32]u8,
    ut_host: [256]u8,
    ut_exit: extern struct { e_termination: i16, e_exit: i16 },
    ut_session: if (compat32) i32 else i64,
    ut_tv: if (compat32) extern struct { tv_sec: i32, tv_usec: i32 } else extern struct { tv_sec: i64, tv_usec: i64 },
    ut_addr_v6: [4]i32,
    reserved: [20]u8,

    const compat32 = builtin.cpu.arch == .x86_64;
    comptime {
        std.debug.assert(@sizeOf(Record) == if (compat32) 384 else 400);
    }
};

var path_buf: [4096]u8 = undefined;
var path: []const u8 = "/var/run/utmp";
var fd: sys.fd_t = -1;
/// `getutxent` in C returns a pointer to one shared record; so does this.
var current: [1]Record = undefined;

pub fn setutxent() void {
    endutxent();
    fd = sys.open(path, .{}) catch -1;
}

pub fn endutxent() void {
    if (fd >= 0) sys.close(fd);
    fd = -1;
}

pub fn getutxent() ?[*]Record {
    if (fd < 0) {
        setutxent();
        if (fd < 0) return null;
    }
    // A record cut short at the end of the file is no record.
    const n = sys.readFull(fd, std.mem.asBytes(&current)) catch return null;
    return if (n == @sizeOf(Record)) &current else null;
}

pub fn utmpxname(file: [*:0]const u8) c_int {
    const s = std.mem.span(file);
    if (s.len > path_buf.len) return -1;
    @memcpy(path_buf[0..s.len], s);
    path = path_buf[0..s.len];
    endutxent();
    return 0;
}

pub fn pututxline(_: *const Record) ?*Record {
    return null;
}
