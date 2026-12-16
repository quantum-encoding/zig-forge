//! The seam between the codec and a socket. zigix's adapter implements `Transport` over an
//! AF_UNIX SOCK_SEQPACKET socket with SCM_RIGHTS; `FakePair` is an in-memory pair with the
//! same message-boundary semantics, plus fault injection, for tests (macOS has no
//! SOCK_SEQPACKET for AF_UNIX).

const std = @import("std");
const p = @import("protocol.zig");
const codec = @import("codec.zig");
const wire = @import("wire.zig");

/// A file descriptor. The codec never interprets one; it only counts them.
pub const Fd = i32;

pub const max_fds_per_datagram = 4;

pub const Received = struct {
    /// Bytes written to the caller's buffer.
    len: usize,
    /// Descriptors written to the caller's fd buffer.
    fd_count: usize,
    /// The datagram was longer than the buffer; the rest is gone (MSG_TRUNC).
    truncated: bool = false,
    /// More descriptors arrived than the fd buffer holds; the excess were closed (MSG_CTRUNC).
    fds_truncated: bool = false,
};

pub const SendError = error{ WouldBlock, Closed, TooLong, TooManyFds, OutOfMemory };
pub const RecvError = error{ WouldBlock, Closed };

pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, bytes: []const u8, fds: []const Fd) SendError!void,
        recv: *const fn (ptr: *anyopaque, buf: []u8, fds: []Fd) RecvError!Received,
    };

    /// One datagram, with `fds` attached to it.
    pub fn send(t: Transport, bytes: []const u8, fds: []const Fd) SendError!void {
        return t.vtable.send(t.ptr, bytes, fds);
    }

    /// One datagram, whole or truncated; never part of one and part of the next.
    pub fn recv(t: Transport, buf: []u8, fds: []Fd) RecvError!Received {
        return t.vtable.recv(t.ptr, buf, fds);
    }
};

pub const SendRequestError = codec.EncodeError || SendError;

/// Encode `req` and send it with `fds`, which must be exactly the descriptors it carries.
pub fn sendRequest(t: Transport, buf: []u8, object_id: u32, serial: u32, req: p.Request, fds: []const Fd) SendRequestError!void {
    if (fds.len != p.requestFds(req)) return error.FdArity;
    try t.send(try codec.encodeRequest(buf, object_id, serial, req), fds);
}

pub fn sendEvent(t: Transport, buf: []u8, object_id: u32, serial: u32, ev: p.Event, fds: []const Fd) SendRequestError!void {
    if (fds.len != p.eventFds(ev)) return error.FdArity;
    try t.send(try codec.encodeEvent(buf, object_id, serial, ev), fds);
}

/// Faults applied to the next datagram delivered to an end, then cleared.
pub const Faults = struct {
    /// Deliver only this many bytes of it (a sender whose header lies about the length).
    truncate_to: ?usize = null,
    /// Deliver it without its descriptors.
    drop_fds: bool = false,
    /// Attach one more descriptor than was sent.
    extra_fd: ?Fd = null,
};

/// Two connected in-memory ends.
pub const FakePair = struct {
    allocator: std.mem.Allocator,
    ends: [2]End,

    pub const Datagram = struct {
        bytes: []u8,
        fds: [max_fds_per_datagram + 1]Fd = undefined,
        fd_count: usize = 0,
    };

    pub const End = struct {
        pair: *FakePair = undefined,
        index: u1 = 0,
        inbox: std.ArrayList(Datagram) = .empty,
        /// Faults for datagrams delivered to this end.
        faults: Faults = .{},
        /// Descriptors this end discarded because the receiver's fd buffer was too small.
        closed_fds: std.ArrayList(Fd) = .empty,
        /// `shutdown`: the peer's sends fail with Closed and this end's recv reports Closed
        /// once its inbox is empty.
        closed: bool = false,
    };

    /// `pair` must stay at this address while either end's Transport is in use.
    pub fn init(pair: *FakePair, allocator: std.mem.Allocator) void {
        pair.* = .{ .allocator = allocator, .ends = .{ .{}, .{} } };
        for (&pair.ends, 0..) |*e, i| {
            e.pair = pair;
            e.index = @intCast(i);
        }
    }

    pub fn deinit(pair: *FakePair) void {
        for (&pair.ends) |*e| {
            for (e.inbox.items) |d| pair.allocator.free(d.bytes);
            e.inbox.deinit(pair.allocator);
            e.closed_fds.deinit(pair.allocator);
        }
    }

    pub fn transport(pair: *FakePair, end: u1) Transport {
        return .{ .ptr = &pair.ends[end], .vtable = &vtable };
    }

    /// Close `end`: its peer's sends fail and its peer reads Closed after draining.
    pub fn close(pair: *FakePair, end: u1) void {
        pair.ends[end].closed = true;
    }

    const vtable: Transport.VTable = .{ .send = fakeSend, .recv = fakeRecv };

    /// Largest datagram the fake accepts (the spec's minimum socket buffer).
    pub const max_datagram = 64 * 1024;

    fn peerOf(e: *End) *End {
        return &e.pair.ends[1 - e.index];
    }

    fn fakeSend(ptr: *anyopaque, bytes: []const u8, fds: []const Fd) SendError!void {
        const self: *End = @ptrCast(@alignCast(ptr));
        const peer = peerOf(self);
        if (self.closed or peer.closed) return error.Closed;
        if (bytes.len > max_datagram) return error.TooLong;
        if (fds.len > max_fds_per_datagram) return error.TooManyFds;
        const f = peer.faults;
        peer.faults = .{};
        const n = if (f.truncate_to) |t| @min(t, bytes.len) else bytes.len;
        var d: Datagram = .{ .bytes = try self.pair.allocator.dupe(u8, bytes[0..n]) };
        errdefer self.pair.allocator.free(d.bytes);
        if (!f.drop_fds) {
            @memcpy(d.fds[0..fds.len], fds);
            d.fd_count = fds.len;
        }
        if (f.extra_fd) |x| {
            d.fds[d.fd_count] = x;
            d.fd_count += 1;
        }
        try peer.inbox.append(self.pair.allocator, d);
    }

    fn fakeRecv(ptr: *anyopaque, buf: []u8, fds: []Fd) RecvError!Received {
        const self: *End = @ptrCast(@alignCast(ptr));
        if (self.inbox.items.len == 0) return if (peerOf(self).closed) error.Closed else error.WouldBlock;
        const d = self.inbox.orderedRemove(0);
        defer self.pair.allocator.free(d.bytes);
        const n = @min(d.bytes.len, buf.len);
        @memcpy(buf[0..n], d.bytes[0..n]);
        const k = @min(d.fd_count, fds.len);
        @memcpy(fds[0..k], d.fds[0..k]);
        // A real kernel closes descriptors that do not fit; record them instead.
        self.closed_fds.appendSlice(self.pair.allocator, d.fds[k..d.fd_count]) catch {};
        return .{ .len = n, .fd_count = k, .truncated = d.bytes.len > buf.len, .fds_truncated = d.fd_count > fds.len };
    }
};
