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

// ── Streams that are cut short ──────────────────────────────────────────────

const flate = std.compress.flate;

/// How many different streams `sample` makes.
pub const samples = 18;

/// The data that stream `n` holds: text, noise, long repeats and few symbols, so that
/// every kind of block and of code occurs near the end.
pub fn sampleData(gpa: std.mem.Allocator, n: usize) ![]u8 {
    var prng: std.Random.DefaultPrng = .init(n / 3);
    const r = prng.random();
    const d = try gpa.alloc(u8, 4000);
    for (d, 0..) |*b, i| b.* = switch (n / 3) {
        0 => if (i % 5 == 4) '\n' else '0' + @as(u8, @intCast(i / 5 % 10)),
        1 => r.int(u8),
        2 => if (i < 3300) "the quick brown fox "[i % 20] else r.int(u8),
        3 => 'a' + @as(u8, @min(7, @ctz(r.int(u16)))),
        4 => if (i < 3960) 'x' else r.int(u8),
        else => 'a' + @as(u8, @intCast(i * i % 26)),
    };
    // In a PNG the first byte of a row names its filter; 0 is none.
    d[0] = 0;
    return d;
}

/// Stream `n` of `samples`: the data at three levels of compression.
pub fn sample(gpa: std.mem.Allocator, container: flate.Container, n: usize) ![]u8 {
    const d = try sampleData(gpa, n);
    defer gpa.free(d);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.ensureUnusedCapacity(8192);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const c = try gpa.create(flate.Compress);
    defer gpa.destroy(c);
    c.* = try .init(&out.writer, window, container, switch (n % 3) {
        0 => .level_1,
        1 => .level_6,
        else => .level_9,
    });
    try c.writer.writeAll(d);
    try c.finish();
    return out.toOwnedSlice();
}

fn put(out: *std.Io.Writer, comptime T: type, values: []const T, endian: std.builtin.Endian) !void {
    for (values) |v| try out.writeInt(T, v, endian);
}

/// A zip file with the one entry "a.txt", whose raw deflate stream lacks its last `cut`
/// bytes although every size in the file agrees.
pub fn cutZip(gpa: std.mem.Allocator, n: usize, cut: usize) ![]u8 {
    const whole = try sample(gpa, .raw, n);
    defer gpa.free(whole);
    const d = try sampleData(gpa, n);
    defer gpa.free(d);
    const z = whole[0 .. whole.len - cut];
    const crc = std.hash.Crc32.hash(d);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    const sizes = [_]u32{ crc, @intCast(z.len), @intCast(d.len) };
    try put(w, u32, &.{0x04034b50}, .little);
    try put(w, u16, &.{ 20, 0, 8, 0, 0 }, .little);
    try put(w, u32, &sizes, .little);
    try put(w, u16, &.{ 5, 0 }, .little);
    try w.writeAll("a.txt");
    try w.writeAll(z);
    const directory: u32 = @intCast(35 + z.len);
    try put(w, u32, &.{0x02014b50}, .little);
    try put(w, u16, &.{ 20, 20, 0, 8, 0, 0 }, .little);
    try put(w, u32, &sizes, .little);
    try put(w, u16, &.{ 5, 0, 0, 0, 0 }, .little);
    try put(w, u32, &.{ 0, 0 }, .little);
    try w.writeAll("a.txt");
    try put(w, u32, &.{0x06054b50}, .little);
    try put(w, u16, &.{ 0, 0, 1, 1 }, .little);
    try put(w, u32, &.{ 51, directory }, .little);
    try put(w, u16, &.{0}, .little);
    return aw.toOwnedSlice();
}

/// A PNG of one row of 3999 grey pixels whose zlib stream lacks its last `cut` bytes.
pub fn cutPng(gpa: std.mem.Allocator, n: usize, cut: usize) ![]u8 {
    const z = try sample(gpa, .zlib, n);
    defer gpa.free(z);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    try chunk(w, "IHDR", "\x00\x00\x0f\x9f\x00\x00\x00\x01\x08\x00\x00\x00\x00");
    try chunk(w, "IDAT", z[0 .. z.len - cut]);
    try chunk(w, "IEND", "");
    return aw.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try put(w, u32, &.{@intCast(data.len)}, .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try put(w, u32, &.{crc.final()}, .big);
}
