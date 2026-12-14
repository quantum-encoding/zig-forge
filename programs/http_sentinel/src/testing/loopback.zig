// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Test-only loopback HTTP server. It accepts one connection per scripted
//! response, records each request's raw bytes (head, plus a Content-Length
//! body), replays the response verbatim and closes. Responses should carry
//! `Connection: close` so the client opens a fresh connection per hop.

const std = @import("std");

pub const max_connections = 8;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    responses: []const []const u8,
    captured: [max_connections]?[]u8 = @splat(null),
    accepted: std.atomic.Value(usize) = .init(0),
    failed: ?anyerror = null,
    thread: ?std.Thread = null,

    /// Bind 127.0.0.1 on a kernel-chosen port and serve `responses` in order
    /// on a background thread.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, responses: []const []const u8) !*Server {
        std.debug.assert(responses.len <= max_connections);
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.ip4.port,
            .responses = responses,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Wait for the scripted connections, then free everything. When the
    /// client was expected not to connect at all, call `unblock` first.
    pub fn finish(self: *Server) void {
        // A test that failed early leaves scripted connections unused; feed
        // the server markers so its thread can end.
        var pending = self.responses.len -| self.accepted.load(.acquire);
        if (self.thread != null) {
            while (pending > 0) : (pending -= 1) self.unblock();
        }
        self.join();
        self.listener.deinit(self.io);
        for (self.captured) |c| if (c) |bytes| self.gpa.free(bytes);
        self.gpa.destroy(self);
    }

    /// Wait until the server has handled every scripted connection.
    pub fn join(self: *Server) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    /// Connect once with a marker request so a server still waiting in
    /// `accept` returns. The marker shows up as a captured request.
    pub fn unblock(self: *Server) void {
        const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port) catch return;
        const stream = address.connect(self.io, .{ .mode = .stream }) catch return;
        defer stream.close(self.io);
        var buf: [128]u8 = undefined;
        var w = stream.writer(self.io, &buf);
        w.interface.writeAll(marker_request) catch return;
        w.interface.flush() catch return;
    }

    pub const marker_request = "GET /__unblock HTTP/1.1\r\nHost: marker\r\n\r\n";

    /// The request captured on connection `i`, or null if none arrived.
    pub fn request(self: *const Server, i: usize) ?[]const u8 {
        return self.captured[i];
    }

    fn run(self: *Server) void {
        for (self.responses) |response| {
            self.serveOne(response) catch |err| {
                self.failed = err;
                return;
            };
        }
    }

    fn serveOne(self: *Server, response: []const u8) !void {
        const stream = try self.listener.accept(self.io);
        defer stream.close(self.io);
        const index = self.accepted.fetchAdd(1, .acq_rel);

        var read_buffer: [16384]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var captured: std.ArrayList(u8) = .empty;
        errdefer captured.deinit(self.gpa);

        var content_length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try captured.appendSlice(self.gpa, line);
            if (line.len <= 2) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) {
                const v = std.mem.trim(u8, line[colon + 1 ..], " \t\r\n");
                content_length = std.fmt.parseInt(usize, v, 10) catch 0;
            }
        }
        if (content_length > 0) {
            const body = try reader.interface.take(content_length);
            try captured.appendSlice(self.gpa, body);
        }
        self.captured[index] = try captured.toOwnedSlice(self.gpa);

        if (std.mem.startsWith(u8, self.captured[index].?, "GET /__unblock ")) return;

        var write_buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }
};

/// Header value from a captured request head, matched case-insensitively.
pub fn headerValue(request: []const u8, name: []const u8) ?[]const u8 {
    const head_end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse request.len;
    var lines = std.mem.splitSequence(u8, request[0..head_end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// The request line of a captured request.
pub fn requestLine(request: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, request, "\r\n") orelse request.len;
    return request[0..end];
}

/// The body of a captured request.
pub fn requestBody(request: []const u8) []const u8 {
    const head_end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return "";
    return request[head_end + 4 ..];
}
