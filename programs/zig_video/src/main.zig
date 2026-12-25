//! zvideo: inspects and decodes AV1 files.

const std = @import("std");
const zv = @import("zig_video");

const usage =
    \\usage: zvideo packets FILE     list the temporal units: pts, seconds, size
    \\       zvideo headers FILE     print every frame header
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var out_buf: [1 << 16]u8 = undefined;
    var file_out = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &file_out.interface;
    if (args.len < 3) {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(1 << 32));
    if (std.mem.eql(u8, args[1], "packets")) {
        try packets(data, out);
    } else if (std.mem.eql(u8, args[1], "headers")) {
        try headers(data, out);
    } else {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
    try out.flush();
}

fn packets(data: []const u8, out: *std.Io.Writer) !void {
    var d = try zv.container.Demuxer.init(data);
    const info = d.info();
    const tick = @as(f64, @floatFromInt(info.timebase_num)) / @as(f64, @floatFromInt(info.timebase_den));
    while (try d.next()) |p| try out.print("{d} {d:.6} {d}\n", .{ p.pts, @as(f64, @floatFromInt(p.pts)) * tick, p.data.len });
}

fn headers(data: []const u8, out: *std.Io.Writer) !void {
    var d = try zv.container.Demuxer.init(data);
    var seq: ?zv.header.SequenceHeader = null;
    var refs: [8]zv.header.RefMeta = @splat(.{});
    while (try d.next()) |p| {
        var it: zv.obu.Iterator = .{ .data = p.data };
        var seen = false;
        while (try it.next()) |o| switch (o.type) {
            .temporal_delimiter => seen = false,
            .sequence_header => {
                seq = try zv.header.SequenceHeader.parse(o.payload);
                try dump(out, "sequence", seq.?);
            },
            .frame, .frame_header => {
                if (seen) continue;
                var r = zv.bits.BitReader.init(o.payload);
                const h = try zv.header.parseFrameHeader(&r, &seq.?, &refs, .{ .temporal_id = o.temporal_id, .spatial_id = o.spatial_id });
                try dump(out, "frame", h);
                for (&refs, 0..) |*ref, i| {
                    if (h.refresh_frame_flags >> @intCast(i) & 1 == 1) ref.* = h.refMeta(&seq.?);
                }
                seen = o.type == .frame_header and !h.show_existing_frame;
            },
            // Good enough for a listing: a header after a tile group is a new frame's.
            .tile_group => seen = false,
            else => {},
        };
    }
}

fn dump(out: *std.Io.Writer, name: []const u8, value: anytype) !void {
    try out.print("{s} ", .{name});
    try std.json.Stringify.value(value, .{}, out);
    try out.writeByte('\n');
}
