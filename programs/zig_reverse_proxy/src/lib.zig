//! Quantum Reverse Proxy Library
//!
//! High-performance reverse proxy with WASM edge function support.
//!
//! Features:
//! - Zero-allocation HTTP/1.1 parsing
//! - Connection pooling with health checks
//! - Flexible request routing (path, host, method)
//! - WASM edge function execution
//! - Circuit breaker pattern
//! - Round-robin load balancing
//!
//! Usage:
//! ```zig
//! const proxy = @import("proxy");
//!
//! var server = proxy.ProxyServer.init(allocator, .{
//!     .listen_port = 8080,
//! });
//! defer server.deinit();
//!
//! // Add backend pool
//! try server.addBackendPool("api", &.{
//!     .{ .host = "10.0.0.1", .port = 8001 },
//!     .{ .host = "10.0.0.2", .port = 8002 },
//! });
//!
//! // Route requests
//! try server.router.addPrefix("/api/", server.getPool("api"));
//!
//! // Add WASM edge function
//! try server.router.addWasm("/edge/", "functions/handler.wasm");
//!
//! try server.run();
//! ```

const std = @import("std");
const posix = std.posix;
const c = std.c;

// =============================================================================
// HTTP Module
// =============================================================================

pub const http = @import("http/parser.zig");
pub const Method = http.Method;
pub const Version = http.Version;
pub const Header = http.Header;
pub const Request = http.Request;
pub const Response = http.Response;
pub const Parser = http.Parser;
pub const Builder = http.Builder;
pub const ParseError = http.ParseError;

// =============================================================================
// Proxy Module
// =============================================================================

pub const backend = @import("proxy/backend.zig");
pub const BackendConfig = backend.BackendConfig;
pub const Backend = backend.Backend;
pub const BackendPool = backend.BackendPool;
pub const PooledConnection = backend.PooledConnection;
pub const HealthStatus = backend.HealthStatus;
pub const PoolStats = backend.PoolStats;

pub const router = @import("proxy/router.zig");
pub const Router = router.Router;
pub const Route = router.Route;
pub const RouteTarget = router.RouteTarget;
pub const RouteMatcher = router.RouteMatcher;
pub const PathMatcher = router.PathMatcher;
pub const MatchType = router.MatchType;
pub const WasmHandler = router.WasmHandler;
pub const StaticResponse = router.StaticResponse;
pub const RedirectConfig = router.RedirectConfig;

pub const loadbalancer = @import("proxy/loadbalancer.zig");
pub const LoadBalancer = loadbalancer.LoadBalancer;
pub const LoadBalanceStrategy = loadbalancer.Strategy;

// =============================================================================
// Middleware
// =============================================================================

pub const middleware = @import("middleware/chain.zig");
pub const MiddlewareChain = middleware.MiddlewareChain;
pub const Middleware = middleware.Middleware;
pub const MiddlewareContext = middleware.Context;
pub const LoggingMiddleware = middleware.LoggingMiddleware;
pub const CorsMiddleware = middleware.CorsMiddleware;
pub const RateLimitMiddleware = middleware.RateLimitMiddleware;
pub const SecurityHeadersMiddleware = middleware.SecurityHeadersMiddleware;

// =============================================================================
// WASM Edge Functions
// =============================================================================

pub const config_file = @import("config.zig");

pub const edge = @import("wasm/edge.zig");
pub const EdgeConfig = edge.EdgeConfig;
pub const EdgeRequest = edge.EdgeRequest;
pub const EdgeResponse = edge.EdgeResponse;
pub const EdgeHandler = edge.EdgeHandler;
pub const ModuleCache = edge.ModuleCache;

// =============================================================================
// Proxy Server Configuration
// =============================================================================

pub const ProxyConfig = struct {
    /// Listen address
    listen_addr: []const u8 = "0.0.0.0",
    /// Listen port
    listen_port: u16 = 8080,
    /// Enable TLS termination
    tls_enabled: bool = false,
    /// TLS certificate path
    tls_cert: ?[]const u8 = null,
    /// TLS private key path
    tls_key: ?[]const u8 = null,
    /// Maximum concurrent connections
    max_connections: u32 = 10000,
    /// Request timeout (ms)
    request_timeout_ms: u32 = 30000,
    /// Keep-alive timeout (ms)
    keepalive_timeout_ms: u32 = 60000,
    /// Enable access logging
    access_log: bool = true,
    /// Worker thread count (0 = auto)
    worker_threads: u32 = 0,
    /// Request buffer size
    request_buffer_size: u32 = 64 * 1024,
    /// Response buffer size
    response_buffer_size: u32 = 64 * 1024,
    /// Enable WASM edge functions
    wasm_enabled: bool = true,
    /// WASM execution timeout (ms)
    wasm_timeout_ms: u32 = 30000,
    /// WASM memory limit (bytes)
    wasm_memory_limit: u32 = 64 * 1024 * 1024,
};

// =============================================================================
// Proxy Server
// =============================================================================

pub const ProxyServer = struct {
    allocator: std.mem.Allocator,
    config: ProxyConfig,
    router_instance: Router,
    pools: std.StringHashMapUnmanaged(*BackendPool),
    wasm_cache: ModuleCache,
    running: std.atomic.Value(bool),
    listen_socket: ?std.posix.socket_t,

    // Statistics
    total_requests: std.atomic.Value(u64),
    active_connections: std.atomic.Value(u32),
    bytes_received: std.atomic.Value(u64),
    bytes_sent: std.atomic.Value(u64),

    pub fn init(allocator: std.mem.Allocator, config: ProxyConfig) ProxyServer {
        return .{
            .allocator = allocator,
            .config = config,
            .router_instance = Router.init(allocator),
            .pools = .{},
            .wasm_cache = ModuleCache.init(allocator),
            .running = std.atomic.Value(bool).init(false),
            .listen_socket = null,
            .total_requests = std.atomic.Value(u64).init(0),
            .active_connections = std.atomic.Value(u32).init(0),
            .bytes_received = std.atomic.Value(u64).init(0),
            .bytes_sent = std.atomic.Value(u64).init(0),
        };
    }

    pub fn deinit(self: *ProxyServer) void {
        // Close listen socket
        if (self.listen_socket) |sock| {
            _ = std.c.close(sock);
        }

        // Clean up pools
        var iter = self.pools.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.pools.deinit(self.allocator);

        // Clean up router and WASM cache
        self.router_instance.deinit();
        self.wasm_cache.deinit();
    }

    /// Create a backend pool
    pub fn createPool(self: *ProxyServer, name: []const u8) !*BackendPool {
        const pool = try self.allocator.create(BackendPool);
        pool.* = BackendPool.init(self.allocator);
        try self.pools.put(self.allocator, name, pool);
        return pool;
    }

    /// Get a backend pool by name
    pub fn getPool(self: *ProxyServer, name: []const u8) ?*BackendPool {
        return self.pools.get(name);
    }

    /// Get the router
    pub fn getRouter(self: *ProxyServer) *Router {
        return &self.router_instance;
    }

    /// Start the proxy server
    pub fn run(self: *ProxyServer) !void {
        // Create listening socket
        const socket_ret = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (socket_ret < 0) return error.SocketCreateFailed;
        const socket: posix.socket_t = @intCast(socket_ret);
        errdefer _ = std.c.close(socket);

        // Set socket options
        const enable: c_int = 1;
        _ = c.setsockopt(socket, c.SOL.SOCKET, c.SO.REUSEADDR, std.mem.asBytes(&enable), @sizeOf(c_int));

        // Bind
        const addr = try parseListenAddr(self.config.listen_addr, self.config.listen_port);
        if (c.bind(socket, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) {
            return error.BindFailed;
        }

        // Listen
        if (c.listen(socket, 128) < 0) {
            return error.ListenFailed;
        }

        self.listen_socket = socket;
        self.running.store(true, .release);

        // Accept loop
        while (self.running.load(.acquire)) {
            var client_addr: c.sockaddr.in = undefined;
            var addr_len: c.socklen_t = @sizeOf(c.sockaddr.in);

            const client_ret = c.accept(socket, @ptrCast(&client_addr), &addr_len);
            if (client_ret < 0) continue;
            const client: posix.socket_t = @intCast(client_ret);

            // Handle connection (simplified - real impl would use thread pool)
            _ = self.active_connections.fetchAdd(1, .monotonic);
            defer _ = self.active_connections.fetchSub(1, .monotonic);

            self.handleConnection(client) catch |err| {
                std.log.debug("Connection error: {}", .{err});
            };
        }
    }

    /// Stop the proxy server
    pub fn stop(self: *ProxyServer) void {
        self.running.store(false, .release);
        if (self.listen_socket) |sock| {
            _ = std.c.close(sock);
            self.listen_socket = null;
        }
    }

    /// Handle a single client connection
    fn handleConnection(self: *ProxyServer, client_socket: posix.socket_t) !void {
        defer _ = std.c.close(client_socket);

        // Read the full request using a framing-aware read loop so that request
        // bodies larger than a single kernel read (and larger than 64 KiB) are
        // NOT truncated. The message is buffered into a growable heap buffer.
        var request_data = std.ArrayListUnmanaged(u8).empty;
        defer request_data.deinit(self.allocator);

        _ = recvFullMessage(self.allocator, client_socket, &request_data, .request) catch |err| {
            if (err == error.ConnectionClosed) return;
            const status = if (err == error.MessageTooLarge)
                "HTTP/1.1 413 Content Too Large\r\nContent-Length: 0\r\n\r\n"
            else
                "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n";
            _ = c.send(client_socket, status.ptr, status.len, 0);
            return;
        };

        _ = self.bytes_received.fetchAdd(request_data.items.len, .monotonic);
        _ = self.total_requests.fetchAdd(1, .monotonic);

        // Parse request
        var parser_inst = Parser.init(request_data.items);
        const request = parser_inst.parseRequest() catch {
            // Send 400 Bad Request
            const bad_request = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n";
            _ = c.send(client_socket, bad_request.ptr, bad_request.len, 0);
            return;
        };

        // Route request
        const target = self.router_instance.getTarget(&request) orelse {
            // Send 404 Not Found
            const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";
            _ = c.send(client_socket, not_found.ptr, not_found.len, 0);
            return;
        };

        // Backend proxying can produce a response of arbitrary size, so it uses
        // its own framing-aware read loop into a growable buffer. Static /
        // redirect / wasm targets produce small, bounded responses that still
        // fit a fixed stack buffer.
        if (target == .backend) {
            var response_data = std.ArrayListUnmanaged(u8).empty;
            defer response_data.deinit(self.allocator);

            try self.proxyToBackend(target.backend, &request, request_data.items.len, &response_data);

            try sendAll(client_socket, response_data.items);
            _ = self.bytes_sent.fetchAdd(response_data.items.len, .monotonic);
            return;
        }

        var response_buf: [65536]u8 = undefined;
        const response_len = switch (target) {
            .backend => unreachable, // handled above
            .wasm => |wasm| try self.executeEdgeFunction(wasm, &request, &response_buf),
            .static => |static| try self.serveStatic(static, &response_buf),
            .redirect => |redir| try self.serveRedirect(redir, &response_buf),
        };

        // Send response
        _ = c.send(client_socket, response_buf[0..response_len].ptr, response_len, 0);
        _ = self.bytes_sent.fetchAdd(response_len, .monotonic);
    }

    /// Proxy request to backend. Appends the full HTTP response (or an error
    /// response) into `response_data`.
    fn proxyToBackend(self: *ProxyServer, pool: *BackendPool, request: *const Request, request_len: usize, response_data: *std.ArrayListUnmanaged(u8)) !void {
        // Get backend
        const be = pool.nextBackend() orelse {
            return appendErrorResponse(self.allocator, response_data, 503, "Service Unavailable");
        };

        // Get connection from pool
        const conn = be.getConnection() catch {
            be.markFailure();
            return appendErrorResponse(self.allocator, response_data, 502, "Bad Gateway");
        };
        var reusable = false;
        defer be.releaseConnection(conn, reusable);

        // Build forwarded request
        const forward_buf = try self.allocator.alloc(u8, request_len + 4096);
        defer self.allocator.free(forward_buf);
        var builder = Builder.init(forward_buf);
        try builder.writeRequest(request);

        // Send to backend
        const start_time = getTimeNs();
        sendAll(conn.socket, builder.message()) catch {
            be.markFailure();
            return appendErrorResponse(self.allocator, response_data, 502, "Bad Gateway");
        };

        const expect: Expect = if (request.method == .HEAD) .head_response else .response;
        reusable = recvFullMessage(self.allocator, conn.socket, response_data, expect) catch {
            be.markFailure();
            response_data.clearRetainingCapacity();
            return appendErrorResponse(self.allocator, response_data, 502, "Bad Gateway");
        };

        const latency: u64 = (getTimeNs() - start_time) / 1000; // Convert to microseconds
        be.markSuccess(latency);
    }

    /// Execute WASM edge function
    fn executeEdgeFunction(self: *ProxyServer, wasm: WasmHandler, request: *const Request, response_buf: []u8) !usize {
        // Get or load handler
        const handler = self.wasm_cache.getHandler(wasm.module_path, .{
            .max_memory = wasm.memory_limit,
            .timeout_ms = wasm.timeout_ms,
        }) catch {
            return buildErrorResponse(response_buf, 500, "Edge Function Error");
        };

        // Execute
        const edge_response = handler.execute(request) catch {
            return buildErrorResponse(response_buf, 500, "Edge Function Error");
        };

        // Convert to HTTP response
        const http_response = edge_response.toHttpResponse();

        // Build response
        var builder = Builder.init(response_buf);
        try builder.writeResponse(&http_response);

        return builder.pos;
    }

    /// Serve static response
    fn serveStatic(_: *ProxyServer, static: StaticResponse, response_buf: []u8) !usize {
        var builder = Builder.init(response_buf);

        var response = Response{
            .status_code = static.status,
            .reason = statusReason(static.status),
            .header_count = 1,
            .body = static.body,
            .content_length = static.body.len,
        };
        response.headers[0] = .{ .name = "Content-Type", .value = static.content_type };

        try builder.writeResponse(&response);
        return builder.pos;
    }

    /// Serve redirect
    fn serveRedirect(_: *ProxyServer, redir: RedirectConfig, response_buf: []u8) !usize {
        const status: u16 = if (redir.permanent) 301 else 302;
        const reason = if (redir.permanent) "Moved Permanently" else "Found";

        var builder = Builder.init(response_buf);

        var response = Response{
            .status_code = status,
            .reason = reason,
            .header_count = 1,
            .body = "",
        };
        response.headers[0] = .{ .name = "Location", .value = redir.url };

        try builder.writeResponse(&response);
        return builder.pos;
    }

    /// Get server statistics
    pub fn getStats(self: *const ProxyServer) ServerStats {
        return .{
            .total_requests = self.total_requests.load(.monotonic),
            .active_connections = self.active_connections.load(.monotonic),
            .bytes_received = self.bytes_received.load(.monotonic),
            .bytes_sent = self.bytes_sent.load(.monotonic),
        };
    }
};

pub const ServerStats = struct {
    total_requests: u64,
    active_connections: u32,
    bytes_received: u64,
    bytes_sent: u64,
};

// =============================================================================
// Helper Functions
// =============================================================================

/// Upper bound on one buffered HTTP message, headers and body.
const MAX_MESSAGE_BYTES: usize = 16 * 1024 * 1024;

/// Per-syscall receive chunk size.
const RECV_CHUNK_SIZE: usize = 64 * 1024;

const Expect = enum {
    request,
    response,
    /// The answer to HEAD: its framing headers describe a body that does not come.
    head_response,
};

/// Finds where one HTTP message ends in the bytes received so far (RFC 9112 §6.3).
const Framing = struct {
    expect: Expect,
    body: union(enum) {
        headers,
        length: usize,
        chunked,
        until_close,
    } = .headers,
    /// Start of what is not yet accounted for: the headers, the body, or the next chunk.
    pos: usize = 0,
    /// The peer can take another request on the same connection.
    persistent: bool = false,

    /// The message's length, or null while more bytes are needed.
    fn end(self: *Framing, data: []const u8) !?usize {
        while (true) switch (self.body) {
            .headers => {
                const len = std.mem.indexOfPos(u8, data, self.pos, "\r\n\r\n") orelse return null;
                const block = data[self.pos..len];
                self.pos = len + 4;
                try self.readHeaders(block);
            },
            .length => |n| {
                const total = std.math.add(usize, self.pos, n) catch return error.MessageTooLarge;
                if (total > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
                return if (data.len >= total) total else null;
            },
            .chunked => {
                const line_end = std.mem.indexOfPos(u8, data, self.pos, "\r\n") orelse return null;
                const line = data[self.pos..line_end];
                if (http.hasStrayControl(line)) return error.InvalidChunk;
                const digits = std.mem.trimEnd(u8, line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len], " \t");
                const size = http.parseDigits(digits, 16) orelse return error.InvalidChunk;
                if (size > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
                if (size == 0) {
                    // The trailers end with an empty line, which may follow at once.
                    const last = std.mem.indexOfPos(u8, data, line_end, "\r\n\r\n") orelse return null;
                    return last + 4;
                }
                const next = line_end + 2 + size + 2;
                if (data.len < next) return null;
                if (!std.mem.eql(u8, data[next - 2 .. next], "\r\n")) return error.InvalidChunk;
                self.pos = next;
            },
            .until_close => return null,
        };
    }

    fn readHeaders(self: *Framing, block: []const u8) !void {
        var it = std.mem.splitSequence(u8, block, "\r\n");
        const start = it.first();
        if (http.hasStrayControl(start)) return error.InvalidHeader;
        var length: ?usize = null;
        var chunked = false;
        self.persistent = std.mem.startsWith(u8, start, "HTTP/1.1");
        while (it.next()) |line| {
            if (http.hasStrayControl(line)) return error.InvalidHeader;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                const n = http.parseDigits(value, 10) orelse return error.InvalidContentLength;
                if (length != null and length.? != n) return error.InvalidContentLength;
                length = n;
            } else if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                // Whatever else a request says here, the backend may end it elsewhere.
                if (self.expect == .request and (chunked or !std.ascii.eqlIgnoreCase(value, "chunked")))
                    return error.UnsupportedEncoding;
                chunked = http.endsInChunked(value);
            } else if (std.ascii.eqlIgnoreCase(name, "Connection")) {
                if (std.ascii.eqlIgnoreCase(value, "close")) self.persistent = false;
            }
        }
        const status = if (self.expect == .request) "" else blk: {
            var parts = std.mem.tokenizeScalar(u8, start, ' ');
            _ = parts.next();
            break :blk parts.next() orelse return error.InvalidResponse;
        };
        // An interim answer: the real one follows it.
        if (status.len == 3 and status[0] == '1' and !std.mem.eql(u8, status, "101")) return;

        const bodiless = self.expect == .head_response or
            std.mem.eql(u8, status, "101") or std.mem.eql(u8, status, "204") or std.mem.eql(u8, status, "304");
        self.body = if (bodiless)
            .{ .length = 0 }
        else if (chunked)
            .chunked
        else if (length) |n|
            .{ .length = n }
        else if (self.expect == .request)
            .{ .length = 0 }
        else
            .until_close;
        if (self.body == .until_close) self.persistent = false;
    }
};

/// Reads one complete HTTP message from `socket` into `out`. Nothing at all is
/// `error.ConnectionClosed`, a part of one `error.TruncatedMessage`. Returns whether the
/// peer can take another request on this connection.
fn recvFullMessage(
    allocator: std.mem.Allocator,
    socket: posix.socket_t,
    out: *std.ArrayListUnmanaged(u8),
    expect: Expect,
) !bool {
    var chunk: [RECV_CHUNK_SIZE]u8 = undefined;
    var framing: Framing = .{ .expect = expect };

    while (true) {
        const r = c.recv(socket, &chunk, chunk.len, 0);
        if (r < 0) {
            if (c.errno(r) == .INTR) continue;
            return error.RecvFailed;
        }
        if (r == 0) {
            if (framing.body == .until_close) return false;
            return if (out.items.len == 0) error.ConnectionClosed else error.TruncatedMessage;
        }
        const n: usize = @intCast(r);
        if (out.items.len + n > MAX_MESSAGE_BYTES) return error.MessageTooLarge;
        try out.appendSlice(allocator, chunk[0..n]);

        if (try framing.end(out.items)) |len| {
            const exact = out.items.len == len;
            out.shrinkRetainingCapacity(len);
            return framing.persistent and exact;
        }
    }
}

fn sendAll(socket: posix.socket_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.send(socket, rest.ptr, rest.len, 0);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) return error.SendFailed;
        rest = rest[@intCast(n)..];
    }
}

/// Append a synthetic error response into a growable buffer.
fn appendErrorResponse(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), status: u16, reason: []const u8) !void {
    var buf: [256]u8 = undefined;
    const len = buildErrorResponse(&buf, status, reason);
    try out.appendSlice(allocator, buf[0..len]);
}

/// Get current time in nanoseconds using clock_gettime
fn getTimeNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn parseListenAddr(addr_str: []const u8, port: u16) !c.sockaddr.in {
    var ip: [4]u8 = undefined;
    var iter = std.mem.splitScalar(u8, addr_str, '.');
    var i: usize = 0;

    while (iter.next()) |part| : (i += 1) {
        if (i >= 4) return error.InvalidAddress;
        ip[i] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidAddress;
    }
    if (i != 4) return error.InvalidAddress;

    return c.sockaddr.in{
        .family = c.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, @as(u32, ip[0]) << 24 | @as(u32, ip[1]) << 16 | @as(u32, ip[2]) << 8 | @as(u32, ip[3])),
    };
}

fn buildErrorResponse(buf: []u8, status: u16, reason: []const u8) usize {
    var builder = Builder.init(buf);

    var response = Response{
        .status_code = status,
        .reason = reason,
        .header_count = 1,
        .body = "",
    };
    response.headers[0] = .{ .name = "Content-Length", .value = "0" };

    builder.writeResponse(&response) catch return 0;
    return builder.pos;
}

fn statusReason(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        else => "Unknown",
    };
}

// =============================================================================
// Tests
// =============================================================================

test {
    // Run all module tests
    _ = http;
    _ = backend;
    _ = router;
    _ = edge;
    _ = loadbalancer;
    _ = middleware;
    _ = config_file;
}

/// What the reader makes of `wire` when it arrives one byte at a time, then the end.
fn received(expect: Expect, wire: []const u8, out: *std.ArrayListUnmanaged(u8)) !bool {
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SkipZigTest;
    defer _ = c.close(fds[0]);
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(fd: c.fd_t, bytes: []const u8) void {
            for (bytes) |*byte| if (c.write(fd, @ptrCast(byte), 1) != 1) break;
            _ = c.close(fd);
        }
    }.run, .{ fds[1], wire });
    defer writer.join();
    return recvFullMessage(std.testing.allocator, fds[0], out, expect);
}

fn expectMessage(expect: Expect, wire: []const u8, len: usize) !void {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try received(expect, wire, &out);
    try std.testing.expectEqualStrings(wire[0..len], out.items);
}

test "a message ends where RFC 9112 6.3 says" {
    const length = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    try expectMessage(.response, length, length.len);
    try expectMessage(.response, length ++ "HTTP/1.1", length.len);
    // The data of the first chunk looks like the last chunk.
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nA;x=y\r\n10\r\n\r\nabcd\r\n3\r\nxyz\r\n0\r\nT: 1\r\n\r\n";
    try expectMessage(.response, chunked, chunked.len);
    const closed = "HTTP/1.0 200 OK\r\n\r\nuntil the end";
    try expectMessage(.response, closed, closed.len);
    // These have no body, whatever the headers say.
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 5000\r\n\r\n";
    try expectMessage(.head_response, head, head.len);
    const not_modified = "HTTP/1.1 304 Not Modified\r\nContent-Length: 5000\r\n\r\n";
    try expectMessage(.response, not_modified, not_modified.len);
    const interim = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n";
    try expectMessage(.response, interim, interim.len);
    const post = "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n";
    try expectMessage(.request, post, post.len);
    var parser = Parser.init(post);
    try std.testing.expectEqualStrings("2\r\nhi\r\n0\r\n\r\n", (try parser.parseRequest()).body);
    const get = "GET / HTTP/1.1\r\nHost: a\r\n\r\n";
    try expectMessage(.request, get, get.len);
}

test "a message that is cut or malformed is an error" {
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.ConnectionClosed, "" },
        .{ error.TruncatedMessage, "HTTP/1.1 200 OK\r\n" },
        .{ error.TruncatedMessage, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhell" },
        .{ error.TruncatedMessage, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nxyz\r\n" },
        .{ error.InvalidChunk, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n" },
        .{ error.InvalidChunk, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nabc\r\n" },
        .{ error.InvalidContentLength, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello" },
        .{ error.MessageTooLarge, "HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551615\r\n\r\n" },
    };
    for (cases) |case| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try std.testing.expectError(case[0], received(.response, case[1], &out));
    }
}

test "sizes and codings that another server reads differently are refused" {
    const response = "HTTP/1.1 200 OK\r\n";
    const request = "POST / HTTP/1.1\r\nHost: a\r\n";
    const chunks = "Transfer-Encoding: chunked\r\n\r\n";
    const cases = [_]struct { Expect, anyerror, []const u8 }{
        .{ .response, error.InvalidContentLength, response ++ "Content-Length: +5\r\n\r\nhello" },
        .{ .response, error.InvalidContentLength, response ++ "Content-Length: 1_0\r\n\r\n0123456789" },
        .{ .request, error.InvalidContentLength, request ++ "Content-Length: +5\r\n\r\nhello" },
        .{ .request, error.InvalidContentLength, request ++ "Content-Length: 1_0\r\n\r\n0123456789" },
        .{ .response, error.InvalidChunk, response ++ chunks ++ "+5\r\nhello\r\n0\r\n\r\n" },
        .{ .request, error.InvalidChunk, request ++ chunks ++ "+5\r\nhello\r\n0\r\n\r\n" },
        .{ .request, error.InvalidChunk, request ++ chunks ++ "1_0\r\n0123456789abcdef\r\n0\r\n\r\n" },
        .{ .request, error.InvalidChunk, request ++ chunks ++ " 5\r\nhello\r\n0\r\n\r\n" },
        .{ .request, error.InvalidChunk, request ++ chunks ++ ";x\r\n\r\n" },
        .{ .request, error.InvalidChunk, request ++ chunks ++ "5;a\nb\r\nhello\r\n0\r\n\r\n" },
        .{ .request, error.UnsupportedEncoding, request ++ "Transfer-Encoding: xchunked\r\n\r\n0\r\n\r\n" },
        .{ .request, error.UnsupportedEncoding, request ++ "Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n" },
        .{ .request, error.UnsupportedEncoding, request ++ "Transfer-Encoding: chunked\r\n" ++ chunks ++ "0\r\n\r\n" },
        .{ .request, error.InvalidHeader, request ++ "X: 1\nContent-Length: 5\r\n\r\nhello" },
        .{ .response, error.InvalidHeader, response ++ "X: 1\nContent-Length: 5\r\n\r\nhello" },
    };
    for (cases) |case| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try std.testing.expectError(case[1], received(case[0], case[2], &out));
    }
    // A response's codings before the last are the client's to undo.
    const gzip = response ++ "Transfer-Encoding: gzip, chunked\r\n\r\nA\r\n0123456789\r\n0\r\n\r\n";
    try expectMessage(.response, gzip, gzip.len);
    const unknown = response ++ "Transfer-Encoding: xchunked\r\n\r\n0\r\n\r\nmore";
    try expectMessage(.response, unknown, unknown.len);
}

test "a connection is kept only for a peer that keeps it" {
    const cases = [_]struct { bool, []const u8 }{
        .{ true, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" },
        .{ false, "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\n\r\nx" },
    };
    for (cases) |case| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try std.testing.expectEqual(case[0], try received(.response, case[1], &out));
    }
}

test "proxy server initialization" {
    const allocator = std.testing.allocator;

    var server = ProxyServer.init(allocator, .{});
    defer server.deinit();

    // Create a pool
    const pool = try server.createPool("test");
    try pool.addBackend(.{ .host = "127.0.0.1", .port = 8080 });

    // Check pool retrieval
    try std.testing.expect(server.getPool("test") != null);
    try std.testing.expect(server.getPool("nonexistent") == null);
}
