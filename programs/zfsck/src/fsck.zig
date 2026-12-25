//! Running the checker to the end: find a usable superblock, replay the journal if asked,
//! and repeat the check on the overlay until nothing more is found.

const std = @import("std");
const f = @import("format.zig");
const dev = @import("device.zig");
const jnl = @import("journal.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const problem = @import("problem.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Seconds since 1970; 0 if there is no clock.
    now: u32 = 0,
    /// Use this backup superblock (a block number) instead of the primary.
    super_block: ?u64 = null,
    /// Block size to go with it; 0 tries them all.
    block_size: u32 = 0,
    /// Replay the journal into the overlay before looking. Without it the filesystem is
    /// judged as it lies on the disk, which is what `e2fsck -n` does.
    replay: bool = false,
    want_lost_found: bool = false,
    /// Keep going until a run finds nothing (a repair), or stop after one complete run.
    until_clean: bool = false,
};

pub const Error = check.Error || reader.OpenError || jnl.Error || error{
    /// Runs kept finding new damage, or damage that could not be fixed.
    NotConverging,
};

pub const Result = struct {
    /// Counts from the filesystem as it now stands in the overlay.
    inodes_used: u64 = 0,
    inodes: u64 = 0,
    blocks_used: u64 = 0,
    blocks: u64 = 0,
    /// Nothing is left to fix in the overlay. Only meaningful with `until_clean`.
    clean: bool = false,
    replayed: ?jnl.Replay = null,
    runs: u32 = 0,
};

/// Restarts are normal (a relocated table, a separated block, an uninitialised group that is
/// not); endless ones are not.
const max_runs = 24;

pub fn run(gpa: Allocator, overlay: *dev.Overlay, opt: Options, log: *problem.Log) Error!Result {
    const d = overlay.device();
    var res: Result = .{};
    var fs = try openAny(gpa, d, opt, log);
    defer fs.deinit();
    if (opt.replay and fs.geo.hasIncompat(f.Incompat.recover) and fs.geo.hasCompat(f.Compat.has_journal)) {
        if (jnl.replay(&fs)) |r| {
            res.replayed = r;
            if (r.corrupt) try log.add(.{ .kind = .journal_corrupt });
            const again = try openAny(gpa, d, .{ .now = opt.now }, log);
            fs.deinit();
            fs = again;
        } else |e| switch (e) {
            // Pass 0 reports and repairs these.
            error.BadInode, error.BadSuper => {},
            else => return e,
        }
    }
    while (res.runs < max_runs) {
        res.runs += 1;
        const before = log.damage;
        var c: check.Checker = try .init(gpa, &fs, .{ .now = opt.now, .want_lost_found = opt.want_lost_found }, log);
        defer c.deinit();
        if (c.run()) |_| {
            res.inodes = fs.geo.inodes_count;
            res.inodes_used = c.inode_used.count(1, res.inodes + 1);
            res.blocks = fs.geo.blocks_count;
            res.blocks_used = res.blocks - fs.sb.freeBlocks();
            if (log.damage == before) {
                res.clean = true;
                if (opt.until_clean) try settle(&fs, opt.now, log.damage != 0 or res.replayed != null);
                return res;
            }
            if (!opt.until_clean) return res;
        } else |e| if (e != error.Restart) return e;
        // The next run reads everything again, geometry included.
        const again = try reader.Fs.open(gpa, d, .{ .ignore_super_csum = true });
        fs.deinit();
        fs = again;
    }
    if (opt.until_clean) return res;
    return error.NotConverging;
}

/// Record in the superblock that the filesystem was checked and is sound. Leaves a filesystem
/// that needed nothing alone, so checking a clean one writes nothing.
fn settle(fs: *reader.Fs, now: u32, repaired: bool) Error!void {
    const sb = &fs.sb;
    const S = f.S;
    const state = sb.get(u16, S.state);
    const sound = state & f.state_valid != 0 and state & f.state_error == 0;
    if (sound and !repaired) return;
    sb.set(u16, S.state, (state | f.state_valid) & ~f.state_error);
    @memset(sb.raw[S.error_count..0x200], 0);
    sb.set(u16, S.mnt_count, 0);
    if (now != 0) {
        sb.set(u32, S.lastcheck, now);
        sb.set(u32, S.wtime, now);
    }
    try check.writeSupers(fs, false);
}

/// Open with the primary superblock, or the first backup that makes sense.
fn openAny(gpa: Allocator, d: dev.Device, opt: Options, log: *problem.Log) Error!reader.Fs {
    if (opt.super_block == null) {
        const first = reader.Fs.open(gpa, d, .{ .ignore_super_csum = true });
        if (first) |ok| {
            // A wrong checksum over plausible fields: prefer a backup that verifies.
            var fs = ok;
            if (fs.sb.checksumOk()) return fs;
            if (try openBackup(gpa, d, opt, log, fs.geo.block_size)) |b| {
                fs.deinit();
                return b;
            }
            return fs;
        } else |e| switch (e) {
            error.OutOfMemory, error.InputOutput, error.UnsupportedFeature, error.JournalDevice => return e,
            else => return try openBackup(gpa, d, opt, log, 0) orelse e,
        }
    }
    return try openBackup(gpa, d, opt, log, opt.block_size) orelse error.BadMagic;
}

fn openBackup(gpa: Allocator, d: dev.Device, opt: Options, log: *problem.Log, block_size: u32) Error!?reader.Fs {
    var log_bs: u5 = 10;
    while (log_bs <= 16) : (log_bs += 1) {
        const bs = @as(u32, 1) << log_bs;
        if (block_size != 0 and bs != block_size) continue;
        if (opt.block_size != 0 and bs != opt.block_size) continue;
        // Groups of 8 * block size blocks are the only size mkfs makes unless told otherwise.
        for ([_]u32{ 1, 3, 5, 7 }) |g| {
            const blk = opt.super_block orelse @as(u64, g) * 8 * bs + @intFromBool(bs == 1024);
            const at = std.math.mul(u64, blk, bs) catch return null;
            if (at + f.super_size <= d.size) {
                if (reader.Fs.open(gpa, d, .{ .super_at = at })) |ok| {
                    var fs = ok;
                    if (fs.geo.block_size == bs) {
                        try log.add(.{ .kind = .super_from_backup, .block = blk });
                        check.writeSupers(&fs, false) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {},
                        };
                        return fs;
                    }
                    fs.deinit();
                } else |e| if (e == error.OutOfMemory or e == error.InputOutput) return e;
            }
            if (opt.super_block != null) break;
        }
    }
    return null;
}
