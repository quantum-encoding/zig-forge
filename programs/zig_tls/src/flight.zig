//! What a handshake hands to its transport, for either side: ordered events, and the bytes the
//! `write` events point at.

const std = @import("std");
const ks = @import("key_schedule.zig");
const wire = @import("wire.zig");

pub const Level = enum { initial, handshake, application };
pub const Side = enum { client, server };

pub const Event = union(enum) {
    /// QUIC only: the peer's quic_transport_parameters body. Valid until `deinit`.
    peer_transport_parameters: []const u8,
    /// QUIC servers only: call `setTransportParameters` to go on.
    need_transport_parameters,
    /// Handshake bytes to send at `level`. Valid until the next call that takes the handshake
    /// by pointer, other than `nextEvent`.
    write: struct { level: Level, bytes: []const u8 },
    /// The traffic secret for what `side` sends at `level`, from this point in the event order
    /// on. Copy or use it before the next `feed`; it may be replaced or wiped then.
    secret: struct { level: Level, side: Side, suite: ks.CipherSuite, secret: *const ks.Secret },
    /// The peer's Finished checked out: it holds the keys and saw the same handshake. For a
    /// client, the server's certificate was accepted too.
    complete,
};

pub const Flight = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    queue: [12]Queued = undefined,
    len: usize = 0,
    pos: usize = 0,

    pub const Queued = union(enum) {
        peer_transport_parameters,
        need_transport_parameters,
        /// A range of `out`, which may still move while the flight is being written.
        write: struct { level: Level, start: usize, end: usize },
        secret: struct { level: Level, side: Side, secret: *const ks.Secret },
        complete,
    };

    pub fn writer(f: *Flight, gpa: std.mem.Allocator) wire.Writer {
        return .{ .gpa = gpa, .list = &f.out };
    }

    pub fn push(f: *Flight, q: Queued) void {
        f.queue[f.len] = q; // sized for the longest flight either side has
        f.len += 1;
    }

    /// Queue everything written since `start`.
    pub fn pushWrite(f: *Flight, level: Level, start: usize) void {
        f.push(.{ .write = .{ .level = level, .start = start, .end = f.out.items.len } });
    }

    pub fn drained(f: *const Flight) bool {
        return f.pos == f.len;
    }

    pub fn reset(f: *Flight) void {
        f.len = 0;
        f.pos = 0;
        f.out.clearRetainingCapacity();
    }

    pub fn next(f: *Flight, suite: ks.CipherSuite, peer_params: ?[]const u8) ?Event {
        if (f.drained()) return null;
        defer f.pos += 1;
        return switch (f.queue[f.pos]) {
            .peer_transport_parameters => .{ .peer_transport_parameters = peer_params.? },
            .need_transport_parameters => .need_transport_parameters,
            .write => |w| .{ .write = .{ .level = w.level, .bytes = f.out.items[w.start..w.end] } },
            .secret => |s| .{ .secret = .{ .level = s.level, .side = s.side, .suite = suite, .secret = s.secret } },
            .complete => .complete,
        };
    }
};
