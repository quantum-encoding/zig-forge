//! The stream of octets under a connection: what `serve` and `Client` need of it, over a
//! socket of std.Io, and over TLS on top of any other.

const std = @import("std");
const Io = std.Io;

const Channel = @import("channel.zig").Channel;

pub const ReadError = error{ Timeout, ReadFailed };
pub const WriteError = error{WriteFailed};

pub const Stream = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Waits until there is at least one octet, at most `wait_ms`. 0 is the end. After
        /// `Timeout`, which may come early, nothing is lost, and reading can go on.
        read: *const fn (context: *anyopaque, buf: []u8, wait_ms: ?u64) ReadError!usize,
        /// Takes what there is room for, without waiting: 0 is nothing now. Also sends on what
        /// it has taken before, for which `bytes` may be empty.
        write: *const fn (context: *anyopaque, bytes: []const u8) WriteError!usize,
        /// Whether octets that `write` took have not been sent.
        unsent: *const fn (context: *anyopaque) bool = allSent,
        /// Waits until `write` would take something or `read` has something, at most `wait_ms`.
        /// False if it cannot do that; then `write` is tried again after some milliseconds.
        wait: ?*const fn (context: *anyopaque, wait_ms: u64) bool = null,
    };

    pub fn read(s: Stream, buf: []u8, wait_ms: ?u64) ReadError!usize {
        return s.vtable.read(s.context, buf, wait_ms);
    }

    pub fn write(s: Stream, bytes: []const u8) WriteError!usize {
        return s.vtable.write(s.context, bytes);
    }

    /// False if it cannot wait.
    fn wait(s: Stream, wait_ms: u64) bool {
        return if (s.vtable.wait) |w| w(s.context, wait_ms) else false;
    }

    pub fn unsent(s: Stream) bool {
        return s.vtable.unsent(s.context);
    }

    fn allSent(_: *anyopaque) bool {
        return false;
    }
};

/// Sends the output of a channel in parts, so that the peer is heard between them. Two that
/// only wrote would wait for each other as soon as the buffers between them are full.
pub const Pump = struct {
    /// Since when nothing was taken.
    stuck_since: ?u64 = null,
    delay_ms: u64 = 0,

    const part_len = 64 << 10;

    /// Reads after a `push`: comes back at once when there is room to send again.
    pub fn read(p: *const Pump, stream: Stream, buf: []u8, wait_ms: ?u64) ReadError!usize {
        const waited = p.stuck_since != null and stream.wait(wait_ms orelse p.delay_ms);
        return stream.read(buf, if (waited) 0 else wait_ms);
    }

    /// One part. Returns how long a read may wait before the next, or null when all is sent.
    /// Fails when nothing was taken for `limit_ms`.
    pub fn push(p: *Pump, stream: Stream, ch: *Channel, limit_ms: u64) (std.mem.Allocator.Error || WriteError)!?u64 {
        const out = try ch.pendingOutput();
        if (out.len == 0 and !stream.unsent()) {
            p.* = .{};
            return null;
        }
        const n = try stream.write(out[0..@min(out.len, part_len)]);
        ch.outputSent(n);
        if (n > 0 or (out.len == 0 and !stream.unsent())) {
            p.* = .{};
            return 0;
        }
        const t = ch.now();
        const since = p.stuck_since orelse t;
        if (t - since >= limit_ms) return error.WriteFailed;
        p.* = .{ .stuck_since = since, .delay_ms = @min(@max(1, 2 * p.delay_ms), 32) };
        return p.delay_ms;
    }
};

/// A connected socket of a POSIX system. Closing it is up to the caller.
pub const Socket = struct {
    io: Io,
    net: Io.net.Stream,

    pub fn stream(s: *Socket) Stream {
        return .{ .context = s, .vtable = &.{ .read = read, .write = write, .wait = wait } };
    }

    /// Errors show when reading or writing.
    fn wait(context: *anyopaque, wait_ms: u64) bool {
        const s: *Socket = @ptrCast(@alignCast(context));
        const POLL = std.posix.POLL;
        var fds = [_]std.posix.pollfd{.{ .fd = s.net.socket.handle, .events = POLL.IN | POLL.OUT, .revents = 0 }};
        _ = std.posix.system.poll(&fds, 1, std.math.cast(i32, wait_ms) orelse std.math.maxInt(i32));
        return true;
    }

    fn timeout(ms: ?u64) Io.Timeout {
        const n = ms orelse return .none;
        return .{ .duration = .{ .raw = .fromMilliseconds(std.math.cast(i64, n) orelse return .none), .clock = .awake } };
    }

    fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) ReadError!usize {
        const s: *Socket = @ptrCast(@alignCast(context));
        var data = [_][]u8{buf};
        const result = s.io.operateTimeout(.{ .net_read = .{ .socket_handle = s.net.socket.handle, .data = &data } }, timeout(wait_ms)) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return error.ReadFailed,
        };
        return readLen(result.net_read catch return error.ReadFailed);
    }

    /// Not by std.Io, which has no write that takes what there is room for: it waits until the
    /// socket takes something, and then until it has taken all.
    fn write(context: *anyopaque, bytes: []const u8) WriteError!usize {
        const s: *Socket = @ptrCast(@alignCast(context));
        if (bytes.len == 0) return 0;
        const system = std.posix.system;
        while (true) {
            const rc = system.sendto(s.net.socket.handle, bytes.ptr, bytes.len, std.posix.MSG.DONTWAIT | std.posix.MSG.NOSIGNAL, null, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => {},
                .AGAIN, .NOBUFS => return 0,
                else => return error.WriteFailed,
            }
        }
    }
};

fn readLen(result: anytype) usize {
    return if (@TypeOf(result) == usize) result else result.data_len;
}

/// `Tls` has the interface that `http2.serveSecure` names: a `Connection` or
/// `ClientConnection` of programs/zig_tls. Use it when the handshake is complete and ALPN
/// chose "h2".
pub fn Secure(comptime Tls: type) type {
    return struct {
        tls: *Tls,
        under: Stream,

        const Self = @This();

        pub fn stream(s: *Self) Stream {
            return .{ .context = s, .vtable = &.{ .read = read, .write = write, .unsent = unsent, .wait = wait } };
        }

        /// Says close_notify, if there is room.
        pub fn close(s: *Self) WriteError!void {
            s.tls.close();
            try s.flush();
        }

        fn flush(s: *Self) WriteError!void {
            while (true) {
                const out = s.tls.pendingOutput();
                if (out.len == 0) return;
                const n = try s.under.write(out);
                if (n == 0) return;
                s.tls.outputSent(n);
            }
        }

        fn wait(context: *anyopaque, wait_ms: u64) bool {
            const s: *Self = @ptrCast(@alignCast(context));
            return s.under.wait(wait_ms);
        }

        fn unsent(context: *anyopaque) bool {
            const s: *Self = @ptrCast(@alignCast(context));
            return s.tls.pendingOutput().len > 0 or s.under.unsent();
        }

        fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) ReadError!usize {
            const s: *Self = @ptrCast(@alignCast(context));
            const before = s.tls.read(buf) catch return s.giveUp();
            if (before > 0 or s.tls.peerClosed()) return before;
            // Reading may have queued an answer of its own, such as a KeyUpdate.
            s.flush() catch return error.ReadFailed;
            const got = try s.under.read(s.tls.recvBuffer(), wait_ms);
            if (got == 0) return error.ReadFailed; // cut off, without close_notify
            s.tls.received(got) catch return s.giveUp();
            const n = s.tls.read(buf) catch return s.giveUp();
            // To go on waiting for the rest of a record would let the peer hold up deadlines.
            return if (n > 0 or s.tls.peerClosed()) n else error.Timeout;
        }

        /// The alert is in the output.
        fn giveUp(s: *Self) ReadError {
            s.flush() catch {};
            return error.ReadFailed;
        }

        fn write(context: *anyopaque, bytes: []const u8) WriteError!usize {
            const s: *Self = @ptrCast(@alignCast(context));
            try s.flush();
            // One part at a time, or what a slow peer has not taken would pile up here.
            if (bytes.len == 0 or s.tls.pendingOutput().len > 0) return 0;
            const n = s.tls.write(bytes) catch {
                s.flush() catch {};
                return error.WriteFailed;
            };
            if (n == 0 and s.tls.pendingOutput().len == 0) return error.WriteFailed;
            try s.flush();
            return n;
        }
    };
}
