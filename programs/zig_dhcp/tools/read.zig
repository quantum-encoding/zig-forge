//! What the library reads in messages, one in hexadecimal on each line of the input, behind `4` or
//! `6`. For tools/compare.py.

const std = @import("std");
const dhcp = @import("zig_dhcp");

pub fn main(init: std.process.Init) !void {
    var in_buf: [16384]u8 = undefined;
    var out_buf: [16384]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const w = &out.interface;
    while (try in.interface.takeDelimiter('\n')) |line| {
        var bytes: [4096]u8 = undefined;
        const b = try std.fmt.hexToBytes(&bytes, line[1..]);
        if (line[0] == '4') try four(w, b) else try six(w, b);
        try w.writeByte('\n');
        if (in.interface.bufferedLen() == 0) try w.flush();
    }
    try w.flush();
}

fn four(w: *std.Io.Writer, b: []const u8) !void {
    const m = dhcp.message.Message.parse(b) catch return w.writeAll("malformed");
    try w.print("{t} {x}", .{ m.type, m.header.xid });
    const l = dhcp.client.readLease(&m, .of(192, 0, 2, 1), 0, &.{ .mac = @splat(2) }) catch return w.writeAll(" unusable");
    try w.print(" {f}/{d} {d} {d} {d}", .{ l.address, l.len, l.seconds, l.renew_at, l.rebind_at });
    for (l.routers.slice()) |a| try w.print(" router={f}", .{a});
    for (l.routes.slice()) |r| try w.print(" route={f},{f}", .{ r.to, r.via });
    for (l.dns.slice()) |a| try w.print(" dns={f}", .{a});
    for (l.ntp.slice()) |a| try w.print(" ntp={f}", .{a});
    if (l.domain) |*n| try w.print(" domain={s}", .{n.slice()});
    if (l.host_name) |*n| try w.print(" host={s}", .{n.slice()});
    for (l.search.slice()) |*n| try w.print(" search={s}", .{n.slice()});
    if (l.mtu) |v| try w.print(" mtu={d}", .{v});
}

fn six(w: *std.Io.Writer, b: []const u8) !void {
    const message = dhcp.v6.message;
    const m = message.Message.parse(b) catch return w.writeAll("malformed");
    try w.print("{t} {x}", .{ m.type, m.xid });
    for ([_]u16{ message.code.client_id, message.code.server_id }) |c| {
        const d = m.options.duid(c) catch return w.writeAll(" bad-duid");
        if (d) |v| try w.print(" duid={x}", .{v});
    }
    var it = m.options.iterator();
    while (it.next()) |o| {
        const a = (message.Association.parse(o) catch return w.writeAll(" bad-ia")) orelse continue;
        try w.print(" {t}={x},{d},{d}", .{ a.kind, a.id, a.t1, a.t2 });
        var items = a.items();
        while (items.next() catch return w.writeAll(" bad-item")) |i|
            try w.print(" item={x}/{d},{d},{d},{d}", .{ i.address.bytes, i.len, i.preferred, i.valid, @backingInt(i.status) });
    }
    const s = dhcp.v6.client.readSettings(m.options);
    for (s.dns.slice()) |a| try w.print(" dns={x}", .{a.bytes});
    for (s.search.slice()) |*n| try w.print(" search={s}", .{n.slice()});
}
