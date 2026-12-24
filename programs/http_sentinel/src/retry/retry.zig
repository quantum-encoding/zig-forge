// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Retry policy for HTTP requests: what may be sent again (RFC 9110 §9.2.2),
//! when (Retry-After, else capped exponential backoff with jitter), and when
//! to stop asking (circuit breaker, rate limit).

const std = @import("std");
const http = std.http;
const http_client = @import("../http_client.zig");
const HttpClient = http_client.HttpClient;

pub const Outcome = http_client.Outcome;
pub const isIdempotentMethod = http_client.isIdempotentMethod;

/// Longest single sleep, whatever a configuration or a server asks for.
pub const max_sleep_ms: u64 = 24 * 60 * 60 * 1000;

// ---------------------------------------------------------------------------
// What may be retried
// ---------------------------------------------------------------------------

/// Whether the caller marked the request repeatable with an idempotency key
/// (draft-ietf-httpapi-idempotency-key-header; Go's net/http reads the same
/// two names this way).
pub fn hasIdempotencyKey(headers: []const http.Header) bool {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "idempotency-key")) return true;
        if (std.ascii.eqlIgnoreCase(h.name, "x-idempotency-key")) return true;
    }
    return false;
}

/// Failures of the network or the peer that a later attempt may not meet.
/// Everything else (a bad URL or header, a refused destination, an oversized
/// or corrupt body, out of memory, cancellation) would fail again or must
/// reach the caller.
pub fn isTransientError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.Timeout,
        error.ConnectTimeout,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.HostUnreachable,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.IncompleteBody,
        error.ReadFailed,
        error.WriteFailed,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => true,
        else => false,
    };
}

/// Whether to send the request again after `outcome`, with `err` the error it
/// ended in, if any. `idempotent` says that sending it twice does no more than
/// sending it once.
///
/// RFC 9110 §9.2.2: a request that is not idempotent is repeated only when it
/// is known not to have been applied, which means that nothing was sent or
/// that the server refused it unprocessed: 408 (§15.5.9), 425 (RFC 8470
/// §5.2), 429 (RFC 6585 §4), or 503 with a Retry-After (§15.6.4).
///
/// An upload the server refused before it had all of it is never repeated:
/// it would be refused again, at the full cost of sending it.
pub fn mayRetry(idempotent: bool, outcome: Outcome, err: ?anyerror) bool {
    if (outcome.body_cut) return false;
    if (err) |e| return isTransientError(e) and (idempotent or !outcome.sent);
    const status = outcome.status orelse return false;
    return switch (@intFromEnum(status)) {
        408, 425, 429 => true,
        503 => idempotent or outcome.retry_after_ms != null,
        // 529: not registered with IANA; used by several APIs for overload.
        500, 502, 504, 529 => idempotent,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// When
// ---------------------------------------------------------------------------

pub const RetryConfig = struct {
    /// Attempts in all, the first included. 0 behaves as 1.
    max_attempts: u32 = 5,
    base_delay_ms: u64 = 100,
    max_delay_ms: u64 = 30_000,
    backoff_multiplier: f64 = 2.0,
    /// Share of each delay that is random, 0 to 1. 0.5 is "equal jitter" and
    /// 1 "full jitter" in the AWS Architecture Blog's terms.
    jitter_factor: f64 = 0.5,
    /// Longest Retry-After to wait for. When the server asks for more, its
    /// response is returned: retrying sooner would ignore it.
    max_retry_after_ms: u64 = 60_000,
    enable_circuit_breaker: bool = true,
    /// Consecutive failed attempts that open the circuit.
    circuit_failure_threshold: u32 = 10,
    circuit_recovery_timeout_ms: u64 = 60_000,
    /// Consecutive successful probes that close it again.
    circuit_success_threshold: u32 = 3,
    /// Token bucket over all attempts: this many may go at once, refilled at
    /// this many per minute. 0 disables it.
    max_requests_per_minute: u32 = 200,
};

/// Delay before retry number `retry` (0 is the first): `min(max_delay_ms,
/// base_delay_ms * multiplier^retry)`, less a random share of up to
/// `jitter_factor`. `random` is in [0, 1). Never more than `max_delay_ms` or
/// `max_sleep_ms`; an overflowing or meaningless product is the cap, not 0.
pub fn backoffDelayMs(config: RetryConfig, retry: u32, random: f64) u64 {
    const cap: f64 = @floatFromInt(@min(config.max_delay_ms, max_sleep_ms));
    const base: f64 = @floatFromInt(config.base_delay_ms);
    if (base == 0) return 0;
    const raw = base * std.math.pow(f64, config.backoff_multiplier, @floatFromInt(retry));
    const delay = if (raw >= 0 and raw < cap) raw else cap;
    const jitter = if (std.math.isNan(config.jitter_factor)) 0 else std.math.clamp(config.jitter_factor, 0, 1);
    return @intFromFloat(delay - delay * jitter * random);
}

/// Not a secret, so without random bytes the middle will do. `Io.random` is
/// not used: it would leave the Io that TLS keys come from badly seeded.
pub fn randomFraction(io: std.Io) f64 {
    var bytes: [8]u8 = undefined;
    io.randomSecure(&bytes) catch |err| {
        // For the sleep that follows to see.
        if (err == error.Canceled) io.recancel();
        return 0.5;
    };
    const bits = std.mem.readInt(u64, &bytes, .little) >> 11;
    return @as(f64, @floatFromInt(bits)) / @as(f64, 1 << 53);
}

fn sleepMs(io: std.Io, ms: u64) std.Io.Cancelable!void {
    if (ms == 0) return;
    return io.sleep(.fromMilliseconds(@intCast(@min(ms, max_sleep_ms))), .awake);
}

fn millisecondsSince(io: std.Io, earlier: std.Io.Timestamp) u64 {
    return @intCast(@max(0, earlier.untilNow(io, .awake).toMilliseconds()));
}

// ---------------------------------------------------------------------------
// Circuit breaker
// ---------------------------------------------------------------------------

pub const CircuitState = enum {
    /// Requests pass.
    closed,
    /// Requests fail at once until the recovery timeout has passed.
    open,
    /// One probe at a time decides between closed and open.
    half_open,
};

/// Thread-safe. Every `admit` that returned true must be followed by exactly
/// one of `onSuccess`, `onFailure` or `onNeutral`.
pub const CircuitBreaker = struct {
    config: RetryConfig,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    state: CircuitState = .closed,
    /// Consecutive failures while closed.
    failure_count: u32 = 0,
    /// Consecutive successful probes while half open.
    success_count: u32 = 0,
    probe_in_flight: bool = false,
    opened_at: std.Io.Timestamp = undefined,

    pub fn init(config: RetryConfig, io: std.Io) CircuitBreaker {
        return .{ .config = config, .io = io };
    }

    /// Ask to send one request.
    pub fn admit(self: *CircuitBreaker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.wouldAdmitLocked()) return false;
        if (self.state == .open) {
            self.state = .half_open;
            self.success_count = 0;
        }
        if (self.state == .half_open) self.probe_in_flight = true;
        return true;
    }

    fn wouldAdmitLocked(self: *const CircuitBreaker) bool {
        return switch (self.state) {
            .closed => true,
            .open => millisecondsSince(self.io, self.opened_at) >= self.config.circuit_recovery_timeout_ms,
            .half_open => !self.probe_in_flight,
        };
    }

    pub fn onSuccess(self: *CircuitBreaker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (self.state) {
            .closed => self.failure_count = 0,
            // A request admitted before the circuit opened.
            .open => {},
            .half_open => {
                self.probe_in_flight = false;
                self.success_count += 1;
                if (self.success_count >= self.config.circuit_success_threshold) {
                    self.state = .closed;
                    self.failure_count = 0;
                }
            },
        }
    }

    pub fn onFailure(self: *CircuitBreaker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (self.state) {
            .closed => {
                self.failure_count += 1;
                if (self.failure_count >= self.config.circuit_failure_threshold) self.openLocked();
            },
            .open => {},
            .half_open => self.openLocked(),
        }
    }

    /// The request ended in a way that says nothing about the service, such
    /// as cancellation or an error in the request itself.
    pub fn onNeutral(self: *CircuitBreaker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.probe_in_flight = false;
    }

    fn openLocked(self: *CircuitBreaker) void {
        self.state = .open;
        self.probe_in_flight = false;
        self.opened_at = std.Io.Timestamp.now(self.io, .awake);
    }

    pub const Status = struct { state: CircuitState, failure_count: u32, success_count: u32, can_execute: bool };

    /// A snapshot. Reading it changes nothing.
    pub fn status(self: *CircuitBreaker) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .state = self.state,
            .failure_count = self.failure_count,
            .success_count = self.success_count,
            .can_execute = self.wouldAdmitLocked(),
        };
    }
};

// ---------------------------------------------------------------------------
// Rate limiter
// ---------------------------------------------------------------------------

/// Thread-safe token bucket. A caller that has to wait takes its token first,
/// so waiters are spaced out instead of waking together.
pub const RateLimiter = struct {
    /// Below zero: tokens already promised to waiters.
    tokens: f64,
    max_tokens: f64,
    /// Tokens per second.
    refill_rate: f64,
    last_refill: std.Io.Timestamp,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    pub fn init(max_requests_per_minute: u32, io: std.Io) RateLimiter {
        const max: f64 = @floatFromInt(max_requests_per_minute);
        return .{
            .tokens = max,
            .max_tokens = max,
            .refill_rate = max / 60.0,
            .last_refill = std.Io.Timestamp.now(io, .awake),
            .io = io,
        };
    }

    /// Take a token now, or return false.
    pub fn tryAcquire(self: *RateLimiter) bool {
        if (self.max_tokens == 0) return true;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.refillLocked();
        if (self.tokens < 1) return false;
        self.tokens -= 1;
        return true;
    }

    /// Take a token, sleeping until it is due. Cancellation gives it back.
    pub fn acquire(self: *RateLimiter) std.Io.Cancelable!void {
        if (self.max_tokens == 0) return;
        const wait_ms = self.reserve();
        sleepMs(self.io, wait_ms) catch |err| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.tokens += 1;
            return err;
        };
    }

    /// Take a token and return how long until it is due.
    fn reserve(self: *RateLimiter) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.refillLocked();
        self.tokens -= 1;
        if (self.tokens >= 0) return 0;
        const wait_ms = @ceil(-self.tokens / self.refill_rate * 1000.0);
        return @intFromFloat(@min(wait_ms, @as(f64, max_sleep_ms)));
    }

    fn refillLocked(self: *RateLimiter) void {
        const now = std.Io.Timestamp.now(self.io, .awake);
        const elapsed_ns: f64 = @floatFromInt(@max(0, self.last_refill.durationTo(now).toNanoseconds()));
        self.tokens = @min(self.max_tokens, self.tokens + elapsed_ns / std.time.ns_per_s * self.refill_rate);
        self.last_refill = now;
    }
};

// ---------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------

/// Runs operations under one retry policy, circuit breaker and rate limit.
/// Thread-safe: share one engine between the workers that talk to a service.
/// Must not be moved while in use.
pub const RetryEngine = struct {
    allocator: std.mem.Allocator,
    config: RetryConfig,
    circuit_breaker: ?CircuitBreaker,
    rate_limiter: RateLimiter,
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, config: RetryConfig, io: std.Io) RetryEngine {
        return .{
            .allocator = allocator,
            .config = config,
            .circuit_breaker = if (config.enable_circuit_breaker) .init(config, io) else null,
            .rate_limiter = .init(config.max_requests_per_minute, io),
            .io = io,
        };
    }

    /// Run `func` until it succeeds, fails for good, or attempts run out.
    /// Only for operations that are safe to repeat: this cannot know what
    /// `func` did before it failed. Use `request` for HTTP.
    /// `is_retryable` defaults to `isTransientError`.
    pub fn execute(
        self: *RetryEngine,
        comptime ReturnType: type,
        context: anytype,
        func: fn (@TypeOf(context)) anyerror!ReturnType,
        is_retryable: ?fn (err: anyerror) bool,
    ) anyerror!ReturnType {
        var attempt: u32 = 0;
        while (true) {
            try self.begin();
            attempt += 1;
            if (func(context)) |value| {
                self.report(.success);
                return value;
            } else |err| {
                const retryable = err != error.Canceled and
                    if (is_retryable) |predicate| predicate(err) else isTransientError(err);
                self.report(if (retryable) .failure else .neutral);
                if (!retryable or !self.goesOn(attempt)) return err;
                try sleepMs(self.io, self.backoff(attempt - 1));
            }
        }
    }

    pub const RequestPolicy = struct {
        /// Whether sending the request twice does no more than sending it
        /// once. Null decides by the method and by an idempotency key header.
        idempotent: ?bool = null,
        /// Replaces `RetryConfig.max_attempts`.
        max_attempts: ?u32 = null,
        /// Receives the number of attempts made, also on error.
        attempts: ?*u32 = null,
        options: HttpClient.RequestOptions = .{},
    };

    /// Send a request, retrying as `mayRetry` allows. When attempts run out,
    /// or the server asks for a longer wait than `max_retry_after_ms`, the
    /// last response or error is returned as it came.
    pub fn request(
        self: *RetryEngine,
        client: *HttpClient,
        method: http.Method,
        url: []const u8,
        headers: []const http.Header,
        body: ?[]const u8,
        policy: RequestPolicy,
    ) !HttpClient.Response {
        const idempotent = policy.idempotent orelse (isIdempotentMethod(method) or hasIdempotencyKey(headers));
        const max_attempts = policy.max_attempts orelse self.config.max_attempts;
        var attempt: u32 = 0;
        defer if (policy.attempts) |out| {
            out.* = attempt;
        };
        while (true) {
            try self.begin();
            attempt += 1;
            // An idle connection the server has just closed would leave the
            // fate of the request unknown, and it could not be repeated.
            if (!idempotent) client.closeIdleConnections();
            const result = client.request(method, url, headers, body, policy.options);
            const err: ?anyerror = if (result) |_| null else |e| e;
            const outcome = client.last_outcome;
            self.report(verdict(outcome, err));

            const wait_ms = self.delayFor(attempt - 1, outcome);
            const again = mayRetry(idempotent, outcome, err) and attempt < max_attempts and
                wait_ms != null and self.circuitAllows();
            if (!again) return result;
            if (result) |r| {
                var response = r;
                response.deinit();
            } else |_| {}
            try sleepMs(self.io, wait_ms.?);
        }
    }

    const Verdict = enum { success, failure, neutral };

    /// What an attempt says about the health of the service. A response below
    /// 500 shows that it is up, whatever it thinks of the request.
    fn verdict(outcome: Outcome, err: ?anyerror) Verdict {
        if (err) |e| return if (isTransientError(e)) .failure else .neutral;
        const status = outcome.status orelse return .neutral;
        return if (@intFromEnum(status) >= 500) .failure else .success;
    }

    /// Wait for permission to make one attempt.
    fn begin(self: *RetryEngine) error{ CircuitBreakerOpen, Canceled }!void {
        if (self.circuit_breaker) |*cb| if (!cb.admit()) return error.CircuitBreakerOpen;
        self.rate_limiter.acquire() catch |err| {
            self.report(.neutral);
            return err;
        };
    }

    fn report(self: *RetryEngine, v: Verdict) void {
        const cb = if (self.circuit_breaker) |*c| c else return;
        switch (v) {
            .success => cb.onSuccess(),
            .failure => cb.onFailure(),
            .neutral => cb.onNeutral(),
        }
    }

    fn circuitAllows(self: *RetryEngine) bool {
        return if (self.circuit_breaker) |*cb| cb.status().can_execute else true;
    }

    fn goesOn(self: *RetryEngine, attempts_made: u32) bool {
        return attempts_made < self.config.max_attempts and self.circuitAllows();
    }

    fn backoff(self: *RetryEngine, retry: u32) u64 {
        return backoffDelayMs(self.config, retry, randomFraction(self.io));
    }

    /// Delay before the next attempt, or null when the server asks for more
    /// than the policy waits. The backoff is added to a Retry-After so that
    /// clients told the same moment do not all come back at it.
    pub fn delayFor(self: *RetryEngine, retry: u32, outcome: Outcome) ?u64 {
        const own = self.backoff(retry);
        const asked = outcome.retry_after_ms orelse return own;
        if (asked > @min(self.config.max_retry_after_ms, max_sleep_ms)) return null;
        return asked + own;
    }

    pub fn getRateLimitStatus(self: *RetryEngine) struct { tokens: f64, max_tokens: f64, refill_rate: f64 } {
        const rl = &self.rate_limiter;
        rl.mutex.lockUncancelable(self.io);
        defer rl.mutex.unlock(self.io);
        rl.refillLocked();
        return .{ .tokens = rl.tokens, .max_tokens = rl.max_tokens, .refill_rate = rl.refill_rate };
    }

    pub fn getCircuitBreakerStatus(self: *RetryEngine) ?CircuitBreaker.Status {
        return if (self.circuit_breaker) |*cb| cb.status() else null;
    }
};
