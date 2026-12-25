//! One precise injury per rule: break a single thing in a sound image, reseal the checksums
//! around it so that nothing else is wrong, and require the checker to name that rule. The
//! mutation tests (tools/mutate.py) lean on these. That the verdicts themselves are right is
//! what tools/anchors.py compares with e2fsck.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const f = zfsck.format;
const S = f.S;
const G = f.G;
const I = f.I;
const Kind = zfsck.problem.Kind;
const gpa = std.testing.allocator;

const Lab = struct {
    bytes: []u8,
    mem: zfsck.device.Mem,
    fs: zfsck.Fs,
    raw: [1024]u8 = undefined,
    blk: [4096]u8 = undefined,

    fn init(comptime name: []const u8) !*Lab {
        const l = try gpa.create(Lab);
        errdefer gpa.destroy(l);
        const bytes = try hostile.image(gpa, name);
        errdefer gpa.free(bytes);
        l.* = .{ .bytes = bytes, .mem = .{ .bytes = bytes }, .fs = undefined };
        l.fs = try .open(gpa, l.mem.device(), .{});
        return l;
    }

    fn deinit(l: *Lab) void {
        l.fs.deinit();
        gpa.free(l.bytes);
        gpa.destroy(l);
    }

    fn inode(l: *Lab, path: []const u8) !f.Inode {
        return l.fs.readInode(try l.fs.resolve(path), &l.raw);
    }

    /// Block `lblk` of a file, in `blk`; returns where it lives.
    fn block(l: *Lab, n: f.Inode, lblk: u32) !u64 {
        const at = (try l.fs.map(n, lblk)).pblk.?;
        try l.fs.readBlock(at, &l.blk);
        return at;
    }

    fn data(l: *Lab) []u8 {
        return l.blk[0..l.fs.geo.block_size];
    }

    fn put(l: *Lab, n: f.Inode, at: u64) !void {
        if (l.fs.geo.metadataCsum()) f.sealDirBlock(n.blockSeed(l.fs.seed), l.data());
        try l.fs.writeBlock(at, l.data());
    }

    fn supers(l: *Lab) !void {
        try zfsck.check.writeSupers(&l.fs, false);
    }

    fn expect(l: *Lab, kind: Kind) !void {
        const before = std.hash.Wyhash.hash(0, l.bytes);
        var overlay: zfsck.Overlay = .init(gpa, l.mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .until_clean = true }, &log);
        if (!log.has(kind)) {
            std.debug.print("expected {s}, found:\n", .{@tagName(kind)});
            for (log.items.items) |p| std.debug.print("  {f}\n", .{p});
            return error.NotFound;
        }
        try std.testing.expect(res.clean);
        try std.testing.expectEqual(before, std.hash.Wyhash.hash(0, l.bytes));
    }
};

fn on(comptime name: []const u8, kind: Kind, injure: *const fn (*Lab) anyerror!void) !void {
    const l = try Lab.init(name);
    defer l.deinit();
    try injure(l);
    try l.expect(kind);
}

/// The first record in `b` at or after `from` that is in use and not "." or "..".
fn record(b: []const u8, from: usize) usize {
    var pos = from;
    while (true) {
        const len = std.mem.readInt(u16, b[pos + 4 ..][0..2], .little);
        if (std.mem.readInt(u32, b[pos..][0..4], .little) != 0 and b[pos + 8] != '.') return pos;
        pos += len;
    }
}

fn w32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}
fn w16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .little);
}

const Case = struct { fs: enum { ext2, ext3, ext4, ext4_plain }, kind: Kind, injure: *const fn (*Lab) anyerror!void };

const inode_cases = [_]Case{
    .{ .fs = .ext4, .kind = .inode_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            l.bytes[@intCast(try l.fs.inodeOffset(n.ino) + I.atime)] ^= 1;
        }
    }.go },
    .{ .fs = .ext4, .kind = .link_count, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            n.set(u16, I.links, 7);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext2, .kind = .inode_dtime, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            n.set(u32, I.dtime, 1_700_000_000);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext2, .kind = .inode_mode, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            n.set(u16, I.mode, 0o644);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_blocks, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            n.set(u32, I.blocks_lo, n.get(u32, I.blocks_lo) + 2);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_size, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            n.setSize(100);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_size, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names");
            n.setSize(n.size() + 1024);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_symlink, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/fast");
            n.setSize(n.size() + 1);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_extra_isize, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names/entry-0001-" ++ @as([30]u8, @splat('n')));
            n.set(u16, I.extra_isize, 3000);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext2, .kind = .block_illegal, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/frag");
            w32(n.blockArea(), 0, @intCast(l.fs.geo.blocks_count)); // the first one outside
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext2, .kind = .block_shared, .injure = struct {
        fn go(l: *Lab) !void {
            const other = (try l.fs.map(try l.inode("/slow"), 0)).pblk.?;
            const n = try l.inode("/frag");
            w32(n.blockArea(), 0, @intCast(other));
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .block_shared, .injure = struct {
        fn go(l: *Lab) !void {
            // A file whose block is the group's own inode bitmap.
            const n = try l.inode("/slow");
            w32(n.blockArea(), 12 + 8, @intCast(l.fs.desc(0).inodeBitmap()));
            n.set(u16, I.mode, f.Mode.reg | 0o644);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .xattr_inode, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = 128 + @as(usize, n.get(u16, I.extra_isize));
            w32(n.raw, at, f.xattr_magic);
            n.raw[at + 4] = 200; // a name longer than the space
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .xattr_block_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            const acl = (try l.inode("/frag")).fileAcl(&l.fs.geo);
            l.bytes[@intCast(acl * 1024 + 20)] ^= 1;
        }
    }.go },
    .{ .fs = .ext2, .kind = .xattr_block, .injure = struct {
        fn go(l: *Lab) !void {
            const acl = (try l.inode("/frag")).fileAcl(&l.fs.geo);
            l.bytes[@intCast(acl * 1024 + 32 + 12)] ^= 1; // the entry's hash
        }
    }.go },
    .{ .fs = .ext2, .kind = .xattr_refcount, .injure = struct {
        fn go(l: *Lab) !void {
            const acl = (try l.inode("/frag")).fileAcl(&l.fs.geo);
            l.bytes[@intCast(acl * 1024 + 4)] = 9;
        }
    }.go },
};

/// The leaf of `/frag`'s extent tree, which is fragmented enough to need one.
fn extentLeaf(l: *Lab) !struct { f.Inode, u64 } {
    const n = try l.inode("/frag");
    const x: f.ExtentIndex = .decode(n.blockArea()[12..24]);
    try l.fs.readBlock(x.child, &l.blk);
    return .{ n, x.child };
}

fn putLeaf(l: *Lab, n: f.Inode, at: u64) !void {
    w32(l.data(), f.extentTail(l.data()), f.extentNodeCsum(n.blockSeed(l.fs.seed), l.data()));
    try l.fs.writeBlock(at, l.data());
}

const extent_cases = [_]Case{
    .{ .fs = .ext4, .kind = .extent_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            _, const at = try extentLeaf(l);
            l.bytes[@intCast(at * 1024 + 8)] ^= 1; // the generation, which nothing reads
        }
    }.go },
    .{ .fs = .ext4, .kind = .extent_node, .injure = struct {
        fn go(l: *Lab) !void {
            // A node that claims room for fewer entries than it has room for.
            const n = try l.inode("/slow");
            w16(n.blockArea(), 4, 1);
            try l.fs.writeInode(n);
        }
    }.go },
    .{ .fs = .ext4, .kind = .extent_node, .injure = struct {
        fn go(l: *Lab) !void {
            const n, const at = try extentLeaf(l);
            w16(l.data(), 2, 2000);
            try putLeaf(l, n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .extent_range, .injure = struct {
        fn go(l: *Lab) !void {
            const n, const at = try extentLeaf(l);
            w32(l.data(), 12 + 8, @intCast(l.fs.geo.blocks_count));
            try putLeaf(l, n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .extent_order, .injure = struct {
        fn go(l: *Lab) !void {
            const n, const at = try extentLeaf(l);
            w32(l.data(), 12 + 12 * 2, 0);
            try putLeaf(l, n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .extent_index_start, .injure = struct {
        fn go(l: *Lab) !void {
            const n, _ = try extentLeaf(l);
            const x: f.ExtentIndex = .decode(l.blk[12..24]);
            try std.testing.expectEqual(0, x.lblk);
            // Move the leaf's first extent on by one block; the index still says 0.
            var e: f.Extent = .decode(l.blk[12..24]);
            e.lblk += 1;
            e.encode(l.blk[12..24]);
            try putLeaf(l, n, (f.ExtentIndex.decode(n.blockArea()[12..24])).child);
        }
    }.go },
};

const dir_cases = [_]Case{
    .{ .fs = .ext4, .kind = .dir_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            const at = try l.block(try l.inode("/dir"), 0);
            // Slack at the end of the last record: only the checksum covers it.
            l.bytes[@intCast(at * 1024 + 1000)] ^= 1;
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_unused, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            w32(l.data(), record(l.data(), 0), 250);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_inode, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            w32(l.data(), record(l.data(), 0), 100_000);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_type, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            l.data()[record(l.data(), 0) + 7] = 6;
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_name, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            l.data()[record(l.data(), 0) + 9] = '/';
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_corrupt, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            w16(l.data(), record(l.data(), 0) + 4, 13);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_dot_inode, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            w32(l.data(), 0, 2);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_parent, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            w32(l.data(), 12, 11);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_unconnected, .injure = struct {
        fn go(l: *Lab) !void {
            const target = try l.fs.resolve("/dir");
            const n = try l.inode("/");
            const at = try l.block(n, 0);
            var pos: usize = 0;
            while (std.mem.readInt(u32, l.data()[pos..][0..4], .little) != target)
                pos += std.mem.readInt(u16, l.data()[pos + 4 ..][0..2], .little);
            w32(l.data(), pos, 0);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_second_link, .injure = struct {
        fn go(l: *Lab) !void {
            const target = try l.fs.resolve("/names");
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            const pos = record(l.data(), 0);
            w32(l.data(), pos, target);
            l.data()[pos + 7] = 2;
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_unattached, .injure = struct {
        fn go(l: *Lab) !void {
            const target = try l.fs.resolve("/slow");
            const n = try l.inode("/");
            const at = try l.block(n, 0);
            var pos: usize = 0;
            while (std.mem.readInt(u32, l.data()[pos..][0..4], .little) != target)
                pos += std.mem.readInt(u16, l.data()[pos + 4 ..][0..2], .little);
            w32(l.data(), pos, 0);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .htree_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            const at = try l.block(try l.inode("/names"), 0);
            // Bytes after the checksum tail's own reserved word would be ignored; that word
            // itself is covered and otherwise unused.
            const limit = std.mem.readInt(u16, l.data()[0x20..0x22], .little);
            l.bytes[@intCast(at * 1024 + 0x20 + @as(u64, limit) * 8)] ^= 1;
        }
    }.go },
    .{ .fs = .ext4, .kind = .htree_range, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names");
            const at = try l.block(n, 0);
            // Move the second leaf's lower bound up: names below it are now misplaced.
            const h = std.mem.readInt(u32, l.data()[0x28..0x2c], .little);
            const next = std.mem.readInt(u32, l.data()[0x30..0x34], .little);
            w32(l.data(), 0x28, (h + (next - h) / 2) & ~@as(u32, 1));
            f.sealDx(n.blockSeed(l.fs.seed), l.data(), 0x20);
            try l.fs.writeBlock(at, l.data());
        }
    }.go },
    .{ .fs = .ext4, .kind = .htree_node, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names");
            const at = try l.block(n, 0);
            // One more entry, for a leaf that already has one: every block is still named.
            const count = std.mem.readInt(u16, l.data()[0x22..0x24], .little);
            const at_new = 0x20 + 8 * @as(usize, count);
            w32(l.data(), at_new, 0xfffffff0);
            w32(l.data(), at_new + 4, std.mem.readInt(u32, l.data()[0x24..0x28], .little));
            w16(l.data(), 0x22, count + 1);
            f.sealDx(n.blockSeed(l.fs.seed), l.data(), 0x20);
            try l.fs.writeBlock(at, l.data());
        }
    }.go },
    .{ .fs = .ext4, .kind = .htree_node, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names");
            const at = try l.block(n, 0);
            // One entry fewer: its leaf is in the directory but not in the index.
            w16(l.data(), 0x22, std.mem.readInt(u16, l.data()[0x22..0x24], .little) - 1);
            f.sealDx(n.blockSeed(l.fs.seed), l.data(), 0x20);
            try l.fs.writeBlock(at, l.data());
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_corrupt, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/dir");
            const at = try l.block(n, 0);
            // Shift the last record by two bytes and make both lengths agree with that, so
            // that alignment is all that is wrong.
            const b = l.data();
            const p = record(b, 0);
            const len = std.mem.readInt(u16, b[p + 4 ..][0..2], .little);
            const q = p + len;
            const last = std.mem.readInt(u16, b[q + 4 ..][0..2], .little);
            std.mem.copyBackwards(u8, b[q + 2 ..][0..16], b[q..][0..16]);
            w16(b, p + 4, len + 2);
            w16(b, q + 2 + 4, last - 2);
            try l.put(n, at);
        }
    }.go },
    .{ .fs = .ext4, .kind = .htree_root, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.inode("/names");
            const at = try l.block(n, 0);
            l.data()[0x1c] = 77;
            f.sealDx(n.blockSeed(l.fs.seed), l.data(), 0x20);
            try l.fs.writeBlock(at, l.data());
        }
    }.go },
};

const group_cases = [_]Case{
    .{ .fs = .ext4, .kind = .super_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            l.bytes[1024 + S.wtime] ^= 1;
        }
    }.go },
    .{ .fs = .ext4, .kind = .super_reserved_blocks, .injure = struct {
        fn go(l: *Lab) !void {
            l.fs.sb.set(u32, S.r_blocks_count_lo, @intCast(l.fs.geo.blocks_count - 1));
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .desc_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            l.bytes[2 * 1024 + G.checksum] ^= 1;
        }
    }.go },
    .{ .fs = .ext4, .kind = .block_bitmap, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            try l.fs.readBlock(d.blockBitmap(), &l.blk);
            l.blk[0] ^= 4;
            d.setBitmapCsum(.block, l.fs.seed, l.data());
            try l.fs.writeBlock(d.blockBitmap(), l.data());
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .block_bitmap_checksum, .injure = struct {
        fn go(l: *Lab) !void {
            const raw = l.fs.desc(0).raw;
            raw[G.block_bitmap_csum_lo] ^= 1;
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .inode_bitmap, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            try l.fs.readBlock(d.inodeBitmap(), &l.blk);
            l.blk[2] ^= 1;
            d.setBitmapCsum(.inode, l.fs.seed, l.blk[0 .. l.fs.geo.inodes_per_group / 8]);
            try l.fs.writeBlock(d.inodeBitmap(), l.data());
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .bitmap_padding, .injure = struct {
        fn go(l: *Lab) !void {
            const at = l.fs.desc(0).inodeBitmap();
            l.bytes[@intCast(at * 1024 + 1023)] = 0;
        }
    }.go },
    .{ .fs = .ext4, .kind = .group_free_blocks, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            d.setFreeBlocks(d.freeBlocks() - 1);
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .group_free_inodes, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            d.setFreeInodes(d.freeInodes() - 1);
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .group_used_dirs, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            d.setUsedDirs(d.usedDirs() + 1);
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .super_free_blocks, .injure = struct {
        fn go(l: *Lab) !void {
            l.fs.sb.setFreeBlocks(l.fs.sb.freeBlocks() - 1);
            try l.supers();
        }
    }.go },
    .{ .fs = .ext4, .kind = .dir_entry_uninit, .injure = struct {
        fn go(l: *Lab) !void {
            const d = l.fs.desc(0);
            d.setItableUnused(d.freeInodes());
            const n = try l.inode("/slow");
            // Claim that everything from this inode on was never used.
            d.setItableUnused(l.fs.geo.inodes_per_group - (n.ino - 1));
            d.setFreeInodes(d.itableUnused());
            try l.supers();
        }
    }.go },
    .{ .fs = .ext2, .kind = .desc_inode_bitmap, .injure = struct {
        fn go(l: *Lab) !void {
            l.fs.desc(0).setInodeBitmap(1 << 30);
            try l.supers();
        }
    }.go },
    .{ .fs = .ext3, .kind = .journal_super, .injure = struct {
        fn go(l: *Lab) !void {
            const at = (try l.fs.map(try l.fs.readInode(8, &l.raw), 0)).pblk.?;
            l.bytes[@intCast(at * 1024)] ^= 1;
        }
    }.go },
    .{ .fs = .ext3, .kind = .journal_flag_clear, .injure = struct {
        fn go(l: *Lab) !void {
            const at = (try l.fs.map(try l.fs.readInode(8, &l.raw), 0)).pblk.?;
            l.bytes[@intCast(at * 1024 + 0x1f)] = 5; // s_start, big-endian
        }
    }.go },
    .{ .fs = .ext3, .kind = .journal_inode, .injure = struct {
        fn go(l: *Lab) !void {
            const n = try l.fs.readInode(8, &l.raw);
            n.setSize(4096);
            try l.fs.writeInode(n);
        }
    }.go },
};

fn all(cases: []const Case) !void {
    var failed: usize = 0;
    for (cases) |c| {
        const r = switch (c.fs) {
            .ext2 => on("ext2", c.kind, c.injure),
            .ext3 => on("ext3", c.kind, c.injure),
            .ext4 => on("ext4", c.kind, c.injure),
            .ext4_plain => on("ext4_plain", c.kind, c.injure),
        };
        r catch |e| {
            std.debug.print("{s}: {s}\n", .{ @tagName(c.kind), @errorName(e) });
            failed += 1;
        };
    }
    try std.testing.expectEqual(0, failed);
}

test "injuries to inodes and attributes are named and repaired" {
    try all(&inode_cases);
}
test "injuries to extent trees are named and repaired" {
    try all(&extent_cases);
}
test "injuries to directories are named and repaired" {
    try all(&dir_cases);
}
test "injuries to groups, the superblock and the journal are named and repaired" {
    try all(&group_cases);
}

fn mend(overlay: *zfsck.Overlay) !void {
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, overlay, .{ .now = 1_800_000_000, .until_clean = true, .replay = true }, &log);
    try std.testing.expect(res.clean);
}

test "a repair keeps what can be kept" {
    // A link whose attribute block is nonsense is still a link.
    {
        const l = try Lab.init("ext4");
        defer l.deinit();
        const n = try l.inode("/fast");
        n.setFileAcl(l.fs.desc(0).blockBitmap());
        n.setSectors(&l.fs.geo, 2);
        try l.fs.writeInode(n);
        var overlay: zfsck.Overlay = .init(gpa, l.mem.device());
        defer overlay.deinit();
        try mend(&overlay);
        var fs: zfsck.Fs = try .open(gpa, overlay.device(), .{});
        defer fs.deinit();
        var text: [64]u8 = undefined;
        try std.testing.expectEqualStrings("quick", try fs.readLink(try fs.readInode(try fs.resolve("/fast"), &l.raw), &text));
    }
    // A tree deeper than the kernel accepts still leads to the data.
    {
        const l = try Lab.init("ext4_plain");
        defer l.deinit();
        const n = try l.inode("/frag");
        var before: [1000]u8 = undefined;
        try std.testing.expectEqual(1000, try l.fs.read(n, 9000, &before));
        const m = try zfsck.reader.Fs.map(&l.fs, n, 0);
        // Seven levels, in blocks at the end of the image that nothing uses.
        var node: [4096]u8 = @splat(0);
        const all_of_it: f.Extent = .{ .lblk = 0, .len = 1, .pblk = m.pblk.? };
        var top: u64 = l.fs.geo.blocks_count - 1;
        (f.ExtentHeader{ .entries = 1, .max = 340, .depth = 0 }).write(&node);
        all_of_it.encode(node[12..24]);
        try l.fs.writeBlock(top, &node);
        for (1..7) |depth| {
            (f.ExtentHeader{ .entries = 1, .max = 340, .depth = @intCast(depth) }).write(&node);
            (f.ExtentIndex{ .lblk = 0, .child = top }).encode(node[12..24]);
            top -= 1;
            try l.fs.writeBlock(top, &node);
        }
        (f.ExtentHeader{ .entries = 1, .max = 4, .depth = 7 }).write(n.blockArea());
        (f.ExtentIndex{ .lblk = 0, .child = top }).encode(n.blockArea()[12..24]);
        n.setSize(1);
        try l.fs.writeInode(n);
        var overlay: zfsck.Overlay = .init(gpa, l.mem.device());
        defer overlay.deinit();
        try mend(&overlay);
        var fs: zfsck.Fs = try .open(gpa, overlay.device(), .{});
        defer fs.deinit();
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(1, try fs.read(try fs.readInode(try fs.resolve("/frag"), &l.raw), 0, &byte));
        try std.testing.expectEqual(1, byte[0]);
    }
}

test "fast commits are refused before anything is replayed" {
    const bytes = try hostile.inflate(gpa, @embedFile("testdata/journal_plain.img.gz"));
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    const raw = try gpa.alloc(u8, fs.geo.inode_size);
    defer gpa.free(raw);
    const n = try fs.readInode(8, raw);
    const super: usize = @intCast((try fs.map(n, 0)).pblk.? * 1024);
    // Version 2 with the fast commit feature: by default the last 256 blocks are its area,
    // which starts one block in. The log holds transactions 1 to 4.
    bytes[super + 0x2B] |= 0x20;
    const area: usize = @intCast((try fs.map(n, 1024 - 256 + 1)).pblk.? * 1024);
    @memcpy(bytes[area..][0..12], &[_]u8{ 9, 0, 8, 0, 0, 0, 0, 0, 5, 0, 0, 0 });
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    try std.testing.expectError(error.Unsupported, zfsck.fsck.run(gpa, &overlay, .{ .replay = true }, &log));
    try std.testing.expectEqual(0, overlay.pieces.count());
    // Ones older than the log's end were already committed the ordinary way.
    bytes[area + 8] = 4;
    _ = try zfsck.fsck.run(gpa, &overlay, .{ .replay = true }, &log);
}
