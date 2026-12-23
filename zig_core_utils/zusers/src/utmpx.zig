//! Hand bindings for <utmpx.h> (Zig 0.17 removed @cImport). Layouts are the
//! macOS/BSD ones; Linux records are read by lib/core/utmp.zig. Other targets fail at compile time rather
//! than reading garbage.

const std = @import("std");
const utmp = @import("utmp");
const builtin = @import("builtin");

pub const time_t = std.c.time_t;

pub const struct_utmpx = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => extern struct {
        ut_user: [256]u8,
        ut_id: [4]u8,
        ut_line: [32]u8,
        ut_pid: std.c.pid_t,
        ut_type: c_short,
        ut_tv: extern struct { tv_sec: c_long, tv_usec: i32 },
        ut_host: [256]u8,
        ut_pad: [16]u32,
    },
    .linux => utmp.Record,
    else => @compileError("utmpx layout not bound for this OS"),
};

const libc = struct {
    pub extern "c" fn setutxent() void;
    pub extern "c" fn endutxent() void;
    pub extern "c" fn getutxent() ?[*]struct_utmpx;
    pub extern "c" fn pututxline(ut: *const struct_utmpx) ?*struct_utmpx;
    pub extern "c" fn utmpxname(file: [*:0]const u8) c_int;
};
const from = if (builtin.os.tag == .linux) utmp else libc;
pub const setutxent = from.setutxent;
pub const endutxent = from.endutxent;
pub const getutxent = from.getutxent;
pub const pututxline = from.pututxline;
pub const utmpxname = from.utmpxname;
