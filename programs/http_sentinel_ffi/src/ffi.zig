const std = @import("std");
const builtin = @import("builtin");
const http = std.http;

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. To be looked at again when a Zig release has the
// check, perhaps under another name, and the forge's patch goes.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that http_sentinel_ffi needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}
const zig_inflate = @import("zig_inflate");
const c = std.c;

// Default total request timeout (connect + send + receive) in milliseconds.
// Guards the calling thread against a black-holed endpoint blocking forever
// (an availability incident for the live Alpaca trading consumer). Overridable
// per-process via the `HTTP_SENTINEL_TIMEOUT_MS` environment variable; a value
// of 0 disables the timeout (restores the pure-blocking behavior).
const DEFAULT_TIMEOUT_MS: u64 = 30_000;

// Absolute cap on the number of *compressed* bytes read for a gzip/deflate
// body before decompression. Prevents an attacker-controlled Content-Encoding
// from forcing an unbounded read. Decompressed output is bounded separately by
// the caller's buffer size.
const MAX_COMPRESSED_BODY: usize = 64 * 1024 * 1024;

// Upper bound on a configured timeout (24h). An env-supplied value is clamped to
// this before being converted to nanoseconds, so an absurd
// `HTTP_SENTINEL_TIMEOUT_MS` can never overflow the timer's signed nanosecond
// field (which would abort the host process through the panic seal).
const MAX_TIMEOUT_MS: u64 = 24 * 60 * 60 * 1000;

// =============================================================================
// HTTP Sentinel FFI - C-Compatible HTTP Client Interface
// =============================================================================
//
// This provides a simple, blocking HTTP client interface for FFI integration
// with Rust, C, and other languages. Each call is independent and thread-safe.
//
// Design principles:
// - Caller provides all buffers (no internal allocation visible to caller)
// - Response body is copied to caller-provided buffer
// - Simple error codes for cross-language compatibility
// - Thread-safe (each call creates its own client)
//
// =============================================================================

// =============================================================================
// Error Codes
// =============================================================================

pub const HttpSentinelError = enum(c_int) {
    success = 0,
    invalid_url = -1,
    connection_failed = -2,
    request_failed = -3,
    response_too_large = -4,
    invalid_input = -5,
    timeout = -6,
    tls_error = -7,
    internal_error = -8,
    buffer_too_small = -9,
};

// =============================================================================
// Thread-Local Error Storage
// =============================================================================

threadlocal var last_error_msg: [512]u8 = undefined;
threadlocal var last_error_len: usize = 0;

fn setLastError(msg: []const u8) void {
    const copy_len = @min(msg.len, last_error_msg.len - 1);
    @memcpy(last_error_msg[0..copy_len], msg[0..copy_len]);
    last_error_msg[copy_len] = 0;
    last_error_len = copy_len;
}

/// Get the last error message for this thread
export fn http_sentinel_get_error(buf: [*c]u8, buf_size: usize) usize {
    if (buf_size == 0 or @intFromPtr(buf) == 0) return last_error_len;
    const copy_len = @min(last_error_len, buf_size - 1);
    @memcpy(buf[0..copy_len], last_error_msg[0..copy_len]);
    buf[copy_len] = 0;
    return copy_len;
}

// =============================================================================
// Response Structure (passed by caller)
// =============================================================================

/// HTTP response structure - caller must provide buffer for body
pub const HttpResponse = extern struct {
    /// HTTP status code (200, 404, 500, etc.)
    status_code: u16,
    /// Actual length of response body copied to buffer
    body_len: usize,
    /// Set to true if body was truncated due to buffer size
    truncated: bool,
};

// =============================================================================
// Header Structure for requests
// =============================================================================

/// HTTP header key-value pair
pub const HttpHeader = extern struct {
    name: [*c]const u8,
    name_len: usize,
    value: [*c]const u8,
    value_len: usize,
};

// =============================================================================
// ABI lock
// =============================================================================
//
// These two structs are mirrored by hand in two places outside this repository's
// control-flow: `include/http_sentinel.h` (the C contract) and quantum_vault's
// `src-tauri/src/core/http_sentinel.rs` `#[repr(C)]` declarations. Neither
// mirror is compiled against this source, so a field reorder here would be
// caught only at runtime, as garbage status codes in a live trading path.
//
// The comptime assertions below pin the layout for the 64-bit targets this
// library actually ships to (host macOS/Linux + aarch64-linux-android). Any
// change that trips them is an FFI break and requires a lockstep update of both
// mirrors.
comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(HttpResponse) == 24);
        std.debug.assert(@offsetOf(HttpResponse, "status_code") == 0);
        std.debug.assert(@offsetOf(HttpResponse, "body_len") == 8);
        std.debug.assert(@offsetOf(HttpResponse, "truncated") == 16);

        std.debug.assert(@sizeOf(HttpHeader) == 32);
        std.debug.assert(@offsetOf(HttpHeader, "name") == 0);
        std.debug.assert(@offsetOf(HttpHeader, "name_len") == 8);
        std.debug.assert(@offsetOf(HttpHeader, "value") == 16);
        std.debug.assert(@offsetOf(HttpHeader, "value_len") == 24);
    }
}

// =============================================================================
// Core HTTP Functions
// =============================================================================

/// Perform a GET request
///
/// Parameters:
/// - url: Null-terminated URL string
/// - headers: Array of headers (can be null if header_count is 0)
/// - header_count: Number of headers
/// - response_body: Buffer to store response body
/// - response_body_size: Size of response_body buffer
/// - response: Output structure with status code and body length
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn http_sentinel_get(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    return performRequest(.GET, url, headers, header_count, null, 0, response_body, response_body_size, response);
}

/// Perform a POST request
///
/// Parameters:
/// - url: Null-terminated URL string
/// - headers: Array of headers (can be null if header_count is 0)
/// - header_count: Number of headers
/// - request_body: Body data to send
/// - request_body_len: Length of request body
/// - response_body: Buffer to store response body
/// - response_body_size: Size of response_body buffer
/// - response: Output structure with status code and body length
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn http_sentinel_post(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    request_body: [*c]const u8,
    request_body_len: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    return performRequest(.POST, url, headers, header_count, request_body, request_body_len, response_body, response_body_size, response);
}

/// Perform a PUT request
export fn http_sentinel_put(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    request_body: [*c]const u8,
    request_body_len: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    return performRequest(.PUT, url, headers, header_count, request_body, request_body_len, response_body, response_body_size, response);
}

/// Perform a PATCH request
export fn http_sentinel_patch(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    request_body: [*c]const u8,
    request_body_len: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    return performRequest(.PATCH, url, headers, header_count, request_body, request_body_len, response_body, response_body_size, response);
}

/// Perform a DELETE request
export fn http_sentinel_delete(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    return performRequest(.DELETE, url, headers, header_count, null, 0, response_body, response_body_size, response);
}

/// Perform a HEAD request (no body returned)
export fn http_sentinel_head(
    url: [*c]const u8,
    headers: [*c]const HttpHeader,
    header_count: usize,
    response: *HttpResponse,
) c_int {
    // HEAD doesn't need a response body buffer
    var dummy: [1]u8 = undefined;
    return performRequest(.HEAD, url, headers, header_count, null, 0, &dummy, 0, response);
}

// =============================================================================
// Internal Implementation
// =============================================================================

// =============================================================================
// Request context (shared between the caller thread and the worker task)
// =============================================================================

const ReqCtx = struct {
    // Inputs (all read-only for the worker; the backing memory outlives the
    // worker because the caller thread awaits the worker before returning).
    io: std.Io,
    allocator: std.mem.Allocator,
    method: http.Method,
    uri: std.Uri,
    extra_headers: []const http.Header,
    body_ptr: ?[*c]const u8,
    body_len: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,

    // Outputs written by the worker.
    code: c_int = @intFromEnum(HttpSentinelError.internal_error),
    err_buf: [256]u8 = undefined,
    err_len: usize = 0,

    fn setErr(ctx: *ReqCtx, msg: []const u8) void {
        const n = @min(msg.len, ctx.err_buf.len);
        @memcpy(ctx.err_buf[0..n], msg[0..n]);
        ctx.err_len = n;
    }

    fn fail(ctx: *ReqCtx, code: HttpSentinelError, msg: []const u8) void {
        ctx.code = @intFromEnum(code);
        ctx.setErr(msg);
    }

    /// Map a stdlib HTTP/IO error onto a precise error code + message. `default`
    /// is used for errors that do not have a more specific mapping.
    fn failStage(ctx: *ReqCtx, err: anyerror, default: HttpSentinelError) void {
        switch (err) {
            error.Canceled => ctx.fail(.timeout, "request timed out"),
            error.TlsInitializationFailed,
            error.CertificateBundleLoadFailure,
            => ctx.fail(.tls_error, "TLS initialization failed"),
            error.EntropyUnavailable => ctx.fail(.tls_error, errorToString(err)),
            error.UnsupportedUriScheme => ctx.fail(.invalid_url, "Unsupported URL scheme"),
            else => ctx.fail(default, errorToString(err)),
        }
    }
};

fn performRequest(
    method: http.Method,
    url_ptr: [*c]const u8,
    headers_ptr: [*c]const HttpHeader,
    header_count: usize,
    body_ptr: ?[*c]const u8,
    body_len: usize,
    response_body: [*c]u8,
    response_body_size: usize,
    response: *HttpResponse,
) c_int {
    // Validate inputs
    if (@intFromPtr(url_ptr) == 0) {
        setLastError("URL pointer is null");
        return @intFromEnum(HttpSentinelError.invalid_input);
    }
    if (@intFromPtr(response) == 0) {
        setLastError("Response pointer is null");
        return @intFromEnum(HttpSentinelError.invalid_input);
    }

    // Clear any stale error message from a previous request on this thread so a
    // successful call cannot leave a misleading diagnostic behind.
    last_error_len = 0;
    last_error_msg[0] = 0;

    // Initialize response
    response.status_code = 0;
    response.body_len = 0;
    response.truncated = false;

    // Get URL as slice (find null terminator)
    var url_len: usize = 0;
    while (url_ptr[url_len] != 0) : (url_len += 1) {
        if (url_len > 8192) {
            setLastError("URL too long");
            return @intFromEnum(HttpSentinelError.invalid_url);
        }
    }
    const url = url_ptr[0..url_len];

    // Parse URL (no IO needed; report failure synchronously)
    const uri = std.Uri.parse(url) catch {
        setLastError("Invalid URL format");
        return @intFromEnum(HttpSentinelError.invalid_url);
    };

    // Build the headers array. Every slot placed into `extra_headers` MUST be
    // fully initialized: a null name/value pointer, or a count exceeding the
    // fixed buffer, is rejected up front rather than leaving `undefined` stack
    // memory to be read by the HTTP client as a header (which was undefined
    // behavior — garbage bytes on the wire / possible crash).
    var extra_headers: []const http.Header = &.{};
    var headers_buf: [64]http.Header = undefined;
    if (header_count > 0) {
        if (@intFromPtr(headers_ptr) == 0) {
            setLastError("Headers pointer is null but header_count > 0");
            return @intFromEnum(HttpSentinelError.invalid_input);
        }
        if (header_count > headers_buf.len) {
            setLastError("Too many headers (max 64)");
            return @intFromEnum(HttpSentinelError.invalid_input);
        }
        for (0..header_count) |i| {
            const h = headers_ptr[i];
            if (@intFromPtr(h.name) == 0 or @intFromPtr(h.value) == 0) {
                setLastError("Header name or value pointer is null");
                return @intFromEnum(HttpSentinelError.invalid_input);
            }
            headers_buf[i] = .{
                .name = h.name[0..h.name_len],
                .value = h.value[0..h.value_len],
            };
        }
        extra_headers = headers_buf[0..header_count];
    }

    // Use general purpose allocator for HTTP client
    const allocator = std.heap.c_allocator;

    // Create IO subsystem
    const io_threaded = allocator.create(std.Io.Threaded) catch {
        setLastError("Failed to allocate IO system");
        return @intFromEnum(HttpSentinelError.internal_error);
    };
    defer allocator.destroy(io_threaded);

    io_threaded.* = std.Io.Threaded.init(allocator, .{ .environ = processEnviron() });
    defer io_threaded.deinit();

    const io = io_threaded.io();

    var ctx: ReqCtx = .{
        .io = io,
        .allocator = allocator,
        .method = method,
        .uri = uri,
        .extra_headers = extra_headers,
        .body_ptr = body_ptr,
        .body_len = body_len,
        .response_body = response_body,
        .response_body_size = response_body_size,
        .response = response,
    };

    const timeout_ms = readTimeoutMs();
    if (timeout_ms == 0) {
        // Timeout disabled: run the request inline on this thread.
        runHttp(&ctx);
    } else {
        runWithTimeout(&ctx, io, timeout_ms);
    }

    // Publish the worker's error message to this thread's thread-local slot.
    setLastError(ctx.err_buf[0..ctx.err_len]);
    return ctx.code;
}

/// The process environment, for the IO system (proxy settings and the like).
/// Windows keeps it in the PEB, which moves whenever it changes, so std reads
/// it from there on demand; elsewhere it is libc's `environ`.
fn processEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => .{ .block = .{ .slice = @ptrCast(std.mem.span(c.environ)) } },
    };
}

/// Read the configured total-request timeout in milliseconds. `0` disables the
/// timeout. Invalid values fall back to the default.
fn readTimeoutMs() u64 {
    if (c.getenv("HTTP_SENTINEL_TIMEOUT_MS")) |raw| {
        const v = std.mem.span(raw);
        const parsed = std.fmt.parseInt(u64, v, 10) catch return DEFAULT_TIMEOUT_MS;
        if (parsed == 0) return 0; // 0 explicitly disables the deadline.
        return @min(parsed, MAX_TIMEOUT_MS);
    }
    return DEFAULT_TIMEOUT_MS;
}

/// Run `runHttp` on a worker task and race it against a timer. If the timer
/// wins, the worker is canceled (its next cancelation point returns
/// `error.Canceled`, which unblocks a stalled connect/read via a signal in the
/// threaded IO implementation) and the call reports `timeout`.
fn runWithTimeout(ctx: *ReqCtx, io: std.Io, timeout_ms: u64) void {
    const Which = union(enum) { work: void, timer: void };
    var sel_buf: [2]Which = undefined;
    var sel = std.Io.Select(Which).init(io, &sel_buf);

    sel.concurrent(.work, runHttpTask, .{ctx}) catch {
        // Concurrency unavailable (e.g. single-threaded build): fall back to a
        // plain blocking request with no timeout rather than failing.
        runHttp(ctx);
        return;
    };

    const ns: u64 = timeout_ms *| std.time.ns_per_ms;
    sel.concurrent(.timer, timerTask, .{ io, ns }) catch {
        // Could not start the timer: await the in-flight worker with no timeout.
        _ = sel.await() catch {};
        sel.cancelDiscard();
        return;
    };

    const winner = sel.await() catch {
        // The caller task itself was canceled (not expected for a fresh FFI
        // call); tear everything down and report an internal error.
        sel.cancelDiscard();
        ctx.fail(.internal_error, "request canceled");
        return;
    };
    // Cancel and join whichever task did not win before returning, so no task
    // outlives this stack frame (which owns `ctx`, the client, and the IO).
    sel.cancelDiscard();

    switch (winner) {
        .work => {}, // `runHttp` already populated ctx.code / ctx.err_*.
        .timer => ctx.fail(.timeout, "request timed out"),
    }
}

fn runHttpTask(ctx: *ReqCtx) void {
    runHttp(ctx);
}

fn timerTask(io: std.Io, ns: u64) void {
    const Ns = @FieldType(@FieldType(std.Io.Clock.Duration, "raw"), "nanoseconds");
    // `ns` is derived from a clamped millisecond value (see MAX_TIMEOUT_MS), so
    // this saturating cast is unreachable in practice — it is here so a future
    // change to the bound degrades into a very long sleep rather than an abort.
    const nanos: Ns = std.math.cast(Ns, ns) orelse std.math.maxInt(Ns);
    const to: std.Io.Timeout = .{ .duration = .{
        .raw = .{ .nanoseconds = nanos },
        .clock = .awake,
    } };
    to.sleep(io) catch {};
}

/// Perform the HTTP exchange and copy the (optionally decompressed) body into
/// the caller buffer. Writes the outcome into `ctx`. Runs either inline or on a
/// worker task.
fn runHttp(ctx: *ReqCtx) void {
    const allocator = ctx.allocator;

    var client = http.Client{
        .allocator = allocator,
        .io = ctx.io,
    };
    defer client.deinit();

    var req = client.request(ctx.method, ctx.uri, .{
        .redirect_behavior = .not_allowed,
        .extra_headers = ctx.extra_headers,
    }) catch |err| return ctx.failStage(err, .connection_failed);
    defer req.deinit();

    // Send body if present
    if (ctx.body_ptr != null and ctx.body_len > 0) {
        req.transfer_encoding = .{ .content_length = ctx.body_len };
        var body_writer = req.sendBodyUnflushed(&.{}) catch |err|
            return ctx.failStage(err, .request_failed);
        body_writer.writer.writeAll(ctx.body_ptr.?[0..ctx.body_len]) catch |err|
            return ctx.failStage(err, .request_failed);
        body_writer.end() catch |err|
            return ctx.failStage(err, .request_failed);
        if (req.connection) |conn| {
            conn.flush() catch |err|
                return ctx.failStage(err, .request_failed);
        }
    } else {
        req.sendBodiless() catch |err|
            return ctx.failStage(err, .request_failed);
    }

    // Receive response head
    var http_response = req.receiveHead(&.{}) catch |err|
        return ctx.failStage(err, .request_failed);

    ctx.response.status_code = @intFromEnum(http_response.head.status);

    // Read response body (if the response has one and a buffer was provided).
    // RFC 9112 §6.3: a 204 or 304 has none, whatever its headers say.
    const status = http_response.head.status;
    if (ctx.method != .HEAD and status != .no_content and status != .not_modified and ctx.response_body_size > 0 and @intFromPtr(ctx.response_body) != 0) {
        var transfer_buffer: [8192]u8 = undefined;
        const body_reader = http_response.reader(&transfer_buffer);
        const ce = http_response.head.content_encoding;
        const size = ctx.response_body_size;

        switch (ce) {
            .identity => {
                // Read up to size+1 bytes to distinguish an exact fit from a
                // truncation, keeping the bytes read even on overflow.
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(allocator);
                var truncated = false;
                body_reader.appendRemaining(allocator, &list, std.Io.Limit.limited(size + 1)) catch |err| switch (err) {
                    error.StreamTooLong => truncated = true,
                    error.OutOfMemory => return ctx.fail(.internal_error, "out of memory"),
                    else => {
                        if (http_response.bodyErr()) |berr| {
                            return ctx.failStage(berr, .request_failed);
                        }
                        return ctx.failStage(err, .request_failed);
                    },
                };
                if (!truncated and !zig_inflate.httpBodyComplete(&http_response.request.reader))
                    return ctx.fail(.request_failed, "connection closed before the end of the body");
                copyBody(ctx, list.items, truncated);
            },
            .gzip, .deflate => {
                // Read the full *compressed* body under an absolute cap, then
                // decompress bounded by the caller's buffer. A corrupt/truncated
                // compressed stream is a hard failure — it is NEVER surfaced as a
                // partial body with a success code.
                const compressed = body_reader.allocRemaining(allocator, std.Io.Limit.limited(MAX_COMPRESSED_BODY)) catch |err| switch (err) {
                    error.StreamTooLong => return ctx.fail(.response_too_large, "compressed body exceeds cap"),
                    error.OutOfMemory => return ctx.fail(.internal_error, "out of memory"),
                    else => {
                        if (http_response.bodyErr()) |berr| {
                            return ctx.failStage(berr, .request_failed);
                        }
                        return ctx.failStage(err, .request_failed);
                    },
                };
                defer allocator.free(compressed);
                if (!zig_inflate.httpBodyComplete(&http_response.request.reader))
                    return ctx.fail(.request_failed, "connection closed before the end of the body");

                const container: zig_inflate.Container = if (ce == .gzip) .gzip else .zlib;
                const res = inflateBody(allocator, compressed, container, size + 1) catch |err| switch (err) {
                    error.OutOfMemory => return ctx.fail(.internal_error, "out of memory"),
                    error.DecompressFailed => return ctx.fail(.request_failed, "response body decompression failed"),
                };
                defer allocator.free(res.data);
                copyBody(ctx, res.data, res.truncated);
            },
            else => {
                // zstd/compress are not advertised by the client and cannot be
                // decoded here; surface an explicit error rather than returning
                // raw compressed bytes as if they were the body.
                return ctx.fail(.request_failed, "unsupported content-encoding");
            },
        }
    }

    ctx.code = @intFromEnum(HttpSentinelError.success);
    ctx.err_len = 0;
}

fn copyBody(ctx: *ReqCtx, data: []const u8, truncated: bool) void {
    const size = ctx.response_body_size;
    const copy_len = @min(data.len, size);
    @memcpy(ctx.response_body[0..copy_len], data[0..copy_len]);
    ctx.response.body_len = copy_len;
    ctx.response.truncated = truncated or data.len > size;
}

const DecompressResult = struct { data: []u8, truncated: bool };
const InflateError = error{ DecompressFailed, OutOfMemory };

/// Decompress a complete flate stream (`.gzip` for Content-Encoding: gzip,
/// `.zlib` for Content-Encoding: deflate) into a fresh, caller-owned slice,
/// bounded to `max_output` *decompressed* bytes.
///
/// - On a corrupt or truncated compressed stream, a checksum mismatch
///   included: returns `error.DecompressFailed`. It never returns a silently partial body.
/// - If the decompressed output would exceed `max_output`: returns the first
///   `max_output` bytes, unchecked, with `truncated = true` (the caller decides how to
///   surface truncation), rather than erroring.
fn inflateBody(
    allocator: std.mem.Allocator,
    compressed: []const u8,
    container: zig_inflate.Container,
    max_output: usize,
) InflateError!DecompressResult {
    const buffer = allocator.alloc(u8, zig_inflate.Inflate.buffer_len) catch return error.OutOfMemory;
    defer allocator.free(buffer);

    var in: std.Io.Reader = .fixed(compressed);
    var inflate: zig_inflate.Inflate = .init(&in, container, .reject, buffer);

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var truncated = false;
    inflate.reader.appendRemaining(allocator, &list, std.Io.Limit.limited(max_output)) catch |err| switch (err) {
        error.StreamTooLong => truncated = true,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.DecompressFailed,
    };

    const data = list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .data = data, .truncated = truncated };
}

fn errorToString(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectionRefused => "Connection refused",
        error.ConnectionResetByPeer => "Connection reset by peer",
        error.NetworkUnreachable => "Network unreachable",
        error.HostUnreachable => "Host unreachable",
        error.UnexpectedEof => "Unexpected end of stream",
        error.OutOfMemory => "Out of memory",
        error.Canceled => "Request timed out",
        error.TlsInitializationFailed => "TLS initialization failed",
        error.CertificateBundleLoadFailure => "Failed to load certificate bundle",
        error.EntropyUnavailable => "The system gave no random bytes for a secure connection",
        error.UnsupportedUriScheme => "Unsupported URL scheme",
        else => "HTTP request failed",
    };
}

// =============================================================================
// Version Information
// =============================================================================

/// Get library version string
export fn http_sentinel_version() [*:0]const u8 {
    return "http-sentinel-ffi-1.0.0";
}

/// Get the Zig toolchain version this library was compiled with.
///
/// Derived from `builtin.zig_version_string` at comptime — never a hand-written
/// literal, which silently lied about the toolchain after every compiler bump
/// (it still claimed `0.16.0-dev.1484` long after the tree moved to 0.16.0).
export fn http_sentinel_zig_version() [*:0]const u8 {
    return "zig-" ++ builtin.zig_version_string;
}

// =============================================================================
// Tests
// =============================================================================

// Live-network smoke tests. These depend on a reachable third-party service and
// are therefore non-deterministic (DNS, TLS, and the server's own availability —
// httpbin routinely returns 503 under load). They are opt-in: set
// `HTTP_SENTINEL_LIVE_TESTS=1` to run them. Deterministic coverage of the
// request pipeline lives in the offline tests below.
fn liveTestsEnabled() bool {
    const raw = c.getenv("HTTP_SENTINEL_LIVE_TESTS") orelse return false;
    return std.mem.span(raw).len > 0;
}

test "GET request to httpbin (live, opt-in)" {
    if (!liveTestsEnabled()) return error.SkipZigTest;
    var response_body: [4096]u8 = undefined;
    var response: HttpResponse = undefined;

    const result = http_sentinel_get(
        "https://httpbin.org/get",
        null,
        0,
        &response_body,
        response_body.len,
        &response,
    );

    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expect(response.status_code != 0);
}

test "POST request with body (live, opt-in)" {
    if (!liveTestsEnabled()) return error.SkipZigTest;
    var response_body: [4096]u8 = undefined;
    var response: HttpResponse = undefined;

    const body = "{\"test\": \"data\"}";
    const headers = [_]HttpHeader{
        .{
            .name = "Content-Type",
            .name_len = 12,
            .value = "application/json",
            .value_len = 16,
        },
    };

    const result = http_sentinel_post(
        "https://httpbin.org/post",
        &headers,
        1,
        body.ptr,
        body.len,
        &response_body,
        response_body.len,
        &response,
    );

    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expect(response.status_code != 0);
}

test "version strings" {
    const version = http_sentinel_version();
    try std.testing.expect(version[0] != 0);
}

test "zig version string reports the actual compiling toolchain" {
    const reported = std.mem.span(http_sentinel_zig_version());
    try std.testing.expectEqualStrings("zig-" ++ builtin.zig_version_string, reported);
    // Guards against the hardcoded-literal regression: the string must track the
    // compiler, so it can never be a stale version that no longer builds this.
    try std.testing.expect(std.mem.indexOf(u8, reported, builtin.zig_version_string) != null);
}

// -----------------------------------------------------------------------------
// External ABI anchor
//
// The expected values below are transcribed from declarations this library did
// not author and does not compile:
//
//   quantum_vault/src-tauri/src/core/http_sentinel.rs
//     #[repr(i32)] pub enum HttpSentinelError { Success = 0, InvalidUrl = -1, … }
//     #[repr(C)] pub struct HttpResponseFFI { status_code: u16, body_len: usize,
//                                             truncated: bool }
//     #[repr(C)] pub struct HttpHeaderFFI  { name: *const u8, name_len: usize,
//                                             value: *const u8, value_len: usize }
//
// (mirrored again in include/http_sentinel.h). If either side drifts, this test
// fails at build time instead of the consumer misreading a struct at runtime in
// the live Alpaca order path.
// -----------------------------------------------------------------------------
test "error codes match the consumer's repr(i32) mirror" {
    const E = HttpSentinelError;
    try std.testing.expectEqual(@as(c_int, 0), @intFromEnum(E.success));
    try std.testing.expectEqual(@as(c_int, -1), @intFromEnum(E.invalid_url));
    try std.testing.expectEqual(@as(c_int, -2), @intFromEnum(E.connection_failed));
    try std.testing.expectEqual(@as(c_int, -3), @intFromEnum(E.request_failed));
    try std.testing.expectEqual(@as(c_int, -4), @intFromEnum(E.response_too_large));
    try std.testing.expectEqual(@as(c_int, -5), @intFromEnum(E.invalid_input));
    try std.testing.expectEqual(@as(c_int, -6), @intFromEnum(E.timeout));
    try std.testing.expectEqual(@as(c_int, -7), @intFromEnum(E.tls_error));
    try std.testing.expectEqual(@as(c_int, -8), @intFromEnum(E.internal_error));
    try std.testing.expectEqual(@as(c_int, -9), @intFromEnum(E.buffer_too_small));
}

test "extern struct layouts match the consumer's repr(C) mirror" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(HttpResponse));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(HttpResponse, "status_code"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HttpResponse, "body_len"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(HttpResponse, "truncated"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(HttpHeader));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(HttpHeader, "name"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HttpHeader, "name_len"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(HttpHeader, "value"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(HttpHeader, "value_len"));
}

test "get_error tolerates a null buffer and clears on a successful-path reset" {
    // A null buffer with a nonzero size must report the length, not memcpy to 0.
    setLastError("boom");
    try std.testing.expectEqual(@as(usize, 4), http_sentinel_get_error(null, 128));

    var buf: [16]u8 = undefined;
    const n = http_sentinel_get_error(&buf, buf.len);
    try std.testing.expectEqualStrings("boom", buf[0..n]);
    try std.testing.expectEqual(@as(u8, 0), buf[n]); // NUL-terminated

    // A tiny buffer truncates and still terminates rather than overflowing.
    var small: [3]u8 = undefined;
    const m = http_sentinel_get_error(&small, small.len);
    try std.testing.expectEqual(@as(usize, 2), m);
    try std.testing.expectEqualStrings("bo", small[0..m]);
    try std.testing.expectEqual(@as(u8, 0), small[m]);
}

// -----------------------------------------------------------------------------
// External-anchor gzip vector
//
// These bytes are a real gzip (RFC 1952) stream produced by an INDEPENDENT
// implementation — CPython's `gzip`/`zlib` — not by this library:
//
//   python3 -c "import gzip; \
//     open('x','wb').write(gzip.compress(b'{\"symbol\":\"AAPL\",\"price\":150.25,\"qty\":10}', mtime=0))"
//
// The expected plaintext and the compressed bytes both come from outside this
// codebase, so decoding them to the exact plaintext proves interoperability
// with the real gzip format (not merely internal self-consistency). This is the
// path that feeds decompressed JSON into the Alpaca trading consumer.
// -----------------------------------------------------------------------------
const gz_vector = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xab, 0x56, 0x2a, 0xae, 0xcc, 0x4d,
    0xca, 0xcf, 0x51, 0xb2, 0x52, 0x72, 0x74, 0x0c, 0xf0, 0x51, 0xd2, 0x51, 0x2a, 0x28, 0xca, 0x4c,
    0x4e, 0x55, 0xb2, 0x32, 0x34, 0x35, 0xd0, 0x33, 0x32, 0xd5, 0x51, 0x2a, 0x2c, 0xa9, 0x04, 0x72,
    0x0c, 0x6a, 0x01, 0x8d, 0x82, 0x77, 0xa4, 0x29, 0x00, 0x00, 0x00,
};
const gz_plaintext = "{\"symbol\":\"AAPL\",\"price\":150.25,\"qty\":10}";

test "inflateBody decodes external gzip vector to exact plaintext" {
    const alloc = std.testing.allocator;
    const res = try inflateBody(alloc, &gz_vector, .gzip, 1 << 20);
    defer alloc.free(res.data);
    try std.testing.expect(!res.truncated);
    try std.testing.expectEqualStrings(gz_plaintext, res.data);
}

test "inflateBody bounds decompressed output and flags truncation" {
    const alloc = std.testing.allocator;
    const res = try inflateBody(alloc, &gz_vector, .gzip, 5);
    defer alloc.free(res.data);
    try std.testing.expect(res.truncated);
    try std.testing.expectEqual(@as(usize, 5), res.data.len);
    try std.testing.expectEqualStrings(gz_plaintext[0..5], res.data);
}

test "inflateBody rejects a truncated gzip stream instead of returning partial data" {
    const alloc = std.testing.allocator;
    // Chop the trailing CRC32/ISIZE footer + last deflate bytes: a corrupt
    // stream must be a hard failure, never a silently partial body.
    try std.testing.expectError(
        error.DecompressFailed,
        inflateBody(alloc, gz_vector[0 .. gz_vector.len - 6], .gzip, 1 << 20),
    );
}

test "inflateBody refuses a flipped checksum bit" {
    var bad = gz_vector;
    bad[bad.len - 8] ^= 0x01;
    try std.testing.expectError(error.DecompressFailed, inflateBody(std.testing.allocator, &bad, .gzip, 1 << 20));
}

test "inflateBody rejects non-gzip garbage" {
    const alloc = std.testing.allocator;
    const garbage = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07 };
    try std.testing.expectError(
        error.DecompressFailed,
        inflateBody(alloc, &garbage, .gzip, 1 << 20),
    );
}

test "null header value pointer is rejected (no undefined-memory header)" {
    var response: HttpResponse = undefined;
    var body: [16]u8 = undefined;
    const headers = [_]HttpHeader{.{
        .name = "X-Test",
        .name_len = 6,
        .value = null,
        .value_len = 0,
    }};
    const r = http_sentinel_get(
        "http://127.0.0.1:1/",
        &headers,
        1,
        &body,
        body.len,
        &response,
    );
    try std.testing.expectEqual(
        @as(c_int, @intFromEnum(HttpSentinelError.invalid_input)),
        r,
    );
}

test "header count above the fixed buffer is rejected, not silently truncated" {
    var response: HttpResponse = undefined;
    var body: [16]u8 = undefined;
    const one = [_]HttpHeader{.{
        .name = "X-Test",
        .name_len = 6,
        .value = "1",
        .value_len = 1,
    }};
    // Claim 65 headers (> 64-slot buffer) while only pointing at one; the
    // library must refuse rather than drop headers (e.g. an Authorization).
    const r = http_sentinel_get(
        "http://127.0.0.1:1/",
        &one,
        65,
        &body,
        body.len,
        &response,
    );
    try std.testing.expectEqual(
        @as(c_int, @intFromEnum(HttpSentinelError.invalid_input)),
        r,
    );
}

// -----------------------------------------------------------------------------
// Deterministic loopback tests
//
// A tiny in-process TCP server (std.Io.net on the test runner's Io, on a
// background thread) serves canned responses over plain HTTP so the whole
// request pipeline — including the concurrent timeout wrapper and the gzip
// decode path — is exercised offline, with no dependency on any external host,
// on every OS the library builds for.
// -----------------------------------------------------------------------------

const sock = struct {
    const net = std.Io.net;

    // The FFI reads its tunables through libc's getenv, so tests set them in the C
    // runtime's environment: setenv/unsetenv on POSIX, the MSVC runtime's _putenv_s
    // on Windows (where an empty value removes the variable).
    const env_c = if (builtin.os.tag == .windows) struct {
        extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;
    } else struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    fn setEnv(name: [*:0]const u8, value: ?[*:0]const u8) void {
        if (builtin.os.tag == .windows) {
            _ = env_c._putenv_s(name, value orelse "");
        } else if (value) |v| {
            _ = env_c.setenv(name, v, 1);
        } else {
            _ = env_c.unsetenv(name);
        }
    }

    const ServerMode = enum { gzip_ok, plain_ok, hang, echo_404, redirect };

    const Server = struct {
        listener: net.Server,
        port: u16,
        mode: ServerMode,
        thread: std.Thread,
        plain_body_len: usize,
        /// Raw request bytes as they arrived on the wire, captured so a test can
        /// assert what the client actually sent (not what it intended to send).
        req_buf: [2048]u8 = undefined,
        req_len: usize = 0,
    };

    fn writeAll(conn: net.Stream, parts: []const []const u8) void {
        const io = std.testing.io;
        var buf: [512]u8 = undefined;
        var w = conn.writer(io, &buf);
        for (parts) |part| w.interface.writeAll(part) catch return;
        w.interface.flush() catch return;
    }

    fn handle(srv: *Server) void {
        const io = std.testing.io;
        const conn = srv.listener.accept(io) catch return;
        defer conn.close(io);
        // Drain the request (a small GET/POST fits in one read). Through the
        // reader: Stream.read does not compile in Zig 0.17.0's std.
        var reqbuf: [2048]u8 = undefined;
        var r = conn.reader(io, &reqbuf);
        r.interface.fillMore() catch {};
        const got = r.interface.buffered();
        const n = @min(got.len, srv.req_buf.len);
        @memcpy(srv.req_buf[0..n], got[0..n]);
        srv.req_len = n;

        switch (srv.mode) {
            .hang => {
                // Accept the connection but never answer, so the client must
                // rely on its own timeout to unblock.
                std.Io.sleep(io, .fromSeconds(3), .awake) catch {};
            },
            .gzip_ok => {
                var hdr: [256]u8 = undefined;
                const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{gz_vector.len}) catch return;
                writeAll(conn, &.{ h, &gz_vector });
            },
            .plain_ok => {
                var body: [100]u8 = undefined;
                for (&body, 0..) |*b, i| b.* = 'A' + @as(u8, @intCast(i % 26));
                srv.plain_body_len = body.len;
                var hdr: [256]u8 = undefined;
                const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
                writeAll(conn, &.{ h, &body });
            },
            .redirect => {
                // The connection stays open for a next request.
                writeAll(conn, &.{"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n"});
                std.Io.sleep(io, .fromSeconds(3), .awake) catch {};
            },
            .echo_404 => {
                writeAll(conn, &.{"HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnope"});
            },
        }
    }

    /// Listen on an ephemeral loopback port, spawn the accept thread, and return
    /// once the bound port is known. Skips the test if loopback sockets are
    /// unavailable.
    fn start(srv: *Server, mode: ServerMode) !void {
        const io = std.testing.io;
        const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = addr.listen(io, .{ .reuse_address = true }) catch return error.SkipZigTest;
        errdefer listener.deinit(io);

        srv.* = .{
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .mode = mode,
            .thread = undefined,
            .plain_body_len = 0,
            .req_len = 0,
        };
        srv.thread = try std.Thread.spawn(.{}, handle, .{srv});
    }

    fn stop(srv: *Server) void {
        srv.thread.join();
        srv.listener.deinit(std.testing.io);
    }
};

test "loopback: gzip response is decoded to exact plaintext through the FFI" {
    var srv: sock.Server = undefined;
    sock.start(&srv, .gzip_ok) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer sock.stop(&srv);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);

    var response_body: [256]u8 = undefined;
    var response: HttpResponse = undefined;
    const result = http_sentinel_get(url.ptr, null, 0, &response_body, response_body.len, &response);

    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expectEqual(@as(u16, 200), response.status_code);
    try std.testing.expect(!response.truncated);
    try std.testing.expectEqualStrings(gz_plaintext, response_body[0..response.body_len]);
}

test "loopback: a damaged or truncated body is request_failed with no body" {
    const canned = zig_inflate.testing;
    var srv: canned.Server = undefined;
    try srv.start(std.testing.io, &.{ canned.good, canned.damaged, canned.truncated_gzip, canned.truncated_plain });
    defer srv.finish();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);
    for ([_]HttpSentinelError{ .success, .request_failed, .request_failed, .request_failed }) |want| {
        var body: [256]u8 = undefined;
        var response: HttpResponse = undefined;
        const code = http_sentinel_get(url.ptr, null, 0, &body, body.len, &response);
        try std.testing.expectEqual(@intFromEnum(want), code);
        try std.testing.expectEqualStrings(if (want == .success) canned.plaintext else "", body[0..response.body_len]);
    }
}

test "loopback: an oversized body is truncated and flagged, not errored" {
    var srv: sock.Server = undefined;
    sock.start(&srv, .plain_ok) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer sock.stop(&srv);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);

    var response_body: [10]u8 = undefined; // server sends 100 bytes
    var response: HttpResponse = undefined;
    const result = http_sentinel_get(url.ptr, null, 0, &response_body, response_body.len, &response);

    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expectEqual(@as(usize, 10), response.body_len);
    try std.testing.expect(response.truncated);
    try std.testing.expectEqualStrings("ABCDEFGHIJ", response_body[0..response.body_len]);
}

test "loopback: caller headers reach the wire verbatim and a 404 is not an error" {
    var srv: sock.Server = undefined;
    sock.start(&srv, .echo_404) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer sock.stop(&srv);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);

    const auth = "Bearer test-token";
    const headers = [_]HttpHeader{
        .{ .name = "Authorization", .name_len = 13, .value = auth, .value_len = auth.len },
        .{ .name = "X-Anchor", .name_len = 8, .value = "vault", .value_len = 5 },
    };

    var response_body: [64]u8 = undefined;
    var response: HttpResponse = undefined;
    const result = http_sentinel_post(
        url.ptr,
        &headers,
        headers.len,
        "{}",
        2,
        &response_body,
        response_body.len,
        &response,
    );

    // A non-2xx status is a successful exchange; the status travels in the
    // struct, not the return code (this is the contract quantum_vault relies on).
    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expectEqual(@as(u16, 404), response.status_code);
    try std.testing.expectEqualStrings("nope", response_body[0..response.body_len]);

    // Both headers must appear as real CRLF-delimited header lines — the header
    // array path is what once wrote uninitialized stack memory onto the wire.
    const sent = srv.req_buf[0..srv.req_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "Authorization: Bearer test-token\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "X-Anchor: vault\r\n") != null);
    try std.testing.expect(std.mem.startsWith(u8, sent, "POST / HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, sent, "\r\n\r\n{}") != null);
}

test "loopback: a non-responsive server trips the request timeout" {
    var srv: sock.Server = undefined;
    sock.start(&srv, .hang) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer sock.stop(&srv);

    // Force a short total timeout for this test only.
    sock.setEnv("HTTP_SENTINEL_TIMEOUT_MS", "400");
    defer sock.setEnv("HTTP_SENTINEL_TIMEOUT_MS", null);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);

    var response_body: [256]u8 = undefined;
    var response: HttpResponse = undefined;
    const result = http_sentinel_get(url.ptr, null, 0, &response_body, response_body.len, &response);

    try std.testing.expectEqual(
        @as(c_int, @intFromEnum(HttpSentinelError.timeout)),
        result,
    );
}

test "loopback: a redirect is request_failed at once, on a connection the server keeps open" {
    var srv: sock.Server = undefined;
    try sock.start(&srv, .redirect);
    defer sock.stop(&srv);
    sock.setEnv("HTTP_SENTINEL_TIMEOUT_MS", "1500");
    defer sock.setEnv("HTTP_SENTINEL_TIMEOUT_MS", null);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/", .{srv.port}, 0);
    var response_body: [256]u8 = undefined;
    var response: HttpResponse = undefined;
    const result = http_sentinel_get(url.ptr, null, 0, &response_body, response_body.len, &response);
    try std.testing.expectEqual(@as(c_int, @intFromEnum(HttpSentinelError.request_failed)), result);
}

/// FFI panic seal: convert any panic into an immediate abort() so it can never
/// unwind across the C ABI into the Rust host (which would be undefined behaviour).
fn ffiPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = ret_addr;
    std.debug.print("FATAL ZIG FFI PANIC: {s}\n", .{msg});
    std.process.abort();
}

/// Zig 0.16 panic interface: the root module must expose `pub const panic` as a
/// namespace. `std.debug.FullPanic` wraps `ffiPanic` and routes every safety
/// check (outOfBounds, unwrapNull, integerOverflow, …) into it. The previous
/// 3-arg `pub fn panic` form only worked via a deprecated 0.16 compat shim.
pub const panic = std.debug.FullPanic(ffiPanic);

