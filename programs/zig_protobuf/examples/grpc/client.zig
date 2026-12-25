//! An example client: gRPC's interoperability tests (grpc/doc/interop-test-descriptions.md).
//!
//!     zig build run-client -- <ip> <port> [--tls <name> <roots.pem>] <test>...

const std = @import("std");
const grpc = @import("grpc");
const tls = @import("zig_tls");
const net = @import("net.zig");
const t = @import("protos").@"interop.proto";
const S = t.TestService;

const large_request = 271828;
const large_response = 314159;
const request_sizes = [_]usize{ 27182, 8, 1828, 45904 };
const response_sizes = [_]i32{ 31415, 9, 2653, 58979 };

const Test = struct { []const u8, *const fn (*grpc.Client, std.mem.Allocator) anyerror!void };
const tests = [_]Test{
    .{ "empty_unary", emptyUnary },
    .{ "large_unary", largeUnary },
    .{ "client_streaming", clientStreaming },
    .{ "server_streaming", serverStreaming },
    .{ "ping_pong", pingPong },
    .{ "empty_stream", emptyStream },
    .{ "timeout_on_sleeping_server", timeout },
    .{ "cancel_after_begin", cancelAfterBegin },
    .{ "cancel_after_first_response", cancelAfterFirst },
    .{ "custom_metadata", customMetadata },
    .{ "status_code_and_message", statusCode },
    .{ "special_status_message", specialMessage },
    .{ "unimplemented_method", unimplementedMethod },
    .{ "unimplemented_service", unimplementedService },
    .{ "many_at_once", manyAtOnce },
};

fn check(ok: bool) !void {
    if (!ok) return error.WrongAnswer;
}

fn zeros(arena: std.mem.Allocator, n: usize) !*const t.Payload {
    const body = try arena.alloc(u8, n);
    @memset(body, 0);
    const p = try arena.create(t.Payload);
    p.* = .{ .body = body };
    return p;
}

fn size(p: ?*const t.Payload) usize {
    return if (p) |x| x.body.len else 0;
}

fn emptyUnary(c: *grpc.Client, arena: std.mem.Allocator) !void {
    _ = try c.unary(S.EmptyCall, arena, .{}, .{});
}

fn largeUnary(c: *grpc.Client, arena: std.mem.Allocator) !void {
    const r = try c.unary(S.UnaryCall, arena, .{ .response_size = large_response, .payload = try zeros(arena, large_request) }, .{});
    try check(size(r.payload) == large_response and std.mem.allEqual(u8, r.payload.?.body, 0));
}

fn clientStreaming(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.StreamingInputCall, .{});
    defer call.close();
    for (request_sizes) |n| try call.send(.{ .payload = try zeros(arena, n) });
    try check((try call.only(arena)).aggregated_payload_size == 74922);
}

fn serverStreaming(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.StreamingOutputCall, .{});
    defer call.close();
    var parameters: [4]t.ResponseParameters = undefined;
    for (&parameters, response_sizes) |*p, n| p.* = .{ .size = n };
    try call.send(.{ .response_parameters = &parameters });
    try call.endSend();
    for (response_sizes) |n| try check(size((try call.receive(arena) orelse return error.TooFew).payload) == n);
    try check(try call.receive(arena) == null);
}

fn pingPong(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.FullDuplexCall, .{});
    defer call.close();
    for (request_sizes, response_sizes) |n, m| {
        try call.send(.{ .response_parameters = &.{.{ .size = m }}, .payload = try zeros(arena, n) });
        try check(size((try call.receive(arena) orelse return error.TooFew).payload) == m);
    }
    try call.endSend();
    try check(try call.receive(arena) == null);
}

fn emptyStream(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.FullDuplexCall, .{});
    defer call.close();
    try call.endSend();
    try check(try call.receive(arena) == null);
}

/// The call must end with this status.
fn expect(call: anytype, arena: std.mem.Allocator, code: grpc.Code) !void {
    while (call.receive(arena)) |r| {
        if (r == null) return error.WrongAnswer;
    } else |err| if (err != error.CallFailed) return err;
    try check(call.status().?.code == code);
}

fn timeout(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.FullDuplexCall, .{ .timeout_ms = 1 });
    defer call.close();
    call.send(.{ .payload = try zeros(arena, 27182), .response_parameters = &.{.{ .size = 31415, .interval_us = 1_000_000 }} }) catch |err| if (err != error.CallOver) return err;
    try expect(&call, arena, .deadline_exceeded);
}

fn cancelAfterBegin(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.StreamingInputCall, .{});
    defer call.close();
    try call.cancel();
    try expect(&call, arena, .cancelled);
}

fn cancelAfterFirst(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var call = try c.start(S.FullDuplexCall, .{});
    defer call.close();
    try call.send(.{ .response_parameters = &.{.{ .size = 31415 }}, .payload = try zeros(arena, 27182) });
    try check(size((try call.receive(arena) orelse return error.TooFew).payload) == 31415);
    try call.cancel();
    try expect(&call, arena, .cancelled);
}

const initial: grpc.Metadata = .{ .name = "x-grpc-test-echo-initial", .value = "test_initial_metadata_value" };
const trailing: grpc.Metadata = .{ .name = "x-grpc-test-echo-trailing-bin", .value = "\xab\xab\xab" };

fn customMetadata(c: *grpc.Client, arena: std.mem.Allocator) !void {
    {
        var call = try c.start(S.UnaryCall, .{ .metadata = &.{ initial, trailing } });
        defer call.close();
        try call.send(.{ .response_size = large_response, .payload = try zeros(arena, large_request) });
        _ = try call.only(arena);
        try echoed(&call);
    }
    var call = try c.start(S.FullDuplexCall, .{ .metadata = &.{ initial, trailing } });
    defer call.close();
    try call.send(.{ .response_parameters = &.{.{ .size = large_response }}, .payload = try zeros(arena, large_request) });
    try call.endSend();
    while (try call.receive(arena)) |_| {}
    try echoed(&call);
}

fn echoed(call: anytype) !void {
    try check(std.mem.eql(u8, grpc.metadata.get(try call.header(), initial.name) orelse "", initial.value));
    try check(std.mem.eql(u8, grpc.metadata.get(call.trailer(), trailing.name) orelse "", trailing.value));
}

fn statusCode(c: *grpc.Client, arena: std.mem.Allocator) !void {
    const status: t.EchoStatus = .{ .code = 2, .message = "test status message" };
    if (c.unary(S.UnaryCall, arena, .{ .response_status = &status }, .{})) |_| return error.WrongAnswer else |err| if (err != error.CallFailed) return err;
    try check(c.status.code == .unknown and std.mem.eql(u8, c.status.message, status.message));
    var call = try c.start(S.FullDuplexCall, .{});
    defer call.close();
    try call.send(.{ .response_status = &status });
    try call.endSend();
    try expect(&call, arena, .unknown);
    try check(std.mem.eql(u8, call.status().?.message, status.message));
}

fn specialMessage(c: *grpc.Client, arena: std.mem.Allocator) !void {
    const status: t.EchoStatus = .{ .code = 2, .message = "\t\ntest with whitespace\r\nand Unicode BMP \u{263a} and non-BMP \u{1f608}\t\n" };
    if (c.unary(S.UnaryCall, arena, .{ .response_status = &status }, .{})) |_| return error.WrongAnswer else |err| if (err != error.CallFailed) return err;
    try check(c.status.code == .unknown and std.mem.eql(u8, c.status.message, status.message));
}

fn unimplementedMethod(c: *grpc.Client, arena: std.mem.Allocator) !void {
    if (c.unary(S.UnimplementedCall, arena, .{}, .{})) |_| return error.WrongAnswer else |err| if (err != error.CallFailed) return err;
    try check(c.status.code == .unimplemented);
}

fn unimplementedService(c: *grpc.Client, arena: std.mem.Allocator) !void {
    if (c.unary(t.UnimplementedService.UnimplementedCall, arena, .{}, .{})) |_| return error.WrongAnswer else |err| if (err != error.CallFailed) return err;
    try check(c.status.code == .unimplemented);
}

/// Not one of gRPC's: 50 calls on one connection, sent and received in turns.
fn manyAtOnce(c: *grpc.Client, arena: std.mem.Allocator) !void {
    var calls: [50]grpc.client.Call(S.FullDuplexCall) = undefined;
    for (&calls) |*call| call.* = try c.start(S.FullDuplexCall, .{});
    defer for (&calls) |*call| call.close();
    for (0..4) |round| {
        for (&calls) |*call| try call.send(.{ .response_parameters = &.{.{ .size = response_sizes[round] }}, .payload = try zeros(arena, request_sizes[round]) });
        for (0..calls.len) |i| {
            const call = &calls[(i * 7) % calls.len];
            try check(size((try call.receive(arena) orelse return error.TooFew).payload) == response_sizes[round]);
        }
    }
    for (&calls) |*call| {
        try call.endSend();
        try check(try call.receive(arena) == null);
    }
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const secure = args.len > 5 and std.mem.eql(u8, args[3], "--tls");
    if (args.len < 4) {
        std.debug.print("usage: grpc-client <ip> <port> [--tls <name> <roots.pem>] all | <test>...\n", .{});
        return 2;
    }
    const address = try std.Io.net.IpAddress.parse(args[1], try std.fmt.parseInt(u16, args[2], 10));
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var plain: grpc.Socket = .{ .io = io, .net = stream };
    if (!secure) return run(gpa, plain.stream(), "http", args[1], args[3..]);

    const now = std.Io.Clock.real.now(io);
    var roots: tls.trust.Bundle = .empty;
    defer roots.deinit(gpa);
    try tls.trust.addRootsFromPem(gpa, &roots, try std.Io.Dir.cwd().readFileAlloc(io, args[5], init.arena.allocator(), .limited(8 << 20)), now.toSeconds());
    const config: tls.ClientConfig = .{
        .entropy = tls.system.entropy,
        .server_name = args[4],
        .trust = .{ .roots = &roots },
        .now = now.toSeconds(),
        .alpn = &.{"h2"},
        .require_alpn = true,
    };
    try net.setTimeout(stream.socket.handle);
    var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
    var conn = try tls.ClientConnection.init(gpa, &config, .{});
    defer conn.deinit();
    try tls.ClientStream(tls.system.Socket).init(&conn, &socket).handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + net.handshake_ms });
    var over: grpc.Secure(tls.ClientConnection) = .{ .tls = &conn, .under = plain.stream() };
    const result = try run(gpa, over.stream(), "https", args[4], args[6..]);
    try over.close();
    return result;
}

fn run(gpa: std.mem.Allocator, stream: grpc.Stream, scheme: []const u8, authority: []const u8, names: []const [:0]const u8) !u8 {
    var client: grpc.Client = try .init(gpa, stream, .{ .authority = authority, .scheme = scheme }, net.clock);
    defer client.deinit();
    var bad: u8 = 0;
    for (tests) |x| {
        for (names) |n| {
            if (std.mem.eql(u8, n, x[0]) or std.mem.eql(u8, n, "all")) break;
        } else continue;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (x[1](&client, arena.allocator())) {
            std.debug.print("PASS {s}\n", .{x[0]});
        } else |err| {
            std.debug.print("FAIL {s}: {t}, status {t} {s}\n", .{ x[0], err, client.status.code, client.status.message });
            bad += 1;
        }
    }
    return @min(bad, 1);
}
