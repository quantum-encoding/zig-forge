//! Multiple mount protection: a block in which whoever uses the filesystem counts, so that
//! another machine on the same storage can see that it is in use.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const dev = @import("device.zig");
const crc = @import("crc.zig");
const rd = bytes.rd;
const wr = bytes.wr;
const S = f.S;

const magic: u32 = 0x004d4d50;
const seq_clean: u32 = 0xff4d4d50;
/// The largest count; above it are only `seq_clean` and the mark of a running e2fsck.
const seq_max: u32 = 0xe24d4d4f;
const min_interval = 5;
const max_interval = 300;

const M = struct {
    const seq = 4;
    const check_interval = 0x70;
    const checksum = 1020;
};

pub const State = union(enum) {
    /// Nobody uses it, or it is not protected.
    free,
    /// A checker is at work, or was killed; or the mark is one this code does not know.
    held,
    /// It is mounted, or was when the machine stopped. In use if `state` gives another
    /// `seq` after `wait` seconds.
    counting: struct { seq: u32, wait: u32 },
};

/// Judge from the superblock and its block. Damage counts as free: the check repairs it.
pub fn state(d: dev.Device) dev.Error!State {
    if (d.size < f.super_offset + f.super_size) return .free;
    var sb: f.Super = undefined;
    try d.read(f.super_offset, &sb.raw);
    return stateBy(&sb, d);
}

/// The same with a superblock from elsewhere. If the one on the device was unusable, a check
/// that went by a backup has to ask again before anything is written.
pub fn stateBy(sb: *const f.Super, d: dev.Device) dev.Error!State {
    const geo = f.Geometry.parse(&sb.raw) catch return .free;
    if (!geo.hasIncompat(f.Incompat.mmp)) return .free;
    const at = place(&geo, sb) orelse return .free;
    var raw: [f.super_size]u8 = undefined;
    d.read(at, &raw) catch |e| return if (e == error.OutOfBounds) .free else e;
    if (!sound(&geo, sb.csumSeed(), &raw)) return .free;
    const seq = rd(u32, &raw, M.seq);
    if (seq == seq_clean) return .free;
    if (seq > seq_max) return .held;
    const interval = @max(min_interval, rd(u16, &raw, M.check_interval), sb.get(u16, S.mmp_interval));
    const n: u32 = @min(interval, max_interval);
    return .{ .counting = .{ .seq = seq, .wait = @min(2 * n + 1, n + 60) } };
}

/// The byte address of the block, if it can be right.
pub fn place(geo: *const f.Geometry, sb: *const f.Super) ?u64 {
    const b = sb.get(u64, S.mmp_block);
    return if (b <= geo.first_data_block or b >= geo.blocks_count) null else b << geo.log_block_size;
}

pub fn sound(geo: *const f.Geometry, seed: u32, raw: *const [f.super_size]u8) bool {
    return rd(u32, raw, 0) == magic and
        (!geo.metadataCsum() or rd(u32, raw, M.checksum) == crc.crc32c(seed, raw[0..M.checksum]));
}

/// A block that says nobody uses the filesystem.
pub fn reset(geo: *const f.Geometry, sb: *const f.Super, now: u32, raw: *[f.super_size]u8) void {
    @memset(raw, 0);
    wr(u32, raw, 0, magic);
    wr(u32, raw, M.seq, seq_clean);
    wr(u64, raw, 8, now);
    wr(u16, raw, M.check_interval, @max(min_interval, sb.get(u16, S.mmp_interval)));
    if (geo.metadataCsum()) wr(u32, raw, M.checksum, crc.crc32c(sb.csumSeed(), raw[0..M.checksum]));
}
