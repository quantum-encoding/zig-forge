//! An example client: HTTP/2 over plain TCP with prior knowledge ("h2c").
//!
//!     zig build example-client -- <ipv4> <port> <path>... [--post <text> | --post-bytes <n>]
//!
//! Fetches every path at once over one connection. Prints "<status> <length> <sha256>" and the
//! trailers of each, in order.

const std = @import("std");
const http2 = @import("http2");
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
        std.debug.print("usage: h2c-client <ipv4> <port> <path>... [--post <text> | --post-bytes <n>]\n", .{});
        return 2;
    }
    var body: []u8 = "";
    var paths = args[3..];
    if (paths.len > 2 and std.mem.startsWith(u8, paths[paths.len - 2], "--post")) {
        const value = paths[paths.len - 1];
        if (std.mem.eql(u8, paths[paths.len - 2], "--post-bytes")) {
            body = try arena.alloc(u8, try std.fmt.parseInt(usize, value, 10));
            for (body, 0..) |*b, i| b.* = @truncate(i);
        } else body = try arena.dupe(u8, value);
        paths = paths[0 .. paths.len - 2];
    }

    const address = try Io.net.IpAddress.parseIp4(args[1], try std.fmt.parseInt(u16, args[2], 10));
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buffer: [32768]u8 = undefined;
    var write_buffer: [16384]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    var client = try http2.Client.init(init.gpa, &reader.interface, &writer.interface, .{ .max_response_body = 1 << 30 }, .{ .context = &io, .nowFn = nowMs });
    defer client.deinit();

    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    const ids = try arena.alloc(u31, paths.len);
    for (ids, paths) |*id, path| id.* = try client.start(.{
        .method = if (body.len > 0) "POST" else "GET",
        .authority = try std.fmt.allocPrint(arena, "{s}:{s}", .{ args[1], args[2] }),
        .path = path,
        .fields = &.{.{ .name = "user-agent", .value = "zig_http2" }},
        .body = body,
    });
    for (ids) |id| {
        var response = client.finish(id) catch |e| {
            if (e == error.StreamReset) std.debug.print("reset by the server: {t}\n", .{client.last_reset});
            return e;
        };
        defer response.deinit();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(response.body, &digest, .{});
        try out.print("{d} {d} {x}\n", .{ response.status, response.body.len, &digest });
        for (response.trailers) |f| try out.print("trailer {s}: {s}\n", .{ f.name, f.value });
    }
    try client.close();
    try out.flush();
    return 0;
}
