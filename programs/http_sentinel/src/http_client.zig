// Copyright (c) 2025 QUANTUM ENCODING LTD
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

const std = @import("std");
const http = std.http;
const net_policy = @import("net_policy.zig");
const ca = @import("ca.zig");
const sse = @import("sse.zig");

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

fn splitHeaders(gpa: std.mem.Allocator, headers: []const http.Header) !Split {
    var std_headers: http.Client.Request.Headers = .{};
    var extra: std.ArrayList(http.Header) = .empty;
    errdefer extra.deinit(gpa);
    for (headers) |h| {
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

/// A pure-Zig HTTP/1.1 client over `std.http.Client`, safe to share only
/// within one thread (use one client per worker).
pub const HttpClient = struct {
    allocator: std.mem.Allocator,
    /// Non-null only when this client created its own `std.Io.Threaded` runtime
    /// (the `init` path). When an Io handle is injected via `initWithIo` — e.g.
    /// a Zigix `std.Io` backend, or a single-threaded runtime on a single-core
    /// target — this stays null and `deinit` will not tear down a runtime it
    /// does not own.
    io_threaded: ?*std.Io.Threaded,
    /// The Io handle every request is driven through. When `io_threaded` is
    /// null the handle is owned by the caller, who must keep it alive for the
    /// lifetime of this client.
    io_handle: std.Io,
    client: http.Client,
    /// Captured response body when an SSE streaming request returned a 4xx/5xx
    /// status. Owned by `allocator` and freed by `deinit` (or on the next
    /// failed call). Lets callers surface the upstream error message to the
    /// user instead of an opaque ApiRequestFailed.
    last_sse_error_body: ?[]u8 = null,
    /// Which destinations requests may reach. See `AddressPolicy`.
    address_policy: AddressPolicy = .default,

    /// Initialize a new HTTP client backed by the default `std.Io.Threaded`
    /// runtime (pure Zig — no libc). Suitable for any hosted target.
    pub fn init(allocator: std.mem.Allocator) !HttpClient {
        const io_threaded = try allocator.create(std.Io.Threaded);
        errdefer allocator.destroy(io_threaded);
        io_threaded.* = std.Io.Threaded.init(allocator, .{});

        var self = initWithIo(allocator, io_threaded.io());
        self.io_threaded = io_threaded;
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
            .io_threaded = null,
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
        if (self.last_sse_error_body) |b| {
            self.allocator.free(b);
            self.last_sse_error_body = null;
        }
        self.last_sse_error_body = self.allocator.dupe(u8, body) catch null;
    }

    /// Clean up client resources
    pub fn deinit(self: *HttpClient) void {
        if (self.last_sse_error_body) |b| {
            self.allocator.free(b);
            self.last_sse_error_body = null;
        }
        self.client.deinit();
        if (self.io_threaded) |threaded| {
            threaded.deinit();
            self.allocator.destroy(threaded);
        }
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

    /// Configuration options for requests
    pub const RequestOptions = struct {
        /// Cap on the response body after decoding Content-Encoding. A larger
        /// body fails with `error.StreamTooLong` rather than being truncated.
        max_body_size: usize = 64 * 1024 * 1024,
        timeout_ns: u64 = 0,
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

        fn deinit(ex: *Exchange) void {
            ex.endHop();
            if (ex.url) |u| ex.allocator.free(u);
            if (ex.headers) |h| ex.allocator.free(h);
            if (ex.extra) |h| ex.allocator.free(h);
        }

        fn endHop(ex: *Exchange) void {
            if (ex.have_req) ex.req.deinit();
            ex.have_req = false;
        }
    };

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

    /// Resolve the hop's host, refuse it if any address is special-purpose,
    /// and open the connection to the exact address that was checked.
    fn connectChecked(self: *HttpClient, uri: std.Uri) !*http.Client.Connection {
        const protocol = http.Client.Protocol.fromScheme(uri.scheme) orelse return error.UnsupportedUriScheme;
        const port = uri.port orelse defaultPort(uri.scheme) orelse return error.UnsupportedUriScheme;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return error.UriMissingHost).toRaw(&host_buf) catch return error.NameTooLong;
        const addr = try net_policy.resolveGlobal(self.io_handle, host, port);
        // std.http.Client cannot connect to a bracketed IPv6 literal either.
        const proxied_host = std.Io.net.HostName.init(host) catch return error.InvalidHostName;
        var ip_buf: [64]u8 = undefined;
        const ip_text = try net_policy.formatAddress(addr, &ip_buf);
        if (protocol == .tls) try self.ensureTrustStore();
        return self.client.connectTcpOptions(.{
            .host = .{ .bytes = ip_text },
            .port = port,
            .protocol = protocol,
            .proxied_host = proxied_host,
            .proxied_port = port,
        });
    }

    /// Whether the host of `uri` is special-purpose by literal, by name, or by
    /// any address it resolves to.
    fn targetsSpecialPurpose(self: *HttpClient, uri: std.Uri) bool {
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return true).toRaw(&host_buf) catch return true;
        const port = uri.port orelse defaultPort(uri.scheme) orelse return true;
        _ = net_policy.resolveGlobal(self.io_handle, host, port) catch |err| return err == error.SsrfBlocked;
        return false;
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
        max_redirects: u8,
    ) !http.Client.Response {
        try validateHeaders(headers_in);

        var method = method_in;
        var body = body_in;
        var headers = headers_in;
        var uri = try std.Uri.parse(url_in);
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
            const connection: ?*http.Client.Connection = if (check) try self.connectChecked(uri) else null;

            const split = splitHeaders(self.allocator, headers) catch |err| {
                if (connection) |c| self.client.connection_pool.release(c, self.io_handle);
                return err;
            };
            if (ex.extra) |old| self.allocator.free(old);
            ex.extra = split.extra;

            ex.req = self.client.request(method, uri, .{
                .headers = split.std_headers,
                .extra_headers = split.extra,
                .redirect_behavior = .unhandled,
                .connection = connection,
            }) catch |err| {
                if (connection) |c| self.client.connection_pool.release(c, self.io_handle);
                return err;
            };
            ex.have_req = true;

            if (body) |b| {
                ex.req.transfer_encoding = .{ .content_length = b.len };
                var body_writer = try ex.req.sendBodyUnflushed(&.{});
                try body_writer.writer.writeAll(b);
                try body_writer.end();
                const conn = ex.req.connection orelse return error.ConnectionLost;
                try conn.flush();
            } else {
                try ex.req.sendBodiless();
            }

            const response = try ex.req.receiveHead(&.{});
            const status = response.head.status;
            if (!isFollowableRedirect(status) or max_redirects == 0) return response;
            const location = response.head.location orelse return response;
            if (hops >= max_redirects) return error.TooManyRedirects;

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
                origin_special = self.targetsSpecialPurpose(first_uri);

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

            ex.endHop();
            if (ex.url) |old| self.allocator.free(old);
            ex.url = next_url;
            next_url_owned = false;
            uri = next;
            hops += 1;
        }
    }

    /// Read the whole body, decoding any Content-Encoding the server applied.
    /// A body that fails to decode is an error, never returned as raw bytes.
    fn readBody(self: *HttpClient, response: *http.Client.Response, max_body_size: usize) ![]u8 {
        var transfer_buffer: [8192]u8 = undefined;
        var decompress: http.Decompress = undefined;
        var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
        const coding = response.head.content_encoding;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, &decompress_buffer);
        const data = reader.allocRemaining(self.allocator, std.Io.Limit.limited(max_body_size)) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
        errdefer self.allocator.free(data);
        try verifyTrailer(coding, &decompress, data);
        return data;
    }

    /// Check the integrity trailer of a gzip member (RFC 1952 §2.3.1: CRC-32
    /// and ISIZE) or zlib stream (RFC 1950 §2.2: Adler-32) against the decoded
    /// bytes. std's decoder reads the trailer but does not compare it.
    fn verifyTrailer(coding: http.ContentEncoding, decompress: *const http.Decompress, decoded: []const u8) error{CorruptBody}!void {
        switch (coding) {
            .gzip => {
                const t = decompress.flate.container_metadata.gzip;
                if (t.crc != std.hash.Crc32.hash(decoded)) return error.CorruptBody;
                if (t.count != @as(u32, @truncate(decoded.len))) return error.CorruptBody;
            },
            .deflate => {
                const t = decompress.flate.container_metadata.zlib;
                if (t.adler != std.hash.Adler32.hash(decoded)) return error.CorruptBody;
            },
            else => {},
        }
    }

    fn requestBuffered(
        self: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        options: RequestOptions,
    ) !Response {
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, method, url, headers, body, options.max_redirects);
        const status = response.head.status;
        const data = if (method == .HEAD)
            try self.allocator.alloc(u8, 0)
        else
            try self.readBody(&response, options.max_body_size);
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
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, .POST, url, headers, body, 3);
        const status = response.head.status;

        var transfer_buffer: [16384]u8 = undefined;
        var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, &decompress_buffer);

        if (@intFromEnum(status) >= 400) {
            if (self.last_sse_error_body) |b| {
                self.allocator.free(b);
                self.last_sse_error_body = null;
            }
            var err_buf: std.Io.Writer.Allocating = .init(self.allocator);
            defer err_buf.deinit();
            _ = reader.streamRemaining(&err_buf.writer) catch {};
            self.last_sse_error_body = err_buf.toOwnedSlice() catch null;
            return status;
        }

        var stream: sse.Stream = .{};
        defer stream.deinit(self.allocator);
        while (true) {
            const e = stream.next(self.allocator, reader) catch |err| switch (err) {
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                else => |x| return x,
            } orelse break;
            const event = toSseEvent(e);
            if (!callback(event, ctx) or event.done) break;
        }
        return status;
    }

    // ------------------------------------------------------------------
    // Streaming to a writer
    // ------------------------------------------------------------------

    /// Stream a request's response body to `dest`, decoding Content-Encoding.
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
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, method, url, headers, body, options.max_redirects);
        const status = response.head.status;

        var transfer_buffer: [16384]u8 = undefined;
        var decompress: http.Decompress = undefined;
        var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, &decompress_buffer);
        const n = reader.streamRemaining(dest) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
        return .{ .status = status, .bytes_written = n };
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
        var ex: Exchange = .{ .allocator = self.allocator };
        defer ex.deinit();
        var response = try self.send(&ex, .POST, url, headers, body, 3);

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
        const data = try self.readBody(&response, 64 * 1024 * 1024);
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
