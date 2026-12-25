//! Picture writers: PNG (ISO/IEC 15948, 8-bit RGB) and YUV4MPEG2.

const std = @import("std");
const flate = std.compress.flate;
const Writer = std.Io.Writer;
const decoder = @import("av1/decoder.zig");

pub const PngError = Writer.Error || std.mem.Allocator.Error;

/// `rgb` holds `width * height * 3` bytes.
pub fn writePng(gpa: std.mem.Allocator, out: *Writer, rgb: []const u8, width: u32, height: u32) PngError!void {
    try out.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 }; // depth 8, RGB, deflate, adaptive filters, not interlaced
    try chunk(out, "IHDR", &ihdr);

    var packed_data: Writer.Allocating = .init(gpa);
    defer packed_data.deinit();
    try packed_data.ensureUnusedCapacity(4096);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const stride = @as(usize, width) * 3;
    const line = try gpa.alloc(u8, stride + 1);
    defer gpa.free(line);
    var z = flate.Compress.init(&packed_data.writer, window, .zlib, .fastest) catch return error.OutOfMemory;
    for (0..height) |y| {
        const row = rgb[y * stride ..][0..stride];
        // Filter 2 (Up) for all but the first row: cheap, and good on natural pictures.
        line[0] = if (y == 0) 0 else 2;
        if (y == 0) @memcpy(line[1..], row) else {
            const up = rgb[(y - 1) * stride ..][0..stride];
            for (line[1..], row, up) |*o, v, u| o.* = v -% u;
        }
        z.writer.writeAll(line) catch return error.OutOfMemory;
    }
    z.finish() catch return error.OutOfMemory;
    try chunk(out, "IDAT", packed_data.written());
    try chunk(out, "IEND", "");
}

fn chunk(out: *Writer, kind: *const [4]u8, data: []const u8) Writer.Error!void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(kind);
    try out.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

pub fn writeY4mHeader(out: *Writer, pic: decoder.Output, rate_num: u32, rate_den: u32) Writer.Error!void {
    const c = pic.color;
    const space = if (c.mono_chrome)
        (if (c.bit_depth == 8) "mono" else "mono10")
    else if (c.bit_depth == 8) "420jpeg" else "420p10 XYSCSS=420P10";
    try out.print("YUV4MPEG2 W{d} H{d} F{d}:{d} Ip C{s}\n", .{ pic.width, pic.height, rate_num, rate_den, space });
}

pub fn writeY4mFrame(out: *Writer, pic: decoder.Output) Writer.Error!void {
    try out.writeAll("FRAME\n");
    try writePlanes(out, pic);
}

/// Raw planar samples: bytes for 8-bit pictures, 16-bit little endian otherwise.
pub fn writePlanes(out: *Writer, pic: decoder.Output) Writer.Error!void {
    for (pic.planes[0..pic.color.numPlanes()]) |*p| for (0..p.height) |y| {
        if (pic.color.bit_depth == 8) {
            for (p.row(y)) |v| try out.writeByte(@truncate(v));
        } else {
            for (p.row(y)) |v| try out.writeInt(u16, v, .little);
        }
    };
}
