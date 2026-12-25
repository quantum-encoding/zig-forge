//! Writing a repair to the device, so that it can be taken back.
//!
//! The order is the whole point:
//!
//!  1. The old contents of everything about to change go to the undo store, then a flush,
//!     then its header, then a flush. Only a store with a valid header counts, so one cut
//!     short is recognised, and at that moment the device is still untouched.
//!  2. The superblock is written back marked as having errors, then a flush: from here until
//!     the end, nothing should take the filesystem for a sound one.
//!  3. The changes, then a flush.
//!  4. If a journal was replayed, its superblock, which says so, then a flush. Until then a
//!     fresh repair replays the log again.
//!  5. The repaired superblock, then a flush.
//!
//! Stopped anywhere, the device holds some mix of old and new sectors; `undo` puts back the
//! old ones exactly, and a fresh repair starts from whatever is there.

const std = @import("std");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const f = @import("format.zig");
const rd = bytes.rd;
const wr = bytes.wr;
const unit = dev.Overlay.unit;
const S = f.S;

pub const Error = dev.Error || error{
    /// The undo store is too small, or not empty.
    BadStore,
    /// Not an undo store, or one that was never finished (the device was then not touched).
    NoUndo,
    /// The undo store is damaged.
    CorruptUndo,
    /// The undo store belongs to a device of another size.
    WrongDevice,
    /// The device changed after the repair, so putting old sectors back would mix two states.
    DeviceChanged,
};

/// Store layout, little-endian: a 1024-byte header, then one record per changed piece.
///
///     header: magic[8] version:u32 unit:u32 device_size:u64 records:u64 records_crc:u32 header_crc:u32
///     record: index:u64 new_crc[2]:u32 pad:u64 old[1024]
const magic = "ZFSCKUND";
const version = 1;
const header_size = 1024;
const record_size = 24 + unit;
const sector = 512;

pub fn storeSize(pieces: usize) u64 {
    return header_size + @as(u64, pieces) * record_size;
}

const super_piece = f.super_offset / unit;

/// The pieces a repair will write: those that changed, and the superblock's, which is always
/// rewritten. Empty if nothing changed. Caller frees.
pub fn plan(gpa: std.mem.Allocator, overlay: *dev.Overlay) dev.Error![]u64 {
    const changed = try overlay.changed(gpa);
    if (changed.len == 0 or std.mem.indexOfScalar(u64, changed, super_piece) != null) return changed;
    defer gpa.free(changed);
    // Touching it brings it into the overlay unmodified.
    var super: [unit]u8 = undefined;
    const d = overlay.device();
    try d.read(super_piece * unit, &super);
    try d.write(super_piece * unit, &super);
    const out = try gpa.alloc(u64, changed.len + 1);
    @memcpy(out[1..], changed);
    out[0] = super_piece;
    std.mem.sort(u64, out, {}, std.sort.asc(u64));
    return out;
}

/// Copy what `overlay` changed to its base device, saving the old contents in `store` first.
/// `pieces` comes from `plan`; `store` must be at least `storeSize` long.
pub fn apply(overlay: *dev.Overlay, pieces: []const u64, store: dev.Device) Error!void {
    if (pieces.len == 0) return;
    if (store.size < storeSize(pieces.len)) return error.BadStore;
    const base = overlay.base;
    var rec: [record_size]u8 = undefined;
    var sum: u32 = ~@as(u32, 0);
    // A stale header from an earlier use must not vouch for new records.
    var header: [header_size]u8 = @splat(0);
    try store.write(0, &header);
    try store.flush();
    for (pieces, 0..) |index, i| {
        const len = overlay.pieceLen(index);
        const new = overlay.pieces.get(index) orelse return error.BadStore;
        @memset(&rec, 0);
        wr(u64, &rec, 0, index);
        wr(u32, &rec, 8, crc.crc32c(~@as(u32, 0), new[0..@min(len, sector)]));
        wr(u32, &rec, 12, crc.crc32c(~@as(u32, 0), new[@min(len, sector)..len]));
        try base.read(index * unit, rec[24..][0..len]);
        sum = crc.crc32c(sum, &rec);
        try store.write(header_size + @as(u64, i) * record_size, &rec);
    }
    try store.flush();
    @memcpy(header[0..8], magic);
    wr(u32, &header, 8, version);
    wr(u32, &header, 12, unit);
    wr(u64, &header, 16, base.size);
    wr(u64, &header, 24, pieces.len);
    wr(u32, &header, 32, sum);
    wr(u32, &header, 36, crc.crc32c(~@as(u32, 0), header[0..36]));
    try store.write(0, &header);
    try store.flush();

    try markBroken(base);
    for (pieces) |index| {
        if (index == super_piece or index == overlay.late) continue;
        try base.write(index * unit, overlay.pieces.get(index).?[0..overlay.pieceLen(index)]);
    }
    try base.flush();
    if (overlay.late) |index| if (std.mem.indexOfScalar(u64, pieces, index) != null) {
        try base.write(index * unit, overlay.pieces.get(index).?[0..overlay.pieceLen(index)]);
        try base.flush();
    };
    // Always written, changed or not: it was marked above.
    var super: [unit]u8 = undefined;
    try overlay.device().read(super_piece * unit, &super);
    try base.write(super_piece * unit, &super);
    try base.flush();
}

/// Say in the superblock that the filesystem has errors, if there is one there to say it.
fn markBroken(base: dev.Device) Error!void {
    var sb: f.Super = undefined;
    try base.read(f.super_offset, &sb.raw);
    if (sb.get(u16, S.magic_off) != f.magic) return;
    const trusted = sb.checksumOk();
    sb.set(u16, S.state, (sb.get(u16, S.state) & ~f.state_valid) | f.state_error);
    if (trusted) sb.seal();
    try base.write(f.super_offset, &sb.raw);
    try base.flush();
}

pub const Undone = struct { records: u64 };

/// Put back everything `apply` overwrote. Unless `force`, first make sure that every sector
/// still holds either its old or its repaired contents.
pub fn undo(base: dev.Device, store: dev.Device, force: bool) Error!Undone {
    var header: [header_size]u8 = undefined;
    store.read(0, &header) catch |e| return if (e == error.OutOfBounds) error.NoUndo else e;
    if (!std.mem.eql(u8, header[0..8], magic) or rd(u32, &header, 36) != crc.crc32c(~@as(u32, 0), header[0..36]))
        return error.NoUndo;
    if (rd(u32, &header, 8) != version or rd(u32, &header, 12) != unit) return error.CorruptUndo;
    if (rd(u64, &header, 16) != base.size) return error.WrongDevice;
    const count = rd(u64, &header, 24);
    if (count > (store.size - header_size) / record_size) return error.CorruptUndo;
    var rec: [record_size]u8 = undefined;
    var now: [unit]u8 = undefined;
    var sum: u32 = ~@as(u32, 0);
    // Everything is checked before anything is written.
    for (0..count) |i| {
        try store.read(header_size + @as(u64, i) * record_size, &rec);
        sum = crc.crc32c(sum, &rec);
        const at = try place(&rec, base.size);
        if (force or at / unit == super_piece) continue; // the superblock had a third state
        const len: usize = @intCast(@min(unit, base.size - at));
        try base.read(at, now[0..len]);
        for (0..2) |half| {
            const a = @min(len, half * sector);
            const b = @min(len, (half + 1) * sector);
            const is_old = std.mem.eql(u8, now[a..b], rec[24 + a .. 24 + b]);
            if (!is_old and rd(u32, &rec, 8 + 4 * half) != crc.crc32c(~@as(u32, 0), now[a..b])) return error.DeviceChanged;
        }
    }
    if (sum != rd(u32, &header, 32)) return error.CorruptUndo;
    for (0..count) |i| {
        try store.read(header_size + @as(u64, i) * record_size, &rec);
        const at = try place(&rec, base.size);
        const len: usize = @intCast(@min(unit, base.size - at));
        try base.write(at, rec[24..][0..len]);
    }
    try base.flush();
    return .{ .records = count };
}

fn place(rec: *const [record_size]u8, size: u64) error{CorruptUndo}!u64 {
    const at = std.math.mul(u64, rd(u64, rec, 0), unit) catch return error.CorruptUndo;
    return if (at < size) at else error.CorruptUndo;
}
