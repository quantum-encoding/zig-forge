//! The servers behind the proxy: which one is next, and connections to them that are kept.

const std = @import("std");
const posix = std.posix;
const c = std.c;
const net = @import("../net.zig");

const Mutex = struct {
    inner: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,

    fn lock(self: *Mutex) void {
        _ = c.pthread_mutex_lock(&self.inner);
    }

    fn unlock(self: *Mutex) void {
        _ = c.pthread_mutex_unlock(&self.inner);
    }
};

pub const BackendConfig = struct {
    /// For the caller.
    id: []const u8 = "default",
    /// An IPv4 address.
    host: []const u8,
    port: u16,
    /// Its share of the requests, beside those of the others in the pool. Not 0.
    weight: u16 = 100,
    /// More requests at once get 503.
    max_connections: u16 = 100,
    connect_timeout_ms: u32 = 5000,
    /// From the first byte of the request to the last of the answer.
    request_timeout_ms: u32 = 30_000,
    /// After so many failures to connect in a row it gets no requests for `rest_ms`, unless
    /// the others are no better.
    max_failures: u16 = 3,
    rest_ms: u32 = 10_000,
};

pub const Backend = struct {
    config: BackendConfig,
    address: c.sockaddr.in,
    mutex: Mutex = .{},
    idle: std.ArrayListUnmanaged(posix.socket_t) = .empty,
    active: std.atomic.Value(u32) = .init(0),
    failures: std.atomic.Value(u32) = .init(0),
    rests_until: std.atomic.Value(u64) = .init(0),
    total_requests: std.atomic.Value(u64) = .init(0),

    fn deinit(self: *Backend, allocator: std.mem.Allocator) void {
        for (self.idle.items) |fd| _ = c.close(fd);
        self.idle.deinit(allocator);
    }

    /// A connection, kept or new. To be given to `release`.
    pub fn acquire(self: *Backend, running: *const std.atomic.Value(bool)) !net.Conn {
        if (self.active.fetchAdd(1, .acq_rel) >= self.config.max_connections) {
            _ = self.active.fetchSub(1, .acq_rel);
            return error.TooManyConnections;
        }
        errdefer _ = self.active.fetchSub(1, .acq_rel);
        _ = self.total_requests.fetchAdd(1, .monotonic);
        const deadline = net.nowMs() + self.config.request_timeout_ms;
        while (self.takeIdle()) |fd| {
            if (isQuiet(fd)) return .init(fd, deadline, running);
            _ = c.close(fd);
        }
        var conn = self.connect(running) catch |e| {
            if (e != error.Stopping and self.failures.fetchAdd(1, .monotonic) + 1 >= self.config.max_failures)
                self.rests_until.store(net.nowMs() + self.config.rest_ms, .monotonic);
            return e;
        };
        self.failures.store(0, .monotonic);
        self.rests_until.store(0, .monotonic);
        conn.deadline = deadline;
        return conn;
    }

    /// `keep` only if the last answer ended where it should and nothing came after it.
    pub fn release(self: *Backend, fd: posix.socket_t, keep: bool) void {
        defer _ = self.active.fetchSub(1, .acq_rel);
        if (keep) {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.idle.items.len < self.idle.capacity) return self.idle.appendAssumeCapacity(fd); // zig-lens-ignore: ASSUME-CAPACITY compared in this line
        }
        _ = c.close(fd);
    }

    fn takeIdle(self: *Backend) ?posix.socket_t {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.idle.pop();
    }

    /// Neither closed by the backend nor with bytes on it that nobody asked for, which would
    /// be taken for the next answer.
    fn isQuiet(fd: posix.socket_t) bool {
        var byte: [1]u8 = undefined;
        const n = c.recv(fd, &byte, 1, c.MSG.PEEK | c.MSG.DONTWAIT);
        return n < 0 and posix.errno(n) == .AGAIN;
    }

    fn connect(self: *Backend, running: *const std.atomic.Value(bool)) !net.Conn {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        var conn: net.Conn = .init(fd, net.nowMs() + self.config.connect_timeout_ms, running);
        const rc = c.connect(fd, @ptrCast(&self.address), @sizeOf(c.sockaddr.in));
        if (rc < 0) {
            if (posix.errno(rc) != .INPROGRESS) return error.ConnectFailed;
            try conn.wait(posix.POLL.OUT);
            var failed: c_int = 0;
            var len: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &failed, &len) != 0 or failed != 0) return error.ConnectFailed;
        }
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &on, @sizeOf(c_int));
        return conn;
    }

    pub fn isAvailable(self: *const Backend) bool {
        return net.nowMs() >= self.rests_until.load(.monotonic);
    }
};

/// All backends are added before the server runs.
pub const BackendPool = struct {
    allocator: std.mem.Allocator,
    backends: std.ArrayListUnmanaged(Backend) = .empty,
    weights: usize = 0,
    turn: std.atomic.Value(usize) = .init(0),

    pub fn init(allocator: std.mem.Allocator) BackendPool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BackendPool) void {
        for (self.backends.items) |*b| b.deinit(self.allocator);
        self.backends.deinit(self.allocator);
    }

    pub fn addBackend(self: *BackendPool, config: BackendConfig) !void {
        if (config.weight == 0) return error.InvalidWeight;
        var b: Backend = .{ .config = config, .address = try net.parseAddr(config.host, config.port) };
        try b.idle.ensureTotalCapacityPrecise(self.allocator, config.max_connections);
        errdefer b.deinit(self.allocator);
        try self.backends.append(self.allocator, b);
        self.weights += config.weight;
    }

    /// In turn by weight, over those that don't rest if there are any.
    pub fn nextBackend(self: *BackendPool) ?*Backend {
        if (self.backends.items.len == 0) return null;
        // Steps of a number without common factors with most sums, so that turns are mixed.
        const at = (self.turn.fetchAdd(1, .monotonic) *% 61) % self.weights;
        var sum: usize = 0;
        const first = for (self.backends.items, 0..) |*b, i| {
            sum += b.config.weight;
            if (at < sum) break i;
        } else unreachable;
        for (0..self.backends.items.len) |i| {
            const b = &self.backends.items[(first + i) % self.backends.items.len];
            if (b.isAvailable()) return b;
        }
        return &self.backends.items[first];
    }
};

// ── Tests ──

const testing = std.testing;

test "requests are shared by weight" {
    var pool: BackendPool = .init(testing.allocator);
    defer pool.deinit();
    try testing.expectEqual(null, pool.nextBackend());
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 1, .weight = 100 });
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 2, .weight = 50 });
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 3, .weight = 50 });
    var got: [3]usize = @splat(0);
    for (0..400) |_| got[pool.nextBackend().?.config.port - 1] += 1;
    try testing.expectEqual([3]usize{ 200, 100, 100 }, got);
}

test "a backend that cannot be reached rests, for a time" {
    var pool: BackendPool = .init(testing.allocator);
    defer pool.deinit();
    // Nobody listens on port 1.
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 1, .max_failures = 2, .rest_ms = 300 });
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 2 });
    const running: std.atomic.Value(bool) = .init(true);
    const b = &pool.backends.items[0];
    try testing.expectError(error.ConnectFailed, b.acquire(&running));
    try testing.expect(b.isAvailable());
    try testing.expectError(error.ConnectFailed, b.acquire(&running));
    for (0..20) |_| try testing.expectEqual(2, pool.nextBackend().?.config.port);
    _ = net.waitFor(-1, 0, 350);
    try testing.expect(b.isAvailable());
    try testing.expectEqual(0, b.active.load(.monotonic));
}
