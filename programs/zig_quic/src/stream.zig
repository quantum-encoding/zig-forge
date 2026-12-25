//! Stream identifiers and per-stream state (RFC 9000 sections 2 to 4).
const std = @import("std");
const buffers = @import("stream_buffer.zig");

pub const Role = @import("transport_params.zig").Role;
pub const Dir = enum(u1) { bidi = 0, uni = 1 };

pub fn initiator(id: u64) Role {
    return if (id & 1 == 0) .client else .server;
}

pub fn direction(id: u64) Dir {
    return if (id & 2 == 0) .bidi else .uni;
}

pub fn makeId(role: Role, dir: Dir, index: u64) u64 {
    return index << 2 | @as(u64, @backingInt(dir)) << 1 | @intFromBool(role == .server);
}

pub fn indexOf(id: u64) u64 {
    return id >> 2;
}

pub const Send = struct {
    buf: buffers.SendBuffer = .{},
    /// The peer's limit: MAX_STREAM_DATA or the initial value.
    max: u64,
    fin: bool = false,
    fin_pending: bool = false,
    fin_acked: bool = false,
    reset: ?u64 = null,
    reset_pending: bool = false,
    reset_acked: bool = false,
    /// The application was refused buffer space and wants to hear when there is some.
    wants_room: bool = false,
    blocked_at: ?u64 = null,

    pub fn done(s: *const Send) bool {
        return s.reset_acked or (s.fin_acked and s.buf.allAcked());
    }

    /// Something could go out if flow control allows.
    pub fn hasWork(s: *const Send) bool {
        if (s.reset != null) return s.reset_pending;
        return s.fin_pending or !s.buf.lost.isEmpty() or s.buf.next < s.buf.end();
    }
};

pub const Recv = struct {
    buf: buffers.RecvBuffer = .{},
    /// The limit we advertised.
    max: u64,
    window: u64,
    max_pending: bool = false,
    /// One past the highest byte seen.
    highest: u64 = 0,
    final: ?u64 = null,
    reset: ?u64 = null,
    /// The application has seen the end, or asked not to.
    finished: bool = false,
    stop: ?u64 = null,
    stop_pending: bool = false,

    /// Nothing more will arrive and nothing more will be read.
    pub fn done(r: *const Recv) bool {
        return r.finished and (r.final != null);
    }

    pub fn atEnd(r: *const Recv) bool {
        return r.final != null and r.buf.base == r.final.?;
    }
};

pub const Stream = struct {
    id: u64,
    send: ?Send,
    recv: ?Recv,
    /// In the connection's send queue.
    queued: bool = false,
    /// In the connection's event queue, and which events it holds.
    in_events: bool = false,
    ev_readable: bool = false,
    ev_writable: bool = false,
    ev_stopped: ?u64 = null,

    pub fn deinit(s: *Stream, gpa: std.mem.Allocator) void {
        if (s.send) |*x| x.buf.deinit(gpa);
        if (s.recv) |*x| x.buf.deinit(gpa);
    }

    pub fn done(s: *const Stream) bool {
        if (s.send) |*x| if (!x.done()) return false;
        if (s.recv) |*x| if (!x.done()) return false;
        return true;
    }
};
