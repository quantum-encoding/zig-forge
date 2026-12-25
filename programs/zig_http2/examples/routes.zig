//! What the example servers answer:
//!
//!     /            a greeting
//!     /echo        the request's content back
//!     /fields      the request's fields as text
//!     /bytes/<n>   n octets (at most 1 GiB) made as they are sent
//!     /trailers    content followed by a trailer field

const std = @import("std");
const http2 = @import("http2");

pub const options: http2.server.Options = .{ .max_request_body = 16 << 20, .max_buffered = 64 << 20 };

/// It keeps no state, so the context is only an address.
var nothing: u8 = 0;
pub const handler: http2.server.Handler = .{ .context = &nothing, .handleFn = handle };

fn handle(_: *anyopaque, arena: std.mem.Allocator, request: *const http2.server.Request) anyerror!http2.server.Response {
    const text = [_]http2.Field{.{ .name = "content-type", .value = "text/plain" }};
    const path = request.head.path[0 .. std.mem.indexOfScalar(u8, request.head.path, '?') orelse request.head.path.len];
    if (std.mem.eql(u8, path, "/")) return .{ .fields = &text, .body = .{ .bytes = "hello over HTTP/2\n" } };
    if (std.mem.eql(u8, path, "/echo")) return .{ .body = .{ .bytes = request.body } };
    if (std.mem.eql(u8, path, "/fields")) {
        var out: std.ArrayList(u8) = .empty;
        for (request.fields) |f| try out.print(arena, "{s}: {s}\n", .{ f.name, f.value });
        for (request.trailers) |f| try out.print(arena, "trailer {s}: {s}\n", .{ f.name, f.value });
        return .{ .fields = &text, .body = .{ .bytes = out.items } };
    }
    if (std.mem.eql(u8, path, "/trailers")) return .{
        .fields = &text,
        .body = .{ .bytes = "content\n" },
        .trailers = &.{.{ .name = "x-checksum", .value = "abc" }},
    };
    if (std.mem.startsWith(u8, path, "/bytes/")) {
        const n = std.fmt.parseInt(u64, path["/bytes/".len..], 10) catch return .{ .status = 400 };
        if (n > 1 << 30) return .{ .status = 400 };
        const counter = try arena.create(Counter);
        counter.* = .{ .left = n };
        return .{ .body = .{ .source = .{ .context = counter, .readFn = Counter.read } } };
    }
    return .{ .status = 404, .fields = &text, .body = .{ .bytes = "not found\n" } };
}

/// 0, 1, 2 … 255, 0 …
const Counter = struct {
    left: u64,
    next: u8 = 0,

    fn read(context: *anyopaque, buf: []u8) anyerror!usize {
        const c: *Counter = @ptrCast(@alignCast(context));
        const n: usize = @intCast(@min(c.left, buf.len));
        for (buf[0..n]) |*b| {
            b.* = c.next;
            c.next +%= 1;
        }
        c.left -= n;
        return n;
    }
};
