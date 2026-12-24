// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Retry policy tests. What may be repeated comes from RFC 9110 §9.2.2,
//! §15.5.9, §15.6.4, RFC 6585 §4 and RFC 8470 §5.2; the delay formula from
//! the AWS Architecture Blog, "Exponential Backoff And Jitter"
//! (https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/).
//! Requests go to a loopback server that counts them; time is virtual.

const std = @import("std");
const http_client = @import("http_client.zig");
const retry = @import("retry/retry.zig");
const script = @import("testing/script_server.zig");
const virtual_time = @import("testing/virtual_time.zig");
const HttpClient = http_client.HttpClient;
const RetryEngine = retry.RetryEngine;
const Outcome = retry.Outcome;

const gpa = std.testing.allocator;

const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

fn status(comptime line: []const u8, comptime headers: []const u8) script.Step {
    return .{ .respond = "HTTP/1.1 " ++ line ++ "\r\n" ++ headers ++ "Content-Length: 0\r\n\r\n" };
}

const Fixture = struct {
    threaded: std.Io.Threaded,
    io: std.Io,
    client: HttpClient,
    engine: RetryEngine,
    url_buf: [128]u8,

    fn init(self: *Fixture, config: retry.RetryConfig) void {
        self.threaded = .init(gpa, .{});
        self.io = virtual_time.init(self.threaded.io());
        self.client = .initWithIo(gpa, self.io);
        self.engine = .init(gpa, config, self.io);
    }
    fn deinit(self: *Fixture) void {
        self.client.deinit();
        virtual_time.deinit();
        self.threaded.deinit();
    }
    fn url(self: *Fixture, server: *const script.Server) []const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}/", .{server.port}) catch "";
    }
};

// ---------------------------------------------------------------------------
// What may be repeated
// ---------------------------------------------------------------------------

test "RFC 9110 §9.2.1/§9.2.2: the idempotent methods are the safe ones plus PUT and DELETE" {
    const m = std.http.Method;
    for ([_]m{ .GET, .HEAD, .OPTIONS, .TRACE, .PUT, .DELETE }) |x| try std.testing.expect(retry.isIdempotentMethod(x));
    // PATCH: RFC 5789 §2, "neither safe nor idempotent".
    for ([_]m{ .POST, .PATCH, .CONNECT }) |x| try std.testing.expect(!retry.isIdempotentMethod(x));
}

test "mayRetry: statuses, by whether the request is idempotent" {
    const Row = struct { code: u10, idempotent: bool, other: bool };
    const rows = [_]Row{
        .{ .code = 200, .idempotent = false, .other = false },
        .{ .code = 304, .idempotent = false, .other = false },
        .{ .code = 400, .idempotent = false, .other = false },
        .{ .code = 401, .idempotent = false, .other = false },
        .{ .code = 404, .idempotent = false, .other = false },
        .{ .code = 408, .idempotent = true, .other = true },
        .{ .code = 409, .idempotent = false, .other = false },
        .{ .code = 425, .idempotent = true, .other = true },
        .{ .code = 429, .idempotent = true, .other = true },
        .{ .code = 500, .idempotent = true, .other = false },
        .{ .code = 501, .idempotent = false, .other = false },
        .{ .code = 502, .idempotent = true, .other = false },
        .{ .code = 503, .idempotent = true, .other = false },
        .{ .code = 504, .idempotent = true, .other = false },
        .{ .code = 505, .idempotent = false, .other = false },
    };
    for (rows) |r| {
        const o: Outcome = .{ .sent = true, .status = @enumFromInt(r.code) };
        try std.testing.expectEqual(r.idempotent, retry.mayRetry(true, o, null));
        try std.testing.expectEqual(r.other, retry.mayRetry(false, o, null));
    }
    // §15.6.4: with a Retry-After the server has said when to come back.
    try std.testing.expect(retry.mayRetry(false, .{ .sent = true, .status = .service_unavailable, .retry_after_ms = 0 }, null));
}

test "mayRetry: an upload the server refused part-way is never repeated" {
    for ([_]u16{ 408, 413, 429, 503 }) |code| {
        const o: Outcome = .{ .sent = true, .status = @enumFromInt(code), .retry_after_ms = 0, .body_cut = true };
        try std.testing.expect(!retry.mayRetry(true, o, null));
        try std.testing.expect(!retry.mayRetry(true, o, error.IncompleteBody));
    }
}

test "mayRetry: after an error, a non-idempotent request is repeated only if nothing was sent" {
    for ([_]anyerror{ error.ConnectionRefused, error.Timeout, error.ConnectTimeout, error.ConnectionResetByPeer, error.HttpConnectionClosing, error.ReadFailed, error.IncompleteBody }) |err| {
        try std.testing.expect(retry.mayRetry(true, .{ .sent = true }, err));
        try std.testing.expect(retry.mayRetry(false, .{ .sent = false }, err));
        try std.testing.expect(!retry.mayRetry(false, .{ .sent = true }, err));
    }
    for ([_]anyerror{ error.Canceled, error.OutOfMemory, error.InvalidHeader, error.SsrfBlocked, error.InsecureRedirect, error.TooManyRedirects, error.StreamTooLong, error.CorruptBody, error.UnsupportedUriScheme }) |err| {
        try std.testing.expect(!retry.mayRetry(true, .{ .sent = false }, err));
        try std.testing.expect(!retry.mayRetry(true, .{ .sent = true }, err));
    }
}

test "request: a GET is retried through 503 and a dropped connection until it succeeds" {
    var f: Fixture = undefined;
    f.init(.{});
    defer f.deinit();
    const server = try script.Server.start(gpa, f.threaded.io(), &.{
        &.{status("503 Service Unavailable", "Connection: close\r\n")},
        &.{.drop},
        &.{.{ .respond = ok }},
    });
    defer server.finish();
    var attempts: u32 = 0;
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{ .attempts = &attempts });
    defer r.deinit();
    try std.testing.expectEqualStrings("ok", r.body);
    try std.testing.expectEqual(@as(u32, 3), attempts);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "RFC 9110 §9.2.2: a POST is sent once when its fate is unknown" {
    const cases = [_]script.Step{
        .drop,
        status("500 Internal Server Error", ""),
        status("502 Bad Gateway", ""),
        status("503 Service Unavailable", ""),
        status("504 Gateway Timeout", ""),
    };
    inline for (cases) |step| {
        var f: Fixture = undefined;
        f.init(.{});
        defer f.deinit();
        const server = try script.Server.startOptions(gpa, f.threaded.io(), &.{&.{step}}, true);
        defer server.finish();
        if (f.engine.request(&f.client, .POST, f.url(server), &.{}, "amount=1", .{})) |r| {
            var resp = r;
            resp.deinit();
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        try std.testing.expectEqual(@as(usize, 0), virtual_time.sleeps().len);
    }
}

test "a POST is repeated when refused unprocessed, or when the caller vouches for it" {
    const Case = struct { first: script.Step, headers: []const std.http.Header = &.{}, idempotent: ?bool = null };
    const cases = [_]Case{
        .{ .first = status("429 Too Many Requests", "") },
        .{ .first = status("408 Request Timeout", "Connection: close\r\n") },
        .{ .first = status("503 Service Unavailable", "Retry-After: 1\r\n") },
        .{ .first = .drop, .headers = &.{.{ .name = "Idempotency-Key", .value = "8e03978e-40d5-43e8-bc93-6894a57f9324" }} },
        .{ .first = .drop, .idempotent = true },
    };
    inline for (cases) |c| {
        var f: Fixture = undefined;
        f.init(.{});
        defer f.deinit();
        const server = try script.Server.start(gpa, f.threaded.io(), &.{ &.{ c.first, .{ .respond = ok } }, &.{.{ .respond = ok }} });
        defer server.finish();
        var r = try f.engine.request(&f.client, .POST, f.url(server), c.headers, "amount=1", .{ .idempotent = c.idempotent });
        defer r.deinit();
        try std.testing.expectEqual(std.http.Status.ok, r.status);
        try std.testing.expectEqual(@as(usize, 2), server.requestCount());
        try std.testing.expect(std.mem.endsWith(u8, server.request(1).bytes, "\r\n\r\namount=1"));
    }
}

test "the caller can also forbid repeating an idempotent method" {
    var f: Fixture = undefined;
    f.init(.{});
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.threaded.io(), &.{&.{status("500 Internal Server Error", "")}}, true);
    defer server.finish();
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{ .idempotent = false });
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "when attempts run out the last response is returned" {
    var f: Fixture = undefined;
    f.init(.{ .max_attempts = 3 });
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.threaded.io(), &.{&.{status("502 Bad Gateway", "")}}, true);
    defer server.finish();
    var attempts: u32 = 0;
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{ .attempts = &attempts });
    defer r.deinit();
    try std.testing.expectEqual(std.http.Status.bad_gateway, r.status);
    try std.testing.expectEqual(@as(u32, 3), attempts);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expectEqual(@as(usize, 2), virtual_time.sleeps().len);
}

// ---------------------------------------------------------------------------
// When
// ---------------------------------------------------------------------------

test "AWS backoff formula: min(cap, base * 2^n), full and equal jitter" {
    const config: retry.RetryConfig = .{ .base_delay_ms = 100, .max_delay_ms = 1_000, .jitter_factor = 0 };
    const capped = [_]u64{ 100, 200, 400, 800, 1_000, 1_000 };
    for (capped, 0..) |want, n| try std.testing.expectEqual(want, retry.backoffDelayMs(config, @intCast(n), 0.9));

    var full = config;
    full.jitter_factor = 1;
    var equal = config;
    equal.jitter_factor = 0.5;
    for (capped, 0..) |temp, n| {
        // Full: random_between(0, temp). Equal: temp/2 + random_between(0, temp/2).
        try std.testing.expectEqual(temp, retry.backoffDelayMs(full, @intCast(n), 0));
        try std.testing.expectEqual(temp / 2, retry.backoffDelayMs(full, @intCast(n), 0.5));
        try std.testing.expectEqual(temp, retry.backoffDelayMs(equal, @intCast(n), 0));
        try std.testing.expectEqual(temp * 3 / 4, retry.backoffDelayMs(equal, @intCast(n), 0.5));
        try std.testing.expect(retry.backoffDelayMs(equal, @intCast(n), 0.999999) >= temp / 2);
    }
}

test "backoffDelayMs: extreme settings give the cap, never zero, a panic or a day-long sleep" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    for ([_]u32{ 64, 1000, std.math.maxInt(u32) }) |n| {
        try std.testing.expectEqual(@as(u64, 60_000), retry.backoffDelayMs(.{ .max_delay_ms = 60_000, .jitter_factor = 0 }, n, 0));
    }
    for ([_]f64{ nan, inf, -2.0 }) |multiplier| {
        const d = retry.backoffDelayMs(.{ .max_delay_ms = 60_000, .backoff_multiplier = multiplier, .jitter_factor = 0 }, 3, 0);
        try std.testing.expectEqual(@as(u64, 60_000), d);
    }
    try std.testing.expectEqual(retry.max_sleep_ms, retry.backoffDelayMs(.{ .base_delay_ms = std.math.maxInt(u64), .max_delay_ms = std.math.maxInt(u64), .jitter_factor = 0 }, 9, 0));
    for ([_]f64{ nan, 100, -5 }) |jitter| {
        const d = retry.backoffDelayMs(.{ .base_delay_ms = 100, .jitter_factor = jitter }, 0, 0.5);
        try std.testing.expect(d <= 100);
    }
}

test "request sleeps the jittered backoff between attempts" {
    var f: Fixture = undefined;
    f.init(.{ .max_attempts = 4, .base_delay_ms = 100, .max_delay_ms = 300 });
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.threaded.io(), &.{&.{status("500 Internal Server Error", "")}}, true);
    defer server.finish();
    // 0x80…: a random fraction of just over one half, so equal jitter gives
    // three quarters of each delay.
    virtual_time.setRandomByte(0x80);
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{});
    r.deinit();
    try std.testing.expectEqualSlices(u64, &.{ 74, 149, 224 }, virtual_time.sleeps());
}

test "RFC 9110 §10.2.3: Retry-After is a lower bound on the wait, and one past the limit ends the retries" {
    var f: Fixture = undefined;
    f.init(.{ .base_delay_ms = 100, .jitter_factor = 0, .max_retry_after_ms = 120_000 });
    defer f.deinit();
    const server = try script.Server.start(gpa, f.threaded.io(), &.{&.{
        status("429 Too Many Requests", "Retry-After: 120\r\n"),
        status("503 Service Unavailable", "Date: Fri, 31 Dec 1999 23:59:29 GMT\r\nRetry-After: Fri, 31 Dec 1999 23:59:59 GMT\r\n"),
        status("429 Too Many Requests", "Retry-After: 121\r\n"),
        .{ .respond = ok },
    }});
    defer server.finish();
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{});
    defer r.deinit();
    try std.testing.expectEqual(std.http.Status.too_many_requests, r.status);
    try std.testing.expectEqual(@as(?u64, 121_000), f.client.last_outcome.retry_after_ms);
    try std.testing.expectEqualSlices(u64, &.{ 120_100, 30_200 }, virtual_time.sleeps());
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "cancellation during a backoff ends the call instead of being swallowed" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Task = struct {
        fn fail(count: *std.atomic.Value(u32)) anyerror!void {
            _ = count.fetchAdd(1, .acq_rel);
            return error.ConnectionRefused;
        }
        fn run(engine: *RetryEngine, count: *std.atomic.Value(u32)) anyerror!void {
            return engine.execute(void, count, fail, null);
        }
    };
    var engine: RetryEngine = .init(gpa, .{ .max_attempts = 2, .base_delay_ms = 3_000 }, io);
    var count: std.atomic.Value(u32) = .init(0);
    var task = try io.concurrent(Task.run, .{ &engine, &count });
    while (count.load(.acquire) == 0) try io.sleep(.fromMilliseconds(1), .awake);
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expectEqual(@as(u32, 1), count.load(.acquire));
}

// ---------------------------------------------------------------------------
// execute
// ---------------------------------------------------------------------------

const Counter = struct {
    calls: u32 = 0,
    fail_with: anyerror,
    succeed_on: u32 = std.math.maxInt(u32),
    fn call(self: *Counter) anyerror!u32 {
        self.calls += 1;
        if (self.calls >= self.succeed_on) return self.calls;
        return self.fail_with;
    }
};

test "execute: attempts are bounded, 0 behaves as 1, and permanent errors are not repeated" {
    var f: Fixture = undefined;
    f.init(.{ .max_attempts = 4 });
    defer f.deinit();
    var c: Counter = .{ .fail_with = error.ConnectionRefused };
    try std.testing.expectError(error.ConnectionRefused, f.engine.execute(u32, &c, Counter.call, null));
    try std.testing.expectEqual(@as(u32, 4), c.calls);

    var third: Counter = .{ .fail_with = error.Timeout, .succeed_on = 3 };
    try std.testing.expectEqual(@as(u32, 3), try f.engine.execute(u32, &third, Counter.call, null));

    var permanent: Counter = .{ .fail_with = error.InvalidHeader };
    try std.testing.expectError(error.InvalidHeader, f.engine.execute(u32, &permanent, Counter.call, null));
    try std.testing.expectEqual(@as(u32, 1), permanent.calls);

    f.engine.config.max_attempts = 0;
    var once: Counter = .{ .fail_with = error.Timeout };
    try std.testing.expectError(error.Timeout, f.engine.execute(u32, &once, Counter.call, null));
    try std.testing.expectEqual(@as(u32, 1), once.calls);
}

// ---------------------------------------------------------------------------
// Circuit breaker
// ---------------------------------------------------------------------------

test "circuit breaker: opens at the threshold, admits one probe after the timeout, closes after three" {
    var f: Fixture = undefined;
    f.init(.{ .circuit_failure_threshold = 3, .circuit_recovery_timeout_ms = 1_000 });
    defer f.deinit();
    const cb = &f.engine.circuit_breaker.?;

    // A success in between starts the count again.
    for ([_]bool{ false, false, true, false, false }) |good| {
        try std.testing.expect(cb.admit());
        if (good) cb.onSuccess() else cb.onFailure();
    }
    try std.testing.expectEqual(retry.CircuitState.closed, cb.status().state);
    try std.testing.expect(cb.admit());
    cb.onFailure();
    try std.testing.expectEqual(retry.CircuitState.open, cb.status().state);
    try std.testing.expect(!cb.admit());

    virtual_time.advanceMs(999);
    try std.testing.expect(!cb.admit());
    virtual_time.advanceMs(1);
    // Asking for the status does not use up the probe.
    try std.testing.expect(cb.status().can_execute);
    try std.testing.expectEqual(retry.CircuitState.open, cb.status().state);
    try std.testing.expect(cb.admit());
    try std.testing.expect(!cb.admit());

    // A failed probe opens it again for a full timeout.
    cb.onFailure();
    try std.testing.expect(!cb.admit());
    virtual_time.advanceMs(1_000);
    for (0..3) |_| {
        try std.testing.expect(cb.admit());
        cb.onSuccess();
    }
    try std.testing.expectEqual(retry.CircuitState.closed, cb.status().state);
    try std.testing.expectEqual(@as(u32, 0), cb.status().failure_count);
}

test "circuit breaker: a probe that says nothing about the service frees its slot" {
    var f: Fixture = undefined;
    f.init(.{ .circuit_failure_threshold = 1, .circuit_recovery_timeout_ms = 1 });
    defer f.deinit();
    const cb = &f.engine.circuit_breaker.?;
    try std.testing.expect(cb.admit());
    cb.onFailure();
    virtual_time.advanceMs(1);
    try std.testing.expect(cb.admit());
    cb.onNeutral();
    try std.testing.expectEqual(retry.CircuitState.half_open, cb.status().state);
    try std.testing.expect(cb.admit());
}

test "circuit breaker: every failed attempt counts, client errors do not, and an open circuit sends nothing" {
    var f: Fixture = undefined;
    f.init(.{ .max_attempts = 10, .circuit_failure_threshold = 3 });
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.threaded.io(), &.{
        &.{ status("404 Not Found", ""), status("404 Not Found", ""), status("404 Not Found", ""), status("404 Not Found", "Connection: close\r\n") },
        &.{status("503 Service Unavailable", "Connection: close\r\n")},
    }, true);
    defer server.finish();
    for (0..4) |_| {
        var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{});
        r.deinit();
    }
    try std.testing.expectEqual(@as(u32, 0), f.engine.getCircuitBreakerStatus().?.failure_count);
    // The third 503 opens the circuit: its response is returned and the
    // remaining attempts are not made.
    var r = try f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{});
    try std.testing.expectEqual(std.http.Status.service_unavailable, r.status);
    r.deinit();
    try std.testing.expectEqual(@as(usize, 7), server.requestCount());
    try std.testing.expectError(error.CircuitBreakerOpen, f.engine.request(&f.client, .GET, f.url(server), &.{}, null, .{}));
    try std.testing.expectEqual(@as(usize, 7), server.requestCount());
}

// ---------------------------------------------------------------------------
// Rate limiter
// ---------------------------------------------------------------------------

test "rate limiter: the burst passes, then callers are spaced at the refill rate" {
    var f: Fixture = undefined;
    f.init(.{ .max_requests_per_minute = 2 });
    defer f.deinit();
    const rl = &f.engine.rate_limiter;
    // 2 per minute is one every 30 s, however long the queue.
    for (0..5) |_| try rl.acquire();
    try std.testing.expectEqualSlices(u64, &.{ 30_000, 30_000, 30_000 }, virtual_time.sleeps());
    // Three tokens promised to callers still waiting: the next is the fourth
    // in line.
    virtual_time.forgetSleeps();
    rl.tokens = -3;
    rl.last_refill = .now(rl.io, .awake);
    try rl.acquire();
    try std.testing.expectEqualSlices(u64, &.{120_000}, virtual_time.sleeps());
    try std.testing.expect(!rl.tryAcquire());
    virtual_time.advanceMs(30_000);
    try std.testing.expect(rl.tryAcquire());
    try std.testing.expect(!rl.tryAcquire());
    // An idle hour refills to the burst size and no further.
    virtual_time.advanceMs(3_600_000);
    try std.testing.expectEqual(@as(f64, 2), f.engine.getRateLimitStatus().tokens);
}

test "rate limiter: 0 disables it" {
    var f: Fixture = undefined;
    f.init(.{ .max_requests_per_minute = 0 });
    defer f.deinit();
    for (0..1000) |_| try f.engine.rate_limiter.acquire();
    try std.testing.expectEqual(@as(usize, 0), virtual_time.sleeps().len);
}

test "rate limiter and breaker: concurrent use loses no token and admits one probe" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var engine: RetryEngine = .init(gpa, .{ .max_requests_per_minute = 200_000, .circuit_failure_threshold = 1, .circuit_recovery_timeout_ms = 0 }, io);
    engine.rate_limiter.refill_rate = 0;
    const cb = &engine.circuit_breaker.?;
    _ = cb.admit();
    cb.onFailure();
    const Shared = struct {
        engine: *RetryEngine,
        taken: std.atomic.Value(u32) = .init(0),
        probes: std.atomic.Value(u32) = .init(0),
        ready: std.atomic.Value(u32) = .init(0),
        fn run(s: *@This()) void {
            // Start together, so that the calls really overlap.
            _ = s.ready.fetchAdd(1, .acq_rel);
            while (s.ready.load(.acquire) < 8) std.atomic.spinLoopHint();
            if (s.engine.circuit_breaker.?.admit()) _ = s.probes.fetchAdd(1, .monotonic);
            for (0..50_000) |_| if (s.engine.rate_limiter.tryAcquire()) {
                _ = s.taken.fetchAdd(1, .monotonic);
            };
        }
    };
    var shared: Shared = .{ .engine = &engine };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.run, .{&shared});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 200_000), shared.taken.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), shared.probes.load(.monotonic));
}
