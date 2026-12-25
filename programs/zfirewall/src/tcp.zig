//! The TCP connection tracker: a pure function from (connection, direction, segment) to a
//! verdict and the connection's next value. It sits beside the path and never sends anything.
//!
//! The segment tests are the receiver's own, from RFC 9293 section 3.10.7.4, evaluated from
//! what both sides have sent: a segment is let through when its receiver could accept it, or
//! would answer it with an ACK that repairs the connection. The RST rule and the lower bound
//! on acknowledgements are RFC 5961 sections 3.2 and 5.2.

const std = @import("std");
const packet = @import("packet.zig");
const Reason = @import("types.zig").Reason;

pub const Segment = packet.Tcp;

pub const Phase = enum(u8) {
    /// Has sent nothing.
    silent,
    /// Its SYN is not acknowledged yet.
    syn_sent,
    /// Its SYN is acknowledged.
    open,
    /// Its FIN is not acknowledged yet.
    fin_sent,
    /// Its FIN is acknowledged: it will send no more data.
    done,
};

/// One side of the connection, as its own segments and the other side's answers show it.
/// Sequence numbers wrap; they are only ever compared with `before`.
pub const Side = struct {
    phase: Phase = .silent,
    /// Window scale it offered in its SYN; the shift in use once both have offered one.
    scale: u8 = 0,
    offers_scale: bool = false,
    /// Its initial sequence number.
    isn: u32 = 0,
    /// One past the highest sequence number it has sent (SND.NXT).
    end: u32 = 0,
    /// One past the highest sequence number it may send (SND.UNA + SND.WND, at its largest).
    limit: u32 = 0,
    /// The highest of its sequence numbers the other side has acknowledged (SND.UNA).
    acked: u32 = 0,
    /// It has sent a FIN, and the sequence number following it.
    fin: bool = false,
    fin_end: u32 = 0,
    /// The largest window it has advertised, scaled; never 0.
    window: u32 = 1,

    fn start(s: *Side, seg: Segment) void {
        s.* = .{
            .phase = .syn_sent,
            .scale = seg.scale orelse 0,
            .offers_scale = seg.scale != null,
            .isn = seg.seq,
            .end = seg.seq +% 1 +% seg.len,
            .limit = seg.seq +% 1 +% seg.len,
            .acked = seg.seq,
            .window = @max(seg.window, 1), // the window of a SYN is never scaled
        };
    }
};

pub const Stage = enum(u8) { opening, established, closing, time_wait, closed };

pub const Connection = struct {
    /// 0 is the side that sent the first SYN.
    sides: [2]Side = .{ .{}, .{} },
    reset: bool = false,
    /// The side whose FIN came first.
    closer: ?u1 = null,
    /// The second FIN left before the first was acknowledged (RFC 9293 figure 13).
    simultaneous_close: bool = false,
    /// The number acknowledged by an answer that belonged to some older connection. The
    /// opener refutes it with a RST of this sequence number (RFC 9293 figures 8 and 9).
    refuted: ?u32 = null,

    pub fn stage(c: *const Connection) Stage {
        if (c.reset) return .closed;
        const a = c.sides[0].phase;
        const b = c.sides[1].phase;
        if (a == .done and b == .done) return .time_wait;
        if (a == .silent or b == .silent or a == .syn_sent or b == .syn_sent) return .opening;
        if (a == .open and b == .open) return .established;
        return .closing;
    }

    /// RFC 9293 section 3.3.2 name for the state side `i` is in, as far as an observer knows.
    pub fn name(c: *const Connection, i: u1) []const u8 {
        if (c.reset) return "CLOSED";
        const me = c.sides[i].phase;
        const peer = c.sides[1 - i].phase;
        const peer_fin = peer == .fin_sent or peer == .done;
        const first = c.closer == i;
        return switch (me) {
            .silent => "LISTEN",
            .syn_sent => if (peer == .silent) "SYN-SENT" else "SYN-RECEIVED",
            .open => if (peer_fin) "CLOSE-WAIT" else "ESTABLISHED",
            .fin_sent => if (c.simultaneous_close) "CLOSING" else if (first) "FIN-WAIT-1" else "LAST-ACK",
            .done => if (!peer_fin) "FIN-WAIT-2" else if (first or c.simultaneous_close) "TIME-WAIT" else "CLOSED",
        };
    }
};

pub const Step = union(enum) {
    /// Let it through; the connection becomes this.
    pass: Connection,
    /// Refuse it; the connection is unchanged.
    drop: Reason,
    /// A first SYN on a finished or unanswered connection: forget that one and ask the rules.
    restart,
};

/// `a` comes before `b` on the 32-bit sequence circle.
pub fn before(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

fn atMost(a: u32, b: u32) bool {
    return !before(b, a);
}

fn later(a: u32, b: u32) u32 {
    return if (before(a, b)) b else a;
}

/// The first segment of a connection, or null if it cannot start one.
pub fn begin(seg: Segment) ?Connection {
    if (!seg.flags.syn or seg.flags.ack) return null;
    var c: Connection = .{};
    c.sides[0].start(seg);
    return c;
}

pub fn step(conn: Connection, from: u1, seg: Segment) Step {
    var c = conn;
    const me = &c.sides[from];
    const peer = &c.sides[1 - from];
    if (seg.flags.rst) return onReset(&c, me, peer, seg);
    if (seg.flags.syn and !seg.flags.ack) return onSyn(&c, me, peer, seg);
    if (seg.flags.syn) return onSynAck(&c, me, peer, seg);
    return onAck(&c, from, me, peer, seg);
}

fn onSyn(c: *Connection, me: *Side, peer: *Side, seg: Segment) Step {
    switch (c.stage()) {
        // RFC 9293 3.10.7.4: a SYN may open a new incarnation from TIME-WAIT.
        .closed, .time_wait => return .restart,
        else => {},
    }
    if (me.phase == .silent) {
        // Simultaneous open (RFC 9293 figure 8).
        me.start(seg);
        me.limit = me.end +% peer.window;
        peer.limit = peer.end +% me.window;
        return .{ .pass = c.* };
    }
    if (seg.seq == me.isn) return .{ .pass = c.* }; // retransmitted
    // Another SYN before any answer is a new attempt.
    if (peer.phase == .silent) return .restart;
    // On a live connection the receiver answers with an ACK and the sender, if it really
    // restarted, resets (RFC 9293 3.5.1). Nothing here changes until that happens. Only the
    // side that opened the connection has a reason to open it again.
    if (me != &c.sides[0]) return .{ .drop = .tcp_state };
    return .{ .pass = c.* };
}

fn onSynAck(c: *Connection, me: *Side, peer: *Side, seg: Segment) Step {
    if (peer.phase == .silent) return .{ .drop = .tcp_state };
    const settled = me.phase != .silent and me.phase != .syn_sent;
    if (settled and seg.seq != me.isn) return .{ .drop = .tcp_window };
    // A repeat, unless in a simultaneous open it is what acknowledges the other SYN.
    if (settled and peer.phase != .syn_sent) return .{ .pass = c.* };
    // It must acknowledge the SYN, and nothing not yet sent (RFC 9293 3.10.7.3).
    if (!answers(peer, seg)) return stale(c, me, seg);
    if (me.phase == .silent or seg.seq != me.isn) me.start(seg);
    if (!me.offers_scale or !peer.offers_scale) {
        me.scale = 0;
        peer.scale = 0;
    }
    me.limit = later(me.limit, me.end +% peer.window);
    me.window = @max(me.window, seg.window);
    peer.limit = later(peer.limit, seg.ack +% @max(seg.window, 1));
    peer.acked = later(peer.acked, seg.ack);
    if (peer.phase == .syn_sent) peer.phase = .open;
    return .{ .pass = c.* };
}

/// Whether `seg` acknowledges the SYN of `peer`, and nothing `peer` has not sent.
fn answers(peer: *const Side, seg: Segment) bool {
    return !atMost(seg.ack, peer.isn) and !before(peer.end, seg.ack);
}

/// An answer to a SYN, but not to this one. The host must see it, because its RST is what
/// clears the other side's leftover connection. Forged, it achieves nothing: it may carry no
/// data and changes no state. Once the attempt is over there is nothing left to clear.
fn stale(c: *Connection, me: *const Side, seg: Segment) Step {
    if (c.reset or me.phase != .silent or seg.len != 0 or seg.flags.fin) return .{ .drop = .tcp_window };
    c.refuted = seg.ack;
    return .{ .pass = c.* };
}

fn onReset(c: *Connection, me: *Side, peer: *Side, seg: Segment) Step {
    if (me.phase == .silent) {
        // The answer to a SYN nobody is listening for: valid when it acknowledges that SYN.
        if (!seg.flags.ack or !answers(peer, seg)) return .{ .drop = .tcp_window };
        c.reset = true;
        return .{ .pass = c.* };
    }
    if (me == &c.sides[0] and peer.phase == .silent and c.refuted == seg.seq) {
        c.refuted = null;
        return .{ .pass = c.* };
    }
    // Exactly the next number the receiver expects ends the connection. Elsewhere in the
    // window the receiver only answers with a challenge (RFC 5961 3.2), so keep tracking.
    if (seg.seq == me.acked or seg.seq == me.end) {
        c.reset = true;
        return .{ .pass = c.* };
    }
    if (before(seg.seq, me.acked) or before(me.limit, seg.seq)) return .{ .drop = .tcp_window };
    return .{ .pass = c.* };
}

fn onAck(c: *Connection, from: u1, me: *Side, peer: *Side, seg: Segment) Step {
    if (peer.phase == .silent) return .{ .drop = .tcp_state };
    if (me.phase == .silent) return if (answers(peer, seg)) .{ .drop = .tcp_state } else stale(c, me, seg);
    const end = seg.seq +% seg.len +% @intFromBool(seg.flags.fin);
    // Not past what the receiver ever offered; one byte more is a zero-window probe.
    if (before(me.limit, seg.seq) or before(me.limit +% 1, end)) return .{ .drop = .tcp_window };
    // Not older than one window: a retransmission, or a keep-alive one byte back.
    if (before(end, me.end -% peer.window -% 1)) return .{ .drop = .tcp_window };
    // It acknowledges nothing unsent, and nothing older than a window (RFC 5961 5.2).
    if (before(peer.end, seg.ack) or before(seg.ack, peer.acked -% me.window)) return .{ .drop = .tcp_window };
    if (peer.phase == .syn_sent and atMost(seg.ack, peer.isn)) return .{ .drop = .tcp_window };

    const window = @max(@as(u32, seg.window) << @intCast(me.scale), 1);
    me.window = @max(me.window, window);
    me.end = later(me.end, end);
    peer.limit = later(peer.limit, seg.ack +% window);
    peer.acked = later(peer.acked, seg.ack);

    if (peer.phase == .syn_sent) peer.phase = .open;
    settle(peer);
    if (seg.flags.fin and !me.fin) {
        me.fin = true;
        me.fin_end = end;
        if (c.closer == null) c.closer = from;
        if (c.closer != from and peer.phase == .fin_sent) c.simultaneous_close = true;
    }
    settle(me);
    return .{ .pass = c.* };
}

/// A FIN counts once the SYN before it is acknowledged, and is finished once acknowledged.
fn settle(s: *Side) void {
    if (s.phase == .open and s.fin) s.phase = .fin_sent;
    if (s.phase == .fin_sent and atMost(s.fin_end, s.acked)) s.phase = .done;
}

/// The rest of a segment whose first fragment `step` already passed has arrived: `extra` more
/// payload bytes. Null when the whole segment reaches past the receiver's window.
pub fn extend(conn: Connection, from: u1, first_end: u32, extra: u32) ?Connection {
    var c = conn;
    const me = &c.sides[from];
    const end = first_end +% extra;
    if (before(me.limit +% 1, end)) return null;
    me.end = later(me.end, end);
    if (me.fin and me.fin_end == first_end) me.fin_end = end;
    return c;
}
