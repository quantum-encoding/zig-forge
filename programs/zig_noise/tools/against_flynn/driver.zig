const std = @import("std");
const noise = @import("zig_noise");
const Io = std.Io;
var in: [6][66000]u8 = undefined;
fn b(i: usize, s: []const u8) ![]u8 {
    return std.fmt.hexToBytes(&in[i], if (s[0] == '-') "" else s);
}
fn k(s: []const u8) ![32]u8 {
    var o: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&o, s);
    return o;
}
// pattern hash prologue ei er si sr psk p1 p2 p3 p4 : each side writes ours, reads the peer's; prints all
fn run(comptime p: noise.Pattern, comptime h: noise.HashFunction, it: anytype, w: *Io.Writer) !void {
    const H = noise.Protocol(p, h).Handshake;
    const pro = try b(0, it.next().?);
    const ei = try k(it.next().?);
    const er = try k(it.next().?);
    const si: noise.KeyPair = .fromSecret(try k(it.next().?));
    const sr: noise.KeyPair = .fromSecret(try k(it.next().?));
    const psk = try k(it.next().?);
    var hs = [2]H{ try H.init(.{ .role = .initiator, .prologue = pro, .ephemeral_secret = ei, .static = if (p.initiatorHasStatic()) si else null, .remote_static = if (p.responderStaticKnown()) sr.public else null, .psk = if (p.usesPsk()) psk else null }), try H.init(.{ .role = .responder, .prologue = pro, .ephemeral_secret = er, .static = sr, .psk = if (p.usesPsk()) psk else null }) };
    var out: [66000]u8 = undefined;
    var back: [66000]u8 = undefined;
    var i: usize = 0;
    while (!hs[0].finished()) : (i += 1) {
        const pl = try b(1, it.next().?);
        const n = try hs[i % 2].writeMessage(pl, &out);
        const m = try hs[1 - i % 2].readMessage(out[0..n], &back);
        if (!std.mem.eql(u8, pl, back[0..m])) return error.Mismatch;
        try w.print("{x} ", .{out[0..n]});
    }
    var t = [2]noise.Transport{ try hs[0].split(), try hs[1].split() };
    for (0..2) |j| {
        const n = try t[j].send.encrypt("ad", "transport", &out);
        try w.print("{x} ", .{out[0..n]});
        _ = try t[1 - j].recv.decrypt("ad", out[0..n], &back);
    }
    try w.print("{x}\n", .{&(try hs[1].handshakeHash())});
    try w.flush();
}
pub fn main(init: std.process.Init) !void {
    const ib = try init.gpa.alloc(u8, 1 << 20);
    defer init.gpa.free(ib);
    const ob = try init.gpa.alloc(u8, 1 << 20);
    defer init.gpa.free(ob);
    var rf = Io.File.stdin().reader(init.io, ib);
    var wf = Io.File.stdout().writerStreaming(init.io, ob);
    while (try rf.interface.takeDelimiter('\n')) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const p = std.meta.stringToEnum(noise.Pattern, it.next().?).?;
        const h = std.meta.stringToEnum(noise.HashFunction, it.next().?).?;
        switch (p) {
            inline else => |pp| switch (h) {
                inline else => |hh| try run(pp, hh, &it, &wf.interface),
            },
        }
    }
}
