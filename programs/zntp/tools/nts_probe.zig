//! For tools/chrony_nts.py: print the request nts.Session builds from given keys and cookie.
//!
//!   nts-probe <c2s hex> <cookie hex> <cookies still held>

const std = @import("std");
const zntp = @import("zntp");

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    var session: zntp.nts.Session = .{ .c2s = undefined, .s2c = @splat(0) };
    _ = try std.fmt.hexToBytes(&session.c2s, args.next().?);
    const cookie = args.next().?;
    const held = try std.fmt.parseInt(usize, args.next().?, 10);
    for (session.cookies[0 .. held + 1]) |*c| {
        c.* = .{ .len = @intCast(cookie.len / 2) };
        _ = try std.fmt.hexToBytes(c.bytes[0..c.len], cookie);
    }
    session.count = held + 1;
    // Repeatable on purpose: the test builds the same request again.
    var prng = std.Random.DefaultPrng.init(8915);
    var header: [48]u8 = undefined;
    zntp.packet.Header.request(0x0123456789abcdef).encode(&header);
    var out: [zntp.packet.max_datagram]u8 = undefined;
    const datagram = try session.protect(&header, prng.random(), &out);
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try w.interface.print("{x}\n", .{datagram});
    try w.interface.flush();
}
