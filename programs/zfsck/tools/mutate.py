#!/usr/bin/env python3
"""Break one rule at a time and record which tests turn red.

    python3 -I tools/mutate.py ZIG WORKDIR [id ...]      # from programs/zfsck

Works on a copy of the program in WORKDIR, so the tree here is never touched. Each mutation
replaces one snippet that must occur exactly once, runs `zig build quick`, and is restored.
A mutation that does not compile is a fault of this list, not a catch. Prints rows for
MUTATIONS.md; exits 1 if a mutation survives or does not compile.
"""
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
M = [
    ("crc-seed", "crc32c ignores its seed", "crc.zig", "    var c = seed;\n    var b = data;", "    var c = ~@as(u32, 0) | seed;\n    var b = data;"),
    ("hash-signed", "names are always hashed as unsigned bytes", "hash.zig", "        .legacy, .half_md4, .tea => true,", "        .legacy, .half_md4, .tea => false,"),
    ("hash-round", "a half-MD4 rotation is wrong", "hash.zig", "[4]u5{ 3, 9, 11, 15 }", "[4]u5{ 3, 9, 11, 14 }"),
    ("overlay-leak", "overlay reads ignore what was written", "device.zig", "        if (o.pieces.count() == 0) return;", "        if (o.pieces.count() != 0) return;"),
    ("super-csum", "a wrong superblock checksum is accepted", "check.zig", "        if (!sb.checksumOk()) {", "        if (false and !sb.checksumOk()) {"),
    ("desc-csum", "a wrong descriptor checksum is accepted", "check.zig", "            if (!d.checksumOk(geo, &c.fs.sb, g)) {", "            if (false and !d.checksumOk(geo, &c.fs.sb, g)) {"),
    ("table-range", "tables may lie outside the filesystem", "check.zig", "            var good = at >= r.lo and at < r.hi and len <= r.hi - at;", "            var good = at >= r.lo;"),
    ("bitmap-bits", "bitmap contents are not compared", "check.zig", "            const same_bits = sameBits(want, have, n);", "            const same_bits = sameBits(want, want, n) or have.len == 0;"),
    ("bitmap-csum", "bitmap checksums are not compared", "check.zig", "            if (!csum_ok and same_tail)\n", "            if (false and !csum_ok and same_tail)\n"),
    ("bitmap-tail", "bitmap padding is not compared", "check.zig", "same_bits and std.mem.eql(u8, want, have);", "same_bits;"),
    ("group-free", "group free block counts are not compared", "check.zig", "            if (d.freeBlocks() != free) {", "            if (false and d.freeBlocks() != free) {"),
    ("group-dirs", "group directory counts are not compared", "check.zig", "            if (d.usedDirs() != dirs_in[gi]) {", "            if (false and d.usedDirs() != dirs_in[gi]) {"),
    ("inode-csum", "a wrong inode checksum is accepted", "check_inodes.zig", "        if (!o.csum_ok and !o.dirty) {", "        if (false and !o.csum_ok and !o.dirty) {"),
    ("inode-dtime", "a deletion time on a live inode is accepted", "check_inodes.zig", "        if (n.get(u32, I.dtime) != 0) {\n            try o.bad(.inode_dtime);", "        if (false and n.get(u32, I.dtime) != 0) {\n            try o.bad(.inode_dtime);"),
    ("inode-blocks", "block counts are not compared", "check_inodes.zig", "        if (!geo.hurd and n.sectors(geo) != sectors and !c.past_end.contains(n.ino)) {", "        if (false and n.sectors(geo) != sectors) {"),
    ("inode-size", "sizes are not judged", "check_inodes.zig", "        if (!wrong) return;", "        if (wrong or !wrong) return;"),
    ("link-text", "a symlink's length is not compared with its text", "check_inodes.zig", "        return len < text.len and len == text_len;", "        return len < text.len;"),
    ("block-range", "indirect pointers may leave the filesystem by one", "check.zig", "blk >= c.fs.geo.first_data_block and blk < c.fs.geo.blocks_count;", "blk >= c.fs.geo.first_data_block and blk <= c.fs.geo.blocks_count;"),
    ("shared", "blocks claimed twice are not noticed", "check.zig", "        c.any_dup = true;\n        c.dup_budget -|= 1;", "        c.dup_budget -|= 1;"),
    ("extent-csum", "extent block checksums are not compared", "check_inodes.zig", "            if (geo.metadataCsum() and rd(u32, child, f.extentTail(child))", "            if (false and rd(u32, child, f.extentTail(child))"),
    ("extent-order", "overlapping extents are accepted", "check_inodes.zig", "                else if (e.lblk < w.next_lblk or e.end() > limit or e.end() > 1 << 32)", "                else if (e.end() > 1 << 32)"),
    ("extent-start", "an index may disagree with its node", "check_inodes.zig", "            if (rd(u32, child, 12) != x.lblk) {", "            if (false and rd(u32, child, 12) != x.lblk) {"),
    ("extent-entries", "an extent node may claim more entries than fit", "format.zig", "h.entries > h.max or h.max == 0", "h.max == 0"),
    ("xattr-hash", "attribute hashes are not compared", "xattr.zig", "        if (a.hash != entryHash(a.name, v, false) and", "        if (false and a.hash != entryHash(a.name, v, false) and"),
    ("xattr-refs", "attribute block reference counts are not compared", "check_inodes.zig", "if (e.value_ptr.stored != e.value_ptr.seen) try", "if (false and e.value_ptr.stored != e.value_ptr.seen) try"),
    ("dir-csum", "directory block checksums are not compared", "check_dirs.zig", "        if (!csum_ok and c.log.damage == before) try", "        if (false and !csum_ok and c.log.damage == before) try"),
    ("dir-record", "record lengths need not be multiples of 4", "check_dirs.zig", "len >= 12 and len % 4 == 0 and len <= area.len - pos", "len >= 12 and len <= area.len - pos"),
    ("dir-unused", "entries may name unused inodes", "check_dirs.zig", "            return p.drop(e, .dir_entry_unused);\n        };", "            return false;\n        };"),
    ("dir-uninit", "an inode hidden by its descriptor is dropped, not found", "check_dirs.zig", "            if ((ino - 1) % geo.inodes_per_group >= c.scanLimit(g) and", "            if (false and (ino - 1) % geo.inodes_per_group >= c.scanLimit(g) and"),
    ("dir-twice", "a directory may have two parents", "check_dirs.zig", "            if (sub.parent != 0) {", "            if (false and sub.parent != 0) {"),
    ("dir-parent", "'..' is not compared with the parent", "check_dirs.zig", "        if (d.dotdot == d.parent) continue;", "        if (d.dotdot != 0) continue;"),
    ("links", "link counts are not compared", "check_dirs.zig", "        if (want == info.links) continue;", "        if (want != 0) continue;"),
    ("htree-range", "names may lie outside their index range", "check_dirs.zig", "            if (h < x.lo or h > x.hi) {", "            if (false and (h < x.lo or h > x.hi)) {"),
    ("htree-twice", "an index may name a block twice", "check_dirs.zig", "            if (slot.found_existing) return false;", "            if (false and slot.found_existing) return false;"),
    ("htree-missing", "a block may be missing from the index", "check_dirs.zig", "        if (p.ranges.count() != blocks.len) {", "        if (false and p.ranges.count() != blocks.len) {"),
    ("htree-csum", "index checksums are not compared", "check_dirs.zig", "            if (!f.dxCsumOk(seed, buf, if (b.lblk == 0) 0x20 else 8)) {", "            if (false and !f.dxCsumOk(seed, buf, if (b.lblk == 0) 0x20 else 8)) {"),
    ("journal-flag", "a dirty journal without the flag is accepted", "journal.zig", "            try c.report(.{ .kind = .journal_flag_clear });", "            if (false) try c.report(.{ .kind = .journal_flag_clear });"),
    ("replay-fast", "fast commits are dropped without a word", "journal.zig", "if (j.has(Incompat.fast_commit)) try", "if (j.has(Incompat.fast_commit) and end == 0) try"),
    ("quota-space", "wrong space in a quota file is accepted", "quota.zig", "had.space == r.d.space and", ""),
    ("quota-inodes", "wrong inode counts in a quota file are accepted", "quota.zig", " and had.inodes == r.d.inodes) continue;", ") continue;"),
    ("quota-missing", "an owner without an entry is not missed", "quota.zig", "if (!q.entries.contains(e.key_ptr.*)) try", "if (false) try"),
    ("quota-limits", "limits are lost when a quota file is written", "quota.zig", "        d.space = now.space;", "        d = .{}; d.space = now.space;"),
    ("quota-grace", "running grace periods start again", "quota.zig", "} else if (d.space_time == 0 and now != 0) d", "} else if (now != 0) d"),
    ("quota-grace-end", "a grace period outlives its cause", "quota.zig", "if (d.space_soft == 0 or kib <= d.space_soft) {", "if (d.space_soft == 0 or kib < 1) {"),
    ("inline-tail", "a file in its inode ends with what was in the buffer", "fs.zig", "            @memset(buf[have..want], 0);\n", ""),
    ("resize-acl", "the resize inode may point at attributes", "check_inodes.zig", "        if (n.fileAcl(geo) != 0) {\n            try c.report(.{ .kind = .xattr_block, .ino = n.ino, .block = n.fileAcl(geo) });", "        if (false) {\n            try c.report(.{ .kind = .xattr_block, .ino = n.ino, .block = n.fileAcl(geo) });"),
    ("resize-flags", "the resize inode may claim to be a tree or inline", "check_inodes.zig", "}) |x| if (n.has(x[0])) {", "}) |x| if (false and n.has(x[0])) {"),
    ("reserved-size", "an unused reserved inode may have any size", "check_inodes.zig", " and (n.isReg() or n.ino < geo.first_ino);", " and n.isReg();"),
    ("encoding", "names may be in an encoding this code does not know", "fsck.zig", "fs.sb.get(u16, f.S.encoding) != 1)", "false)"),
    ("flex-size", "a flex group may be of any size", "check.zig", "sb.raw[S.log_groups_per_flex] > 31", "sb.raw[S.log_groups_per_flex] > 255"),
    ("quota-number", "quota numbers do not matter without the feature", "quota.zig", "if (v == 0 or v == 3 or v == 4) continue;", "if (true) continue;"),
    ("journal-foreign", "a new journal superblock goes wherever the inode points", "journal.zig", "if (!try startsHere(c, &j)) return drop(c);", "if (false and !try startsHere(c, &j)) return drop(c);"),
    ("journal-table", "a new journal superblock may go into a table", "journal.zig", "if (!locate.outsideTables(c.fs, at)) return false;", "_ = locate.outsideTables(c.fs, at);"),
    ("unwritten-cap", "copying a mapping makes unwritten extents too long", "check_inodes.zig", "if (e.unwritten) f.Extent.max_len - 1 else f.Extent.max_len;", "f.Extent.max_len;"),
    ("late-super", "the replayed journal's superblock is not written back", "repair.zig", "    if (overlay.late) |index| if (std", "    if (overlay.late) |index| if (false and std"),
    ("undo-version", "an undo file of another version is used", "repair.zig", "if (rd(u32, &header, 8) != version or", "if ("),
    ("mmp-fsck", "a running check does not hold the filesystem", "mmp.zig", "if (seq > seq_max) return .held;", "if (seq > seq_max) return .free;"),
    ("geo-ipg", "a group may have more inodes than its bitmap has bits", "format.zig", "ipg > bs * 8 or", ""),
    ("jnl-fc", "fast commits may take the whole log", "journal.zig", "rd(u32, s, J.num_fc_blocks) >= len - first", "rd(u32, s, J.num_fc_blocks) > len - first"),
    ("mmp-backup", "with a damaged first superblock nobody asks who is using it", "boot.zig", "if (try mmp.stateBy(&sb, d) != .free) {", "if (false and try mmp.stateBy(&sb, d) != .free) {"),
    ("open-sum", "a superblock with a wrong checksum opens", "fs.zig", "if (!opts.ignore_super_csum and !sb.checksumOk())", "if (false and !opts.ignore_super_csum and !sb.checksumOk())"),
    ("metabg-first", "meta block groups start at the first group", "format.zig", "or metabg < g.first_meta_bg) {", "or metabg < g.first_meta_bg & 0) {"),
    ("huge-file", "large files' block counts are in sectors", "format.zig", "return if (n.has(InodeFlags.huge_file)) v * (geo.block_size / 512) else v;", "return v;"),
    ("journal-owner", "a journal's first block of zeros may be another file's", "journal.zig", "return at + 1 == next and !try inodes.hasOwner(c, at, f.Ino.journal);", "return at + 1 == next;"),
    ("journal-owner-signs", "a journal's damaged first block may be another file's", "journal.zig", "return signs >= 3 and !try inodes.hasOwner(c, at, f.Ino.journal);", "return signs >= 3;"),
    ("mmp-owner", "the protection block may be a file's", "check.zig", "if (twice or try inodes.hasOwner(c, b, 0)) {", "if (twice) {"),
    ("orphan-owner", "an orphan file's block may be another file's", "check.zig", "if (!geo.metadataCsum() and try inodes.hasOwner(c, pblk, ino)) return true;", ""),
    ("owner-attributes", "attribute blocks have no owner", "check_inodes.zig", "if (acl != 0 and c.inRange(acl) and geo.clusterOf(acl) == k) return true;", "if (acl != 0 and c.inRange(acl) and geo.clusterOf(acl) == k and budget == 1) return true;"),
    ("inline-limit", "a file kept in its inode has any size", "check_inodes.zig", "if (!w.is_dir and have <= geo.maxIndirect() << geo.log_block_size) break :blk false;", "if (!w.is_dir) break :blk false;"),
    ("journal-elsewhere", "a journal on another device does not matter", "journal.zig", "if (!internal(fs)) return if (elsewhere or wanted) error.ExternalJournal;", "if (!internal(fs)) return if (elsewhere and wanted) error.ExternalJournal;"),
    ("dtime-one", "a deletion time of 1 is right", "check_inodes.zig", "dtime < geo.inodes_count and dtime != 0) {", "dtime < geo.inodes_count and dtime > 1) {"),
    ("dtime-clock", "without a clock the deletion time is 1", "check.zig", "return @max(c.opt.now, c.fs.geo.inodes_count);", "return @max(c.opt.now, 1);"),
    ("end-csum", "past the end: a wrong inode checksum is no reason to ask", "check_inodes.zig", "if (geo.metadataCsum()) return o.csum_ok;", "if (geo.metadataCsum()) return true;"),
    ("end-count", "past the end: the block count is not asked", "check_inodes.zig", "return n.sectors(geo) <= within * geo.cluster_ratio * (geo.block_size / 512);", "return n.sectors(geo) <= (within + 1000000) * geo.cluster_ratio * (geo.block_size / 512);"),
    ("end-count-one", "past the end: a count one block too large is good enough", "check_inodes.zig", "return n.sectors(geo) <= within * geo.cluster_ratio * (geo.block_size / 512);", "return n.sectors(geo) <= (within + 1) * geo.cluster_ratio * (geo.block_size / 512);"),
    ("end-tree", "past the end: map blocks past the end count too", "check_inodes.zig", "w.tree_within += @intFromBool(lblk < w.end);", "w.tree_within += @intFromBool(lblk <= w.end + 1000);"),
    ("end-ahead", "past the end: what is allocated ahead does not count", "check_inodes.zig", "const len = if (e.unwritten) e.len else", "const len = if (false and e.unwritten) e.len else"),
    ("end-unwritten", "past the end: what is allocated ahead goes too", "check_inodes.zig", "and !(w.keep_unwritten and e.unwritten)) {", "and !(false and w.keep_unwritten and e.unwritten)) {"),
    ("end-tail", "past the end: the last block keeps its end", "check_inodes.zig", "if (w.keep_unwritten) try o.clearTail(&w);", "if (false and w.keep_unwritten) try o.clearTail(&w);"),
    ("end-encrypted", "past the end: an encrypted last block is cleared too", "check_inodes.zig", "if (tail == 0 or o.n.has(IF.encrypt)) return;", "if (tail == 0) return;"),
    ("end-verity", "past the end: a verity tree is taken for it", "check_inodes.zig", "n.has(IF.inline_data | IF.verity | IF.ea_inode | IF.compr)", "n.has(IF.inline_data | IF.ea_inode | IF.compr)"),
    ("end-one", "past the end: a single block is left", "check_inodes.zig", "or @as(u64, @intCast(w.last_init)) < w.end) return false;", "or @as(u64, @intCast(w.last_init)) < w.end + 1) return false;"),
    ("end-dir", "past the end: directories too", "check_inodes.zig", "if (!n.isReg() or n.ino", "if (n.ino"),
    ("end-journal", "past the end: reserved inodes too", "check_inodes.zig", "if (!n.isReg() or n.ino < geo.first_ino or", "if (!n.isReg() or"),
    ("end-asks", "past the end: freeing needs a yes", "problem.zig", ".inode_blocks, .inode_past_end => true", ".inode_blocks => true"),
    ("end-off", "past the end: the size grows at boot", "boot.zig", ", .free_past_end = true }", ", .free_past_end = false }"),
    ("boot-mark", "a repair at boot starts without saying so", "boot.zig", "        try m.write(d);\n        try repair.apply(", "        try repair.apply("),
    ("boot-stale", "what an earlier undo store says is not wiped first", "boot.zig", "        try store.device().write(0, &none);\n", "        _ = none;\n"),
    ("boot-half", "a repair cut short is not taken back", "boot.zig", "    if (m.state != .half) return null;", "    if (m.state != .done or m.state == .done) return null;"),
    ("boot-before", "the undo store may use blocks that were in use", "boot.zig", "(maps[0][i / 8] | maps[1][i / 8]) & bit == 0", "maps[0][i / 8] & bit == 0"),
    ("boot-after", "the undo store may use blocks that are in use after the repair", "boot.zig", "(maps[0][i / 8] | maps[1][i / 8]) & bit == 0", "maps[1][i / 8] & bit == 0"),
    ("boot-ask", "what loses something is done without asking", "boot.zig", "if (log.grave != 0 and !opt.everything) break :blocked .ask;", ""),
    ("boot-sector", "a first sector in use is written over", "boot.zig", "        if (mark == null and !bytes.isZero(first[0..Mark.size])) break :blocked .first_sector;\n", ""),
    ("boot-log", "a log's copy of the first block replaces the first sector", "boot.zig", "    try overlay.device().write(0, &first);\n", ""),
    ("boot-again", "the same repair is made for ever", "boot.zig", "if (repeats >= Mark.patience and !opt.everything) break :blocked .again;", ""),
    ("boot-cut", "a repair cut short counts as one that did not last", "boot.zig", "m.repeats +| @intFromBool(m.state == .done)", "m.repeats +| 1"),
    ("boot-room", "a store too small is used", "boot.zig", "if (store.runs.total() * unit < repair.storeSize(pieces.len)) break :blocked .no_room;", ""),
    ("boot-clean", "taken back, but believed to be unmounted", "boot.zig", "if (!opt.always and report.written == 0 and try unmounted(d))", "if (!opt.always and try unmounted(d))"),
    ("boot-mmp", "another machine's mark is not looked at", "boot.zig", "    if (try mmp.state(d) != .free) {", "    if (false) {"),
    ("cache-write", "the cache keeps what was written over", "device.zig", "s.holds != 0 and s.holds - 1 >= off / segment and s.holds - 1 <= last", "s.holds != 0 and s.holds - 1 > off / segment and s.holds - 1 <= last"),
    ("cache-bad", "a sector that cannot be read spoils its neighbours", "device.zig", "catch return c.base.read(off, buf);", "catch return error.InputOutput;"),
    ("sectors-part", "the rest of a sector is lost", "device.zig", "                var one: [sector]u8 = undefined;\n                try s.base.read(off + pos - x.in, &one);\n                @memcpy(one[", "                var one: [sector]u8 = @splat(0);\n                @memcpy(one["),
    ("quota-path", "an entry may be where its id does not lead", "quota.zig", "if (e.block != to) {", "if (false) {"),
    ("quota-lost", "an entry nothing leads to is accepted", "quota.zig", "    while (it.next()) |e| if (!e.found) {", "    while (it.next()) |e| if (false and !e.found) {"),
    ("quota-circle", "a branch may be used twice", "quota.zig", "any = try p.tree(to, depth + 1, id) or any else p.q.sound = false;", "any = try p.tree(to, depth + 1, id) or any;"),
    ("quota-free", "a leaf in use may be listed as free", "quota.zig", "if (b < 2 or b >= p.blocks or try p.seen.set(b)) {", "if (b < 2 or b >= p.blocks) {"),
    ("quota-stranger", "any inode is believed to be a quota file", "quota.zig", "    if (got < head.len) return false;", "    if (got < head.len or got != 0) return true;"),
    ("quota-values", "attribute values in inodes of their own are not counted", "quota.zig", "e.value_ptr.inodes += 1 + extra;", "e.value_ptr.inodes += 1 + extra * 0;"),
    ("quota-self", "the project quota file is counted", "quota.zig", "ino == project or ino == orphans", "ino == orphans or project == 1"),
    ("fast-tid", "fast commits of another transaction are replayed", "fast_commit.zig", "if (len < 8 or rd(u32, val, 4) != s.tid) return false;", "if (len < 8) return false;"),
    ("fast-crc", "a damaged fast commit is replayed", "fast_commit.zig", "if (rd(u32, val, 4) != crc.crc32c(s.crc, all[0..8])) return false;", ""),
    ("fast-torn", "a fast commit without its end is replayed", "journal.zig", "s.ops.items[0..s.whole]", "s.ops.items"),
    ("fast-features", "fast commits of an unknown kind are replayed", "fast_commit.zig", "if (rd(u32, val, 0) != 0) return error.Unsupported;", ""),
    ("fast-gone", "a file that lost its last name stays", "fast_commit.zig", "if (gone and x.ino != Ino.root) {", "if (gone and x.ino == Ino.root) {"),
    ("fast-reuse", "a number used again keeps the old file's blocks", "fast_commit.zig", "if (reseeded and x.names < 0 and", "if (!reseeded and x.names < 0 and"),
    ("fast-newdir", "a new directory's first block is read, though never recorded", "fast_commit.zig", "            x.dir = own;\n", ""),
    ("fast-table", "the unwritten part of an inode table is trusted", "fast_commit.zig", "        for (from..at) |i| try fs.dev.write(", "        for (from..from) |i| try fs.dev.write("),
    ("fast-room", "blocks of later operations are handed out", "fast_commit.zig", "if (rd(u16, r.ops, at) != Tag.add_range or", "if (rd(u16, r.ops, at) == Tag.add_range or"),
    ("fast-root", "an index root that ends like a leaf is damage", "fast_commit.zig", "const node = n.has(IF.index) and (", "const node = !n.has(IF.index) and ("),
    ("fast-range", "a range may lie past the end of the filesystem", "fast_commit.zig", "e.len > geo.blocks_count - e.pblk) return false;\n                return r.range(", "false) return false;\n                return r.range("),
    ("link-acl", "a link is judged after its attribute block is dropped", "check_inodes.zig", "            f.Mode.lnk => !fast,\n", "            f.Mode.lnk => !(fast and reader.isFastLink(geo, n)),\n"),
    ("extent-deep", "a tree too deep is discarded", "check_inodes.zig", "            const ch = f.ExtentHeader.parseDeep(child) catch null;", "            const ch = f.ExtentHeader.parse(child) catch null;"),
    ("extent-max", "an implausible node size is accepted", "format.zig", "        return @as(usize, h.max) + 2 >= capacity(node_len);", "        return @as(usize, h.max) + 2 >= capacity(node_len) or true;"),
    ("replay-revoke-len", "a revoke block of impossible length is trimmed", "journal.zig", "(!r.tailOk(b) or used < 16 or used > room)", "(!r.tailOk(b) or used < 16 or used > room * 100000000)"),
    ("replay-revoke", "revoked blocks are replayed", "journal.zig", "        if (r.revoked.get(target)) |by| if (by -% seq < 1 << 31) {", "        if (r.revoked.get(target)) |by| if (by == 0 and seq == 0) {"),
    ("replay-escape", "the escaped magic number is not restored", "journal.zig", "        if (flags & 1 != 0) wr(u32, r.data, 0, magic);\n", "        if (flags & 1 != 0) wr(u32, r.data, 0, 0);\n"),
    ("replay-uncommitted", "a transaction without a commit is replayed", "journal.zig", "            if (which != .scan and seq == end) break;", "            if (which != .scan and seq == end +% 1) break;"),
    ("replay-data-csum", "a damaged data block is replayed", "journal.zig", "            if (sum != if (r.v3) c else c & 0xffff) {", "            if (false and sum != if (r.v3) c else c & 0xffff) {"),
    ("undo-late", "the image is written before the undo store is flushed", "repair.zig", "    try store.write(0, &header);\n    try store.flush();\n\n    try markBroken(base);", "    try store.write(0, &header);\n\n    try markBroken(base);"),
    ("undo-header-first", "the undo header is not held back until its records are safe", "repair.zig", "        try store.write(header_size + @as(u64, i) * record_size, &rec);\n    }\n    try store.flush();\n", "        try store.write(header_size + @as(u64, i) * record_size, &rec);\n    }\n"),
    ("undo-stale", "an old undo header is not wiped first", "repair.zig", "    try store.write(0, &header);\n    try store.flush();\n    for (pieces, 0..)", "    for (pieces, 0..)"),
    ("undo-super", "the superblock is changed but not saved", "repair.zig", "    if (changed.len == 0 or std.mem.indexOfScalar(u64, changed, super_piece) != null) return changed;", "    if (changed.len != std.math.maxInt(usize)) return changed;"),
    ("undo-changed", "undo does not notice later writes", "repair.zig", "            if (!is_old and rd(u32", "            if (false and !is_old and rd(u32"),
    ("undo-crc", "damaged undo records are accepted", "repair.zig", "    if (sum != rd(u32, &header, 32)) return error.CorruptUndo;\n", ""),
    ("uninit-hosts", "a group with others' tables may be marked unwritten, and passes", "check.zig", "const own_only = which == .inode or !c.hosts.get(g);", "const own_only = which == .inode or !c.hosts.get(g) or true;"),
    ("mkfs-in-use", "mkfs marks groups with superblock copies or tables unwritten", "mkfs.zig", "geo.groups and in_use == 0", "geo.groups"),
    ("mkfs-links", "mkfs does not count second names", "mkfs.zig", "                t.links += 1;\n", ""),
    ("mkfs-holes", "mkfs stores zeros instead of leaving holes", "mkfs.zig", "                    if (bytes.isZero(data)) continue;\n", ""),
    ("mkfs-order", "mkfs accepts unsorted or repeated names", "mkfs.zig", " or !std.mem.lessThan(u8, prev, c.name))", ")"),
    ("mkfs-garbage", "mkfs leaves old data in the inode tables", "mkfs.zig", "if (!m.p.zeroed) for (at..at + len)", "if (false) for (at..at + len)"),
    ("mkfs-leaf-tail", "directory blocks are sealed with a wrong seed", "edit.zig", "f.sealDirBlock(spec.seed, out.items[i * bs ..][0..bs]);", "f.sealDirBlock(spec.seed +% 1, out.items[i * bs ..][0..bs]);"),
    ("mkfs-index-cut", "an index leaf's lower bound is one step off", "edit.zig", ".{ .hash = l.h.major | @intFromBool(cont),", ".{ .hash = (l.h.major +% 2) | @intFromBool(cont),"),
    ("mkfs-indirect", "indirect blocks are opened one entry late", "edit.zig", "const id = lblk - rel % (span * p) + 1;", "const id = lblk - rel % (span * p) + 1 + @intFromBool(rel % p == 0);"),
]


def main():
    zig, work, only = os.path.expanduser(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    tree = os.path.join(work, "zfsck")
    for part in ("build.zig", "build.zig.zon", "src"):
        a, b = os.path.join(HERE, part), os.path.join(tree, part)
        if os.path.isdir(a):
            shutil.copytree(a, b, dirs_exist_ok=True)
        else:
            os.makedirs(tree, exist_ok=True)
            shutil.copyfile(a, b)
    # If a test fails already, every mutation would look caught.
    p = subprocess.run([zig, "build", "quick", "-j2"], cwd=tree, capture_output=True, text=True)
    if p.returncode:
        sys.exit("the unmutated copy is not green:\n" + (p.stdout + p.stderr)[-2000:])
    ok = True
    for ident, what, name, old, new in M:
        if only and ident not in only:
            continue
        path = os.path.join(tree, "src", name)
        with open(path) as f:
            text = f.read()
        if text.count(old) != 1:
            print(f"| `{ident}`: {what} | `src/{name}` | INVALID | snippet occurs {text.count(old)} times |", flush=True)
            ok = False
            continue
        try:
            with open(path, "w") as f:
                f.write(text.replace(old, new))
            try:
                p = subprocess.run([zig, "build", "quick", "-j2"], cwd=tree, capture_output=True, text=True, timeout=1200)
                out, code = p.stdout + p.stderr, p.returncode
            except subprocess.TimeoutExpired:
                out, code = "", -1
        finally:
            with open(path, "w") as f:
                f.write(text)
        if re.search(r"\.zig:\d+:\d+: error: ", out):
            result, tests = "INVALID", "does not compile"
        elif code == 0:
            result, tests = "SURVIVED", ""
        else:
            names = sorted(set(re.findall(r"error: '[\w.]*?test\.(.*?)' (?:failed|terminated|leaked)", out)))
            kinds = sorted(set(re.findall(r"^\s*(\w+): (?:NotFound|TestExpected\w+|TestUnexpected\w+)$", out, re.M)))
            tests = f"{len(names)}: " + "; ".join(names) + (f" ({', '.join(kinds)})" if kinds else "")
            result = "red" if names else "hung" if code == -1 else "UNCLEAR"
        ok &= result in ("red", "hung")
        print(f"| `{ident}`: {what} | `src/{name}` | {result} | {tests} |", flush=True)
    sys.exit(not ok)


main()
