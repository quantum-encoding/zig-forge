//! What the library reads in messages, one in hexadecimal on each line of the input. For
//! tools/compare.py.

const std = @import("std");
const mdns = @import("zig_mdns");

pub fn main(init: std.process.Init) !void {
    var in_buf: [32768]u8 = undefined;
    var out_buf: [32768]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const w = &out.interface;
    while (try in.interface.takeDelimiter('\n')) |line| {
        var bytes: [16384]u8 = undefined;
        try show(w, try std.fmt.hexToBytes(&bytes, line));
        try w.writeByte('\n');
        if (in.interface.bufferedLen() == 0) try w.flush();
    }
    try w.flush();
}

fn show(w: *std.Io.Writer, b: []const u8) !void {
    const m = mdns.Message.parse(b) catch return w.writeAll("malformed");
    const f = m.header.flags;
    try w.print("{x} {d} {d} {d} {d}", .{ m.header.id, @intFromBool(f.qr), f.opcode, @intFromBool(f.tc), f.rcode });
    var questions = m.questions();
    while (questions.next()) |q| try w.print(" ?{x},{d},{d},{d}", .{ q.name.wireFormat(), @backingInt(q.type), q.class, @intFromBool(q.unicast) });
    var records = m.records();
    var s: mdns.message.Scratch = .{};
    while (records.next(&s)) |i| {
        const r = i.record;
        try w.print(" {d}{x},{d},{d},{d},{d},{x}", .{ @backingInt(i.section), r.name, @backingInt(r.type), r.class, @intFromBool(r.flush), r.ttl, r.rdata });
    }
}
