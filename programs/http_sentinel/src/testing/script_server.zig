// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Test-only scripted HTTP server for persistent connections and failures.
//! Each accepted connection runs its own script on its own thread: a list of
//! steps, each of which reads one request (head plus Content-Length body) and
//! then acts. Every request is recorded with the connection it arrived on.

const std = @import("std");

pub const Step = union(enum) {
    /// Read a request, then write these bytes verbatim.
    respond: []const u8,
    /// Read a request, then close the connection without answering.
    drop,
    /// Read a request, then stay silent until the server is finished.
    hold,
    /// Read a request, write these bytes, then stay silent.
    respond_then_hold: []const u8,
    /// Read a request's head only, write these bytes, then close.
    refuse: []const u8,
    /// Read a request's head only, write these bytes, then stay silent and
    /// read nothing more until the server is finished.
    refuse_then_hold: []const u8,
};

pub const Request = struct { connection: usize, bytes: []u8 };

const max_connections = 64;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    scripts: []const []const Step,
    /// Repeat the last script for connections past the end of `scripts`.
    repeat_last: bool,

    mutex: std.Io.Mutex = .init,
    requests: std.ArrayList(Request) = .empty,
    streams: [max_connections]?std.Io.net.Stream = @splat(null),
    handlers: [max_connections]?std.Thread = @splat(null),
    accepted: usize = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    acceptor: std.Thread = undefined,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, scripts: []const []const Step) !*Server {
        return startOptions(gpa, io, scripts, false);
    }

    pub fn startOptions(gpa: std.mem.Allocator, io: std.Io, scripts: []const []const Step, repeat_last: bool) !*Server {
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
            .scripts = scripts,
            .repeat_last = repeat_last,
        };
        self.acceptor = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    /// Shut every connection down, join every thread and free the records.
    pub fn finish(self: *Server) void {
        self.stopping.store(true, .release);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (address.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
        self.acceptor.join();
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.streams) |s| if (s) |stream| stream.shutdown(self.io, .both) catch {};
        }
        for (self.handlers) |h| if (h) |t| t.join();
        for (self.streams) |s| if (s) |stream| stream.close(self.io);
        self.listener.deinit(self.io);
        for (self.requests.items) |r| self.gpa.free(r.bytes);
        self.requests.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn requestCount(self: *Server) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.requests.items.len;
    }

    pub fn connectionCount(self: *Server) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.accepted;
    }

    /// The `i`th request in arrival order. Valid until `finish`.
    pub fn request(self: *Server, i: usize) Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.requests.items[i];
    }

    fn acceptLoop(self: *Server) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            if (self.stopping.load(.acquire)) return stream.close(self.io);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const i = self.accepted;
            const script: ?[]const Step = if (i < self.scripts.len)
                self.scripts[i]
            else if (self.repeat_last and self.scripts.len > 0)
                self.scripts[self.scripts.len - 1]
            else
                null;
            if (script == null or i >= max_connections) {
                stream.close(self.io);
                self.accepted += 1;
                continue;
            }
            self.streams[i] = stream;
            self.accepted += 1;
            self.handlers[i] = std.Thread.spawn(.{}, serve, .{ self, i, stream, script.? }) catch null;
        }
    }

    fn serve(self: *Server, index: usize, stream: std.Io.net.Stream, script: []const Step) void {
        var read_buffer: [16384]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        for (script) |step| {
            const whole = step != .refuse and step != .refuse_then_hold;
            self.readRequest(index, &reader.interface, whole) catch break;
            const bytes: []const u8 = switch (step) {
                .respond, .respond_then_hold, .refuse, .refuse_then_hold => |b| b,
                .drop => break,
                .hold => "",
            };
            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(self.io, &write_buffer);
            writer.interface.writeAll(bytes) catch break;
            writer.interface.flush() catch break;
            switch (step) {
                .hold, .respond_then_hold => {
                    // Returns once the peer closes or `finish` shuts us down.
                    _ = reader.interface.discardRemaining() catch {};
                    break;
                },
                .refuse => {
                    // Closed with data unread, which resets the connection.
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    stream.close(self.io);
                    self.streams[index] = null;
                    return;
                },
                .refuse_then_hold => {
                    while (!self.stopping.load(.acquire)) self.io.sleep(.fromMilliseconds(5), .awake) catch break;
                    break;
                },
                else => {},
            }
        }
        // FIN now; the descriptor itself is closed by `finish`.
        stream.shutdown(self.io, .both) catch {};
    }

    fn readRequest(self: *Server, index: usize, reader: *std.Io.Reader, whole: bool) !void {
        var captured: std.ArrayList(u8) = .empty;
        errdefer captured.deinit(self.gpa);
        var content_length: usize = 0;
        while (true) {
            const line = try reader.takeDelimiterInclusive('\n');
            try captured.appendSlice(self.gpa, line);
            if (line.len <= 2) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (whole and std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
                content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t\r\n"), 10) catch 0;
        }
        const head_len = captured.items.len;
        try captured.resize(self.gpa, head_len + content_length);
        try reader.readSliceAll(captured.items[head_len..]);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const bytes = try captured.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(bytes);
        try self.requests.append(self.gpa, .{ .connection = index, .bytes = bytes });
    }
};
