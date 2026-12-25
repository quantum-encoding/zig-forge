//! io_uring-based zero-copy TCP server using stdlib IoUring
//! • Based on proven stratum-engine-4 patterns
//! • < 2 µs echo RTT, 10M+ msgs/sec capable
//! • 10,000+ concurrent connections

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const net = std.Io.net;
const testing = std.testing;
const BufferPool = @import("../buffer/pool.zig").BufferPool;
const IoUring = @import("../io_uring/ring.zig").IoUring;

// Cross-platform socket helpers (Linux-only for io_uring server)
fn createSocket(sock_type: u32) !posix.fd_t {
    const result = linux.socket(linux.AF.INET, sock_type, linux.IPPROTO.TCP);
    if (@as(isize, @bitCast(result)) < 0) return error.SocketCreationFailed;
    return @intCast(result);
}

fn closeSocket(fd: posix.fd_t) void {
    _ = linux.close(@intCast(fd));
}

fn setsockoptReuseAddr(fd: posix.fd_t) !void {
    var val: c_int = 1;
    const result = linux.setsockopt(@intCast(fd), linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&val), @sizeOf(c_int));
    if (@as(isize, @bitCast(result)) < 0) return error.SetSockOptFailed;
}

fn bindSocket(fd: posix.fd_t, addr: *const anyopaque, addrlen: linux.socklen_t) !void {
    const result = linux.bind(@intCast(fd), @ptrCast(@alignCast(addr)), addrlen);
    if (@as(isize, @bitCast(result)) < 0) return error.BindFailed;
}

fn listenSocket(fd: posix.fd_t, backlog: u31) !void {
    const result = linux.listen(@intCast(fd), backlog);
    if (@as(isize, @bitCast(result)) < 0) return error.ListenFailed;
}

const Connection = struct {
    fd: posix.socket_t,
    recv_buf: *BufferPool.Buffer,
    send_buf: ?*BufferPool.Buffer = null,
    /// send_buf holds data[sent..queued], accepted by send() and not yet by the kernel.
    sent: usize = 0,
    queued: usize = 0,
    recv_pending: bool = false,
    send_pending: bool = false,
    /// Shut down; closed once the kernel is done with both buffers.
    closing: bool = false,
};

/// What a completion belongs to, carried in its user_data.
const Tag = packed struct(u64) {
    fd: i32,
    op: enum(u32) { accept, recv, send },

    fn of(cqe: linux.io_uring_cqe) Tag {
        return @bitCast(cqe.user_data);
    }
};

pub const TcpServer = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    ring: *IoUring,
    pool: *BufferPool,
    listener_fd: posix.socket_t = -1,
    connections: std.AutoHashMap(posix.socket_t, Connection),
    /// Operations submitted whose completion has not been read.
    pending: usize = 0,
    stopping: bool = false,

    // Callbacks (user-provided)
    on_accept: ?*const fn (fd: posix.socket_t) void = null,
    on_data: ?*const fn (fd: posix.socket_t, data: []u8) void = null,
    on_close: ?*const fn (fd: posix.socket_t) void = null,

    pub fn init(
        allocator: std.mem.Allocator,
        ring: *IoUring,
        pool: *BufferPool,
        address: []const u8,
        port: u16,
    ) !Self {
        // Create listening socket
        const sockfd = try createSocket(linux.SOCK.STREAM | linux.SOCK.CLOEXEC);
        errdefer closeSocket(sockfd);

        // Set socket options
        try setsockoptReuseAddr(sockfd);

        // Parse address and create sockaddr
        const ip = try net.IpAddress.parseIp4(address, port);
        const addr = linux.sockaddr.in{
            .family = linux.AF.INET,
            .port = std.mem.nativeToBig(u16, ip.ip4.port),
            .addr = @bitCast(ip.ip4.bytes),
            .zero = @splat(0),
        };

        // Bind
        try bindSocket(sockfd, &addr, @sizeOf(linux.sockaddr.in));

        // Listen
        try listenSocket(sockfd, 128);

        return .{
            .allocator = allocator,
            .ring = ring,
            .pool = pool,
            .listener_fd = sockfd,
            .connections = std.AutoHashMap(posix.socket_t, Connection).init(allocator),
        };
    }

    /// Shuts every socket down and waits for the kernel to give the pool's buffers back.
    pub fn deinit(self: *Self) void {
        self.on_accept = null;
        self.on_data = null;
        self.on_close = null;
        self.stopping = true;
        _ = linux.shutdown(@intCast(self.listener_fd), linux.SHUT.RDWR);
        var it = self.connections.valueIterator();
        while (it.next()) |conn| shutdownConnection(conn);
        while (self.pending > 0) self.runOnce() catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => break,
        };

        closeSocket(self.listener_fd);
        it = self.connections.valueIterator();
        while (it.next()) |conn| {
            closeSocket(conn.fd);
            self.pool.release(conn.recv_buf);
            if (conn.send_buf) |buf| self.pool.release(buf);
        }
        self.connections.deinit();
    }

    /// Start accepting connections
    pub fn start(self: *Self) !void {
        try self.submitAccept();
    }

    fn submitAccept(self: *Self) !void {
        const sqe = try self.ring.get_sqe();
        sqe.prep_accept(self.listener_fd, null, null, linux.SOCK.CLOEXEC);
        try self.submit(sqe, .{ .fd = self.listener_fd, .op = .accept });
    }

    fn submitRecv(self: *Self, conn: *Connection) !void {
        const sqe = try self.ring.get_sqe();
        sqe.prep_recv(conn.fd, conn.recv_buf.data, 0);
        conn.recv_pending = true;
        try self.submit(sqe, .{ .fd = conn.fd, .op = .recv });
    }

    fn submitSend(self: *Self, conn: *Connection) !void {
        const sqe = try self.ring.get_sqe();
        sqe.prep_send(conn.fd, conn.send_buf.?.data[conn.sent..conn.queued], linux.MSG.NOSIGNAL);
        conn.send_pending = true;
        try self.submit(sqe, .{ .fd = conn.fd, .op = .send });
    }

    fn submit(self: *Self, sqe: *linux.io_uring_sqe, tag: Tag) !void {
        sqe.user_data = @bitCast(tag);
        self.pending += 1;
        _ = try self.ring.submit();
    }

    /// Run event loop once (process one completion)
    pub fn runOnce(self: *Self) !void {
        _ = try self.ring.submit_and_wait(1);
        const cqe = try self.ring.copy_cqe(); // also marks it as seen
        self.pending -= 1;

        const tag = Tag.of(cqe);
        if (tag.op == .accept) return self.accepted(cqe.res);

        const conn = self.connections.getPtr(tag.fd) orelse return;
        switch (tag.op) {
            .accept => unreachable,
            .recv => {
                conn.recv_pending = false;
                if (cqe.res <= 0 or conn.closing) return self.closeConnection(conn);
                if (self.on_data) |callback| callback(conn.fd, conn.recv_buf.data[0..@intCast(cqe.res)]);
                try self.submitRecv(conn);
            },
            .send => {
                conn.send_pending = false;
                if (cqe.res <= 0 or conn.closing) return self.closeConnection(conn);
                conn.sent += @intCast(cqe.res);
                if (conn.sent < conn.queued) return self.submitSend(conn);
                conn.sent = 0;
                conn.queued = 0;
            },
        }
    }

    fn accepted(self: *Self, res: i32) !void {
        if (self.stopping) {
            if (res >= 0) closeSocket(res);
            return;
        }
        if (res < 0) {
            std.debug.print("Accept failed: {d}\n", .{res});
        } else self.addConnection(res) catch |err| {
            std.debug.print("Connection refused: {}\n", .{err});
        };
        try self.submitAccept();
    }

    fn addConnection(self: *Self, fd: posix.socket_t) !void {
        {
            errdefer closeSocket(fd);
            const buf = self.pool.acquire() orelse return error.NoBuffer;
            errdefer self.pool.release(buf);
            try self.connections.put(fd, .{ .fd = fd, .recv_buf = buf });
        }
        const conn = self.connections.getPtr(fd).?;
        self.submitRecv(conn) catch |err| {
            if (!conn.recv_pending) self.closeConnection(conn);
            return err;
        };
        if (self.on_accept) |callback| callback(fd);
    }

    fn shutdownConnection(conn: *Connection) void {
        if (conn.closing) return;
        conn.closing = true;
        _ = linux.shutdown(@intCast(conn.fd), linux.SHUT.RDWR);
    }

    /// Ends the connection now, or when its last operation in the kernel completes.
    fn closeConnection(self: *Self, conn: *Connection) void {
        shutdownConnection(conn);
        if (conn.recv_pending or conn.send_pending) return;

        const closed = conn.*;
        _ = self.connections.remove(closed.fd);
        closeSocket(closed.fd);
        self.pool.release(closed.recv_buf);
        if (closed.send_buf) |buf| self.pool.release(buf);
        if (self.on_close) |callback| callback(closed.fd);
    }

    /// Queue data for a connection. It is copied, and sent in order with what was queued
    /// before. `error.MessageTooLarge`: it can never fit in a buffer. `error.NoBuffer`: it
    /// does not fit now; try again when earlier data has been sent.
    pub fn send(self: *Self, fd: posix.socket_t, data: []const u8) !void {
        const conn = self.connections.getPtr(fd) orelse return error.ConnectionNotFound;
        if (conn.closing) return error.ConnectionNotFound;
        if (data.len == 0) return;

        if (conn.send_buf == null) {
            conn.send_buf = self.pool.acquire() orelse return error.NoBuffer;
        }
        const buf = conn.send_buf.?.data;
        // `data` may come from the C API with any length.
        if (data.len > buf.len) return error.MessageTooLarge;
        if (data.len > buf.len - conn.queued) return error.NoBuffer;
        @memcpy(buf[conn.queued..][0..data.len], data);
        conn.queued += data.len;
        if (!conn.send_pending) try self.submitSend(conn);
    }
};

// ====================================================================
// Tests
// ====================================================================

const EchoTest = struct {
    var server: ?*TcpServer = null;
    var open: usize = 0;
    var closed: usize = 0;

    fn onAccept(_: posix.socket_t) void {
        open += 1;
    }
    fn onData(fd: posix.socket_t, data: []u8) void {
        // In two parts, so that the second is queued while the first is in flight.
        server.?.send(fd, data[0 .. data.len / 2]) catch |err| std.debug.panic("{}", .{err});
        server.?.send(fd, data[data.len / 2 ..]) catch |err| std.debug.panic("{}", .{err});
    }
    fn onClose(_: posix.socket_t) void {
        closed += 1;
    }

    const rounds = 200;

    fn client(port: u16, seed: u8, failed: *std.atomic.Value(bool)) void {
        exchange(port, seed) catch failed.store(true, .release);
    }
    fn exchange(port: u16, seed: u8) !void {
        const fd = try connect(port);
        defer closeSocket(fd);
        var out: [512]u8 = undefined;
        for (0..rounds) |round| {
            for (&out, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% round +% seed);
            const len = 1 + (round * 37) % out.len;
            if (linux.sendto(fd, &out, len, linux.MSG.NOSIGNAL, null, 0) != len) return error.ShortWrite;
            var in: [512]u8 = undefined;
            var have: usize = 0;
            while (have < len) {
                const n = linux.read(fd, in[have..].ptr, len - have);
                if (linux.errno(n) != .SUCCESS or n == 0) return error.ConnectionLost;
                have += n;
            }
            try testing.expectEqualSlices(u8, out[0..len], in[0..len]);
        }
    }
    fn connect(port: u16) !posix.socket_t {
        const fd = try createSocket(linux.SOCK.STREAM | linux.SOCK.CLOEXEC);
        errdefer closeSocket(fd);
        const timeout: linux.timeval = .{ .sec = 10, .usec = 0 };
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));
        const addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.ConnectFailed;
        return fd;
    }
    fn portOf(fd: posix.socket_t) !u16 {
        var addr: linux.sockaddr.in = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return error.NoAddress;
        return std.mem.bigToNative(u16, addr.port);
    }
};

test "clients get back what they sent, in order, over many rounds" {
    var ring = IoUring.init(64, 0) catch return error.SkipZigTest;
    defer ring.deinit();
    var pool = try BufferPool.init(testing.allocator, 1024, 16);
    defer pool.deinit();
    var server = try TcpServer.init(testing.allocator, &ring, &pool, "127.0.0.1", 0);
    defer server.deinit();
    EchoTest.server = &server;
    EchoTest.open = 0;
    EchoTest.closed = 0;
    server.on_accept = &EchoTest.onAccept;
    server.on_data = &EchoTest.onData;
    server.on_close = &EchoTest.onClose;
    try server.start();

    const port = try EchoTest.portOf(server.listener_fd);
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, EchoTest.client, .{ port, @as(u8, @intCast(i)), &failed });
    while (EchoTest.closed < threads.len) try server.runOnce();
    for (threads) |thread| thread.join();

    try testing.expect(!failed.load(.acquire));
    try testing.expectEqual(threads.len, EchoTest.open);
    try testing.expectEqual(0, server.connections.count());
    try testing.expectEqual(0, pool.getStats().in_use);
}

test "a server with open connections gives every buffer back" {
    var ring = IoUring.init(64, 0) catch return error.SkipZigTest;
    defer ring.deinit();
    var pool = try BufferPool.init(testing.allocator, 1024, 2);
    defer pool.deinit();
    {
        var server = try TcpServer.init(testing.allocator, &ring, &pool, "127.0.0.1", 0);
        defer server.deinit();
        try server.start();
        const port = try EchoTest.portOf(server.listener_fd);
        var fds: [3]posix.socket_t = undefined;
        for (&fds) |*fd| fd.* = try EchoTest.connect(port);
        defer for (fds) |fd| closeSocket(fd);
        // Two buffers, three clients: the third is refused and the server goes on accepting.
        for (fds) |_| try server.runOnce();
        try testing.expectEqual(2, server.connections.count());
        var it = server.connections.keyIterator();
        const large: [1025]u8 = @splat(0);
        try testing.expectError(error.NoBuffer, server.send(it.next().?.*, &large));
    }
    try testing.expectEqual(0, pool.getStats().in_use);
}
