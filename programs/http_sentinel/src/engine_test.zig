// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! ClientPool and the manifest engine against a loopback server. Retry rules
//! are anchored in `retry_test.zig`; these tests check that the engine applies
//! them, that every request gets exactly one well-formed line (JSON Lines,
//! https://jsonlines.org: UTF-8, one JSON value per line, LF), and that
//! nothing is left running.

const std = @import("std");
const script = @import("testing/script_server.zig");
const core = @import("engine/core.zig");
const manifest = @import("engine/manifest.zig");
const ClientPool = @import("pool/client_pool.zig").ClientPool;
const HttpClient = @import("http_client.zig").HttpClient;

const gpa = std.testing.allocator;
const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

const Capture = struct {
    lines: *std.ArrayList(u8),
    /// Bytes accepted per call, to exercise short writes.
    chunk: usize = std.math.maxInt(usize),

    pub fn write(self: Capture, bytes: []const u8) !usize {
        const n = @min(bytes.len, self.chunk);
        try self.lines.appendSlice(gpa, bytes[0..n]);
        return n;
    }
};

const Run = struct {
    threaded: std.Io.Threaded,
    out: std.ArrayList(u8) = .empty,
    requests: std.ArrayListUnmanaged(manifest.RequestManifest) = .empty,
    arena: std.heap.ArenaAllocator,

    fn init(self: *Run) void {
        self.* = .{ .threaded = .init(gpa, .{}), .arena = .init(gpa) };
    }
    fn deinit(self: *Run) void {
        for (self.requests.items) |*r| r.deinit();
        self.requests.deinit(gpa);
        self.out.deinit(gpa);
        self.arena.deinit();
        self.threaded.deinit();
    }
    fn add(self: *Run, comptime fmt: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        try self.requests.append(gpa, try manifest.parseRequestManifest(gpa, line));
    }
    /// Every output line parsed, in output order.
    fn results(self: *Run) ![]std.json.ObjectMap {
        var list: std.ArrayList(std.json.ObjectMap) = .empty;
        var it = std.mem.splitScalar(u8, self.out.items, '\n');
        while (it.next()) |line| {
            if (line.len == 0) {
                try std.testing.expectEqual(null, it.next());
                break;
            }
            const v = try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), line, .{});
            try list.append(self.arena.allocator(), v.object);
        }
        return list.items;
    }
    fn process(self: *Run, config: core.EngineConfig) !void {
        var engine = core.Engine(Capture).initWithIo(gpa, self.threaded.io(), config, .{ .lines = &self.out });
        defer engine.deinit();
        try engine.processBatch(self.requests.items);
    }
};

fn expectError(prefix: []const u8, result: std.json.ObjectMap) !void {
    try std.testing.expectEqual(@as(i64, 0), result.get("status").?.integer);
    try std.testing.expectStringStartsWith(result.get("error").?.string, prefix);
}

test "every request gets one line, and workers reuse their connections" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const forever: []const script.Step = &(@as([64]script.Step, @splat(.{ .respond = ok })));
    const server = try script.Server.startOptions(gpa, run.threaded.io(), &.{forever}, true);
    defer server.finish();
    for (0..60) |i| try run.add(
        \\{{"id":"r{d}","method":"GET","url":"http://127.0.0.1:{d}/{d}"}}
    , .{ i, server.port, i });
    try run.process(.{ .max_concurrency = 4 });

    const results = try run.results();
    try std.testing.expectEqual(@as(usize, 60), results.len);
    var seen: [60]bool = @splat(false);
    for (results) |r| {
        const i = try std.fmt.parseInt(usize, r.get("id").?.string[1..], 10);
        try std.testing.expect(!seen[i]);
        seen[i] = true;
        try std.testing.expectEqual(@as(i64, 200), r.get("status").?.integer);
        try std.testing.expectEqual(@as(i64, 0), r.get("retry_count").?.integer);
        try std.testing.expectEqualStrings("ok", r.get("body").?.string);
    }
    try std.testing.expectEqual(@as(usize, 60), server.requestCount());
    try std.testing.expect(server.connectionCount() <= 4);
}

test "every manifest method reaches the wire with its body" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const server = try script.Server.startOptions(gpa, run.threaded.io(), &.{&.{.{ .respond = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n" }}}, true);
    defer server.finish();
    const methods = [_][]const u8{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS" };
    for (methods) |m| {
        const has_body = m[0] == 'P';
        try run.add(
            \\{{"id":"{s}","method":"{s}","url":"http://127.0.0.1:{d}/","headers":{{"X-Case":"{s}"}},"body":"{s}"}}
        , .{ m, m, server.port, m, if (has_body) "payload" else "" });
    }
    try run.process(.{ .max_concurrency = 1 });
    for (try run.results(), methods, 0..) |r, m, i| {
        try std.testing.expectEqualStrings(m, r.get("id").?.string);
        try std.testing.expectEqual(@as(i64, 204), r.get("status").?.integer);
        const sent = server.request(i).bytes;
        try std.testing.expect(std.mem.startsWith(u8, sent, m) and sent[m.len] == ' ');
        try std.testing.expect(std.mem.indexOf(u8, sent, "\r\nX-Case: ") != null);
        try std.testing.expectEqual(m[0] == 'P', std.mem.endsWith(u8, sent, "\r\n\r\npayload"));
    }
}

test "retries: a GET survives a 503, a POST with an unknown fate is sent once" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const server = try script.Server.start(gpa, run.threaded.io(), &.{
        &.{.{ .respond = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }},
        &.{.{ .respond = ok }},
        &.{.drop},
        &.{.{ .respond = ok }},
    });
    defer server.finish();
    try run.add(
        \\{{"id":"get","method":"GET","url":"http://127.0.0.1:{d}/"}}
    , .{server.port});
    try run.add(
        \\{{"id":"post","method":"POST","url":"http://127.0.0.1:{d}/pay","body":"amount=1"}}
    , .{server.port});
    try run.process(.{ .max_concurrency = 1 });
    const results = try run.results();
    try std.testing.expectEqual(@as(i64, 200), results[0].get("status").?.integer);
    try std.testing.expectEqual(@as(i64, 1), results[0].get("retry_count").?.integer);
    try expectError("connection_failed", results[1]);
    try std.testing.expectEqual(@as(i64, 0), results[1].get("retry_count").?.integer);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "timeout_ms bounds a request, and a slow one does not hold up the others" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const slow = try script.Server.startOptions(gpa, run.threaded.io(), &.{&.{.hold}}, true);
    defer slow.finish();
    const forever: []const script.Step = &(@as([16]script.Step, @splat(.{ .respond = ok })));
    const fast = try script.Server.startOptions(gpa, run.threaded.io(), &.{forever}, true);
    defer fast.finish();
    try run.add(
        \\{{"id":"slow","method":"GET","url":"http://127.0.0.1:{d}/","timeout_ms":1500,"max_retries":0}}
    , .{slow.port});
    for (0..8) |i| try run.add(
        \\{{"id":"f{d}","method":"GET","url":"http://127.0.0.1:{d}/"}}
    , .{ i, fast.port });
    try run.process(.{ .max_concurrency = 2 });
    const results = try run.results();
    try std.testing.expectEqual(@as(usize, 9), results.len);
    // In waves of two, all but one of the fast ones would come after it.
    try std.testing.expectEqualStrings("slow", results[8].get("id").?.string);
    try expectError("timeout: Timeout", results[8]);
    const latency = results[8].get("latency_ms").?.integer;
    try std.testing.expect(latency >= 1500 and latency < 9_000);
}

test "canceling the batch interrupts requests in flight, reports them, and starts no more" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const io = run.threaded.io();
    const server = try script.Server.startOptions(gpa, io, &.{&.{.hold}}, true);
    defer server.finish();
    for (0..10) |i| try run.add(
        \\{{"id":"{d}","method":"GET","url":"http://127.0.0.1:{d}/","timeout_ms":0}}
    , .{ i, server.port });
    const Task = struct {
        fn go(r: *Run) anyerror!void {
            return r.process(.{ .max_concurrency = 3 });
        }
    };
    var task = try io.concurrent(Task.go, .{&run});
    while (server.requestCount() < 3) try io.sleep(.fromMilliseconds(2), .awake);
    try std.testing.expectError(error.Canceled, task.cancel(io));
    const results = try run.results();
    try std.testing.expectEqual(@as(usize, 3), results.len);
    for (results) |r| try expectError("canceled", r);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "block_private_urls refuses a loopback URL before connecting" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    const server = try script.Server.start(gpa, run.threaded.io(), &.{&.{.{ .respond = ok }}});
    defer server.finish();
    try run.add(
        \\{{"id":"a","method":"GET","url":"http://127.0.0.1:{d}/"}}
    , .{server.port});
    try run.process(.{ .block_private_urls = true });
    try expectError("ssrf_blocked", (try run.results())[0]);
    try std.testing.expectEqual(@as(usize, 0), server.connectionCount());
}

test "a writer that takes a few bytes at a time still gets whole lines, and a failing one is reported" {
    var run: Run = undefined;
    run.init();
    defer run.deinit();
    try run.add(
        \\{{"id":"a","method":"GET","url":"http://127.0.0.1:1/","max_retries":0}}
    , .{});
    var short = core.Engine(Capture).initWithIo(gpa, run.threaded.io(), .{}, .{ .lines = &run.out, .chunk = 7 });
    defer short.deinit();
    try short.processBatch(run.requests.items);
    try expectError("connection_failed: ConnectionRefused", (try run.results())[0]);

    const Broken = struct {
        pub fn write(_: @This(), _: []const u8) !usize {
            return error.BrokenPipe;
        }
    };
    var broken = core.Engine(Broken).initWithIo(gpa, run.threaded.io(), .{}, .{});
    defer broken.deinit();
    try std.testing.expectError(error.OutputFailed, broken.processBatch(run.requests.items));
    try std.testing.expectEqual(@as(?anyerror, error.BrokenPipe), broken.output_error);
}

// ---------------------------------------------------------------------------
// ClientPool
// ---------------------------------------------------------------------------

test "ClientPool: a released client comes back with its open connection" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{&.{ .{ .respond = ok }, .{ .respond = ok } }});
    defer server.finish();
    var pool: ClientPool = .initWithIo(gpa, threaded.io(), .{});
    defer pool.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/", .{server.port});
    for (0..2) |_| {
        const c = try pool.acquire();
        defer pool.release(c);
        var r = try c.get(url, &.{});
        r.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());
}

test "ClientPool: concurrent borrowers never share a client, and idle ones are capped" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var pool: ClientPool = .initWithIo(gpa, threaded.io(), .{ .max_idle = 3 });
    defer pool.deinit();
    const Shared = struct {
        var overlap: std.atomic.Value(u32) = .init(0);
        fn run(p: *ClientPool) void {
            for (0..300) |_| {
                const c = p.acquire() catch continue;
                // The field is free for a borrower to use; two at once would
                // see each other's value.
                const mine = std.Thread.getCurrentId();
                c.request_timeout_ns = mine;
                std.Thread.yield() catch {};
                if (c.request_timeout_ns != mine) _ = overlap.fetchAdd(1, .monotonic);
                p.release(c);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.run, .{&pool});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), Shared.overlap.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), pool.borrowed);
    try std.testing.expect(pool.idle.items.len >= 1 and pool.idle.items.len <= 3);
}

test "ClientPool: a borrower's settings, errors and unchecked connections do not reach the next one" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{&.{ .{ .respond = ok }, .{ .respond = ok } }});
    defer server.finish();
    var pool: ClientPool = .initWithIo(gpa, threaded.io(), .{ .address_policy = .public_only, .request_timeout_ns = 7 * std.time.ns_per_s });
    defer pool.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/", .{server.port});

    const a = try pool.acquire();
    a.address_policy = .default;
    a.request_timeout_ns = 0;
    a.captureError("secret of the first borrower");
    var r = try a.get(url, &.{});
    r.deinit();
    try std.testing.expectEqual(@as(usize, 1), a.client.connection_pool.free_len);
    pool.release(a);

    const b = try pool.acquire();
    defer pool.release(b);
    try std.testing.expect(a == b);
    try std.testing.expectEqual(HttpClient.initWithIo(gpa, threaded.io()).last_outcome, b.last_outcome);
    try std.testing.expectEqual(@as(u64, 7 * std.time.ns_per_s), b.request_timeout_ns);
    try std.testing.expectEqual(null, b.last_sse_error_body);
    try std.testing.expectEqual(@as(usize, 0), b.client.connection_pool.free_len);
    try std.testing.expectError(error.SsrfBlocked, b.get(url, &.{}));
}

test "ClientPool: the pool's trust anchors apply to every client" {
    var pool: ClientPool = .init(gpa, .{ .ca_bundle_pem = @embedFile("testdata/isrg-root-x1.pem") });
    defer pool.deinit();
    const a = try pool.acquire();
    defer pool.release(a);
    const b = try pool.acquire();
    defer pool.release(b);
    for ([_]*HttpClient{ a, b }) |c| try std.testing.expectEqual(@as(usize, 1), c.client.ca_bundle.map.count());

    var bad: ClientPool = .init(gpa, .{ .ca_bundle_pem = "not a certificate" });
    defer bad.deinit();
    if (bad.acquire()) |_| return error.AcceptedBadAnchors else |_| {}
    try std.testing.expectEqual(@as(usize, 0), bad.borrowed);
}
