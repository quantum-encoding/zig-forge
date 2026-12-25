//! zig build trace < cases
//!
//! For tools/diff_nghttp2.py. Each case on stdin is a length (u32, big-endian) and that many
//! octets from a client. For each, one line of JSON: the requests, content and trailers a
//! server's application was given, and everything the server sent, in hex. A request is
//! answered with an empty 204 as soon as it is whole.

const std = @import("std");
const http2 = @import("http2");

fn now(_: ?*anyopaque) u64 {
    return 0;
}

fn putFields(w: *std.json.Stringify, list: []const http2.Field) !void {
    try w.beginArray();
    for (list) |f| {
        try w.print("\"{x}:{x}\"", .{ f.name, f.value });
    }
    try w.endArray();
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var in_buf: [1 << 16]u8 = undefined;
    var out_buf: [1 << 16]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    // Floods are not what is compared here.
    const plenty: http2.connection.Rate = .{ .burst = 1 << 30, .per_second = 0 };
    while (true) {
        const n = in.interface.takeInt(u32, .big) catch break;
        const bytes = try in.interface.readAlloc(gpa, n);
        defer gpa.free(bytes);
        var c = try http2.Connection.init(gpa, .server, .{ .resets = plenty, .overhead = plenty }, .{ .nowFn = now });
        defer c.deinit();
        var w: std.json.Stringify = .{ .writer = &out.interface };
        try w.beginObject();
        try w.objectField("events");
        try w.beginArray();
        var rest: []const u8 = bytes;
        while (rest.len > 0) {
            const got = try c.receive(rest);
            rest = rest[got.consumed..];
            const e = got.event orelse continue;
            var whole: ?u31 = null;
            switch (e) {
                .request => |r| {
                    try w.beginArray();
                    try w.write("request");
                    try w.write(r.stream);
                    try putFields(&w, r.fields);
                    try w.endArray();
                    if (r.end_stream) whole = r.stream;
                },
                .trailers => |t| {
                    try w.beginArray();
                    try w.write("trailers");
                    try w.write(t.stream);
                    try putFields(&w, t.fields);
                    try w.endArray();
                    whole = t.stream;
                },
                .data => |d| {
                    try w.beginArray();
                    try w.write("data");
                    try w.write(d.stream);
                    try w.print("\"{x}\"", .{d.bytes});
                    try w.endArray();
                    try c.release(d.stream, d.bytes.len);
                    if (d.end_stream) whole = d.stream;
                },
                else => {},
            }
            if (whole) |id| try c.respond(id, &.{.{ .name = ":status", .value = "204" }}, true);
        }
        try w.endArray();
        try w.objectField("sent");
        try w.print("\"{x}\"", .{c.pendingOutput()});
        try w.endObject();
        try out.interface.writeByte('\n');
        try out.interface.flush();
    }
}
