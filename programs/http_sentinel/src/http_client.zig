// Copyright (c) 2025 QUANTUM ENCODING LTD
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

const std = @import("std");
const http = std.http;
const net_policy = @import("net_policy.zig");
const ca = @import("ca.zig");
const sse = @import("sse.zig");
const runtime = @import("runtime.zig");
const http_date = @import("http_date.zig");
const zig_inflate = @import("zig_inflate");

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that http_sentinel needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

pub const AddressPolicy = net_policy.AddressPolicy;

/// String-level SSRF check (no DNS). See `net_policy.isPrivateRedirect`.
pub const isPrivateRedirect = net_policy.isPrivateRedirect;

/// RFC 9110 §5.6.2 `tchar`.
fn isTchar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// RFC 9110 §5.1: `field-name = token`, `token = 1*tchar`.
pub fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!isTchar(c)) return false;
    return true;
}

/// RFC 9110 §5.5: a field value is built from VCHAR, obs-text, SP and HTAB.
/// CR, LF, NUL and every other control byte are refused.
pub fn isValidHeaderValue(value: []const u8) bool {
    for (value) |c| switch (c) {
        '\t', ' ', 0x21...0x7e, 0x80...0xff => {},
        else => return false,
    };
    return true;
}

/// Refuse outbound headers that are not RFC 9110 field lines.
fn validateHeaders(headers: []const http.Header) !void {
    for (headers) |header| {
        if (!isValidHeaderName(header.name)) return error.InvalidHeader;
        if (!isValidHeaderValue(header.value)) return error.InvalidHeader;
    }
}

/// Headers that may follow a redirect to another origin. Everything else a
/// caller set (Authorization, Cookie, x-api-key, x-goog-api-key, …) is
/// dropped, so a redirect cannot carry credentials to a host the caller did
/// not name.
const cross_origin_safe_headers = [_][]const u8{
    "accept", "accept-encoding", "accept-language", "cache-control", "content-type", "pragma", "user-agent",
};

fn isCrossOriginSafe(name: []const u8) bool {
    for (cross_origin_safe_headers) |safe| {
        if (std.ascii.eqlIgnoreCase(name, safe)) return true;
    }
    return false;
}

fn defaultPort(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
    return null;
}

/// RFC 6454 origin equality: scheme, host and port.
fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    const pa = a.port orelse defaultPort(a.scheme) orelse return false;
    const pb = b.port orelse defaultPort(b.scheme) orelse return false;
    if (pa != pb) return false;
    var ba: [256]u8 = undefined;
    var bb: [256]u8 = undefined;
    const ha = (a.host orelse return false).toRaw(&ba) catch return false;
    const hb = (b.host orelse return false).toRaw(&bb) catch return false;
    return std.ascii.eqlIgnoreCase(ha, hb);
}

/// Caller headers that std.http.Client also emits on its own. They go through
/// its override slots, so each is sent once with the caller's value.
const Split = struct {
    std_headers: http.Client.Request.Headers,
    extra: []http.Header,
};

/// The client frames the message itself: a Content-Length the caller set is
/// dropped when it is right and refused when it is not, and so is any
/// Transfer-Encoding, since a server and a proxy that each believe another one
/// disagree on where the request ends (RFC 9112 §11.2). `length` is a
/// Content-Length to add, for a body that std does not frame.
fn splitHeaders(gpa: std.mem.Allocator, headers: []const http.Header, body_len: u64, length: ?[]const u8) !Split {
    var std_headers: http.Client.Request.Headers = .{};
    var extra: std.ArrayList(http.Header) = .empty;
    errdefer extra.deinit(gpa);
    if (length) |n| try extra.append(gpa, .{ .name = "content-length", .value = n });
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) return error.InvalidHeader;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            const stated = std.fmt.parseInt(u64, h.value, 10) catch return error.InvalidHeader;
            if (stated != body_len) return error.InvalidHeader;
            continue;
        }
        const slot: ?*http.Client.Request.Headers.Value =
            if (std.ascii.eqlIgnoreCase(h.name, "host")) &std_headers.host //
            else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) &std_headers.authorization //
            else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) &std_headers.user_agent //
            else if (std.ascii.eqlIgnoreCase(h.name, "connection")) &std_headers.connection //
            else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) &std_headers.accept_encoding //
            else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) &std_headers.content_type //
            else null;
        if (slot) |v| {
            // RFC 9110 §5.3: none of these is a list field; the first wins.
            if (v.* == .default) v.* = .{ .override = h.value };
        } else {
            try extra.append(gpa, h);
        }
    }
    return .{ .std_headers = std_headers, .extra = try extra.toOwnedSlice(gpa) };
}

/// A redirect may only lead to http or https, and never from https down to
/// plaintext http, where the request would travel unencrypted.
pub fn checkRedirectTarget(current: std.Uri, next: std.Uri) error{ UnsupportedUriScheme, InsecureRedirect }!void {
    if (defaultPort(next.scheme) == null) return error.UnsupportedUriScheme;
    if (std.ascii.eqlIgnoreCase(current.scheme, "https") and !std.ascii.eqlIgnoreCase(next.scheme, "https"))
        return error.InsecureRedirect;
}

/// The redirect statuses RFC 9110 §15.4 defines with a Location to follow.
fn isFollowableRedirect(status: http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

/// RFC 9110 §9.2.2: PUT, DELETE and the safe methods. Sending one twice has
/// the same intended effect as sending it once.
pub fn isIdempotentMethod(method: http.Method) bool {
    return switch (method) {
        .GET, .HEAD, .OPTIONS, .TRACE, .PUT, .DELETE => true,
        else => false,
    };
}

/// A request body: in memory, or read while it is sent.
const Content = union(enum) {
    bytes: []const u8,
    source: HttpClient.BodySource,

    fn len(content: Content) u64 {
        return switch (content) {
            .bytes => |b| b.len,
            .source => |s| s.length,
        };
    }

    /// Errors of the source have names of their own: `ReadFailed` would be
    /// taken for the connection's.
    /// `progress` learns of every piece the connection takes.
    fn writeTo(content: Content, w: *std.Io.Writer, progress: *SendProgress) (HttpClient.BodySource.Error || error{WriteFailed})!void {
        const source = switch (content) {
            .bytes => |b| {
                var rest = b;
                while (rest.len > 0) {
                    const piece = rest[0..@min(rest.len, 16384)];
                    try progress.write(w, piece);
                    rest = rest[piece.len..];
                }
                return;
            },
            .source => |s| s,
        };
        const reader = try source.open(source.ctx);
        var buffer: [16384]u8 = undefined;
        var left = source.length;
        while (left > 0) {
            const chunk = buffer[0..@intCast(@min(left, buffer.len))];
            const n = reader.readSliceShort(chunk) catch return error.BodyReadFailed;
            if (n < chunk.len) return error.BodyTooShort;
            try progress.write(w, chunk);
            left -= n;
        }
    }
};

/// Says from another thread whether the connection is what a body waits for.
const SendProgress = struct {
    /// Odd while a write to the connection is under way.
    steps: std.atomic.Value(u64) = .init(0),

    fn write(p: *SendProgress, w: *std.Io.Writer, bytes: []const u8) error{WriteFailed}!void {
        p.enter();
        defer p.leave();
        try w.writeAll(bytes);
    }
    fn enter(p: *SendProgress) void {
        _ = p.steps.fetchAdd(1, .monotonic);
    }
    fn leave(p: *SendProgress) void {
        _ = p.steps.fetchAdd(1, .monotonic);
    }
};

/// The body to send for what the caller gave. See `HttpClient.request`.
fn contentFor(method: http.Method, body: ?[]const u8) error{BodyNotAllowed}!?[]const u8 {
    if (method.requestHasBody()) return body orelse "";
    if (body != null and method != .DELETE) return error.BodyNotAllowed;
    return body;
}

/// Interim (1xx) responses accepted before the final one.
const max_interim_responses = 16;

/// The body of a redirect response is read, to keep the connection, only up
/// to this declared length; otherwise the connection is closed.
const max_redirect_drain: u64 = 64 * 1024;

/// What is known about the latest request, for deciding whether it may be sent
/// again. See `retry.mayRetry`.
pub const Outcome = struct {
    /// Some of the request may have reached a server. False means it is
    /// certain that nothing was sent.
    sent: bool = false,
    /// Status of the final response, once its head arrived.
    status: ?http.Status = null,
    /// The final response's Retry-After (RFC 9110 §10.2.3), in milliseconds
    /// from its arrival.
    retry_after_ms: ?u64 = null,
    /// The response came before the whole request body was sent, and sending
    /// stopped there: the server refused the upload. Its status is never 2xx.
    body_cut: bool = false,
};

/// A pure-Zig HTTP/1.1 client over `std.http.Client`, safe to share only
/// within one thread (use one client per worker).
pub const HttpClient = struct {
    allocator: std.mem.Allocator,
    /// Set by `init`: this client holds a reference on the process-wide
    /// runtime. False when the Io handle came from the caller.
    owns_runtime: bool,
    /// The Io handle every request is driven through. With `initWithIo` the
    /// caller owns it and must keep it alive for the lifetime of this client.
    io_handle: std.Io,
    client: http.Client,
    /// Captured response body when an SSE streaming request returned a 4xx/5xx
    /// status. Owned by `allocator` and freed by `deinit` (or on the next
    /// failed call). Lets callers surface the upstream error message to the
    /// user instead of an opaque ApiRequestFailed.
    last_sse_error_body: ?[]u8 = null,
    /// Which destinations requests may reach. See `AddressPolicy`.
    address_policy: AddressPolicy = .default,
    /// Deadline for every call whose `RequestOptions.timeout_ns` is 0 or that
    /// takes no options. 0 means none. See `RequestOptions.timeout_ns`.
    request_timeout_ns: u64 = 0,
    /// Set by every call, successful or not.
    last_outcome: Outcome = .{},
    /// See `ensureRandomness`.
    randomness_checked: std.atomic.Value(bool) = .init(false),

    /// Initialize a client on the process-wide `std.Io.Threaded` runtime
    /// (pure Zig — no libc; see `runtime.zig`). Suitable for any hosted target.
    pub fn init(allocator: std.mem.Allocator) !HttpClient {
        var self = initWithIo(allocator, runtime.acquire());
        self.owns_runtime = true;
        return self;
    }

    /// Initialize against a caller-supplied Io handle. This is the seam for
    /// running on a non-default backend — a Zigix `std.Io` implementation, or a
    /// single-threaded `std.Io.Threaded` (`init_single_threaded`) on a
    /// single-core target such as a fresh Zigix bring-up. The caller retains
    /// ownership of the Io runtime; `deinit` will not tear it down.
    pub fn initWithIo(allocator: std.mem.Allocator, io_handle: std.Io) HttpClient {
        return .{
            .allocator = allocator,
            .owns_runtime = false,
            .io_handle = io_handle,
            .client = http.Client{
                .allocator = allocator,
                .io = io_handle,
            },
        };
    }

    /// Pin the timestamp used for TLS certificate validity checks. Required on
    /// targets whose `CLOCK_REALTIME` is not real wall time (e.g. a kernel with
    /// a boot-relative clock, which would read ~1970 and reject every valid
    /// certificate). On its own this also stops `std.http.Client` from loading
    /// the system trust store, so pair it with `setCaBundle`/`setCaBundlePem`.
    /// Call before the first HTTPS request.
    pub fn setCertValidationTime(self: *HttpClient, ts: std.Io.Timestamp) void {
        self.client.now = ts;
    }

    /// Use `bundle` as the only trust anchors. The system trust store is never
    /// read: `std.http.Client` scans the filesystem only while its validation
    /// time is unset, so this sets it to the current real time unless
    /// `setCertValidationTime` already pinned one. Ownership of `bundle`
    /// transfers to the client, which frees it in `deinit`.
    pub fn setCaBundle(self: *HttpClient, bundle: std.crypto.Certificate.Bundle) void {
        self.client.ca_bundle.deinit(self.allocator);
        self.client.ca_bundle = bundle;
        if (self.client.now == null) self.client.now = std.Io.Timestamp.now(self.io_handle, .real);
    }

    /// Parse PEM `CERTIFICATE` blocks from memory and use them as the only
    /// trust anchors, as `setCaBundle` does. Certificates already expired at
    /// the validation time are skipped, as the system-store loader does.
    pub fn setCaBundlePem(self: *HttpClient, pem: []const u8) !void {
        const now = self.client.now orelse std.Io.Timestamp.now(self.io_handle, .real);
        const bundle = try ca.bundleFromPem(self.allocator, pem, now.toSeconds());
        self.setCaBundle(bundle);
        self.client.now = now;
    }

    /// Get the Io handle for timing, sleep, random, etc.
    pub fn io(self: *HttpClient) std.Io {
        return self.io_handle;
    }

    /// Stash a copy of `body` into `last_sse_error_body` so streaming AI
    /// clients can surface the upstream error reason. Best-effort: on OOM
    /// the field stays null. Always frees the previous capture.
    pub fn captureError(self: *HttpClient, body: []const u8) void {
        self.clearCapturedError();
        self.last_sse_error_body = self.allocator.dupe(u8, body) catch null;
    }

    /// Drop the captured error body, if any.
    pub fn clearCapturedError(self: *HttpClient) void {
        if (self.last_sse_error_body) |b| self.allocator.free(b);
        self.last_sse_error_body = null;
    }

    /// Clean up client resources
    pub fn deinit(self: *HttpClient) void {
        self.clearCapturedError();
        self.client.deinit();
        if (self.owns_runtime) runtime.release();
    }

    /// Response structure containing status code and body
    pub const Response = struct {
        status: http.Status,
        body: []u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Response) void {
            self.allocator.free(self.body);
        }
    };

    /// Streaming response — body was piped directly to a caller-supplied Writer.
    /// No buffered body slice. Used by the *StreamToWriter methods for memory-bound
    /// workloads like the Universal Batch API where 50 MB+ bodies × 100 concurrent
    /// workers would OOM a Cloud Run container.
    pub const StreamedResponse = struct {
        status: http.Status,
        bytes_written: u64,
    };

    /// A response of a `requestStream` call, before its body. Everything here
    /// is valid only until the `Receiver` function it was given to returns.
    pub const ResponseHead = struct {
        status: http.Status,
        /// Every field line in the order received, repeats included.
        headers: []const http.Header,
        /// The status line and field lines as the server sent them, with the
        /// empty line that ends them.
        bytes: []const u8,
        /// The URL that answered. For the final response, after any redirects.
        url: []const u8,
        redirects: u8,
        /// False when no body follows, whatever the headers say: HEAD, 204, 304.
        has_body: bool,

        /// The first field with this name, compared without regard to case.
        pub fn header(self: *const ResponseHead, name: []const u8) ?[]const u8 {
            for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
            return null;
        }
    };

    /// Where a `requestStream` call delivers its response.
    pub const Receiver = struct {
        ctx: ?*anyopaque = null,
        /// Called once, when the final response's head has arrived and before
        /// any of its body. The body is written to the writer it returns; null
        /// ends the call there, and the connection is closed. With a deadline
        /// this runs on another thread while the caller waits.
        head: *const fn (response: *const ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer,
        /// Called for each redirect response, before anything is decided about
        /// following it: its `url` is the one that sent it.
        redirect: ?*const fn (response: *const ResponseHead, ctx: ?*anyopaque) void = null,
    };

    /// A request body read while it is sent, for one too large for memory.
    pub const BodySource = struct {
        /// Exactly how many bytes are sent. More in the reader are left there.
        length: u64,
        ctx: ?*anyopaque = null,
        /// The reader, at the body's first byte. Called each time the body is
        /// sent: again after a 307 or 308 redirect, and when a kept connection
        /// turns out to be closed and the method may be repeated. A source that
        /// cannot start over returns `error.BodyUnavailable`, which ends the
        /// call. With a deadline this runs on another thread while the caller
        /// waits.
        open: *const fn (ctx: ?*anyopaque) error{BodyUnavailable}!*std.Io.Reader,

        pub const Error = error{
            BodyUnavailable,
            /// The reader failed. The request was cut off.
            BodyReadFailed,
            /// The reader ended before `length`. The request was cut off.
            BodyTooShort,
        };
    };

    pub const StreamResult = struct {
        status: http.Status,
        bytes_written: u64,
        /// False when `Receiver.head` returned null and there was a body.
        complete: bool,
    };

    /// Response with an extracted custom header value
    pub const ResponseWithHeader = struct {
        status: http.Status,
        body: []u8,
        header_value: ?[]u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *ResponseWithHeader) void {
            self.allocator.free(self.body);
            if (self.header_value) |v| self.allocator.free(v);
        }
    };

    /// Response that keeps its header section.
    pub const FullResponse = struct {
        status: http.Status,
        /// Every field line of the final response, in the order received,
        /// repeats included. They describe the message as it was sent:
        /// `body` is already decoded, so Content-Encoding no longer applies to
        /// it and Content-Length need not match it.
        headers: []http.Header,
        body: []u8,
        allocator: std.mem.Allocator,
        /// Backs every name and value in `headers`.
        header_bytes: []u8,

        /// The first field with this name, compared without regard to case.
        pub fn header(self: *const FullResponse, name: []const u8) ?[]const u8 {
            for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
            return null;
        }

        pub fn deinit(self: *FullResponse) void {
            self.allocator.free(self.body);
            self.allocator.free(self.headers);
            self.allocator.free(self.header_bytes);
        }
    };

    /// Default cap on what a compressed body may decode to while streaming.
    pub const max_decoded_stream: u64 = 1024 * 1024 * 1024;
    /// How much of an error response `postSseStream` keeps.
    pub const max_sse_error_body = 1024 * 1024;

    /// Configuration options for requests
    pub const RequestOptions = struct {
        /// Undo the response's Content-Encoding. When false, no Accept-Encoding
        /// is sent unless the caller's headers have one, and the body is
        /// delivered as the server encoded it. Its length is still checked; a
        /// checksum inside it is not. A coding `std.http` does not know by
        /// name, such as br, fails while the head is read either way.
        decode_body: bool = true,
        /// Cap on the response body after decoding Content-Encoding. A larger
        /// body fails with `error.StreamTooLong` rather than being truncated.
        max_body_size: usize = 64 * 1024 * 1024,
        /// Cap on the bytes a `requestStream` or `*StreamToWriter` call writes, past
        /// which it fails with `error.StreamTooLong`. Null: no cap on a body
        /// sent as it is, `max_decoded_stream` on a compressed one.
        max_stream_size: ?u64 = null,
        /// Deadline for the whole call: connect, redirects, and reading the
        /// body. Past it the call is interrupted, its connection closed, and
        /// `error.Timeout` returned. 0 falls back to
        /// `HttpClient.request_timeout_ns`. With a deadline the exchange (and
        /// any callback) runs on another thread of the Io runtime while
        /// the caller waits; an Io without concurrency returns
        /// `error.ConcurrencyUnavailable`.
        timeout_ns: u64 = 0,
        /// Deadline for opening each connection: looking up the name,
        /// connecting, and the TLS handshake. Past it `error.ConnectTimeout` is
        /// returned, and nothing was sent on that connection. A redirect to
        /// another server starts it anew; a kept connection needs none. 0 means
        /// only `timeout_ns` applies. Needs an Io with concurrency too.
        connect_timeout_ns: u64 = 0,
        /// How long the server may take in nothing of a request body over
        /// 64 KiB before sending stops. If it has already answered with a 3xx
        /// or an error, that is the response; otherwise the call ends with
        /// `error.Timeout`. Time spent reading a `BodySource` does not count.
        /// 0 means as long as `timeout_ns` allows. Without concurrency in the
        /// Io there is no such limit.
        send_stall_ns: u64 = 60 * std.time.ns_per_s,
        /// Redirects to follow. 0 hands a 3xx response back to the caller.
        max_redirects: u8 = 3,
    };

    /// One server-sent event, dispatched per the WHATWG HTML event-stream
    /// rules: `data` lines joined with LF, dispatched at a blank line.
    pub const SseEvent = struct {
        data: []const u8,
        /// `data` is the literal `[DONE]` end-of-stream sentinel used by
        /// OpenAI-style APIs.
        done: bool,
        /// The `event:` field, or "message" when the event set none.
        event: []const u8 = "message",
    };

    /// Callback for streaming SSE events. Return true to continue, false to stop.
    pub const SseCallback = *const fn (event: SseEvent, ctx: ?*anyopaque) bool;

    /// A fully buffered SSE body, read event by event.
    pub const StreamingResponse = struct {
        status: http.Status,
        allocator: std.mem.Allocator,
        body: []u8,
        pos: usize,
        parser: sse.Parser = .{},

        /// The next event, or null at the end of the body. A trailing event
        /// with no blank line after it is discarded, as the spec requires.
        /// The returned slices stay valid until the next call.
        pub fn next(self: *StreamingResponse) ?SseEvent {
            if (self.pos == 0 and std.mem.startsWith(u8, self.body, sse.bom)) self.pos = sse.bom.len;
            while (self.pos < self.body.len) {
                const rest = self.body[self.pos..];
                // A final line without a terminator never completes an event.
                const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse {
                    self.pos = self.body.len;
                    return null;
                };
                var consumed = end + 1;
                if (rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n') consumed += 1;
                self.pos += consumed;
                const ev = self.parser.feedLine(self.allocator, rest[0..end]) catch return null;
                if (ev) |e| return toSseEvent(e);
            }
            return null;
        }

        pub fn deinit(self: *StreamingResponse) void {
            self.parser.deinit(self.allocator);
            self.allocator.free(self.body);
            self.allocator.destroy(self);
        }
    };

    fn toSseEvent(e: sse.Event) SseEvent {
        return .{
            .data = e.data,
            .done = std.mem.eql(u8, e.data, "[DONE]"),
            .event = e.event,
        };
    }

    // ------------------------------------------------------------------
    // Request core
    // ------------------------------------------------------------------

    /// State for one logical request across redirect hops. Lives on the
    /// caller's stack: `std.http.Client.Response` points back into `req`, and
    /// TLS state points into the connection, so neither may move while the
    /// body is read.
    const Exchange = struct {
        allocator: std.mem.Allocator,
        req: http.Client.Request = undefined,
        have_req: bool = false,
        /// Current URL after a redirect, owned.
        url: ?[]u8 = null,
        /// Headers still allowed after a redirect, owned slice.
        headers: ?[]http.Header = null,
        /// This hop's headers other than std's own, owned slice.
        extra: ?[]http.Header = null,
        /// The final response has no body, whatever its header fields say.
        bodyless: bool = false,
        /// See `RequestOptions.decode_body`.
        decode: bool = true,
        /// See `RequestOptions.connect_timeout_ns`.
        connect_timeout_ns: u64 = 0,
        /// See `RequestOptions.send_stall_ns`.
        send_stall_ns: u64 = 0,
        /// The deadline of the whole call: its length, and when it ends.
        deadline_ns: u64 = 0,
        deadline: std.Io.Timestamp = .zero,
        /// Sending stopped before the end of the body.
        cut: bool = false,
        /// Redirects followed so far.
        hops: u8 = 0,
        /// Hears of redirect responses.
        receiver: ?Receiver = null,

        fn deinit(ex: *Exchange) void {
            ex.endHop();
            if (ex.url) |u| ex.allocator.free(u);
            if (ex.headers) |h| ex.allocator.free(h);
            if (ex.extra) |h| ex.allocator.free(h);
        }

        fn endHop(ex: *Exchange) void {
            if (ex.have_req) {
                const connection = ex.req.connection.?;
                // RFC 9112 §9.2: data beyond a complete response belongs to
                // no request, so the connection cannot carry another one.
                if (ex.req.reader.state == .ready and connection.reader().bufferedLen() > 0)
                    connection.closing = true;
                ex.req.deinit();
            }
            ex.have_req = false;
        }

        /// End the exchange without reading anything more from the connection
        /// and without returning it to the pool.
        fn abandon(ex: *Exchange) void {
            if (ex.have_req) ex.req.connection.?.closing = true;
            ex.endHop();
        }

        /// The error behind a `ReadFailed` from the body reader.
        fn bodyError(ex: *const Exchange) (http.Reader.BodyError || error{ ReadFailed, Canceled }) {
            if (ex.req.connection.?.stream_reader.err) |e| if (e == error.Canceled) return error.Canceled;
            return ex.req.reader.body_err orelse error.ReadFailed;
        }

        /// RFC 9112 §8: a message whose connection closed before the
        /// Content-Length was reached is incomplete. std's reader reports
        /// that as an ordinary end of stream; its chunked reader and the
        /// decoders report their own truncation.
        fn checkComplete(ex: *const Exchange) error{IncompleteBody}!void {
            if (!zig_inflate.httpBodyComplete(&ex.req.reader)) return error.IncompleteBody;
        }
    };

    /// A response body with any Content-Encoding undone. What the reader
    /// delivers is unverified until `finish` succeeds.
    const Body = struct {
        ex: *const Exchange,
        raw: *std.Io.Reader,
        inflate: ?zig_inflate.Inflate,
        transfer_buffer: [16384]u8,
        inflate_buffer: [zig_inflate.Inflate.buffer_len]u8,

        /// Data after the end of a compressed body that `finish` will skip.
        const max_trailing = 64 * 1024;

        const Error = http.Reader.BodyError || error{ ReadFailed, Canceled, IncompleteBody, CorruptBody };

        fn start(body: *Body, ex: *const Exchange, response: *http.Client.Response) error{HttpContentEncodingUnsupported}!*std.Io.Reader {
            const container: ?zig_inflate.Container = if (!ex.decode) null else switch (response.head.content_encoding) {
                .identity => null,
                .gzip => .gzip,
                .deflate => .zlib,
                else => return error.HttpContentEncodingUnsupported,
            };
            body.ex = ex;
            body.raw = response.reader(&body.transfer_buffer);
            body.inflate = null;
            if (container) |c| {
                body.inflate = .init(body.raw, c, .leave, &body.inflate_buffer);
                return &body.inflate.?.reader;
            }
            return body.raw;
        }

        /// The error behind a `ReadFailed` from the reader.
        fn failure(body: *const Body) Error {
            if (body.inflate) |inflate| if (inflate.err) |e| switch (e) {
                error.ReadFailed => {},
                error.Truncated => return error.IncompleteBody,
                error.InvalidStream, error.ChecksumMismatch, error.LengthMismatch, error.TrailingData => return error.CorruptBody,
            };
            return body.ex.bodyError();
        }

        /// Call at the end of the stream: the message itself must be complete
        /// too. Bytes between the end of the compressed data and the end of
        /// the message are skipped, as browsers do.
        fn finish(body: *Body) Error!void {
            var skipped: usize = 0;
            if (body.inflate != null) while (true) {
                skipped += body.raw.discard(.limited(4096)) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => return body.ex.bodyError(),
                };
                if (skipped > max_trailing) return error.CorruptBody;
            };
            try body.ex.checkComplete();
        }
    };

    /// Fail with `error.EntropyUnavailable` unless the system gives random bytes.
    ///
    /// std makes TLS keys with `Io.random`, which cannot fail: it seeds itself
    /// once, and where the system refuses it random bytes, from the time and
    /// the process number, which can be guessed. So it is made to seed itself
    /// here, between two calls that do fail. This library uses `random`
    /// nowhere else. What others did with the Io before cannot be seen: if its
    /// `random` was used where random bytes were refused, it keeps that seed.
    /// Nor does a process made by fork get a seed of its own: it goes on with
    /// its parent's, and the two make the same keys. Give it an Io of its own.
    fn ensureRandomness(self: *HttpClient) std.Io.RandomSecureError!void {
        if (self.randomness_checked.load(.acquire)) return;
        var byte: [1]u8 = undefined;
        try self.io_handle.randomSecure(&byte);
        self.io_handle.random(&byte);
        try self.io_handle.randomSecure(&byte);
        self.randomness_checked.store(true, .release);
    }

    /// Whether a request for `uri` may open a TLS connection, to its host or to a proxy.
    fn mayUseTls(self: *const HttpClient, uri: std.Uri) bool {
        if (isTls(uri)) return true;
        return if (self.client.http_proxy) |p| p.protocol == .tls else false;
    }

    /// By std's own list of schemes too, so that none it opens TLS for is missed.
    fn isTls(uri: std.Uri) bool {
        return std.ascii.eqlIgnoreCase(uri.scheme, "https") or
            http.Client.Protocol.fromScheme(uri.scheme) == .tls;
    }

    /// Load the system trust store now, as `std.http.Client.request` would on
    /// the first HTTPS request, for a connection opened outside it.
    fn ensureTrustStore(self: *HttpClient) !void {
        if (self.client.now != null) return;
        var bundle: std.crypto.Certificate.Bundle = .empty;
        errdefer bundle.deinit(self.allocator);
        const now = std.Io.Timestamp.now(self.io_handle, .real);
        bundle.rescan(self.allocator, self.io_handle, now) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return error.CertificateBundleLoadFailure,
        };
        self.setCaBundle(bundle);
        self.client.now = now;
    }

    /// Why a server's certificate was refused.
    pub const CertificateError = error{
        /// It is for another name.
        CertificateHostMismatch,
        CertificateExpired,
        CertificateNotYetValid,
        /// No chain from it to a trusted root: self-signed, from an unknown
        /// issuer, or sent without the certificates in between.
        CertificateNotTrusted,
        /// It cannot be read, or uses an algorithm this client lacks.
        CertificateInvalid,
    };

    const TlsFailure = CertificateError || error{ TlsInitializationFailed, EntropyUnavailable, Canceled };

    /// Longest that finding the reason for a failed handshake may take.
    const tls_reason_timeout_ns = 10 * std.time.ns_per_s;

    /// The reason a TLS connection to `host` failed. std reports every
    /// handshake failure as TlsInitializationFailed, so this makes one more
    /// handshake to read the error, sends no request on it and closes it. The
    /// outcome only names the failure: the connection stays refused even if
    /// this handshake succeeds. `address` is the one that was checked, if any.
    fn tlsFailure(self: *HttpClient, host: []const u8, port: u16, address: ?std.Io.net.IpAddress) TlsFailure {
        self.bounded(tls_reason_timeout_ns, tlsHandshakeTask, .{ self, host, port, address }) catch |err| switch (err) {
            error.Timeout, error.ConcurrencyUnavailable => return error.TlsInitializationFailed,
            else => |e| return e,
        };
        return error.TlsInitializationFailed;
    }

    fn tlsHandshakeTask(self: *HttpClient, host: []const u8, port: u16, address: ?std.Io.net.IpAddress) TlsFailure!void {
        const io_ = self.io_handle;
        const Tls = std.crypto.tls.Client;
        const stream = connect: {
            if (address) |a| break :connect a.connect(io_, .{ .mode = .stream });
            const name = std.Io.net.HostName.init(host) catch return error.TlsInitializationFailed;
            break :connect name.connect(io_, port, .{ .mode = .stream });
        } catch |err| return if (err == error.Canceled) error.Canceled else error.TlsInitializationFailed;
        defer stream.close(io_);

        const buffers = self.allocator.alloc([Tls.min_buffer_len]u8, 4) catch return error.TlsInitializationFailed;
        defer self.allocator.free(buffers);
        var reader = stream.reader(io_, &buffers[0]);
        var writer = stream.writer(io_, &buffers[1]);
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        try io_.randomSecure(&entropy);
        _ = Tls.init(&reader.interface, &writer.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{
                .gpa = self.allocator,
                .io = io_,
                .lock = &self.client.ca_bundle_lock,
                .bundle = &self.client.ca_bundle,
            } },
            .read_buffer = &buffers[2],
            .write_buffer = &buffers[3],
            .entropy = &entropy,
            .realtime_now = self.client.now orelse return error.TlsInitializationFailed,
        }) catch |err| return switch (err) {
            error.CertificateHostMismatch => error.CertificateHostMismatch,
            error.CertificateExpired => error.CertificateExpired,
            error.CertificateNotYetValid => error.CertificateNotYetValid,
            // The last two: a certificate naming an issuer that did not sign it.
            error.TlsCertificateNotVerified,
            error.CertificateIssuerMismatch,
            error.CertificateSignatureInvalid,
            error.CertificateSignatureInvalidLength,
            => error.CertificateNotTrusted,
            error.CertificateFieldHasInvalidLength,
            error.CertificateFieldHasWrongDataType,
            error.CertificatePublicKeyInvalid,
            error.CertificateSignatureAlgorithmMismatch,
            error.CertificateSignatureAlgorithmUnsupported,
            error.CertificateSignatureNamedCurveUnsupported,
            error.CertificateSignatureUnsupportedBitCount,
            error.CertificateTimeInvalid,
            error.CertificateHasUnrecognizedObjectId,
            error.CertificateHasInvalidBitString,
            error.UnsupportedCertificateVersion,
            => error.CertificateInvalid,
            error.Canceled => error.Canceled,
            error.ReadFailed => if ((reader.err orelse error.Unexpected) == error.Canceled) error.Canceled else error.TlsInitializationFailed,
            error.WriteFailed => if ((writer.err orelse error.Unexpected) == error.Canceled) error.Canceled else error.TlsInitializationFailed,
            else => error.TlsInitializationFailed,
        };
    }

    /// Open the connection for a hop outside `std.http.Client`. With `check`,
    /// resolve its host, refuse it if any address is special-purpose, and
    /// connect to the exact address that was checked. Without, the host is an
    /// IPv6 address in brackets, which std takes for a malformed name.
    /// `address` receives the address before it is dialled.
    fn connectOwn(self: *HttpClient, uri: std.Uri, check: bool, address: *?std.Io.net.IpAddress) !*http.Client.Connection {
        const protocol = http.Client.Protocol.fromScheme(uri.scheme) orelse return error.UnsupportedUriScheme;
        const port = uri.port orelse defaultPort(uri.scheme) orelse return error.UnsupportedUriScheme;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return error.UriMissingHost).toRaw(&host_buf) catch return error.NameTooLong;
        const checked = if (check) try net_policy.resolveGlobal(self.io_handle, host, port) else null;
        const literal = if (isBracketed(host)) try parseBracketed(host, port) else null;
        const addr = checked orelse literal orelse return error.InvalidHostName;
        address.* = addr;
        var ip_buf: [64]u8 = undefined;
        const ip_text = try net_policy.formatAddress(addr, &ip_buf);
        // The name in the connection pool and on the server's certificate. An
        // address has one spelling here, and no brackets, as std compares it.
        const proxied_host: std.Io.net.HostName = if (literal != null)
            .{ .bytes = ip_text }
        else
            std.Io.net.HostName.init(host) catch return error.InvalidHostName;
        if (protocol == .tls) try self.ensureTrustStore();
        return self.client.connectTcpOptions(.{
            .host = .{ .bytes = ip_text },
            .port = port,
            .protocol = protocol,
            .proxied_host = proxied_host,
            .proxied_port = port,
        });
    }

    /// Open a request on a new or kept connection, without sending any of it.
    fn openRequest(
        self: *HttpClient,
        method: http.Method,
        uri: std.Uri,
        options: http.Client.RequestOptions,
        check_address: bool,
        address: *?std.Io.net.IpAddress,
    ) !http.Client.Request {
        var opts = options;
        if (check_address or self.needsOwn(uri)) opts.connection = try self.connectOwn(uri, check_address, address);
        errdefer if (opts.connection) |c| self.client.connection_pool.release(c, self.io_handle);
        return self.client.request(method, uri, opts);
    }

    fn needsOwn(self: *const HttpClient, uri: std.Uri) bool {
        // Through a proxy the proxy makes the connection.
        if (self.client.http_proxy != null or self.client.https_proxy != null) return false;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return false).toRaw(&host_buf) catch return false;
        return isBracketed(host);
    }

    fn isBracketed(host: []const u8) bool {
        return host.len > 0 and host[0] == '[';
    }

    /// RFC 3986 §3.2.2: only an IPv6 address goes in brackets here. One with a
    /// zone (RFC 6874) names an interface of this machine, and is refused
    /// rather than ignored.
    fn parseBracketed(host: []const u8, port: u16) error{InvalidHostName}!std.Io.net.IpAddress {
        if (host.len < 4 or host[host.len - 1] != ']') return error.InvalidHostName;
        const text = host[1 .. host.len - 1];
        if (std.mem.indexOfAny(u8, text, "%[]") != null or std.mem.indexOfScalar(u8, text, ':') == null) return error.InvalidHostName;
        return .{ .ip6 = std.Io.net.Ip6Address.parse(text, port) catch return error.InvalidHostName };
    }

    /// Whether the host of `uri` is special-purpose by literal, by name, or by
    /// any address it resolves to.
    fn targetsSpecialPurpose(self: *HttpClient, uri: std.Uri) error{Canceled}!bool {
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return true).toRaw(&host_buf) catch return true;
        const port = uri.port orelse defaultPort(uri.scheme) orelse return true;
        _ = net_policy.resolveGlobal(self.io_handle, host, port) catch |err| switch (err) {
            error.SsrfBlocked => return true,
            error.Canceled => return error.Canceled,
            else => return false,
        };
        return false;
    }

    /// Close every idle pooled connection.
    pub fn closeIdleConnections(self: *HttpClient) void {
        const pool = &self.client.connection_pool;
        while (pool.free.last) |node| {
            const connection: *http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            pool.acquireUnsafe(connection);
            connection.closing = true;
            pool.release(connection, self.io_handle);
        }
    }

    /// Bodies up to this size fit in the socket's buffers and cannot stall.
    const watched_body = 64 * 1024;
    /// How often a body on its way is looked at.
    const watch_interval_ns = 250 * std.time.ns_per_ms;
    /// How long to wait for an answer once sending has failed or stopped.
    const early_answer_ns = std.time.ns_per_s;

    /// Write the request held in `ex` and read the head of its final response.
    fn roundTrip(self: *HttpClient, ex: *Exchange, body: ?Content, reused: bool) !http.Client.Response {
        self.last_outcome.sent = true;
        if (body) |content| {
            self.sendWatched(ex, content) catch |err| switch (err) {
                error.WriteFailed, error.Stalled => {
                    if (err == error.WriteFailed) if (ex.req.connection.?.stream_writer.err) |e| if (e == error.Canceled) return error.Canceled;
                    ex.cut = true;
                    if (try self.earlyAnswer(ex, reused)) |response| return response;
                    return if (err == error.Stalled) error.Timeout else error.WriteFailed;
                },
                else => |e| return e,
            };
        } else {
            try ex.req.sendBodiless();
        }
        return receiveFinal(ex);
    }

    fn sendWithBody(ex: *Exchange, content: Content, progress: *SendProgress) (BodySource.Error || error{WriteFailed})!void {
        const connection = ex.req.connection.?;
        if (!ex.req.method.requestHasBody()) {
            // std has no body for this method. `exchange` added its length.
            try ex.req.sendBodilessUnflushed();
            try content.writeTo(connection.writer(), progress);
        } else {
            ex.req.transfer_encoding = .{ .content_length = content.len() };
            var body_writer = try ex.req.sendBodyUnflushed(&.{});
            try content.writeTo(&body_writer.writer, progress);
            try body_writer.end();
        }
        progress.enter();
        defer progress.leave();
        try connection.flush();
    }

    /// `sendWithBody`, stopped with `error.Stalled` when the server takes in
    /// nothing for too long. Nothing is read meanwhile, since a TLS connection
    /// must not be read and written at once: a server's request for new keys
    /// changes, on the reading side, what the writing side encrypts with.
    fn sendWatched(self: *HttpClient, ex: *Exchange, content: Content) (BodySource.Error || error{ WriteFailed, Stalled, Canceled })!void {
        var progress: SendProgress = .{};
        if (content.len() <= watched_body or (ex.send_stall_ns == 0 and ex.deadline_ns == 0)) return sendWithBody(ex, content, &progress);

        const Task = union(enum) { work: (BodySource.Error || error{WriteFailed})!void, timer: std.Io.Cancelable!void };
        const io_ = self.io_handle;
        var buffer: [2]Task = undefined;
        var select = std.Io.Select(Task).init(io_, &buffer);
        select.concurrent(.timer, sleepTask, .{ io_, watch_interval_ns }) catch return sendWithBody(ex, content, &progress);
        select.concurrent(.work, sendWithBody, .{ ex, content, &progress }) catch {
            while (select.cancel()) |_| {}
            return sendWithBody(ex, content, &progress);
        };
        var seen = progress.steps.load(.monotonic);
        var since = std.Io.Timestamp.now(io_, .awake);
        while (true) {
            const event = select.await() catch |err| {
                while (select.cancel()) |_| {}
                return err;
            };
            switch (event) {
                .work => |result| {
                    while (select.cancel()) |_| {}
                    return result;
                },
                .timer => {},
            }
            const now = std.Io.Timestamp.now(io_, .awake);
            const steps = progress.steps.load(.monotonic);
            if (steps != seen or steps % 2 == 0) {
                seen = steps;
                since = now;
            } else if (stalled(ex, since, now)) {
                // It may have ended in the meantime.
                while (select.cancel()) |late| switch (late) {
                    .work => |result| if (result) |_| return else |err| if (err != error.WriteFailed) return err,
                    .timer => {},
                };
                return error.Stalled;
            }
            select.concurrent(.timer, sleepTask, .{ io_, watch_interval_ns }) catch {
                // Go on without a watch.
                return switch (select.await() catch |err| {
                    while (select.cancel()) |_| {}
                    return err;
                }) {
                    .work => |result| result,
                    .timer => error.Stalled,
                };
            };
        }
    }

    /// Whether to give up on a write that has waited since `since`: after
    /// `send_stall_ns`, or when the call's deadline leaves just the time to
    /// look for an answer. A short wait late in a call is no stall.
    fn stalled(ex: *const Exchange, since: std.Io.Timestamp, now: std.Io.Timestamp) bool {
        const waited = since.durationTo(now).nanoseconds;
        if (ex.send_stall_ns != 0 and waited >= ex.send_stall_ns) return true;
        if (ex.deadline_ns == 0) return false;
        const left = now.durationTo(ex.deadline).nanoseconds;
        return waited >= @min(5 * std.time.ns_per_s, ex.deadline_ns / 4) and left <= early_answer_ns + 2 * watch_interval_ns;
    }

    /// The answer a server gave before it had the whole body, if it is whole
    /// and valid and arrives at once. A 2xx is none: what was sent is not what
    /// was asked for. Nor is a 408 on a kept connection, which some servers
    /// send when they close an idle one, for no request (RFC 9110 §15.5.9).
    fn earlyAnswer(self: *HttpClient, ex: *Exchange, reused: bool) error{Canceled}!?http.Client.Response {
        const response = self.within(early_answer_ns, receiveFinal, .{ex}) catch |err| return if (err == error.Canceled) error.Canceled else null;
        ex.req.connection.?.closing = true;
        if (@intFromEnum(response.head.status) < 300 or (reused and response.head.status == .request_timeout)) return null;
        self.last_outcome.body_cut = true;
        return response;
    }

    fn receiveFinal(ex: *Exchange) !http.Client.Response {
        var response = try ex.req.receiveHead(&.{});
        // RFC 9110 §15.2: any number of interim responses may come first.
        // 101 is final here: this client never asks to switch protocols.
        var interim: usize = 0;
        while (response.head.status.class() == .informational and response.head.status != .switching_protocols) {
            interim += 1;
            if (interim > max_interim_responses) return error.TooManyInterimResponses;
            response = try ex.req.receiveHead(&.{});
        }
        try checkHead(response.head.bytes);
        if (!ex.decode) try checkPlainTransfer(&response.head);
        return response;
    }

    /// What std's parser lets through and curl refuses (its tests 262, 398 and
    /// 1430 to 1432): a status that is not three digits, which std reads as
    /// some other number; a field line without a colon; and a NUL, CR or LF
    /// inside a line, which would let one field pass for two.
    fn checkHead(bytes: []const u8) error{HttpHeadersInvalid}!void {
        var lines = std.mem.splitSequence(u8, bytes, "\r\n");
        const status_line = lines.first();
        const code = status_line["HTTP/1.1 ".len..];
        if (code.len < 3 or code[0] < '1') return error.HttpHeadersInvalid;
        for (code[0..3]) |c| if (!std.ascii.isDigit(c)) return error.HttpHeadersInvalid;
        if (code.len > 3 and code[3] != ' ') return error.HttpHeadersInvalid;
        if (std.mem.indexOfAny(u8, status_line, "\x00\r\n") != null) return error.HttpHeadersInvalid;
        while (lines.next()) |line| {
            if (line.len == 0) return;
            if (std.mem.indexOfScalar(u8, line, ':') == null) return error.HttpHeadersInvalid;
            if (std.mem.indexOfAny(u8, line, "\x00\r\n") != null) return error.HttpHeadersInvalid;
        }
    }

    /// A compressed Transfer-Encoding belongs to the message, not the body, so
    /// a body wanted as sent must not come with one. std undoes only chunked.
    /// No server may use another without being asked (RFC 9112 §7.4), and this
    /// client never asks.
    fn checkPlainTransfer(response: *const http.Client.Response.Head) error{HttpTransferEncodingUnsupported}!void {
        var it = response.iterateHeaders();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
            var codings = std.mem.tokenizeAny(u8, h.value, ", \t");
            while (codings.next()) |coding| if (!std.ascii.eqlIgnoreCase(coding, "chunked") and
                !std.ascii.eqlIgnoreCase(coding, "identity")) return error.HttpTransferEncodingUnsupported;
        }
    }

    /// `std.Io.Threaded` cancels work by sending the thread a signal. One that
    /// lands during connect() makes std call it again, and the answer, that
    /// the socket is connected or connecting, comes back as one of these. The
    /// socket is gone but nothing was sent on it, so another may be opened.
    fn connectLost(err: anyerror) bool {
        return err == error.Unexpected or err == error.ConnectionPending;
    }

    const max_connects_lost = 3;

    /// One request on one connection, resent at most once: when a pooled
    /// connection turns out to be dead and the method is idempotent (RFC 9112
    /// §9.3.1, RFC 9110 §9.2.2).
    fn exchange(
        self: *HttpClient,
        ex: *Exchange,
        method: http.Method,
        uri: std.Uri,
        headers: []const http.Header,
        body: ?Content,
        check_address: bool,
    ) !http.Client.Response {
        var length_buf: [20]u8 = undefined;
        const length: ?[]const u8 = if (body != null and !method.requestHasBody())
            try std.fmt.bufPrint(&length_buf, "{d}", .{body.?.len()})
        else
            null;
        var split = try splitHeaders(self.allocator, headers, if (body) |b| b.len() else 0, length);
        if (ex.extra) |old| self.allocator.free(old);
        ex.extra = split.extra;
        if (!ex.decode and split.std_headers.accept_encoding == .default) split.std_headers.accept_encoding = .omit;

        if (self.mayUseTls(uri)) try self.ensureRandomness();
        // Reading the system's certificates is no part of connecting.
        if (ex.connect_timeout_ns != 0 and isTls(uri)) try self.ensureTrustStore();
        var resent = false;
        var connects_lost: u8 = 0;
        while (true) {
            const idle_before = self.client.connection_pool.free_len;
            var address: ?std.Io.net.IpAddress = null;
            ex.req = self.within(ex.connect_timeout_ns, openRequest, .{ self, method, uri, http.Client.RequestOptions{
                .headers = split.std_headers,
                .extra_headers = split.extra,
                .redirect_behavior = .unhandled,
            }, check_address, &address }) catch |err| {
                if (err == error.Timeout and ex.connect_timeout_ns != 0) return error.ConnectTimeout;
                if (connectLost(err) and connects_lost < max_connects_lost) {
                    connects_lost += 1;
                    continue;
                }
                // Through a proxy, a direct connection would answer for
                // another path.
                if (err != error.TlsInitializationFailed or self.client.https_proxy != null) return err;
                var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
                var ip_buf: [64]u8 = undefined;
                var host = (uri.host orelse return err).toRaw(&host_buf) catch return err;
                if (isBracketed(host)) host = try net_policy.formatAddress(address orelse return err, &ip_buf);
                return self.tlsFailure(host, uri.port orelse 443, address);
            };
            ex.have_req = true;
            // Which codings std lets a response have. It sends no list of them
            // here: Accept-Encoding is omitted or the caller's own.
            if (!ex.decode) ex.req.accept_encoding = @splat(true);
            const reused = self.client.connection_pool.free_len < idle_before;

            // std returns a connection to the pool when the request or its
            // response head failed part-way; only a complete response head
            // clears this.
            const connection = ex.req.connection.?;
            connection.closing = true;
            return self.roundTrip(ex, body, reused) catch |err| {
                // After a cut, what was canceled is this client's own work.
                if (!ex.cut) {
                    if (connection.stream_writer.err) |e| if (e == error.Canceled) return error.Canceled;
                    if (connection.stream_reader.err) |e| if (e == error.Canceled) return error.Canceled;
                }
                const dead = switch (err) {
                    error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed => true,
                    else => false,
                };
                if (dead and reused and !resent and isIdempotentMethod(method)) {
                    resent = true;
                    ex.cut = false;
                    ex.abandon();
                    self.closeIdleConnections();
                    continue;
                }
                return err;
            };
        }
    }

    fn recordResponse(self: *HttpClient, head_: *const http.Client.Response.Head) void {
        self.last_outcome.status = head_.status;
        var retry_after: ?[]const u8 = null;
        var date: ?[]const u8 = null;
        var it = head_.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) retry_after = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "date")) date = h.value;
        }
        const value = retry_after orelse return;
        // The server's own clock, when it sent one, makes a Retry-After date
        // independent of this machine's clock.
        const local = std.Io.Timestamp.now(self.io_handle, .real).toSeconds();
        const now = if (date) |d| http_date.parse(d, local) orelse local else local;
        self.last_outcome.retry_after_ms = http_date.parseRetryAfter(value, now);
    }

    /// Send one logical request: validate headers, follow redirects under the
    /// address policy, and return the final response head. The caller reads
    /// the body through the returned `Response`, which points into `ex`.
    fn send(
        self: *HttpClient,
        ex: *Exchange,
        method_in: http.Method,
        url_in: []const u8,
        headers_in: []const http.Header,
        body_in: ?[]const u8,
        options: RequestOptions,
    ) !http.Client.Response {
        return self.sendContent(ex, method_in, url_in, headers_in, if (body_in) |b| .{ .bytes = b } else null, options);
    }

    fn sendContent(
        self: *HttpClient,
        ex: *Exchange,
        method_in: http.Method,
        url_in: []const u8,
        headers_in: []const http.Header,
        body_in: ?Content,
        options: RequestOptions,
    ) !http.Client.Response {
        const max_redirects = options.max_redirects;
        ex.connect_timeout_ns = options.connect_timeout_ns;
        ex.send_stall_ns = options.send_stall_ns;
        ex.deadline_ns = if (options.timeout_ns != 0) options.timeout_ns else self.request_timeout_ns;
        const capped: i96 = @min(ex.deadline_ns, 365 * std.time.ns_per_day);
        ex.deadline = std.Io.Timestamp.now(self.io_handle, .awake).addDuration(.{ .nanoseconds = capped });
        self.last_outcome = .{};
        try validateHeaders(headers_in);
        errdefer ex.abandon();

        var method = method_in;
        var body = body_in;
        var headers = headers_in;
        var uri = try std.Uri.parse(url_in);
        // As for redirects. std would also take ws and wss, which this client
        // does not speak.
        if (defaultPort(uri.scheme) == null) return error.UnsupportedUriScheme;
        const first_uri = uri;
        var hops: u8 = 0;
        // Default policy only: whether the first request already targeted a
        // special-purpose address. Decided at the first redirect.
        var origin_special: ?bool = null;

        while (true) {
            const check = switch (self.address_policy) {
                .public_only => true,
                .default => hops > 0 and !(origin_special orelse false),
            };
            const response = try self.exchange(ex, method, uri, headers, body, check);
            const status = response.head.status;
            // An upload that was cut off is not sent again somewhere else.
            const final = ex.cut or !isFollowableRedirect(status) or max_redirects == 0 or response.head.location == null;
            if (final) {
                self.recordResponse(&response.head);
                // RFC 9112 §6.3 rule 1. std would read these to the end of
                // the connection, or for the length they mention.
                ex.bodyless = method == .HEAD or status.class() == .informational or
                    status == .no_content or status == .not_modified;
                if (ex.bodyless) ex.req.reader.state = .ready;
                return response;
            }
            if (ex.receiver) |receiver| if (receiver.redirect) |redirect|
                try self.showHead(ex, &response.head, url_in, method != .HEAD, receiver.ctx, redirect);
            const location = response.head.location.?;
            if (hops >= max_redirects) return error.TooManyRedirects;
            const keep_connection = response.head.transfer_encoding == .none and
                (response.head.content_length orelse max_redirect_drain + 1) <= max_redirect_drain;

            // Resolve the Location against the current URL (RFC 9110 §10.2.2,
            // RFC 3986 §5) before this hop's buffers are released.
            const aux = try self.allocator.alloc(u8, location.len + uri.path.percent_encoded.len + 2048);
            defer self.allocator.free(aux);
            @memcpy(aux[0..location.len], location);
            var aux_rest: []u8 = aux;
            const resolved = uri.resolveInPlace(location.len, &aux_rest) catch return error.HttpRedirectLocationInvalid;
            var next_writer: std.Io.Writer.Allocating = .init(self.allocator);
            defer next_writer.deinit();
            try resolved.format(&next_writer.writer);
            const next_url = try next_writer.toOwnedSlice();
            var next_url_owned = true;
            defer if (next_url_owned) self.allocator.free(next_url);
            const next = std.Uri.parse(next_url) catch return error.HttpRedirectLocationInvalid;

            try checkRedirectTarget(uri, next);

            if (self.address_policy == .default and origin_special == null)
                origin_special = try self.targetsSpecialPurpose(first_uri);

            // RFC 9110 §15.4.2-4: 301/302 turn POST into GET, 303 turns any
            // method but HEAD into GET; 307/308 keep method and body.
            const to_get = switch (status) {
                .see_other => method != .HEAD,
                .moved_permanently, .found => method == .POST,
                else => false,
            };
            const drop_content = to_get and body != null;
            if (to_get) {
                method = .GET;
                body = null;
            }

            const cross_origin = !sameOrigin(uri, next);
            if (cross_origin or drop_content) {
                var kept: std.ArrayList(http.Header) = .empty;
                errdefer kept.deinit(self.allocator);
                for (headers) |h| {
                    if (cross_origin and !isCrossOriginSafe(h.name)) continue;
                    if (drop_content and std.ascii.startsWithIgnoreCase(h.name, "content-")) continue;
                    try kept.append(self.allocator, h);
                }
                const owned = try kept.toOwnedSlice(self.allocator);
                if (ex.headers) |old| self.allocator.free(old);
                ex.headers = owned;
                headers = owned;
            }

            if (keep_connection) ex.endHop() else ex.abandon();
            if (ex.url) |old| self.allocator.free(old);
            ex.url = next_url;
            next_url_owned = false;
            uri = next;
            hops += 1;
            ex.hops = hops;
        }
    }

    /// Call `show` with `response`.
    fn showHead(
        self: *HttpClient,
        ex: *const Exchange,
        response: *const http.Client.Response.Head,
        first_url: []const u8,
        has_body: bool,
        ctx: ?*anyopaque,
        show: anytype,
    ) error{OutOfMemory}!@typeInfo(@typeInfo(@TypeOf(show)).pointer.child).@"fn".return_type.? {
        var list: std.ArrayList(http.Header) = .empty;
        defer list.deinit(self.allocator);
        var it = response.iterateHeaders();
        while (it.next()) |h| try list.append(self.allocator, h);
        return show(&.{
            .status = response.status,
            .headers = list.items,
            .bytes = response.bytes,
            .url = ex.url orelse first_url,
            .redirects = ex.hops,
            .has_body = has_body,
        }, ctx);
    }

    /// Read the whole body, decoding any Content-Encoding the server applied.
    /// A body that fails to decode is an error, never returned as raw bytes.
    fn readBody(self: *HttpClient, ex: *Exchange, response: *http.Client.Response, max_body_size: usize) ![]u8 {
        if (ex.bodyless) return self.allocator.alloc(u8, 0);
        var body: Body = undefined;
        const reader = try body.start(ex, response);
        const data = reader.allocRemaining(self.allocator, std.Io.Limit.limited(max_body_size)) catch |err| switch (err) {
            error.ReadFailed => return body.failure(),
            else => |e| return e,
        };
        errdefer self.allocator.free(data);
        try body.finish();
        return data;
    }

    fn Bounded(comptime Result: type) type {
        const info = @typeInfo(Result).error_union;
        return (info.error_set || error{ Timeout, Canceled, ConcurrencyUnavailable })!info.payload;
    }

    fn sleepTask(io_: std.Io, ns: u64) std.Io.Cancelable!void {
        const capped: i96 = @min(ns, 365 * std.time.ns_per_day);
        return io_.sleep(.{ .nanoseconds = capped }, .awake);
    }

    /// Run `func(args)` under the deadline `timeout_ns` (0: the client's
    /// `request_timeout_ns`). Whichever way it ends, `func` has returned
    /// before this does.
    fn bounded(
        self: *HttpClient,
        timeout_ns: u64,
        comptime func: anytype,
        args: anytype,
    ) Bounded(@TypeOf(@call(.auto, func, args))) {
        return self.within(if (timeout_ns != 0) timeout_ns else self.request_timeout_ns, func, args);
    }

    /// Run `func(args)` for at most `limit` nanoseconds, or `error.Timeout`. 0
    /// means no limit.
    fn within(
        self: *HttpClient,
        limit: u64,
        comptime func: anytype,
        args: anytype,
    ) Bounded(@TypeOf(@call(.auto, func, args))) {
        if (limit == 0) return @call(.auto, func, args);

        const Result = @TypeOf(@call(.auto, func, args));
        const Task = union(enum) { work: Result, timer: std.Io.Cancelable!void };
        const Payload = @typeInfo(Result).error_union.payload;
        const run = struct {
            fn run(a: @TypeOf(args)) Result {
                return @call(.auto, func, a);
            }
        }.run;
        var buffer: [2]Task = undefined;
        var select = std.Io.Select(Task).init(self.io_handle, &buffer);
        // The timer first: if there is no second unit of concurrency, nothing
        // has been sent yet.
        try select.concurrent(.timer, sleepTask, .{ self.io_handle, limit });
        select.concurrent(.work, run, .{args}) catch |err| {
            while (select.cancel()) |_| {}
            return err;
        };
        const first = select.await() catch |err| {
            while (select.cancel()) |late| switch (late) {
                .work => |result| if (result) |value| {
                    if (comptime hasDeinit(Payload)) {
                        var v = value;
                        v.deinit();
                    }
                } else |_| {},
                .timer => {},
            };
            return err;
        };
        switch (first) {
            .work => |result| {
                while (select.cancel()) |_| {}
                return result;
            },
            .timer => {
                // A result that arrived while the deadline fired still counts.
                while (select.cancel()) |late| switch (late) {
                    .work => |result| if (result) |value| return value else |_| {},
                    .timer => {},
                };
                return error.Timeout;
            },
        }
    }

    fn hasDeinit(comptime T: type) bool {
        return @typeInfo(T) == .@"struct" and @hasDecl(T, "deinit");
    }

    fn requestBuffered(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        options: RequestOptions,
    ) !Response {
        return self.bounded(options.timeout_ns, requestBufferedTask, .{ self, method, url, headers, body, options });
    }

    fn requestBufferedTask(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        options: RequestOptions,
    ) !Response {
        var ex: Exchange = .{ .allocator = self.allocator, .decode = options.decode_body };
        defer ex.deinit();
        var response = try self.send(&ex, method, url, headers, body, options);
        const status = response.head.status;
        const data = try self.readBody(&ex, &response, options.max_body_size);
        return .{ .status = status, .body = data, .allocator = self.allocator };
    }

    // ------------------------------------------------------------------
    // SSE
    // ------------------------------------------------------------------

    /// Perform a POST and return the body buffered as a `StreamingResponse`.
    pub fn postStreaming(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
    ) !*StreamingResponse {
        var http_response = try self.postWithOptions(url, headers, body, .{
            .max_body_size = 64 * 1024 * 1024,
        });
        errdefer http_response.deinit();

        const stream = try self.allocator.create(StreamingResponse);
        stream.* = .{
            .status = http_response.status,
            .allocator = self.allocator,
            .body = http_response.body,
            .pos = 0,
        };
        return stream;
    }

    /// POST and deliver server-sent events to `callback` as they arrive.
    /// Returns the HTTP status. On a 4xx/5xx status the body is captured into
    /// `last_sse_error_body` instead of being parsed.
    pub fn postSseStream(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
        callback: SseCallback,
        ctx: ?*anyopaque,
    ) !http.Status {
        return self.bounded(0, postSseStreamTask, .{ self, url, headers, body, callback, ctx });
    }

    fn postSseStreamTask(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
        callback: SseCallback,
        ctx: ?*anyopaque,
    ) !http.Status {
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, .POST, url, headers, body, .{ .max_redirects = 3 });
        const status = response.head.status;
        if (ex.bodyless) return status;

        var response_body: Body = undefined;
        const reader = try response_body.start(&ex, &response);

        if (@intFromEnum(status) >= 400) {
            if (self.last_sse_error_body) |b| {
                self.allocator.free(b);
                self.last_sse_error_body = null;
            }
            var err_buf: std.ArrayList(u8) = .empty;
            defer err_buf.deinit(self.allocator);
            reader.appendRemaining(self.allocator, &err_buf, .limited(max_sse_error_body)) catch |err| switch (err) {
                // The part that arrived still explains the failure.
                error.ReadFailed => if (ex.bodyError() == error.Canceled) return error.Canceled,
                error.StreamTooLong, error.OutOfMemory => {},
            };
            self.last_sse_error_body = err_buf.toOwnedSlice(self.allocator) catch null;
            return status;
        }

        var stream: sse.Stream = .{};
        defer stream.deinit(self.allocator);
        while (true) {
            const e = stream.next(self.allocator, reader) catch |err| switch (err) {
                error.ReadFailed => return response_body.failure(),
                else => |x| return x,
            } orelse {
                try response_body.finish();
                break;
            };
            const event = toSseEvent(e);
            if (!callback(event, ctx) or event.done) break;
        }
        return status;
    }

    // ------------------------------------------------------------------
    // Streaming to a writer
    // ------------------------------------------------------------------

    /// Stream a request's response body to `dest`, decoding Content-Encoding.
    /// Bytes reach `dest` before the body's checksum and length can be
    /// checked, so on any error what it holds is to be thrown away.
    /// The body is written even on an error status so callers can read error
    /// payloads. Caller owns the Writer and must flush it.
    fn streamToWriter(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        dest: *std.Io.Writer,
        options: RequestOptions,
    ) !StreamedResponse {
        return self.bounded(options.timeout_ns, streamToWriterTask, .{ self, method, url, headers, body, dest, options });
    }

    fn streamToWriterTask(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        dest: *std.Io.Writer,
        options: RequestOptions,
    ) !StreamedResponse {
        var ex: Exchange = .{ .allocator = self.allocator, .decode = options.decode_body };
        defer ex.deinit();
        var response = try self.send(&ex, method, url, headers, body, options);
        const status = response.head.status;
        return .{ .status = status, .bytes_written = try pipeBody(&ex, &response, dest, options) };
    }

    /// `reader.stream`, also for a writer without a buffer, on which std's
    /// socket reader asserts.
    fn moveSome(reader: *std.Io.Reader, dest: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        if (dest.buffer.len > 0) return reader.stream(dest, limit);
        const n = try dest.write(limit.slice(try reader.peekGreedy(1)));
        reader.toss(n);
        return n;
    }

    /// Write the whole body to `dest` and check that it is complete.
    fn pipeBody(ex: *Exchange, response: *http.Client.Response, dest: *std.Io.Writer, options: RequestOptions) !u64 {
        if (ex.bodyless) return 0;
        var response_body: Body = undefined;
        const reader = try response_body.start(ex, response);
        const max = options.max_stream_size orelse
            if (response_body.inflate == null) std.math.maxInt(u64) else max_decoded_stream;
        var n: u64 = 0;
        while (true) {
            // One byte past the cap tells a body that ends there from one that goes on.
            if (n == max) {
                _ = reader.peekByte() catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => return response_body.failure(),
                };
                return error.StreamTooLong;
            }
            n += moveSome(reader, dest, .limited64(max - n)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return response_body.failure(),
                error.WriteFailed => |e| return e,
            };
        }
        try response_body.finish();
        return n;
    }

    /// Send `method` and deliver the final response in two parts: its head to
    /// `receiver`, then its body to the writer the receiver returns, as the
    /// bytes arrive. For a caller that decides by the status or a header what
    /// to do with a body, or does not want one in memory.
    ///
    /// The body is checked as `getFull` checks it, but only at its end, after
    /// the bytes were written: on any error, what the writer holds is to be
    /// thrown away. The caller flushes the writer. A writer that fails ends the
    /// call with `error.WriteFailed` and closes the connection.
    ///
    /// Bodies to send follow the rule of `request`.
    pub fn requestStream(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        receiver: Receiver,
        options: RequestOptions,
    ) !StreamResult {
        const bytes = try contentFor(method, body);
        const content: ?Content = if (bytes) |b| .{ .bytes = b } else null;
        return self.bounded(options.timeout_ns, requestStreamTask, .{ self, method, url, headers, content, receiver, options });
    }

    /// `requestStream` with a body that is read while it is sent. For POST,
    /// PUT, PATCH and DELETE; any other method is `error.BodyNotAllowed`.
    ///
    /// The response is read once the body is sent, or once the server takes no
    /// more of it. See `Outcome.body_cut` and `RequestOptions.send_stall_ns`.
    pub fn requestStreamFrom(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        source: BodySource,
        receiver: Receiver,
        options: RequestOptions,
    ) !StreamResult {
        if (!method.requestHasBody() and method != .DELETE) return error.BodyNotAllowed;
        return self.bounded(options.timeout_ns, requestStreamTask, .{ self, method, url, headers, Content{ .source = source }, receiver, options });
    }

    fn requestStreamTask(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?Content,
        receiver: Receiver,
        options: RequestOptions,
    ) !StreamResult {
        var ex: Exchange = .{ .allocator = self.allocator, .decode = options.decode_body, .receiver = receiver };
        defer ex.deinit();
        var response = try self.sendContent(&ex, method, url, headers, body, options);
        const status = response.head.status;

        const dest = try self.showHead(&ex, &response.head, url, !ex.bodyless, receiver.ctx, receiver.head);
        const writer = dest orelse {
            if (!ex.bodyless) ex.abandon();
            return .{ .status = status, .bytes_written = 0, .complete = ex.bodyless };
        };
        return .{ .status = status, .bytes_written = try pipeBody(&ex, &response, writer, options), .complete = true };
    }

    /// POST with response body streamed directly to `dest` — no intermediate buffering.
    pub fn postStreamToWriter(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, dest: *std.Io.Writer, options: RequestOptions) !StreamedResponse {
        return self.streamToWriter(.POST, url, headers, body, dest, options);
    }

    /// GET with response body streamed directly to `dest` — no intermediate buffering.
    pub fn getStreamToWriter(self: *HttpClient, url: []const u8, headers: []const http.Header, dest: *std.Io.Writer, options: RequestOptions) !StreamedResponse {
        return self.streamToWriter(.GET, url, headers, null, dest, options);
    }

    /// PUT with response body streamed directly to `dest` — no intermediate buffering.
    pub fn putStreamToWriter(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, dest: *std.Io.Writer, options: RequestOptions) !StreamedResponse {
        return self.streamToWriter(.PUT, url, headers, body, dest, options);
    }

    /// PATCH with response body streamed directly to `dest` — no intermediate buffering.
    pub fn patchStreamToWriter(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, dest: *std.Io.Writer, options: RequestOptions) !StreamedResponse {
        return self.streamToWriter(.PATCH, url, headers, body, dest, options);
    }

    /// DELETE with response body streamed directly to `dest` — no intermediate buffering.
    pub fn deleteStreamToWriter(self: *HttpClient, url: []const u8, headers: []const http.Header, dest: *std.Io.Writer, options: RequestOptions) !StreamedResponse {
        return self.streamToWriter(.DELETE, url, headers, null, dest, options);
    }

    // ------------------------------------------------------------------
    // Buffered requests
    // ------------------------------------------------------------------

    /// Send `method` with an optional body. POST, PUT and PATCH without one
    /// send an empty body. DELETE may have one, for servers that give it a
    /// meaning; RFC 9110 §9.3.5 defines none. On any other method a body is
    /// `error.BodyNotAllowed`.
    pub fn request(self: *HttpClient, method: http.Method, url: []const u8, headers: []const http.Header, body: ?[]const u8, options: RequestOptions) !Response {
        return self.requestBuffered(method, url, headers, try contentFor(method, body), options);
    }

    /// Perform a POST request
    pub fn post(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8) !Response {
        return self.requestBuffered(.POST, url, headers, body, .{});
    }

    /// Perform a POST request with custom options
    pub fn postWithOptions(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, options: RequestOptions) !Response {
        return self.requestBuffered(.POST, url, headers, body, options);
    }

    /// POST that also returns one response header, matched case-insensitively.
    pub fn postExtractHeader(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
        extract_header: []const u8,
    ) !ResponseWithHeader {
        return self.bounded(0, postExtractHeaderTask, .{ self, url, headers, body, extract_header });
    }

    fn postExtractHeaderTask(
        self: *HttpClient,
        url: []const u8,
        headers: []const http.Header,
        body: []const u8,
        extract_header: []const u8,
    ) !ResponseWithHeader {
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, .POST, url, headers, body, .{ .max_redirects = 3 });

        var extracted: ?[]u8 = null;
        errdefer if (extracted) |v| self.allocator.free(v);
        var it = response.head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, extract_header)) {
                extracted = try self.allocator.dupe(u8, header.value);
                break;
            }
        }
        const status = response.head.status;
        const data = try self.readBody(&ex, &response, 64 * 1024 * 1024);
        return .{ .status = status, .body = data, .header_value = extracted, .allocator = self.allocator };
    }

    /// Perform a GET request
    pub fn get(self: *HttpClient, url: []const u8, headers: []const http.Header) !Response {
        return self.requestBuffered(.GET, url, headers, null, .{});
    }

    /// Perform a GET request with custom options
    pub fn getWithOptions(self: *HttpClient, url: []const u8, headers: []const http.Header, options: RequestOptions) !Response {
        return self.requestBuffered(.GET, url, headers, null, options);
    }

    /// GET that also returns the response headers. With `max_redirects = 0` a
    /// 3xx comes back as the response, its Location as the server wrote it, for
    /// a caller that follows redirects by its own rules. Such a caller takes
    /// over what this client does between hops: dropping credentials for
    /// another origin, refusing https to http, and limiting the count.
    /// `address_policy` applies to each call either way.
    pub fn getFull(self: *HttpClient, url: []const u8, headers: []const http.Header, options: RequestOptions) !FullResponse {
        return self.bounded(options.timeout_ns, getFullTask, .{ self, url, headers, options });
    }

    fn getFullTask(self: *HttpClient, url: []const u8, headers: []const http.Header, options: RequestOptions) !FullResponse {
        var ex: Exchange = .{ .allocator = self.allocator, .decode = options.decode_body };
        defer ex.deinit();
        var response = try self.send(&ex, .GET, url, headers, null, options);
        const status = response.head.status;

        // Copied first: reading the body reuses the buffer they are in.
        const header_bytes = try self.allocator.dupe(u8, response.head.bytes);
        errdefer self.allocator.free(header_bytes);
        var list: std.ArrayList(http.Header) = .empty;
        defer list.deinit(self.allocator);
        var it: http.HeaderIterator = .init(header_bytes);
        while (it.next()) |h| try list.append(self.allocator, h);
        const kept = try list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(kept);

        const data = try self.readBody(&ex, &response, options.max_body_size);
        return .{ .status = status, .headers = kept, .body = data, .allocator = self.allocator, .header_bytes = header_bytes };
    }

    /// GET that never follows a redirect: a 3xx comes back as the response.
    /// For endpoints such as a cloud metadata server, where following a
    /// redirect would send its headers somewhere else.
    pub fn getNoRedirect(self: *HttpClient, url: []const u8, headers: []const http.Header) !Response {
        return self.requestBuffered(.GET, url, headers, null, .{ .max_redirects = 0 });
    }

    /// Perform a PUT request
    pub fn put(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8) !Response {
        return self.requestBuffered(.PUT, url, headers, body, .{});
    }

    pub fn putWithOptions(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, options: RequestOptions) !Response {
        return self.requestBuffered(.PUT, url, headers, body, options);
    }

    /// Perform a PATCH request
    pub fn patch(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8) !Response {
        return self.requestBuffered(.PATCH, url, headers, body, .{});
    }

    pub fn patchWithOptions(self: *HttpClient, url: []const u8, headers: []const http.Header, body: []const u8, options: RequestOptions) !Response {
        return self.requestBuffered(.PATCH, url, headers, body, options);
    }

    /// Perform a DELETE request
    pub fn delete(self: *HttpClient, url: []const u8, headers: []const http.Header) !Response {
        return self.requestBuffered(.DELETE, url, headers, null, .{});
    }

    pub fn deleteWithOptions(self: *HttpClient, url: []const u8, headers: []const http.Header, options: RequestOptions) !Response {
        return self.requestBuffered(.DELETE, url, headers, null, options);
    }

    /// HEAD: the status and header section only. RFC 9110 §9.3.2: no body
    /// follows, whatever Content-Length says.
    pub fn head(self: *HttpClient, url: []const u8, headers: []const http.Header) !Response {
        return self.requestBuffered(.HEAD, url, headers, null, .{});
    }

    /// GET that follows up to 10 redirects, each checked as any redirect is
    /// (see `AddressPolicy`).
    pub fn downloadLargeFile(self: *HttpClient, initial_url: []const u8, headers: []const http.Header, options: RequestOptions) !Response {
        var opts = options;
        opts.max_redirects = 10;
        return self.requestBuffered(.GET, initial_url, headers, null, opts);
    }
};
