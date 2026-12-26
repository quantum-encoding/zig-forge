//! Pass 1: every inode, its attributes and its blocks; then what follows from having seen
//! them all: attribute block reference counts and blocks claimed more than once.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const edit = @import("edit.zig");
const jnl = @import("journal.zig");
const reader = @import("fs.zig");
const xattr = @import("xattr.zig");
const check = @import("check.zig");
const Bitmap = @import("bitmap.zig").Bitmap;
const Checker = check.Checker;
const Error = check.Error;
const rd = bytes.rd;
const wr = bytes.wr;
const S = f.S;
const I = f.I;
const Ino = f.Ino;
const IF = f.InodeFlags;

pub fn scan(c: *Checker) Error!void {
    const geo = &c.fs.geo;
    const block = try c.fs.allocBlock();
    defer c.gpa.free(block);
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    for (1..geo.first_ino) |i| _ = try c.inode_used.set(i);
    c.inode_used.clear(Ino.root);
    const per_block = geo.block_size / geo.inode_size;
    for (0..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        if (c.bad_itable.contains(g)) continue;
        const table = c.fs.desc(g).inodeTable();
        const limit = c.scanLimit(g);
        var i: u32 = 0;
        while (i < limit) : (i += 1) {
            if (i % per_block == 0) try c.fs.readBlock(table + i / per_block, block);
            const at = (i % per_block) * geo.inode_size;
            // An inode that was never written is all zero and has no checksum either.
            // The resize inode is judged even so: its feature says it must exist.
            const ino = g * geo.inodes_per_group + i + 1;
            if (bytes.isZero(block[at..][0..geo.inode_size]) and
                !(ino == Ino.resize and geo.hasCompat(f.Compat.resize_inode))) continue;
            @memcpy(raw, block[at..][0..geo.inode_size]);
            var one: One = .{ .c = c, .n = .{ .ino = ino, .raw = raw } };
            try one.check();
        }
    }
    if (c.large_files and !geo.hasRo(f.RoCompat.large_file)) {
        try c.report(.{ .kind = .inode_size });
        c.setFeature(S.ro_compat, f.RoCompat.large_file, true);
    }
}

/// The check of one inode.
const One = struct {
    c: *Checker,
    n: f.Inode,
    dirty: bool = false,
    /// Clusters charged to the inode so far.
    clusters: u64 = 0,
    policy: u32 = 0,
    /// The attribute block this inode was counted as a user of.
    counted: ?u64 = null,
    csum_ok: bool = true,

    const Keep = enum { keep, drop };

    fn check(o: *One) Error!void {
        const c = o.c;
        const n = o.n;
        o.csum_ok = n.checksumOk(&c.fs.geo, c.fs.seed);
        const keep = try o.examine();
        if (keep == .drop) try o.erase();
        if (!o.csum_ok and !o.dirty) {
            try c.report(.{ .kind = .inode_checksum, .ino = n.ino });
            o.dirty = true;
        }
        if (o.dirty) try c.fs.writeInode(n);
    }

    fn bad(o: *One, kind: @import("problem.zig").Kind) Error!void {
        try o.c.report(.{ .kind = kind, .ino = o.n.ino });
        o.dirty = true;
    }

    /// Delete the inode: no links, no flags, a deletion time.
    fn erase(o: *One) Error!void {
        const n = o.n;
        if (o.counted) |blk| {
            const e = o.c.ea_blocks.getPtr(blk).?;
            e.seen -= 1;
            if (e.seen == 0) {
                _ = o.c.ea_blocks.remove(blk);
                o.c.release(blk);
            }
        }
        n.set(u16, I.links, 0);
        n.set(u32, I.flags, 0);
        n.set(u32, I.dtime, o.c.deletionTime());
        if (n.ino < o.c.fs.geo.first_ino) {
            // Reserved inodes are looked at whatever their link count, so nothing may stay.
            @memset(n.raw, 0);
        } else o.c.inode_used.clear(n.ino);
        _ = o.c.info.remove(n.ino);
        o.dirty = true;
    }

    fn isQuota(o: *One) bool {
        const sb = &o.c.fs.sb;
        if (o.n.ino == Ino.usr_quota or o.n.ino == Ino.grp_quota) return true;
        return o.c.fs.geo.hasRo(f.RoCompat.quota) and o.n.ino == sb.get(u32, S.prj_quota_inum);
    }

    fn examine(o: *One) Error!Keep {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const sb = &c.fs.sb;

        const dtime = n.get(u32, I.dtime);
        if (c.low_dtime_check and dtime < geo.inodes_count and dtime != 0) {
            try o.bad(.inode_low_dtime);
            n.set(u32, I.dtime, if (n.links() != 0) 0 else c.deletionTime());
        }
        const ordinary = n.ino >= geo.first_ino and !o.isQuota();
        if (n.links() == 0 and ordinary) {
            if (n.get(u32, I.dtime) == 0 and n.mode() != 0) {
                try o.bad(.inode_no_dtime);
                n.set(u32, I.dtime, c.deletionTime());
            }
            return .keep;
        }

        if (try o.flags() == .drop) return .drop;

        const orphan_file = geo.hasCompat(f.Compat.orphan_file) and n.ino == sb.get(u32, S.orphan_file_inum);
        if (n.ino == Ino.bad_blocks) {
            const junk = n.mode() != 0 or n.uid() != 0 or n.gid() != 0 or n.links() != 0 or
                n.has(IF.inline_data) or n.fileAcl(geo) != 0;
            if (junk) {
                try o.bad(.bad_blocks_inode);
                @memset(n.raw, 0);
                return .keep;
            }
            return o.badBlocks();
        } else if (n.ino == Ino.resize) {
            return o.resizeInode();
        } else if (n.ino == Ino.journal) {
            const in_use = geo.hasCompat(f.Compat.has_journal) and sb.get(u32, S.journal_inum) == Ino.journal;
            if (!in_use) return o.mustBeEmpty(.journal_not_in_use);
            try o.reservedFile();
            return .keep;
        } else if (o.isQuota()) {
            const in_use = geo.hasRo(f.RoCompat.quota) and (n.ino == sb.get(u32, S.usr_quota_inum) or
                n.ino == sb.get(u32, S.grp_quota_inum) or n.ino == sb.get(u32, S.prj_quota_inum));
            if (!in_use) return o.mustBeEmpty(.inode_reserved_in_use);
            try o.reservedFile();
            return .keep;
        } else if (orphan_file) {
            try o.reservedFile();
            return .keep;
        } else if (n.ino < geo.first_ino and n.ino != Ino.root) {
            const wrong = if (n.ino == Ino.boot_loader) n.isDir() else n.mode() != 0;
            if (wrong) {
                try o.bad(.inode_reserved_mode);
                n.set(u16, I.mode, 0);
            }
            _ = try o.blocks();
            return .keep;
        }
        if (n.ino == Ino.root) {
            if (!n.isDir()) {
                try o.bad(.root_not_dir);
                return .drop;
            }
            if (n.links() == 0) return .keep;
        }
        if (n.get(u32, I.dtime) != 0) {
            try o.bad(.inode_dtime);
            n.set(u32, I.dtime, 0);
        }
        try o.zeroFields();
        try o.extraSpace();
        if (n.has(IF.encrypt) and !try o.encryptionOk()) {
            try o.bad(.inode_flag_encrypt);
            n.set(u32, I.flags, n.flags() & ~IF.encrypt);
        }
        switch (n.kind()) {
            f.Mode.dir, f.Mode.reg, f.Mode.lnk => {},
            else => if (try o.reallyDir()) {
                try o.bad(.inode_is_dir);
                n.set(u16, I.mode, f.Mode.dir | (n.mode() & 0o7777));
            },
        }
        if (!n.isReg() and !n.isDir() and o.reallyFile()) {
            try o.bad(.inode_mode);
            n.set(u16, I.mode, f.Mode.reg | (n.mode() & 0o7777));
        }
        switch (n.kind()) {
            f.Mode.dir, f.Mode.reg => {},
            f.Mode.lnk => if (!try o.linkOk()) {
                try o.bad(.inode_symlink);
                return .drop;
            },
            f.Mode.chr, f.Mode.blk, f.Mode.fifo, f.Mode.sock => if (try o.special() == .drop) return .drop,
            else => {
                try o.bad(.inode_mode);
                return .drop;
            },
        }
        const is_dir = n.isDir();
        if (is_dir) {
            try c.dir_index.put(c.gpa, n.ino, @intCast(c.dir_list.items.len));
            try c.dir_list.append(c.gpa, .{ .ino = n.ino, .first_block = c.dir_blocks.items.len });
        }
        const keep = try o.blocks();
        if (keep == .drop) {
            if (is_dir) {
                _ = c.dir_index.remove(n.ino);
                _ = c.dir_list.pop();
            }
            return .drop;
        }
        _ = try c.inode_used.set(n.ino);
        try c.info.put(c.gpa, n.ino, .{
            .links = n.links(),
            .file_type = f.Mode.dirType(n.mode()),
            .ea_inode = n.has(IF.ea_inode),
            .encrypted = n.has(IF.encrypt),
            .policy = o.policy,
        });
        return .keep;
    }

    /// A reserved inode that belongs to a feature and must be an ordinary file.
    fn reservedFile(o: *One) Error!void {
        _ = try o.c.inode_used.set(o.n.ino);
        if (!o.n.isReg()) {
            try o.bad(.inode_reserved_mode);
            o.n.set(u16, I.mode, f.Mode.reg | 0o600);
        }
        _ = try o.blocks();
        try o.c.info.put(o.c.gpa, o.n.ino, .{ .links = o.n.links(), .file_type = 1, .special = true });
    }

    fn mustBeEmpty(o: *One, kind: @import("problem.zig").Kind) Error!Keep {
        const n = o.n;
        if (n.links() != 0 or n.get(u32, I.blocks_lo) != 0 or rd(u32, n.blockArea(), 0) != 0) {
            try o.bad(kind);
            @memset(n.raw, 0);
        }
        return .keep;
    }

    /// Flags that contradict the filesystem's features, the file type or each other.
    fn flags(o: *One) Error!Keep {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const clear = struct {
            fn f(x: *One, bit: u32) void {
                x.n.set(u32, I.flags, x.n.flags() & ~bit);
            }
        }.f;
        if (n.has(IF.casefold) and (!n.isDir() or !geo.hasIncompat(f.Incompat.casefold))) {
            try o.bad(.inode_flag_casefold);
            clear(o, IF.casefold);
        }
        if (n.has(IF.ea_inode) and !n.isReg()) {
            try o.bad(.inode_flag_ea);
            clear(o, IF.ea_inode);
        }
        const root = f.ExtentHeader.parseDeep(n.blockArea());
        const has_tree = if (root) |_| true else |_| false;
        if (n.has(IF.inline_data) and n.has(IF.extents)) {
            try o.bad(.inode_flag_inline);
            const in_attr = (c.fs.inodeAttr(n, 7, "data") catch null) != null;
            clear(o, if (has_tree) IF.inline_data else IF.extents);
            if (!has_tree and !in_attr) {
                // Neither a tree nor inline data: if the pointers make sense it is a plain
                // block map, and what they point to should not be lost.
                // On a filesystem without both features the flags are garbage, and so is the rest.
                if (!geo.hasIncompat(f.Incompat.inline_data) or !geo.hasIncompat(f.Incompat.extents)) return .drop;
                clear(o, IF.inline_data);
                if (n.isReg() or n.isDir()) for (0..15) |i| {
                    const v = rd(u32, n.blockArea(), 4 * i);
                    if (v != 0 and !c.inRange(v)) return .drop;
                };
            }
        }
        if (n.has(IF.inline_data) and n.ino >= geo.first_ino) {
            const value = c.fs.inodeAttr(n, 7, "data") catch null;
            if (!geo.hasIncompat(f.Incompat.inline_data)) {
                try o.bad(.inode_flag_inline);
                if (value == null) return .drop;
                c.setFeature(S.incompat, f.Incompat.inline_data, true);
            } else if (value == null) {
                try o.bad(.inode_flag_inline);
                clear(o, IF.inline_data);
                // A device keeps its number there.
                if (n.isReg() or n.isDir() or n.isLnk()) {
                    n.setSize(0);
                    @memset(n.blockArea(), 0);
                }
            }
        }
        if (n.has(IF.extents) and !geo.hasIncompat(f.Incompat.extents)) {
            try o.bad(.inode_flag_extents);
            if (!has_tree) return .drop;
            c.setFeature(S.incompat, f.Incompat.extents, true);
        }
        if (geo.hasIncompat(f.Incompat.extents) and !n.has(IF.extents) and !n.has(IF.inline_data) and
            has_tree and (n.isReg() or n.isDir()))
        {
            try o.bad(.inode_flag_extents_missing);
            n.set(u32, I.flags, n.flags() | IF.extents);
        }
        return .keep;
    }

    fn zeroFields(o: *One) Error!void {
        const n = o.n;
        const geo = &o.c.fs.geo;
        const Field = struct { off: usize, len: usize, when: bool };
        const list = [_]Field{
            .{ .off = I.faddr, .len = 4, .when = true },
            .{ .off = I.size_hi, .len = 4, .when = n.isDir() and !geo.hasIncompat(f.Incompat.largedir) },
            .{ .off = I.file_acl_hi, .len = 2, .when = !geo.hurd and !geo.hasIncompat(f.Incompat.@"64bit") },
            .{ .off = I.blocks_hi, .len = 2, .when = !geo.hurd and !geo.hasRo(f.RoCompat.huge_file) },
        };
        for (list) |x| {
            if (!x.when or bytes.isZero(n.raw[x.off..][0..x.len])) continue;
            try o.bad(.inode_field_nonzero);
            @memset(n.raw[x.off..][0..x.len], 0);
        }
        if (n.has(IF.imagic) and !geo.hasCompat(f.Compat.imagic_inodes)) {
            try o.bad(.inode_flag_imagic);
            n.set(u32, I.flags, n.flags() & ~IF.imagic);
        }
    }

    /// The part of a large inode past byte 128: its size, attributes and time stamps.
    fn extraSpace(o: *One) Error!void {
        const c = o.c;
        const n = o.n;
        if (n.raw.len <= 128) return;
        const max: u32 = @intCast(n.raw.len - 128);
        const extra = n.get(u16, I.extra_isize);
        if (extra != 0 and (extra < 4 or extra > max or extra % 4 != 0)) {
            try o.bad(.inode_extra_isize);
            const want = c.fs.sb.get(u16, S.want_extra_isize);
            const v: u32 = if (extra < 4 or extra > max) (if (want >= 4 and want <= max and want % 4 == 0) want else @min(32, max)) else (extra + 3) & ~@as(u32, 3);
            n.set(u16, I.extra_isize, @intCast(v));
        }
        if (reader.inodeAttrs(n)) |it| {
            var refs: std.ArrayList(reader.Attr) = .empty;
            defer refs.deinit(c.gpa);
            var ok = try xattr.validArea(c.gpa, it, .inode, &refs);
            if (ok) if (try o.valueInodes(refs.items)) |k| {
                o.clusters += k;
            } else {
                ok = false;
            };
            if (!ok) {
                try o.bad(.xattr_inode);
                @memset(n.raw[128 + n.get(u16, I.extra_isize) ..], 0);
            }
        }
        const e = n.get(u16, I.extra_isize);
        const stamps = [_][2]usize{
            .{ I.atime, I.atime_extra }, .{ I.ctime, I.ctime_extra }, .{ I.mtime, I.mtime_extra }, .{ I.crtime, I.crtime_extra },
        };
        var wrong = false;
        for (stamps) |s| {
            if (s[1] + 4 > 128 + @as(usize, e) or s[1] + 4 > n.raw.len) continue;
            // Epoch 3 with a negative base would be the 24th century; kernels before 3.14
            // wrote it for dates before 1970.
            if (n.get(u32, s[0]) >> 31 != 0 and n.get(u32, s[1]) & 3 == 3) {
                wrong = true;
                n.set(u32, s[1], n.get(u32, s[1]) & ~@as(u32, 3));
            }
        }
        if (wrong) try o.bad(.inode_time_encoding);
    }

    /// Judge attribute values kept in other inodes; returns the clusters they are charged as,
    /// or null if one is invalid. References are counted only when all are good.
    fn valueInodes(o: *One, refs: []const reader.Attr) Error!?u64 {
        const c = o.c;
        const geo = &c.fs.geo;
        if (refs.len == 0) return 0;
        if (!geo.hasIncompat(f.Incompat.ea_inode)) {
            try c.report(.{ .kind = .xattr_value_inode, .ino = o.n.ino });
            c.setFeature(S.incompat, f.Incompat.ea_inode, true);
        }
        const buf = try c.gpa.alloc(u8, geo.inode_size);
        defer c.gpa.free(buf);
        var total: u64 = 0;
        for (refs) |a| {
            if (a.value_ino < geo.first_ino or a.value_ino > geo.inodes_count) return null;
            const v = c.fs.readInode(a.value_ino, buf) catch |e| switch (e) {
                error.Corrupt, error.OutOfBounds => return null,
                else => return e,
            };
            if (a.value_size == 0 or a.value_size != v.size()) return null;
            // The entry's hash covers the value's own hash, which its inode keeps as atime.
            const h = v.raw[I.atime..][0..4];
            if (a.hash == xattr.entryHash(a.name, h, false) or a.hash == xattr.entryHash(a.name, h, true)) {
                const cluster = @as(u64, geo.block_size) * geo.cluster_ratio;
                total += (a.value_size + cluster - 1) / cluster;
            } else if (v.get(u32, I.mtime) != o.n.ino or v.get(u32, I.generation) != o.n.get(u32, I.generation)) return null;
            if (!v.has(IF.ea_inode)) {
                try c.report(.{ .kind = .inode_flag_ea, .ino = a.value_ino });
                v.set(u32, I.flags, v.flags() | IF.ea_inode);
                try c.fs.writeInode(v);
            }
        }
        for (refs) |a| {
            const r = try c.ea_refs.getOrPutValue(c.gpa, a.value_ino, 0);
            r.value_ptr.* +|= 1;
        }
        return total;
    }

    fn encryptionOk(o: *One) Error!bool {
        const c = o.c;
        if (c.fs.inodeAttr(o.n, 9, "c") catch null) |v| return o.context(v);
        const acl = o.n.fileAcl(&c.fs.geo);
        if (acl == 0 or !c.inRange(acl)) return false;
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        try c.fs.readBlock(acl, buf);
        var it = reader.blockAttrs(buf) catch return false;
        while (it.next() catch return false) |a| {
            if (a.index == 9 and std.mem.eql(u8, a.name, "c")) return o.context(it.value(a) catch return false);
        }
        return false;
    }

    fn context(o: *One, v: []const u8) bool {
        if (!(v.len == 28 and v[0] == 1 or v.len == 40 and v[0] == 2)) return false;
        o.policy = @import("crc.zig").crc32c(~@as(u32, 0), v[0 .. v.len - 16]);
        return true;
    }

    /// A special file, or a link too short to need a block, with an extent tree: only the
    /// type can be wrong.
    fn reallyFile(o: *One) bool {
        const n = o.n;
        if (!n.has(IF.extents) or n.has(IF.inline_data) or n.size() == 0 or (n.isLnk() and (n.size() >= I.block_len or n.has(IF.encrypt)))) return false;
        const h = f.ExtentHeader.parse(n.blockArea()) catch return false;
        return h.entries != 0 and h.depth <= f.max_extent_depth and
            o.c.inRange(if (h.depth == 0) f.Extent.decode(n.blockArea()[12..24]).pblk else f.ExtentIndex.decode(n.blockArea()[12..24]).child);
    }

    /// A special file whose first block is this inode's own "." and "..": a directory whose
    /// mode was damaged.
    fn reallyDir(o: *One) Error!bool {
        const c = o.c;
        const n = o.n;
        const m = c.fs.map(n, 0) catch |e| switch (e) {
            error.InputOutput, error.OutOfMemory => return e,
            else => return false,
        };
        const blk = m.pblk orelse return false;
        if (!c.inRange(blk) or c.isMeta(blk)) return false;
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        try c.fs.readBlock(blk, buf);
        return rd(u32, buf, 0) == n.ino and rd(u16, buf, 4) == 12 and buf[6] == 1 and buf[8] == '.' and
            rd(u32, buf, 12) != 0 and rd(u32, buf, 12) <= c.fs.geo.inodes_count and rd(u16, buf, 16) >= 12 and
            rd(u16, buf, 16) % 4 == 0 and buf[18] == 2 and std.mem.eql(u8, buf[20..22], "..");
    }

    fn special(o: *One) Error!Keep {
        const n = o.n;
        const fl = n.flags();
        if (fl & (IF.index | IF.extents) != 0 or
            (fl & (IF.immutable | IF.append) != 0 and !bytes.isZero(n.blockArea()[16..])))
        {
            try o.bad(.inode_device);
            return .drop;
        }
        if (fl & IF.inline_data != 0) {
            try o.bad(.inode_flag_special);
            n.set(u32, I.flags, n.flags() & ~IF.inline_data);
        }
        if (fl & (IF.immutable | IF.append) != 0) {
            try o.bad(.inode_flag_immutable);
            n.set(u32, I.flags, n.flags() & ~(IF.immutable | IF.append));
        }
        if (n.size() != 0) {
            try o.bad(.inode_special_size);
            n.setSize(0);
        }
        return .keep;
    }

    fn linkOk(o: *One) Error!bool {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const text_len = n.size();
        if (text_len == 0 or text_len > 0xffffffff or n.has(IF.index)) return false;
        if (n.has(IF.immutable) or n.has(IF.append)) {
            try o.bad(.inode_flag_immutable);
            n.set(u32, I.flags, n.flags() & ~(IF.immutable | IF.append));
        }
        if (n.has(IF.inline_data)) {
            const v = c.fs.inodeAttr(n, 7, "data") catch return false;
            return text_len == I.block_len + (v orelse return false).len;
        }
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        var text: []const u8 = n.blockArea();
        if (reader.noBlocks(geo, n) and text_len < I.block_len and n.has(IF.extents)) {
            try o.bad(.inode_flag_extents);
            n.set(u32, I.flags, n.flags() & ~IF.extents);
        }
        if (!reader.isFastLink(geo, n)) {
            var blk: u64 = rd(u32, text, 0);
            if (n.has(IF.extents)) {
                const h = f.ExtentHeader.parse(text) catch return false;
                const e: f.Extent = .decode(text[12..24]);
                if (h.entries != 1 or h.depth != 0 or e.lblk != 0 or e.len != 1) return false;
                blk = e.pblk;
            } else if (!bytes.isZero(text[4..])) return false;
            if (!c.inRange(blk)) return false;
            try c.fs.readBlock(blk, buf);
            text = buf;
        }
        const len: usize = if (n.has(IF.encrypt)) @as(usize, rd(u16, text, 0)) + 2 else std.mem.indexOfScalar(u8, text, 0) orelse text.len;
        return len < text.len and len == text_len;
    }

    /// The attribute block, the file's blocks, and the size and block count they imply.
    fn blocks(o: *One) Error!Keep {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        // Decided before the attribute block is judged: dropping that changes the very block
        // count that tells a link in the inode from one in a block.
        const fast = n.isLnk() and reader.isFastLink(geo, n);
        try o.attrBlock();

        var w: Walk = .{ .c = c, .n = n, .is_dir = n.isDir() };
        defer w.deinit();
        w.end = (n.size() +| (geo.block_size - 1)) >> geo.log_block_size;
        if (c.truncate.contains(n.ino)) {
            w.cut = w.end;
        } else if (c.opt.cut) |cut| if (cut.contains(n.ino)) {
            w.cut = w.end;
            w.keep_unwritten = true;
        };
        const kind = n.kind();
        const mapped = !n.has(IF.inline_data) and switch (kind) {
            f.Mode.reg, f.Mode.dir => true,
            f.Mode.lnk => !fast,
            // Devices keep a number there, and reserved inodes without a type nothing at all.
            else => false,
        };
        if (mapped) {
            const area: [I.block_len]u8 = n.blockArea()[0..I.block_len].*;
            (if (n.has(IF.extents)) w.extentRoot() else w.indirectRoot()) catch |e| switch (e) {
                error.Junk => {
                    try w.junk(area);
                    o.dirty = true;
                    return .keep;
                },
                else => |x| return x,
            };
            if (w.dirty) o.dirty = true;
            if (w.edited) {
                const tree = try c.gpa.dupe(u64, w.tree.items);
                errdefer c.gpa.free(tree);
                try c.edits.append(c.gpa, .{ .ino = n.ino, .area = area, .tree = tree });
            }
        }
        o.clusters += w.clusters;

        if (n.has(IF.index)) {
            if (!w.is_dir or !geo.hasCompat(f.Compat.dir_index)) {
                try o.bad(.inode_flag_index);
                n.set(u32, I.flags, n.flags() & ~IF.index);
            }
        }
        if (w.is_dir) {
            if (!n.has(IF.inline_data) and w.extents.items.len == 0) {
                try o.bad(.dir_empty);
                return .drop;
            }
            const d = &c.dir_list.items[c.dir_list.items.len - 1];
            for (w.extents.items) |e| for (0..e.len) |k| {
                try c.dir_blocks.append(c.gpa, .{ .lblk = @intCast(e.lblk + k), .pblk = e.pblk + k });
            };
            d.block_count = c.dir_blocks.items.len - d.first_block;
            d.rebuild = w.collapsed;
        }
        if (w.keep_unwritten) try o.clearTail(&w);
        try o.size(&w);
        const sectors = o.clusters * geo.cluster_ratio * (geo.block_size / 512);
        // The count of a file whose blocks past the end go next is right once they are gone.
        if (!geo.hurd and n.sectors(geo) != sectors and !c.past_end.contains(n.ino)) {
            // Freeing blocks past the end changes the count by design.
            if (w.cut == null) try c.report(.{ .kind = .inode_blocks, .ino = n.ino, .found = n.sectors(geo), .expected = sectors });
            n.setSectors(geo, sectors);
            o.dirty = true;
        }
        if (geo.hasRo(f.RoCompat.bigalloc) and mapped and !n.has(IF.extents) and w.extents.items.len != 0 and (n.isReg() or w.is_dir))
            try c.report(.{ .kind = .inode_block_mapped, .ino = n.ino });
        if (n.isReg() and n.size() > 0x7fffffff) c.large_files = true;
        return .keep;
    }

    fn size(o: *One, w: *const Walk) Error!void {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const have = n.size();
        const mapped: u64 = @intCast(w.last_lblk + 1);
        if (o.unfinished(w)) return c.past_end.put(c.gpa, n.ino, have);
        const wrong = if (n.isLnk()) false else if (n.has(IF.inline_data)) blk: {
            // A size that no file with a block map could have, as e2fsck has it.
            if (!w.is_dir and have <= geo.maxIndirect() << geo.log_block_size) break :blk false;
            const v = c.fs.inodeAttr(n, 7, "data") catch null;
            var want = I.block_len + if (v) |x| x.len else 0;
            if (!w.is_dir and bytes.isZero(n.blockArea()) and (v == null or bytes.isZero(v.?))) want = 0;
            if (have != want) {
                try c.report(.{ .kind = .inode_size, .ino = n.ino, .found = have, .expected = want });
                n.setSize(want);
                o.dirty = true;
            }
            break :blk false;
        } else if (w.is_dir) blk: {
            const nb = have >> geo.log_block_size;
            break :blk have % geo.block_size != 0 or nb > mapped or mapped - nb > c.fs.sb.raw[0xCD];
        } else if (w.last_init >= 0 and have < @as(u64, @intCast(w.last_init)) << geo.log_block_size and !n.has(IF.verity))
            w.cut == null
        else if (n.has(IF.extents))
            have > (@as(u64, 1) << (32 + @as(u6, geo.log_block_size))) - 1
        else
            have > (geo.maxIndirect() << geo.log_block_size) - 1 and (n.isReg() or n.ino < geo.first_ino);
        if (!wrong) return;
        const want = mapped << geo.log_block_size;
        try c.report(.{ .kind = .inode_size, .ino = n.ino, .found = have, .expected = want });
        if (want > have) try c.grown.put(c.gpa, n.ino, have);
        n.setSize(want);
        o.dirty = true;
    }

    /// Whether the file grew and the power went before its size said so: the blocks past the end
    /// were never confirmed to anybody, and may hold what another file had there before.
    fn unfinished(o: *One, w: *const Walk) bool {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const sb = &c.fs.sb;
        if (c.opt.cut == null or w.cut != null or w.last_init < 0 or @as(u64, @intCast(w.last_init)) < w.end) return false;
        if (!n.isReg() or n.ino < geo.first_ino or n.has(IF.inline_data | IF.verity | IF.ea_inode | IF.compr)) return false;
        if (o.isQuota() or n.ino == sb.get(u32, S.orphan_file_inum)) return false;
        if (geo.hasRo(f.RoCompat.shared_blocks)) return false;
        // The size itself could be what is damaged, and with it goes the file. The checksum
        // covers it. Without one, the inode's own block count is the second witness: it is
        // written together with the size, and may not count more than the size leaves.
        if (geo.metadataCsum()) return o.csum_ok;
        var within = o.clusters - w.clusters + w.tree_within;
        var prev: ?u64 = null;
        for (w.extents.items) |e| {
            const len = if (e.unwritten) e.len else @min(e.len, w.end -| e.lblk);
            if (len == 0) continue;
            const first = geo.clusterOf(e.pblk);
            const last = geo.clusterOf(e.pblk + len - 1);
            within += last - first + @intFromBool(prev != first);
            prev = last;
        }
        return n.sectors(geo) <= within * geo.cluster_ratio * (geo.block_size / 512);
    }

    /// What lies behind the end in the last block shows when the file grows.
    fn clearTail(o: *One, w: *const Walk) Error!void {
        const c = o.c;
        const geo = &c.fs.geo;
        const tail: usize = @intCast(o.n.size() % geo.block_size);
        // Of an encrypted block every byte is needed.
        if (tail == 0 or o.n.has(IF.encrypt)) return;
        for (w.extents.items) |e| {
            if (e.unwritten or e.lblk >= w.end or e.end() < w.end) continue;
            const blk = e.pblk + (w.end - 1 - e.lblk);
            const buf = try c.fs.allocBlock();
            defer c.gpa.free(buf);
            try c.fs.readBlock(blk, buf);
            if (bytes.isZero(buf[tail..])) return;
            @memset(buf[tail..], 0);
            try c.fs.writeBlock(blk, buf);
        }
    }

    fn attrBlock(o: *One) Error!void {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        const blk = n.fileAcl(geo);
        if (blk == 0) return;
        if (!geo.hasCompat(f.Compat.ext_attr) or !c.inRange(blk)) {
            try c.report(.{ .kind = .xattr_block, .ino = n.ino, .block = blk });
            n.setFileAcl(0);
            o.dirty = true;
            return;
        }
        if (c.ea_blocks.getPtr(blk)) |e| {
            e.seen += 1;
            o.counted = blk;
            o.clusters += e.clusters;
            return;
        }
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        try c.fs.readBlock(blk, buf);
        var refs: std.ArrayList(reader.Attr) = .empty;
        defer refs.deinit(c.gpa);
        const value_clusters: ?u64 = if (reader.blockAttrs(buf)) |it|
            (if (try xattr.validArea(c.gpa, it, .block, &refs)) try o.valueInodes(refs.items) else null)
        else |_|
            null;
        const vc = value_clusters orelse {
            try c.report(.{ .kind = .xattr_block, .ino = n.ino, .block = blk });
            n.setFileAcl(0);
            o.dirty = true;
            return;
        };
        if (geo.metadataCsum() and rd(u32, buf, 16) != f.xattrBlockCsum(c.fs.seed, blk, buf)) {
            try c.report(.{ .kind = .xattr_block_checksum, .ino = n.ino, .block = blk });
            wr(u32, buf, 16, f.xattrBlockCsum(c.fs.seed, blk, buf));
            if (!c.used.get(geo.clusterOf(blk))) {
                try c.keepOriginal(blk);
                try c.fs.writeBlock(blk, buf);
            }
        }
        try c.ea_blocks.put(c.gpa, blk, .{ .stored = rd(u32, buf, 4), .seen = 1, .clusters = 1 + vc });
        o.counted = blk;
        _ = try c.claim(blk);
        o.clusters += 1 + vc;
    }

    /// The bad block list: an indirect map whose data pointers are blocks nobody may use.
    fn badBlocks(o: *One) Error!Keep {
        const c = o.c;
        if (o.n.has(IF.extents)) {
            try o.bad(.bad_blocks_inode);
            @memset(o.n.raw, 0);
            return .keep;
        }
        var w: Walk = .{ .c = c, .n = o.n, .is_dir = false, .bad_list = true };
        defer w.deinit();
        const area: [I.block_len]u8 = o.n.blockArea()[0..I.block_len].*;
        w.indirectRoot() catch |e| switch (e) {
            error.Junk => {
                try w.junk(area);
                o.dirty = true;
                return .keep;
            },
            else => |x| return x,
        };
        if (w.dirty) o.dirty = true;
        const sectors = (w.clusters) * (c.fs.geo.block_size / 512);
        if (o.n.sectors(&c.fs.geo) != sectors and o.n.sectors(&c.fs.geo) != 0) {
            try c.report(.{ .kind = .inode_blocks, .ino = o.n.ino, .found = o.n.sectors(&c.fs.geo), .expected = sectors });
            o.n.setSectors(&c.fs.geo, sectors);
            o.dirty = true;
        }
        return .keep;
    }

    /// The resize inode owns the reserved descriptor blocks through one double indirect
    /// block; its whole content follows from the geometry.
    fn resizeInode(o: *One) Error!Keep {
        const c = o.c;
        const n = o.n;
        const geo = &c.fs.geo;
        if (!geo.hasCompat(f.Compat.resize_inode)) return o.mustBeEmpty(.resize_inode);
        const dind = rd(u32, n.blockArea(), 4 * 13);
        const good = n.isReg() and n.links() != 0 and bytes.isZero(n.blockArea()[0..52]) and rd(u32, n.blockArea(), 56) == 0 and
            c.inRange(dind) and !c.isMeta(dind) and try resizeMapOk(c, dind);
        if (!good) {
            try o.bad(.resize_inode);
            // Growing online is all it is for; without it the filesystem is whole.
            @memset(n.raw, 0);
            c.setFeature(S.compat, f.Compat.resize_inode, false);
            c.fs.sb.set(u16, S.reserved_gdt_blocks, 0);
            c.quiet_counts = true;
            return .keep;
        }
        for ([_]struct { u32, @import("problem.zig").Kind }{
            .{ IF.extents, .inode_flag_extents }, .{ IF.inline_data, .inode_flag_inline },
        }) |x| if (n.has(x[0])) {
            // Its map is there, so it is neither.
            try o.bad(x[1]);
            n.set(u32, I.flags, n.flags() & ~x[0]);
        };
        if (n.fileAcl(geo) != 0) {
            try c.report(.{ .kind = .xattr_block, .ino = n.ino, .block = n.fileAcl(geo) });
            n.setFileAcl(0);
            o.dirty = true;
        }
        if (n.size() > geo.maxIndirect() << geo.log_block_size) {
            const p: u64 = geo.ptrsPerBlock();
            const want = (12 + p + p * p) << geo.log_block_size;
            try c.report(.{ .kind = .inode_size, .ino = n.ino, .found = n.size(), .expected = want });
            n.setSize(want);
            o.dirty = true;
        }
        if (n.size() > 0x7fffffff) c.large_files = true;
        _ = try c.claim(dind);
        _ = try c.meta.set(geo.clusterOf(dind));
        const sectors = resizeBlocks(geo) * geo.cluster_ratio * (geo.block_size / 512);
        if (n.sectors(geo) != sectors) {
            try c.report(.{ .kind = .inode_blocks, .ino = n.ino, .found = n.sectors(geo), .expected = sectors });
            n.setSectors(geo, sectors);
            o.dirty = true;
        }
        return .keep;
    }
};

/// Blocks charged to the resize inode: the double indirect one, and every reserved block.
pub fn resizeBlocks(geo: *const f.Geometry) u64 {
    var copies: u64 = 0;
    for (0..geo.groups) |g| copies += @intFromBool(geo.hasSuper(@intCast(g)));
    return 1 + geo.reserved_gdt * copies;
}

/// What the double indirect block must hold; and for reserved block `i`, `resizeLeaf`.
pub fn resizeDind(geo: *const f.Geometry, buf: []u8) void {
    @memset(buf, 0);
    const p = geo.ptrsPerBlock();
    const first = geo.superBlock(0) + 1 + geo.desc_blocks;
    for (0..geo.reserved_gdt) |i| wr(u32, buf, 4 * ((geo.desc_blocks + i) % p), @intCast(first + i));
}

pub fn resizeLeaf(geo: *const f.Geometry, i: u32, buf: []u8) void {
    @memset(buf, 0);
    const blk = geo.superBlock(0) + 1 + geo.desc_blocks + i;
    var at: usize = 0;
    for (1..geo.groups) |gi| {
        if (!geo.hasSuper(@intCast(gi))) continue;
        if (at + 4 > buf.len) break;
        wr(u32, buf, at, @truncate(blk + @as(u64, gi) * geo.blocks_per_group));
        at += 4;
    }
}

fn resizeMapOk(c: *Checker, dind: u64) Error!bool {
    const geo = &c.fs.geo;
    const have = try c.fs.allocBlock();
    defer c.gpa.free(have);
    const want = try c.fs.allocBlock();
    defer c.gpa.free(want);
    try c.fs.readBlock(dind, have);
    resizeDind(geo, want);
    if (!std.mem.eql(u8, have, want)) return false;
    for (0..geo.reserved_gdt) |i| {
        try c.fs.readBlock(geo.superBlock(0) + 1 + geo.desc_blocks + i, have);
        resizeLeaf(geo, @intCast(i), want);
        if (!std.mem.eql(u8, have, want)) return false;
    }
    return true;
}

const JunkError = Error || error{Junk};

/// Follows a file's block map, claiming every block and dropping what is invalid.
const Walk = struct {
    c: *Checker,
    n: f.Inode,
    is_dir: bool,
    /// The bad block list: its data blocks are only claimed, and may be anywhere.
    bad_list: bool = false,
    /// Free everything from this logical block on.
    cut: ?u64 = null,
    /// But not what was allocated ahead of need, which reads as zeros.
    keep_unwritten: bool = false,
    /// The first logical block past the end of the file.
    end: u64 = std.math.maxInt(u64),
    /// Blocks of `tree` that the file needs up to its end.
    tree_within: u64 = 0,
    /// The mapping as it stands after dropping the invalid parts.
    extents: std.ArrayList(f.Extent) = .empty,
    /// Extent tree or indirect blocks.
    tree: std.ArrayList(u64) = .empty,
    /// The extent tree must be rewritten from `extents`.
    rewrite: bool = false,
    dirty: bool = false,
    /// A block of `tree` was changed in place.
    edited: bool = false,
    /// A block of `tree` was already something else's. It must not be written to; the next
    /// run corrects this file's own copy.
    tree_shared: bool = false,
    /// Claims of clusters that were already claimed, and the cost of reading such again.
    repeats: u64 = 0,
    /// Which entry of the inode is being followed.
    root_slot: usize = 0,
    collapsed: bool = false,
    clusters: u64 = 0,
    last_lblk: i64 = -1,
    last_init: i64 = -1,
    next_lblk: u64 = 0,
    prev_cluster: ?u64 = null,

    fn deinit(w: *Walk) void {
        w.extents.deinit(w.c.gpa);
        w.tree.deinit(w.c.gpa);
    }

    fn bad(w: *Walk, kind: @import("problem.zig").Kind, blk: ?u64) Error!void {
        try w.c.report(.{ .kind = kind, .ino = w.n.ino, .block = blk });
    }

    /// The largest logical block this kind of file may map, plus one.
    fn maxLblk(w: *const Walk) u64 {
        const geo = &w.c.fs.geo;
        if (w.n.isLnk()) return 1;
        if (w.is_dir and !geo.hasIncompat(f.Incompat.largedir)) return @as(u64, 1) << (31 - geo.log_block_size);
        // The kernel keeps the last number for itself, and a size could not reach past it.
        return (1 << 32) - 1;
    }

    /// Accept one run of data blocks. False if it had to be dropped.
    fn data(w: *Walk, e0: f.Extent) JunkError!bool {
        const c = w.c;
        const geo = &c.fs.geo;
        var e = e0;
        const ratio = geo.cluster_ratio;
        const first = geo.clusterOf(e.pblk);
        if (c.used.get(first) and try w.exhausted(e.pblk)) return false;
        if (w.is_dir and e.lblk > w.next_lblk) {
            // Readers skip holes but the kernel objects to them; close the gap.
            try w.bad(.dir_hole, w.next_lblk);
            e.lblk = @intCast(w.next_lblk);
            w.collapsed = true;
        }
        // A logical cluster lives in one physical cluster, at matching offsets.
        const split = w.prev_cluster != null and w.last_lblk >= 0 and
            @as(u64, @intCast(w.last_lblk)) / ratio == e.lblk / ratio and w.prev_cluster.? != first;
        if (ratio > 1 and ((e.lblk ^ e.pblk) & (ratio - 1) != 0 or split)) {
            try w.bad(.block_misaligned, e.pblk);
            _ = try c.dup.set(first);
            c.any_dup = true;
        }
        const last = geo.clusterOf(e.pblk + e.len - 1);
        for (first..last + 1) |k| {
            if (ratio > 1 and w.prev_cluster == k) continue;
            if (!try c.claim(k * ratio)) w.repeats += 1;
            w.clusters += 1;
        }
        w.prev_cluster = last;
        w.next_lblk = e.end();
        w.last_lblk = @intCast(e.end() - 1);
        if (!e.unwritten) w.last_init = w.last_lblk;
        // Indirect maps come one block at a time.
        if (w.extents.items.len > 0) {
            const p = &w.extents.items[w.extents.items.len - 1];
            if (!w.n.has(IF.extents) and p.end() == e.lblk and p.pblk + p.len == e.pblk and p.len < f.Extent.max_len) {
                p.len += e.len;
                return true;
            }
        }
        try w.extents.append(c.gpa, e);
        return true;
    }

    // ---- extent trees ----

    fn extentRoot(w: *Walk) JunkError!void {
        const root = w.n.blockArea();
        const h = f.ExtentHeader.parseDeep(root) catch {
            try w.bad(.extent_node, null);
            f.ExtentHeader.write(.{ .entries = 0, .max = 4, .depth = 0 }, root);
            @memset(root[12..], 0);
            w.dirty = true;
            return;
        };
        if (h.depth > f.max_extent_depth or !h.plausibleMax(root.len)) {
            try w.bad(.extent_node, null);
            w.rewrite = true;
        }
        try w.extentNode(root, h, 1 << 32);
        if ((w.rewrite or w.collapsed) and !w.tree_shared) {
            for (w.tree.items) |b| try w.c.keepOriginal(b);
            var spare = try w.tree.clone(w.c.gpa);
            defer spare.deinit(w.c.gpa);
            w.edited = spare.items.len != 0;
            // What is left always fits in the tree blocks it came from.
            var pool: Pool = .{ .c = w.c, .blocks = &spare, .fallback = false };
            const before = w.tree.items.len;
            const used = edit.writeExtentTree(w.c.fs, w.n, w.extents.items, pool.source()) catch |e| switch (e) {
                error.NoSpace => {
                    try w.bad(.block_shared_unresolved, null);
                    return;
                },
                else => return e,
            };
            for (spare.items) |b| w.c.release(b);
            w.clusters -= before - used;
            w.dirty = true;
        }
    }

    fn extentNode(w: *Walk, node: []const u8, h: f.ExtentHeader, end: u64) JunkError!void {
        const c = w.c;
        const geo = &c.fs.geo;
        const child: []u8 = if (h.depth > 0) try c.fs.allocBlock() else &.{};
        defer c.gpa.free(child);
        const top = node.ptr == w.n.blockArea().ptr;
        for (0..h.entries) |i| {
            if (top) w.root_slot = i;
            const slot = node[12 + 12 * i ..][0..12];
            // The next entry bounds this one, unless it is the next one that is out of place.
            const next: u64 = if (i + 1 < h.entries) rd(u32, node, 12 + 12 * (i + 1)) else end;
            const limit = if (next > rd(u32, slot, 0)) @min(end, next) else end;
            if (h.depth == 0) {
                var e: f.Extent = .decode(slot);
                const kind: ?@import("problem.zig").Kind = if (e.len == 0 or !c.inRange(e.pblk) or e.len > geo.blocks_count - e.pblk)
                    .extent_range
                else if (e.lblk < w.next_lblk or e.end() > limit or e.end() > 1 << 32)
                    .extent_order
                else if (e.end() > w.maxLblk())
                    .block_too_far
                else
                    null;
                if (kind) |k| {
                    try w.bad(k, e.pblk);
                    w.rewrite = true;
                    continue;
                }
                if (w.cut) |cut| if (e.end() > cut and !(w.keep_unwritten and e.unwritten)) {
                    w.rewrite = true;
                    if (e.lblk >= cut) continue;
                    e.len = @intCast(cut - e.lblk);
                };
                if (w.is_dir and e.unwritten) {
                    try w.bad(.extent_unwritten_dir, e.pblk);
                    e.unwritten = false;
                    w.rewrite = true;
                }
                if (!try w.data(e)) w.rewrite = true;
                continue;
            }
            const x: f.ExtentIndex = .decode(slot);
            if (!c.inRange(x.child) or x.lblk < w.next_lblk) {
                try w.bad(if (c.inRange(x.child)) .extent_order else .extent_range, x.child);
                w.rewrite = true;
                continue;
            }
            const taken = c.used.get(geo.clusterOf(x.child));
            if (taken) w.draw(geo.block_size / 12);
            if (taken and try w.exhausted(x.child)) {
                w.rewrite = true;
                continue;
            }
            try c.fs.readBlock(x.child, child);
            const ch = f.ExtentHeader.parseDeep(child) catch null;
            if (ch == null or ch.?.depth != h.depth - 1 or ch.?.entries == 0) {
                try w.bad(.extent_node, x.child);
                w.rewrite = true;
                continue;
            }
            if (geo.metadataCsum() and rd(u32, child, f.extentTail(child)) != f.extentNodeCsum(w.n.blockSeed(c.fs.seed), child)) {
                try w.bad(.extent_checksum, x.child);
                w.rewrite = true;
            }
            if (rd(u32, child, 12) != x.lblk) {
                try w.bad(.extent_index_start, x.child);
                w.rewrite = true;
            }
            if (!ch.?.plausibleMax(child.len)) {
                try w.bad(.extent_node, x.child);
                w.rewrite = true;
            }
            if (!try c.claim(x.child)) w.tree_shared = true;
            w.clusters += 1;
            try w.tree.append(c.gpa, x.child);
            w.tree_within += @intFromBool(x.lblk < w.end);
            try w.extentNode(child, ch.?, limit);
        }
    }

    // ---- indirect blocks ----

    fn indirectRoot(w: *Walk) JunkError!void {
        const p: u64 = w.c.fs.geo.ptrsPerBlock();
        const root = w.n.blockArea();
        var lblk: u64 = 0;
        var span: u64 = 1;
        for (0..15) |i| {
            const level: u32 = if (i < 12) 0 else @intCast(i - 11);
            if (level > 0) span = if (level == 1) p else span * p;
            const v = rd(u32, root, 4 * i);
            w.root_slot = i;
            if (v != 0 and !try w.pointer(v, level, lblk, span)) {
                wr(u32, root, 4 * i, 0);
                w.dirty = true;
            }
            lblk += span;
        }
        if (w.collapsed and !w.tree_shared) {
            for (w.tree.items) |b| try w.c.keepOriginal(b);
            var spare = try w.tree.clone(w.c.gpa);
            defer spare.deinit(w.c.gpa);
            w.edited = spare.items.len != 0;
            var pool: Pool = .{ .c = w.c, .blocks = &spare, .fallback = false };
            const before = w.tree.items.len;
            const used = edit.writeIndirect(w.c.fs, w.n, w.extents.items, pool.source()) catch |e| switch (e) {
                error.NoSpace => {
                    try w.bad(.block_shared_unresolved, null);
                    return;
                },
                else => return e,
            };
            for (spare.items) |b| w.c.release(b);
            w.clusters -= before - used;
            w.dirty = true;
        }
    }

    fn draw(w: *Walk, n: u32) void {
        w.repeats += n;
        w.c.dup_budget -|= n;
    }

    /// Whether no more repeated claims can be looked at. A file that makes too many is the
    /// one at fault, and does not leave the others without.
    fn exhausted(w: *Walk, blk: u64) JunkError!bool {
        const c = w.c;
        if (w.repeats > c.fs.geo.blocks_count / 4 + 1024) {
            c.dup_budget +|= w.repeats;
            w.repeats = 0;
            return error.Junk;
        }
        if (c.dup_budget != 0) return false;
        // Whose block this really is remains open, so this must not count as a repair.
        c.gave_up = true;
        try w.bad(.block_shared_unresolved, blk);
        return true;
    }

    /// Give up a part of the mapping that repeats itself beyond all sense, named by its
    /// place in the inode. What was read of it left claims behind, hence another run.
    fn junk(w: *Walk, area: [I.block_len]u8) Error!void {
        const c = w.c;
        const root = w.n.blockArea();
        @memcpy(root, &area);
        for (w.tree.items) |b| if (c.originals.get(b)) |old| try c.fs.writeBlock(b, old);
        try w.bad(.block_shared, null);
        const i = w.root_slot;
        if (w.n.has(IF.extents)) {
            const n = rd(u16, root, 2);
            std.mem.copyForwards(u8, root[12 + 12 * i ..], root[24 + 12 * i ..]);
            @memset(root[root.len - 12 ..], 0);
            wr(u16, root, 2, n - 1);
        } else wr(u32, root, 4 * i, 0);
        c.restart = true;
    }

    /// Whether a block could be one of pointers: read as one, somebody's data would claim
    /// blocks all over the filesystem. A damaged one keeps what is good in it, but inside
    /// the filesystem's own structures there is no benefit of the doubt.
    fn pointers(w: *const Walk, buf: []const u8, in_metadata: bool) bool {
        var some: u32 = 0;
        var illegal: u32 = 0;
        for (0..buf.len / 4) |i| {
            const v = rd(u32, buf, 4 * i);
            some += @intFromBool(v != 0);
            illegal += @intFromBool(v != 0 and !w.c.inRange(v));
        }
        return if (in_metadata) illegal == 0 else illegal <= some - some / 4;
    }

    /// Follow one pointer. False means the caller must zero it.
    fn pointer(w: *Walk, blk: u32, level: u32, lblk: u64, span: u64) JunkError!bool {
        const c = w.c;
        const geo = &c.fs.geo;
        if (!c.inRange(blk)) {
            try w.bad(.block_illegal, blk);
            return false;
        }
        if (w.cut) |cut| if (lblk >= cut) return false;
        if (level == 0) {
            if (w.bad_list) {
                if (c.isMeta(blk)) {
                    // Moving the metadata off it would risk more than believing the drive
                    // has long since remapped the sector.
                    try w.bad(.bad_block_metadata, blk);
                    return false;
                }
                _ = try c.claim(blk);
                w.clusters += 1;
                return true;
            }
            if (lblk >= w.maxLblk()) {
                try w.bad(.block_too_far, blk);
                return false;
            }
            return w.data(.{ .lblk = @intCast(lblk), .len = 1, .pblk = blk });
        }
        const taken = c.used.get(geo.clusterOf(blk));
        if (taken) w.draw(geo.ptrsPerBlock());
        if (taken and try w.exhausted(blk)) return false;
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        try c.fs.readBlock(blk, buf);
        if (!w.pointers(buf, c.isMeta(blk))) {
            try w.bad(.block_illegal, blk);
            return false;
        }
        if (!try c.claim(blk)) w.tree_shared = true;
        w.clusters += 1;
        try w.tree.append(c.gpa, blk);
        w.tree_within += @intFromBool(lblk < w.end);
        const sub = span / geo.ptrsPerBlock();
        var changed = false;
        for (0..geo.ptrsPerBlock()) |i| {
            const v = rd(u32, buf, 4 * i);
            if (v != 0 and !try w.pointer(v, level - 1, lblk + i * sub, sub)) {
                wr(u32, buf, 4 * i, 0);
                changed = true;
            }
        }
        // Never write through a pointer into something else's block. Shared blocks are
        // separated first, and the next run repairs the copy.
        if (changed and !taken) {
            try c.keepOriginal(blk);
            w.edited = true;
            try c.fs.writeBlock(blk, buf);
        }
        return true;
    }
};

/// Blocks to reuse, then optionally freshly allocated ones.
pub const Pool = struct {
    c: *Checker,
    blocks: *std.ArrayList(u64),
    fallback: bool,

    pub fn source(p: *Pool) edit.BlockSource {
        return .{ .ptr = p, .nextFn = next };
    }

    fn next(ptr: *anyopaque) edit.Error!u64 {
        const p: *Pool = @ptrCast(@alignCast(ptr));
        if (p.blocks.pop()) |b| return b;
        return if (p.fallback) p.c.allocate() else error.NoSpace;
    }
};

pub fn fixRefcounts(c: *Checker) Error!void {
    if (c.ea_blocks.count() == 0) return;
    const buf = try c.fs.allocBlock();
    defer c.gpa.free(buf);
    // Report in block order whatever the hash map's order is.
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(c.gpa);
    var it = c.ea_blocks.iterator();
    while (it.next()) |e| if (e.value_ptr.stored != e.value_ptr.seen) try list.append(c.gpa, e.key_ptr.*);
    std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
    for (list.items) |blk| {
        const e = c.ea_blocks.get(blk).?;
        if (!c.quiet_counts) try c.report(.{ .kind = .xattr_refcount, .block = blk, .found = e.stored, .expected = e.seen });
        if (c.dup.get(c.fs.geo.clusterOf(blk))) continue; // the copy is corrected
        try c.fs.readBlock(blk, buf);
        wr(u32, buf, 4, e.seen);
        if (c.fs.geo.metadataCsum()) wr(u32, buf, 16, f.xattrBlockCsum(c.fs.seed, blk, buf));
        try c.fs.writeBlock(blk, buf);
    }
}

/// A file's mapping read back. Pass 1 judged it, but its corrections may have been taken back.
pub const Mapping = struct {
    extents: std.ArrayList(f.Extent) = .empty,
    tree: std.ArrayList(u64) = .empty,

    pub fn deinit(m: *Mapping, gpa: std.mem.Allocator) void {
        m.extents.deinit(gpa);
        m.tree.deinit(gpa);
    }

    pub fn read(c: *Checker, n: f.Inode) Error!Mapping {
        var budget: u64 = 2 * c.fs.geo.blocks_count + 64;
        return readWithin(c, n, &budget);
    }

    /// The same with at most `budget` blocks of mapping, counted down.
    fn readWithin(c: *Checker, n: f.Inode, budget: *u64) Error!Mapping {
        var m: Mapping = .{};
        errdefer m.deinit(c.gpa);
        const geo = &c.fs.geo;
        switch (n.kind()) {
            f.Mode.chr, f.Mode.blk, f.Mode.fifo, f.Mode.sock => return m,
            f.Mode.lnk => if (reader.isFastLink(geo, n)) return m,
            else => {},
        }
        if (n.has(IF.inline_data)) return m;
        if (n.has(IF.extents)) {
            const h = f.ExtentHeader.parseDeep(n.blockArea()) catch return m;
            try m.node(c, n.blockArea(), h, budget);
        } else {
            const p: u64 = geo.ptrsPerBlock();
            var lblk: u64 = 0;
            for (0..15) |i| {
                const level: u32 = if (i < 12) 0 else @intCast(i - 11);
                const span = std.math.pow(u64, p, level);
                try m.pointer(c, rd(u32, n.blockArea(), 4 * i), level, lblk, span, budget);
                lblk += span;
            }
        }
        return m;
    }

    fn node(m: *Mapping, c: *Checker, b: []const u8, h: f.ExtentHeader, budget: *u64) Error!void {
        const child: []u8 = if (h.depth > 0) try c.fs.allocBlock() else &.{};
        defer c.gpa.free(child);
        for (0..h.entries) |i| {
            const slot = b[12 + 12 * i ..][0..12];
            if (h.depth == 0) {
                const e: f.Extent = .decode(slot);
                if (e.len == 0 or !c.inRange(e.pblk) or e.len > c.fs.geo.blocks_count - e.pblk) continue;
                // Out of order, it was not claimed either; the next run says so again.
                const list = m.extents.items;
                if (list.len != 0 and e.lblk < list[list.len - 1].end()) continue;
                try m.extents.append(c.gpa, e);
                continue;
            }
            const x: f.ExtentIndex = .decode(slot);
            if (!c.inRange(x.child) or budget.* == 0) continue;
            budget.* -= 1;
            try c.fs.readBlock(x.child, child);
            const ch = f.ExtentHeader.parseDeep(child) catch continue;
            if (ch.depth != h.depth - 1) continue;
            try m.tree.append(c.gpa, x.child);
            try m.node(c, child, ch, budget);
        }
    }

    fn pointer(m: *Mapping, c: *Checker, blk: u32, level: u32, lblk: u64, span: u64, budget: *u64) Error!void {
        if (blk == 0 or !c.inRange(blk) or lblk >= 1 << 32) return;
        if (level == 0) {
            if (m.extents.items.len > 0) {
                const p = &m.extents.items[m.extents.items.len - 1];
                if (p.end() == lblk and p.pblk + p.len == blk and p.len < f.Extent.max_len) {
                    p.len += 1;
                    return;
                }
            }
            return m.extents.append(c.gpa, .{ .lblk = @intCast(lblk), .len = 1, .pblk = blk });
        }
        if (budget.* == 0) return;
        budget.* -= 1;
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        try c.fs.readBlock(blk, buf);
        try m.tree.append(c.gpa, blk);
        const p = c.fs.geo.ptrsPerBlock();
        for (0..p) |i| try m.pointer(c, rd(u32, buf, 4 * i), level - 1, lblk + i * (span / p), span / p, budget);
    }
};

/// Whether an inode other than `except` has the cluster of `blk`. For a block that is about to be
/// written because some number names it, before pass 1 has seen who has what. Also true if
/// the mappings are too tangled to tell.
pub fn hasOwner(c: *Checker, blk: u64, except: u32) Error!bool {
    const geo = &c.fs.geo;
    const k = geo.clusterOf(blk);
    const block = try c.fs.allocBlock();
    defer c.gpa.free(block);
    const per_block = geo.block_size / geo.inode_size;
    // Every block is part of one mapping at most, if all is well.
    var budget: u64 = 2 * geo.blocks_count + 64;
    for (0..geo.groups) |g| {
        const table = c.fs.desc(@intCast(g)).inodeTable();
        if (!c.inRange(table)) continue;
        for (0..geo.inodes_per_group) |i| {
            const slot = i % per_block;
            if (slot == 0) c.fs.readBlock(table + i / per_block, block) catch |e| switch (e) {
                error.Corrupt, error.OutOfBounds => break,
                else => return e,
            };
            const n: f.Inode = .{
                .ino = @intCast(g * geo.inodes_per_group + i + 1),
                .raw = block[slot * geo.inode_size ..][0..geo.inode_size],
            };
            if (n.ino == except or n.links() == 0) continue;
            const acl = n.fileAcl(geo);
            if (acl != 0 and c.inRange(acl) and geo.clusterOf(acl) == k) return true;
            var m: Mapping = try .readWithin(c, n, &budget);
            defer m.deinit(c.gpa);
            for (m.extents.items) |e| if (geo.clusterOf(e.pblk) <= k and k <= geo.clusterOf(e.pblk + e.len - 1)) return true;
            for (m.tree.items) |b| if (geo.clusterOf(b) == k) return true;
            if (budget == 0) return true;
        }
    }
    return false;
}

/// Give every file its own copy of blocks that are claimed more than once. The first claimant
/// keeps the original, except where the filesystem's own metadata needs it. Returns whether
/// anything changed.
pub fn separateShared(c: *Checker) Error!bool {
    var owned: Bitmap = try .init(c.gpa, c.used.len);
    defer owned.deinit();
    var moved_ea: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer moved_ea.deinit(c.gpa);
    const raw = try c.gpa.alloc(u8, c.fs.geo.inode_size);
    defer c.gpa.free(raw);
    var changed = false;
    // Blocks on the bad list belong to nobody: every file using one gets a copy elsewhere.
    if (!c.bad_itable.contains(0)) {
        var bad: Mapping = try .read(c, try c.fs.readInode(Ino.bad_blocks, raw));
        defer bad.deinit(c.gpa);
        for (bad.extents.items) |e| for (0..e.len) |i| {
            _ = try owned.set(c.fs.geo.clusterOf(e.pblk + i));
        };
        for (bad.tree.items) |b| _ = try owned.set(c.fs.geo.clusterOf(b));
    }
    var next: u64 = 1;
    while (c.inode_used.firstSet(next, @as(u64, c.fs.geo.inodes_count) + 1)) |i| : (next = i + 1) {
        const ino: u32 = @intCast(i);
        if (ino == Ino.resize or ino == Ino.bad_blocks or c.bad_itable.contains(c.fs.geo.inodeGroup(ino))) continue;
        const n = try c.fs.readInode(ino, raw);
        if (n.links() == 0) continue;
        if (try separateOne(c, n, &owned, &moved_ea)) {
            try c.fs.writeInode(n);
            changed = true;
        }
    }
    return changed;
}

fn separateOne(c: *Checker, n: f.Inode, owned: *Bitmap, moved_ea: *std.AutoHashMapUnmanaged(u64, u64)) Error!bool {
    const geo = &c.fs.geo;
    const ratio = geo.cluster_ratio;
    var changed = false;

    const acl = n.fileAcl(geo);
    if (acl != 0 and c.inRange(acl) and c.dup.get(geo.clusterOf(acl))) {
        const to = moved_ea.get(acl) orelse blk: {
            const k = geo.clusterOf(acl);
            const mine = !c.meta.get(k) and !try owned.set(k);
            const new = if (mine) acl else c.allocate() catch |e| switch (e) {
                error.NoSpace => acl,
                else => return e,
            };
            if (!mine) try c.report(.{ .kind = if (new == acl) .block_shared_unresolved else .block_shared, .ino = n.ino, .block = acl });
            if (new != acl) {
                const buf = try c.fs.allocBlock();
                defer c.gpa.free(buf);
                try c.fs.readBlock(acl, buf);
                if (geo.metadataCsum()) wr(u32, buf, 16, f.xattrBlockCsum(c.fs.seed, new, buf));
                try c.fs.writeBlock(new, buf);
            }
            try moved_ea.put(c.gpa, acl, new);
            break :blk new;
        };
        if (to != acl) {
            n.setFileAcl(to);
            changed = true;
        }
    }

    var m: Mapping = try .read(c, n);
    defer m.deinit(c.gpa);
    // Nothing is read past the end of a file or directory (except verity's tree), so what is shared
    // there is given up: whoever else claims it may need it. With it goes everything else
    // past the end, since the mapping there is evidently wrong. The end is the one from
    // before pass 1 moved it to cover these very blocks. (Blocks without any size are not
    // judged by it: there the size looks like the damaged part.)
    const size = c.grown.get(n.ino) orelse n.size();
    var useful: u64 = std.math.maxInt(u64);
    if (ratio == 1 and size != 0 and (n.isReg() or n.isDir()) and !n.has(IF.verity)) {
        const end = (size - 1) / geo.block_size + 1;
        scan: for (m.extents.items) |e| for (0..e.len) |i| {
            if (e.lblk + i >= end and c.dup.get(e.pblk + i)) {
                useful = end;
                break :scan;
            }
        };
    }
    var given_up: u64 = 0;
    // Decide per cluster first, so that a file is either wholly fixed or left alone.
    var need: u64 = 0;
    var prev: ?u64 = null;
    var first_shared: ?u64 = null;
    var moves: std.ArrayList(bool) = .empty; // one per cluster-run step, in walk order
    defer moves.deinit(c.gpa);
    for (m.extents.items, 0..) |e, i| {
        const before: ?f.Extent = if (i > 0) m.extents.items[i - 1] else null;
        // The second part of a logical cluster that is in two physical ones; both parts move.
        const split = ratio > 1 and before != null and (before.?.end() - 1) / ratio == e.lblk / ratio and
            geo.clusterOf(before.?.pblk + before.?.len - 1) != geo.clusterOf(e.pblk);
        if (split and !moves.items[moves.items.len - 1]) {
            moves.items[moves.items.len - 1] = true;
            need += 1;
        }
        const misaligned = split or (e.lblk ^ e.pblk) & (ratio - 1) != 0;
        for (geo.clusterOf(e.pblk)..geo.clusterOf(e.pblk + e.len - 1) + 1) |k| {
            if (ratio == 1 and e.lblk + (k - e.pblk) >= useful) {
                given_up += 1;
                if (first_shared == null) first_shared = k;
                try moves.append(c.gpa, false);
                continue;
            }
            const move = if (ratio > 1 and prev == k and !misaligned)
                moves.items[moves.items.len - 1]
            else
                misaligned or (c.dup.get(k) and (c.meta.get(k) or try owned.set(k)));
            if (move) {
                if (ratio == 1 or prev != k or misaligned) need += 1;
                if (first_shared == null) first_shared = k * ratio;
            }
            try moves.append(c.gpa, move);
            prev = k;
        }
    }
    var tree_moves = false;
    var keep_tree: std.ArrayList(u64) = .empty;
    defer keep_tree.deinit(c.gpa);
    for (m.tree.items) |b| {
        const k = geo.clusterOf(b);
        if (c.dup.get(k) and (c.meta.get(k) or try owned.set(k))) {
            tree_moves = true;
            if (first_shared == null) first_shared = b;
        } else if (!c.dup.get(k)) try keep_tree.append(c.gpa, b);
        // A shared one that is this file's stays if the mapping stays. Else it is not written
        // to: the others have yet to read it.
    }
    if (need == 0 and !tree_moves and given_up == 0) return changed;
    // Splitting extents can grow the tree; m.tree.len again is room enough for a copy, and
    // the split adds at most two extents per moved cluster.
    const tree_room = m.tree.items.len + 2 * need / f.ExtentHeader.capacity(geo.block_size) + 6;
    if (c.freeClusters() < need + tree_room) {
        try c.report(.{ .kind = .block_shared_unresolved, .ino = n.ino, .block = first_shared, .expected = need });
        c.unresolved = true;
        return changed;
    }
    try c.report(.{ .kind = .block_shared, .ino = n.ino, .block = first_shared, .found = @max(need + given_up, 1) });

    const buf = try c.fs.allocBlock();
    defer c.gpa.free(buf);
    var out: std.ArrayList(f.Extent) = .empty;
    defer out.deinit(c.gpa);
    var step: usize = 0;
    var new_base: u64 = 0;
    var new_for: ?u64 = null; // logical cluster the current copy belongs to
    for (m.extents.items) |e| {
        const k0 = geo.clusterOf(e.pblk);
        for (0..e.len) |i| {
            const old = e.pblk + i;
            const lblk = e.lblk + i;
            if (lblk >= useful) continue;
            var to = old;
            if (moves.items[step + @as(usize, @intCast(geo.clusterOf(old) - k0))]) {
                if (new_for != lblk / ratio) {
                    new_base = try c.allocate();
                    new_for = lblk / ratio;
                }
                to = new_base + lblk % ratio;
                try c.fs.readBlock(old, buf);
                try c.fs.writeBlock(to, buf);
            }
            if (out.items.len > 0) {
                const p = &out.items[out.items.len - 1];
                const cap: u32 = if (e.unwritten) f.Extent.max_len - 1 else f.Extent.max_len;
                if (p.end() == lblk and p.pblk + p.len == to and p.unwritten == e.unwritten and p.len < cap) {
                    p.len += 1;
                    continue;
                }
            }
            try out.append(c.gpa, .{ .lblk = @intCast(lblk), .len = 1, .pblk = to, .unwritten = e.unwritten });
        }
        step += @intCast(geo.clusterOf(e.pblk + e.len - 1) - k0 + 1);
    }
    if (given_up != 0) n.setSize(size);
    const old_tree = m.tree.items.len;
    var pool: Pool = .{ .c = c, .blocks = &keep_tree, .fallback = true };
    const used = if (n.has(IF.extents))
        try edit.writeExtentTree(c.fs, n, out.items, pool.source())
    else
        try edit.writeIndirect(c.fs, n, out.items, pool.source());
    const unit = ratio * (geo.block_size / 512);
    n.setSectors(geo, n.sectors(geo) -| (old_tree + given_up) * unit + used * unit);
    return true;
}
