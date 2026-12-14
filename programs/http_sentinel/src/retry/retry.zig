// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

const std = @import("std");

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

/// Pure Zig timestamp using Io.Timestamp (no libc)
const Instant = struct {
    ts: std.Io.Timestamp,
    io: std.Io,

    pub fn now(io: std.Io) Instant {
        return .{ .ts = std.Io.Timestamp.now(io, .awake), .io = io };
    }

    pub fn since(self: Instant, earlier: Instant) u64 {
        const diff = earlier.ts.durationTo(self.ts);
        const ns = diff.toNanoseconds();
        return if (ns > 0) @intCast(ns) else 0;
    }
};

/// Shared upper bound on the exponential-backoff exponent. 30 keeps
/// `1 << exp` well-defined on u64 (max shift is 63, but the
/// multiplication by `base_ms` would overflow first), and at base=1000ms
/// the worst-case sleep is ~17.9 minutes — long enough to absorb any
/// transient upstream outage without pinning a worker forever.
///
/// Anything beyond this is, in practice, an attacker (or a bug) trying
/// to wedge the executor: --retry on the CLI is parsed without an
/// explicit upper bound, and `max_retries` in a manifest is parsed from
/// untrusted stdin. The cap turns "u64 wraps to zero, loop hammers
/// upstream at line speed" into "we wait 17 minutes, then give up".
pub const MAX_BACKOFF_EXPONENT: u32 = 30;

/// Compute exponential backoff in milliseconds without overflow or UB.
///
/// Returns `min(base_ms * 2^attempt, max_ms)` with saturating semantics
/// at every step. Replaces the bare
///   `base_ms * (1 << @intCast(attempt))`
/// pattern that:
///   * panicked at attempt >= 64 (u6 shift overflow, since `1 << 64` is
///     undefined for u64) and
///   * silently wrapped at attempt >= 53-54 (the `base_ms *` multiplier
///     overflows u64 to zero, removing the backoff entirely so the
///     retry loop runs at line speed against the upstream).
///
/// Callers should pass `attempt` as the 0-indexed retry number
/// (attempt 0 → base_ms, attempt 1 → 2*base_ms, ...).
pub fn safeBackoffMs(base_ms: u64, attempt: u32, max_ms: u64) u64 {
    if (base_ms == 0 or max_ms == 0) return 0;

    // Clamp the exponent so the shift is well-defined AND the multiply
    // below can't wrap. If the caller asked for a huge attempt count we
    // still get bounded sleep (max_ms), never zero or UB.
    const exponent = @min(attempt, MAX_BACKOFF_EXPONENT);

    // Saturating shift: 1 << exponent for exponent in [0, 30].
    const shifted: u64 = @as(u64, 1) << @intCast(exponent);

    // Saturating multiply — std.math.mul returns error on overflow, we
    // map that to max_ms so backoff is monotonically non-decreasing.
    const product = std.math.mul(u64, base_ms, shifted) catch return max_ms;
    return @min(product, max_ms);
}

/// Enterprise-grade retry engine with exponential backoff and jitter
/// Implements production-level resilience patterns for high-frequency trading

pub const RetryConfig = struct {
    max_attempts: u32 = 5,
    base_delay_ms: u64 = 100,
    max_delay_ms: u64 = 30000,
    backoff_multiplier: f64 = 2.0,
    jitter_factor: f64 = 0.1,
    enable_circuit_breaker: bool = true,
    circuit_failure_threshold: u32 = 10,
    circuit_recovery_timeout_ms: u64 = 60000,
    /// Token-bucket rate limit across `execute` calls; 0 disables it.
    max_requests_per_minute: u32 = 200,
};

pub const CircuitState = enum {
    closed,    // Normal operation
    open,      // Circuit is open, failing fast
    half_open, // Testing if service recovered
};

pub const CircuitBreaker = struct {
    state: CircuitState = .closed,
    failure_count: u32 = 0,
    success_count: u32 = 0,
    last_failure_time: ?Instant = null,
    config: RetryConfig,
    mutex: Mutex = .{},
    io: std.Io,

    pub fn init(config: RetryConfig, io: std.Io) CircuitBreaker {
        return CircuitBreaker{
            .config = config,
            .io = io,
        };
    }

    pub fn canExecute(self: *CircuitBreaker) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.canExecuteLocked();
    }

    /// Same as `canExecute` but assumes `self.mutex` is already held by
    /// the caller. Required because the project's Mutex (a hand-rolled
    /// spin-yield primitive — see top of file) is NOT recursive: a
    /// second `lock()` from the same thread spin-yields forever and
    /// burns a CPU, never deadlocking but never progressing either.
    /// Callers in observability paths (`getCircuitBreakerStatus`) need
    /// to read both the structured state AND the derived `can_execute`
    /// while holding the lock for a single coherent snapshot.
    fn canExecuteLocked(self: *CircuitBreaker) bool {
        switch (self.state) {
            .closed => return true,
            .open => {
                if (self.last_failure_time) |last_failure| {
                    const now_inst = Instant.now(self.io);
                    const elapsed_ns = now_inst.since(last_failure);
                    const elapsed_ms = elapsed_ns / std.time.ns_per_ms;
                    if (elapsed_ms > self.config.circuit_recovery_timeout_ms) {
                        self.state = .half_open;
                        return true;
                    }
                }
                return false;
            },
            .half_open => return true,
        }
    }

    pub fn onSuccess(self: *CircuitBreaker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.failure_count = 0;
        if (self.state == .half_open) {
            self.success_count += 1;
            if (self.success_count >= 3) {
                self.state = .closed;
                self.success_count = 0;
            }
        }
    }

    pub fn onFailure(self: *CircuitBreaker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.failure_count += 1;
        self.last_failure_time = Instant.now(self.io);

        if (self.failure_count >= self.config.circuit_failure_threshold) {
            self.state = .open;
            self.success_count = 0;
        }
    }
};

pub const RetryEngine = struct {
    allocator: std.mem.Allocator,
    config: RetryConfig,
    circuit_breaker: ?CircuitBreaker,
    rate_limiter: RateLimiter,
    io: std.Io,

    const RateLimiter = struct {
        tokens: f64,
        max_tokens: f64,
        refill_rate: f64, // tokens per second
        last_refill: Instant,
        mutex: Mutex = .{},

        pub fn init(max_requests_per_minute: u32, io: std.Io) RateLimiter {
            const max_tokens = @as(f64, @floatFromInt(max_requests_per_minute));
            return RateLimiter{
                .tokens = max_tokens,
                .max_tokens = max_tokens,
                .refill_rate = max_tokens / 60.0, // per second
                .last_refill = Instant.now(io),
            };
        }

        pub fn tryAcquire(self: *RateLimiter, tokens_needed: f64) bool {
            if (self.max_tokens == 0) return true;
            self.mutex.lock();
            defer self.mutex.unlock();

            self.refillTokens();

            if (self.tokens >= tokens_needed) {
                self.tokens -= tokens_needed;
                return true;
            }
            return false;
        }

        pub fn getWaitTimeMs(self: *RateLimiter, tokens_needed: f64) u64 {
            if (self.max_tokens == 0) return 0;
            self.mutex.lock();
            defer self.mutex.unlock();

            self.refillTokens();

            if (self.tokens >= tokens_needed) {
                return 0;
            }

            const tokens_deficit = tokens_needed - self.tokens;
            const wait_ms = tokens_deficit / self.refill_rate * 1000.0;
            // A deficit larger than the bucket can never be met; report the
            // largest wait instead of converting an out-of-range float.
            const max_wait_ms: f64 = @floatFromInt(std.math.maxInt(u32));
            return @intFromFloat(@min(@max(wait_ms, 0.0), max_wait_ms));
        }

        fn refillTokens(self: *RateLimiter) void {
            const now_inst = Instant.now(self.last_refill.io);
            const elapsed_ns = now_inst.since(self.last_refill);
            const elapsed_seconds = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_s);

            const tokens_to_add = elapsed_seconds * self.refill_rate;
            self.tokens = @min(self.max_tokens, self.tokens + tokens_to_add);
            self.last_refill = now_inst;
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: RetryConfig, io: std.Io) RetryEngine {
        return RetryEngine{
            .allocator = allocator,
            .config = config,
            .circuit_breaker = if (config.enable_circuit_breaker) CircuitBreaker.init(config, io) else null,
            .rate_limiter = RateLimiter.init(config.max_requests_per_minute, io),
            .io = io,
        };
    }

    /// Execute function with retry logic and rate limiting
    /// @param is_retryable_fn: Optional predicate to determine if an error is retryable
    pub fn execute(
        self: *RetryEngine,
        comptime ReturnType: type,
        context: anytype,
        func: fn (@TypeOf(context)) anyerror!ReturnType,
        is_retryable_fn: ?fn (err: anyerror) bool,
    ) !ReturnType {
        // Check circuit breaker
        if (self.circuit_breaker) |*cb| {
            if (!cb.canExecute()) {
                return error.CircuitBreakerOpen;
            }
        }

        var attempt: u32 = 0;
        var last_error: anyerror = undefined;

        while (attempt < self.config.max_attempts) {
            // Rate limiting
            if (!self.rate_limiter.tryAcquire(1.0)) {
                const wait_ms = self.rate_limiter.getWaitTimeMs(1.0);
                if (wait_ms > 0 and wait_ms < 5000) { // Don't wait more than 5 seconds
                    self.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(wait_ms)), .awake) catch {};
                }
            }

            // Attempt execution
            const result = func(context);

            if (result) |success| {
                // Success - update circuit breaker
                if (self.circuit_breaker) |*cb| {
                    cb.onSuccess();
                }
                return success;
            } else |err| {
                last_error = err;
                attempt += 1;

                // Check if error is retryable
                var should_retry = false;
                if (is_retryable_fn) |predicate| {
                    should_retry = predicate(err);
                } else {
                    // Default retry logic for common network errors
                    should_retry = isDefaultRetryable(err);
                }

                if (!should_retry) {
                    if (self.circuit_breaker) |*cb| {
                        cb.onFailure();
                    }
                    return err;
                }

                // Calculate backoff delay
                if (attempt < self.config.max_attempts) {
                    const delay_ms = self.calculateBackoffDelay(attempt);
                    self.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(delay_ms)), .awake) catch {};
                }
            }
        }

        // All attempts failed
        if (self.circuit_breaker) |*cb| {
            cb.onFailure();
        }

        return last_error;
    }

    fn isDefaultRetryable(err: anyerror) bool {
        // Default retry logic for common network/system errors
        return switch (err) {
            error.ConnectionRefused,
            error.ConnectionTimedOut,
            error.ConnectionResetByPeer,
            error.NetworkUnreachable,
            error.HostUnreachable,
            error.SystemResources,
            error.Unexpected => true,
            else => false,
        };
    }

    fn calculateBackoffDelay(self: *RetryEngine, attempt: u32) u64 {
        const base = @as(f64, @floatFromInt(self.config.base_delay_ms));
        const exp = @as(f64, @floatFromInt(attempt));
        var delay = base * std.math.pow(f64, self.config.backoff_multiplier, exp);

        // Guard against infinity/NaN from pow overflow
        if (!std.math.isFinite(delay) or delay < 0) {
            delay = @as(f64, @floatFromInt(self.config.max_delay_ms));
        }

        // Cap at max delay
        delay = @min(delay, @as(f64, @floatFromInt(self.config.max_delay_ms)));

        // Add jitter — clamp factor to [0, 1] to prevent negative delays
        const jitter_factor = std.math.clamp(self.config.jitter_factor, 0.0, 1.0);
        const jitter_range = delay * jitter_factor;
        var rand_bytes: [8]u8 = undefined;
        self.io.random(&rand_bytes);
        const rand_u64 = std.mem.readInt(u64, &rand_bytes, .little);
        const rand_frac = @as(f64, @floatFromInt(rand_u64)) / @as(f64, @floatFromInt(@as(u64, std.math.maxInt(u64))));
        const jitter = (rand_frac - 0.5) * jitter_range;
        delay += jitter;

        // Final clamp — ensure positive, prevent @intFromFloat UB on negative
        return @max(1, @as(u64, @intFromFloat(@max(1.0, delay))));
    }

    /// Get current rate limiter status
    pub fn getRateLimitStatus(self: *RetryEngine) struct { tokens: f64, max_tokens: f64, refill_rate: f64 } {
        self.rate_limiter.mutex.lock();
        defer self.rate_limiter.mutex.unlock();

        self.rate_limiter.refillTokens();

        return .{
            .tokens = self.rate_limiter.tokens,
            .max_tokens = self.rate_limiter.max_tokens,
            .refill_rate = self.rate_limiter.refill_rate,
        };
    }

    /// Get circuit breaker status
    pub fn getCircuitBreakerStatus(self: *RetryEngine) ?struct {
        state: CircuitState,
        failure_count: u32,
        success_count: u32,
        can_execute: bool
    } {
        if (self.circuit_breaker) |*cb| {
            cb.mutex.lock();
            defer cb.mutex.unlock();

            // Use the *Locked variant — the public canExecute() would
            // try to re-acquire `cb.mutex` and spin-yield forever (the
            // hand-rolled Mutex is non-recursive).
            return .{
                .state = cb.state,
                .failure_count = cb.failure_count,
                .success_count = cb.success_count,
                .can_execute = cb.canExecuteLocked(),
            };
        }
        return null;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "safeBackoffMs: small attempts produce expected geometric series" {
    try std.testing.expectEqual(@as(u64, 100), safeBackoffMs(100, 0, 60_000));
    try std.testing.expectEqual(@as(u64, 200), safeBackoffMs(100, 1, 60_000));
    try std.testing.expectEqual(@as(u64, 400), safeBackoffMs(100, 2, 60_000));
    try std.testing.expectEqual(@as(u64, 1600), safeBackoffMs(100, 4, 60_000));
}

test "safeBackoffMs: capped at max_ms" {
    // 1000 << 10 = 1_024_000, max_ms = 60_000 — caller's cap wins.
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(1000, 10, 60_000));
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(1000, 30, 60_000));
}

test "safeBackoffMs: hostile huge attempt doesn't overflow" {
    // The previous code panicked here in Debug and silently wrapped to 0
    // in ReleaseFast — letting the retry loop hammer upstream with no
    // backoff at all. safeBackoffMs must clamp instead.
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(1000, 64, 60_000));
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(1000, 100, 60_000));
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(1000, std.math.maxInt(u32), 60_000));
}

test "safeBackoffMs: large base_ms saturates without wrap" {
    // base=2^40, attempt=30 would overflow u64 if multiplied — must
    // saturate to max_ms, never wrap to a small value.
    const huge_base: u64 = 1 << 40;
    try std.testing.expectEqual(@as(u64, 60_000), safeBackoffMs(huge_base, 30, 60_000));
}

test "safeBackoffMs: zero base or zero max returns zero" {
    try std.testing.expectEqual(@as(u64, 0), safeBackoffMs(0, 5, 60_000));
    try std.testing.expectEqual(@as(u64, 0), safeBackoffMs(1000, 5, 0));
}

test "safeBackoffMs: monotonic non-decreasing across attempts" {
    var prev: u64 = 0;
    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        const v = safeBackoffMs(100, attempt, 60_000);
        try std.testing.expect(v >= prev);
        prev = v;
    }
}

test "RetryEngine.getCircuitBreakerStatus: does not livelock on lock re-acquire" {
    // Pre-fix, this call sequence drove the hand-rolled non-recursive
    // Mutex into a spin-yield livelock:
    //   getCircuitBreakerStatus  → cb.mutex.lock()
    //     → cb.canExecute()      → cb.mutex.lock()   ← deadlock
    // canExecuteLocked is now called instead. The test merely has to
    // *complete* — Stalling here would burn a test runner core.
    var io_threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer io_threaded.deinit();
    const io = io_threaded.io();

    var engine = RetryEngine.init(std.testing.allocator, .{}, io);

    const status = engine.getCircuitBreakerStatus().?;
    try std.testing.expectEqual(CircuitState.closed, status.state);
    try std.testing.expectEqual(@as(u32, 0), status.failure_count);
    try std.testing.expect(status.can_execute);
}

test "RetryEngine: rate limit comes from RetryConfig.max_requests_per_minute" {
    var io_threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer io_threaded.deinit();
    const io = io_threaded.io();

    const default_engine = RetryEngine.init(std.testing.allocator, .{}, io);
    try std.testing.expectEqual(@as(f64, 200), default_engine.rate_limiter.max_tokens);

    var engine = RetryEngine.init(std.testing.allocator, .{ .max_requests_per_minute = 2 }, io);
    try std.testing.expectEqual(@as(f64, 2), engine.rate_limiter.max_tokens);
    try std.testing.expect(engine.rate_limiter.tryAcquire(1.0));
    try std.testing.expect(engine.rate_limiter.tryAcquire(1.0));
    // A third request inside the same minute has to wait about 30 s (2 rpm).
    try std.testing.expect(!engine.rate_limiter.tryAcquire(1.0));
    const wait_ms = engine.rate_limiter.getWaitTimeMs(1.0);
    try std.testing.expect(wait_ms > 25_000 and wait_ms <= 30_000);
}

test "RetryEngine: max_requests_per_minute = 0 disables the limiter instead of dividing by zero" {
    var io_threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer io_threaded.deinit();

    var engine = RetryEngine.init(std.testing.allocator, .{ .max_requests_per_minute = 0 }, io_threaded.io());
    try std.testing.expect(engine.rate_limiter.tryAcquire(1.0));
    try std.testing.expectEqual(@as(u64, 0), engine.rate_limiter.getWaitTimeMs(1.0));
}
