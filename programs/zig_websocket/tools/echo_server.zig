//! An echo server, for Autobahn's fuzzingclient and other clients: echo-server PORT [THREADS]
//! It says its port once it listens.

const std = @import("std");
const ws = @import("websocket");
const Io = std.Io;

fn send(gpa: std.mem.Allocator, w: *Io.Writer, frame: ws.Frame) !void {
    const bytes = try frame.toBytes(gpa);
    defer gpa.free(bytes);
    try w.writeAll(bytes);
    try w.flush();
}

fn serve(gpa: std.mem.Allocator, io: Io, stream: Io.net.Stream) !void {
    const in = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(in);
    var reader = stream.reader(io, in);
    var out: [4096]u8 = undefined;
    var writer = stream.writer(io, &out);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = try http.receiveHead();
    const key = switch (request.upgradeRequested()) {
        .websocket => |k| k orelse return error.NoKey,
        else => return request.respond("a WebSocket is wanted\n", .{ .status = .bad_request, .keep_alive = false }),
    };
    if (!ws.Handshake.isKey(key)) return request.respond("bad key\n", .{ .status = .bad_request, .keep_alive = false });
    try writer.interface.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{ws.Handshake.acceptFor(key)});
    try writer.interface.flush();

    var conn: ws.Connection = .init(gpa, true);
    defer conn.deinit();
    conn.max_message_size = 64 << 20;
    frames(gpa, &conn, &reader.interface, &writer.interface) catch |err| switch (err) {
        error.EndOfStream, error.ReadFailed, error.WriteFailed => return,
        else => {
            if (conn.close_sent) return;
            var close = try conn.createCloseFrame(@intFromEnum(ws.websocket.closeCodeOf(err)), "");
            defer close.deinit(gpa);
            try send(gpa, &writer.interface, close);
        },
    };
}

fn frames(gpa: std.mem.Allocator, conn: *ws.Connection, r: *Io.Reader, w: *Io.Writer) !void {
    while (!conn.isClosed()) {
        var head: [ws.websocket.max_header]u8 = undefined;
        try r.readSliceAll(head[0..2]);
        const len = ws.FrameHeader.length(head[0..2].*);
        try r.readSliceAll(head[2..len]);
        const header = (try ws.FrameHeader.fromBytes(head[0..len])).header;
        try conn.checkHeader(header);
        const payload = try gpa.alloc(u8, @intCast(header.payload_len));
        defer gpa.free(payload);
        try r.readSliceAll(payload);
        const mask = head[len - 4 ..][0..4].*;
        ws.websocket.applyMask(payload, mask);
        try conn.processFrame(&.{ .fin = header.fin, .opcode = header.opcode, .payload = payload, .masking_key = mask });
        if (conn.close_received) {
            var close = try conn.createCloseFrame(conn.close_code orelse 1000, "");
            defer close.deinit(gpa);
            return send(gpa, w, close);
        }
        if (conn.getPendingPong()) |data| {
            defer gpa.free(data);
            try send(gpa, w, .{ .fin = true, .opcode = .pong, .payload = data });
        }
        if (try conn.getMessage()) |m| {
            defer gpa.free(m.payload);
            try send(gpa, w, .{ .fin = true, .opcode = m.opcode, .payload = m.payload });
        }
    }
}

fn work(gpa: std.mem.Allocator, io: Io, stream: Io.net.Stream) void {
    defer stream.close(io);
    serve(gpa, io, stream) catch |e| std.debug.print("ended: {t}\n", .{e});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", try std.fmt.parseInt(u16, args[1], 10));
    var listener = try address.listen(init.io, .{ .reuse_address = true });
    std.debug.print("{d}\n", .{listener.socket.address.ip4.port});
    while (true) {
        const stream = listener.accept(init.io) catch continue;
        const t = std.Thread.spawn(.{}, work, .{ std.heap.smp_allocator, init.io, stream }) catch {
            stream.close(init.io);
            continue;
        };
        t.detach();
    }
}
