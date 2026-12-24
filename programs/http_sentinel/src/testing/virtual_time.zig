// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Test-only: a real `std.Io` whose monotonic clock moves only when something
//! sleeps, so delays are checked exactly and take no time. Sockets and
//! threads stay real. One instance at a time per process.

const std = @import("std");

var vtable: std.Io.VTable = undefined;
var real: std.Io = undefined;
var mutex: std.Io.Mutex = .init;
var clock_ns: i96 = 0;
var log: std.ArrayList(u64) = .empty;
/// Every byte `Io.random` and `Io.randomSecure` return.
var random_byte: u8 = 0;

pub fn init(base: std.Io) std.Io {
    real = base;
    vtable = base.vtable.*;
    vtable.now = now;
    vtable.sleep = sleep;
    vtable.random = random;
    vtable.randomSecure = randomSecure;
    clock_ns = 1_000 * std.time.ns_per_s;
    log = .empty;
    random_byte = 0;
    return .{ .userdata = base.userdata, .vtable = &vtable };
}

pub fn deinit() void {
    log.deinit(std.testing.allocator);
}

/// Milliseconds of every sleep so far, in order.
pub fn sleeps() []const u64 {
    return log.items;
}

pub fn forgetSleeps() void {
    log.clearRetainingCapacity();
}

pub fn advanceMs(ms: u64) void {
    mutex.lockUncancelable(real);
    defer mutex.unlock(real);
    clock_ns += @as(i96, ms) * std.time.ns_per_ms;
}

pub fn setRandomByte(b: u8) void {
    random_byte = b;
}

fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    if (clock != .awake) return real.vtable.now(userdata, clock);
    mutex.lockUncancelable(real);
    defer mutex.unlock(real);
    return .{ .nanoseconds = clock_ns };
}

fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    try real.checkCancel();
    mutex.lockUncancelable(real);
    defer mutex.unlock(real);
    const ns = timeout.duration.raw.nanoseconds;
    log.append(std.testing.allocator, @intCast(@divTrunc(ns, std.time.ns_per_ms))) catch return error.Canceled;
    clock_ns += ns;
}

fn random(_: ?*anyopaque, buffer: []u8) void {
    @memset(buffer, random_byte);
}

fn randomSecure(_: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
    @memset(buffer, random_byte);
}
