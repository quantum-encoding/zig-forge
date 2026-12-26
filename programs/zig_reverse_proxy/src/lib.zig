//! An HTTP/1.1 reverse proxy: each request is read whole, checked, and written anew for the
//! backend that its route names; the answer comes back the same way.
//!
//! What a backend gets is never the client's bytes but the proxy's own: one Host, one
//! Content-Length or none, no chunks, no headers that were for one connection. So the two can't
//! disagree about where a request ends.
//!
//! ```zig
//! var server = proxy.ProxyServer.init(allocator, .{ .listen_port = 8080 });
//! defer server.deinit();
//! const api = try server.createPool("api");
//! try api.addBackend(.{ .host = "10.0.0.1", .port = 8001 });
//! try server.getRouter().addPrefix("/api/", api);
//! try server.run();
//! ```

const std = @import("std");
const posix = std.posix;
const c = std.c;

pub const http = @import("http/parser.zig");
pub const net = @import("net.zig");
pub const backend = @import("proxy/backend.zig");
pub const router = @import("proxy/router.zig");
pub const config_file = @import("config.zig");

pub const Method = http.Method;
pub const Request = http.Request;
pub const Response = http.Response;
pub const BackendConfig = backend.BackendConfig;
pub const Backend = backend.Backend;
pub const BackendPool = backend.BackendPool;
pub const Router = router.Router;
pub const Route = router.Route;
pub const RouteTarget = router.RouteTarget;
pub const RouteMatcher = router.RouteMatcher;
pub const PathMatcher = router.PathMatcher;
pub const StaticResponse = router.StaticResponse;
pub const RedirectConfig = router.RedirectConfig;

pub const ProxyConfig = struct {
    /// An IPv4 address.
    listen_addr: []const u8 = "0.0.0.0",
    listen_port: u16 = 8080,
    /// Further clients are turned away. At most `max_slots`. Each has a thread.
    max_connections: u32 = 512,
    /// From one address. A proxy in front of this one is one address.
    max_per_client: u32 = 128,
    /// For a client to send its whole request, and again to take its answer.
    request_timeout_ms: u32 = 30_000,
    /// Of a request line with headers, and of an answer's.
    max_head: usize = 64 << 10,
    /// Of a body, either way. Bodies are held whole.
    max_body: usize = 16 << 20,
    /// Of all that is held at once. Beyond it, 503.
    max_memory: usize = 512 << 20,
};

pub const max_slots = 4096;

/// Not to be moved while it runs.
pub const ProxyServer = struct {
    allocator: std.mem.Allocator,
    config: ProxyConfig,
    router_instance: Router,
    pools: std.StringHashMapUnmanaged(*BackendPool) = .empty,
    budget: net.Budget,
    running: std.atomic.Value(bool) = .init(true),
    listening: std.atomic.Value(u16) = .init(0),
    total_requests: std.atomic.Value(u64) = .init(0),
    active: std.atomic.Value(u32) = .init(0),
    /// Whose connection each is, and 0 if free. Only `run` fills them.
    slots: [max_slots]std.atomic.Value(u32) = @splat(.init(0)),

    pub fn init(allocator: std.mem.Allocator, config: ProxyConfig) ProxyServer {
        return .{
            .allocator = allocator,
            .config = config,
            .router_instance = .init(allocator),
            .budget = .{ .left = .init(config.max_memory) },
        };
    }

    /// After `run` has returned.
    pub fn deinit(self: *ProxyServer) void {
        var it = self.pools.valueIterator();
        while (it.next()) |pool| {
            pool.*.deinit();
            self.allocator.destroy(pool.*);
        }
        self.pools.deinit(self.allocator);
        self.router_instance.deinit();
    }

    /// `name` must outlive the server.
    pub fn createPool(self: *ProxyServer, name: []const u8) !*BackendPool {
        const entry = try self.pools.getOrPut(self.allocator, name);
        if (entry.found_existing) return error.PoolExists;
        errdefer _ = self.pools.remove(name);
        const pool = try self.allocator.create(BackendPool);
        pool.* = .init(self.allocator);
        entry.value_ptr.* = pool;
        return pool;
    }

    pub fn getPool(self: *ProxyServer, name: []const u8) ?*BackendPool {
        return self.pools.get(name);
    }

    pub fn getRouter(self: *ProxyServer) *Router {
        return &self.router_instance;
    }

    /// Until `stop`, and until every connection has ended.
    pub fn run(self: *ProxyServer) !void {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        defer _ = c.close(fd);
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &on, @sizeOf(c_int));
        var addr = try net.parseAddr(self.config.listen_addr, self.config.listen_port);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
        if (c.listen(fd, 128) < 0) return error.ListenFailed;
        // A client that is gone by the time of accept() must not hold it.
        const listener: net.Conn = .init(fd, 0, &self.running);
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(listener.fd, @ptrCast(&addr), &len) == 0) self.listening.store(std.mem.bigToNative(u16, addr.port), .release);

        defer while (self.active.load(.acquire) != 0) {
            _ = net.waitFor(-1, 0, 5);
        };
        while (self.running.load(.acquire)) {
            if (!net.waitFor(fd, posix.POLL.IN, 250)) continue;
            len = @sizeOf(c.sockaddr.in);
            const client = c.accept(fd, @ptrCast(&addr), &len);
            if (client < 0) {
                // Out of descriptors, it would be asked again at once.
                if (posix.errno(client) != .AGAIN) _ = net.waitFor(-1, 0, 5);
                continue;
            }
            const slot = self.freeSlot(addr.addr) orelse {
                _ = c.close(client);
                continue;
            };
            slot.store(addr.addr, .release);
            _ = self.active.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{ .stack_size = 2 << 20 }, serve, .{ self, client, slot }) catch {
                self.ended(client, slot);
                continue;
            };
            thread.detach();
        }
    }

    /// Safe from a signal handler. `run` returns soon after.
    pub fn stop(self: *ProxyServer) void {
        self.running.store(false, .release);
    }

    fn freeSlot(self: *ProxyServer, addr: u32) ?*std.atomic.Value(u32) {
        var free: ?*std.atomic.Value(u32) = null;
        var same: u32 = 0;
        for (self.slots[0..@min(self.config.max_connections, max_slots)]) |*slot| {
            const who = slot.load(.acquire);
            if (who == 0) free = free orelse slot else if (who == addr) same += 1;
        }
        return if (same < self.config.max_per_client) free else null;
    }

    fn ended(self: *ProxyServer, client: posix.socket_t, slot: *std.atomic.Value(u32)) void {
        _ = c.close(client);
        slot.store(0, .release);
        _ = self.active.fetchSub(1, .acq_rel);
    }

    /// One request, one answer.
    fn serve(self: *ProxyServer, fd: posix.socket_t, slot: *std.atomic.Value(u32)) void {
        defer self.ended(fd, slot);
        var client: net.Conn = .init(fd, net.nowMs() + self.config.request_timeout_ms, &self.running);
        var out = self.buffer();
        defer out.deinit();
        var is_head = false;
        self.answer(&client, slot.load(.acquire), &out, &is_head) catch |e| {
            const status: u16 = switch (e) {
                // Nothing, or nothing whole, was asked.
                error.Closed, error.Ended, error.Failed, error.Stopping => return,
                error.Timeout => 408,
                error.BodyTooLarge => 413,
                error.TooLarge, error.TooManyHeaders => 431,
                error.InvalidVersion => 505,
                error.NotAllowed => 405,
                error.UnmetExpectation => 417,
                error.UnsupportedEncoding => 501,
                error.NoRoute => 404,
                error.Busy, error.OutOfMemory, error.NoBackend => 503,
                error.BackendTimeout => 504,
                error.BadGateway => 502,
                else => 400,
            };
            out.list.clearRetainingCapacity();
            simple(&out, status, "") catch return;
        };
        _ = self.total_requests.fetchAdd(1, .monotonic);
        client.deadline = net.nowMs() + self.config.request_timeout_ms;
        client.sendAll(out.list.items) catch return;
        client.linger(2000);
    }

    fn buffer(self: *ProxyServer) net.Buffer {
        return .{ .allocator = self.allocator, .budget = &self.budget };
    }

    fn answer(self: *ProxyServer, client: *net.Conn, from: u32, out: *net.Buffer, is_head: *bool) !void {
        var head = self.buffer();
        defer head.deinit();
        try client.readHead(&head, self.config.max_head);
        const path = try self.allocator.alloc(u8, 2 * head.list.items.len);
        defer self.allocator.free(path);
        const request = try http.parseRequest(head.list.items, path);
        is_head.* = request.method == .HEAD;
        // TRACE gives back headers that a script in a browser must not see.
        if (request.method == .CONNECT or request.method == .TRACE) return error.NotAllowed;
        const target = self.router_instance.getTarget(&request) orelse return error.NoRoute;

        if (request.headers.get("Expect")) |e| {
            if (!std.ascii.eqlIgnoreCase(e, "100-continue")) return error.UnmetExpectation;
            const wanted = request.body != .none and request.version == .http_1_1;
            const fits = request.body != .length or request.body.length <= self.config.max_body;
            if (wanted and fits and client.isEmpty()) try client.sendAll("HTTP/1.1 100 Continue\r\n\r\n");
        }
        var body = self.buffer();
        defer body.deinit();
        client.readBody(request.body, &body, self.config.max_body) catch |e| return if (e == error.TooLarge) error.BodyTooLarge else e;

        switch (target) {
            .static => |s| {
                try writeAll(out, &.{ "HTTP/1.1 ", &status3(s.status), " ", reasonOf(s.status), "\r\nContent-Type: ", s.content_type });
                try endHead(out, s.body.len);
                if (!is_head.*) try writeAll(out, &.{s.body});
            },
            .redirect => |r| try simple(out, if (r.permanent) 301 else 302, r.url),
            .backend => |pool| try self.forward(pool, &request, body.list.items, from, out),
        }
    }

    fn forward(self: *ProxyServer, pool: *BackendPool, request: *const Request, body: []const u8, from: u32, out: *net.Buffer) !void {
        var message = self.buffer();
        defer message.deinit();
        const be = pool.nextBackend() orelse return error.NoBackend;
        try writeRequest(&message, request, body, from, be);

        var conn = be.acquire(&self.running) catch |e| return switch (e) {
            error.TooManyConnections => error.NoBackend,
            error.Timeout => error.BackendTimeout,
            error.Stopping => error.Stopping,
            else => error.BadGateway,
        };
        var keep = false;
        defer be.release(conn.fd, keep);
        keep = self.exchange(&conn, message.list.items, request.method == .HEAD, out) catch |e| return switch (e) {
            error.Timeout => error.BackendTimeout,
            error.Busy, error.OutOfMemory, error.Stopping => |same| same,
            // Its faults are no fault of the client's, whatever their name.
            else => error.BadGateway,
        };
    }

    /// Whether the connection is good for another.
    fn exchange(self: *ProxyServer, conn: *net.Conn, message: []const u8, to_head: bool, out: *net.Buffer) !bool {
        try conn.sendAll(message);
        var head = self.buffer();
        defer head.deinit();
        const response = for (0..8) |_| {
            head.list.clearRetainingCapacity();
            try conn.readHead(&head, self.config.max_head);
            const r = try http.parseResponse(head.list.items, to_head);
            if (r.status >= 200) break r;
            // Nobody asked for another protocol. Other interim answers go no further.
            if (r.status == 101) return error.InvalidResponse;
        } else return error.InvalidResponse;
        var body = self.buffer();
        defer body.deinit();
        try conn.readBody(response.body, &body, self.config.max_body);

        try writeAll(out, &.{ "HTTP/1.1 ", &status3(response.status), " ", response.reason });
        for (response.headers.slice()) |h| {
            if (!http.staysBehind(&response.headers, h.name)) try writeAll(out, &.{ "\r\n", h.name, ": ", h.value });
        }
        if (response.status == 204) {
            try writeAll(out, &.{"\r\nConnection: close\r\n\r\n"});
        } else if (to_head or response.status == 304) {
            // The length of what is not sent, if the backend has said it.
            if (response.headers.get("Content-Length")) |n| try writeAll(out, &.{ "\r\nContent-Length: ", n });
            try writeAll(out, &.{"\r\nConnection: close\r\n\r\n"});
        } else {
            try endHead(out, body.list.items.len);
            try writeAll(out, &.{body.list.items});
        }
        return response.persistent and conn.isEmpty();
    }
};

fn writeAll(out: *net.Buffer, parts: []const []const u8) !void {
    for (parts) |p| try out.append(p, std.math.maxInt(usize));
}

fn endHead(out: *net.Buffer, length: usize) !void {
    var digits: [20]u8 = undefined;
    const n = std.fmt.bufPrint(&digits, "{d}", .{length}) catch return error.OutOfMemory;
    try writeAll(out, &.{ "\r\nContent-Length: ", n, "\r\nConnection: close\r\n\r\n" });
}

fn writeRequest(out: *net.Buffer, request: *const Request, body: []const u8, from: u32, be: *const Backend) !void {
    var buf: [40]u8 = undefined;
    const ip: [4]u8 = @bitCast(from);
    const host = if (request.host.len != 0) request.host else std.fmt.bufPrint(&buf, "{s}:{d}", .{ be.config.host, be.config.port }) catch return error.OutOfMemory;
    try writeAll(out, &.{ request.method_name, " ", request.target, " HTTP/1.1\r\nHost: ", host });
    for (request.headers.slice()) |h| {
        if (http.staysBehind(&request.headers, h.name) or isClientsWord(h.name)) continue;
        try writeAll(out, &.{ "\r\n", h.name, ": ", h.value });
    }
    var address: [16]u8 = undefined;
    const client = std.fmt.bufPrint(&address, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch return error.OutOfMemory;
    try writeAll(out, &.{ "\r\nX-Forwarded-For: ", client, "\r\nX-Forwarded-Proto: http\r\nX-Forwarded-Host: ", host, "\r\nVia: 1.1 edge-proxy" });
    if (request.body != .none) {
        var digits: [20]u8 = undefined;
        try writeAll(out, &.{ "\r\nContent-Length: ", std.fmt.bufPrint(&digits, "{d}", .{body.len}) catch return error.OutOfMemory });
    }
    try writeAll(out, &.{ "\r\n\r\n", body });
}

/// What backends believe a proxy to have said. Names with `_` as well: CGI, WSGI and others
/// make one name of `X_Real_IP` and `X-Real-IP`.
fn isClientsWord(name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, '_') != null) return true;
    if (std.ascii.startsWithIgnoreCase(name, "X-Forwarded-")) return true;
    for ([_][]const u8{ "Forwarded", "X-Real-IP", "X-Client-IP", "True-Client-IP", "X-Original-URL", "X-Rewrite-URL" }) |own| {
        if (std.ascii.eqlIgnoreCase(name, own)) return true;
    }
    return false;
}

/// An answer of the proxy's own, without a body. With a `location` if that isn't empty.
fn simple(out: *net.Buffer, status: u16, location: []const u8) !void {
    try writeAll(out, &.{ "HTTP/1.1 ", &status3(status), " ", reasonOf(status) });
    if (location.len != 0) try writeAll(out, &.{ "\r\nLocation: ", location });
    if (status == 405) try writeAll(out, &.{"\r\nAllow: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"});
    try endHead(out, 0);
}

fn status3(status: u16) [3]u8 {
    const s = if (status < 100 or status > 999) 500 else status;
    return .{ '0' + @as(u8, @intCast(s / 100)), '0' + @as(u8, @intCast(s / 10 % 10)), '0' + @as(u8, @intCast(s % 10)) };
}

fn reasonOf(status: u16) []const u8 {
    return @as(std.http.Status, @enumFromInt(status)).phrase() orelse "";
}

// ── Tests ──

const testing = std.testing;

test {
    _ = http;
    _ = net;
    _ = backend;
    _ = router;
    _ = config_file;
}

/// A backend that gives each connection the next of its answers for each read, and keeps what
/// it read; and the proxy before it, with routes `/admin` to nothing and all else to it.
const Rig = struct {
    fd: c.fd_t,
    thread: std.Thread,
    answers: []const []const u8,
    seen: std.ArrayListUnmanaged(u8) = .empty,
    connections: usize = 0,
    server: ProxyServer,
    proxy: std.Thread,

    fn init(r: *Rig, config: ProxyConfig, be: BackendConfig, answers: []const []const u8) !void {
        r.fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        var addr = try net.parseAddr("127.0.0.1", 0);
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.bind(r.fd, @ptrCast(&addr), len) != 0 or c.listen(r.fd, 8) != 0 or c.getsockname(r.fd, @ptrCast(&addr), &len) != 0) return error.BindFailed;
        r.answers = answers;
        r.seen = .empty;
        r.connections = 0;
        var own = config;
        own.listen_addr = "127.0.0.1";
        own.listen_port = 0;
        r.server = .init(testing.allocator, own);
        const pool = try r.server.createPool("a");
        var to = be;
        to.port = std.mem.bigToNative(u16, addr.port);
        try pool.addBackend(to);
        try r.server.getRouter().addRoute(.{ .name = "admin", .matcher = .{ .path = .{ .pattern = "/admin" }, .priority = 200 }, .target = .{ .static = .{ .status = 403, .body = "no" } } });
        try r.server.getRouter().addRoute(.{ .name = "old", .matcher = .{ .path = .{ .pattern = "/old", .match_type = .exact }, .priority = 200 }, .target = .{ .redirect = .{ .url = "/new" } } });
        r.server.getRouter().setDefault(pool);
        r.thread = try std.Thread.spawn(.{}, play, .{r});
        r.proxy = try std.Thread.spawn(.{}, runProxy, .{&r.server});
        while (r.server.listening.load(.acquire) == 0) _ = net.waitFor(-1, 0, 1);
    }

    fn runProxy(server: *ProxyServer) void {
        server.run() catch |e| std.debug.panic("{t}", .{e});
    }

    fn deinit(r: *Rig) void {
        r.server.stop();
        r.proxy.join();
        const left = r.server.budget.left.load(.monotonic);
        const all = r.server.config.max_memory;
        r.server.deinit();
        _ = c.shutdown(r.fd, c.SHUT.RDWR);
        if (!is_linux) wake(r.fd);
        r.thread.join();
        _ = c.close(r.fd);
        r.seen.deinit(testing.allocator);
        testing.expectEqual(all, left) catch @panic("a buffer was not given back");
    }

    const is_linux = @import("builtin").os.tag == .linux;

    /// Elsewhere accept() doesn't end with shutdown().
    fn wake(fd: c.fd_t) void {
        var addr: c.sockaddr.in = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        _ = c.getsockname(fd, @ptrCast(&addr), &len);
        const s = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        _ = c.connect(s, @ptrCast(&addr), len);
        _ = c.close(s);
    }

    fn play(r: *Rig) void {
        var next: usize = 0;
        while (next < r.answers.len) {
            const client = c.accept(r.fd, null, null);
            if (client < 0) return;
            defer _ = c.close(client);
            r.connections += 1;
            var buf: [4096]u8 = undefined;
            while (next < r.answers.len) {
                const n = c.recv(client, &buf, buf.len, 0);
                if (n <= 0) break;
                r.seen.appendSlice(testing.allocator, buf[0..@intCast(n)]) catch return;
                const text = r.answers[next];
                next += 1;
                if (text.len == 0) {
                    _ = net.waitFor(client, posix.POLL.IN, 5000);
                    break;
                }
                _ = c.send(client, text.ptr, text.len, if (is_linux) c.MSG.NOSIGNAL else 0);
                // An answer that ends with the connection, said or not.
                if (std.mem.startsWith(u8, text, "HTTP/1.0") or std.mem.startsWith(u8, text, "HTTP/1.1 299")) break;
            }
        }
    }

    fn connect(r: *Rig) !c.fd_t {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        const addr = try net.parseAddr("127.0.0.1", r.server.listening.load(.acquire));
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.ConnectFailed;
        return fd;
    }

    /// Sends, and reads to the end.
    fn ask(r: *Rig, request: []const u8, out: []u8) ![]const u8 {
        const fd = try r.connect();
        defer _ = c.close(fd);
        if (c.send(fd, request.ptr, request.len, 0) != request.len) return error.SendFailed;
        return readAll(fd, out);
    }

    fn readAll(fd: c.fd_t, out: []u8) ![]const u8 {
        var len: usize = 0;
        while (true) {
            if (!net.waitFor(fd, posix.POLL.IN, 8000)) return error.NoAnswer;
            const n = c.recv(fd, out[len..].ptr, out.len - len, 0);
            if (n <= 0) return out[0..len];
            len += @intCast(n);
        }
    }
};

const ok_answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

test "a request is written anew" {
    var r: Rig = undefined;
    try r.init(.{}, .{ .host = "127.0.0.1", .port = 0 }, &.{"HTTP/1.1 201 Is Made\r\nConnection: X-Hop\r\nX-Hop: 1\r\nX-End: 1\r\nTransfer-Encoding: chunked\r\nTrailer: T\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\nT: 1\r\n\r\n"});
    defer r.deinit();
    var buf: [1024]u8 = undefined;
    const got = try r.ask("PoST /a?b HTTP/1.1\r\nHost: Name:80\r\nX: 1\r\nConnection: close, Y\r\nY: 2\r\nX-Forwarded-For: 1.1.1.1\r\nx_real_ip: 1.1.1.1\r\nX-Real-IP: 1.1.1.1\r\nForwarded: for=1.1.1.1\r\nUpgrade: h2c\r\nTE: trailers\r\nTransfer-Encoding: chunked\r\n\r\n2;x\r\nhi\r\n1\r\n!\r\n0\r\nZ: 1\r\n\r\n", &buf);
    try testing.expectEqualStrings("HTTP/1.1 201 Is Made\r\nX-End: 1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", got);
    try testing.expectEqualStrings("PoST /a?b HTTP/1.1\r\nHost: Name:80\r\nX: 1\r\nX-Forwarded-For: 127.0.0.1\r\nX-Forwarded-Proto: http\r\nX-Forwarded-Host: Name:80\r\nVia: 1.1 edge-proxy\r\nContent-Length: 3\r\n\r\nhi!", r.seen.items);
}

test "connections to a backend are kept while they are clean" {
    var r: Rig = undefined;
    try r.init(.{}, .{ .host = "127.0.0.1", .port = 0 }, &.{
        ok_answer,
        ok_answer,
        // More than was asked for: not the next client's.
        ok_answer ++ "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nevil",
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.0 200 OK\r\n\r\nto the end",
        "HTTP/1.1 299 Bye\r\nContent-Length: 1\r\n\r\nx",
        ok_answer,
    });
    defer r.deinit();
    const get = "GET / HTTP/1.1\r\nHost: a\r\n\r\n";
    const ends = [_][]const u8{ "\r\n\r\nok", "\r\n\r\nok", "\r\n\r\nok", "204 No Content\r\nConnection: close\r\n\r\n", "Content-Length: 0\r\nConnection: close\r\n\r\n", "Content-Length: 10\r\nConnection: close\r\n\r\nto the end", "\r\n\r\nx", "\r\n\r\nok" };
    const connections = [_]usize{ 1, 1, 1, 2, 2, 3, 4, 5 };
    for (ends, connections) |end, n| {
        var buf: [1024]u8 = undefined;
        const got = try r.ask(get, &buf);
        errdefer std.debug.print("{s}\n", .{got});
        try testing.expect(std.mem.endsWith(u8, got, end));
        try testing.expectEqual(n, r.connections);
        // For the end of a connection to arrive.
        _ = net.waitFor(-1, 0, 20);
    }
}

test "the proxy's own answers" {
    var r: Rig = undefined;
    try r.init(.{ .max_head = 1024, .max_body = 100, .max_memory = 1 << 20 }, .{ .host = "127.0.0.1", .port = 0 }, &.{});
    defer r.deinit();
    const host = " HTTP/1.1\r\nHost: a\r\n";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET /admin" ++ host ++ "\r\n", "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno" },
        .{ "HEAD /admin" ++ host ++ "\r\n", "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\n" },
        .{ "GET //%61dmin" ++ host ++ "\r\n", "HTTP/1.1 403 " },
        .{ "GET /x/../admin" ++ host ++ "\r\n", "HTTP/1.1 400 " },
        .{ "GET /old?x" ++ host ++ "\r\n", "HTTP/1.1 302 Found\r\nLocation: /new\r\nContent-Length: 0\r\n" },
        .{ "TRACE /" ++ host ++ "\r\n", "HTTP/1.1 405 " },
        .{ "GET / HTTP/3.0\r\n\r\n", "HTTP/1.1 505 " },
        .{ "GET /" ++ host ++ "X: " ++ @as([1024]u8, @splat('x')) ++ "\r\n\r\n", "HTTP/1.1 431 " },
        .{ "POST /" ++ host ++ "Content-Length: 101\r\n\r\n", "HTTP/1.1 413 " },
        .{ "POST /" ++ host ++ "Expect: 100-continue\r\nContent-Length: 101\r\n\r\n", "HTTP/1.1 413 " },
        .{ "POST /" ++ host ++ "Transfer-Encoding: chunked\r\n\r\n65\r\n", "HTTP/1.1 413 " },
        .{ "POST /" ++ host ++ "Transfer-Encoding: gzip\r\n\r\n", "HTTP/1.1 501 " },
        .{ "POST /" ++ host ++ "Expect: x\r\n\r\n", "HTTP/1.1 417 " },
        .{ "POST /admin" ++ host ++ "Expect: 100-continue\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 403 " },
    };
    for (cases) |case| {
        var buf: [1024]u8 = undefined;
        const got = try r.ask(case[0], &buf);
        errdefer std.debug.print("{s}\n{s}\n", .{ case[0], got });
        try testing.expect(std.mem.startsWith(u8, got, case[1]));
        if (std.mem.startsWith(u8, case[0], "HEAD")) try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n"));
    }
    try testing.expectEqual(0, r.seen.items.len);
}

test "backends that answer wrongly, late or not at all" {
    var r: Rig = undefined;
    try r.init(.{}, .{ .host = "127.0.0.1", .port = 0, .request_timeout_ms = 300 }, &.{
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\n\r\n",
        "HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhell",
        "",
    });
    defer r.deinit();
    for ([_][]const u8{ "HTTP/1.1 502 ", "HTTP/1.1 502 ", "HTTP/1.1 502 ", "HTTP/1.1 504 " }) |want| {
        var buf: [1024]u8 = undefined;
        const got = try r.ask("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &buf);
        errdefer std.debug.print("{s}\n", .{got});
        try testing.expect(std.mem.startsWith(u8, got, want));
    }
}

test "slow clients hold neither the others nor their place" {
    var r: Rig = undefined;
    try r.init(.{ .request_timeout_ms = 400, .max_per_client = 2 }, .{ .host = "127.0.0.1", .port = 0 }, &.{ok_answer});
    defer r.deinit();
    const slow = try r.connect();
    defer _ = c.close(slow);
    _ = c.send(slow, "GET / HT", 8, 0);
    var buf: [1024]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try r.ask("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &buf), "ok"));
    while (r.server.active.load(.acquire) > 1) _ = net.waitFor(-1, 0, 1);
    const second = try r.connect();
    defer _ = c.close(second);
    const third = try r.connect();
    defer _ = c.close(third);
    const began = net.nowMs();
    try testing.expectEqual(0, (try Rig.readAll(third, &buf)).len);
    try testing.expect(net.nowMs() - began < 200);
    try testing.expect(std.mem.startsWith(u8, try Rig.readAll(slow, &buf), "HTTP/1.1 408 "));
}

test "a pool has a name of its own" {
    var server: ProxyServer = .init(testing.allocator, .{});
    defer server.deinit();
    _ = try server.createPool("a");
    try testing.expectError(error.PoolExists, server.createPool("a"));
}
