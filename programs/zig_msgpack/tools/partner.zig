//! The decoder and encoder for `partner.py`: messages on stdin, each with its length as a u32
//! before it; on stdout, framed the same way, the tree, where read(), skip() and drain() ended, and
//! the message written anew, or "E", the error's name and where skip() and drain() ended.
const std = @import("std");
const mp = @import("msgpack");
const gpa = std.heap.c_allocator;
var out: std.ArrayList(u8) = .empty;
var again: [1 << 20]u8 = undefined;
var enc: mp.Encoder = undefined;
fn str(k: u8, s: []const u8) !void {
    try out.print(gpa, "{c}{d}:", .{ k, s.len });
    try out.appendSlice(gpa, s);
}
fn walk(v: mp.Value, d: u32) anyerror!void {
    if (d > 512) return error.MaxDepthExceeded;
    switch (v) {
        .nil => {
            try out.append(gpa, 'n');
            try enc.writeNil();
        },
        .bool => |b| {
            try out.append(gpa, if (b) 'T' else 'F');
            try enc.writeBool(b);
        },
        .uint => |i| {
            try out.print(gpa, "i{d};", .{i});
            try enc.writeUint(i);
        },
        .int => |i| {
            try out.print(gpa, "i{d};", .{i});
            try enc.writeInt(i);
        },
        .float32 => |f| {
            try out.print(gpa, "f{d};", .{@as(u64, @bitCast(@as(f64, f)))});
            try enc.writeFloat32(f);
        },
        .float64 => |f| {
            try out.print(gpa, "f{d};", .{@as(u64, @bitCast(f))});
            try enc.writeFloat64(f);
        },
        .string => |s| {
            try str('s', s);
            try enc.writeString(s);
        },
        .binary => |s| {
            try str('b', s);
            try enc.writeBinary(s);
        },
        .ext => |e| if (e.type_id == -1) {
            const t = try mp.decodeTimestamp(e);
            try out.print(gpa, "z{d};{d};", .{ t.seconds, t.nanoseconds });
            try enc.writeTimestamp(t.seconds, t.nanoseconds);
        } else {
            try out.print(gpa, "e{d};", .{e.type_id});
            try str('b', e.data);
            try enc.writeExt(e.type_id, e.data);
        },
        .array => |a| {
            var it = a;
            try out.print(gpa, "a{d}:", .{it.len()});
            try enc.writeArrayHeader(it.len());
            while (try it.next()) |x| try walk(x, d + 1);
        },
        .map => |m| {
            var it = m;
            try out.print(gpa, "m{d}:", .{it.len()});
            try enc.writeMapHeader(it.len());
            // Key and value are read together, so a key that is a container cannot be walked this way.
            while (it.remaining > 0) : (it.remaining -= 1) {
                try walk(try it.decoder.read(), d + 1);
                try walk(try it.decoder.read(), d + 1);
            }
        },
    }
}
fn full(b: []u8) bool {
    var n: usize = 0;
    while (n < b.len) {
        const r = std.c.read(0, b[n..].ptr, b.len - n);
        if (r <= 0) return false;
        n += @intCast(r);
    }
    return true;
}
pub fn main() !void {
    while (true) {
        var h: [4]u8 = undefined;
        if (!full(&h)) break;
        const buf = try gpa.alloc(u8, std.mem.readInt(u32, &h, .little));
        defer gpa.free(buf);
        if (!full(buf)) break;
        out.clearRetainingCapacity();
        try out.appendNTimes(gpa, 0, 4);
        enc = .init(&again);
        var s: mp.Decoder = .init(buf);
        const skipped: i64 = if (s.skip()) |_| @intCast(s.pos) else |_| -1;
        var w: mp.Decoder = .init(buf);
        const drained: i64 = if (w.read()) |v| if (v.drain()) |_| @as(i64, @intCast(w.pos)) else |_| -1 else |_| -1;
        var d: mp.Decoder = .init(buf);
        const e: ?anyerror = if (d.read()) |v| if (walk(v, 0)) |_| null else |e| e else |e| e;
        if (e) |x| {
            out.shrinkRetainingCapacity(4);
            try out.print(gpa, "E{t};{d};{d};", .{ x, skipped, drained });
        } else {
            try out.print(gpa, "P{d};{d};{d};", .{ d.pos, skipped, drained });
            try out.appendSlice(gpa, enc.getWritten());
        }
        std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len - 4), .little);
        var n: usize = 0;
        while (n < out.items.len) {
            const r = std.c.write(1, out.items[n..].ptr, out.items.len - n);
            if (r <= 0) return;
            n += @intCast(r);
        }
    }
}
