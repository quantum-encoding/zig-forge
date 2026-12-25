//! The memory that holds secrets: the password, and what was read from /etc/shadow. It is all
//! here, so that every way out can wipe it.

const std = @import("std");
const os = @import("os.zig");

pub const max_shadow = 1 << 20;

pub const Secrets = struct {
    password: [512]u8,
    password_len: usize,
    hash: [512]u8,
    hash_len: usize,
    shadow: [max_shadow]u8,
};

/// Never written into the program file, and not in any buffer of anybody else's.
pub var all: Secrets align(4096) = undefined;

/// Keep it out of swap space where the system lets us.
pub fn lock() void {
    _ = os.call(.mlock, .{ @as(*const anyopaque, &all), @as(usize, @sizeOf(Secrets)) }) catch {};
}

pub fn password() []const u8 {
    return all.password[0..all.password_len];
}

pub fn hash() []const u8 {
    return all.hash[0..all.hash_len];
}

pub fn wipeShadow() void {
    std.crypto.secureZero(u8, &all.shadow);
}

pub fn wipe() void {
    std.crypto.secureZero(u8, std.mem.asBytes(&all));
}

/// Overwrite the part of the stack that deeper calls have used.
pub noinline fn scrubStack() void {
    var b: [128 * 1024]u8 = undefined;
    std.crypto.secureZero(u8, &b);
}
