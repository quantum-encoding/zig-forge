// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Batch executor - Concurrent request processing with thread pool

const std = @import("std");
const types = @import("types.zig");
const cli = @import("../cli.zig");
const ai_common = @import("../ai/common.zig");
const anthropic = @import("../ai/anthropic.zig");
const deepseek = @import("../ai/deepseek.zig");
const gemini = @import("../ai/gemini.zig");
const grok = @import("../ai/grok.zig");
const vertex = @import("../ai/vertex.zig");
const retry_mod = @import("../retry/retry.zig");

/// Worst-case backoff between retries. With base=1000 ms this is ~10
/// doublings before the cap kicks in (1, 2, 4, 8, 16, 32, 64s). Beyond
/// that we keep waiting `MAX_BACKOFF_MS_BATCH` but the loop terminates
/// at `retry_count + 1` attempts anyway.
const MAX_BACKOFF_MS_BATCH: u64 = 60_000;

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

/// Thread-safe batch executor using worker threads
pub const BatchExecutor = struct {
    allocator: std.mem.Allocator,
    requests: []types.BatchRequest,
    results: std.ArrayListUnmanaged(types.BatchResult),
    results_mutex: Mutex,
    work_queue_mutex: Mutex,
    work_queue_index: usize,
    completed: std.atomic.Value(u32),
    failed: std.atomic.Value(u32),
    config: types.BatchConfig,
    environ_map: *const std.process.Environ.Map,

    pub fn init(
        allocator: std.mem.Allocator,
        requests: []types.BatchRequest,
        config: types.BatchConfig,
        environ_map: *const std.process.Environ.Map,
    ) !BatchExecutor {
        return .{
            .allocator = allocator,
            .requests = requests,
            .results = std.ArrayListUnmanaged(types.BatchResult).empty,
            .results_mutex = .{},
            .work_queue_mutex = .{},
            .work_queue_index = 0,
            .completed = std.atomic.Value(u32).init(0),
            .failed = std.atomic.Value(u32).init(0),
            .config = config,
            .environ_map = environ_map,
        };
    }

    pub fn deinit(self: *BatchExecutor) void {
        for (self.results.items) |*result| {
            result.deinit();
        }
        self.results.deinit(self.allocator);
    }

    /// Get next work item from queue (thread-safe)
    fn getNextWorkItem(self: *BatchExecutor) ?*types.BatchRequest {
        self.work_queue_mutex.lock();
        defer self.work_queue_mutex.unlock();

        if (self.work_queue_index >= self.requests.len) {
            return null;
        }

        const item = &self.requests[self.work_queue_index];
        self.work_queue_index += 1;
        return item;
    }

    /// Worker thread entry point
    fn workerThread(self: *BatchExecutor) void {
        while (self.getNextWorkItem()) |request| {
            self.executeRequest(request);
        }
    }

    /// Execute all requests using thread pool
    pub fn execute(self: *BatchExecutor) !void {
        if (self.config.concurrency == 0 or self.config.concurrency > types.MAX_CONCURRENCY)
            return error.InvalidConcurrency;
        if (self.config.retry_count > types.MAX_RETRY_COUNT) return error.InvalidRetryCount;
        if (self.requests.len == 0) return;

        // Create a thread-local Io for timing in the main execute thread
        var io_threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer io_threaded.deinit();
        var timer = Timer.start(io_threaded.io());

        // Determine concurrency level (cap at request count and concurrency limit)
        const thread_count = @min(self.requests.len, self.config.concurrency);

        if (self.config.show_progress) {
            std.debug.print("\n Starting batch processing...\n", .{});
            std.debug.print("   Requests: {}\n", .{self.requests.len});
            std.debug.print("   Concurrency: {}\n", .{thread_count});
            std.debug.print("   Retry count: {}\n\n", .{self.config.retry_count});
        }

        // Create worker threads
        var threads: std.ArrayListUnmanaged(std.Thread) = .empty;
        defer threads.deinit(self.allocator);

        var i: usize = 0;
        while (i < thread_count) : (i += 1) {
            const thread = std.Thread.spawn(.{}, workerThread, .{self}) catch |err| {
                std.debug.print("Failed to spawn thread {}: {}\n", .{ i, err });
                continue;
            };
            threads.append(self.allocator, thread) catch |err| {
                std.debug.print("Failed to track thread {}: {}\n", .{ i, err });
                continue;
            };
        }

        // Wait for all threads to complete
        for (threads.items) |thread| {
            thread.join();
        }

        const elapsed_ns = timer.read();
        const duration_s = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_s);

        if (self.config.show_progress) {
            std.debug.print("\n[INFO] Processed {}/{} requests (success: {} failed: {})...Done!\n\n", .{
                self.requests.len,
                self.requests.len,
                self.completed.load(.acquire),
                self.failed.load(.acquire),
            });
            std.debug.print("Batch complete!\n", .{});
            std.debug.print("   Total time: {d:.2}s\n", .{duration_s});
            std.debug.print("   Success: {}\n", .{self.completed.load(.acquire)});
            std.debug.print("   Failed: {}\n\n", .{self.failed.load(.acquire)});
        }
    }

    /// Execute a single request (called by worker thread)
    fn executeRequest(self: *BatchExecutor, request: *const types.BatchRequest) void {
        // Create thread-local Io for timing and sleep
        var io_threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer io_threaded.deinit();
        const io = io_threaded.io();
        var timer = Timer.start(io);

        var result = types.BatchResult{
            .id = request.id,
            .provider = request.provider,
            .prompt = undefined,
            .response = null,
            .input_tokens = 0,
            .output_tokens = 0,
            .cost = 0.0,
            .execution_time_ms = 0,
            .error_message = null,
            .allocator = self.allocator,
        };

        // Duplicate prompt for result. The previous code attempted a
        // shorter fallback dupe under OOM and `catch unreachable`'d if
        // even that failed — under genuine OOM the second allocation
        // is just as likely to fail, so the worker now bails out cleanly
        // without storing a half-initialized result.
        result.prompt = self.allocator.dupe(u8, request.prompt) catch {
            _ = self.failed.fetchAdd(1, .release);
            return;
        };

        // Execute with retries
        var attempts: u32 = 0;
        const max_attempts = self.config.retry_count + 1;

        while (attempts < max_attempts) : (attempts += 1) {
            if (attempts > 0) {
                // Exponential backoff via retry.safeBackoffMs — saturates
                // instead of panicking on u6-shift overflow or wrapping
                // u64 to zero. `attempts - 1` cannot underflow here
                // because we're inside `if (attempts > 0)`.
                const delay_ms = retry_mod.safeBackoffMs(1000, attempts - 1, MAX_BACKOFF_MS_BATCH);
                io.sleep(std.Io.Duration.fromMilliseconds(@intCast(delay_ms)), .awake) catch {};
            }

            // Execute the request
            const execute_result = self.executeWithProvider(request);

            if (execute_result) |ai_response| {
                var response = ai_response;
                defer response.deinit();

                // Success - populate result
                result.response = self.allocator.dupe(u8, response.message.content) catch |err| {
                    result.error_message = std.fmt.allocPrint(
                        self.allocator,
                        "Failed to copy response: {any}",
                        .{err},
                    ) catch null;
                    break;
                };
                result.input_tokens = response.usage.input_tokens;
                result.output_tokens = response.usage.output_tokens;
                result.cost = request.provider.calculateCost(
                    response.metadata.model,
                    response.usage.input_tokens,
                    response.usage.output_tokens,
                );

                const elapsed_ns = timer.read();
                result.execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms);

                self.storeResult(result);
                _ = self.completed.fetchAdd(1, .release);
                return;
            } else |err| {
                // Determine if we should retry
                const should_retry = switch (err) {
                    ai_common.AIError.RateLimitExceeded,
                    ai_common.AIError.ApiRequestFailed,
                    => true,
                    else => false,
                };

                if (!should_retry or attempts == max_attempts - 1) {
                    // Final failure - store error
                    result.error_message = std.fmt.allocPrint(
                        self.allocator,
                        "{any}",
                        .{err},
                    ) catch null;

                    const elapsed_ns = timer.read();
                    result.execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms);

                    self.storeResult(result);
                    _ = self.failed.fetchAdd(1, .release);
                    return;
                }

                // Continue to retry
            }
        }
    }

    /// Get environment variable from environ map (pure Zig — no libc)
    fn getEnvVar(self: *BatchExecutor, key: []const u8) ?[]const u8 {
        return self.environ_map.get(key);
    }

    /// Execute request with appropriate provider
    fn executeWithProvider(
        self: *BatchExecutor,
        request: *const types.BatchRequest,
    ) !ai_common.AIResponse {

        // Build request config
        const req_config = ai_common.RequestConfig{
            .model = request.provider.getDefaultModel(),
            .temperature = request.temperature,
            .max_tokens = request.max_tokens,
            .system_prompt = request.system_prompt,
            .max_turns = 1, // Single turn for batch processing
        };

        // Execute based on provider
        return switch (request.provider) {
            .claude => blk: {
                const api_key = self.getEnvVar("ANTHROPIC_API_KEY") orelse
                    return ai_common.AIError.AuthenticationFailed;

                var client = try anthropic.AnthropicClient.init(
                    self.allocator,
                    .{ .api_key = api_key },
                );
                defer client.deinit();

                break :blk try client.sendMessage(request.prompt, req_config);
            },
            .deepseek => blk: {
                const api_key = self.getEnvVar("DEEPSEEK_API_KEY") orelse
                    return ai_common.AIError.AuthenticationFailed;

                var client = try deepseek.DeepSeekClient.init(
                    self.allocator,
                    api_key,
                );
                defer client.deinit();

                break :blk try client.sendMessage(request.prompt, req_config);
            },
            .gemini => blk: {
                const api_key = self.getEnvVar("GEMINI_API_KEY") orelse self.getEnvVar("GOOGLE_GENAI_API_KEY") orelse
                    return ai_common.AIError.AuthenticationFailed;

                var client = try gemini.GeminiClient.init(
                    self.allocator,
                    api_key,
                );
                defer client.deinit();

                break :blk try client.sendMessage(request.prompt, req_config);
            },
            .grok => blk: {
                const api_key = self.getEnvVar("XAI_API_KEY") orelse
                    return ai_common.AIError.AuthenticationFailed;

                var client = try grok.GrokClient.init(
                    self.allocator,
                    api_key,
                );
                defer client.deinit();

                break :blk try client.sendMessage(request.prompt, req_config);
            },
            .vertex => blk: {
                const project_id = self.getEnvVar("VERTEX_PROJECT_ID") orelse
                    return ai_common.AIError.AuthenticationFailed;

                var client = try vertex.VertexClient.init(
                    self.allocator,
                    .{ .project_id = project_id },
                );
                defer client.deinit();

                break :blk try client.sendMessage(request.prompt, req_config);
            },
        };
    }

    /// Thread-safe result storage
    fn storeResult(self: *BatchExecutor, result: types.BatchResult) void {
        self.results_mutex.lock();
        defer self.results_mutex.unlock();

        self.results.append(self.allocator, result) catch |err| {
            std.debug.print("Warning: Failed to store result {}: {}\n", .{ result.id, err });
        };
    }

    /// Get results sorted by ID
    pub fn getResults(self: *BatchExecutor) ![]types.BatchResult {
        self.results_mutex.lock();
        defer self.results_mutex.unlock();

        // Sort by ID
        std.mem.sort(types.BatchResult, self.results.items, {}, struct {
            pub fn lessThan(_: void, a: types.BatchResult, b: types.BatchResult) bool {
                return a.id < b.id;
            }
        }.lessThan);

        return self.results.items;
    }
};

test "BatchExecutor.execute: concurrency and retry_count bounds refused before any request" {
    const allocator = std.testing.allocator;
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    var none = [_]types.BatchRequest{};

    const Case = struct { concurrency: u32, retry_count: u32, err: anyerror };
    const cases = [_]Case{
        .{ .concurrency = 0, .retry_count = 2, .err = error.InvalidConcurrency },
        .{ .concurrency = types.MAX_CONCURRENCY + 1, .retry_count = 2, .err = error.InvalidConcurrency },
        .{ .concurrency = 1, .retry_count = types.MAX_RETRY_COUNT + 1, .err = error.InvalidRetryCount },
        .{ .concurrency = 1, .retry_count = std.math.maxInt(u32), .err = error.InvalidRetryCount },
    };
    for (cases) |c| {
        var executor = try BatchExecutor.init(allocator, &none, .{
            .input_file = "in.csv",
            .output_file = "out.csv",
            .concurrency = c.concurrency,
            .retry_count = c.retry_count,
            .show_progress = false,
        }, &env_map);
        defer executor.deinit();
        try std.testing.expectError(c.err, executor.execute());
    }

    var ok = try BatchExecutor.init(allocator, &none, .{
        .input_file = "in.csv",
        .output_file = "out.csv",
        .concurrency = types.MAX_CONCURRENCY,
        .retry_count = types.MAX_RETRY_COUNT,
        .show_progress = false,
    }, &env_map);
    defer ok.deinit();
    try ok.execute();
}
