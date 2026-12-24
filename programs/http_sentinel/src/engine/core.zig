// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Runs a batch of request manifests on a fixed set of workers and writes one
//! JSON line per request as it finishes. Workers keep their connections, and
//! retries follow `retry.mayRetry`: a request that is not idempotent and may
//! have been applied is never sent again.

const std = @import("std");
const http_client_mod = @import("../http_client.zig");
const HttpClient = http_client_mod.HttpClient;
const RetryEngine = @import("../retry/retry.zig").RetryEngine;
const ClientPool = @import("../pool/client_pool.zig").ClientPool;
const runtime = @import("../runtime.zig");
const manifest = @import("manifest.zig");

/// Longest backoff between retries.
const max_backoff_ms: u64 = 60_000;

/// Upper bound on workers per batch. Each is an OS thread.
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

pub const EngineConfig = struct {
    /// Requests in flight at once.
    max_concurrency: u32 = 50,

    /// Deadline for each attempt unless the manifest line sets one. 0: none.
    default_timeout_ms: u64 = 30_000,

    /// Retries after the first attempt unless the manifest line sets a number.
    default_max_retries: u32 = 3,

    /// Longest Retry-After to wait for before giving up on a request.
    max_retry_after_ms: u64 = 60_000,

    /// Rate limit over the whole batch, retries included. 0: none.
    max_requests_per_minute: u32 = 0,

    /// Refuse every destination that is not globally reachable: the
    /// manifest URL and each redirect hop are resolved, every address is
    /// checked, and the connection goes to the checked address (the client's
    /// `public_only` policy). Default false keeps the trusted-operator use
    /// case permissive; set true when quantum-curl may be fed
    /// attacker-influenced manifests.
    block_private_urls: bool = false,
};

/// `WriterType` needs `write(bytes) !usize`. Calls to it never overlap.
pub fn Engine(comptime WriterType: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        config: EngineConfig,
        output_writer: WriterType,
        output_mutex: std.Io.Mutex = .init,
        /// The first failure to write a result line.
        output_error: ?anyerror = null,
        io: std.Io,
        owns_runtime: bool,

        /// An engine on the process-wide runtime.
        pub fn init(allocator: std.mem.Allocator, config: EngineConfig, output_writer: WriterType) !Self {
            var self = initWithIo(allocator, runtime.acquire(), config, output_writer);
            self.owns_runtime = true;
            return self;
        }

        /// An engine on the caller's Io, which must outlive it.
        pub fn initWithIo(allocator: std.mem.Allocator, io: std.Io, config: EngineConfig, output_writer: WriterType) Self {
            return .{ .allocator = allocator, .config = config, .output_writer = output_writer, .io = io, .owns_runtime = false };
        }

        pub fn deinit(self: *Self) void {
            if (self.owns_runtime) runtime.release();
        }

        const Batch = struct {
            requests: []const manifest.RequestManifest,
            next: std.atomic.Value(usize) = .init(0),
            pool: ClientPool,
            retry: RetryEngine,
        };

        /// Run every request and write one line for each. Returns once all
        /// workers have ended.
        ///
        /// When the task that calls this is canceled, requests in flight are
        /// interrupted and reported as `canceled`, the rest are not started,
        /// and `error.Canceled` is returned. A line that could not be written
        /// gives `error.OutputFailed` after the batch has run.
        pub fn processBatch(self: *Self, requests: []const manifest.RequestManifest) !void {
            // No worker would ever take a request.
            if (self.config.max_concurrency == 0 or self.config.max_concurrency > MAX_CONCURRENCY)
                return error.InvalidConcurrency;
            if (requests.len == 0) return;
            const workers = @min(self.config.max_concurrency, requests.len);

            self.output_error = null;
            var batch: Batch = .{
                .requests = requests,
                .pool = .initWithIo(self.allocator, self.io, .{
                    .max_idle = workers,
                    .address_policy = if (self.config.block_private_urls) .public_only else .default,
                }),
                .retry = .init(self.allocator, .{
                    .base_delay_ms = 100,
                    .max_delay_ms = max_backoff_ms,
                    .max_retry_after_ms = self.config.max_retry_after_ms,
                    .max_requests_per_minute = self.config.max_requests_per_minute,
                    // A batch talks to many hosts; one that is down must not
                    // stop requests to the others.
                    .enable_circuit_breaker = false,
                }, self.io),
            };
            defer batch.pool.deinit();

            var group: std.Io.Group = .init;
            for (0..workers) |started| {
                group.concurrent(self.io, runWorker, .{ self, &batch }) catch |err| {
                    // Fewer workers still finish the batch.
                    if (started == 0) return err;
                    break;
                };
            }
            try group.await(self.io);
            if (self.output_error != null) return error.OutputFailed;
        }

        fn runWorker(self: *Self, batch: *Batch) std.Io.Cancelable!void {
            const client: ?*HttpClient = batch.pool.acquire() catch null;
            defer if (client) |c| batch.pool.release(c);
            while (true) {
                const i = batch.next.fetchAdd(1, .monotonic);
                if (i >= batch.requests.len) return;
                try self.processRequest(batch, client, &batch.requests[i]);
            }
        }

        fn processRequest(self: *Self, batch: *Batch, client: ?*HttpClient, request: *const manifest.RequestManifest) std.Io.Cancelable!void {
            const start = std.Io.Timestamp.now(self.io, .awake);
            var attempts: u32 = 0;
            const result = if (client) |c| self.send(batch, c, request, &attempts) else error.OutOfMemory;

            // Borrows the request's id and the response's body: nothing here
            // can fail to allocate and lose the result.
            var line: manifest.ResponseManifest = .{
                .id = request.id,
                .status = 0,
                .latency_ms = @intCast(@max(0, start.untilNow(self.io, .awake).toMilliseconds())),
                .retry_count = attempts -| 1,
                .allocator = self.allocator,
            };
            var message_buf: [128]u8 = undefined;
            if (result) |response| {
                var r = response;
                defer r.deinit();
                line.status = @intFromEnum(r.status);
                line.body = r.body;
                self.writeResponse(&line);
            } else |err| {
                var w: std.Io.Writer = .fixed(&message_buf);
                w.print("{s}: {s}", .{ categorizeError(err), @errorName(err) }) catch {};
                line.error_message = w.buffered();
                self.writeResponse(&line);
                if (err == error.Canceled) return error.Canceled;
            }
        }

        fn send(self: *Self, batch: *Batch, client: *HttpClient, request: *const manifest.RequestManifest, attempts: *u32) !HttpClient.Response {
            try validateManifestHeaders(request.headers);
            // String-level refusal first, so an obviously private URL fails
            // without a DNS query; the client's public_only policy then
            // resolves and checks whatever passes.
            if (self.config.block_private_urls and http_client_mod.isPrivateRedirect(request.url))
                return error.SsrfBlocked;

            var headers: std.ArrayList(std.http.Header) = .empty;
            defer headers.deinit(self.allocator);
            if (request.headers) |*map| {
                var it = map.map.iterator();
                while (it.next()) |entry| try headers.append(self.allocator, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
            }

            const method: std.http.Method = switch (request.method) {
                inline else => |m| @field(std.http.Method, @tagName(m)),
            };
            const timeout_ms = request.timeout_ms orelse self.config.default_timeout_ms;
            // Manifests often carry an empty body on every line.
            const body = if (request.body) |b| (if (b.len == 0) null else b) else null;
            return batch.retry.request(client, method, request.url, headers.items, body, .{
                .max_attempts = (request.max_retries orelse self.config.default_max_retries) +| 1,
                .attempts = attempts,
                .options = .{ .timeout_ns = timeout_ms *| std.time.ns_per_ms },
            });
        }

        /// Group an error for clearer debugging
        fn categorizeError(err: anyerror) []const u8 {
            return switch (err) {
                error.ConnectionRefused,
                error.ConnectionResetByPeer,
                error.ConnectionTimedOut,
                error.NetworkUnreachable,
                error.NetworkDown,
                error.HostUnreachable,
                error.HttpConnectionClosing,
                error.ReadFailed,
                error.WriteFailed,
                => "connection_failed",

                error.Timeout, error.ConnectTimeout => "timeout",
                error.Canceled => "canceled",

                error.TlsInitializationFailed,
                error.CertificateBundleLoadFailure,
                error.EntropyUnavailable,
                error.CertificateHostMismatch,
                error.CertificateExpired,
                error.CertificateNotYetValid,
                error.CertificateNotTrusted,
                error.CertificateInvalid,
                => "tls_failed",

                error.UnknownHostName,
                error.TemporaryNameServerFailure,
                error.NameServerFailure,
                => "dns_failed",

                error.OutOfMemory => "out_of_memory",

                error.HttpHeadersInvalid,
                error.HttpHeadersOversize,
                error.HttpRequestTruncated,
                error.HttpChunkInvalid,
                error.HttpChunkTruncated,
                error.IncompleteBody,
                error.CorruptBody,
                => "http_protocol_error",

                error.UnsupportedUriScheme,
                error.InvalidCharacter,
                error.InvalidFormat,
                error.InvalidPort,
                error.InvalidHostName,
                error.UriMissingHost,
                => "invalid_url",

                error.BodyNotAllowed => "invalid_request",

                error.InvalidHeader,
                error.InvalidHeaderName,
                error.InvalidHeaderValue,
                => "invalid_header",

                error.SsrfBlocked => "ssrf_blocked",

                else => "request_failed",
            };
        }

        /// Write one result line whole, never interleaved with another.
        fn writeResponse(self: *Self, response: *const manifest.ResponseManifest) void {
            self.output_mutex.lockUncancelable(self.io);
            defer self.output_mutex.unlock(self.io);
            self.writeLine(response) catch |err| {
                if (self.output_error == null) self.output_error = err;
            };
        }

        fn writeLine(self: *Self, response: *const manifest.ResponseManifest) !void {
            const json = try response.toJsonString(self.allocator);
            defer self.allocator.free(json);
            var rest: []const u8 = json;
            while (rest.len > 0) {
                const n = try self.output_writer.write(rest);
                if (n == 0) return error.WriteZero;
                rest = rest[n..];
            }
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
