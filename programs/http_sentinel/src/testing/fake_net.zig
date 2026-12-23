// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Test-only: a real `std.Io` whose resolver answers from a table and whose
//! outgoing connections all end at one loopback port, whatever address was
//! asked for. It records every lookup and every address dialled. One instance
//! at a time per process.

const std = @import("std");
const net = std.Io.net;
const HostName = net.HostName;

pub const Answer = struct {
    host: []const u8,
    /// One list of addresses for each lookup in turn; the last one repeats.
    answers: []const []const [4]u8,
    asked: usize = 0,
};

var vtable: std.Io.VTable = undefined;
var real: std.Io = undefined;
var table: []Answer = &.{};
var loopback_port: u16 = 0;
var dialled_buffer: [32]net.IpAddress = undefined;
var dialled_len: usize = 0;
/// This many connections, from the next one on, fail with `error.Unexpected`.
pub var lost_connects: usize = 0;

pub fn init(base: std.Io, answers: []Answer, port: u16) std.Io {
    real = base;
    vtable = base.vtable.*;
    vtable.netLookup = netLookup;
    vtable.netConnectIp = netConnectIp;
    table = answers;
    loopback_port = port;
    dialled_len = 0;
    lost_connects = 0;
    return .{ .userdata = base.userdata, .vtable = &vtable };
}

/// The addresses connections were asked for, in order.
pub fn dialled() []const net.IpAddress {
    return dialled_buffer[0..dialled_len];
}

fn netLookup(userdata: ?*anyopaque, name: HostName, queue: *std.Io.Queue(HostName.LookupResult), options: HostName.LookupOptions) HostName.LookupError!void {
    // std sends address text through here too; no query is made for it.
    if (net.IpAddress.parse(name.bytes, options.port)) |_| return real.vtable.netLookup(userdata, name, queue, options) else |_| {}
    defer queue.close(real);
    for (table) |*entry| {
        if (!std.ascii.eqlIgnoreCase(entry.host, name.bytes)) continue;
        const list = entry.answers[@min(entry.asked, entry.answers.len - 1)];
        entry.asked += 1;
        for (list) |bytes| {
            queue.putOneUncancelable(real, .{ .address = .{ .ip4 = .{ .bytes = bytes, .port = options.port } } }) catch return;
        }
        queue.putOneUncancelable(real, .{ .canonical_name = name }) catch return;
        return;
    }
    return error.UnknownHostName;
}

fn netConnectIp(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
    if (dialled_len == dialled_buffer.len) return error.ConnectionRefused;
    dialled_buffer[dialled_len] = address.*;
    dialled_len += 1;
    if (lost_connects > 0) {
        lost_connects -= 1;
        return error.Unexpected;
    }
    const target: net.IpAddress = .{ .ip4 = .loopback(loopback_port) };
    return real.vtable.netConnectIp(userdata, &target, options);
}
