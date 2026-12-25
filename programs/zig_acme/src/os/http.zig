//! The client's requests over http_sentinel, and its clock, pauses and randomness from the
//! operating system.

const std = @import("std");
const acme = @import("zig_acme");
const http = @import("http-sentinel");
const Allocator = std.mem.Allocator;
const HttpClient = http.HttpClient;

pub const Transport = struct {
    client: HttpClient,
    /// Set from another thread to end the pauses, and with them the work, early.
    stop: ?*const std.atomic.Value(bool) = null,
    /// Why the last request failed.
    last_error: ?anyerror = null,

    const timeout_ns = 60 * std.time.ns_per_s;
    const user_agent = "zig_acme/0.1";

    /// `roots_pem`, if given, replaces the system's trust anchors: for a private authority.
    pub fn init(gpa: Allocator, io: std.Io, roots_pem: ?[]const u8) !Transport {
        var client = HttpClient.initWithIo(gpa, io);
        errdefer client.deinit();
        if (roots_pem) |pem| try client.setCaBundlePem(pem);
        return .{ .client = client };
    }

    pub fn deinit(t: *Transport) void {
        t.client.deinit();
    }

    pub fn env(t: *Transport) acme.Env {
        return .{ .ctx = t, .sendFn = send, .nowFn = now, .waitFn = wait, .entropy = acme.tls.system.entropy };
    }

    fn of(ctx: ?*anyopaque) *Transport {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn now(ctx: ?*anyopaque) i64 {
        return std.Io.Timestamp.now(of(ctx).client.io(), .real).toSeconds();
    }

    fn wait(ctx: ?*anyopaque, ms: u64) error{Canceled}!void {
        const t = of(ctx);
        var left = ms;
        while (left != 0) {
            if (t.stop) |s| if (s.load(.acquire)) return error.Canceled;
            const step = @min(left, 250);
            try std.Io.sleep(t.client.io(), .fromMilliseconds(@intCast(step)), .awake);
            left -= step;
        }
        if (t.stop) |s| if (s.load(.acquire)) return error.Canceled;
    }

    const Capture = struct {
        arena: Allocator,
        now: i64,
        body: std.Io.Writer.Allocating,
        response: acme.Response = .{ .status = 0 },
        out_of_memory: bool = false,

        fn head(response: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
            const c: *Capture = @ptrCast(@alignCast(ctx.?));
            c.keep(response) catch {
                c.out_of_memory = true;
                return null;
            };
            return &c.body.writer;
        }

        fn keep(c: *Capture, r: *const HttpClient.ResponseHead) !void {
            c.response.status = @backingInt(r.status);
            inline for (.{ .{ "replay_nonce", "replay-nonce" }, .{ "location", "location" }, .{ "content_type", "content-type" } }) |f| {
                if (r.header(f[1])) |v| @field(c.response, f[0]) = try c.arena.dupe(u8, v);
            }
            if (r.header("retry-after")) |v| c.response.retry_after = acme.time.parseRetryAfter(v, c.now);
        }
    };

    fn send(ctx: ?*anyopaque, arena: Allocator, request: acme.Request) acme.TransportError!acme.Response {
        const t = of(ctx);
        if (t.stop) |s| if (s.load(.acquire)) return error.Canceled;
        var c: Capture = .{ .arena = arena, .now = now(ctx), .body = .init(arena) };
        const headers = [_]std.http.Header{
            .{ .name = "user-agent", .value = user_agent },
            .{ .name = "content-type", .value = "application/jose+json" },
        };
        const post = request.method == .POST;
        _ = t.client.requestStream(
            switch (request.method) {
                .GET => .GET,
                .HEAD => .HEAD,
                .POST => .POST,
            },
            request.url,
            headers[0..if (post) 2 else 1],
            if (post) request.body else null,
            .{ .ctx = &c, .head = Capture.head },
            .{ .max_redirects = 0, .timeout_ns = timeout_ns, .max_stream_size = request.max_body },
        ) catch |e| {
            t.last_error = e;
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                error.StreamTooLong => error.ResponseTooLarge,
                error.CertificateHostMismatch,
                error.CertificateExpired,
                error.CertificateNotYetValid,
                error.CertificateNotTrusted,
                error.CertificateInvalid,
                error.TlsInitializationFailed,
                => error.TlsFailed,
                else => error.ConnectionFailed,
            };
        };
        if (c.out_of_memory) return error.OutOfMemory;
        c.response.body = c.body.written();
        return c.response;
    }
};
