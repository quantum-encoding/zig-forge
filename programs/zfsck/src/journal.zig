//! The jbd2 journal: checking its superblock, and replaying it. Everything in it is
//! big-endian. Fast commits are recognised but not replayed; a journal that holds any is
//! refused rather than half recovered.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const rd = bytes.rdBe;
const wr = bytes.wrBe;
const S = f.S;
const I = f.I;

pub const magic: u32 = 0xC03B3998;
pub const min_blocks = 1024;

const Type = struct {
    const descriptor = 1;
    const commit = 2;
    const super_v1 = 3;
    const super_v2 = 4;
    const revoke = 5;
};

const J = struct {
    const block_type = 0x04;
    const sequence_hdr = 0x08;
    const block_size = 0x0C;
    const maxlen = 0x10;
    const first = 0x14;
    const sequence = 0x18;
    const start = 0x1C;
    const errno = 0x20;
    const compat = 0x24;
    const incompat = 0x28;
    const ro_compat = 0x2C;
    const uuid = 0x30;
    const nr_users = 0x40;
    const checksum_type = 0x50;
    const num_fc_blocks = 0x54;
    const checksum = 0xFC;
};

const Compat = struct {
    const checksum: u32 = 1;
};
const Incompat = struct {
    const revoke: u32 = 0x1;
    const @"64bit": u32 = 0x2;
    const async_commit: u32 = 0x4;
    const csum_v2: u32 = 0x8;
    const csum_v3: u32 = 0x10;
    const fast_commit: u32 = 0x20;
    const known = revoke | @"64bit" | async_commit | csum_v2 | csum_v3 | fast_commit;
};

pub const Error = dev.Error || error{
    /// The journal inode does not describe a usable file.
    BadInode,
    /// The journal superblock is damaged.
    BadSuper,
    /// Features, fast commits or an external device this library does not handle.
    Unsupported,
};

pub const Journal = struct {
    fs: *const reader.Fs,
    /// Physical block of each journal block, as runs.
    runs: std.ArrayList(f.Extent) = .empty,
    /// The superblock, one filesystem block.
    super: []u8,
    blocks: u32,

    pub fn open(fs: *const reader.Fs) Error!Journal {
        const gpa = fs.gpa;
        const geo = &fs.geo;
        const ino = fs.sb.get(u32, S.journal_inum);
        const raw = try gpa.alloc(u8, geo.inode_size);
        defer gpa.free(raw);
        const n = fs.readInode(ino, raw) catch |e| return outer(e, error.BadInode);
        const size = n.size() >> geo.log_block_size;
        if (!n.isReg() or n.links() == 0 or size < min_blocks or size > geo.blocks_count or size > 0xffffffff)
            return error.BadInode;
        const super = try fs.allocBlock();
        var j: Journal = .{ .fs = fs, .super = super, .blocks = @intCast(size) };
        errdefer j.deinit();
        var lblk: u32 = 0;
        while (lblk < j.blocks) {
            const m = fs.map(n, lblk) catch |e| return outer(e, error.BadInode);
            const pblk = m.pblk orelse return error.BadInode;
            const len: u32 = @intCast(@min(m.len, j.blocks - lblk));
            const items = j.runs.items;
            if (items.len > 0 and items[items.len - 1].pblk + items[items.len - 1].len == pblk) {
                items[items.len - 1].len += len;
            } else try j.runs.append(gpa, .{ .lblk = lblk, .len = len, .pblk = pblk });
            lblk += len;
        }
        try j.read(0, super);
        return j;
    }

    pub fn deinit(j: *Journal) void {
        j.runs.deinit(j.fs.gpa);
        j.fs.gpa.free(j.super);
        j.* = undefined;
    }

    fn physical(j: *const Journal, blk: u32) Error!u64 {
        var lo: usize = 0;
        var hi = j.runs.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (j.runs.items[mid].lblk <= blk) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return error.BadInode;
        const r = j.runs.items[lo - 1];
        if (blk - r.lblk >= r.len) return error.BadInode;
        return r.pblk + (blk - r.lblk);
    }

    fn read(j: *const Journal, blk: u32, buf: []u8) Error!void {
        j.fs.readBlock(try j.physical(blk), buf) catch |e| return outer(e, error.BadInode);
    }

    pub fn writeSuper(j: *const Journal) Error!void {
        if (j.has(Incompat.csum_v2 | Incompat.csum_v3)) wr(u32, j.super, J.checksum, j.superCsum());
        j.fs.writeBlock(try j.physical(0), j.super) catch |e| return outer(e, error.BadInode);
    }

    fn superCsum(j: *const Journal) u32 {
        const zero4: [4]u8 = @splat(0);
        var c = crc.crc32c(~@as(u32, 0), j.super[0..J.checksum]);
        c = crc.crc32c(c, &zero4);
        return crc.crc32c(c, j.super[J.checksum + 4 .. 1024]);
    }

    fn v2(j: *const Journal) bool {
        return rd(u32, j.super, J.block_type) == Type.super_v2;
    }
    fn has(j: *const Journal, bits: u32) bool {
        return j.v2() and rd(u32, j.super, J.incompat) & bits != 0;
    }
    pub fn start(j: *const Journal) u32 {
        return rd(u32, j.super, J.start);
    }

    /// Check the journal superblock.
    pub fn validate(j: *const Journal) Error!void {
        const s = j.super;
        const kind = rd(u32, s, J.block_type);
        if (rd(u32, s, 0) != magic or (kind != Type.super_v1 and kind != Type.super_v2)) return error.BadSuper;
        if (rd(u32, s, J.block_size) != j.fs.geo.block_size) return error.BadSuper;
        const len = rd(u32, s, J.maxlen);
        const first = rd(u32, s, J.first);
        if (len < min_blocks or len > j.blocks or first == 0 or first >= len or j.start() >= len) return error.BadSuper;
        if (kind == Type.super_v2) {
            if (rd(u32, s, J.incompat) & ~Incompat.known != 0 or rd(u32, s, J.ro_compat) != 0) return error.Unsupported;
            if (rd(u32, s, J.nr_users) > 1) return error.BadSuper; // only an external one is shared
            const both = Incompat.csum_v2 | Incompat.csum_v3;
            if (rd(u32, s, J.incompat) & both == both) return error.BadSuper;
            if (j.has(both)) {
                if (s[J.checksum_type] != 4 or rd(u32, s, J.checksum) != j.superCsum()) return error.BadSuper;
            }
            if (j.has(Incompat.fast_commit) and rd(u32, s, J.num_fc_blocks) >= len - first) return error.BadSuper;
        } else if (!bytes.isZero(s[J.compat..1024])) return error.BadSuper; // version 1 ends there
    }

    /// Mark the journal empty, so nothing is replayed again.
    pub fn retire(j: *Journal, sequence: u32) Error!void {
        wr(u32, j.super, J.start, 0);
        wr(u32, j.super, J.sequence, sequence);
        wr(u32, j.super, J.errno, 0);
        try j.writeSuper();
    }
};

fn outer(e: reader.Error, bad: Error) Error {
    return switch (e) {
        error.InputOutput => error.InputOutput,
        error.ReadOnly => error.ReadOnly,
        error.OutOfMemory => error.OutOfMemory,
        else => bad,
    };
}

/// A fresh, empty journal superblock for a journal of `blocks` blocks.
pub fn formatSuper(buf: []u8, blocks: u32, geo: *const f.Geometry, uuid: *const [16]u8) void {
    @memset(buf, 0);
    wr(u32, buf, 0, magic);
    wr(u32, buf, J.block_type, Type.super_v2);
    wr(u32, buf, J.block_size, geo.block_size);
    wr(u32, buf, J.maxlen, blocks);
    wr(u32, buf, J.first, 1);
    wr(u32, buf, J.sequence, 1);
    // Features stay off: the kernel turns on the checksums and 64-bit tags it wants when it
    // mounts, and an all-default journal is one every version can read.
    @memcpy(buf[J.uuid..][0..16], uuid);
    wr(u32, buf, J.nr_users, 1);
}

// ---- checking (part of pass 0) ----

/// Check the superblock's journal fields and the journal's own superblock.
pub fn checkSuper(c: *check.Checker) check.Error!void {
    const sb = &c.fs.sb;
    const geo = &c.fs.geo;
    const inum = sb.get(u32, S.journal_inum);
    const jdev = sb.get(u32, S.journal_dev);
    const external = !bytes.isZero(sb.raw[S.journal_uuid..][0..16]) or jdev != 0;
    const recover = geo.hasIncompat(f.Incompat.recover);
    if (!geo.hasCompat(f.Compat.has_journal)) {
        if (inum == 0 and !external and !recover) return;
        try c.report(.{ .kind = .super_journal_fields });
        forget(c);
        return;
    }
    if (inum == 0) {
        if (external) return; // on another device; nothing here to check
        try c.report(.{ .kind = .super_journal_fields });
        forget(c);
        return;
    }
    if (inum != f.Ino.journal) {
        try c.report(.{ .kind = .journal_inode, .ino = inum });
        forget(c);
        return;
    }
    var j = Journal.open(c.fs) catch |e| switch (e) {
        error.BadInode, error.BadSuper, error.Unsupported, error.OutOfBounds => {
            try c.report(.{ .kind = .journal_inode, .ino = inum });
            forget(c);
            const raw = try c.gpa.alloc(u8, geo.inode_size);
            defer c.gpa.free(raw);
            @memset(raw, 0);
            c.fs.writeInode(.{ .ino = f.Ino.journal, .raw = raw }) catch {};
            c.quiet_counts = true;
            return;
        },
        error.InputOutput => return error.InputOutput,
        error.ReadOnly => return error.ReadOnly,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer j.deinit();
    j.validate() catch {
        try c.report(.{ .kind = .journal_super, .ino = inum });
        formatSuper(j.super, j.blocks, geo, sb.raw[S.uuid..][0..16]);
        j.writeSuper() catch return error.InputOutput;
        if (recover) c.setFeature(S.incompat, f.Incompat.recover, false);
        return;
    };
    if (j.start() != 0) {
        if (recover) {
            try c.report(.{ .kind = .journal_needs_recovery });
        } else {
            // Without the flag no kernel would replay it, so its contents are history.
            try c.report(.{ .kind = .journal_flag_clear });
            j.retire(rd(u32, j.super, J.sequence)) catch return error.InputOutput;
        }
    }
}

/// Drop every mention of a journal from the superblock.
fn forget(c: *check.Checker) void {
    const sb = &c.fs.sb;
    sb.set(u32, S.journal_inum, 0);
    sb.set(u32, S.journal_dev, 0);
    @memset(sb.raw[S.journal_uuid..][0..16], 0);
    @memset(sb.raw[S.jnl_blocks..][0..17 * 4], 0);
    sb.raw[S.jnl_backup_type] = 0;
    c.setFeature(S.compat, f.Compat.has_journal, false);
    c.setFeature(S.incompat, f.Incompat.recover, false);
}

// ---- replay ----

pub const Replay = struct {
    transactions: u32 = 0,
    blocks: u64 = 0,
    revoked: u64 = 0,
    /// A transaction that claimed to be complete failed its checksums; replay ended there.
    corrupt: bool = false,
};

/// Write every committed, unrevoked block to its place, then mark the journal empty and clear
/// the superblock's recovery flag. The caller must reopen `fs`: the superblock itself may be
/// among the blocks replayed.
pub fn replay(fs: *const reader.Fs) Error!Replay {
    var j: Journal = try .open(fs);
    defer j.deinit();
    try j.validate();
    var r: Run = .{ .j = &j, .gpa = fs.gpa, .buf = try fs.allocBlock(), .data = undefined };
    defer fs.gpa.free(r.buf);
    r.data = try fs.allocBlock();
    defer fs.gpa.free(r.data);
    defer r.revoked.deinit(fs.gpa);
    r.v3 = j.has(Incompat.csum_v3);
    r.csums = r.v3 or j.has(Incompat.csum_v2);
    r.wide = j.has(Incompat.@"64bit");
    r.v1_csum = j.v2() and rd(u32, j.super, J.compat) & Compat.checksum != 0;
    r.seed = crc.crc32c(~@as(u32, 0), j.super[J.uuid..][0..16]);
    r.first = rd(u32, j.super, J.first);
    r.last = rd(u32, j.super, J.maxlen);
    if (j.has(Incompat.fast_commit)) {
        const n = rd(u32, j.super, J.num_fc_blocks);
        r.last -= if (n == 0) @min(256, r.last - r.first - 1) else n;
    }
    var out: Replay = .{};
    const from = rd(u32, j.super, J.sequence);
    var end = from;
    if (j.start() != 0) {
        end = try r.pass(.scan, from, from, &out);
        // Nothing has been written yet. Replaying the log without the fast commits that
        // follow it would lose what they hold, so that is refused, not done quietly.
        if (j.has(Incompat.fast_commit) and try r.fastCommits(end)) return error.Unsupported;
        _ = try r.pass(.revoke, from, end, &out);
        _ = try r.pass(.replay, from, end, &out);
        out.transactions = end -% from;
    }
    try j.retire(end +% 1);
    // The superblock may just have been replayed over: edit what is on the device now.
    var sb: f.Super = undefined;
    try fs.dev.read(f.super_offset, &sb.raw);
    sb.set(u32, S.incompat, sb.get(u32, S.incompat) & ~f.Incompat.recover);
    sb.seal();
    try fs.dev.write(f.super_offset, &sb.raw);
    return out;
}

const Run = struct {
    j: *Journal,
    gpa: std.mem.Allocator,
    buf: []u8,
    data: []u8,
    /// Block number to the last transaction that revoked it.
    revoked: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    first: u32 = 0,
    last: u32 = 0,
    seed: u32 = 0,
    v3: bool = false,
    csums: bool = false,
    wide: bool = false,
    v1_csum: bool = false,

    const Pass = enum { scan, revoke, replay };

    /// Whether the area behind the log holds fast commits made after transaction `end` - 1.
    /// The area begins one block past the log's end (and once began right at it).
    fn fastCommits(r: *Run, end: u32) Error!bool {
        for ([_]u32{ r.last, r.last + 1 }) |blk| {
            if (blk >= r.j.blocks) continue;
            try r.j.read(blk, r.data);
            // A head tag, little-endian unlike the rest: type, length, features, transaction.
            const tag = std.mem.readInt(u16, r.data[0..2], .little);
            const len = std.mem.readInt(u16, r.data[2..4], .little);
            const tid = std.mem.readInt(u32, r.data[8..12], .little);
            if (tag == 0x0009 and len >= 8 and tid -% end < 1 << 31) return true;
        }
        return false;
    }

    fn step(r: *const Run, blk: *u32) void {
        blk.* += 1;
        if (blk.* >= r.last) blk.* = r.first;
    }

    /// Whether a descriptor or revoke block's trailing checksum is right.
    fn tailOk(r: *const Run, b: []const u8) bool {
        if (!r.csums) return true;
        const zero4: [4]u8 = @splat(0);
        const c = crc.crc32c(crc.crc32c(r.seed, b[0 .. b.len - 4]), &zero4);
        return rd(u32, b, b.len - 4) == c;
    }

    fn commitOk(r: *const Run, b: []const u8, v1: u32) bool {
        const zero4: [4]u8 = @splat(0);
        if (r.csums) {
            const c = crc.crc32c(crc.crc32c(crc.crc32c(r.seed, b[0..0x10]), &zero4), b[0x14..]);
            return rd(u32, b, 0x10) == c;
        }
        if (!r.v1_csum) return true;
        if (b[0x0C] == 1 and b[0x0D] == 4) return rd(u32, b, 0x10) == v1;
        return b[0x0C] == 0 and b[0x0D] == 0 and rd(u32, b, 0x10) == 0;
    }

    /// One walk over the log from its start. Scanning returns the first transaction that is
    /// not completely there; the other passes stop at `end`.
    fn pass(r: *Run, which: Pass, from: u32, end: u32, out: *Replay) Error!u32 {
        const j = r.j;
        var blk = j.start();
        var seq = from;
        // Every step consumes a log block, and the log is a ring.
        var budget: u64 = r.last;
        var v1: u32 = ~@as(u32, 0);
        if (blk < r.first or blk >= r.last) return seq;
        while (budget > 0) {
            if (which != .scan and seq == end) break;
            try j.read(blk, r.buf);
            budget -= 1;
            const b = r.buf;
            if (rd(u32, b, 0) != magic or rd(u32, b, J.sequence_hdr) != seq) break;
            r.step(&blk);
            switch (rd(u32, b, J.block_type)) {
                Type.descriptor => {
                    if (!r.tailOk(b)) {
                        if (which == .scan) out.corrupt = true;
                        break;
                    }
                    if (which == .scan and r.v1_csum) v1 = crc.crc32be(v1, b);
                    if (!try r.descriptor(which, seq, &blk, &budget, &v1, out)) break;
                },
                Type.commit => {
                    if (which == .scan and !r.commitOk(b, v1)) {
                        out.corrupt = true;
                        break;
                    }
                    v1 = ~@as(u32, 0);
                    seq +%= 1;
                },
                Type.revoke => {
                    const room = b.len - @as(usize, if (r.csums) 4 else 0);
                    const used = rd(u32, b, 0x0C);
                    if (which == .scan and (!r.tailOk(b) or used < 16 or used > room)) {
                        // What it revokes is unknown, and replaying a block that was revoked
                        // destroys whatever replaced it. The log is good up to here.
                        out.corrupt = true;
                        break;
                    }
                    if (which != .revoke) continue;
                    const size: usize = if (r.wide) 8 else 4;
                    var at: usize = 16;
                    while (at + size <= used) : (at += size) {
                        const target: u64 = if (r.wide) rd(u64, b, at) else rd(u32, b, at);
                        const slot = try r.revoked.getOrPutValue(r.gpa, target, seq);
                        if (seq -% slot.value_ptr.* < 1 << 31) slot.value_ptr.* = seq;
                    }
                },
                else => break,
            }
        }
        return seq;
    }

    /// Step over (or replay) the data blocks one descriptor names.
    fn descriptor(r: *Run, which: Pass, seq: u32, blk: *u32, budget: *u64, v1: *u32, out: *Replay) Error!bool {
        const j = r.j;
        const b = r.buf;
        const room = b.len - @as(usize, if (r.csums) 4 else 0);
        // Tag sizes: 16 with v3 checksums; else 8, plus 2 with v2 and 4 with 64-bit numbers.
        const tag: usize = if (r.v3) 16 else 8 + @as(usize, if (r.csums) 2 else 0) + @as(usize, if (r.wide) 4 else 0);
        var at: usize = 12;
        while (at + tag <= room) {
            const flags: u32 = if (r.v3) rd(u32, b, at + 4) else rd(u16, b, at + 6);
            var target: u64 = rd(u32, b, at);
            if (r.wide) target |= @as(u64, rd(u32, b, at + 8)) << 32;
            const sum: u32 = if (r.v3) rd(u32, b, at + 12) else rd(u16, b, at + 4);
            at += tag;
            if (flags & 2 == 0) at += 16; // a UUID follows unless it repeats
            if (budget.* == 0) return false;
            budget.* -= 1;
            const log = blk.*;
            r.step(blk);
            if (which == .scan and r.v1_csum) {
                try j.read(log, r.data);
                v1.* = crc.crc32be(v1.*, r.data);
            }
            if (which == .replay) try r.place(seq, log, target, flags, sum, out);
            if (flags & 8 != 0) break;
        }
        return true;
    }

    fn place(r: *Run, seq: u32, log: u32, target: u64, flags: u32, sum: u32, out: *Replay) Error!void {
        if (r.revoked.get(target)) |by| if (by -% seq < 1 << 31) {
            out.revoked += 1;
            return;
        };
        try r.j.read(log, r.data);
        if (r.csums) {
            var s: [4]u8 = undefined;
            std.mem.writeInt(u32, &s, seq, .big);
            const c = crc.crc32c(crc.crc32c(r.seed, &s), r.data);
            if (sum != if (r.v3) c else c & 0xffff) {
                out.corrupt = true;
                return;
            }
        }
        // A data block that began with the magic number had it blanked out.
        if (flags & 1 != 0) wr(u32, r.data, 0, magic);
        r.j.fs.writeBlock(target, r.data) catch |e| switch (e) {
            error.Corrupt, error.OutOfBounds => {
                out.corrupt = true;
                return;
            },
            else => return outer(e, error.BadInode),
        };
        out.blocks += 1;
    }
};
