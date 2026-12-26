//! grpc-attack: what a client costs that means to be expensive. Each line says how many octets
//! it sent, the time that took the server, and the most memory it held.

const std = @import("std");
const grpc = @import("grpc");
const http2 = @import("http2");
const S = @import("protos").@"interop.proto".TestService;
const Field = http2.Field;

var time_ms: u64 = 1000;
fn nowMs(_: ?*anyopaque) u64 {
    return time_ms;
}
const clock: http2.Clock = .{ .nowFn = nowMs };

fn milliseconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) * 1e3 + @as(f64, @floatFromInt(ts.nsec)) / 1e6;
}

const What = enum { @"unknown methods", @"empty calls", @"opened and cancelled", @"not gRPC", @"asks for much" };

fn run(gpa: std.mem.Allocator, what: What, piece: usize, reads: bool) !void {
    var service: @import("interop-service").Service = .{};
    const routes = service.routes();
    var counter: @import("counter.zig").Counter = .{ .under = gpa };
    var s: grpc.Server = try .init(counter.allocator(), &routes, .{}, clock);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: http2.Connection = try .init(gpa, .client, .{}, clock);
    defer c.deinit();
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(gpa);
    var sent: usize = 0;
    var took: f64 = 0;
    var calls: usize = 0;
    while (sent < (16 << 20) and !s.isDone()) {
        while (said.items.len < piece) {
            _ = arena.reset(.retain_capacity);
            const path = switch (what) {
                .@"unknown methods" => "/x",
                .@"asks for much" => S.StreamingOutputCall.path,
                else => S.EmptyCall.path,
            };
            const id = c.open(&.{
                .{ .name = ":method", .value = "POST" },                                                             .{ .name = ":scheme", .value = "http" },
                .{ .name = ":path", .value = path },                                                                 .{ .name = ":authority", .value = "x" },
                .{ .name = "content-type", .value = if (what == .@"not gRPC") "text/html" else "application/grpc" },
            }, what == .@"unknown methods" or what == .@"not gRPC") catch break;
            calls += 1;
            switch (what) {
                .@"empty calls" => _ = try c.sendData(id, "\x00\x00\x00\x00\x00", true),
                // Six answers of two million octets.
                .@"asks for much" => _ = try c.sendData(id, "\x00\x00\x00\x00\x24" ++ "\x12\x04\x08\x80\x89\x7a\x12\x04\x08\x80\x89\x7a\x12\x04\x08\x80\x89\x7a\x12\x04\x08\x80\x89\x7a\x12\x04\x08\x80\x89\x7a\x12\x04\x08\x80\x89\x7a", true),
                .@"opened and cancelled" => try c.reset(id, .cancel),
                else => {},
            }
            try said.appendSlice(gpa, c.pendingOutput());
            c.outputSent(c.pendingOutput().len);
        }
        if (said.items.len == 0) break;
        const start = milliseconds();
        try s.receive(said.items);
        took += milliseconds() - start;
        sent += said.items.len;
        said.clearRetainingCapacity();
        time_ms += 1;
        // The client knows what the server says, or could open no more; the server is not told
        // that anything was sent.
        const out = try s.channel.pendingOutput();
        var rest = out[@min(heard, out.len)..];
        while (rest.len != 0) {
            const got = c.receive(rest) catch break;
            if (got.event) |e| if (e == .data) try c.release(e.data.stream, 0);
            if (got.consumed == 0 and got.event == null) break;
            rest = rest[got.consumed..];
        }
        heard = out.len - rest.len;
        if (reads) {
            s.channel.outputSent(heard);
            heard = 0;
        }
    }
    heard = 0;
    std.debug.print("{t}, in pieces of {d}{s}: {d} calls, {d:.1} MiB, {d:.0} ms, {d:.1} MiB of memory, {d:.1} MiB not sent{s}\n", .{
        what,                                 piece,
        if (reads) "" else ", never reading", calls,
        mib(sent),                            took,
        mib(counter.most),                    mib((try s.channel.pendingOutput()).len),
        if (s.isDone()) ", given up" else "",
    });
}
var heard: usize = 0;

fn mib(n: usize) f64 {
    return @as(f64, @floatFromInt(n)) / (1 << 20);
}

pub fn main(init: std.process.Init) !void {
    for (std.enums.values(What)) |what| for ([_]usize{ 1000, 16384 }) |piece| for ([_]bool{ true, false }) |reads| try run(init.gpa, what, piece, reads);
}
