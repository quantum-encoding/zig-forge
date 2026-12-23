// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Runs the requests of a batch CSV against their providers on a fixed set of
//! workers.

const std = @import("std");
const types = @import("types.zig");
const ai_common = @import("../ai/common.zig");
const claude = @import("../ai/claude.zig");
const deepseek = @import("../ai/deepseek.zig");
const gemini = @import("../ai/gemini.zig");
const grok = @import("../ai/grok.zig");
const vertex = @import("../ai/vertex.zig");
const retry = @import("../retry/retry.zig");
const runtime = @import("../runtime.zig");
const HttpClient = @import("../http_client.zig").HttpClient;

pub const BatchExecutor = struct {
    allocator: std.mem.Allocator,
    requests: []types.BatchRequest,
    /// One entry per finished request, in the order they finished.
    results: std.ArrayListUnmanaged(types.BatchResult) = .empty,
    results_mutex: std.Io.Mutex = .init,
    next: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    failed: std.atomic.Value(u32) = .init(0),
    config: types.BatchConfig,
    environ_map: *const std.process.Environ.Map,
    io: std.Io,
    owns_runtime: bool,

    /// An executor on the process-wide runtime.
    pub fn init(
        allocator: std.mem.Allocator,
        requests: []types.BatchRequest,
        config: types.BatchConfig,
        environ_map: *const std.process.Environ.Map,
    ) !BatchExecutor {
        var self = initWithIo(allocator, runtime.acquire(), requests, config, environ_map);
        self.owns_runtime = true;
        return self;
    }

    /// An executor whose workers and timing use the caller's Io, which must
    /// outlive it. Provider clients still use the process-wide runtime.
    pub fn initWithIo(
        allocator: std.mem.Allocator,
        io: std.Io,
        requests: []types.BatchRequest,
        config: types.BatchConfig,
        environ_map: *const std.process.Environ.Map,
    ) BatchExecutor {
        return .{
            .allocator = allocator,
            .requests = requests,
            .config = config,
            .environ_map = environ_map,
            .io = io,
            .owns_runtime = false,
        };
    }

    pub fn deinit(self: *BatchExecutor) void {
        for (self.results.items) |*result| result.deinit();
        self.results.deinit(self.allocator);
        if (self.owns_runtime) runtime.release();
    }

    /// Run every request once. Each ends as one result, successful or not.
    /// If the calling task is canceled, the requests in flight end with an
    /// error result, no more are started, and `error.Canceled` is returned.
    pub fn execute(self: *BatchExecutor) !void {
        if (self.config.concurrency == 0 or self.config.concurrency > types.MAX_CONCURRENCY)
            return error.InvalidConcurrency;
        if (self.config.retry_count > types.MAX_RETRY_COUNT) return error.InvalidRetryCount;
        if (self.requests.len == 0) return;
        // Reserved up front: a finished, paid-for result is never dropped.
        try self.results.ensureTotalCapacity(self.allocator, self.requests.len);

        const start = std.Io.Timestamp.now(self.io, .awake);
        const workers = @min(self.requests.len, self.config.concurrency);
        if (self.config.show_progress) {
            std.debug.print("\n Starting batch processing...\n", .{});
            std.debug.print("   Requests: {}\n", .{self.requests.len});
            std.debug.print("   Concurrency: {}\n", .{workers});
            std.debug.print("   Retry count: {}\n\n", .{self.config.retry_count});
        }

        var engine: retry.RetryEngine = .init(self.allocator, .{
            .base_delay_ms = 1_000,
            .max_delay_ms = 60_000,
            .max_retry_after_ms = self.config.max_retry_after_ms,
            // A batch can mix providers; one failing must not stop the rest.
            .enable_circuit_breaker = false,
            .max_requests_per_minute = 0,
        }, self.io);

        var group: std.Io.Group = .init;
        for (0..workers) |started| {
            group.concurrent(self.io, runWorker, .{ self, &engine }) catch |err| {
                // Fewer workers still finish the batch.
                if (started == 0) return err;
                break;
            };
        }
        try group.await(self.io);

        if (self.config.show_progress) {
            const seconds = @as(f64, @floatFromInt(start.untilNow(self.io, .awake).toMilliseconds())) / 1000.0;
            std.debug.print("Batch complete\n", .{});
            std.debug.print("   Total time: {d:.2}s\n", .{seconds});
            std.debug.print("   Success: {}\n", .{self.completed.load(.acquire)});
            std.debug.print("   Failed: {}\n\n", .{self.failed.load(.acquire)});
        }
    }

    fn runWorker(self: *BatchExecutor, engine: *retry.RetryEngine) std.Io.Cancelable!void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.requests.len) return;
            try self.executeRequest(engine, &self.requests[i]);
        }
    }

    fn executeRequest(self: *BatchExecutor, engine: *retry.RetryEngine, request: *const types.BatchRequest) std.Io.Cancelable!void {
        const start = std.Io.Timestamp.now(self.io, .awake);
        // Why the last attempt failed, in the provider's words.
        var detail: ?[]u8 = null;
        defer if (detail) |d| self.allocator.free(d);
        const outcome = self.sendWithRetries(engine, request, &detail);

        var result: types.BatchResult = .{
            .id = request.id,
            .provider = request.provider,
            // An empty slice needs no allocation and may be freed.
            .prompt = self.allocator.dupe(u8, request.prompt) catch "",
            .response = null,
            .input_tokens = 0,
            .output_tokens = 0,
            .cost = null,
            .execution_time_ms = @intCast(@max(0, start.untilNow(self.io, .awake).toMilliseconds())),
            .error_message = null,
            .allocator = self.allocator,
        };
        if (outcome) |ok| {
            var response = ok;
            defer response.deinit();
            result.input_tokens = response.usage.input_tokens;
            result.output_tokens = response.usage.output_tokens;
            if (request.provider.calculateCost(response.metadata.model, response.usage)) |cost| result.cost = cost.usd;
            if (self.allocator.dupe(u8, response.message.content)) |text| {
                result.response = text;
            } else |err| {
                result.error_message = self.allocator.dupe(u8, @errorName(err)) catch null;
            }
        } else |err| {
            result.error_message = (if (detail) |d|
                std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ @errorName(err), d[0..@min(d.len, 500)] })
            else
                self.allocator.dupe(u8, @errorName(err))) catch null;
        }
        self.store(result);
        if (outcome) |_| {} else |err| if (err == error.Canceled) return error.Canceled;
    }

    fn store(self: *BatchExecutor, result: types.BatchResult) void {
        _ = (if (result.response != null) &self.completed else &self.failed).fetchAdd(1, .release);
        self.results_mutex.lockUncancelable(self.io);
        defer self.results_mutex.unlock(self.io);
        // `execute` reserved the room, so this does not allocate.
        self.results.append(self.allocator, result) catch {
            var dropped = result;
            dropped.deinit();
        };
    }

    fn sendWithRetries(self: *BatchExecutor, engine: *retry.RetryEngine, request: *const types.BatchRequest, detail: *?[]u8) !ai_common.AIResponse {
        var retries: u32 = 0;
        while (true) : (retries += 1) {
            var outcome: retry.Outcome = .{};
            return self.sendOnce(request, &outcome, detail) catch |err| {
                if (retries >= self.config.retry_count or !mayRepeat(outcome, err)) return err;
                const wait_ms = engine.delayFor(retries, outcome) orelse return err;
                try self.io.sleep(.fromMilliseconds(@intCast(wait_ms)), .awake);
                continue;
            };
        }
    }

    /// Generating a reply twice changes nothing on the provider's side, but
    /// it is billed twice. So a request the provider answered with an error
    /// is repeated, as the providers' own SDKs do, and one whose fate is
    /// unknown (no response, a deadline, a reply cut short) is not.
    fn mayRepeat(outcome: retry.Outcome, err: anyerror) bool {
        const status = outcome.status orelse return retry.mayRetry(false, outcome, err);
        if (@intFromEnum(status) < 400) return false;
        return retry.mayRetry(true, outcome, null);
    }

    fn key(self: *BatchExecutor, name: []const u8) ai_common.AIError![]const u8 {
        return self.environ_map.get(name) orelse ai_common.AIError.AuthenticationFailed;
    }

    fn sendOnce(self: *BatchExecutor, request: *const types.BatchRequest, outcome: *retry.Outcome, detail: *?[]u8) !ai_common.AIResponse {
        const gpa = self.allocator;
        const override = self.config.base_url;
        switch (request.provider) {
            .claude => {
                var client = try claude.ClaudeClient.initWithConfig(gpa, .{
                    .api_key = try self.key("ANTHROPIC_API_KEY"),
                    .base_url = override orelse claude.ClaudeClient.DEFAULT_BASE_URL,
                });
                defer client.deinit();
                return self.run(&client, &client.client.http_client, request, outcome, detail);
            },
            .deepseek => {
                var client = try deepseek.DeepSeekClient.initWithConfig(gpa, .{
                    .api_key = try self.key("DEEPSEEK_API_KEY"),
                    .base_url = override orelse deepseek.DeepSeekClient.DEFAULT_BASE_URL,
                });
                defer client.deinit();
                return self.run(&client, &client.client.http_client, request, outcome, detail);
            },
            .gemini => {
                var client = try gemini.GeminiClient.initWithConfig(gpa, .{
                    .api_key = self.key("GEMINI_API_KEY") catch try self.key("GOOGLE_GENAI_API_KEY"),
                    .base_url = override orelse gemini.GeminiClient.DEFAULT_BASE_URL,
                });
                defer client.deinit();
                return self.run(&client, &client.http_client, request, outcome, detail);
            },
            .grok => {
                var client = try grok.GrokClient.initWithConfig(gpa, .{
                    .api_key = try self.key("XAI_API_KEY"),
                    .base_url = override orelse grok.GrokClient.DEFAULT_BASE_URL,
                });
                defer client.deinit();
                return self.run(&client, &client.http_client, request, outcome, detail);
            },
            .vertex => {
                if (override != null) return ai_common.AIError.InvalidRequest;
                var client = try vertex.VertexClient.init(gpa, .{ .project_id = try self.key("VERTEX_PROJECT_ID") });
                defer client.deinit();
                return self.run(&client, &client.http_client, request, outcome, detail);
            },
        }
    }

    fn run(self: *BatchExecutor, client: anytype, http_client: *HttpClient, request: *const types.BatchRequest, outcome: *retry.Outcome, detail: *?[]u8) !ai_common.AIResponse {
        http_client.request_timeout_ns = self.config.timeout_ms *| std.time.ns_per_ms;
        defer outcome.* = http_client.last_outcome;
        errdefer if (http_client.last_sse_error_body) |body| {
            if (detail.*) |old| self.allocator.free(old);
            detail.* = self.allocator.dupe(u8, body) catch null;
        };
        return client.sendMessage(request.prompt, .{
            .model = request.provider.getDefaultModel(),
            .temperature = request.temperature,
            .max_tokens = request.max_tokens,
            .system_prompt = request.system_prompt,
            .max_turns = 1,
        });
    }

    /// The results so far, sorted by request id. Not while `execute` runs.
    pub fn getResults(self: *BatchExecutor) ![]types.BatchResult {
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
