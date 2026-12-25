//! The tracker against RFC 9293's own figures and rules, and RFC 5961's.
//! https://www.rfc-editor.org/rfc/rfc9293.txt
//! sha256 6d9ac8be4b0286f8c3d337addf442b2eb6a9b14e1366594ea7fbc273f93dc2d9
//! https://www.rfc-editor.org/rfc/rfc5961.txt
//! sha256 bba04c91e91f6aa7bd49b491f127bfb3c1280dd22b52f15299d8123f62aab502

const std = @import("std");
const tcp = @import("tcp.zig");
const packet = @import("packet.zig");

const testing = std.testing;
const expect = testing.expect;

fn flagsOf(s: []const u8) packet.Flags {
    var f: packet.Flags = .{};
    for (s) |c| switch (c) {
        'S' => f.syn = true,
        'A' => f.ack = true,
        'F' => f.fin = true,
        'R' => f.rst = true,
        else => unreachable,
    };
    return f;
}

fn seg(seq: u32, ack: u32, flags: []const u8, len: u32) tcp.Segment {
    return .{ .seq = seq, .ack = ack, .flags = flagsOf(flags), .window = 1000, .scale = null, .len = len };
}

fn pass(c: *tcp.Connection, from: u1, s: tcp.Segment) !void {
    switch (tcp.step(c.*, from, s)) {
        .pass => |next| c.* = next,
        else => |other| {
            std.debug.print("seq {d} ack {d}: {any}\n", .{ s.seq, s.ack, other });
            return error.Refused;
        },
    }
}

fn states(c: *const tcp.Connection, a: []const u8, b: []const u8) !void {
    try testing.expectEqualStrings(a, c.name(0));
    try testing.expectEqualStrings(b, c.name(1));
}

/// A connection with A at (send 100, receive 300) and B at (send 300, receive 100).
fn established() !tcp.Connection {
    var c = tcp.begin(seg(99, 0, "S", 0)).?;
    try pass(&c, 1, seg(299, 100, "SA", 0));
    try pass(&c, 0, seg(100, 300, "A", 0));
    try states(&c, "ESTABLISHED", "ESTABLISHED");
    return c;
}

test "RFC 9293 figure 6: basic three-way handshake" {
    var c = tcp.begin(seg(100, 0, "S", 0)).?;
    try testing.expectEqualStrings("SYN-SENT", c.name(0));
    try pass(&c, 1, seg(300, 101, "SA", 0));
    try states(&c, "ESTABLISHED", "SYN-RECEIVED");
    try pass(&c, 0, seg(101, 301, "A", 0));
    try states(&c, "ESTABLISHED", "ESTABLISHED");
    try pass(&c, 0, seg(101, 301, "A", 10));
    try testing.expectEqual(tcp.Stage.established, c.stage());
}

test "RFC 9293 figure 7: simultaneous connection synchronization" {
    var c = tcp.begin(seg(100, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 0, "S", 0));
    try states(&c, "SYN-RECEIVED", "SYN-RECEIVED");
    try pass(&c, 0, seg(100, 301, "SA", 0));
    try pass(&c, 1, seg(300, 101, "SA", 0));
    try states(&c, "ESTABLISHED", "ESTABLISHED");
}

test "RFC 9293 figure 8: recovery from old duplicate SYN, seen beside B" {
    var c = tcp.begin(seg(90, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 91, "SA", 0));
    try pass(&c, 0, seg(91, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.closed, c.stage());
    try expect(tcp.step(c, 0, seg(100, 0, "S", 0)) == .restart);
    c = tcp.begin(seg(100, 0, "S", 0)).?;
    try pass(&c, 1, seg(400, 101, "SA", 0));
    try pass(&c, 0, seg(101, 401, "A", 0));
    try states(&c, "ESTABLISHED", "ESTABLISHED");
}

test "RFC 9293 figure 8: recovery from old duplicate SYN, seen beside A" {
    // The duplicate SYN never passes A's filter; the answer to it does, and so does A's RST.
    var c = tcp.begin(seg(100, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 91, "SA", 0));
    try testing.expectEqualStrings("SYN-SENT", c.name(0));
    try pass(&c, 0, seg(91, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.opening, c.stage());
    try pass(&c, 1, seg(400, 101, "SA", 0));
    try pass(&c, 0, seg(101, 401, "A", 0));
    try states(&c, "ESTABLISHED", "ESTABLISHED");
}

test "RFC 9293 figure 9: half-open connection discovery, seen beside B" {
    var c = try established();
    try pass(&c, 0, seg(400, 0, "S", 0));
    try testing.expectEqual(tcp.Stage.established, c.stage()); // (??)
    try pass(&c, 1, seg(300, 100, "A", 0));
    try pass(&c, 0, seg(100, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.closed, c.stage()); // (Abort!!)
    try expect(tcp.step(c, 0, seg(400, 0, "S", 0)) == .restart);
}

test "RFC 9293 figure 9: half-open connection discovery, seen beside A" {
    // A rebooted and its filter with it, so the filter knows only the new SYN.
    var c = tcp.begin(seg(400, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 100, "A", 0));
    try pass(&c, 0, seg(100, 0, "R", 0));
    try testing.expectEqualStrings("SYN-SENT", c.name(0));
    try pass(&c, 0, seg(400, 0, "S", 0));
}

test "RFC 9293 figure 10: active side causes half-open connection discovery" {
    var c = try established();
    try pass(&c, 1, seg(300, 100, "A", 10));
    try pass(&c, 0, seg(100, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.closed, c.stage()); // (ABORT!!)
}

test "RFC 9293 figure 11: old duplicate SYN initiates a reset on two passive sockets" {
    const z: u32 = 5000;
    var c = tcp.begin(seg(z, 0, "S", 0)).?;
    try pass(&c, 1, seg(7000, z + 1, "SA", 0));
    try pass(&c, 0, seg(z + 1, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.closed, c.stage()); // (return to LISTEN!)
}

test "RFC 9293 figure 12: normal close sequence" {
    var c = try established();
    try pass(&c, 0, seg(100, 300, "FA", 0));
    try states(&c, "FIN-WAIT-1", "CLOSE-WAIT");
    try pass(&c, 1, seg(300, 101, "A", 0));
    try states(&c, "FIN-WAIT-2", "CLOSE-WAIT");
    try pass(&c, 1, seg(300, 101, "FA", 0));
    try states(&c, "TIME-WAIT", "LAST-ACK");
    try pass(&c, 0, seg(101, 301, "A", 0));
    try states(&c, "TIME-WAIT", "CLOSED");
    try testing.expectEqual(tcp.Stage.time_wait, c.stage());
}

test "RFC 9293 figure 13: simultaneous close sequence" {
    var c = try established();
    try pass(&c, 0, seg(100, 300, "FA", 0));
    try pass(&c, 1, seg(300, 100, "FA", 0));
    try states(&c, "CLOSING", "CLOSING");
    try pass(&c, 0, seg(101, 301, "A", 0));
    try pass(&c, 1, seg(301, 101, "A", 0));
    try states(&c, "TIME-WAIT", "TIME-WAIT");
}

test "RFC 9293 3.10.7.3: in SYN-SENT a RST counts only if it acknowledges the SYN" {
    const c = tcp.begin(seg(100, 0, "S", 0)).?;
    for ([_]tcp.Segment{ seg(0, 100, "RA", 0), seg(0, 102, "RA", 0), seg(0, 0, "R", 0) }) |s|
        try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, tcp.step(c, 1, s));
    var ok = c;
    try pass(&ok, 1, seg(0, 101, "RA", 0));
    try testing.expectEqual(tcp.Stage.closed, ok.stage());
}

test "RFC 9293 3.10.7.4: acceptability by segment length and window" {
    // B's receive window is [100, 1100). Windows only ever seen open cannot show the
    // zero-window rows; those follow below.
    const c = try established();
    const Case = struct { u32, u32, bool };
    for ([_]Case{
        .{ 100, 0, true }, // RCV.NXT =< SEG.SEQ
        .{ 1099, 0, true }, // SEG.SEQ < RCV.NXT+RCV.WND
        .{ 1102, 0, false },
        .{ 100, 1000, true }, // the whole window
        .{ 1099, 1, true },
        .{ 100, 1002, false },
        .{ 1200, 10, false },
        .{ @as(u32, 100) -% 1002, 0, false }, // more than a window old
        .{ 90, 10, true }, // a retransmission: the answer is an ACK (3.10.7.4)
    }) |k| {
        const got = tcp.step(c, 0, seg(k[0], 300, "A", k[1]));
        if (k[2]) try expect(got == .pass) else try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, got);
    }
}

test "RFC 9293 3.8.6.1: a one-byte probe passes a closed window, two bytes do not" {
    var c = try established();
    try pass(&c, 0, seg(100, 300, "A", 1000));
    var shut = seg(300, 1100, "A", 0);
    shut.window = 0;
    try pass(&c, 1, shut);
    try expect(tcp.step(c, 0, seg(1100, 300, "A", 1)) == .pass);
    try expect(tcp.step(c, 0, seg(1100, 300, "A", 3)) == .drop);
}

test "RFC 5961 3.2: only a RST at exactly RCV.NXT ends the connection" {
    const c = try established();
    var exact = c;
    try pass(&exact, 0, seg(100, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.closed, exact.stage());
    var inside = c; // in the window: the receiver answers with a challenge ACK
    try pass(&inside, 0, seg(101, 0, "R", 0));
    try testing.expectEqual(tcp.Stage.established, inside.stage());
    try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, tcp.step(c, 0, seg(1101, 0, "R", 0)));
    try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, tcp.step(c, 0, seg(99, 0, "R", 0)));
}

test "RFC 5961 5.2: SND.UNA - MAX.SND.WND =< SEG.ACK =< SND.NXT" {
    var c = try established();
    try pass(&c, 1, seg(300, 100, "A", 500));
    try pass(&c, 0, seg(100, 800, "A", 0)); // SND.UNA = SND.NXT = 800, MAX.SND.WND = 1000
    try expect(tcp.step(c, 0, seg(100, @as(u32, 800) -% 1000, "A", 0)) == .pass);
    try expect(tcp.step(c, 0, seg(100, @as(u32, 800) -% 1001, "A", 0)) == .drop);
    try expect(tcp.step(c, 0, seg(100, 801, "A", 0)) == .drop);
}

test "RFC 7323 2.2: windows scale only when both SYNs carry the option" {
    for ([_]bool{ true, false }) |both| {
        var syn = seg(99, 0, "S", 0);
        syn.scale = 4;
        var c = tcp.begin(syn).?;
        var answer = seg(299, 100, "SA", 0);
        answer.scale = if (both) 3 else null;
        try pass(&c, 1, answer);
        try pass(&c, 0, seg(100, 300, "A", 0)); // window 1000 << 4, if scaled
        // The SYN,ACK's own window is never scaled, so A may send 1000 bytes so far.
        try expect(tcp.step(c, 0, seg(100, 300, "A", 1002)) == .drop);
        try testing.expectEqual(both, tcp.step(c, 1, seg(300, 100, "A", 16000)) == .pass);
        try expect(tcp.step(c, 1, seg(300, 100, "A", 16002)) == .drop);
    }
}

test "sequence numbers wrap" {
    var c = tcp.begin(seg(0xFFFFFFFF, 0, "S", 0)).?;
    try pass(&c, 1, seg(0xFFFFFFFE, 0, "SA", 0));
    try pass(&c, 0, seg(0, 0xFFFFFFFF, "A", 0));
    try pass(&c, 1, seg(0xFFFFFFFF, 0, "A", 500));
    try pass(&c, 0, seg(0, 499, "FA", 0));
    try pass(&c, 1, seg(499, 1, "FA", 0));
    try pass(&c, 0, seg(1, 500, "A", 0));
    try testing.expectEqual(tcp.Stage.time_wait, c.stage());
}

test "FIN before the SYN is acknowledged (RFC 9293 3.10.4, CLOSE in SYN-RECEIVED)" {
    var c = tcp.begin(seg(99, 0, "S", 0)).?;
    try pass(&c, 1, seg(299, 100, "SA", 0));
    try pass(&c, 1, seg(300, 100, "FA", 0));
    try pass(&c, 0, seg(100, 301, "FA", 0));
    try pass(&c, 1, seg(301, 101, "A", 0));
    try testing.expectEqual(tcp.Stage.time_wait, c.stage());
}

test "a forged answer to a SYN carries no data past the filter" {
    const c = tcp.begin(seg(100, 0, "S", 0)).?;
    try expect(tcp.step(c, 1, seg(300, 91, "SA", 1)) == .drop);
    try expect(tcp.step(c, 1, seg(300, 91, "A", 1)) == .drop);
}

test "after a refused attempt a stale answer has nothing left to clear" {
    var c = tcp.begin(seg(100, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 91, "A", 0)); // the opener will refute this one
    try pass(&c, 1, seg(0, 101, "RA", 0));
    try testing.expectEqual(tcp.Stage.closed, c.stage());
    try expect(tcp.step(c, 1, seg(300, 91, "A", 0)) == .drop);
    try expect(tcp.step(c, 1, seg(300, 91, "SA", 0)) == .drop);
}

test "a repeated SYN,ACK keeps its sequence number" {
    const c = try established();
    try expect(tcp.step(c, 1, seg(299, 100, "SA", 0)) == .pass);
    try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, tcp.step(c, 1, seg(298, 100, "SA", 0)));
    try testing.expectEqual(tcp.Step{ .drop = .tcp_window }, tcp.step(c, 1, seg(500, 100, "SA", 0)));
}

test "simultaneous open: the other side's SYN offers its window at once" {
    var c = tcp.begin(seg(100, 0, "S", 0)).?;
    try pass(&c, 1, seg(300, 0, "S", 0));
    try expect(tcp.step(c, 0, seg(101, 301, "A", 1000)) == .pass);
    try expect(tcp.step(c, 0, seg(1102, 301, "A", 1)) == .drop);
}

test "a fragmented segment is held to the window once its length is known" {
    const c = try established();
    // A may send up to 100 + 1000, and one octet more as a probe.
    try expect(tcp.extend(c, 0, 600, 501) != null);
    try testing.expectEqual(1101, tcp.extend(c, 0, 600, 501).?.sides[0].end);
    try testing.expectEqual(null, tcp.extend(c, 0, 600, 502));
}
