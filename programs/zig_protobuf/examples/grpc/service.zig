//! gRPC's interoperability test service, as grpc/doc/interop-test-descriptions.md has it.

const std = @import("std");
const grpc = @import("grpc");
const t = @import("protos").@"interop.proto";
const S = t.TestService;

pub const Service = struct {
    pub fn routes(s: *Service) [6]grpc.Route {
        return .{
            grpc.unary(S.EmptyCall, s, empty),
            grpc.unary(S.UnaryCall, s, unary),
            grpc.streaming(S.StreamingInputCall, Sum, s),
            grpc.streaming(S.StreamingOutputCall, Duplex(S.StreamingOutputCall, .as_they_come), s),
            grpc.streaming(S.FullDuplexCall, Duplex(S.FullDuplexCall, .as_they_come), s),
            grpc.streaming(S.HalfDuplexCall, Duplex(S.HalfDuplexCall, .at_the_end), s),
        };
    }
};

fn empty(_: *Service, _: *grpc.server.Call(S.EmptyCall), _: t.Empty) anyerror!t.Empty {
    return .{};
}

/// Metadata that comes back, for the test custom_metadata.
fn echo(call: anytype) ![]const grpc.Metadata {
    if (call.metadataValue("x-grpc-test-echo-initial")) |v| try call.setHeader(&.{.{ .name = "x-grpc-test-echo-initial", .value = v }});
    const v = call.metadataValue("x-grpc-test-echo-trailing-bin") orelse return &.{};
    return call.arena().dupe(grpc.Metadata, &.{.{ .name = "x-grpc-test-echo-trailing-bin", .value = v }});
}

fn zeros(arena: std.mem.Allocator, size: i32) !?*const t.Payload {
    if (size < 0 or size > 4 << 20) return error.InvalidSize;
    const body = try arena.alloc(u8, @intCast(size));
    @memset(body, 0);
    const p = try arena.create(t.Payload);
    p.* = .{ .body = body };
    return p;
}

fn code(n: i32) grpc.Code {
    return if (n >= 0 and n <= 16) @enumFromInt(n) else .unknown;
}

fn unary(_: *Service, call: *grpc.server.Call(S.UnaryCall), r: t.SimpleRequest) anyerror!t.SimpleResponse {
    const trailer = try echo(call);
    if (r.response_status) |s| if (s.code != 0) return call.failWith(code(s.code), s.message, trailer);
    try call.setTrailer(trailer);
    return .{ .payload = try zeros(call.arena(), r.response_size) };
}

const Sum = struct {
    total: i32 = 0,

    pub fn init(_: *Service, _: *grpc.server.Call(S.StreamingInputCall)) anyerror!Sum {
        return .{};
    }
    pub fn message(s: *Sum, _: *grpc.server.Call(S.StreamingInputCall), r: t.StreamingInputCallRequest) anyerror!void {
        if (r.payload) |p| s.total +|= @intCast(p.body.len);
    }
    pub fn end(s: *Sum, call: *grpc.server.Call(S.StreamingInputCall)) anyerror!void {
        try call.send(.{ .aggregated_payload_size = s.total });
        try call.finish(&.{});
    }
};

fn Duplex(comptime M: type, comptime when: enum { as_they_come, at_the_end }) type {
    return struct {
        gpa: std.mem.Allocator,
        trailer: []const grpc.Metadata,
        todo: std.ArrayList(t.ResponseParameters) = .empty,
        next: usize = 0,
        ended: bool = false,

        const Self = @This();

        pub fn init(_: *Service, call: *grpc.server.Call(M)) anyerror!Self {
            return .{ .gpa = std.heap.smp_allocator, .trailer = try echo(call) };
        }
        pub fn deinit(d: *Self) void {
            d.todo.deinit(d.gpa);
        }
        pub fn message(d: *Self, call: *grpc.server.Call(M), r: t.StreamingOutputCallRequest) anyerror!void {
            if (r.response_status) |s| if (s.code != 0) return call.failWith(code(s.code), s.message, d.trailer);
            if (d.todo.items.len - d.next + r.response_parameters.len > 10_000) return call.fail(.resource_exhausted, "too many responses asked for");
            if (d.next == d.todo.items.len) {
                d.todo.clearRetainingCapacity();
                d.next = 0;
            }
            try d.todo.appendSlice(d.gpa, r.response_parameters);
            if (when == .as_they_come) d.schedule(call);
        }
        pub fn end(d: *Self, call: *grpc.server.Call(M)) anyerror!void {
            d.ended = true;
            d.schedule(call);
        }
        fn schedule(d: *Self, call: *grpc.server.Call(M)) void {
            if (call.ready_at != null) return;
            const wait = if (d.next < d.todo.items.len) d.todo.items[d.next].interval_us else 0;
            call.ready_at = call.now() + @as(u64, @intCast(@max(0, wait))) / 1000;
        }
        pub fn ready(d: *Self, call: *grpc.server.Call(M)) anyerror!void {
            if (d.next == d.todo.items.len) return if (d.ended) call.finish(d.trailer);
            var arena: std.heap.ArenaAllocator = .init(d.gpa);
            defer arena.deinit();
            try call.send(.{ .payload = try zeros(arena.allocator(), d.todo.items[d.next].size) });
            d.next += 1;
            if (d.next < d.todo.items.len or d.ended) d.schedule(call);
        }
    };
}
