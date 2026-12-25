//! Makes an empty exFAT filesystem.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("exfat_format.zig");
const wr = @import("bytes.zig").wr;
const ceilDiv = @import("bytes.zig").ceilDiv;

const upcase = @embedFile("upcase.bin");

pub const Error = device.Error || names.Error || error{
    /// The device is too small, or too large, for what was asked.
    BadSize,
    BadOption,
};

pub const Options = struct {
    sector_size: u32 = 512,
    /// Null: by size, 4 KiB to 128 KiB.
    cluster_size: ?u32 = null,
    /// Up to eleven UTF-16 units.
    label: []const u8 = "",
    /// Differs from one volume to the next; the time or chance make a good one.
    id: u32,
    /// Nothing in an empty volume has a time.
    now: i64 = 0,
    /// Sectors before this volume on its disk, for boot code.
    hidden: u64 = 0,
};

const Boot = struct {
    dev: device.Device,
    ss: u32,
    first: [512]u8,
    sum: u32 = 0,

    /// Sector `i` of the twelve.
    fn sector(b: *const Boot, i: usize, out: []u8) void {
        @memset(out, 0);
        switch (i) {
            0 => out[0..512].* = b.first,
            1...8 => wr(u32, out, out.len - 4, 0xaa550000),
            11 => for (0..out.len / 4) |k| wr(u32, out, k * 4, b.sum),
            else => {},
        }
    }
    fn write(b: *const Boot, base: u64, from: usize, to: usize) device.Error!void {
        var buf: [4096]u8 = undefined;
        for (from..to) |i| {
            b.sector(i, buf[0..b.ss]);
            try b.dev.write((base + i) * b.ss, buf[0..b.ss]);
        }
    }
};

/// The whole device becomes the filesystem. Until the boot sector is written, which comes last,
/// it holds none.
pub fn make(dev: device.Device, o: Options) Error!f.Geometry {
    const ss = o.sector_size;
    if (@popCount(ss) != 1 or ss < 512 or ss > 4096) return error.BadOption;
    // Section 3.1.6: at least 1 MiB.
    if (dev.size < 1 << 20) return error.BadSize;
    const cs = o.cluster_size orelse if (dev.size <= 256 << 20) @max(ss, 4096) else if (dev.size <= 32 << 30) @as(u32, 32 << 10) else 128 << 10;
    if (@popCount(cs) != 1 or cs < ss or cs > 32 << 20) return error.BadOption;
    var label: names.Units = .{};
    if (o.label.len != 0) label = try names.Units.from(o.label);
    if (label.len > 11) return error.BadOption;

    const total = dev.size / ss;
    // The FAT and the clusters begin where the blocks of flash memory do.
    const unit: u64 = if (dev.size >= 64 << 20) 1 << 20 else @max(4096, @min(cs, 64 << 10));
    const fat_at = std.mem.alignForward(u64, 24 * @as(u64, ss), unit);
    const most = @min(dev.size / cs, 0xffff_fff5);
    const fat_len = std.mem.alignForward(u64, (most + 2) * 4, ss);
    const heap_at = std.mem.alignForward(u64, fat_at + fat_len, unit);
    if (heap_at >= total * ss) return error.BadSize;
    const clusters: u32 = @intCast(@min((total * ss - heap_at) / cs, 0xffff_fff5));
    if (heap_at / ss > 0xffff_ffff) return error.BadSize;

    const map_len = (@as(u64, clusters) + 7) / 8;
    const map_clusters: u32 = @intCast(ceilDiv(u64, map_len, cs));
    const upcase_first = 2 + map_clusters;
    const upcase_clusters: u32 = @intCast(ceilDiv(usize, upcase.len, cs));
    const root = upcase_first + upcase_clusters;
    if (@as(u64, root) - 2 >= clusters) return error.BadSize;

    var boot: Boot = .{ .dev = dev, .ss = ss, .first = @splat(0) };
    const s = &boot.first;
    s[0..11].* = "\xeb\x76\x90EXFAT   ".*;
    wr(u64, s, 64, o.hidden);
    wr(u64, s, 72, total);
    wr(u32, s, 80, @intCast(fat_at / ss));
    wr(u32, s, 84, @intCast(fat_len / ss));
    wr(u32, s, 88, @intCast(heap_at / ss));
    wr(u32, s, 92, clusters);
    wr(u32, s, 96, root);
    wr(u32, s, 100, o.id);
    wr(u16, s, 104, 0x0100);
    s[108] = @ctz(ss);
    s[109] = @ctz(cs / ss);
    s[110] = 1;
    s[111] = 0x80;
    s[112] = @intCast(@as(u64, root - 1) * 100 / clusters);
    // It cannot be booted from: stop the processor.
    @memset(s[120..510], 0xf4);
    s[510..512].* = .{ 0x55, 0xaa };
    var buf: [4096]u8 = undefined;
    const b = buf[0..ss];
    for (0..11) |i| {
        boot.sector(i, b);
        boot.sum = f.bootSum(boot.sum, b, i == 0);
    }

    try dev.zero(0, ss);
    try dev.zero(12 * ss, ss);
    try dev.flush();

    try dev.zero(fat_at, fat_len);
    var n: u32 = 0;
    @memset(b, 0);
    while (n <= root) : (n += 1) {
        const last = n == upcase_first - 1 or n == root - 1 or n == root;
        wr(u32, b, n % (ss / 4) * 4, if (n == 0) 0xffff_fff8 else if (n == 1 or last) f.eoc else n + 1);
        if (n % (ss / 4) == ss / 4 - 1 or n == root) {
            try dev.write(fat_at + @as(u64, n / (ss / 4)) * ss, b);
            @memset(b, 0);
        }
    }

    try dev.zero(heap_at, @as(u64, root - 1) * cs);
    const used = root - 1;
    var at: u32 = 0;
    while (at < used) : (at += ss * 8) {
        @memset(b, 0);
        for (at..@min(used, at + ss * 8)) |i| b[(i - at) / 8] |= @as(u8, 1) << @intCast(i % 8);
        try dev.write(heap_at + at / 8, b);
    }

    const upcase_at = heap_at + @as(u64, map_clusters) * cs;
    var done: usize = 0;
    while (done < upcase.len) : (done += ss) {
        const part = upcase[done..@min(upcase.len, done + ss)];
        @memset(b, 0);
        @memcpy(b[0..part.len], part);
        try dev.write(upcase_at + done, b);
    }

    @memset(b, 0);
    // Without a label the entry is there and not in use.
    b[0] = if (label.len != 0) f.Type.label else f.Type.label & ~@as(u8, f.Type.in_use);
    b[1] = @intCast(label.len);
    for (label.slice(), 0..) |c, i| wr(u16, b, 2 + i * 2, c);
    b[32] = f.Type.bitmap;
    wr(u32, b, 32 + 20, 2);
    wr(u64, b, 32 + 24, map_len);
    b[64] = f.Type.upcase;
    wr(u32, b, 64 + 4, f.tableSum(0, upcase));
    wr(u32, b, 64 + 20, upcase_first);
    wr(u64, b, 64 + 24, upcase.len);
    try dev.write(heap_at + @as(u64, root - 2) * cs, b);
    try dev.flush();

    try boot.write(12, 0, 12);
    try boot.write(0, 1, 12);
    try dev.flush();
    try boot.write(0, 0, 1);
    try dev.flush();
    return f.Geometry.read(dev) catch |e| switch (e) {
        error.NotExfat => error.BadSize,
        else => |x| x,
    };
}
