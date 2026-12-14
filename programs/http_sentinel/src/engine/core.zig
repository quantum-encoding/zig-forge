// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Universal HTTP Engine Core
//! Processes HTTP request manifests with full concurrency, retry, and circuit breaking

const std = @import("std");
const http_client_mod = @import("../http_client.zig");
const HttpClient = http_client_mod.HttpClient;
const retry_mod = @import("../retry/retry.zig");
const RetryEngine = retry_mod.RetryEngine;
const manifest = @import("manifest.zig");

/// Worst-case backoff between manifest-driven retries. Bounded so a
/// hostile manifest (or a CI runner writing a junk JSON line into
/// quantum-curl's stdin) can't pin a worker indefinitely.
const MAX_BACKOFF_MS_ENGINE: u64 = 60_000;

/// Upper bound on worker threads per batch; `processBatch` spawns one OS
/// thread per in-flight request.
pub const MAX_CONCURRENCY: u32 = 200;

pub const ManifestHeaderError = error{ InvalidHeaderName, InvalidHeaderValue };

/// Refuse manifest headers that are not RFC 9110 field lines: a name must be a
/// `token` (§5.1), a value only VCHAR / obs-text / SP / HTAB (§5.5). Checked
/// once per request, before any attempt, so a bad line is reported instead of
/// retried.
pub fn validateManifestHeaders(headers: ?std.json.ArrayHashMap([]const u8)) ManifestHeaderError!void {
    const h = headers orelse return;
    var it = h.map.iterator();
    while (it.next()) |entry| {
        if (!http_client_mod.isValidHeaderName(entry.key_ptr.*)) return error.InvalidHeaderName;
        if (!http_client_mod.isValidHeaderValue(entry.value_ptr.*)) return error.InvalidHeaderValue;
    }
}

/// Pure Zig mutex using atomics (no libc)
const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    const MAX_SPIN: u32 = 1000;

    pub fn lock(self: *Mutex) void {
        var spin: u32 = 0;
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spin += 1;
            if (spin >= MAX_SPIN) {
                std.Thread.yield() catch {};
                spin = 0;
            }
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

/// Pure Zig timer using Io.Timestamp (no libc)
const Timer = struct {
    start_ts: std.Io.Timestamp,
    io: std.Io,

    pub fn start(io: std.Io) Timer {
        return .{ .start_ts = std.Io.Timestamp.now(io, .awake), .io = io };
    }

    pub fn read(self: *const Timer) u64 {
        const elapsed = self.start_ts.untilNow(self.io, .awake);
        const ns = elapsed.toNanoseconds();
        return if (ns > 0) @intCast(ns) else 0;
    }
};

pub const EngineConfig = struct {
    /// Maximum concurrent requests
    max_concurrency: u32 = 50,

    /// Default timeout for requests (can be overridden per-request)
    default_timeout_ms: u64 = 30_000,

    /// Default retry attempts (can be overridden per-request)
    default_max_retries: u32 = 3,

    /// Refuse every destination that is not globally reachable: the
    /// manifest URL and each redirect hop are resolved, every address is
    /// checked, and the connection goes to the checked address (the client's
    /// `public_only` policy). Default false keeps the trusted-operator use
    /// case permissive; set true when quantum-curl may be fed
    /// attacker-influenced manifests.
    block_private_urls: bool = false,
};

pub fn Engine(comptime WriterType: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        config: EngineConfig,
        retry_engine: RetryEngine,

        /// Output writer for streaming results
        output_writer: WriterType,

        /// Mutex for synchronized output
        output_mutex: Mutex,

        /// Io for timing and sleep — MUST be heap-allocated because
        /// Io.Threaded.io() stores a pointer back to the Threaded instance,
        /// and std.Io.Threaded itself has self-referential internal state
        /// (worker_threads atomic, mutex, etc.) that cannot be safely moved.
        io_threaded: *std.Io.Threaded,

        pub fn init(allocator: std.mem.Allocator, config: EngineConfig, output_writer: WriterType) !Self {
            const io_threaded = try allocator.create(std.Io.Threaded);
            errdefer allocator.destroy(io_threaded);
            io_threaded.* = .init(allocator, .{});

            return Self{
                .allocator = allocator,
                .config = config,
                .retry_engine = RetryEngine.init(allocator, .{}, io_threaded.io()),
                .output_writer = output_writer,
                .output_mutex = .{},
                .io_threaded = io_threaded,
            };
        }

        pub fn deinit(self: *Self) void {
            self.io_threaded.deinit();
            self.allocator.destroy(self.io_threaded);
        }

        /// Process a batch of request manifests
        pub fn processBatch(self: *Self, requests: []manifest.RequestManifest) !void {
            // 0 would make every round spawn nothing and never advance.
            if (self.config.max_concurrency == 0 or self.config.max_concurrency > MAX_CONCURRENCY)
                return error.InvalidConcurrency;
            if (requests.len == 0) return;
            const max_concurrent = @min(self.config.max_concurrency, requests.len);

            // Simple approach: spawn a thread for each request up to max_concurrency
            var threads = try self.allocator.alloc(std.Thread, max_concurrent);
            defer self.allocator.free(threads);

            var request_index: usize = 0;
            while (request_index < requests.len) {
                // Spawn threads up to max_concurrency
                const batch_size = @min(max_concurrent, requests.len - request_index);

                for (0..batch_size) |i| {
                    const req_idx = request_index + i;
                    threads[i] = try std.Thread.spawn(.{}, processRequestThread, .{ self, &requests[req_idx] });
                }

                // Wait for this batch to complete
                for (threads[0..batch_size]) |thread| {
                    thread.join();
                }

                request_index += batch_size;
            }
        }

        /// Thread entry point
        fn processRequestThread(self: *Self, request: *manifest.RequestManifest) void {
            self.processRequest(request);
        }

        /// Process a single request with per-attempt client isolation
        fn processRequest(self: *Self, request: *manifest.RequestManifest) void {
            const io = self.io_threaded.io();
            var timer = Timer.start(io);

            var response = manifest.ResponseManifest{
                .id = undefined,
                .status = 0,
                .latency_ms = 0,
                .allocator = self.allocator,
            };

            // Duplicate ID for response
            response.id = self.allocator.dupe(u8, request.id) catch {
                self.writeError(request.id, "Memory allocation failed");
                return;
            };
            defer response.deinit();

            validateManifestHeaders(request.headers) catch |err| {
                response.error_message = std.fmt.allocPrint(
                    self.allocator,
                    "{s}: {s}",
                    .{ categorizeError(err), @errorName(err) },
                ) catch null;
                response.latency_ms = @intCast(timer.read() / std.time.ns_per_ms);
                self.writeResponse(&response);
                return;
            };

            // Execute request with retry — fresh HttpClient per attempt
            // so a bad TLS/connection state doesn't contaminate retries
            const max_retries = request.max_retries orelse self.config.default_max_retries;
            var retry_count: u32 = 0;
            var last_err: ?anyerror = null;

            while (retry_count <= max_retries) : (retry_count += 1) {
                // Fresh HTTP client per attempt — isolates connection state
                var http_client = HttpClient.init(self.allocator) catch |err| {
                    last_err = err;
                    // Short backoff before trying to init again
                    if (retry_count < max_retries) {
                        io.sleep(std.Io.Duration.fromMilliseconds(50), .awake) catch {};
                        continue;
                    }
                    break;
                };
                defer http_client.deinit();
                if (self.config.block_private_urls) http_client.address_policy = .public_only;

                var result = self.executeHttpRequest(&http_client, request);

                if (result) |*http_response| {
                    defer http_response.deinit();

                    response.status = @intFromEnum(http_response.status);
                    response.body = self.allocator.dupe(u8, http_response.body) catch null;
                    response.retry_count = retry_count;
                    last_err = null;
                    break;
                } else |err| {
                    last_err = err;
                    if (retry_count < max_retries) {
                        const backoff_ms = retry_mod.safeBackoffMs(100, retry_count, MAX_BACKOFF_MS_ENGINE);
                        io.sleep(std.Io.Duration.fromMilliseconds(@intCast(backoff_ms)), .awake) catch {};
                        continue;
                    }
                    break;
                }
            }

            // If we never succeeded, write a categorized error message
            if (last_err) |err| {
                const category = categorizeError(err);
                response.error_message = std.fmt.allocPrint(
                    self.allocator,
                    "{s}: {s}",
                    .{ category, @errorName(err) },
                ) catch null;
                response.retry_count = retry_count;
            }

            const elapsed_ns = timer.read();
            response.latency_ms = @intCast(elapsed_ns / std.time.ns_per_ms);

            self.writeResponse(&response);
        }

        /// Categorize an error for clearer debugging
        fn categorizeError(err: anyerror) []const u8 {
            return switch (err) {
                error.ConnectionRefused,
                error.ConnectionResetByPeer,
                error.ConnectionTimedOut,
                error.NetworkUnreachable,
                error.HostUnreachable,
                error.ConnectionLost,
                => "connection_failed",

                error.TlsInitializationFailed,
                error.CertificateBundleLoadFailure,
                => "tls_failed",

                error.UnknownHostName,
                error.TemporaryNameServerFailure,
                error.NameServerFailure,
                error.UnexpectedHostNameError,
                => "dns_failed",

                error.OutOfMemory,
                => "out_of_memory",

                error.HttpHeadersInvalid,
                error.HttpHeaderContinuationsUnsupported,
                error.HttpTransferEncodingUnsupported,
                => "http_protocol_error",

                error.UnsupportedUriScheme,
                error.InvalidCharacter,
                error.InvalidFormat,
                => "invalid_url",

                error.InvalidHeader,
                error.InvalidHeaderName,
                error.InvalidHeaderValue,
                => "invalid_header",

                error.SsrfBlocked,
                => "ssrf_blocked",

                else => "request_failed",
            };
        }

        /// Execute HTTP request
        fn executeHttpRequest(self: *Self, http_client: *HttpClient, request: *manifest.RequestManifest) !HttpClient.Response {
            // String-level refusal first, so an obviously private URL fails
            // without a DNS query; the client's public_only policy then
            // resolves and checks whatever passes.
            if (self.config.block_private_urls and http_client_mod.isPrivateRedirect(request.url)) {
                return error.SsrfBlocked;
            }

            // Build headers
            var headers: std.ArrayList(std.http.Header) = .empty;
            defer headers.deinit(self.allocator);

            if (request.headers) |*req_headers| {
                var it = req_headers.map.iterator();
                while (it.next()) |entry| {
                    try headers.append(self.allocator, .{
                        .name = entry.key_ptr.*,
                        .value = entry.value_ptr.*,
                    });
                }
            }

            // Execute based on method
            return switch (request.method) {
                .GET => try http_client.get(request.url, headers.items),
                .POST, .PUT, .PATCH => blk: {
                    const body = request.body orelse "";
                    if (request.method == .POST) {
                        break :blk try http_client.post(request.url, headers.items, body);
                    } else if (request.method == .PUT) {
                        break :blk try http_client.put(request.url, headers.items, body);
                    } else {
                        break :blk try http_client.patch(request.url, headers.items, body);
                    }
                },
                .DELETE => try http_client.delete(request.url, headers.items),
                .HEAD, .OPTIONS => error.MethodNotSupported,
            };
        }

        /// Write response to output (thread-safe)
        fn writeResponse(self: *Self, response: *manifest.ResponseManifest) void {
            self.output_mutex.lock();
            defer self.output_mutex.unlock();

            // Format response as JSON and write to output
            const json = response.toJsonString(self.allocator) catch |err| {
                std.debug.print("Error formatting response: {}\n", .{err});
                return;
            };
            defer self.allocator.free(json);

            _ = self.output_writer.write(json) catch |err| {
                std.debug.print("Error writing response: {}\n", .{err});
            };
        }

        /// Write error to output (thread-safe)
        fn writeError(self: *Self, id: []const u8, error_message: []const u8) void {
            self.output_mutex.lock();
            defer self.output_mutex.unlock();

            const json = std.json.Stringify.valueAlloc(self.allocator, .{
                .id = id,
                .status = 0,
                .@"error" = error_message,
            }, .{}) catch return;
            defer self.allocator.free(json);

            _ = self.output_writer.write(json) catch {};
            _ = self.output_writer.write("\n") catch {};
        }
    };
}

// ============================================================================
// Tests
// ============================================================================

test "validateManifestHeaders: RFC 9110 token names and field values accepted" {
    const allocator = std.testing.allocator;
    // Every tchar from RFC 9110 §5.6.2, plus obs-text and HTAB/SP in a value (§5.5).
    const line =
        \\{"id":"a","method":"GET","url":"https://x","headers":{
        \\"Content-Type":"text/html; charset=utf-8",
        \\"!#$%&'*+-.^_`|~09azAZ":"v",
        \\"X-Padded":"\t padded \t",
        \\"X-Obs":"caf\u00e9"}}
    ;
    var req = try manifest.parseRequestManifest(allocator, line);
    defer req.deinit();
    try validateManifestHeaders(req.headers);
    try validateManifestHeaders(null);
}

/// A manifest line up to its `headers` value; tests append the object and `}`.
const manifest_prefix =
    \\{"id":"a","method":"GET","url":"https://x","headers":
;

test "validateManifestHeaders: names outside RFC 9110 tchar refused" {
    const allocator = std.testing.allocator;
    const bad_names = [_][]const u8{
        \\{"X Foo":"v"}
        ,
        \\{"X:Foo":"v"}
        ,
        \\{"X\"Foo":"v"}
        ,
        \\{"(x)":"v"}
        ,
        \\{"":"v"}
        ,
        \\{"X-F\u00f6o":"v"}
        ,
        \\{"a\u0000b":"v"}
        ,
    };
    inline for (bad_names) |hdrs| {
        const line = manifest_prefix ++ hdrs ++ "}";
        var req = try manifest.parseRequestManifest(allocator, line);
        defer req.deinit();
        try std.testing.expectError(error.InvalidHeaderName, validateManifestHeaders(req.headers));
    }
}

test "validateManifestHeaders: CR, LF, NUL and DEL in values refused" {
    const allocator = std.testing.allocator;
    const bad_values = [_][]const u8{
        \\{"X-A":"a\r\nInjected: 1"}
        ,
        \\{"X-A":"a\u0000"}
        ,
        \\{"X-A":"\u007f"}
        ,
        \\{"X-A":"a\u000bb"}
        ,
    };
    inline for (bad_values) |hdrs| {
        const line = manifest_prefix ++ hdrs ++ "}";
        var req = try manifest.parseRequestManifest(allocator, line);
        defer req.deinit();
        try std.testing.expectError(error.InvalidHeaderValue, validateManifestHeaders(req.headers));
    }
}

const CaptureWriter = struct {
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    pub fn write(self: CaptureWriter, bytes: []const u8) !usize {
        try self.buf.appendSlice(self.allocator, bytes);
        return bytes.len;
    }
};

test "Engine: manifest line with an invalid header name is refused per request, not retried" {
    const allocator = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    var engine = try Engine(CaptureWriter).init(allocator, .{ .max_concurrency = 1 }, .{ .buf = &out, .allocator = allocator });
    defer engine.deinit();

    // Port 1 on loopback refuses at once, so a request that slipped past the
    // check fails fast instead of reaching a network.
    var requests = [_]manifest.RequestManifest{try manifest.parseRequestManifest(
        allocator,
        \\{"id":"h1","method":"GET","url":"http://127.0.0.1:1/","headers":{"X Foo":"bar"},"max_retries":0}
        ,
    )};
    defer requests[0].deinit();

    try engine.processBatch(&requests);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trimEnd(u8, out.items, "\n"), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("h1", obj.get("id").?.string);
    try std.testing.expectEqual(@as(i64, 0), obj.get("status").?.integer);
    try std.testing.expectEqual(@as(i64, 0), obj.get("retry_count").?.integer);
    try std.testing.expectEqualStrings("invalid_header: InvalidHeaderName", obj.get("error").?.string);
}

test "Engine.processBatch: concurrency 0 and above the cap refused" {
    const allocator = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    const w: CaptureWriter = .{ .buf = &out, .allocator = allocator };
    var none = [_]manifest.RequestManifest{};

    var zero = try Engine(CaptureWriter).init(allocator, .{ .max_concurrency = 0 }, w);
    defer zero.deinit();
    try std.testing.expectError(error.InvalidConcurrency, zero.processBatch(&none));

    var huge = try Engine(CaptureWriter).init(allocator, .{ .max_concurrency = MAX_CONCURRENCY + 1 }, w);
    defer huge.deinit();
    try std.testing.expectError(error.InvalidConcurrency, huge.processBatch(&none));
}

test "Engine: every pub decl compiles" {
    std.testing.refAllDecls(Engine(CaptureWriter));
}
