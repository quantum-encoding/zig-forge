//! For the tests of programs that read HTTP bodies: a loopback server giving
//! one fixed response per connection, and a set of damaged responses.

const std = @import("std");

/// A whole response: a gzip member holding `{"price":150}` in a stored block,
/// so that `damaged` still inflates.
pub const good = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 36\r\nConnection: close\r\n\r\n" ++ member;
pub const plaintext = "{\"price\":150}";
/// `python3 -c 'import gzip,sys; sys.stdout.buffer.write(gzip.compress(b"{\"price\":150}", 0, mtime=0))'`
const member = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x04\x13" ++ "\x01\x0d\x00\xf2\xff" ++ plaintext ++ "\xa6\xb3\xc7\xe7\x0d\x00\x00\x00";

/// One flipped bit: the price reads 950.
pub const damaged = blk: {
    var bytes = good.*;
    bytes[std.mem.indexOf(u8, good, "150").?] ^= 0x08;
    const fixed = bytes;
    break :blk &fixed;
};
/// The connection closes inside the checksum.
pub const truncated_gzip = good[0 .. good.len - 6];
/// The connection closes four bytes before the end of an uncoded body.
pub const truncated_plain = "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"price\":";

pub const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    responses: []const []const u8,
    thread: std.Thread,
    stopping: std.atomic.Value(bool),

    pub fn start(self: *Server, io: std.Io, responses: []const []const u8) !void {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.listener = try address.listen(io, .{ .reuse_address = true });
        errdefer self.listener.deinit(io);
        self.io = io;
        self.port = self.listener.socket.address.ip4.port;
        self.responses = responses;
        self.stopping = .init(false);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    pub fn finish(self: *Server) void {
        // Wakes an accept still waiting because a test failed early.
        self.stopping.store(true, .release);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        if (address.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
        self.thread.join();
        self.listener.deinit(self.io);
    }

    fn serve(self: *Server) void {
        for (self.responses) |response| {
            self.serveOne(response) catch |e| if (!self.stopping.load(.acquire))
                std.debug.print("test server: {t}\n", .{e});
            if (self.stopping.load(.acquire)) return;
        }
    }

    fn serveOne(self: *Server, response: []const u8) !void {
        const stream = try self.listener.accept(self.io);
        defer stream.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        const in = &reader.interface;
        var body_len: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try in.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            const name = "content-length:";
            if (std.ascii.startsWithIgnoreCase(line, name))
                body_len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " "), 10);
        }
        try in.discardAll(body_len);
        var writer = stream.writer(self.io, &.{});
        try writer.interface.writeAll(response);
    }
};

test "the canned responses are what they claim" {
    const lib = @import("lib.zig");
    const gpa = std.testing.allocator;
    const got = try lib.decodeAlloc(gpa, member, .gzip, 64);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(plaintext, got);
    try std.testing.expectEqual(36, member.len);
    try std.testing.expect(std.mem.indexOf(u8, damaged, "{\"price\":950}") != null);
}
