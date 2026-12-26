//! NATS Server
//!
//! `receive` and `sweep` are the protocol and touch no socket; `run` joins them to a poll loop
//! over std.c sockets (Linux, macOS, BSD).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const connection_mod = @import("connection.zig");
const router_mod = @import("router.zig");
const subject_mod = @import("subject.zig");
const jetstream_mod = @import("jetstream.zig");
const js_api_mod = @import("js_api.zig");
const consumer_mod = @import("consumer.zig");
const stream_mod = @import("stream.zig");
const posix = std.posix;
const ClientConnection = connection_mod.ClientConnection;

const is_linux = builtin.os.tag == .linux;

pub const ServerConfig = struct {
    port: u16 = 4222,
    /// An IPv4 address of this machine; 0.0.0.0 is all of them.
    host: []const u8 = "0.0.0.0",
    max_payload: usize = 1024 * 1024, // 1 MB
    max_control_line: usize = 4096,
    max_connections: usize = 1024,
    /// What may wait for one connection, and for all.
    max_pending_bytes: usize = 64 * 1024 * 1024, // 64 MB
    max_total_pending_bytes: usize = 1024 * 1024 * 1024,
    subscriptions: router_mod.Limits = .{},
    /// For CONNECT to come, when there is something to check.
    auth_timeout_ms: i64 = 2000,
    ping_interval_ms: i64 = 120_000,
    max_pings_out: u32 = 2,
    auth_token: ?[]const u8 = null,
    auth_user: ?[]const u8 = null,
    auth_pass: ?[]const u8 = null,
    server_name: []const u8 = "zats",
};

/// How long what is left is offered to a connection that ends.
const closing_ms = 1000;
const read_size = 64 * 1024;
/// Messages for one request, or one push.
const max_batch = 256;

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const Published = struct {
    subject: []const u8,
    reply_to: ?[]const u8,
    headers: ?[]const u8,
    payload: []const u8,
};

pub const NatsServer = struct {
    config: ServerConfig,
    listen_fd: posix.socket_t,
    connections: std.AutoArrayHashMapUnmanaged(u64, *ClientConnection),
    router: router_mod.Router,
    allocator: std.mem.Allocator,
    running: std.atomic.Value(bool),
    next_conn_id: u64,
    clock: *const fn () i64 = monotonicMs,

    // JetStream
    jetstream: ?*jetstream_mod.JetStream,
    js_api: ?js_api_mod.JsApiHandler,

    // Stats
    total_connections: u64,
    total_messages: u64,
    total_bytes: u64,

    /// Queued since `shed` last looked.
    unmeasured: usize = 0,

    pub fn init(allocator: std.mem.Allocator, config: ServerConfig) !NatsServer {
        // Half of a login would let in who knows the name, or everybody.
        if ((config.auth_user == null) != (config.auth_pass == null)) return error.IncompleteAuth;
        if (config.auth_user != null and config.auth_token != null) return error.TwoKindsOfAuth;
        var router = try router_mod.Router.init(allocator);
        router.limits = config.subscriptions;
        return .{
            .config = config,
            .listen_fd = -1,
            .connections = .empty,
            .router = router,
            .allocator = allocator,
            .running = std.atomic.Value(bool).init(false),
            .next_conn_id = 1,
            .jetstream = null,
            .js_api = null,
            .total_connections = 0,
            .total_messages = 0,
            .total_bytes = 0,
        };
    }

    pub fn deinit(self: *NatsServer) void {
        for (self.connections.values()) |conn| self.destroy(conn);
        self.connections.deinit(self.allocator);
        self.router.deinit();
        if (self.jetstream) |js| js.deinit();
        if (self.listen_fd >= 0) _ = std.c.close(self.listen_fd);
    }

    fn destroy(self: *NatsServer, conn: *ClientConnection) void {
        if (conn.fd >= 0) _ = std.c.close(conn.fd);
        conn.deinit();
        self.allocator.destroy(conn);
    }

    /// Enable JetStream on this server.
    pub fn enableJetStream(self: *NatsServer, config: jetstream_mod.JetStreamConfig) !void {
        const js = try jetstream_mod.JetStream.init(self.allocator, config);
        self.jetstream = js;
        self.js_api = js_api_mod.JsApiHandler.init(self.allocator, js);
    }

    /// Bind and listen on the configured address.
    pub fn listen(self: *NatsServer) !void {
        const ip = std.Io.net.Ip4Address.parse(self.config.host, self.config.port) catch return error.InvalidAddress;
        const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketCreationFailed;
        errdefer {
            _ = std.c.close(fd);
            self.listen_fd = -1;
        }
        self.listen_fd = @intCast(fd);

        const enable: c_int = 1;
        _ = std.c.setsockopt(self.listen_fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, std.mem.asBytes(&enable), @sizeOf(c_int));

        const addr = std.c.sockaddr.in{
            .family = std.c.AF.INET,
            .port = std.mem.nativeToBig(u16, self.config.port),
            .addr = @bitCast(ip.bytes),
        };
        if (std.c.bind(self.listen_fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) < 0) return error.BindFailed;
        if (std.c.listen(self.listen_fd, 128) < 0) return error.ListenFailed;
        setNonblocking(self.listen_fd);
    }

    /// Run the server event loop. Blocks until stop() is called.
    pub fn run(self: *NatsServer) !void {
        self.running.store(true, .release);

        var poll_fds: std.ArrayListUnmanaged(PollFd) = .empty;
        defer poll_fds.deinit(self.allocator);
        const buf = try self.allocator.alloc(u8, read_size);
        defer self.allocator.free(buf);
        var maintained_at = self.clock();
        // Without a free descriptor the listener would be ready forever.
        var accept_after: i64 = 0;

        while (self.running.load(.acquire)) {
            poll_fds.clearRetainingCapacity();
            try poll_fds.ensureUnusedCapacity(self.allocator, 1 + self.connections.count());
            try poll_fds.append(self.allocator, .{
                .fd = self.listen_fd,
                .events = if (self.clock() >= accept_after) POLLIN else 0,
                .revents = 0,
            });
            for (self.connections.values()) |conn| try poll_fds.append(self.allocator, .{
                .fd = conn.fd,
                .events = (if (conn.state == .closing) 0 else POLLIN) | (if (conn.pending() > 0) POLLOUT else 0),
                .revents = 0,
            });

            const ready = doPoll(poll_fds.items.ptr, @intCast(poll_fds.items.len), 100);
            const now = self.clock();
            // Neither order nor number of connections changes before `sweep`.
            if (ready > 0) for (poll_fds.items[1..], self.connections.values()) |pfd, conn| {
                if (pfd.revents == 0) continue;
                if (pfd.revents & POLLIN != 0 and conn.state != .closing) {
                    self.handleRead(conn, buf, now);
                } else if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL) != 0) drop(conn);
            };
            for (self.connections.values()) |conn| {
                if (conn.fd >= 0 and conn.pending() > 0) conn.flush() catch drop(conn);
            }
            self.sweep(now);
            if (ready > 0 and poll_fds.items[0].revents & POLLIN != 0) {
                if (!self.acceptNewConnections(now)) accept_after = now + 100;
            }

            if (now - maintained_at >= 1000) {
                maintained_at = now;
                self.tick(stream_mod.getNowNs());
            }
        }
    }

    /// Stop the server.
    pub fn stop(self: *NatsServer) void {
        self.running.store(false, .release);
    }

    /// False when the system has nothing left to accept with.
    fn acceptNewConnections(self: *NatsServer, now: i64) bool {
        for (0..64) |_| {
            const fd = std.c.accept(self.listen_fd, null, null);
            if (fd < 0) return switch (posix.errno(fd)) {
                .AGAIN, .INTR, .CONNABORTED => true,
                else => false,
            };
            setNonblocking(fd);
            connection_mod.refuseSignal(fd);
            _ = self.addConnection(fd, now) catch |err| {
                const text = "-ERR 'maximum connections exceeded'\r\n";
                if (err == error.TooManyConnections) _ = std.c.send(fd, text, text.len, connection_mod.no_signal);
                _ = std.c.close(fd);
                continue;
            };
        }
        return true;
    }

    /// Takes over `fd` unless it fails.
    pub fn addConnection(self: *NatsServer, fd: posix.socket_t, now: i64) !*ClientConnection {
        if (self.connections.count() >= self.config.max_connections) {
            // Who has not logged in makes room for who may.
            const oldest = for (self.connections.values()) |c| {
                if (self.needsAuth() and c.state == .info_sent) break c;
            } else return error.TooManyConnections;
            self.closeConnection(oldest.id);
        }
        try self.connections.ensureUnusedCapacity(self.allocator, 1);
        const conn = try self.allocator.create(ClientConnection);
        errdefer self.allocator.destroy(conn);
        conn.* = .init(self.allocator, fd, self.next_conn_id);
        errdefer conn.deinit();
        conn.max_pending_bytes = self.config.max_pending_bytes;
        conn.opened_at = now;
        conn.heard_at = now;
        conn.limits = .{
            .max_control_line = self.config.max_control_line,
            .max_payload = if (self.needsAuth()) 0 else self.config.max_payload,
        };
        try self.sendInfo(conn);
        self.next_conn_id += 1;
        self.connections.putAssumeCapacity(conn.id, conn);
        self.total_connections += 1;
        return conn;
    }

    fn needsAuth(self: *const NatsServer) bool {
        return self.config.auth_token != null or self.config.auth_user != null;
    }

    fn sendInfo(self: *NatsServer, conn: *ClientConnection) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, .{
            .server_id = "zats_0",
            .server_name = self.config.server_name,
            .version = "1.0.0",
            .proto = 1,
            .max_payload = self.config.max_payload,
            .auth_required = self.needsAuth(),
            .headers = true,
            .jetstream = self.jetstream != null,
            .client_id = conn.id,
        }, .{});
        defer self.allocator.free(json);
        const line = try std.fmt.allocPrint(self.allocator, "INFO {s}\r\n", .{json});
        defer self.allocator.free(line);
        try conn.queueSend(line);
    }

    fn handleRead(self: *NatsServer, conn: *ClientConnection, buf: []u8, now: i64) void {
        const n = std.c.recv(conn.fd, @ptrCast(buf.ptr), buf.len, 0);
        if (n > 0) return self.receive(conn, buf[0..@intCast(n)], now);
        if (n < 0) switch (posix.errno(n)) {
            .AGAIN, .INTR => return,
            else => {},
        };
        drop(conn);
    }

    /// Nothing more can be sent: `sweep` takes it away.
    fn drop(conn: *ClientConnection) void {
        if (conn.fd >= 0) _ = std.c.close(conn.fd);
        conn.fd = -1;
        conn.state = .closing;
        conn.sent(conn.pending());
    }

    /// Everything that follows from what has come from `conn`.
    pub fn receive(self: *NatsServer, conn: *ClientConnection, data: []const u8, now: i64) void {
        if (conn.state == .closing) return;
        conn.heard_at = now;
        conn.pings_unanswered = 0;
        conn.appendRecvData(data) catch return conn.fail("Out Of Memory", now);
        while (conn.state != .closing) {
            const cmd = (conn.nextCommand() catch |err| return conn.fail(self.refusal(conn, err), now)) orelse return;
            self.handleCommand(conn, cmd, now) catch |err| switch (err) {
                error.SlowConsumer => conn.fail("Slow Consumer", now),
                error.OutOfMemory => conn.fail("Out Of Memory", now),
            };
        }
    }

    /// In the words of nats-server.
    fn refusal(self: *NatsServer, conn: *const ClientConnection, err: protocol.ParseError) []const u8 {
        if (conn.state == .info_sent and self.needsAuth()) return "Authorization Violation";
        return switch (err) {
            error.ControlLineTooLong => "maximum control line exceeded",
            error.PayloadTooLarge => "Maximum Payload Violation",
            else => "Unknown Protocol Operation",
        };
    }

    /// Ends what is over: connections that are closed, silent or never logged in.
    pub fn sweep(self: *NatsServer, now: i64) void {
        var i = self.connections.count();
        while (i > 0) {
            i -= 1;
            const conn = self.connections.values()[i];
            switch (conn.state) {
                .closing => if (conn.pending() == 0 or now - conn.closing_at >= closing_ms) {
                    self.closeConnection(conn.id);
                },
                .info_sent, .ready => {
                    if (conn.state == .info_sent and self.needsAuth() and now - conn.opened_at >= self.config.auth_timeout_ms) {
                        conn.fail("Authentication Timeout", now);
                    } else if (now - conn.heard_at >= self.config.ping_interval_ms * (1 + @as(i64, conn.pings_unanswered))) {
                        if (conn.pings_unanswered >= self.config.max_pings_out) {
                            conn.fail("Stale Connection", now);
                        } else {
                            conn.pings_unanswered += 1;
                            conn.queueSend("PING\r\n") catch conn.fail("Slow Consumer", now);
                        }
                    }
                },
            }
        }
    }

    const Fatal = error{ SlowConsumer, OutOfMemory };

    fn ok(conn: *ClientConnection) Fatal!void {
        if (conn.verbose) try conn.queueSend("+OK\r\n");
    }

    fn handleCommand(self: *NatsServer, conn: *ClientConnection, cmd: protocol.Command, now: i64) Fatal!void {
        if (conn.state == .info_sent and self.needsAuth() and cmd != .connect) return conn.fail("Authorization Violation", now);
        switch (cmd) {
            .connect => |c| {
                const options = std.json.parseFromSlice(ConnectOptions, self.allocator, c.json, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last }) catch
                    return conn.fail(if (self.needsAuth()) "Authorization Violation" else "Unknown Protocol Operation", now);
                defer options.deinit();
                if (!self.checkAuth(options.value)) return conn.fail("Authorization Violation", now);
                conn.verbose = options.value.verbose;
                conn.pedantic = options.value.pedantic;
                conn.echo = options.value.echo;
                conn.headers = options.value.headers;
                conn.no_responders = options.value.headers and options.value.no_responders;
                conn.limits.max_payload = self.config.max_payload;
                conn.state = .ready;
                try ok(conn);
            },
            .ping => try conn.queueSend("PONG\r\n"),
            .pong => {},
            .sub => |sub| {
                _ = self.router.subscribe(conn.id, sub.sid, sub.subject, sub.queue_group) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidSubject, error.SubjectTooDeep => return conn.queueSend("-ERR 'Invalid Subject'\r\n"),
                    error.TooManySubscriptions => return conn.queueSend("-ERR 'maximum subscriptions exceeded'\r\n"),
                };
                try ok(conn);
            },
            .unsub => |unsub| {
                if (unsub.max_msgs) |max| {
                    _ = self.router.setMaxMsgs(conn.id, unsub.sid, max);
                } else {
                    _ = self.router.unsubscribe(conn.id, unsub.sid);
                }
                try ok(conn);
            },
            .pub_msg => |m| try self.handlePublish(conn, .{ .subject = m.subject, .reply_to = m.reply_to, .headers = null, .payload = m.payload }),
            .hpub => |m| try self.handlePublish(conn, .{ .subject = m.subject, .reply_to = m.reply_to, .headers = m.headers, .payload = m.payload }),
            // Only a server says these.
            .info, .msg, .hmsg, .ok, .err => conn.fail("Unknown Protocol Operation", now),
        }
    }

    fn handlePublish(self: *NatsServer, conn: *ClientConnection, m: Published) Fatal!void {
        self.total_messages += 1;
        self.total_bytes += m.payload.len + if (m.headers) |h| h.len else 0;
        if (conn.pedantic and !subject_mod.validLiteral(m.subject)) try conn.queueSend("-ERR 'Invalid Publish Subject'\r\n");

        if (self.jetstream) |js| {
            if (startsWith(m.subject, "$JS.ACK.")) {
                if (js.interceptAck(m.subject, m.payload)) if (consumer_mod.parseAckSubject(m.subject)) |meta| {
                    if (js.getConsumer(meta.stream, meta.consumer)) |c| if (c.isPush()) self.push(c);
                };
                return ok(conn);
            }
            if (startsWith(m.subject, "$JS.API.CONSUMER.MSG.NEXT.")) {
                self.handleMsgNext(js, m.subject, m.reply_to, m.payload);
                return ok(conn);
            }
            if (startsWith(m.subject, "$JS.API.")) {
                if (self.js_api.?.handleRequest(m.subject, m.payload)) |response| {
                    defer self.allocator.free(response);
                    if (m.reply_to) |reply_to| self.publishInternal(reply_to, response);
                }
                return ok(conn);
            }
            if (js.streamOf(m.subject)) |stream| {
                if (js.interceptPublish(m.subject, m.reply_to, m.headers, m.payload)) |answer| {
                    defer self.allocator.free(answer);
                    if (m.reply_to) |reply_to| if (!stream.config.no_ack) self.publishInternal(reply_to, answer);
                }
                self.pushFrom(js, stream);
                _ = try self.deliver(m, if (conn.echo) null else conn.id);
                return ok(conn);
            }
        }

        const got = try self.deliver(m, if (conn.echo) null else conn.id);
        if (got == 0 and conn.no_responders) if (m.reply_to) |reply_to| {
            _ = try self.deliver(.{ .subject = reply_to, .reply_to = null, .headers = "NATS/1.0 503\r\n\r\n", .payload = "" }, null);
        };
        try ok(conn);
    }

    /// To every subscriber that is due. Returns how many there were.
    fn deliver(self: *NatsServer, m: Published, skip: ?u64) Fatal!usize {
        var targets = try self.router.routeFrom(m.subject, skip);
        defer self.router.settle(&targets);
        for (targets.items) |target| {
            const conn = self.connections.get(target.conn_id) orelse continue;
            const result = if (m.headers != null and conn.headers)
                conn.queueHmsg(m.subject, target.sid, m.reply_to, m.headers.?, m.payload)
            else
                conn.queueMsg(m.subject, target.sid, m.reply_to, m.payload);
            result catch |err| switch (err) {
                error.SlowConsumer => conn.fail("Slow Consumer", self.clock()),
                error.OutOfMemory => return error.OutOfMemory,
                error.EncodeFailed => {},
            };
        }
        self.shed(targets.items.len * (m.payload.len + m.subject.len + 64));
        return targets.items.len;
    }

    /// When too much waits in all, those for whom most waits go first.
    fn shed(self: *NatsServer, added: usize) void {
        self.unmeasured += added;
        // Measuring looks at every connection.
        if (self.unmeasured < self.config.max_total_pending_bytes / 16) return;
        self.unmeasured = 0;
        while (true) {
            var total: usize = 0;
            var worst: ?*ClientConnection = null;
            for (self.connections.values()) |c| {
                total += c.pending();
                if (c.state != .closing and (worst == null or c.pending() > worst.?.pending())) worst = c;
            }
            if (total <= self.config.max_total_pending_bytes) return;
            (worst orelse return).fail("Slow Consumer", self.clock());
        }
    }

    /// Route a response message to subscribers of the given subject.
    fn publishInternal(self: *NatsServer, subject: []const u8, payload: []const u8) void {
        self.publishInternalWithReply(subject, null, null, payload);
    }

    /// Route a message with optional reply-to and headers to subscribers.
    fn publishInternalWithReply(self: *NatsServer, subject: []const u8, reply_to: ?[]const u8, hdrs: ?[]const u8, payload: []const u8) void {
        const reply = if (reply_to) |r| if (r.len > 0) r else null else null;
        _ = self.deliver(.{ .subject = subject, .reply_to = reply, .headers = hdrs, .payload = payload }, null) catch {};
    }

    /// Whether somebody waits for messages with this subject and nobody of them is behind.
    fn canTake(self: *NatsServer, subject: []const u8) bool {
        var subs: std.ArrayListUnmanaged(*router_mod.Subscription) = .empty;
        defer subs.deinit(self.allocator);
        self.router.trie.match(subject, &subs) catch return false;
        for (subs.items) |sub| {
            const conn = self.connections.get(sub.conn_id) orelse continue;
            if (conn.state == .closing or conn.pending() > conn.max_pending_bytes / 4) return false;
        }
        return subs.items.len > 0;
    }

    /// What `consumer` has, as far as it is taken. The rest comes with the next message, answer
    /// or tick.
    fn push(self: *NatsServer, consumer: *consumer_mod.Consumer) void {
        const subject = consumer.config.deliver_subject.?;
        for (0..max_batch) |_| {
            if (!self.canTake(subject) or !self.sendNext(consumer, subject)) return;
        }
    }

    fn pushFrom(self: *NatsServer, js: *jetstream_mod.JetStream, stream: *const stream_mod.Stream) void {
        if (stream.push_count == 0) return;
        var it = js.consumers.valueIterator();
        while (it.next()) |c| if (c.*.stream == stream and c.*.isPush()) self.push(c.*);
    }

    /// One message, so that no more than one is in memory. False when there is none.
    fn sendNext(self: *NatsServer, consumer: *consumer_mod.Consumer, subject: []const u8) bool {
        var messages = consumer.fetch(1) catch return false;
        defer consumer_mod.freeDeliveredMessages(&messages, self.allocator);
        for (messages.items) |msg| self.publishInternalWithReply(subject, msg.ack_reply, msg.headers, msg.data);
        return messages.items.len > 0;
    }

    /// Ack timeouts, retention, and what is due to consumers that are pushed to.
    pub fn tick(self: *NatsServer, now_ns: i64) void {
        const js = self.jetstream orelse return;
        js.tick(now_ns);
        var it = js.consumers.valueIterator();
        while (it.next()) |c| if (c.*.isPush()) self.push(c.*);
    }

    /// Handle $JS.API.CONSUMER.MSG.NEXT.* pull requests. They do not wait: what there is comes at
    /// once, and a status when that is less than was asked for.
    fn handleMsgNext(self: *NatsServer, js: *jetstream_mod.JetStream, subject: []const u8, reply_to: ?[]const u8, data: []const u8) void {
        const inbox = reply_to orelse return;
        const rest = subject["$JS.API.CONSUMER.MSG.NEXT.".len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return;
        const consumer = js.getConsumer(rest[0..dot], rest[dot + 1 ..]) orelse
            return self.publishInternal(inbox, "{\"error\":{\"code\":404,\"err_code\":10014,\"description\":\"consumer not found\"}}");
        const batch = batchOf(self.allocator, data) orelse return self.publishStatus(inbox, "400 Bad Request");
        if (consumer.isPush()) return self.publishStatus(inbox, "409 Consumer is push based");

        for (0..@min(batch, max_batch)) |i| {
            if (!self.canTake(inbox)) return;
            if (!self.sendNext(consumer, inbox)) return if (i == 0) self.publishStatus(inbox, "404 No Messages") else self.publishStatus(inbox, "408 Request Timeout");
        }
    }

    /// The body is empty, a number, or an object.
    fn batchOf(allocator: std.mem.Allocator, data: []const u8) ?u64 {
        if (data.len == 0) return 1;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return null;
        defer parsed.deinit();
        const n = switch (parsed.value) {
            .object => |o| o.get("batch") orelse return 1,
            else => parsed.value,
        };
        return if (n == .integer and n.integer >= 0) @max(1, @as(u64, @intCast(n.integer))) else null;
    }

    fn publishStatus(self: *NatsServer, subject: []const u8, comptime status: []const u8) void {
        self.publishInternalWithReply(subject, null, "NATS/1.0 " ++ status ++ "\r\n\r\n", "");
    }

    /// Constant-time equality for auth secrets (token / password).
    ///
    /// The length check short-circuits (leaking only the secret's length is
    /// acceptable — see CLAUDE.md EQL-FOR-SECRETS class 3), but once the
    /// lengths match the byte comparison runs over the full length with no
    /// early exit, so it does not leak the position of the first differing
    /// byte via timing. `std.crypto.timing_safe.eql` requires comptime-sized
    /// arrays, which we don't have for variable-length secrets, so we use the
    /// documented constant-time-loop alternative.
    fn secretEql(expected: []const u8, claim: []const u8) bool {
        if (expected.len != claim.len) return false;
        var diff: u8 = 0;
        for (expected, claim) |e, c| {
            diff |= e ^ c;
        }
        return diff == 0;
    }

    const ConnectOptions = struct {
        verbose: bool = false,
        pedantic: bool = false,
        echo: bool = true,
        headers: bool = false,
        no_responders: bool = false,
        auth_token: ?[]const u8 = null,
        user: ?[]const u8 = null,
        pass: ?[]const u8 = null,
    };

    fn checkAuth(self: *const NatsServer, options: ConnectOptions) bool {
        if (self.config.auth_token) |token| return secretEql(token, options.auth_token orelse return false);
        const user = self.config.auth_user orelse return true;
        // Both are compared, so that a known name takes no longer than another.
        const name_ok = secretEql(user, options.user orelse "");
        const pass_ok = secretEql(self.config.auth_pass.?, options.pass orelse "");
        return name_ok and pass_ok;
    }

    fn closeConnection(self: *NatsServer, conn_id: u64) void {
        const conn = (self.connections.fetchOrderedRemove(conn_id) orelse return).value;
        self.router.removeConnection(conn_id);
        self.destroy(conn);
    }

    /// Get current stats.
    pub fn getStats(self: *const NatsServer) Stats {
        return .{
            .connections = self.connections.count(),
            .total_connections = self.total_connections,
            .subscriptions = self.router.subscriptionCount(),
            .total_messages = self.total_messages,
            .total_bytes = self.total_bytes,
        };
    }
};

pub const Stats = struct {
    connections: usize,
    total_connections: u64,
    subscriptions: usize,
    total_messages: u64,
    total_bytes: u64,
};

// --- Cross-platform poll ---

const PollFd = extern struct {
    fd: posix.socket_t,
    events: i16,
    revents: i16,
};

const POLLIN: i16 = 0x0001;
const POLLOUT: i16 = 0x0004;
const POLLERR: i16 = 0x0008;
const POLLHUP: i16 = 0x0010;
const POLLNVAL: i16 = 0x0020;

fn doPoll(fds: [*]PollFd, nfds: u32, timeout_ms: c_int) c_int {
    if (is_linux) {
        const rc = std.os.linux.poll(@ptrCast(fds), nfds, timeout_ms);
        return if (std.os.linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    } else {
        return std.c.poll(@ptrCast(fds), nfds, timeout_ms);
    }
}

fn startsWith(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.mem.eql(u8, haystack[0..prefix.len], prefix);
}

fn setNonblocking(fd: posix.socket_t) void {
    if (is_linux) {
        _ = std.os.linux.fcntl(@intCast(fd), @intCast(std.c.F.SETFL), @as(c_uint, 0o4000));
    } else {
        _ = std.c.fcntl(fd, std.c.F.SETFL, @as(c_uint, 0x0004));
    }
}

// --- Tests ---

const testing = std.testing;

var test_now: i64 = 0;
fn testClock() i64 {
    return test_now;
}

/// A server and what its clients have been sent, without sockets.
const Bench = struct {
    srv: NatsServer,

    fn init(config: ServerConfig) !Bench {
        test_now = 0;
        var srv = try NatsServer.init(testing.allocator, config);
        srv.clock = testClock;
        return .{ .srv = srv };
    }
    fn deinit(b: *Bench) void {
        b.srv.deinit();
    }
    fn client(b: *Bench, connect: []const u8) !*ClientConnection {
        const c = try b.srv.addConnection(-1, test_now);
        c.sent(c.pending());
        if (connect.len > 0) {
            b.say(c, "CONNECT ");
            b.say(c, connect);
            b.say(c, "\r\n");
        }
        return c;
    }
    fn say(b: *Bench, c: *ClientConnection, text: []const u8) void {
        b.srv.receive(c, text, test_now);
    }
    fn expect(_: *Bench, c: *ClientConnection, text: []const u8) !void {
        try testing.expectEqualStrings(text, c.out.items[c.out_start..]);
        c.sent(c.pending());
    }
};

test "server init and deinit" {
    var server = try NatsServer.init(testing.allocator, .{});
    defer server.deinit();
    try testing.expectEqual(4222, server.config.port);
    try testing.expectEqual(0, server.connections.count());
    const stats = server.getStats();
    try testing.expectEqual(0, stats.connections);
    try testing.expectEqual(0, stats.total_messages);
}

test "without its login a connection gets and gives nothing" {
    const refused = "-ERR 'Authorization Violation'\r\n";
    for ([_]ServerConfig{ .{ .auth_token = "s3cret" }, .{ .auth_user = "admin", .auth_pass = "s3cret" } }) |config| {
        var b = try Bench.init(config);
        defer b.deinit();
        const good = if (config.auth_token != null) "{\"auth_token\":\"s3cret\"}" else "{\"user\":\"admin\",\"pass\":\"s3cret\"}";
        const inside = try b.client(good);
        b.say(inside, "SUB > 1\r\n");
        for ([_][]const u8{
            "SUB secret.> 1\r\n",                                   "PUB x 1\r\na\r\n",
            "HPUB x 0 1\r\na\r\n",                                  "PING\r\n",
            "UNSUB 1\r\n",                                          "PUB x 100000\r\n",
            "CONNECT {\"auth_token\":\"wrong!\"}\r\n",              "CONNECT {\"user\":\"admin\"}\r\n",
            "CONNECT {\"user\":\"admin\",\"pass\":\"\"}\r\n",       "CONNECT {}\r\n",
            "CONNECT {\"auth_token\":\"s3cret\r\n",                 "CONNECT \r\n",
            "CONNECT {\"user\":\"other\",\"pass\":\"s3cret\"}\r\n", "BLAH\r\n",
        }) |line| {
            const c = try b.client("");
            b.say(c, line);
            b.say(c, "SUB > 1\r\nPUB x 1\r\na\r\n");
            try b.expect(c, refused);
            try b.expect(inside, "");
        }
        try testing.expectEqual(1, b.srv.router.subscriptionCount());
        const other = try b.client(good);
        b.say(other, "PUB x 1\r\na\r\n");
        try b.expect(inside, "MSG x 1 1\r\na\r\n");
    }
}

test "half a login is refused as configuration" {
    try testing.expectError(error.IncompleteAuth, NatsServer.init(testing.allocator, .{ .auth_user = "a" }));
    try testing.expectError(error.IncompleteAuth, NatsServer.init(testing.allocator, .{ .auth_pass = "a" }));
    try testing.expectError(error.TwoKindsOfAuth, NatsServer.init(testing.allocator, .{ .auth_user = "a", .auth_pass = "b", .auth_token = "c" }));
}

test "a token with characters that JSON escapes" {
    var b = try Bench.init(.{ .auth_token = "a\"b\\c" });
    defer b.deinit();
    const c = try b.client("{\"auth_token\":\"a\\\"b\\u005cc\"}");
    try testing.expectEqual(.ready, c.state);
}

test "who does not log in is timed out, and makes room before" {
    var b = try Bench.init(.{ .auth_token = "s3cret", .max_connections = 3 });
    defer b.deinit();
    const in = try b.client("{\"auth_token\":\"s3cret\"}");
    const silent = (try b.client("")).id;
    _ = try b.client("");
    const late = try b.client("");
    try testing.expectEqual(null, b.srv.connections.get(silent));
    test_now = 1999;
    b.srv.sweep(test_now);
    try b.expect(late, "");
    test_now = 2000;
    b.srv.sweep(test_now);
    try b.expect(late, "-ERR 'Authentication Timeout'\r\n");
    for (b.srv.connections.values()) |c| c.sent(c.pending());
    b.srv.sweep(test_now);
    try testing.expectEqual(1, b.srv.connections.count());
    try testing.expectEqual(.ready, in.state);
    b.say(try b.client(""), "CONNECT {\"auth_token\":\"s3cret\"}\r\n");
    b.say(try b.client(""), "CONNECT {\"auth_token\":\"s3cret\"}\r\n");
    try testing.expectError(error.TooManyConnections, b.srv.addConnection(-1, test_now));
}

test "who no longer answers is asked and then left" {
    var b = try Bench.init(.{});
    defer b.deinit();
    const c = try b.client("{}");
    const d = try b.client("{}");
    for (1..3) |i| {
        test_now = @as(i64, @intCast(i)) * 120_000;
        b.srv.sweep(test_now);
        b.srv.sweep(test_now);
        try b.expect(c, "PING\r\n");
        b.say(d, "PONG\r\n");
    }
    test_now = 360_000;
    b.srv.sweep(test_now);
    try b.expect(c, "-ERR 'Stale Connection'\r\n");
    try testing.expect(d.state == .ready);
}

test "what cannot be understood ends the connection" {
    var b = try Bench.init(.{});
    defer b.deinit();
    for ([_][2][]const u8{
        .{ "BLAH\r\nPING\r\n", "Unknown Protocol Operation" },
        .{ "PUB x 18446744073709551615\r\nhello\r\n", "Unknown Protocol Operation" },
        .{ "MSG x 1 1\r\na\r\n", "Unknown Protocol Operation" },
        .{ "PUB x 1048577\r\n", "Maximum Payload Violation" },
        .{ "HPUB x 12 1048577\r\n", "Maximum Payload Violation" },
        .{ &@as([4098]u8, @splat('P')), "maximum control line exceeded" },
    }) |case| {
        const c = try b.client("{}");
        b.say(c, case[0]);
        var buf: [100]u8 = undefined;
        try b.expect(c, try std.fmt.bufPrint(&buf, "-ERR '{s}'\r\n", .{case[1]}));
        try testing.expectEqual(.closing, c.state);
    }
    b.srv.sweep(0);
    try testing.expectEqual(0, b.srv.connections.count());
}

test "a payload of the greatest size arrives" {
    var b = try Bench.init(.{});
    defer b.deinit();
    const c = try b.client("{}");
    b.say(c, "SUB x 1\r\nPUB x 1048576\r\n");
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    b.say(c, big);
    b.say(c, "\r\n");
    try testing.expectEqual(big.len + "MSG x 1 1048576\r\n\r\n".len, c.pending());
}

test "a slow reader is left, and nobody else" {
    var b = try Bench.init(.{ .max_pending_bytes = 1000 });
    defer b.deinit();
    const slow = try b.client("{}");
    b.say(slow, "SUB > 1\r\n");
    const quick = try b.client("{}");
    b.say(quick, "SUB > 1\r\n");
    const from = try b.client("{}");
    for (0..100) |_| {
        b.say(from, "PUB x 5\r\nhello\r\n");
        try b.expect(quick, "MSG x 1 5\r\nhello\r\n");
        try testing.expect(slow.pending() <= 1000);
    }
    try b.expect(slow, "-ERR 'Slow Consumer'\r\n");
    // Its own questions count too.
    const asks = try b.client("{}");
    for (0..200) |_| b.say(asks, "PING\r\n");
    try b.expect(asks, "-ERR 'Slow Consumer'\r\n");
    b.srv.sweep(0);
    try testing.expectEqual(2, b.srv.connections.count());
    try testing.expectEqual(1, b.srv.router.subscriptionCount());
}

test "when all is too much, who has most waiting goes first" {
    var b = try Bench.init(.{ .max_pending_bytes = 10_000, .max_total_pending_bytes = 16_000 });
    defer b.deinit();
    const from = try b.client("{}");
    const a = try b.client("{}");
    const c = try b.client("{}");
    const little = try b.client("{}");
    b.say(a, "SUB a 1\r\nSUB x 2\r\n");
    b.say(c, "SUB a 1\r\n");
    b.say(little, "SUB b 1\r\n");
    b.say(from, "PUB x 900\r\n" ++ @as([900]u8, @splat('.')) ++ "\r\nPUB b 1\r\n.\r\n");
    for (0..8) |_| b.say(from, "PUB a 1000\r\n" ++ @as([1000]u8, @splat('.')) ++ "\r\n");
    try testing.expectEqual(.closing, a.state);
    for ([_]*ClientConnection{ from, c, little }) |x| try testing.expectEqual(.ready, x.state);
    try b.expect(little, "MSG b 1 1\r\n.\r\n");
}

test "echo, headers and nobody there, as the client asked" {
    var b = try Bench.init(.{});
    defer b.deinit();
    const plain = try b.client("{}");
    const c = try b.client("{\"echo\":false,\"headers\":true,\"no_responders\":true}");
    b.say(plain, "SUB x 1\r\n");
    b.say(c, "SUB x 1\r\nSUB r 2\r\nHPUB x 14 16\r\nNATS/1.0\r\n\r\n..hi\r\n");
    try b.expect(plain, "MSG x 1 2\r\nhi\r\n");
    try b.expect(c, "");
    b.say(plain, "HPUB x 12 14\r\nNATS/1.0\r\n\r\nhi\r\n");
    try b.expect(plain, "MSG x 1 2\r\nhi\r\n");
    try b.expect(c, "HMSG x 1 12 14\r\nNATS/1.0\r\n\r\nhi\r\n");
    b.say(c, "PUB nobody r 1\r\n?\r\n");
    try b.expect(c, "HMSG r 2 16 16\r\nNATS/1.0 503\r\n\r\n\r\n");
}

test "subjects that cannot be are refused" {
    var b = try Bench.init(.{});
    defer b.deinit();
    const c = try b.client("{}");
    b.say(c, "SUB a..b 1\r\n");
    try b.expect(c, "-ERR 'Invalid Subject'\r\n");
    b.say(c, "SUB > 1\r\nPUB a..b 1\r\nx\r\n");
    try b.expect(c, "");
    const p = try b.client("{\"pedantic\":true}");
    b.say(p, "PUB a.* 1\r\nx\r\n");
    try b.expect(p, "-ERR 'Invalid Publish Subject'\r\n");
}

/// Subscribes to its answers and asks.
fn ask(b: *Bench, c: *ClientConnection, subject: []const u8, body: []const u8) !void {
    var buf: [2048]u8 = undefined;
    b.say(c, "SUB r 9\r\n");
    b.say(c, try std.fmt.bufPrint(&buf, "PUB {s} r {d}\r\n{s}\r\n", .{ subject, body.len, body }));
}

fn has(c: *ClientConnection, text: []const u8) !void {
    const all = c.out.items[c.out_start..];
    if (std.mem.indexOf(u8, all, text) == null) {
        std.debug.print("{s}\n", .{all});
        return error.NotThere;
    }
    c.sent(c.pending());
}

fn count(c: *ClientConnection, text: []const u8) usize {
    const n = std.mem.count(u8, c.out.items[c.out_start..], text);
    c.sent(c.pending());
    return n;
}

test "a stream outlives the connection that made it" {
    var b = try Bench.init(.{});
    defer b.deinit();
    try b.srv.enableJetStream(.{});
    const maker = try b.client("{}");
    try ask(&b, maker, "$JS.API.STREAM.CREATE.ORDERS", "{\"subjects\":[\"s.>\"]}");
    try ask(&b, maker, "$JS.API.CONSUMER.CREATE.ORDERS.c", "{\"filter_subject\":\"s.a\",\"durable_name\":\"c\"}");
    maker.fail("", 0);
    maker.sent(maker.pending());
    b.srv.sweep(0);
    const c = try b.client("{}");
    try ask(&b, c, "$JS.API.STREAM.INFO.ORDERS", "");
    try has(c, "\"subjects\":[\"s.>\"]");
    try ask(&b, c, "s.a", "x");
    try b.expect(c, "MSG r 9 27\r\n{\"stream\":\"ORDERS\",\"seq\":1}\r\n");
    try ask(&b, c, "$JS.API.CONSUMER.INFO.ORDERS.c", "");
    try has(c, "\"filter_subject\":\"s.a\"");
    try ask(&b, c, "$JS.API.STREAM.DELETE.ORDERS", "");
    try has(c, "\"success\":true");
}

test "requests with any numbers, and with none" {
    var b = try Bench.init(.{});
    defer b.deinit();
    try b.srv.enableJetStream(.{});
    const c = try b.client("{}");
    for ([_][]const u8{ "{\"max_msgs\":9223372036854775808}", "{\"max_msg_size\":2147483648}", "{\"max_age\":1e99}", "{\"subjects\":\"a\"}", "{\"subjects\":[1]}", "[", "7" }) |body| {
        try ask(&b, c, "$JS.API.STREAM.CREATE.S", body);
        try has(c, "invalid JSON");
    }
    try ask(&b, c, "$JS.API.STREAM.CREATE.S", "{\"name\":\"T\"}");
    try has(c, "does not match");
    try ask(&b, c, "$JS.API.STREAM.CREATE.S", "{\"subjects\":[\"s\"],\"max_age\":9223372036854775807,\"max_bytes\":-5}");
    try has(c, "\"created\"");
    for ([_][]const u8{ "ack_wait", "max_deliver", "max_ack_pending" }) |field| {
        var body: [100]u8 = undefined;
        try ask(&b, c, "$JS.API.CONSUMER.CREATE.S.x", try std.fmt.bufPrint(&body, "{{\"config\":{{\"{s}\":9223372036854775808}}}}", .{field}));
        try has(c, "invalid JSON");
    }
    try ask(&b, c, "$JS.API.CONSUMER.CREATE.S.x", "{\"config\":{\"ack_policy\":\"none\",\"deliver_policy\":\"by_start_sequence\",\"opt_start_seq\":18446744073709551615}}");
    try has(c, "\"ack_policy\":\"none\"");
    for ([_][]const u8{ "-1", "x", "{\"batch\":-5}", "{\"batch\":\"1\"}" }) |body| {
        try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.x", body);
        try b.expect(c, "MSG r 9 0\r\n\r\n");
    }
}

test "a pull gets what was asked for, and is told when there is no more" {
    var b = try Bench.init(.{ .max_pending_bytes = 4000 });
    defer b.deinit();
    try b.srv.enableJetStream(.{});
    const c = try b.client("{\"headers\":true}");
    try ask(&b, c, "$JS.API.STREAM.CREATE.S", "{\"subjects\":[\"s\"]}");
    try ask(&b, c, "$JS.API.CONSUMER.CREATE.S.c", "{}");
    c.sent(c.pending());
    for (0..5) |_| b.say(c, "PUB s 1\r\nx\r\n");
    try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.c", "-1");
    try has(c, "NATS/1.0 400 ");
    try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.c", "3");
    try testing.expectEqual(3, count(c, " $JS.ACK.S.c."));
    try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.c", "{\"batch\":18}");
    try testing.expectEqual(2, std.mem.count(u8, c.out.items[c.out_start..], " $JS.ACK.S.c."));
    try has(c, "NATS/1.0 408 ");
    try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.c", "");
    try has(c, "NATS/1.0 404 ");
    // More than it can take at once is not lost.
    b.say(c, "PUB s 900\r\n" ++ @as([900]u8, @splat('.')) ++ "\r\n");
    for (0..9) |_| b.say(c, "PUB s 900\r\n" ++ @as([900]u8, @splat('.')) ++ "\r\n");
    var got: usize = 0;
    for (0..10) |_| {
        try ask(&b, c, "$JS.API.CONSUMER.MSG.NEXT.S.c", "10");
        try testing.expectEqual(.ready, c.state);
        got += count(c, " $JS.ACK.S.c.");
    }
    try testing.expectEqual(10, got);
}

test "messages are pushed when somebody is there, all of them" {
    var b = try Bench.init(.{ .max_pending_bytes = 4000 });
    defer b.deinit();
    try b.srv.enableJetStream(.{});
    const c = try b.client("{}");
    try ask(&b, c, "$JS.API.STREAM.CREATE.S", "{\"subjects\":[\"s\"]}");
    for (0..100) |_| b.say(c, "PUB s 100\r\n" ++ @as([100]u8, @splat('.')) ++ "\r\n");
    try ask(&b, c, "$JS.API.CONSUMER.CREATE.S.c", "{\"deliver_subject\":\"d\",\"ack_policy\":\"none\"}");
    b.srv.tick(0);
    c.sent(c.pending());
    const d = try b.client("{}");
    b.say(d, "SUB d 1\r\n");
    var got: usize = 0;
    for (0..20) |_| {
        b.srv.tick(0);
        got += count(d, "MSG d 1 100\r\n");
    }
    try testing.expectEqual(100, got);
    try testing.expectEqual(.ready, d.state);
}
