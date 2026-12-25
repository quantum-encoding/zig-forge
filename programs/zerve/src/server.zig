// zerve server core — evented HTTP/1.1 server.
//
// Concurrency model (the Zap/nginx-style design the AI gateway's
// thread-per-connection model can't match):
//   - N worker threads (default = CPU count), each with its OWN listening
//     socket on the same addr:port via SO_REUSEPORT. The kernel load-balances
//     incoming connections across the workers — no shared accept lock, no
//     thundering herd, linear scaling across cores.
//   - Each worker runs one event loop (kqueue, or epoll on Linux) over its listener + its
//     connections. Non-blocking everything; each connection is a small state
//     machine (read → parse → handle → write → keep-alive).
//   - Per-worker Conn freelist: connection structs (with inline read/write
//     buffers) are pooled and reused, so steady-state serving does zero
//     per-request heap allocation.

const std = @import("std");
const posix = std.posix;
const c = std.c;
const http = @import("http.zig");
const reactor_mod = @import("reactor.zig");
const Reactor = reactor_mod.Reactor;
const tls = @import("zig_tls");
const LiveTls = @import("live_tls.zig").LiveTls;

pub const Config = struct {
    /// An IPv4 address; `run` fails on anything else.
    host: []const u8 = "0.0.0.0",
    port: u16 = 8080,
    /// 0 → auto-detect (CPU count).
    workers: usize = 0,
    backlog: u31 = 1024,
    /// The longest a connection may spend on any one of: its TLS handshake together with
    /// the wait for the first request, the wait for a next request, one request arriving, one
    /// response leaving. Progress does not extend it, so a client that sends or reads an
    /// octet now and then is closed too. 0 disables the limit.
    idle_timeout_ms: u32 = 30_000,
    /// Ceiling on live connections **per worker**; each takes about 33 KiB. When reached,
    /// further connections are accepted and closed immediately. 0 → unlimited.
    max_connections: usize = 4096,
    /// Serve HTTPS (TLS 1.3 only) with this configuration instead of plain
    /// HTTP. It is shared by every worker and must outlive the server.
    tls: ?*const tls.Config = null,
    /// The same, with certificates that can be replaced while the server runs.
    /// Wins over `tls`.
    live_tls: ?*LiveTls = null,
};

/// A request handler fills in `res`; the server serializes it onto the wire.
pub const Handler = *const fn (req: *const http.Request, res: *http.Response) void;

const READ_CAP: usize = 16 * 1024;
const WRITE_CAP: usize = 16 * 1024;
const EVENTS_CAP: usize = 512;
/// How long a worker that is out of descriptors or memory leaves the listener alone.
const ACCEPT_PAUSE_MS = 100;
/// Input read and dropped after an error response, so that closing does not reset the
/// connection while the response is on its way (RFC 9112 §9.6).
const DRAIN_CAP: usize = 1 << 20;

const LISTENER_UDATA: usize = 0; // connections are heap pointers → never 0

const Conn = struct {
    fd: posix.socket_t = -1,
    rbuf: [READ_CAP]u8 = undefined,
    rlen: usize = 0,
    wbuf: [WRITE_CAP]u8 = undefined,
    wlen: usize = 0,
    wsent: usize = 0,
    keep_alive: bool = true,
    /// Present on a TLS listener. rbuf and wbuf then hold plaintext, and the
    /// ciphertext lives in here.
    tls: ?tls.Connection = null,
    /// The certificates `tls` uses, when they come from `Config.live_tls`.
    tls_set: ?*LiveTls.Set = null,
    /// When the connection began what it is doing now (see `Config.idle_timeout_ms`), in
    /// monotonic-clock nanoseconds, so a clock step can't defeat the limit.
    phase_start: u64 = 0,
    /// The client will send nothing more; what it sent is still answered.
    peer_done: bool = false,
    /// 100 Continue was sent for the request now arriving.
    continued: bool = false,
    /// An error was answered: input is dropped until the client closes. Octets so far.
    draining: ?usize = null,
    /// Freelist link (valid only while pooled).
    next_free: ?*Conn = null,
    /// Live-list links (valid only while acquired) — an intrusive doubly-linked
    /// list of in-use connections so the idle sweep can walk them in O(live).
    next_live: ?*Conn = null,
    prev_live: ?*Conn = null,

    /// Part of a response still waits for the socket.
    fn flushing(self: *const Conn) bool {
        if (self.wsent < self.wlen) return true;
        return if (self.tls) |*t| t.pendingOutput().len != 0 else false;
    }

    /// `n` octets were added to the request buffer.
    fn arrived(self: *Conn, n: usize) void {
        if (self.rlen == 0 and n != 0) self.phase_start = monotonicNs();
        self.rlen += n;
    }

    /// Move decrypted bytes into the request buffer.
    fn takePlaintext(self: *Conn) !void {
        const t = if (self.tls) |*t| t else return;
        while (self.rlen < self.rbuf.len) {
            const n = try t.read(self.rbuf[self.rlen..]);
            if (n == 0) return;
            self.arrived(n);
        }
    }
};

const ConnPool = struct {
    allocator: std.mem.Allocator,
    free: ?*Conn = null,
    live_head: ?*Conn = null,
    live_count: usize = 0,
    /// 0 → unlimited.
    max: usize = 0,

    fn acquire(self: *ConnPool) !*Conn {
        if (self.max != 0 and self.live_count >= self.max) return error.TooManyConnections;
        const conn = if (self.free) |free_conn| blk: {
            self.free = free_conn.next_free;
            break :blk free_conn;
        } else try self.allocator.create(Conn);

        // Push onto the live list.
        conn.prev_live = null;
        conn.next_live = self.live_head;
        if (self.live_head) |h| h.prev_live = conn;
        self.live_head = conn;
        self.live_count += 1;
        return conn;
    }
    fn release(self: *ConnPool, conn: *Conn) void {
        // Unlink from the live list.
        if (conn.prev_live) |p| p.next_live = conn.next_live else self.live_head = conn.next_live;
        if (conn.next_live) |nx| nx.prev_live = conn.prev_live;
        conn.next_live = null;
        conn.prev_live = null;
        self.live_count -= 1;

        conn.next_free = self.free;
        self.free = conn;
    }

    /// Close what is still open, and free everything.
    fn deinit(self: *ConnPool) void {
        while (self.live_head) |conn| closeFd(conn, self);
        while (self.free) |conn| {
            self.free = conn.next_free;
            self.allocator.destroy(conn);
        }
    }
};

pub const Server = struct {
    config: Config,
    handler: Handler,
    running: std.atomic.Value(bool) = .init(true),

    pub fn init(config: Config, handler: Handler) Server {
        return .{ .config = config, .handler = handler };
    }

    /// Start the workers and block serving. Returns when `stop()` is called
    /// (or never, for a foreground server), or at once with an error when the
    /// address cannot be listened on.
    pub fn run(self: *Server) !void {
        const gpa = std.heap.c_allocator;
        const n = if (self.config.workers != 0) self.config.workers else (std.Thread.getCpuCount() catch 1);

        // Every worker's listener before any worker, so that a failure is the caller's to see.
        const listeners = try gpa.alloc(posix.socket_t, n);
        defer gpa.free(listeners);
        var opened: usize = 0;
        errdefer for (listeners[0..opened]) |fd| {
            _ = c.close(fd);
        };
        while (opened < n) : (opened += 1) listeners[opened] = try createListener(self.config);

        const threads = try gpa.alloc(std.Thread, n - 1);
        defer gpa.free(threads);

        // Spawn n-1 background workers; run one inline on this thread. A listener without a
        // worker would take connections that nobody answers.
        var spawned: usize = 0;
        while (spawned < threads.len) : (spawned += 1) {
            threads[spawned] = std.Thread.spawn(.{}, workerMain, .{ self, listeners[spawned + 1] }) catch break;
        }
        for (listeners[spawned + 1 ..]) |fd| _ = c.close(fd);
        workerMain(self, listeners[0]);
        for (threads[0..spawned]) |t| t.join();
    }

    pub fn stop(self: *Server) void {
        self.running.store(false, .release);
    }
};

fn workerMain(server: *Server, lfd: posix.socket_t) void {
    defer _ = c.close(lfd);

    var reactor = Reactor.init() catch return;
    defer reactor.deinit();
    reactor.addRead(lfd, LISTENER_UDATA) catch return;

    var pool = ConnPool{ .allocator = std.heap.c_allocator, .max = server.config.max_connections };
    defer pool.deinit();
    var paused_at: ?u64 = null;
    var events: [EVENTS_CAP]reactor_mod.RawEvent = undefined;

    const idle_ns: u64 = @as(u64, server.config.idle_timeout_ms) * std.time.ns_per_ms;
    // With the sweep enabled, cap the poll timeout so an all-idle worker still
    // wakes often enough to reap a stalled connection near its deadline.
    const poll_ms: i32 = if (idle_ns == 0) 1000 else @intCast(@min(@as(u64, 1000), @max(@as(u64, 50), server.config.idle_timeout_ms)));
    const sweep_interval_ns: u64 = @as(u64, @intCast(poll_ms)) * std.time.ns_per_ms / 2;
    var last_sweep: u64 = if (idle_ns == 0) 0 else monotonicNs();

    while (server.running.load(.acquire)) {
        const n = reactor.poll(&events, if (paused_at == null) poll_ms else @min(poll_ms, ACCEPT_PAUSE_MS));
        var idx: usize = 0;
        while (idx < n) : (idx += 1) {
            const ev = Reactor.decode(events[idx]);
            if (ev.udata == LISTENER_UDATA) {
                if (!acceptAll(lfd, &reactor, &pool, &server.config)) {
                    // The listener stays readable: watching it would only burn the CPU.
                    reactor.del(lfd);
                    paused_at = monotonicNs();
                }
                continue;
            }
            const conn: *Conn = @ptrFromInt(ev.udata);
            if (ev.isWrite()) {
                onWritable(conn, &reactor, &pool, server.handler);
            } else {
                onReadable(conn, &reactor, &pool, server.handler);
            }
        }

        if (paused_at) |since| if (monotonicNs() -| since >= ACCEPT_PAUSE_MS * std.time.ns_per_ms) {
            if (reactor.addRead(lfd, LISTENER_UDATA)) paused_at = null else |_| {}
        };

        // Idle sweep — bounded to at most once per (poll_ms/2) so a busy worker
        // doesn't walk the live list on every event batch.
        if (idle_ns != 0) {
            const now = monotonicNs();
            if (now -| last_sweep >= sweep_interval_ns) {
                sweepIdle(&pool, &reactor, idle_ns, now);
                last_sweep = now;
            }
        }
    }
}

/// Monotonic clock in nanoseconds. Never steps backward across NTP/clock
/// adjustments, so it is the correct base for the slow-loris idle deadline.
fn monotonicNs() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Close every connection that has spent `idle_ns` on one thing. Runs off the
/// worker's own poll wakeup, so it needs no separate timer fd.
fn sweepIdle(pool: *ConnPool, reactor: *Reactor, idle_ns: u64, now: u64) void {
    var it = pool.live_head;
    while (it) |conn| {
        const next = conn.next_live; // capture before closeConn unlinks it
        if (now -| conn.phase_start >= idle_ns) closeConn(conn, reactor, pool);
        it = next;
    }
}

/// False when the process is out of descriptors or memory: try again later.
fn acceptAll(lfd: posix.socket_t, reactor: *Reactor, pool: *ConnPool, config: *const Config) bool {
    while (true) {
        const cfd_raw = c.accept(lfd, null, null);
        if (cfd_raw < 0) {
            switch (lastErrno()) {
                .INTR => continue, // interrupted — retry the accept
                .MFILE, .NFILE, .NOBUFS, .NOMEM => return false,
                else => return true, // EAGAIN (drained) or that one connection's — wait for next wakeup
            }
        }
        const cfd: posix.socket_t = @intCast(cfd_raw);
        setCloexec(cfd);
        setNonblock(cfd);
        setNoDelay(cfd);
        setNoSigpipe(cfd);
        const conn = pool.acquire() catch {
            _ = c.close(cfd);
            continue;
        };
        conn.fd = cfd;
        conn.rlen = 0;
        conn.wlen = 0;
        conn.wsent = 0;
        conn.keep_alive = true;
        conn.peer_done = false;
        conn.continued = false;
        conn.draining = null;
        conn.next_free = null;
        conn.phase_start = monotonicNs();
        startTls(conn, pool.allocator, config) catch {
            closeFd(conn, pool);
            continue;
        };
        reactor.addRead(cfd, @intFromPtr(conn)) catch {
            closeFd(conn, pool);
            continue;
        };
    }
}

fn startTls(conn: *Conn, gpa: std.mem.Allocator, config: *const Config) !void {
    conn.tls = null;
    conn.tls_set = if (config.live_tls) |live| live.acquire() else null;
    const tls_config = if (conn.tls_set) |set| &set.config else config.tls orelse return;
    conn.tls = try .init(gpa, tls_config, .{});
}

/// A certificate authority looking at a tls-alpn-01 certificate (RFC 8737) has seen all
/// it came for once the handshake is over: such a connection carries no requests.
fn isChallengeCheck(conn: *const Conn) bool {
    const t = if (conn.tls) |*t| t else return false;
    return t.isHandshakeComplete() and t.hs.usesReserved();
}

fn onReadable(conn: *Conn, reactor: *Reactor, pool: *ConnPool, handler: Handler) void {
    // Nothing is read while a response waits, so this is an error or a hang-up: writing tells.
    if (conn.flushing()) return onWritable(conn, reactor, pool, handler);
    if (conn.draining != null) return drain(conn, reactor, pool);
    if (conn.tls != null) return onReadableTls(conn, reactor, pool, handler);
    // Drain the socket into the read buffer.
    while (!conn.peer_done) {
        if (conn.rlen == conn.rbuf.len) break; // buffer full — process what we have
        const want = conn.rbuf.len - conn.rlen;
        const r = c.read(conn.fd, conn.rbuf[conn.rlen..].ptr, want);
        if (r < 0) {
            switch (lastErrno()) {
                .AGAIN => break, // drained — process what we have
                .INTR => continue, // interrupted — retry
                else => return closeConn(conn, reactor, pool),
            }
        }
        if (r == 0) conn.peer_done = true else conn.arrived(@intCast(r));
    }
    processAndRespond(conn, reactor, pool, handler);
}

/// After an error response: read and drop, until the client has closed or sent too much.
fn drain(conn: *Conn, reactor: *Reactor, pool: *ConnPool) void {
    while (true) {
        const r = c.read(conn.fd, &conn.rbuf, conn.rbuf.len);
        if (r < 0) switch (lastErrno()) {
            .AGAIN => return,
            .INTR => continue,
            else => return closeConn(conn, reactor, pool),
        };
        conn.draining.? += @intCast(r);
        if (r == 0 or conn.draining.? > DRAIN_CAP) return closeConn(conn, reactor, pool);
    }
}

/// The TLS form of `onReadable`: socket → TLS record buffer → rbuf.
fn onReadableTls(conn: *Conn, reactor: *Reactor, pool: *ConnPool, handler: Handler) void {
    const t = &conn.tls.?;
    while (true) {
        conn.takePlaintext() catch return abortTls(conn, reactor, pool);
        const buf = t.recvBuffer();
        if (buf.len == 0) break; // rbuf is full, or the client has closed
        const r = c.read(conn.fd, buf.ptr, buf.len);
        if (r < 0) {
            switch (lastErrno()) {
                .AGAIN => break,
                .INTR => continue,
                else => return closeConn(conn, reactor, pool),
            }
        }
        if (r == 0) {
            conn.peer_done = true;
            break;
        }
        t.received(@intCast(r)) catch return abortTls(conn, reactor, pool);
    }
    // Handshake messages, tickets and key updates go out before any response.
    switch (flush(conn, reactor)) {
        .blocked => return, // onWritable carries on
        .closed => return closeConn(conn, reactor, pool),
        .done => {},
    }
    if (isChallengeCheck(conn)) {
        conn.keep_alive = false; // for onWritable, if the socket is full
        return finish(conn, reactor, pool);
    }
    processAndRespond(conn, reactor, pool, handler);
}

/// The TLS connection failed: send its alert if the socket takes it, and close.
fn abortTls(conn: *Conn, reactor: *Reactor, pool: *ConnPool) void {
    const out = conn.tls.?.pendingOutput();
    if (out.len != 0) _ = sendBytes(conn.fd, out);
    closeConn(conn, reactor, pool);
}

/// The response is out and the connection ends here. TLS says so first, so the
/// client can tell the end from a cut.
fn finish(conn: *Conn, reactor: *Reactor, pool: *ConnPool) void {
    if (conn.tls) |*t| {
        t.close(); // does nothing the second time
        if (flush(conn, reactor) == .blocked) return; // onWritable comes back here
    }
    if (conn.draining == null or conn.peer_done or c.shutdown(conn.fd, c.SHUT.WR) != 0)
        return closeConn(conn, reactor, pool);
    drain(conn, reactor, pool);
}

fn processAndRespond(conn: *Conn, reactor: *Reactor, pool: *ConnPool, handler: Handler) void {
    while (true) {
        if (conn.flushing()) return;
        conn.takePlaintext() catch return abortTls(conn, reactor, pool);
        if (conn.rlen == 0) break;

        switch (http.parse(conn.rbuf[0..conn.rlen])) {
            .incomplete => {
                // Head still incomplete but the read buffer is full → the
                // header block is larger than READ_CAP and can never complete.
                // Answer 431 and close instead of busy-spinning on a
                // level-triggered readable socket that never drains.
                if (conn.rlen == conn.rbuf.len) return respondError(conn, reactor, pool, 431);
                break; // genuinely need more bytes
            },
            .invalid => return respondError(conn, reactor, pool, 400),
            .refused => |status| return respondError(conn, reactor, pool, status),
            .ok => |req| {
                // A declared body that cannot fit the fixed buffer can never be
                // fully read → reject with 413 rather than parking the conn.
                if (req.total_len > conn.rbuf.len) return respondError(conn, reactor, pool, 413);
                if (req.total_len > conn.rlen) { // body still arriving
                    if (!req.expect_continue or conn.continued) break;
                    conn.continued = true;
                    const interim = "HTTP/1.1 100 Continue\r\n\r\n";
                    @memcpy(conn.wbuf[0..interim.len], interim);
                    conn.wlen = interim.len;
                    conn.wsent = 0;
                    switch (flush(conn, reactor)) {
                        .blocked => return, // onWritable comes back here
                        .closed => return closeConn(conn, reactor, pool),
                        .done => break,
                    }
                }
                conn.continued = false;

                var res = http.Response{};
                handler(&req, &res);
                conn.keep_alive = req.keep_alive;

                // The handler's answer does not fit the buffer, or is not a response.
                const wn = http.writeResponseTo(&conn.wbuf, &res, conn.keep_alive, req.method) orelse
                    return respondError(conn, reactor, pool, 500);
                conn.wlen = wn;
                conn.wsent = 0;
                conn.phase_start = monotonicNs();

                // Consume this request's bytes (shift any pipelined remainder).
                if (req.total_len < conn.rlen) {
                    std.mem.copyForwards(u8, conn.rbuf[0 .. conn.rlen - req.total_len], conn.rbuf[req.total_len..conn.rlen]);
                    conn.rlen -= req.total_len;
                } else {
                    conn.rlen = 0;
                }

                switch (flush(conn, reactor)) {
                    .blocked => return, // resume in onWritable
                    .closed => return closeConn(conn, reactor, pool),
                    .done => {
                        if (!conn.keep_alive) return finish(conn, reactor, pool);
                        // keep-alive: loop to handle any pipelined request.
                        conn.phase_start = monotonicNs();
                    },
                }
            },
        }
    }
    // Everything the client sent before it closed has been answered.
    if (conn.peer_done or (if (conn.tls) |*t| t.peerClosed() else false)) finish(conn, reactor, pool);
}

/// Emit a minimal error response (empty body, `Connection: close`) and tear the
/// connection down: after it, where the next request would begin is not known.
fn respondError(conn: *Conn, reactor: *Reactor, pool: *ConnPool, status: u16) void {
    var res = http.Response{};
    res.status = status;
    res.content_type = "text/plain; charset=utf-8";
    res.body = ""; // the status line already carries the reason phrase
    conn.keep_alive = false;
    conn.draining = 0;

    const wn = http.writeResponse(&conn.wbuf, &res, false) orelse
        return closeConn(conn, reactor, pool);
    conn.wlen = wn;
    conn.wsent = 0;
    conn.phase_start = monotonicNs();

    switch (flush(conn, reactor)) {
        .blocked => return, // onWritable closes once the head flushes (keep_alive=false)
        .closed => return closeConn(conn, reactor, pool),
        .done => return finish(conn, reactor, pool),
    }
}

const FlushResult = enum { done, blocked, closed };

fn flush(conn: *Conn, reactor: *Reactor) FlushResult {
    while (conn.flushing()) {
        const out = if (conn.tls) |*t| blk: {
            // Encrypt the next part of the response once the last is out.
            if (t.pendingOutput().len == 0)
                conn.wsent += t.write(conn.wbuf[conn.wsent..conn.wlen]) catch return .closed;
            break :blk t.pendingOutput();
        } else conn.wbuf[conn.wsent..conn.wlen];
        const w = sendBytes(conn.fd, out);
        if (w < 0) {
            switch (lastErrno()) {
                .AGAIN => {
                    reactor.enableWrite(conn.fd, @intFromPtr(conn)) catch return .closed;
                    return .blocked;
                },
                .INTR => continue, // interrupted — retry the write
                else => return .closed,
            }
        }
        if (w == 0) return .closed;
        if (conn.tls) |*t| t.outputSent(@intCast(w)) else conn.wsent += @intCast(w);
    }
    return .done;
}

/// write(2) that reports a client gone as EPIPE instead of killing the process
/// with SIGPIPE. (Apple sockets get SO_NOSIGPIPE in `setNoSigpipe`.)
fn sendBytes(fd: posix.socket_t, bytes: []const u8) isize {
    const flags = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
    return c.send(fd, bytes.ptr, bytes.len, flags);
}

fn onWritable(conn: *Conn, reactor: *Reactor, pool: *ConnPool, handler: Handler) void {
    switch (flush(conn, reactor)) {
        .blocked => return,
        .closed => return closeConn(conn, reactor, pool),
        .done => {
            reactor.disableWrite(conn.fd, @intFromPtr(conn)) catch return closeConn(conn, reactor, pool);
            if (!conn.keep_alive) return finish(conn, reactor, pool);
            if (!conn.continued) conn.phase_start = monotonicNs();
            processAndRespond(conn, reactor, pool, handler);
        },
    }
}

fn closeConn(conn: *Conn, reactor: *Reactor, pool: *ConnPool) void {
    reactor.del(conn.fd);
    closeFd(conn, pool);
}

fn closeFd(conn: *Conn, pool: *ConnPool) void {
    if (conn.tls) |*t| t.deinit(); // wipes its keys
    conn.tls = null;
    if (conn.tls_set) |set| set.release(); // after the connection that points into it
    conn.tls_set = null;
    _ = c.close(conn.fd);
    conn.fd = -1;
    pool.release(conn);
}

/// Read the C library errno for the most recent failed syscall.
fn lastErrno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
}

// ── socket setup ─────────────────────────────────────────────────────

fn createListener(config: Config) !posix.socket_t {
    const host = try parseIpv4(config.host);
    const fd_raw = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd_raw < 0) return error.SocketFailed;
    const fd: posix.socket_t = @intCast(fd_raw);
    errdefer _ = c.close(fd);
    setCloexec(fd);

    const one = std.mem.toBytes(@as(c_int, 1));
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one);
    // SO_REUSEPORT: each worker binds its own socket to the same port; the
    // kernel distributes connections across them. This is what makes the
    // multi-worker design scale without an accept lock.
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, &one) catch {};

    setNonblock(fd);

    var addr = c.sockaddr.in{
        .port = std.mem.nativeToBig(u16, config.port),
        .addr = host,
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
    if (c.listen(fd, config.backlog) < 0) return error.ListenFailed;
    return fd;
}

/// Parse a dotted-quad IPv4 host into a network-byte-order address word.
fn parseIpv4(host: []const u8) error{InvalidHost}!u32 {
    var octets: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (&octets) |*o| {
        const part = it.next() orelse return error.InvalidHost;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidHost;
        o.* = std.fmt.parseInt(u8, part, 10) catch return error.InvalidHost;
    }
    if (it.next() != null) return error.InvalidHost;
    // Bytes are already in wire order (octets[0] is the high byte on the wire);
    // bitcast preserves that memory layout into the sockaddr's addr field.
    return @bitCast(octets);
}

fn setCloexec(fd: posix.socket_t) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

fn setNonblock(fd: posix.socket_t) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
}

fn setNoDelay(fd: posix.socket_t) void {
    const one = std.mem.toBytes(@as(c_int, 1));
    // TCP_NODELAY = 1, IPPROTO_TCP = 6 — disable Nagle for low-latency replies.
    posix.setsockopt(fd, posix.IPPROTO.TCP, 1, &one) catch {};
}

fn setNoSigpipe(fd: posix.socket_t) void {
    if (!@hasDecl(posix.SO, "NOSIGPIPE")) return;
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &std.mem.toBytes(@as(c_int, 1))) catch {};
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "parseIpv4 takes a dotted quad and nothing else" {
    try testing.expectEqual(@as(u32, @bitCast([4]u8{ 127, 0, 0, 1 })), try parseIpv4("127.0.0.1"));
    try testing.expectEqual(@as(u32, 0), try parseIpv4("0.0.0.0"));
    // Listening on every interface is never the answer to an address not understood.
    for ([_][]const u8{ "", "localhost", "::1", "1.2.3", "1.2.3.4.5", "999.0.0.0", "+1.2.3.4", "1_0.2.3.4", "1..2.3" }) |h|
        try testing.expectError(error.InvalidHost, parseIpv4(h));
    var server = Server.init(.{ .host = "localhost", .port = 0, .workers = 1 }, testHandler);
    try testing.expectError(error.InvalidHost, server.run());
}

test "ConnPool enforces max_connections and reuses freed conns" {
    var pool = ConnPool{ .allocator = testing.allocator, .max = 2 };
    defer {
        var it = pool.free;
        while (it) |conn| {
            const nx = conn.next_free;
            testing.allocator.destroy(conn);
            it = nx;
        }
    }

    const a = try pool.acquire();
    const b = try pool.acquire();
    try testing.expectEqual(@as(usize, 2), pool.live_count);
    try testing.expectError(error.TooManyConnections, pool.acquire()); // at cap

    pool.release(a);
    try testing.expectEqual(@as(usize, 1), pool.live_count);
    const reused = try pool.acquire();
    try testing.expectEqual(a, reused); // came off the freelist, not a fresh alloc
    try testing.expectEqual(@as(usize, 2), pool.live_count);

    pool.release(b);
    pool.release(reused);
    try testing.expectEqual(@as(usize, 0), pool.live_count);
}

fn testHandler(req: *const http.Request, res: *http.Response) void {
    if (req.pathEquals("/ok")) res.text("hello") else res.notFound();
}

fn loopbackAddr(port: u16) c.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };
}

fn getFreePort() !u16 {
    const fd_raw = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd_raw < 0) return error.SocketFailed;
    const fd: posix.socket_t = @intCast(fd_raw);
    defer _ = c.close(fd);

    const one = std.mem.toBytes(@as(c_int, 1));
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one) catch {};

    var addr = loopbackAddr(0); // port 0 → kernel assigns an ephemeral port
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
    var slen: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&addr), &slen) < 0) return error.GetsocknameFailed;
    return std.mem.bigToNative(u16, addr.port);
}

fn sleepMs(ms: u64) void {
    var req = c.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    var rem: c.timespec = undefined;
    _ = c.nanosleep(&req, &rem);
}

fn connectWithRetry(port: u16) !posix.socket_t {
    var addr = loopbackAddr(port);
    var attempt: usize = 0;
    while (attempt < 200) : (attempt += 1) {
        const fd_raw = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd_raw < 0) return error.SocketFailed;
        const fd: posix.socket_t = @intCast(fd_raw);
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) == 0) {
            // 2s receive timeout so a wedged read can never hang the test.
            const tv = posix.timeval{ .sec = 2, .usec = 0 };
            posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
            return fd;
        }
        _ = c.close(fd);
        sleepMs(5);
    }
    return error.ConnectFailed;
}

fn writeAll(fd: posix.socket_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const w = c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (w <= 0) return; // peer may have closed (e.g. after a 431)
        off += @intCast(w);
    }
}

fn readResponse(fd: posix.socket_t, buf: []u8) usize {
    var total: usize = 0;
    var tries: usize = 0;
    while (tries < 10 and total < buf.len) : (tries += 1) {
        const r = c.read(fd, buf[total..].ptr, buf.len - total);
        if (r <= 0) break;
        total += @intCast(r);
        if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") != null) break; // head complete
    }
    return total;
}

test "loopback integration: 200 + keep-alive, pipelined follow-up, 431 on oversized head" {
    const port = getFreePort() catch return error.SkipZigTest;
    var server = Server.init(.{
        .host = "127.0.0.1",
        .port = port,
        .workers = 1,
        .idle_timeout_ms = 0, // disable the sweep so a slow test step can't be reaped
    }, testHandler);

    const th = std.Thread.spawn(.{}, Server.run, .{&server}) catch return error.SkipZigTest;
    defer {
        server.stop();
        th.join();
    }

    var buf: [1024]u8 = undefined;

    // 1) GET /ok → 200, body "hello", keep-alive.
    const fd = connectWithRetry(port) catch return error.SkipZigTest;
    defer _ = c.close(fd);
    writeAll(fd, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
    const n1 = readResponse(fd, &buf);
    try testing.expect(std.mem.indexOf(u8, buf[0..n1], "200 OK") != null);
    try testing.expect(std.mem.indexOf(u8, buf[0..n1], "hello") != null);
    try testing.expect(std.mem.indexOf(u8, buf[0..n1], "keep-alive") != null);

    // 2) Second request on the SAME connection (keep-alive path) → 404.
    writeAll(fd, "GET /nope HTTP/1.1\r\nHost: x\r\n\r\n");
    const n2 = readResponse(fd, &buf);
    try testing.expect(std.mem.indexOf(u8, buf[0..n2], "404") != null);

    // 3) Oversized header block (> READ_CAP, no terminator) → 431, not a spin.
    const fd2 = connectWithRetry(port) catch return error.SkipZigTest;
    defer _ = c.close(fd2);
    var pad: [READ_CAP + 512]u8 = undefined;
    @memset(&pad, 'A'); // never contains "\r\n\r\n"
    writeAll(fd2, &pad);
    const n3 = readResponse(fd2, &buf);
    try testing.expect(std.mem.indexOf(u8, buf[0..n3], "431") != null);
}

/// A server on a thread, for as long as the test runs.
const Running = struct {
    server: Server,
    thread: std.Thread,
    port: u16,

    fn start(self: *Running, idle_timeout_ms: u32) !void {
        self.port = try getFreePort();
        self.server = Server.init(.{ .host = "127.0.0.1", .port = self.port, .workers = 1, .idle_timeout_ms = idle_timeout_ms }, testHandler);
        self.thread = try std.Thread.spawn(.{}, runServer, .{&self.server});
    }
    fn runServer(s: *Server) void {
        s.run() catch |e| std.debug.print("server: {s}\n", .{@errorName(e)});
    }
    fn stop(self: *Running) void {
        self.server.stop();
        self.thread.join();
    }
};

/// Everything until the server closes; null if it had not after two seconds (`connectWithRetry`).
fn readToEnd(fd: posix.socket_t, buf: []u8) ?[]u8 {
    var n: usize = 0;
    while (true) {
        const r = c.read(fd, buf[n..].ptr, buf.len - n);
        if (r < 0) return null;
        if (r == 0) return buf[0..n];
        n += @intCast(r);
    }
}

test "a client that sends all it has and half-closes is answered, then the connection ends" {
    var s: Running = undefined;
    try s.start(0);
    defer s.stop();
    const fd = try connectWithRetry(s.port);
    defer _ = c.close(fd);
    writeAll(fd, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\nHEAD /ok HTTP/1.1\r\nHost: x\r\n\r\n");
    _ = c.shutdown(fd, c.SHUT.WR);
    var buf: [1024]u8 = undefined;
    const got = readToEnd(fd, &buf) orelse return error.StillOpen;
    // "hello" once: the answer to HEAD ends with its head.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, got, "HTTP/1.1 200 OK\r\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "hello"));
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n"));
}

test "100 Continue is sent once, before the content, and not for content that will be refused" {
    var s: Running = undefined;
    try s.start(0);
    defer s.stop();
    var buf: [1024]u8 = undefined;
    const fd = try connectWithRetry(s.port);
    defer _ = c.close(fd);
    writeAll(fd, "PUT /ok HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 4\r\nConnection: close\r\n\r\n");
    try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", buf[0..readResponse(fd, &buf)]);
    writeAll(fd, "ab");
    sleepMs(20);
    writeAll(fd, "cd");
    const got = readToEnd(fd, &buf) orelse return error.StillOpen;
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK\r\n"));

    const big = try connectWithRetry(s.port);
    defer _ = c.close(big);
    writeAll(big, "PUT /ok HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 99999\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, buf[0..readResponse(big, &buf)], "HTTP/1.1 413 "));
}

test "a request that keeps arriving slowly is cut off; a connection that is used is not" {
    var s: Running = undefined;
    try s.start(300);
    defer s.stop();
    const slow = try connectWithRetry(s.port);
    defer _ = c.close(slow);
    const busy = try connectWithRetry(s.port);
    defer _ = c.close(busy);
    var buf: [1024]u8 = undefined;
    writeAll(slow, "GET /ok HTTP/1.1\r\nHost: x\r\nX: ");
    for (0..10) |_| { // 1000 ms, never 300 ms without an octet
        sleepMs(100);
        writeAll(slow, "a");
        writeAll(busy, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
        try testing.expect(std.mem.startsWith(u8, buf[0..readResponse(busy, &buf)], "HTTP/1.1 200 "));
    }
    writeAll(slow, "\r\n\r\n");
    try testing.expect(c.read(slow, &buf, buf.len) <= 0);
}

test "the time a connection waited does not count against the request" {
    var s: Running = undefined;
    try s.start(2000);
    defer s.stop();
    const fd = try connectWithRetry(s.port);
    defer _ = c.close(fd);
    var buf: [1024]u8 = undefined;
    for (0..8) |i| { // the request arrives in the second half; other traffic keeps the worker awake
        if (i == 4) writeAll(fd, "GET /ok HTTP/1.1\r\n");
        sleepMs(300);
        const other = try connectWithRetry(s.port);
        defer _ = c.close(other);
        writeAll(other, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
        _ = readResponse(other, &buf);
    }
    writeAll(fd, "Host: x\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, buf[0..readResponse(fd, &buf)], "HTTP/1.1 200 "));
}

test "an error response is followed by a clean end, though the client was still sending" {
    var s: Running = undefined;
    try s.start(0);
    defer s.stop();
    const fd = try connectWithRetry(s.port);
    defer _ = c.close(fd);
    // One write, more than the server's buffer: it answers with input still unread, and
    // closing then would reset the connection.
    const head = "PUT /ok HTTP/1.1\r\nHost: x\r\nContent-Length: 200000\r\n\r\n";
    var request: [60_000]u8 = @splat('z');
    @memcpy(request[0..head.len], head);
    writeAll(fd, &request);
    sleepMs(50);
    _ = c.shutdown(fd, c.SHUT.WR);
    var buf: [1024]u8 = undefined;
    const got = readToEnd(fd, &buf) orelse return error.ConnectionReset;
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 413 "));
}

test "run reports an address that is taken" {
    const port = try getFreePort();
    const fd: posix.socket_t = @intCast(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
    defer _ = c.close(fd);
    var addr = loopbackAddr(port);
    try testing.expectEqual(@as(c_int, 0), c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    try testing.expectEqual(@as(c_int, 0), c.listen(fd, 1));
    var server = Server.init(.{ .host = "127.0.0.1", .port = port, .workers = 2 }, testHandler);
    try testing.expectError(error.BindFailed, server.run());
}

const test_keys = @import("zig_tls_test_keys");

/// Zig's own TLS client over a blocking socket.
const HttpsClient = struct {
    fd: posix.socket_t,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    client: std.crypto.tls.Client,
    bufs: [4][std.crypto.tls.Client.min_buffer_len]u8,

    fn init(self: *HttpsClient, port: u16) !void {
        self.fd = try connectWithRetry(port);
        const stream: std.Io.net.Stream = .{ .socket = .{ .handle = self.fd, .address = .{ .ip4 = .loopback(port) } } };
        self.reader = stream.reader(testing.io, &self.bufs[0]);
        self.writer = stream.writer(testing.io, &self.bufs[1]);
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        tls.system.entropy.fill(&entropy);
        self.client = try .init(&self.reader.interface, &self.writer.interface, .{
            .host = .{ .explicit = "ec.example.test" },
            .ca = .self_signed,
            .write_buffer = &self.bufs[2],
            .read_buffer = &self.bufs[3],
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s },
        });
    }

    fn send(self: *HttpsClient, bytes: []const u8) !void {
        try self.client.writer.writeAll(bytes);
        try self.client.writer.flush();
        try self.writer.interface.flush();
    }

    /// Read a head and a body of `body` bytes; returns both.
    fn receive(self: *HttpsClient, out: []u8, body: usize) ![]u8 {
        var n: usize = 0;
        while (!std.mem.endsWith(u8, out[0..n], "\r\n\r\n")) : (n += 1) out[n] = try self.client.reader.takeByte();
        try self.client.reader.readSliceAll(out[n..][0..body]);
        return out[0 .. n + body];
    }
};

test "HTTPS: verified handshake, keep-alive, pipelining, close_notify, and plain HTTP refused" {
    const gpa = testing.allocator;
    var cred = try tls.Credential.fromPem(gpa, test_keys.p256_cert, test_keys.p256_pkcs8);
    defer cred.deinit(gpa);
    const config: tls.Config = .{ .entropy = tls.system.entropy, .credentials = @as(*const [1]tls.Credential, &cred) };
    const port = try getFreePort();
    var server = Server.init(.{ .host = "127.0.0.1", .port = port, .workers = 1, .idle_timeout_ms = 0, .tls = &config }, testHandler);
    const th = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stop();
        th.join();
    }

    const https = try gpa.create(HttpsClient);
    defer gpa.destroy(https);
    try https.init(port);
    defer _ = c.close(https.fd);
    var buf: [2048]u8 = undefined;
    for (0..3) |_| {
        try https.send("GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
        const res = try https.receive(&buf, 5);
        try testing.expect(std.mem.startsWith(u8, res, "HTTP/1.1 200 OK") and std.mem.endsWith(u8, res, "hello"));
    }
    try https.send("GET /ok HTTP/1.1\r\nHost: x\r\n\r\nGET /ok HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    _ = try https.receive(&buf, 5);
    try testing.expect(std.mem.indexOf(u8, try https.receive(&buf, 5), "close") != null);
    // The client reports a clean end only for a close_notify, never for a bare FIN.
    try testing.expectError(error.EndOfStream, https.client.reader.takeByte());

    const plain = try connectWithRetry(port);
    defer _ = c.close(plain);
    writeAll(plain, "GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
    const n = c.read(plain, &buf, buf.len);
    try testing.expectEqualSlices(u8, &.{ 21, 3, 3, 0, 2, 2, 10 }, buf[0..@intCast(n)]); // unexpected_message
}

test "certificates are replaced under open connections" {
    const gpa = testing.allocator;
    var live: LiveTls = try .init(gpa, .{ .entropy = tls.system.entropy, .credentials = &.{} });
    defer live.deinit();
    const swap = struct {
        fn f(l: *LiveTls, chain: []const u8, key: []const u8, reserved: ?[]const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            errdefer arena.deinit();
            const list = try arena.allocator().alloc(tls.Credential, 1);
            list[0] = try .fromPem(arena.allocator(), chain, key);
            list[0].alpn = reserved;
            try l.replace(arena, list);
        }
    }.f;
    try swap(&live, test_keys.p256_cert, test_keys.p256_pkcs8, null);
    const port = try getFreePort();
    var server = Server.init(.{ .host = "127.0.0.1", .port = port, .workers = 1, .idle_timeout_ms = 0, .live_tls = &live }, testHandler);
    const th = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stop();
        th.join();
    }
    const old = try gpa.create(HttpsClient);
    defer gpa.destroy(old);
    try old.init(port);
    defer _ = c.close(old.fd);
    var buf: [2048]u8 = undefined;
    try old.send("GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
    _ = try old.receive(&buf, 5);

    // The next set has an Ed25519 certificate only, which this client cannot verify, so its
    // failure shows that new connections get the new set.
    try swap(&live, test_keys.ed25519_cert, test_keys.ed25519, null);
    const new = try gpa.create(HttpsClient);
    defer gpa.destroy(new);
    if (new.init(port)) |_| return error.OldCertificateServed else |_| {}
    _ = c.close(new.fd);
    // The connection from before goes on.
    try old.send("GET /ok HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, try old.receive(&buf, 5), "hello"));

    // A tls-alpn-01 check: the handshake completes, a request on it is not answered.
    try swap(&live, test_keys.p256_cert, test_keys.p256_pkcs8, "acme-tls/1");
    const config: tls.ClientConfig = .{
        .entropy = tls.system.entropy,
        .server_name = "ec.example.test",
        .trust = .{ .custom = .{ .verifyFn = acceptAny } },
        .now = 1_800_000_000,
        .alpn = &.{"acme-tls/1"},
    };
    var conn = try tls.ClientConnection.init(gpa, &config, .{});
    defer conn.deinit();
    var socket: tls.system.Socket = .{ .fd = try connectWithRetry(port) };
    defer _ = c.close(socket.fd);
    const s = tls.ClientStream(tls.system.Socket).init(&conn, &socket);
    try s.handshake(null);
    try testing.expectEqualStrings("acme-tls/1", conn.hs.alpn().?);
    s.writeAll("GET /ok HTTP/1.1\r\nHost: x\r\n\r\n") catch {};
    const n = s.read(&buf) catch 0;
    try testing.expectEqual(0, n);
    // Everyone else finds no certificate now, not the challenge's.
    const other = try gpa.create(HttpsClient);
    defer gpa.destroy(other);
    if (other.init(port)) |_| return error.ChallengeCertificateServed else |_| {}
    _ = c.close(other.fd);
}

fn acceptAny(_: ?*anyopaque, _: []const []const u8, _: []const u8, _: i64) tls.trust.Error!void {}
