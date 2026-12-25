//! An example server: HTTP/2 over plain TCP with prior knowledge ("h2c"), a thread for each
//! connection.
//!
//!     zig build example-server -- [port]        # 127.0.0.1, default 8080
//!     curl --http2-prior-knowledge http://127.0.0.1:8080/
//!
//! What it answers is in routes.zig.
//!
//! It is an example: it has no timeouts, so a peer that goes quiet keeps its thread.

const std = @import("std");
const http2 = @import("http2");
const routes = @import("routes");
const Io = std.Io;

const max_connections = 256;
var open_connections: std.atomic.Value(u32) = .init(0);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 8080;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("listening on 127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = listener.accept(io) catch |e| switch (e) {
            error.ConnectionAborted => continue,
            else => return e,
        };
        if (open_connections.fetchAdd(1, .monotonic) >= max_connections) {
            finished(io, stream);
            continue;
        }
        const thread = std.Thread.spawn(.{}, connectionThread, .{ io, stream }) catch {
            finished(io, stream);
            continue;
        };
        thread.detach();
    }
}

fn finished(io: Io, stream: Io.net.Stream) void {
    stream.close(io);
    _ = open_connections.fetchSub(1, .monotonic);
}

fn connectionThread(io: Io, stream: Io.net.Stream) void {
    defer finished(io, stream);
    run(io, stream) catch |e| std.debug.print("connection: {t}\n", .{e});
}

fn nowMs(context: ?*anyopaque) u64 {
    const io: *const Io = @ptrCast(@alignCast(context.?));
    return @intCast(@divTrunc(Io.Clock.awake.now(io.*).nanoseconds, std.time.ns_per_ms));
}

fn run(io: Io, stream: Io.net.Stream) !void {
    var read_buffer: [32768]u8 = undefined;
    var write_buffer: [16384]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var io_copy = io;
    const clock: http2.Clock = .{ .context = &io_copy, .nowFn = nowMs };
    var server = try http2.Server.init(std.heap.smp_allocator, routes.options, clock, routes.handler);
    defer server.deinit();
    if (try http2.serve(&server, &reader.interface, &writer.interface)) |failure| {
        std.debug.print("peer: {t}: {s}\n", .{ failure.code, failure.reason });
        // Close our side and read what is on its way, or the kernel answers it with a TCP
        // reset that can overtake the GOAWAY.
        stream.shutdown(io, .send) catch return;
        for (0..64) |_| {
            const n = (reader.interface.peekGreedy(1) catch return).len;
            reader.interface.toss(n);
        }
    }
}
