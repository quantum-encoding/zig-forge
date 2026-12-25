//! An example client: HTTP/2 over plain TCP with prior knowledge ("h2c").
//!
//!     zig build example-client -- <ipv4> <port> <path>... [--post <text> | --post-bytes <n>]
//!
//! What it does with them is in requests.zig.

const std = @import("std");
const http2 = @import("http2");
const requests = @import("requests");
const Io = std.Io;

fn nowMs(context: ?*anyopaque) u64 {
    const io: *const Io = @ptrCast(@alignCast(context.?));
    return @intCast(@divTrunc(Io.Clock.awake.now(io.*).nanoseconds, std.time.ns_per_ms));
}

pub fn main(init: std.process.Init) !u8 {
    var io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.debug.print("usage: h2c-client <ipv4> <port> {s}\n", .{requests.usage});
        return 2;
    }

    const address = try Io.net.IpAddress.parseIp4(args[1], try std.fmt.parseInt(u16, args[2], 10));
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buffer: [32768]u8 = undefined;
    var write_buffer: [16384]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var client = try http2.Client.init(init.gpa, &reader.interface, &writer.interface, requests.options, .{ .context = &io, .nowFn = nowMs });
    defer client.deinit();

    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    try requests.run(arena, &client, "http", try std.fmt.allocPrint(arena, "{s}:{s}", .{ args[1], args[2] }), args[3..], &stdout.interface);
    return 0;
}
