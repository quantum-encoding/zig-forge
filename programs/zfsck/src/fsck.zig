//! Running the checker to the end: find a usable superblock, replay the journal if asked,
//! and repeat the check on the overlay until nothing more is found.

const std = @import("std");
const f = @import("format.zig");
const dev = @import("device.zig");
const jnl = @import("journal.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const problem = @import("problem.zig");
const locate = @import("locate.zig");
const fast_commit = @import("fast_commit.zig");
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
    /// Files whose size was not brought up to date before the power went keep their size, and
    /// the blocks past it are freed. Without it, or if that may not be what happened, the size
    /// grows to cover the blocks, as in e2fsck.
    free_past_end: bool = false,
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
    // A repair that ignores what it does not know destroys it.
    if (!fs.geo.understood()) return error.UnsupportedFeature;
    // The only encoding there is for names that ignore case: UTF-8 12.1.
    if (fs.geo.hasIncompat(f.Incompat.casefold) and fs.sb.get(u16, f.S.encoding) != 1) return error.UnsupportedFeature;
    if (opt.replay and fs.geo.hasCompat(f.Compat.has_journal)) {
        var c: check.Checker = try .init(gpa, &fs, .{ .now = opt.now }, log);
        defer c.deinit();
        try c.beforeJournal();
    }
    try jnl.supported(&fs);
    const pending = if (opt.replay) try jnl.prepare(&fs, log) else false;
    var behind = false;
    if (opt.replay and fs.geo.hasCompat(f.Compat.has_journal) and (pending or fs.geo.hasIncompat(f.Incompat.recover))) {
        if (pending and !fs.geo.hasIncompat(f.Incompat.recover)) try log.add(.{ .kind = .journal_flag_clear });
        if (jnl.replay(&fs)) |r| {
            defer gpa.free(r.fast_ops);
            res.replayed = r;
            res.replayed.?.fast_ops = &.{};
            overlay.late = r.super_at / dev.Overlay.unit;
            if (r.corrupt) try log.add(.{ .kind = .journal_corrupt });
            const again = try openAny(gpa, d, .{ .now = opt.now }, log);
            fs.deinit();
            fs = again;
            if (r.fast_ops.len != 0) {
                if (!try fast_commit.replay(&fs, opt.now, r.fast_ops)) try log.add(.{ .kind = .journal_corrupt });
                behind = true;
            }
        } else |e| switch (e) {
            // Pass 0 reports and repairs these.
            error.BadInode, error.BadSuper => {},
            else => return e,
        }
    }
    var cut: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer cut.deinit(gpa);
    while (res.runs < max_runs) {
        res.runs += 1;
        const before = log.damage;
        overlay.altered = false;
        var c: check.Checker = try .init(gpa, &fs, .{ .now = opt.now, .want_lost_found = opt.want_lost_found, .quiet_counts = behind, .cut = if (opt.free_past_end) &cut else null }, log);
        defer c.deinit();
        const outcome = c.run();
        if (c.gave_up) return res;
        if (outcome) |_| {
            behind = false;
            res.inodes = fs.geo.inodes_count;
            res.inodes_used = c.inode_used.count(1, res.inodes + 1);
            res.blocks = fs.geo.blocks_count;
            res.blocks_used = res.blocks - fs.sb.freeBlocks();
            // What is only worth a note is written too, and may bring up something else.
            if (log.damage == before and !(opt.until_clean and overlay.altered)) {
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
            errdefer fs.deinit();
            // Plausible fields can still be wrong ones, with or without a checksum.
            if (!fs.sb.checksumOk() or try backupIsBetter(gpa, d, opt, &fs)) {
                if (try openBackup(gpa, d, opt, log, 0)) |b| {
                    fs.deinit();
                    return b;
                }
            }
            if (try deduce(&fs)) {
                try log.add(.{ .kind = .super_layout });
                fs.sb.seal();
                try d.write(f.super_offset, &fs.sb.raw);
            }
            return fs;
        } else |e| switch (e) {
            error.OutOfMemory, error.InputOutput => return e,
            error.UnsupportedFeature, error.JournalDevice => {
                // Believe that only if nothing says the superblock is damaged.
                var sb: f.Super = undefined;
                try d.read(f.super_offset, &sb.raw);
                if (sb.checksumOk()) return e;
                return try openBackup(gpa, d, opt, log, 0) orelse e;
            },
            error.BadInodesPerGroup => return try openBackup(gpa, d, opt, log, 0) orelse try openRecounted(gpa, d, log) orelse e,
            else => return try openBackup(gpa, d, opt, log, 0) orelse e,
        }
    }
    return try openBackup(gpa, d, opt, log, opt.block_size) orelse error.BadMagic;
}

fn deduce(fs: *reader.Fs) Error!bool {
    return locate.deduce(fs) catch |e| switch (e) {
        error.OutOfMemory, error.InputOutput => e,
        else => false,
    };
}

/// Whether a backup describes another layout than the primary, and more is found with it.
fn backupIsBetter(gpa: Allocator, d: dev.Device, opt: Options, fs: *const reader.Fs) Error!bool {
    var quiet: problem.Log = .{ .gpa = gpa };
    defer quiet.deinit();
    var shadow: dev.Overlay = .init(gpa, d);
    defer shadow.deinit();
    var b = try openNearby(gpa, shadow.device(), opt, &quiet, fs) orelse return false;
    defer b.deinit();
    const x = &fs.geo;
    const y = &b.geo;
    const I = f.Incompat;
    const R = f.RoCompat;
    const layout = I.@"64bit" | I.meta_bg | I.extents | I.filetype;
    const ro_layout = R.sparse_super | R.bigalloc | R.metadata_csum | R.gdt_csum;
    const same = x.block_size == y.block_size and x.inode_size == y.inode_size and x.desc_size == y.desc_size and
        x.blocks_per_group == y.blocks_per_group and x.inodes_per_group == y.inodes_per_group and
        x.reserved_gdt == y.reserved_gdt and (x.incompat ^ y.incompat) & layout == 0 and (x.ro_compat ^ y.ro_compat) & ro_layout == 0;
    if (same) return false;
    const here = try locate.evidence(fs);
    const there = try locate.evidence(&b);
    // Between equals, one that contradicts itself is the damaged one.
    const inodes = fs.sb.get(u32, f.S.inodes_count);
    return there > here or (there == here and inodes != x.inodes_count and inodes == y.inodes_count);
}

/// Without a backup: the inodes per group that the total asks for, if the root is found with it.
fn openRecounted(gpa: Allocator, d: dev.Device, log: *problem.Log) Error!?reader.Fs {
    var sb: f.Super = undefined;
    try d.read(f.super_offset, &sb.raw);
    const was = sb;
    const per_group = sb.get(u32, f.S.blocks_per_group);
    const first = sb.get(u32, f.S.first_data_block);
    var blocks: u64 = sb.get(u32, f.S.blocks_count_lo);
    if (sb.get(u32, f.S.incompat) & f.Incompat.@"64bit" != 0) blocks |= @as(u64, sb.get(u32, f.S.blocks_count_hi)) << 32;
    if (per_group == 0 or blocks <= first) return null;
    const groups = std.math.divCeil(u64, blocks - first, per_group) catch return null;
    const inodes = sb.get(u32, f.S.inodes_count);
    if (inodes % groups != 0) return null;
    sb.set(u32, f.S.inodes_per_group, @intCast(inodes / groups));
    sb.seal();
    try d.write(f.super_offset, &sb.raw);
    if (reader.Fs.open(gpa, d, .{ .ignore_super_csum = true })) |ok| {
        var fs = ok;
        errdefer fs.deinit();
        if (try locate.rootFound(&fs)) {
            try log.add(.{ .kind = .super_layout });
            return fs;
        }
        fs.deinit();
    } else |e| if (e == error.OutOfMemory or e == error.InputOutput) return e;
    try d.write(f.super_offset, &was.raw);
    return null;
}

/// A backup where one should be; unlike `openBackup`, without searching the whole device.
fn openNearby(gpa: Allocator, d: dev.Device, opt: Options, log: *problem.Log, fs: *const reader.Fs) Error!?reader.Fs {
    const bs = fs.geo.block_size;
    for ([_]u64{ fs.geo.blocks_per_group, 8 * @as(u64, bs) }) |size| for ([_]u64{ 1, 3, 5, 7 }) |g| {
        if (try tryBackup(gpa, d, log, g * size + fs.geo.first_data_block, bs)) |b| return b;
    };
    // None there: either there are none, or that is what is wrong.
    return if (try locate.rootFound(fs)) null else openBackup(gpa, d, opt, log, 0);
}

fn openBackup(gpa: Allocator, d: dev.Device, opt: Options, log: *problem.Log, block_size: u32) Error!?reader.Fs {
    const wanted = if (opt.block_size != 0) opt.block_size else block_size;
    var log_bs: u5 = 10;
    while (log_bs <= 16) : (log_bs += 1) {
        const bs = @as(u32, 1) << log_bs;
        if (wanted != 0 and bs != wanted) continue;
        if (opt.super_block) |blk| {
            if (try tryBackup(gpa, d, log, blk, bs)) |fs| return fs;
            continue;
        }
        // Groups of 8 * block size blocks are the only size mkfs makes unless told otherwise.
        for ([_]u32{ 1, 3, 5, 7 }) |g| {
            if (try tryBackup(gpa, d, log, @as(u64, g) * 8 * bs + @intFromBool(bs == 1024), bs)) |fs| return fs;
        }
    }
    if (opt.super_block != null) return null;
    // Another group size: look for the copies themselves.
    log_bs = 10;
    while (log_bs <= 16) : (log_bs += 1) {
        const bs = @as(u32, 1) << log_bs;
        if (wanted != 0 and bs != wanted) continue;
        var blk: u64 = 2;
        while (blk < search_blocks and (blk << log_bs) + f.super_size <= d.size) : (blk += 1) {
            var mark: [2]u8 = undefined;
            try d.read((blk << log_bs) + f.S.magic_off, &mark);
            if (std.mem.readInt(u16, &mark, .little) != f.magic) continue;
            if (try tryBackup(gpa, d, log, blk, bs)) |fs| return fs;
        }
    }
    return null;
}

/// Blocks searched for a backup superblock, for each block size.
const search_blocks = 1 << 17;

/// Open with the superblock copy at `blk`, and make it the primary, if it is one: a copy that
/// says itself that it belongs there.
fn tryBackup(gpa: Allocator, d: dev.Device, log: *problem.Log, blk: u64, bs: u32) Error!?reader.Fs {
    const at = std.math.mul(u64, blk, bs) catch return null;
    if (at > d.size or d.size - at < f.super_size) return null;
    var fs = reader.Fs.open(gpa, d, .{ .super_at = at }) catch |e| return switch (e) {
        error.OutOfMemory, error.InputOutput => e,
        else => null,
    };
    errdefer fs.deinit();
    const g = fs.sb.get(u16, f.S.block_group_nr);
    // The field came with revision 1; and copies written by old tools leave it 0.
    if (fs.geo.block_size != bs or (g != 0 and (g >= fs.geo.groups or fs.geo.superBlock(g) != blk)) or
        (g == 0 and blk % fs.geo.blocks_per_group != fs.geo.first_data_block))
    {
        fs.deinit();
        return null;
    }
    try log.add(.{ .kind = .super_from_backup, .block = blk });
    // Backups are written once: what they call unused may be in use since.
    for (0..fs.geo.groups) |i| {
        const x = fs.desc(@intCast(i));
        x.setFlags(x.flags() & ~(f.G.inode_uninit | f.G.block_uninit));
        x.setItableUnused(0);
    }
    try check.writeSupers(&fs, false);
    return fs;
}
