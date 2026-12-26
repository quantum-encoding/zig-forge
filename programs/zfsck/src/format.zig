//! The ext2/3/4 on-disk layout: field offsets, feature bits, geometry derived from the
//! superblock, and every metadata checksum. Offsets follow the kernel's ext4 disk layout
//! documentation (Documentation/filesystems/ext4).

const std = @import("std");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const hash = @import("hash.zig");
const rd = bytes.rd;
const wr = bytes.wr;

pub const magic: u16 = 0xEF53;
pub const super_offset = 1024;
pub const super_size = 1024;

/// Superblock field offsets.
pub const S = struct {
    pub const inodes_count = 0x00;
    pub const blocks_count_lo = 0x04;
    pub const r_blocks_count_lo = 0x08;
    pub const free_blocks_lo = 0x0C;
    pub const free_inodes = 0x10;
    pub const first_data_block = 0x14;
    pub const log_block_size = 0x18;
    pub const log_cluster_size = 0x1C;
    pub const blocks_per_group = 0x20;
    pub const clusters_per_group = 0x24;
    pub const inodes_per_group = 0x28;
    pub const mtime = 0x2C;
    pub const wtime = 0x30;
    pub const mnt_count = 0x34;
    pub const max_mnt_count = 0x36;
    pub const magic_off = 0x38;
    pub const state = 0x3A;
    pub const errors = 0x3C;
    pub const minor_rev = 0x3E;
    pub const lastcheck = 0x40;
    pub const checkinterval = 0x44;
    pub const creator_os = 0x48;
    pub const rev_level = 0x4C;
    pub const def_resuid = 0x50;
    pub const def_resgid = 0x52;
    pub const first_ino = 0x54;
    pub const inode_size = 0x58;
    pub const block_group_nr = 0x5A;
    pub const compat = 0x5C;
    pub const incompat = 0x60;
    pub const ro_compat = 0x64;
    pub const uuid = 0x68;
    pub const volume_name = 0x78;
    pub const last_mounted = 0x88;
    pub const reserved_gdt_blocks = 0xCE;
    pub const journal_uuid = 0xD0;
    pub const journal_inum = 0xE0;
    pub const journal_dev = 0xE4;
    pub const last_orphan = 0xE8;
    pub const hash_seed = 0xEC;
    pub const def_hash_version = 0xFC;
    pub const jnl_backup_type = 0xFD;
    pub const desc_size = 0xFE;
    pub const default_mount_opts = 0x100;
    pub const first_meta_bg = 0x104;
    pub const mkfs_time = 0x108;
    pub const jnl_blocks = 0x10C;
    pub const blocks_count_hi = 0x150;
    pub const r_blocks_count_hi = 0x154;
    pub const free_blocks_hi = 0x158;
    pub const min_extra_isize = 0x15C;
    pub const want_extra_isize = 0x15E;
    pub const flags = 0x160;
    pub const mmp_interval = 0x166;
    pub const mmp_block = 0x168;
    pub const log_groups_per_flex = 0x174;
    pub const checksum_type = 0x175;
    pub const error_count = 0x194;
    pub const usr_quota_inum = 0x240;
    pub const grp_quota_inum = 0x244;
    pub const overhead_clusters = 0x248;
    pub const backup_bgs = 0x24C;
    pub const encoding = 0x27C;
    pub const prj_quota_inum = 0x26C;
    pub const checksum_seed = 0x270;
    pub const orphan_file_inum = 0x280;
    pub const checksum = 0x3FC;
};

pub const state_valid: u16 = 1;
pub const state_error: u16 = 2;
/// Orphans were being recovered.
pub const state_orphans: u16 = 4;
pub const flag_signed_hash: u32 = 1;
pub const flag_unsigned_hash: u32 = 2;

pub const Compat = struct {
    pub const dir_prealloc: u32 = 0x1;
    pub const imagic_inodes: u32 = 0x2;
    pub const has_journal: u32 = 0x4;
    pub const ext_attr: u32 = 0x8;
    pub const resize_inode: u32 = 0x10;
    pub const dir_index: u32 = 0x20;
    pub const sparse_super2: u32 = 0x200;
    pub const fast_commit: u32 = 0x400;
    pub const stable_inodes: u32 = 0x800;
    pub const orphan_file: u32 = 0x1000;
    /// What the checker understands well enough to judge, and so to repair.
    pub const supported = dir_prealloc | imagic_inodes | has_journal | ext_attr | resize_inode | dir_index |
        sparse_super2 | fast_commit | stable_inodes | orphan_file;
};

pub const Incompat = struct {
    pub const compression: u32 = 0x1;
    pub const filetype: u32 = 0x2;
    pub const recover: u32 = 0x4;
    pub const journal_dev: u32 = 0x8;
    pub const meta_bg: u32 = 0x10;
    pub const extents: u32 = 0x40;
    pub const @"64bit": u32 = 0x80;
    pub const mmp: u32 = 0x100;
    pub const flex_bg: u32 = 0x200;
    pub const ea_inode: u32 = 0x400;
    pub const dirdata: u32 = 0x1000;
    pub const csum_seed: u32 = 0x2000;
    pub const largedir: u32 = 0x4000;
    pub const inline_data: u32 = 0x8000;
    pub const encrypt: u32 = 0x10000;
    pub const casefold: u32 = 0x20000;
    /// What the reader understands. An image with any other bit is refused.
    pub const supported = filetype | recover | meta_bg | extents | @"64bit" | mmp | flex_bg |
        ea_inode | csum_seed | largedir | inline_data | encrypt | casefold;
};

pub const RoCompat = struct {
    pub const sparse_super: u32 = 0x1;
    pub const large_file: u32 = 0x2;
    pub const btree_dir: u32 = 0x4;
    pub const huge_file: u32 = 0x8;
    pub const gdt_csum: u32 = 0x10;
    pub const dir_nlink: u32 = 0x20;
    pub const extra_isize: u32 = 0x40;
    pub const quota: u32 = 0x100;
    pub const bigalloc: u32 = 0x200;
    pub const metadata_csum: u32 = 0x400;
    pub const readonly: u32 = 0x1000;
    pub const project: u32 = 0x2000;
    pub const shared_blocks: u32 = 0x4000;
    pub const verity: u32 = 0x8000;
    pub const orphan_present: u32 = 0x10000;
    /// What the checker understands well enough to judge, and so to repair.
    pub const supported = sparse_super | large_file | huge_file | gdt_csum | dir_nlink | extra_isize |
        quota | bigalloc | metadata_csum | readonly | project | shared_blocks | verity | orphan_present;
};

/// Group descriptor field offsets.
pub const G = struct {
    pub const block_bitmap_lo = 0x00;
    pub const inode_bitmap_lo = 0x04;
    pub const inode_table_lo = 0x08;
    pub const free_blocks_lo = 0x0C;
    pub const free_inodes_lo = 0x0E;
    pub const used_dirs_lo = 0x10;
    pub const flags = 0x12;
    pub const block_bitmap_csum_lo = 0x18;
    pub const inode_bitmap_csum_lo = 0x1A;
    pub const itable_unused_lo = 0x1C;
    pub const checksum = 0x1E;
    pub const block_bitmap_hi = 0x20;
    pub const inode_bitmap_hi = 0x24;
    pub const inode_table_hi = 0x28;
    pub const free_blocks_hi = 0x2C;
    pub const free_inodes_hi = 0x2E;
    pub const used_dirs_hi = 0x30;
    pub const itable_unused_hi = 0x32;
    pub const block_bitmap_csum_hi = 0x38;
    pub const inode_bitmap_csum_hi = 0x3A;

    pub const inode_uninit: u16 = 1;
    pub const block_uninit: u16 = 2;
    pub const inode_zeroed: u16 = 4;
};

/// Inode field offsets.
pub const I = struct {
    pub const mode = 0x00;
    pub const uid_lo = 0x02;
    pub const size_lo = 0x04;
    pub const atime = 0x08;
    pub const ctime = 0x0C;
    pub const mtime = 0x10;
    pub const dtime = 0x14;
    pub const gid_lo = 0x18;
    pub const links = 0x1A;
    pub const blocks_lo = 0x1C;
    pub const flags = 0x20;
    pub const version_lo = 0x24;
    pub const block = 0x28;
    pub const generation = 0x64;
    pub const file_acl_lo = 0x68;
    pub const size_hi = 0x6C;
    pub const faddr = 0x70;
    pub const blocks_hi = 0x74;
    pub const file_acl_hi = 0x76;
    pub const uid_hi = 0x78;
    pub const gid_hi = 0x7A;
    pub const checksum_lo = 0x7C;
    pub const extra_isize = 0x80;
    pub const checksum_hi = 0x82;
    pub const ctime_extra = 0x84;
    pub const mtime_extra = 0x88;
    pub const atime_extra = 0x8C;
    pub const crtime = 0x90;
    pub const crtime_extra = 0x94;
    pub const version_hi = 0x98;
    pub const projid = 0x9C;
    pub const block_len = 60;
};

pub const InodeFlags = struct {
    pub const compr: u32 = 0x4;
    pub const immutable: u32 = 0x10;
    pub const append: u32 = 0x20;
    pub const encrypt: u32 = 0x800;
    pub const index: u32 = 0x1000;
    pub const imagic: u32 = 0x2000;
    pub const huge_file: u32 = 0x40000;
    pub const extents: u32 = 0x80000;
    pub const verity: u32 = 0x100000;
    pub const ea_inode: u32 = 0x200000;
    pub const inline_data: u32 = 0x10000000;
    pub const casefold: u32 = 0x40000000;
};

pub const Mode = struct {
    pub const fmt: u16 = 0xF000;
    pub const sock: u16 = 0xC000;
    pub const lnk: u16 = 0xA000;
    pub const reg: u16 = 0x8000;
    pub const blk: u16 = 0x6000;
    pub const dir: u16 = 0x4000;
    pub const chr: u16 = 0x2000;
    pub const fifo: u16 = 0x1000;

    /// The directory entry file type for a mode, 0 when the mode is no known type.
    pub fn dirType(mode: u16) u8 {
        return switch (mode & fmt) {
            reg => 1,
            dir => 2,
            chr => 3,
            blk => 4,
            fifo => 5,
            sock => 6,
            lnk => 7,
            else => 0,
        };
    }
};

pub const Ino = struct {
    pub const bad_blocks = 1;
    pub const root = 2;
    pub const usr_quota = 3;
    pub const grp_quota = 4;
    pub const boot_loader = 5;
    pub const undel_dir = 6;
    pub const resize = 7;
    pub const journal = 8;
    pub const exclude = 9;
    pub const replica = 10;
};

pub const extent_magic: u16 = 0xF30A;
pub const max_extent_depth = 5;
pub const xattr_magic: u32 = 0xEA020000;
pub const max_block_size = 65536;
pub const max_name = 255;
pub const first_ino = 11;

pub const GeometryError = error{
    BadMagic,
    BadBlockSize,
    BadClusterSize,
    BadRevision,
    BadInodeSize,
    BadBlocksPerGroup,
    BadInodesPerGroup,
    BadDescSize,
    BadFirstDataBlock,
    BadBlocksCount,
    BadReservedGdt,
    BadGroupCount,
    /// The filesystem needs a feature this library does not have.
    UnsupportedFeature,
    /// An external journal device, not a filesystem.
    JournalDevice,
};

/// Everything derived from the superblock that the rest of the code indexes with. Building
/// one validates it: with a `Geometry` in hand no division is by zero, no shift is out of
/// range and no product below overflows a u64.
pub const Geometry = struct {
    block_size: u32,
    log_block_size: u5,
    /// Blocks per cluster; 1 without bigalloc.
    cluster_ratio: u32,
    blocks_count: u64,
    first_data_block: u32,
    blocks_per_group: u32,
    clusters_per_group: u32,
    inodes_per_group: u32,
    inodes_count: u32,
    groups: u32,
    inode_size: u32,
    /// The first number an ordinary file can have. The superblock has a field for it, but no
    /// mkfs ever wrote another value; believing a damaged one would turn files into reserved
    /// inodes, which have no names and no contents.
    comptime first_ino: u32 = first_ino,
    desc_size: u32,
    desc_per_block: u32,
    desc_blocks: u32,
    itable_blocks: u32,
    reserved_gdt: u32,
    first_meta_bg: u32,
    compat: u32,
    incompat: u32,
    ro_compat: u32,
    backup_bgs: [2]u32,
    hurd: bool,
    /// Not revision 0: the superblock has feature fields.
    dynamic: bool,

    pub fn parse(sb: *const [super_size]u8) GeometryError!Geometry {
        if (rd(u16, sb, S.magic_off) != magic) return error.BadMagic;
        const rev = rd(u32, sb, S.rev_level);
        if (rev > 1) return error.BadRevision;
        const compat = rd(u32, sb, S.compat);
        const incompat = rd(u32, sb, S.incompat);
        const ro = rd(u32, sb, S.ro_compat);
        // Revision 0 has no features. A filesystem with some is a later one whose number was
        // damaged, and everything in it follows the later rules.
        const dynamic = rev != 0 or compat | incompat | ro != 0;
        if (incompat & Incompat.journal_dev != 0) return error.JournalDevice;
        if (incompat & ~Incompat.supported != 0) return error.UnsupportedFeature;

        const log_bs = rd(u32, sb, S.log_block_size);
        if (log_bs > 6) return error.BadBlockSize;
        const bs = @as(u32, 1024) << @intCast(log_bs);
        const log_cs = rd(u32, sb, S.log_cluster_size);
        var ratio: u32 = 1;
        if (ro & RoCompat.bigalloc != 0) {
            if (log_cs < log_bs or log_cs > 19) return error.BadClusterSize;
            ratio = @as(u32, 1) << @intCast(log_cs - log_bs);
        } else if (log_cs != log_bs) return error.BadClusterSize;

        const isz_field = rd(u16, sb, S.inode_size);
        const isz: u32 = if (!dynamic or (rev == 0 and isz_field == 0)) 128 else isz_field;
        if (isz < 128 or isz > bs or !std.math.isPowerOfTwo(isz)) return error.BadInodeSize;

        const bpg = rd(u32, sb, S.blocks_per_group);
        const cpg = rd(u32, sb, S.clusters_per_group);
        if (bpg == 0 or bpg % 8 != 0 or bpg % ratio != 0 or bpg / ratio > bs * 8 or bpg / ratio % 8 != 0)
            return error.BadBlocksPerGroup;
        if (cpg != bpg / ratio) return error.BadBlocksPerGroup;
        const ipg = rd(u32, sb, S.inodes_per_group);
        // Every group holds its share of the inode tables, so inodes cannot outnumber what
        // the device has room for, whatever the superblock claims.
        if (ipg == 0 or ipg > bs * 8 or @as(u64, ipg) * isz > (@as(u64, bpg) - 1) * bs) return error.BadInodesPerGroup;

        // The table fills its blocks, and its bitmap bytes; bitmaps are exchanged as bytes.
        if (ipg % 8 != 0 or ipg % (bs / isz) != 0) return error.BadInodesPerGroup;

        var desc: u32 = 32;
        if (incompat & Incompat.@"64bit" != 0) {
            desc = rd(u16, sb, S.desc_size);
            if (desc < 64 or desc > 1024 or !std.math.isPowerOfTwo(desc)) return error.BadDescSize;
        }

        const fdb = rd(u32, sb, S.first_data_block);
        const want_fdb: u32 = if (bs == 1024 and ratio == 1 and ro & RoCompat.bigalloc == 0) 1 else 0;
        if (fdb != want_fdb) return error.BadFirstDataBlock;
        var blocks: u64 = rd(u32, sb, S.blocks_count_lo);
        if (incompat & Incompat.@"64bit" != 0) blocks |= @as(u64, rd(u32, sb, S.blocks_count_hi)) << 32;
        // ext4 block numbers are 48 bits wide in extents, which is the only way past 2^32.
        if (blocks <= fdb or blocks > 1 << 48) return error.BadBlocksCount;
        const groups = std.math.cast(u32, (blocks - fdb + bpg - 1) / bpg) orelse return error.BadGroupCount;
        const icount = std.math.mul(u32, groups, ipg) catch return error.BadGroupCount;
        if (icount < first_ino) return error.BadInodesPerGroup;
        const reserved = if (!dynamic) 0 else rd(u16, sb, S.reserved_gdt_blocks);
        if (reserved > bs / 4) return error.BadReservedGdt;
        const dpb = bs / desc;
        const hurd = rd(u32, sb, S.creator_os) == 1;
        return .{
            .block_size = bs,
            .log_block_size = @intCast(log_bs + 10),
            .cluster_ratio = ratio,
            .blocks_count = blocks,
            .first_data_block = fdb,
            .blocks_per_group = bpg,
            .clusters_per_group = cpg,
            .inodes_per_group = ipg,
            .inodes_count = icount,
            .groups = groups,
            .inode_size = isz,
            .desc_size = desc,
            .desc_per_block = dpb,
            .desc_blocks = (groups - 1) / dpb + 1,
            .itable_blocks = @intCast((@as(u64, ipg) * isz + bs - 1) / bs),
            .reserved_gdt = reserved,
            .first_meta_bg = rd(u32, sb, S.first_meta_bg),
            .compat = compat,
            .incompat = incompat,
            .ro_compat = ro,
            .backup_bgs = .{ rd(u32, sb, S.backup_bgs), rd(u32, sb, S.backup_bgs + 4) },
            .hurd = hurd,
            .dynamic = dynamic,
        };
    }

    pub fn hasCompat(g: *const Geometry, bit: u32) bool {
        return g.compat & bit != 0;
    }
    pub fn hasIncompat(g: *const Geometry, bit: u32) bool {
        return g.incompat & bit != 0;
    }
    pub fn hasRo(g: *const Geometry, bit: u32) bool {
        return g.ro_compat & bit != 0;
    }
    /// Whether the checker knows every feature. Reading needs only the incompatible ones.
    pub fn understood(g: *const Geometry) bool {
        return g.compat & ~Compat.supported == 0 and g.ro_compat & ~RoCompat.supported == 0;
    }
    pub fn metadataCsum(g: *const Geometry) bool {
        return g.ro_compat & RoCompat.metadata_csum != 0;
    }
    /// Group descriptors carry a checksum, so their uninitialised flags can be trusted.
    pub fn groupCsum(g: *const Geometry) bool {
        return g.ro_compat & (RoCompat.metadata_csum | RoCompat.gdt_csum) != 0;
    }

    pub fn groupFirst(g: *const Geometry, group: u32) u64 {
        return g.first_data_block + @as(u64, group) * g.blocks_per_group;
    }

    /// One past the group's last block.
    pub fn groupEnd(g: *const Geometry, group: u32) u64 {
        return @min(g.groupFirst(group) + g.blocks_per_group, g.blocks_count);
    }

    pub fn groupOf(g: *const Geometry, block: u64) u32 {
        return @intCast((block - g.first_data_block) / g.blocks_per_group);
    }

    pub fn inodeGroup(g: *const Geometry, ino: u32) u32 {
        return (ino - 1) / g.inodes_per_group;
    }

    /// Whether the group holds a superblock (the primary or a backup).
    pub fn hasSuper(g: *const Geometry, group: u32) bool {
        if (group == 0) return true;
        if (g.compat & Compat.sparse_super2 != 0)
            return group == g.backup_bgs[0] or group == g.backup_bgs[1];
        if (g.ro_compat & RoCompat.sparse_super == 0 or group == 1) return true;
        inline for (.{ 3, 5, 7 }) |base| {
            var n: u64 = base;
            while (n < group) n *= base;
            if (n == group) return true;
        }
        return false;
    }

    /// The block of the group's superblock copy.
    pub fn superBlock(g: *const Geometry, group: u32) u64 {
        const b = g.groupFirst(group);
        return if (b == 0 and g.block_size == 1024) 1 else b;
    }

    pub const GroupMeta = struct {
        /// The superblock copy, when the group has one.
        super: ?u64 = null,
        /// Descriptor blocks, then reserved growth blocks, starting here.
        desc_start: u64 = 0,
        desc_blocks: u32 = 0,
        reserved_blocks: u32 = 0,
    };

    /// Where a group keeps its superblock copy, descriptors and reserved descriptor blocks.
    pub fn groupMeta(g: *const Geometry, group: u32) GroupMeta {
        var m: GroupMeta = .{};
        const has_super = g.hasSuper(group);
        const base = g.superBlock(group);
        if (has_super) m.super = base;
        const metabg = group / g.desc_per_block;
        if (g.incompat & Incompat.meta_bg == 0 or metabg < g.first_meta_bg) {
            if (has_super) {
                m.desc_start = base + 1;
                m.desc_blocks = if (g.incompat & Incompat.meta_bg != 0) @min(g.first_meta_bg, g.desc_blocks) else g.desc_blocks;
                m.reserved_blocks = if (g.incompat & Incompat.meta_bg != 0) 0 else g.reserved_gdt;
            }
        } else {
            const in = group % g.desc_per_block;
            if (in == 0 or in == 1 or in == g.desc_per_block - 1) {
                m.desc_start = base + @intFromBool(has_super);
                m.desc_blocks = 1;
            }
        }
        return m;
    }

    /// The block holding descriptor block `i`, as seen from the superblock in `super_group`.
    pub fn descBlock(g: *const Geometry, i: u32, super_group: u32) u64 {
        if (g.incompat & Incompat.meta_bg == 0 or i < g.first_meta_bg) return g.superBlock(super_group) + 1 + i;
        // Three copies per metagroup: its first, second and last group.
        var group = i * g.desc_per_block;
        if (super_group != 0 and group + 1 < g.groups) group += 1;
        return g.superBlock(group) + @intFromBool(g.hasSuper(group));
    }

    pub fn ptrsPerBlock(g: *const Geometry) u32 {
        return g.block_size / 4;
    }

    pub fn clusterOf(g: *const Geometry, block: u64) u64 {
        return block / g.cluster_ratio;
    }

    /// The last logical block + 1 an indirect-mapped file can have.
    pub fn maxIndirect(g: *const Geometry) u64 {
        const p: u64 = g.ptrsPerBlock();
        return @min(12 + p + p * p + p * p * p, 1 << 32);
    }
};

pub const Super = struct {
    raw: [super_size]u8,

    pub fn get(s: *const Super, comptime T: type, off: usize) T {
        return rd(T, &s.raw, off);
    }
    pub fn set(s: *Super, comptime T: type, off: usize, v: T) void {
        wr(T, &s.raw, off, v);
    }

    pub fn freeBlocks(s: *const Super) u64 {
        return s.wide(S.free_blocks_lo, S.free_blocks_hi);
    }
    pub fn setFreeBlocks(s: *Super, v: u64) void {
        s.setWide(S.free_blocks_lo, S.free_blocks_hi, v);
    }
    pub fn wide(s: *const Super, lo: usize, hi: usize) u64 {
        const is64 = s.get(u32, S.incompat) & Incompat.@"64bit" != 0;
        return s.get(u32, lo) | if (is64) @as(u64, s.get(u32, hi)) << 32 else 0;
    }
    pub fn setWide(s: *Super, lo: usize, hi: usize, v: u64) void {
        s.set(u32, lo, @truncate(v));
        if (s.get(u32, S.incompat) & Incompat.@"64bit" != 0) s.set(u32, hi, @truncate(v >> 32));
    }

    pub fn checksum(s: *const Super) u32 {
        return crc.crc32c(~@as(u32, 0), s.raw[0..S.checksum]);
    }

    pub fn checksumOk(s: *const Super) bool {
        if (s.get(u32, S.ro_compat) & RoCompat.metadata_csum == 0) return true;
        return s.raw[S.checksum_type] == 1 and s.get(u32, S.checksum) == s.checksum();
    }

    pub fn seal(s: *Super) void {
        if (s.get(u32, S.ro_compat) & RoCompat.metadata_csum == 0) return;
        s.set(u32, S.checksum, s.checksum());
    }

    /// The value every other metadata checksum starts from.
    pub fn csumSeed(s: *const Super) u32 {
        if (s.get(u32, S.incompat) & Incompat.csum_seed != 0) return s.get(u32, S.checksum_seed);
        return crc.crc32c(~@as(u32, 0), s.raw[S.uuid..][0..16]);
    }

    pub fn hashSeed(s: *const Super) [4]u32 {
        var out: [4]u32 = undefined;
        for (&out, 0..) |*o, i| o.* = s.get(u32, S.hash_seed + 4 * i);
        return out;
    }

    /// Apply the superblock's signedness to a stored hash version.
    pub fn hashVersion(s: *const Super, stored: u8) hash.Version {
        if (stored <= 2 and s.get(u32, S.flags) & flag_unsigned_hash != 0) return @enumFromInt(stored + 3);
        return @enumFromInt(stored);
    }
};

/// A group descriptor in place, inside the table.
pub const Desc = struct {
    raw: []u8,

    fn wide(d: Desc, comptime T: type, lo: usize, hi: usize) u64 {
        var v: u64 = rd(T, d.raw, lo);
        if (d.raw.len >= 64) v |= @as(u64, rd(T, d.raw, hi)) << @bitSizeOf(T);
        return v;
    }
    fn setWide(d: Desc, comptime T: type, lo: usize, hi: usize, v: u64) void {
        wr(T, d.raw, lo, @truncate(v));
        if (d.raw.len >= 64) wr(T, d.raw, hi, @truncate(v >> @bitSizeOf(T)));
    }

    pub fn blockBitmap(d: Desc) u64 {
        return d.wide(u32, G.block_bitmap_lo, G.block_bitmap_hi);
    }
    pub fn setBlockBitmap(d: Desc, v: u64) void {
        d.setWide(u32, G.block_bitmap_lo, G.block_bitmap_hi, v);
    }
    pub fn inodeBitmap(d: Desc) u64 {
        return d.wide(u32, G.inode_bitmap_lo, G.inode_bitmap_hi);
    }
    pub fn setInodeBitmap(d: Desc, v: u64) void {
        d.setWide(u32, G.inode_bitmap_lo, G.inode_bitmap_hi, v);
    }
    pub fn inodeTable(d: Desc) u64 {
        return d.wide(u32, G.inode_table_lo, G.inode_table_hi);
    }
    pub fn setInodeTable(d: Desc, v: u64) void {
        d.setWide(u32, G.inode_table_lo, G.inode_table_hi, v);
    }
    /// Free clusters, despite the field's name, on a bigalloc filesystem.
    pub fn freeBlocks(d: Desc) u32 {
        return @intCast(d.wide(u16, G.free_blocks_lo, G.free_blocks_hi));
    }
    pub fn setFreeBlocks(d: Desc, v: u32) void {
        d.setWide(u16, G.free_blocks_lo, G.free_blocks_hi, v);
    }
    pub fn freeInodes(d: Desc) u32 {
        return @intCast(d.wide(u16, G.free_inodes_lo, G.free_inodes_hi));
    }
    pub fn setFreeInodes(d: Desc, v: u32) void {
        d.setWide(u16, G.free_inodes_lo, G.free_inodes_hi, v);
    }
    pub fn usedDirs(d: Desc) u32 {
        return @intCast(d.wide(u16, G.used_dirs_lo, G.used_dirs_hi));
    }
    pub fn setUsedDirs(d: Desc, v: u32) void {
        d.setWide(u16, G.used_dirs_lo, G.used_dirs_hi, v);
    }
    pub fn itableUnused(d: Desc) u32 {
        return @intCast(d.wide(u16, G.itable_unused_lo, G.itable_unused_hi));
    }
    pub fn setItableUnused(d: Desc, v: u32) void {
        d.setWide(u16, G.itable_unused_lo, G.itable_unused_hi, v);
    }
    pub fn flags(d: Desc) u16 {
        return rd(u16, d.raw, G.flags);
    }
    pub fn setFlags(d: Desc, v: u16) void {
        wr(u16, d.raw, G.flags, v);
    }

    /// The descriptor's own checksum, by whichever scheme the filesystem uses.
    pub fn checksum(d: Desc, geo: *const Geometry, sb: *const Super, group: u32) u16 {
        const after = G.checksum + 2;
        if (geo.metadataCsum()) {
            var c = crc.crc32cInt(sb.csumSeed(), u32, group);
            c = crc.crc32c(c, d.raw[0..G.checksum]);
            c = crc.crc32c(c, &.{ 0, 0 });
            c = crc.crc32c(c, d.raw[after..]);
            return @truncate(c);
        }
        var c = crc.crc16(0xffff, sb.raw[S.uuid..][0..16]);
        var g: [4]u8 = undefined;
        std.mem.writeInt(u32, &g, group, .little);
        c = crc.crc16(c, &g);
        c = crc.crc16(c, d.raw[0..G.checksum]);
        return crc.crc16(c, d.raw[after..]);
    }

    pub fn checksumOk(d: Desc, geo: *const Geometry, sb: *const Super, group: u32) bool {
        return !geo.groupCsum() or rd(u16, d.raw, G.checksum) == d.checksum(geo, sb, group);
    }

    pub fn seal(d: Desc, geo: *const Geometry, sb: *const Super, group: u32) void {
        if (geo.groupCsum()) wr(u16, d.raw, G.checksum, d.checksum(geo, sb, group));
    }

    pub const Which = enum { block, inode };

    /// Whether `bits` (the bitmap's meaningful bytes) matches the stored bitmap checksum.
    pub fn bitmapOk(d: Desc, which: Which, seed: u32, bits: []const u8) bool {
        const c = crc.crc32c(seed, bits);
        const lo: usize = if (which == .block) G.block_bitmap_csum_lo else G.inode_bitmap_csum_lo;
        const hi: usize = if (which == .block) G.block_bitmap_csum_hi else G.inode_bitmap_csum_hi;
        if (rd(u16, d.raw, lo) != @as(u16, @truncate(c))) return false;
        return d.raw.len < 64 or rd(u16, d.raw, hi) == @as(u16, @truncate(c >> 16));
    }

    pub fn setBitmapCsum(d: Desc, which: Which, seed: u32, bits: []const u8) void {
        const c = crc.crc32c(seed, bits);
        if (which == .block)
            d.setWide(u16, G.block_bitmap_csum_lo, G.block_bitmap_csum_hi, c)
        else
            d.setWide(u16, G.inode_bitmap_csum_lo, G.inode_bitmap_csum_hi, c);
    }
};

/// An inode in a caller-owned buffer of `inode_size` bytes.
pub const Inode = struct {
    ino: u32,
    raw: []u8,

    pub fn get(n: Inode, comptime T: type, off: usize) T {
        return rd(T, n.raw, off);
    }
    pub fn set(n: Inode, comptime T: type, off: usize, v: T) void {
        wr(T, n.raw, off, v);
    }
    pub fn mode(n: Inode) u16 {
        return n.get(u16, I.mode);
    }
    pub fn kind(n: Inode) u16 {
        return n.mode() & Mode.fmt;
    }
    pub fn isDir(n: Inode) bool {
        return n.kind() == Mode.dir;
    }
    pub fn isReg(n: Inode) bool {
        return n.kind() == Mode.reg;
    }
    pub fn isLnk(n: Inode) bool {
        return n.kind() == Mode.lnk;
    }
    pub fn links(n: Inode) u16 {
        return n.get(u16, I.links);
    }
    pub fn flags(n: Inode) u32 {
        return n.get(u32, I.flags);
    }
    pub fn has(n: Inode, flag: u32) bool {
        return n.flags() & flag != 0;
    }
    pub fn size(n: Inode) u64 {
        return n.get(u32, I.size_lo) | @as(u64, n.get(u32, I.size_hi)) << 32;
    }
    pub fn setSize(n: Inode, v: u64) void {
        n.set(u32, I.size_lo, @truncate(v));
        n.set(u32, I.size_hi, @truncate(v >> 32));
    }
    pub fn uid(n: Inode) u32 {
        return n.get(u16, I.uid_lo) | @as(u32, n.get(u16, I.uid_hi)) << 16;
    }
    pub fn gid(n: Inode) u32 {
        return n.get(u16, I.gid_lo) | @as(u32, n.get(u16, I.gid_hi)) << 16;
    }
    pub fn setOwner(n: Inode, u: u32, g: u32) void {
        n.set(u16, I.uid_lo, @truncate(u));
        n.set(u16, I.uid_hi, @truncate(u >> 16));
        n.set(u16, I.gid_lo, @truncate(g));
        n.set(u16, I.gid_hi, @truncate(g >> 16));
    }
    pub fn blockArea(n: Inode) *[I.block_len]u8 {
        return n.raw[I.block..][0..I.block_len];
    }
    pub fn fileAcl(n: Inode, geo: *const Geometry) u64 {
        const hi: u64 = if (geo.hurd) 0 else n.get(u16, I.file_acl_hi);
        return n.get(u32, I.file_acl_lo) | hi << 32;
    }
    pub fn setFileAcl(n: Inode, v: u64) void {
        n.set(u32, I.file_acl_lo, @truncate(v));
        n.set(u16, I.file_acl_hi, @truncate(v >> 32));
    }

    /// i_blocks in 512-byte sectors, whatever unit it is stored in.
    pub fn sectors(n: Inode, geo: *const Geometry) u64 {
        const lo: u64 = n.get(u32, I.blocks_lo);
        if (!geo.hasRo(RoCompat.huge_file)) return lo;
        const v = lo | @as(u64, n.get(u16, I.blocks_hi)) << 32;
        return if (n.has(InodeFlags.huge_file)) v * (geo.block_size / 512) else v;
    }

    pub fn setSectors(n: Inode, geo: *const Geometry, v: u64) void {
        var stored = v;
        if (geo.hasRo(RoCompat.huge_file)) {
            const huge = v >= 1 << 48;
            n.set(u32, I.flags, if (huge) n.flags() | InodeFlags.huge_file else n.flags() & ~InodeFlags.huge_file);
            if (huge) stored = v / (geo.block_size / 512);
            n.set(u16, I.blocks_hi, @truncate(stored >> 32));
        }
        n.set(u32, I.blocks_lo, @truncate(stored));
    }

    /// The bytes past the first 128 that hold fields rather than attributes; 0 if none or
    /// if the stored value is out of range.
    pub fn extraSize(n: Inode) u32 {
        if (n.raw.len <= 128) return 0;
        const e = n.get(u16, I.extra_isize);
        return if (e % 4 != 0 or e > n.raw.len - 128) 0 else e;
    }

    /// The start value for checksums of this inode's directory and extent blocks.
    pub fn blockSeed(n: Inode, fs_seed: u32) u32 {
        return crc.crc32cInt(crc.crc32cInt(fs_seed, u32, n.ino), u32, n.get(u32, I.generation));
    }

    fn hasHighCsum(n: Inode) bool {
        return n.raw.len > 128 and n.get(u16, I.extra_isize) >= 4;
    }

    pub fn checksum(n: Inode, fs_seed: u32) u32 {
        const zero2: [2]u8 = @splat(0);
        var c = n.blockSeed(fs_seed);
        c = crc.crc32c(c, n.raw[0..I.checksum_lo]);
        c = crc.crc32c(c, &zero2);
        c = crc.crc32c(c, n.raw[I.checksum_lo + 2 .. 128]);
        if (n.raw.len > 128) {
            c = crc.crc32c(c, n.raw[128..I.checksum_hi]);
            if (n.hasHighCsum()) c = crc.crc32c(c, &zero2) else c = crc.crc32c(c, n.raw[I.checksum_hi..][0..2]);
            c = crc.crc32c(c, n.raw[I.checksum_hi + 2 ..]);
        }
        return c;
    }

    pub fn checksumOk(n: Inode, geo: *const Geometry, fs_seed: u32) bool {
        if (!geo.metadataCsum()) return true;
        const c = n.checksum(fs_seed);
        if (n.get(u16, I.checksum_lo) != @as(u16, @truncate(c))) return false;
        return !n.hasHighCsum() or n.get(u16, I.checksum_hi) == @as(u16, @truncate(c >> 16));
    }

    pub fn seal(n: Inode, geo: *const Geometry, fs_seed: u32) void {
        if (!geo.metadataCsum()) return;
        const c = n.checksum(fs_seed);
        n.set(u16, I.checksum_lo, @truncate(c));
        if (n.hasHighCsum()) n.set(u16, I.checksum_hi, @truncate(c >> 16));
    }
};

/// One extent, decoded.
pub const Extent = struct {
    lblk: u32,
    len: u32,
    pblk: u64,
    unwritten: bool = false,

    pub const size = 12;
    pub const max_len = 32768;

    pub fn decode(b: *const [size]u8) Extent {
        const raw = rd(u16, b, 4);
        return .{
            .lblk = rd(u32, b, 0),
            .len = if (raw > max_len) raw - max_len else raw,
            .unwritten = raw > max_len,
            .pblk = rd(u32, b, 8) | @as(u64, rd(u16, b, 6)) << 32,
        };
    }

    pub fn encode(e: Extent, b: *[size]u8) void {
        wr(u32, b, 0, e.lblk);
        wr(u16, b, 4, @intCast(if (e.unwritten) e.len + max_len else e.len));
        wr(u16, b, 6, @truncate(e.pblk >> 32));
        wr(u32, b, 8, @truncate(e.pblk));
    }

    pub fn end(e: Extent) u64 {
        return @as(u64, e.lblk) + e.len;
    }
};

pub const ExtentIndex = struct {
    lblk: u32,
    child: u64,

    pub fn decode(b: *const [12]u8) ExtentIndex {
        return .{ .lblk = rd(u32, b, 0), .child = rd(u32, b, 4) | @as(u64, rd(u16, b, 8)) << 32 };
    }

    pub fn encode(x: ExtentIndex, b: *[12]u8) void {
        wr(u32, b, 0, x.lblk);
        wr(u32, b, 4, @truncate(x.child));
        wr(u16, b, 8, @truncate(x.child >> 32));
        wr(u16, b, 10, 0);
    }
};

pub const ExtentHeader = struct {
    entries: u16,
    max: u16,
    depth: u16,

    /// Read and bound-check a node: `node` is the whole block, or the inode's 60 bytes.
    pub fn parse(node: []const u8) error{BadExtentNode}!ExtentHeader {
        const h = try parseDeep(node);
        return if (h.depth > max_extent_depth) error.BadExtentNode else h;
    }

    /// As `parse`, but allows trees deeper than the kernel does, for a repair to flatten.
    pub fn parseDeep(node: []const u8) error{BadExtentNode}!ExtentHeader {
        const h: ExtentHeader = .{ .entries = rd(u16, node, 2), .max = rd(u16, node, 4), .depth = rd(u16, node, 6) };
        if (rd(u16, node, 0) != extent_magic or h.entries > h.max or h.max == 0 or h.max > capacity(node.len) or
            h.depth > 4 * max_extent_depth) return error.BadExtentNode;
        return h;
    }

    /// Whether `max` is what a node this size has, give or take the room for a checksum.
    pub fn plausibleMax(h: ExtentHeader, node_len: usize) bool {
        return @as(usize, h.max) + 2 >= capacity(node_len);
    }

    pub fn write(h: ExtentHeader, node: []u8) void {
        wr(u16, node, 0, extent_magic);
        wr(u16, node, 2, h.entries);
        wr(u16, node, 4, h.max);
        wr(u16, node, 6, h.depth);
        wr(u32, node, 8, 0);
    }

    pub fn capacity(node_len: usize) usize {
        return (node_len - 12) / 12;
    }
};

pub fn extentNodeCsum(seed: u32, node: []const u8) u32 {
    return crc.crc32c(seed, node[0..extentTail(node)]);
}

/// The offset of an extent block's checksum: straight after its last possible entry.
pub fn extentTail(node: []const u8) usize {
    return @min(12 + 12 * @as(usize, rd(u16, node, 4)), node.len - 4);
}

/// A directory record length, which cannot say 65536 in 16 bits and so encodes it.
pub fn decodeRecLen(raw: u16, block_size: u32) u32 {
    if (block_size < 65536) return raw;
    if (raw == 65535 or raw == 0) return 65536;
    return (raw & 65532) | @as(u32, raw & 3) << 16;
}

pub fn encodeRecLen(len: u32, block_size: u32) u16 {
    if (block_size < 65536 or len < 65536) return @intCast(len);
    return 65535;
}

/// The shortest record that holds a name of this length.
pub fn direntSize(name_len: usize) u32 {
    return @intCast((8 + name_len + 3) & ~@as(usize, 3));
}

pub const dir_tail_size = 12;

/// Whether the block ends in something shaped like a checksum tail.
pub fn hasDirTail(block: []const u8) bool {
    const t = block[block.len - dir_tail_size ..];
    return rd(u32, t, 0) == 0 and rd(u16, t, 4) == dir_tail_size and rd(u16, t, 6) == 0xDE00;
}

pub fn dirTailOk(seed: u32, block: []const u8) bool {
    const at = block.len - dir_tail_size;
    return hasDirTail(block) and rd(u32, block, at + 8) == crc.crc32c(seed, block[0..at]);
}

pub fn sealDirBlock(seed: u32, block: []u8) void {
    const at = block.len - dir_tail_size;
    wr(u32, block, at, 0);
    wr(u16, block, at + 4, dir_tail_size);
    wr(u16, block, at + 6, 0xDE00);
    wr(u32, block, at + 8, crc.crc32c(seed, block[0..at]));
}

/// An index block's checksum covers the entries in use, then the tail with its sum zeroed.
/// Null when the counts in the block leave no room for the tail.
pub fn dxCsum(seed: u32, block: []const u8, count_off: usize) ?u32 {
    const limit = rd(u16, block, count_off);
    const count = rd(u16, block, count_off + 2);
    const tail = count_off + @as(usize, limit) * 8;
    if (tail + 8 > block.len or count > limit) return null;
    const zero4: [4]u8 = @splat(0);
    var c = crc.crc32c(seed, block[0 .. count_off + @as(usize, count) * 8]);
    c = crc.crc32c(c, block[tail..][0..4]);
    return crc.crc32c(c, &zero4);
}

pub fn dxCsumOk(seed: u32, block: []const u8, count_off: usize) bool {
    const c = dxCsum(seed, block, count_off) orelse return false;
    return rd(u32, block, count_off + @as(usize, rd(u16, block, count_off)) * 8 + 4) == c;
}

pub fn sealDx(seed: u32, block: []u8, count_off: usize) void {
    const tail = count_off + @as(usize, rd(u16, block, count_off)) * 8;
    wr(u32, block, tail, 0);
    const c = dxCsum(seed, block, count_off) orelse return;
    wr(u32, block, tail + 4, c);
}

/// An attribute block's checksum, seeded with its own block number.
pub fn xattrBlockCsum(fs_seed: u32, blk: u64, block: []const u8) u32 {
    const zero4: [4]u8 = @splat(0);
    var c = crc.crc32cInt(fs_seed, u64, blk);
    c = crc.crc32c(c, block[0..16]);
    c = crc.crc32c(c, &zero4);
    return crc.crc32c(c, block[20..]);
}
