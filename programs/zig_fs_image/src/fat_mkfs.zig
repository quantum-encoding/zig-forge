//! Makes an empty FAT12, FAT16 or FAT32 filesystem.

const std = @import("std");
const device = @import("device.zig");
const f = @import("fat_format.zig");
const wr = @import("bytes.zig").wr;
const ceilDiv = @import("bytes.zig").ceilDiv;

pub const Error = device.Error || error{
    /// The device is too small, or too large, for what was asked.
    BadSize,
    BadOption,
};

pub const Options = struct {
    /// Null: by size, as the specification's tables do.
    kind: ?f.Kind = null,
    sector_size: u32 = 512,
    /// Null: by size.
    cluster_size: ?u32 = null,
    /// Up to eleven characters that a short name may have, and spaces.
    label: []const u8 = "",
    /// Differs from one volume to the next; the time or chance make a good one.
    id: u32,
    now: i64 = f.Time.first,
    /// Sectors before this volume on its disk, for boot code.
    hidden: u32 = 0,
    fats: u8 = 2,
    /// Entries of the root directory of FAT12 and FAT16. Null: by size.
    root_slots: ?u16 = null,
    media: u8 = 0xf8,
};

const Plan = struct { kind: f.Kind, reserved: u32, fat_sectors: u32, root_sectors: u32, per_cluster: u32, clusters: u32, total: u32 };

fn entriesFit(kind: f.Kind, fat_bytes: u64) u64 {
    return switch (kind) {
        .fat12 => fat_bytes * 2 / 3,
        .fat16 => fat_bytes / 2,
        .fat32 => fat_bytes / 4,
    };
}

fn plan(total: u32, kind: f.Kind, per_cluster: u32, o: Options) ?Plan {
    const ss = o.sector_size;
    const root_sectors: u32 = if (kind == .fat32) 0 else ceilDiv(u32, @as(u32, o.root_slots.?) * f.slot_size, ss);
    const reserved: u32 = if (kind == .fat32) 32 else 1;
    // The smallest FAT that has an entry for every cluster that is left beside it.
    var lo: u64 = 1;
    var hi: u64 = total;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const used = reserved + root_sectors + mid * o.fats;
        const clusters = if (used >= total) 0 else (total - used) / per_cluster;
        if (entriesFit(kind, mid * ss) >= clusters + 2) hi = mid else lo = mid + 1;
    }
    var p: Plan = .{ .kind = kind, .reserved = reserved, .fat_sectors = @intCast(lo), .root_sectors = root_sectors, .per_cluster = per_cluster, .clusters = 0, .total = total };
    // Data starts at a multiple of the cluster size, up to 64 KiB of it.
    const at = reserved + lo * o.fats + root_sectors;
    const unit = @max(1, @min(per_cluster, 65536 / ss));
    const aligned = std.mem.alignForward(u64, at, unit);
    if (aligned < total and (kind == .fat32 or per_cluster > 1)) p.reserved += @intCast(aligned - at);
    const used = p.reserved + lo * o.fats + root_sectors;
    if (used >= total) return null;
    p.clusters = @intCast((total - used) / per_cluster);
    return p;
}

/// Whether readers will take it for what it is. A FAT32 with fewer clusters than the
/// specification wants is common on small boot partitions, and told apart by its FAT size.
fn fits(p: Plan) bool {
    return switch (p.kind) {
        .fat12 => p.clusters >= 1 and p.clusters <= 4084,
        // A little away from the limits, where old drivers disagree.
        .fat16 => p.clusters >= 4085 + 2 and p.clusters <= 65524 - 2 and p.fat_sectors <= 0xffff,
        .fat32 => p.clusters >= 1 and p.clusters <= 0x0fff_fff5,
    };
}

fn choose(size: u64, total: u32, o: Options) Error!Plan {
    const ss = o.sector_size;
    const kind = o.kind orelse if (size < 4100 * 1024) f.Kind.fat12 else if (size < 512 << 20) f.Kind.fat16 else f.Kind.fat32;
    if (o.cluster_size) |cs| {
        if (@popCount(cs) != 1 or cs < ss or cs / ss > 128 or cs > 65536) return error.BadOption;
        const p = plan(total, kind, cs / ss, o) orelse return error.BadSize;
        return if (fits(p)) p else error.BadSize;
    }
    // Microsoft's sizes for FAT32: 4 KiB up to 8 GiB and doubling from there. The others get
    // the smallest that works.
    var cs: u32 = switch (kind) {
        .fat12, .fat16 => ss,
        .fat32 => if (size <= 260 << 20) @as(u32, 512) else if (size <= 8 << 30) 4096 else if (size <= 16 << 30) 8192 else if (size <= 32 << 30) 16384 else 32768,
    };
    cs = @max(cs, ss);
    while (cs <= 65536 and cs / ss <= 128) : (cs *= 2) {
        const p = plan(total, kind, cs / ss, o) orelse break;
        if (fits(p)) return p;
        if (kind != .fat32 and p.clusters < 4085 + 2) break;
    }
    return error.BadSize;
}

/// The whole device becomes the filesystem. Until the boot sector is written, which comes last,
/// it holds none.
pub fn make(dev: device.Device, options: Options) Error!f.Geometry {
    var o = options;
    const ss = o.sector_size;
    if (@popCount(ss) != 1 or ss < 512 or ss > 4096) return error.BadOption;
    if (o.fats == 0 or o.fats > 4 or (o.media != 0xf0 and o.media < 0xf8)) return error.BadOption;
    if (o.root_slots == null) o.root_slots = std.mem.alignForward(u16, if (dev.size < 256 << 10) 64 else if (dev.size < 4100 << 10) 224 else 512, @intCast(ss / f.slot_size));
    if (o.root_slots == 0 or @as(u32, o.root_slots.?) * f.slot_size % ss != 0) return error.BadOption;
    var label: [11]u8 = "NO NAME    ".*;
    if (o.label.len > label.len) return error.BadOption;
    if (o.label.len != 0) {
        @memset(&label, ' ');
        for (o.label, 0..) |c, i| {
            if (c < 0x20 or c > 0x7e or std.mem.indexOfScalar(u8, "\"*+,./:;<=>?[\\]|", c) != null) return error.BadOption;
            label[i] = std.ascii.toUpper(c);
        }
        if (label[0] == ' ') return error.BadOption;
    }
    const total = std.math.cast(u32, dev.size / ss) orelse return error.BadSize;
    const p = try choose(dev.size, total, o);

    var buf: [4096]u8 = undefined;
    const s = buf[0..ss];
    @memset(s, 0);
    try dev.write(0, s);
    try dev.flush();
    const fat_start = @as(u64, p.reserved) * ss;
    const fat_len = @as(u64, p.fat_sectors) * ss;
    const root_at = fat_start + fat_len * o.fats;
    const root_len = if (p.kind == .fat32) @as(u64, p.per_cluster) * ss else @as(u64, p.root_sectors) * ss;
    try dev.zero(ss, root_at + root_len - ss);
    if (o.label.len != 0) {
        s[0..11].* = label;
        s[11] = f.Attr.volume;
        const t: f.Time = .fromUnix(o.now);
        wr(u16, s, 22, t.time);
        wr(u16, s, 24, t.date);
        try dev.write(root_at, s);
    }
    @memset(s, 0);
    switch (p.kind) {
        .fat12 => s[0..3].* = .{ o.media, 0xff, 0xff },
        .fat16 => s[0..4].* = .{ o.media, 0xff, 0xff, 0xff },
        .fat32 => s[0..12].* = .{ o.media, 0xff, 0xff, 0x0f, 0xff, 0xff, 0xff, 0x0f, 0xff, 0xff, 0xff, 0x0f },
    }
    for (0..o.fats) |copy| try dev.write(fat_start + copy * fat_len, s);

    if (p.kind == .fat32) {
        @memset(s, 0);
        wr(u32, s, 0, 0x41615252);
        wr(u32, s, 484, 0x61417272);
        wr(u32, s, 488, p.clusters - 1);
        wr(u32, s, 492, 3);
        wr(u32, s, 508, 0xaa550000);
        try dev.write(ss, s);
        try dev.write(7 * ss, s);
        // The third of the boot sectors, which has nothing but its signature.
        @memset(s, 0);
        s[510..512].* = .{ 0x55, 0xaa };
        try dev.write(2 * ss, s);
        try dev.write(8 * ss, s);
    }

    @memset(s, 0);
    const ext: usize = if (p.kind == .fat32) 64 else 36;
    s[0..3].* = .{ 0xeb, @intCast(ext + 26 - 2), 0x90 };
    s[3..11].* = "ZFSIMAGE".*;
    wr(u16, s, 11, @intCast(ss));
    s[13] = @intCast(p.per_cluster);
    wr(u16, s, 14, @intCast(p.reserved));
    s[16] = o.fats;
    if (p.kind != .fat32) wr(u16, s, 17, o.root_slots.?);
    if (p.total < 65536 and p.kind != .fat32) wr(u16, s, 19, @intCast(p.total)) else wr(u32, s, 32, p.total);
    s[21] = o.media;
    if (p.kind != .fat32) wr(u16, s, 22, @intCast(p.fat_sectors));
    wr(u16, s, 24, 63);
    wr(u16, s, 26, 255);
    wr(u32, s, 28, o.hidden);
    if (p.kind == .fat32) {
        wr(u32, s, 36, p.fat_sectors);
        wr(u32, s, 44, 2);
        wr(u16, s, 48, 1);
        wr(u16, s, 50, 6);
    }
    s[ext] = if (o.media == 0xf8) 0x80 else 0;
    s[ext + 2] = 0x29;
    wr(u32, s, ext + 3, o.id);
    s[ext + 7 ..][0..11].* = label;
    s[ext + 18 ..][0..8].* = switch (p.kind) {
        .fat12 => "FAT12   ",
        .fat16 => "FAT16   ",
        .fat32 => "FAT32   ",
    }.*;
    // It cannot be booted from: stop the processor.
    s[ext + 26 ..][0..4].* = .{ 0xfa, 0xf4, 0xeb, 0xfd };
    s[510..512].* = .{ 0x55, 0xaa };
    if (p.kind == .fat32) try dev.write(6 * ss, s);
    try dev.flush();
    try dev.write(0, s);
    try dev.flush();
    return f.Geometry.read(dev) catch |e| switch (e) {
        error.NotFat => error.BadSize,
        else => |x| x,
    };
}
