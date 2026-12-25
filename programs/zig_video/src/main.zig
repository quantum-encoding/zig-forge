//! zvideo: inspects and decodes AV1 files.

const std = @import("std");
const zv = @import("zig_video");

const usage =
    \\usage: zvideo packets FILE     list the temporal units: pts, seconds, size
    \\       zvideo headers FILE     print every frame header
    \\       zvideo md5 FILE         MD5 of every output frame, as libaom's --rawvideo --md5 hashes it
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
    } else if (std.mem.eql(u8, args[1], "md5")) {
        try md5(init.gpa, data, out);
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

/// One line per output frame. 8-bit samples are hashed as bytes, deeper ones as 16-bit little
/// endian, plane after plane; a monochrome picture gets the neutral chroma planes libaom writes.
fn md5(gpa: std.mem.Allocator, data: []const u8, out: *std.Io.Writer) !void {
    var d = try zv.container.Demuxer.init(data);
    var dec = zv.Decoder.init(gpa, .{});
    defer dec.deinit();
    while (try d.next()) |p| {
        switch (p.format) {
            .low_overhead => try dec.decode(p.data),
            .annex_b => try dec.decodeAnnexB(p.data),
        }
        while (try dec.next()) |pic| {
            var h = std.crypto.hash.Md5.init(.{});
            try hashPicture(&h, pic);
            var digest: [16]u8 = undefined;
            h.final(&digest);
            try out.print("{x}  {d}x{d}\n", .{ digest, pic.width, pic.height });
        }
        try out.flush();
    }
}

fn hashPicture(h: *std.crypto.hash.Md5, pic: zv.Output) !void {
    const c = pic.color;
    var line: [1 << 17]u8 = undefined;
    for (0..3) |i| {
        const sx: u1 = if (i > 0) c.subsampling_x else 0;
        const sy: u1 = if (i > 0) c.subsampling_y else 0;
        const w = (@as(usize, pic.width) + sx) >> sx;
        for (0..(@as(usize, pic.height) + sy) >> sy) |y| {
            const neutral = i > 0 and c.mono_chrome;
            const row: []const u16 = if (neutral) &.{} else pic.planes[i].row(y);
            const grey = @as(u16, 1) << (c.bit_depth - 1);
            if (c.bit_depth == 8) {
                for (line[0..w], 0..) |*o, x| o.* = @intCast(if (neutral) grey else row[x]);
                h.update(line[0..w]);
            } else {
                for (0..w) |x| std.mem.writeInt(u16, line[2 * x ..][0..2], if (neutral) grey else row[x], .little);
                h.update(line[0 .. 2 * w]);
            }
        }
    }
}
