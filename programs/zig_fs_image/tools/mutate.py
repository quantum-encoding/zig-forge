#!/usr/bin/env python3
"""Break one rule at a time and record which tests turn red.

    python3 -I tools/mutate.py ZIG WORKDIR [PART/PARTS] [id ...]      # from programs/zig_fs_image

Works on a copy, so the tree here is never touched. Each mutation replaces a snippet that must
occur exactly once, runs the tests and is restored. PART/PARTS (0/4 ...) shares the work.
Prints rows for MUTATIONS.md; exits 1 if one survives or does not compile.
"""
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
B = "        try v.barrier();\n"
M = [
    ("new-chain", "a file's entry may arrive before its clusters", "fat.zig", "        errdefer if (!v.broken) v.freeChain(c.start) catch {};\n        try v.barrier();\n        if (existing)", "        errdefer if (!v.broken) v.freeChain(c.start) catch {};\n        if (existing)"),
    ("old-chain", "old clusters are let go before the entry has new ones", "fat.zig", "        n.at = 0;\n        try v.barrier();\n        try v.freeChain(old);", "        n.at = 0;\n        try v.freeChain(old);"),
    ("grow-zero", "a directory gets a cluster before that is empty", "fat.zig", "        try v.zeroCluster(c);\n        try v.barrier();\n", "        try v.zeroCluster(c);\n"),
    ("set-order", "the long name and its file are written at once", "fat.zig", "            try v.writeSlots(m, at, edge - at);\n            try v.barrier();", "            try v.writeSlots(m, at, edge - at);"),
    ("drop-order", "clusters are let go before the entry is gone", "fat.zig", "        try v.writeSlots(m, edge, n.slot + 1 - edge);\n        try v.barrier();", "        try v.writeSlots(m, edge, n.slot + 1 - edge);"),
    ("past-end", "what lies behind the end of a directory is not cleared", "fat.zig", "        if (!any) return;", "        if (any or !any) return;"),
    ("extend-order", "a file grows into clusters that are not written", "fat.zig", "            try v.zeroCluster(c);\n        }\n        try v.barrier();", "            try v.zeroCluster(c);\n        }"),
    ("shrink-order", "a chain is cut before the size says so", "fat.zig", "        try v.updateSlot(n, raw);\n        try v.barrier();\n        if (longer) return;", "        try v.updateSlot(n, raw);\n        if (longer) return;"),
    ("cut-order", "the rest of a chain is let go before it is cut off", "fat.zig", "        try v.setLink(last, v.geo.eoc());\n        try v.barrier();", "        try v.setLink(last, v.geo.eoc());"),
    ("move-order", "a moved file's name goes before its copy has one", "fat.zig", "        errdefer if (!v.broken) v.freeChain(c.start) catch {};\n        try v.barrier();\n        var raw = old.raw;", "        errdefer if (!v.broken) v.freeChain(c.start) catch {};\n        var raw = old.raw;"),
    ("halves", "a live FAT12 entry in two sectors is changed in place", "fat.zig", "return v.geo.kind == .fat12 and v.entryAt(n) % atom == atom - 1;", "return v.geo.kind == .fat12 and v.entryAt(n) % atom == atom;"),
    ("mirror", "only the first copy of the FAT is written", "fat.zig", "if (v.geo.active) |a| if (a != copy) continue;", "if (v.geo.active orelse 0 != copy) continue;"),
    ("dirty-mark", "the volume is not marked while it is changed", "fat.zig", "        try v.setState(true);\n        try v.writeInfo(null);\n        try v.barrier();", "        try v.writeInfo(null);\n        try v.barrier();"),
    ("clean-mark", "the volume stays marked", "fat.zig", "            try v.setState(false);", "            try v.setState(true);"),
    ("slack", "old memory gets into the rest of a file's last cluster", "fat.zig", "            @memset(buf[n..], 0);\n            try v.put(v.geo.clusterAt(at), buf);", "            try v.put(v.geo.clusterAt(at), buf);"),
    ("gap", "a gap in a file is not filled with zeros", "fat.zig", "            while (at < stop) at +=", "            while (at < stop and stop == 0) at +="),
    ("stale", "an entry that has changed since may be used", "fat.zig", "        if (n.slot >= m.end or !std", "        if (n.slot > m.end + 100000 and !std"),
    ("inside", "a directory may be moved into itself", "fat.zig", "            if (d.eql(sub)) return error.BadName;", "            if (d.eql(sub)) return;"),
    ("circle", "a size with more clusters than there are is believed", "fat.zig", "        // More clusters than there are: the chain has to run in a circle.\n        if (v.clustersFor(n.size) > v.geo.clusters) return error.Corrupt;", ""),
    ("taken", "two files may have the same short name", "fat.zig", "            if (std.mem.eql(u8, s[0..11], short)) return true;", "            if (std.mem.eql(u8, s[0..11], short)) return false;"),
    ("dotdot", "a moved directory keeps its old parent", "fat.zig", "                    f.setStart(&m.slots.items[1], v.parentNumber(dir));", "                    f.setStart(&m.slots.items[1], v.parentNumber(old.dir));"),
    ("dot-kind", "what stands for a directory in itself may be anything", "fat_check.zig", "slots[0][11] & 0x18 == f.Attr.directory and slots[1]", "slots[1]"),
    ("behind", "a FAT12 directory grows by a number that can be read half written", "fat.zig", "if (p & 1 != 0) n & 0xf == 0xf else n & 0xff == 0xff,", "p != 0,"),
    ("long-sum", "a long name may belong to another file", "fat_format.zig", " or s[13] != sum or", " or (s[13] != sum and s[0] == 0) or"),
    ("long-order", "the parts of a long name may come in any order", "fat_format.zig", "s[0] & 0x3f != l.slots or ", ""),
    ("unsafe-name", "a long name may lead out of its directory", "fat_format.zig", "    if (!names.safe(names.toUtf8(&buf, l.units.slice()))) return null;\n", "    _ = &buf;\n"),
    ("unsafe-short", "a short name may lead out of its directory", "names.zig", " or c == '/') '_' else c;", ") '_' else c;"),
    ("short-device", "a volume may be larger than its device", "fat_format.zig", " or total * sector > dev_size) return", " or total * sector > dev_size +| (1 << 40)) return"),
    ("few-entries", "clusters without an entry in the FAT are used", "fat_format.zig", "@min(room, slots - 2, highest)", "@min(room, highest)"),
    ("walk-circle", "a directory in itself is walked for ever", "walk.zig", ".found_existing) return error.Corrupt;", ".found_existing and w.stack.items.len > 100000) return error.Corrupt;"),
    ("shared", "clusters that two files have are not noticed", "fat_check.zig", "            if (w.owned.isSet(n)) {", "            if (w.owned.isSet(n) and x.count > 100000) {"),
    ("too-short", "a chain shorter than its file is not noticed", "fat_check.zig", "        if (x.count < want) return", "        if (x.count < want and want == 0) return"),
    ("lost", "clusters that belong to nothing are not noticed", "fat_check.zig", "            lost += 1;\n", "            lost += 0;\n"),
    ("upcase", "letters outside ASCII differ in case", "names.zig", "if (x != y and up(x) != up(y)) return false;", "if (x != y and (x > 127 or up(x) != up(y))) return false;"),
    ("budget", "sizes that an image claims are added up", "budget.zig", "        if (size > b.left) return error.TooMuch;\n", "        if (b.left + size < size) return error.TooMuch;\n"),
    ("ex-new-chain", "a file's entry may arrive before its clusters", "exfat.zig", "        errdefer if (!v.broken) v.freeExtent(x) catch {};\n        try v.barrier();\n        if (existing)", "        errdefer if (!v.broken) v.freeExtent(x) catch {};\n        if (existing)"),
    ("ex-old-chain", "old clusters are let go before the entry has new ones", "exfat.zig", "            try v.setExtent(&node, x);\n            try v.barrier();", "            try v.setExtent(&node, x);"),
    ("ex-grow-zero", "a directory gets a cluster before that is empty", "exfat.zig", "        try v.barrier();\n        if (!contiguous and !m.contiguous) {", "        if (!contiguous and !m.contiguous) {"),
    ("ex-grow-link", "a directory's size may arrive before the link to its new cluster", "exfat.zig", "            errdefer v.broken = true;\n            try v.barrier();\n        }\n        if (!m.is_root) {", "            errdefer v.broken = true;\n        }\n        if (!m.is_root) {"),
    ("ex-set-order", "an entry may arrive before the end of its long name", "exfat.zig", "            try v.writeSlots(m, edge, at + n - edge);\n            try v.barrier();\n        }\n        const near", "            try v.writeSlots(m, edge, at + n - edge);\n        }\n        const near"),
    ("ex-tidy", "sets lie anywhere", "exfat.zig", "if (v.tidy and n <= atom_slots and", "if (!v.tidy and n <= atom_slots and"),
    ("ex-drop-order", "an entry goes after the end of its name", "exfat.zig", "        try v.writeSlots(m, n.first, near - n.first);\n        try v.barrier();", "        try v.writeSlots(m, n.first, near - n.first);"),
    ("ex-past-end", "what lies behind the end of a directory is not cleared", "exfat.zig", "        if (!any) return;", "        if (any or !any) return;"),
    ("ex-end", "nothing marks slots left out before a new entry", "exfat.zig", "            for (m.slots.items[m.end..at]) |*s| s[0] = f.Type.unused;\n", "            for (m.slots.items[m.end..at]) |*s| s[0] = f.Type.end;\n"),
    ("ex-extend-order", "a file's size may arrive before the links to its new clusters", "exfat.zig", "        r.count = 0;\n        r.first = 0;\n        try v.barrier();", "        r.count = 0;\n        r.first = 0;"),
    ("ex-write-order", "a file's size may arrive before its contents", "exfat.zig", "bytes[@intCast(at - off)..]);\n        try v.barrier();", "bytes[@intCast(at - off)..]);"),
    ("ex-shrink-order", "a chain is cut before the size says so", "exfat.zig", "        try v.setExtent(n, x);\n        try v.barrier();\n        if (size == 0) return v.freeExtent(old);", "        try v.setExtent(n, x);\n        if (size == 0) return v.freeExtent(old);"),
    ("ex-cut-order", "the rest of a chain is let go before it is cut off", "exfat.zig", "        try v.setLink(cut, f.eoc);\n        try v.barrier();", "        try v.setLink(cut, f.eoc);"),
    ("ex-move-order", "a moved file's name goes before its copy has one", "exfat.zig", "        errdefer if (!v.broken) v.freeExtent(c) catch {};\n        try v.barrier();\n", "        errdefer if (!v.broken) v.freeExtent(c) catch {};\n"),
    ("ex-split-order", "the second entry of a set may arrive before the first", "exfat.zig", "        try v.writeAt(a, set[0..1]);\n        try v.barrier();", "        try v.writeAt(a, set[0..1]);"),
    ("ex-split", "a set in two sectors is changed without a checksum for both", "exfat.zig", "        if (!f.sealBoth(set, second)) {", "        set[1] = second.*;\n        f.seal(set);\n        if (false) {"),
    ("ex-feasible", "a change that cannot be made is noticed too late", "exfat.zig", "        if (!f.sealBoth(set, second)) return error.NotAtomic;", "        if (!f.sealBoth(set, second)) return;"),
    ("ex-dirty-mark", "the volume is not marked while it is changed", "exfat.zig", "        try v.setState(true, 0xff);", "        try v.setState(false, 0xff);"),
    ("ex-clean-mark", "the volume stays marked", "exfat.zig", "        try v.setState(v.was_dirty,", "        try v.setState(true,"),
    ("ex-slack", "old memory gets into the rest of a file's last cluster", "exfat.zig", "            @memset(buf[n..whole], 0);\n", ""),
    ("ex-valid", "old contents of the disk show behind the valid length", "exfat.zig", "            if (at >= n.valid) {", "            n.valid = n.size;\n            if (at >= n.valid) {"),
    ("ex-gap", "a gap behind the valid length is not filled with zeros", "exfat.zig", "        while (at < off) at += try v.overwrite(n, at, none", "        while (at < off and old.valid == 0) at += try v.overwrite(n, at, none"),
    ("ex-links", "a file whose clusters no longer lie in a row has no links", "exfat.zig", "for (r.first..r.last) |n| try v.setLink(@intCast(n), @intCast(n + 1));", "for (r.first..r.first) |n| try v.setLink(@intCast(n), @intCast(n + 1));"),
    ("ex-stale", "an entry that has changed since may be used", "exfat.zig", "            if (!std.mem.eql(u8, s, &now)) return error.Stale;", "            if (s[0] > 0xf0) return error.Stale;"),
    ("ex-inside", "a directory may be moved into itself", "exfat.zig", "        if (dir.key() == old.place.pieces[0].at) return error.BadName;\n", ""),
    ("ex-below", "a directory may be moved to one below it", "exfat.zig", "n.place.pieces[0].at == dir.key()) return error.BadName;", "n.place.pieces[0].at == dir.key()) return;"),
    ("ex-circle", "a size with more clusters than there are is believed", "exfat.zig", "        if (v.clustersFor(n.size) > v.geo.clusters or", "        if (v.clustersFor(n.size) > 1 << 62 or"),
    ("ex-upcase", "the volume's up-case table may be damaged", "exfat.zig", "if (f.tableSum(0, bytes) != rd(u32, &s, 4) or", "if ("),
    ("ex-boot", "the checksum of the boot region is not looked at", "exfat_format.zig", "if (rd(u32, s, i * 4) != sum) return error.NotExfat;", "if (rd(u32, s, i * 4) != sum) break;"),
    ("ex-short", "a volume may be larger than its device", "exfat_format.zig", "if (total > dev_size / sector or", "if (total > dev_size *| 2 or"),
    ("ex-sum", "a set with a wrong checksum is a file", "exfat_format.zig", "    if (rd(u16, &set[0], 2) != setSum(set)) return null;\n", ""),
    ("ex-unsafe-name", "a name may lead out of its directory", "exfat_format.zig", "    if (dots == null and len <= 2) {", "    if (dots == null and len > 2000) {"),
    ("ex-slash", "a name may be a path", "exfat_format.zig", "c.* == '/' or", ""),
    ("ex-lost", "clusters that belong to nothing are not noticed", "exfat_check.zig", "    if (lost != 0) try r.add", "    if (lost > 1 << 30) try r.add"),
    ("ex-shared", "clusters that two files have are not noticed", "exfat_check.zig", "            try w.r.add(.{ .kind = .shared_cluster, .start = start });\n            return false;", "            return true;"),
    ("ex-unmarked", "clusters in use that are marked free are not noticed", "exfat_check.zig", "        if (unmarked != 0) try w.r.add(.{ .kind = .free_cluster_used, .start = x.start, .count = unmarked });", "        if (unmarked > 1 << 30) try w.r.add(.{ .kind = .free_cluster_used, .start = x.start, .count = unmarked });"),
    ("ex-unknown", "a volume with entries nobody knows is cleaned up", "exfat_check.zig", "            else => try w.r.add(.{ .kind = .unknown_entry, .start = d.start, .slot = i }),", "            else => {},"),
    ("sq-used", "an image may be larger than its device", "squashfs_format.zig", "if (s.used > dev_size or", "if (s.used > dev_size *| 2 or"),
    ("sq-tables", "a table may lie behind the end", "squashfs_format.zig", " or t.at > s.used or t.bytes > s.used - t.at) return null;", ") return null;"),
    ("sq-slash", "a name may be a path", "squashfs_format.zig", 'return std.mem.indexOfAny(u8, name, "/\\x00") == null;', "return true;"),
    ("sq-raw", "a packed block of metadata has no more room than one of data", "squashfs.zig", "@max(bs, f.meta_size)", "bs"),
    ("sq-slot", "a block that could not be read is taken for another", "squashfs.zig", "        if (at < Super.len or at > end or end - at < 2) return error.Corrupt;\n", "        if (at > end or end - at < 2) return error.Corrupt;\n"),
    ("sq-kind", "a file may be of another kind than its directory says", "squashfs.zig", "if (n.kind != e.kind or n.number != e.number)", "if (n.number != e.number)"),
    ("sq-hole", "a hole has old memory in it", "squashfs.zig", "                @memset(out, 0);\n                continue;", "                continue;"),
    ("sq-back", "blocks are only found forwards", "squashfs.zig", "        if (index < n.index) {", "        if (index < n.index and index > 1 << 40) {"),
    ("sq-tail", "a tail may lie behind its fragment", "squashfs.zig", "if (n.fragment_off > v.fragment.len or tail > v.fragment.len - n.fragment_off) return error.Corrupt;", "if (n.fragment_off > v.fragment.len or tail > v.super.block_size) return error.Corrupt;"),
    ("sq-short", "a block may be shorter than its file needs", "squashfs.zig", "if (v.block.len != @min(bs, n.size - (at - in))) return error.Corrupt;", ""),
    ("sq-cached", "a block is taken for one of another size", "squashfs.zig", "if (b.len != 0 and b.at == at and b.size == size) return;", "if (b.at == at) return;"),
    ("sq-value", "a value that many attributes have is read in place", "squashfs.zig", "const direct = t & 0x100 == 0;", "const direct = true;"),
    ("sq-rest", "what follows a packed block is ignored", "codec.zig", "d.finish() catch return error.Corrupt;", ""),
    ("sq-count", "fewer inodes than the superblock says are not noticed", "squashfs_check.zig", "        if (c.inodes.items.len != s.inodes) try c.found(.bad_inode, 0);", ""),
    ("sq-links", "wrong link counts are not noticed", "squashfs_check.zig", "} else if (n.dir == null and n.links != n.seen) try c.found(.bad_links, n.number);", "}"),
    ("sq-lost", "inodes in no directory are not noticed", "squashfs_check.zig", "                try c.found(.lost_inode, n.number);\n", ""),
    ("sq-order", "names in the wrong order are not noticed", "squashfs_check.zig", "if (std.mem.order(u8, last[0..last_len], e.name()) != .lt) try", "if (last_len > 9999) try"),
    ("sq-twice", "a directory in two places is not noticed", "squashfs_check.zig", "                try c.found(.shared_directory, n.number);\n                continue;", "                continue;"),
    ("sq-overlap", "blocks that overlap are not noticed", "squashfs_check.zig", "            if (x.p.at < end) {", "            if (x.p.at < end and end > 1 << 40) {"),
    ("sq-want", "the length of a block is not compared", "squashfs_check.zig", "if (x.w.exact) len != x.w.want else", "if (x.w.exact) len == 0 else"),
    ("sq-need", "a tail behind its fragment is not noticed", "squashfs_check.zig", "len < x.w.want or len == 0)", "len == 0)"),
    ("sq-same", "two inodes with one number are not noticed", "squashfs_check.zig", "if (seen.isSet(n.number)) try c.found(.bad_number, n.number);", ""),
    ("sq-export", "wrong exports are not noticed", "squashfs_check.zig", "if (std.mem.readInt(u64, &ref, .little) != n.ref) try", "if (false) try"),
    ("sq-parent", "a wrong parent is not noticed", "squashfs_check.zig", "if (n.parent != d.number) try c.found(.bad_parent, n.number);", ""),
    ("sq-absent", "the table of owners need not be there", "squashfs_format.zig", "        if (s.id_table == none or s.fragments", "        if (s.fragments"),
    ("sw-last", "the superblock may arrive before the rest", "output.zig", "        if (o.len != 0) try o.send(o.len);\n        try o.dev.flush();", "        if (o.len != 0) try o.send(o.len);"),
    ("sw-old", "an older image is written over before it is none", "squashfs_write.zig", "        try dev.zero(0, 512);\n        try dev.flush();", "        try dev.zero(0, 512);"),
    ("sw-sector", "an older image loses its first blocks before its superblock", "squashfs_write.zig", "try dev.zero(0, 512);", "try dev.zero(0, chunk);"),
    ("sw-rewind", "what comes before a second copy is lost", "output.zig", "        try o.dev.read(at, o.buffer[0..chunk]);\n", ""),
    ("sw-twice", "the same contents are stored twice", "squashfs_write.zig", "            try b.out.rewind(start);\n", ""),
    ("sw-order", "names are not put in order", "squashfs_write.zig", "else std.mem.lessThan(u8, x.name, y.name);", "else x.node < y.node;"),
    ("sw-same", "two files may have one name", "squashfs_write.zig", "if (last.dir == e.dir and std.mem.eql(u8, last.name, e.name)) return error.AlreadyExists;", "if (last.dir == e.dir and last.node == e.node) return error.AlreadyExists;"),
    ("sw-block", "entries under one header have inodes in several blocks", "squashfs_write.zig", "if (x.ref >> 16 != head.ref >> 16) break;", "if (x.ref >> 16 != head.ref >> 16 and count > 256) break;"),
    ("sw-index", "the index says where the wrong name is", "squashfs_write.zig", ".append(b.gpa, .{ .off = size,", ".append(b.gpa, .{ .off = size + 12,"),
    ("sw-header", "a block may begin in the middle of a list", "squashfs_write.zig", "                if (t.len + bytes >= f.meta_size) break;\n", ""),
    ("sw-count", "more entries than one header can have", "squashfs_write.zig", "while (count < 256 and i", "while (i"),
    ("sw-links", "hard links are not counted", "squashfs_write.zig", "        b.nodes.items[@intFromEnum(n)].links += 1;", "        b.nodes.items[@intFromEnum(n)].links = 1;"),
    ("sw-fragment", "a fragment gets more than a block", "squashfs_write.zig", "if (b.fragment_len + bytes.len > b.fragment.len) try", "if (b.fragment_len > b.fragment.len) try"),
    ("sw-owners", "more owners than there are numbers", "squashfs_write.zig", "if (b.ids.items.len == std.math.maxInt(u16)) return error.TooBig;", ""),
    ("sw-name", "a name may lead out of the image", "squashfs_write.zig", "        if (!f.safeName(name)) return error.BadName;\n", ""),
    ("sw-full", "a pack that did not fit is taken for one", "codec.zig", "                    if (done == out.len or (s.in == 0 and s.out == 0)) return null;", "                    if (done == out.len or (s.in == 0 and s.out == 0)) return done;"),
    ("wk-room", "directories may share what they hold", "walk.zig", "                        if (d.len > w.room) return error.Corrupt;\n                        w.room -= d.len;", ""),
    ("is-both", "the two forms of a number are not compared", "iso_format.zig", ".agree = extent.agree and size.agree and volume.agree,", ".agree = extent.agree and size.agree and volume.agree or len != 0,"),
    ("is-name", "a name longer than its record", "iso_format.zig", "        if (name_len == 0 or name_len > len - min_len) return null;", "        if (name_len == 0) return null;"),
    ("is-zone", "times are not taken to Greenwich", "iso_format.zig", "+ second - east * 900;", "+ second - east * 0;"),
    ("is-boot", "any catalog is one", "iso_format.zig", " and e[31] == 0xaa and sum == 0;", " and e[31] == 0xaa;"),
    ("is-dir", "a directory may be outside of the image", "iso.zig", "        if (start == 0 or len == 0 or at > v.dev.size or len > v.dev.size - at) return error.Corrupt;", "        if (start == 0 or len == 0 or at == 0) return error.Corrupt;"),
    ("is-extent", "contents may be outside of the image", "iso_check.zig", "if (r.size != 0 and (start > v.dev.size or r.size > v.dev.size - start)) try", "if (r.size != 0 and start > v.dev.size) try"),
    ("is-hops", "an area may go on in itself", "iso.zig", "        for (0..32) |_| {\n            var next", "        while (true) {\n            var next"),
    ("is-area", "an area may be longer than its sector", "iso.zig", "            if (n[1] >= f.sector or n[2] > f.sector - n[1]) return error.Corrupt;", ""),
    ("is-entry", "an entry may be longer than its area", "iso.zig", "                if (len > area.len) return error.Corrupt;", "                if (len > area.len) break;"),
    ("is-short", "an entry may be shorter than what it says", "iso.zig", "                        return if (x.len < least) error.Corrupt else true;", "                        return x.len >= least;"),
    ("is-skip", "bytes of others are taken for Rock Ridge", "iso.zig", "            v.skip = s[6];", "            v.skip = 0;"),
    ("is-xa", "Rock Ridge behind CD-ROM XA is not found", "iso.zig", "for ([_]u8{ 0, 14 }) |off|", "for ([_]u8{0}) |off|"),
    ("is-er", "Rock Ridge that does not say which it is comes first", "iso.zig", "return if (a.extension) .certain else .likely;", "return .certain;"),
    ("is-relocated", "a moved directory is in two places", "iso.zig", "                    if (a.relocated) continue;\n", ""),
    ("is-child", "a moved directory need not be one", "iso.zig", " or !r.isDir() or !r.isDot() or r.start() != start) return", ") return"),
    ("is-associated", "what belongs to another file is one", "iso.zig", "if (r.isDot() or r.flags & f.Flags.associated != 0) continue;", "if (r.isDot()) continue;"),
    ("is-safe", "a name may lead somewhere else", "iso.zig", "                if (!unix.safeName(n.name())) return error.Corrupt;", ""),
    ("is-kind", "a file may be a directory as well", "iso.zig", "        if ((kind == .directory) != n.isDir()) return error.Corrupt;", ""),
    ("is-parts", "only the first part of a file is read", "iso.zig", "                    try it.rest(&n);", ""),
    ("is-back", "reading does not go back", "iso.zig", "        if (off < n.off) {\n            n.at = n.record;\n            n.off = 0;\n        }", ""),
    ("is-gap", "a file with gaps is read as if it had none", "iso.zig", "        if (n.unsupported) return error.UnsupportedLayout;\n", ""),
    ("is-device", "a device number in one half is taken for a minor one", "iso.zig", "if (major == 0 and minor > 0xff) minor else", "if (false) minor else"),
    ("is-step", "a link has no slash between two entries", "iso.zig", "            a.step = flags & 1 == 0;", "            a.step = flags & 1 == 0 and rest.len != 0;"),
    ("is-large", "a path table is as large as it says", "iso_check.zig", "        if (size != d.path_size) return c.found(.bad_path_table, block);\n", ""),
    ("is-table", "a path table in another order", "iso_check.zig", "                if (which[parent - 1] != x.parent) return", "                if (false) return"),
    ("iw-last", "the descriptor may arrive before the rest", "iso_write.zig", "        try b.dev.write(at + 512, x[512..]);\n        try out.finish();\n        try b.dev.write(at, x[0..512]);", "        try b.dev.write(at, &x);\n        try out.finish();"),
    ("iw-old", "an older image is written over before it is none", "iso_write.zig", "        try dev.flush();\n        try dev.zero(0, first_data * f.sector);", "        try dev.zero(0, first_data * f.sector);"),
    ("iw-pad", "what was sent is not read back right", "output.zig", "        if (sent == buf.len) return;\n", "        if (sent != 0) return;\n"),
    ("iw-area", "an area goes on in the next sector", "iso_write.zig", "            if (left > f.sector - in) try areas.appendNTimes(a, 0, (f.sector - in) % f.sector);", "            if (left > f.sector - in) try areas.appendNTimes(a, 0, 0);"),
    ("iw-cross", "a record goes on in the next sector", "iso_write.zig", "            if (w.out.pos() % f.sector + record.len > f.sector) try w.out.pad(f.sector);\n", ""),
    ("iw-key", "names may differ only in their letters", "iso_write.zig", "wr(u16, key, 4 + i * 2, names.up(u));", "wr(u16, key, 4 + i * 2, u);"),
    ("iw-half", "half a character may be left", "iso_write.zig", "            if (keep != 0 and keep < base.len and base[keep - 1] & 0xfc00 == 0xd800) keep -= 1;\n", "            if (keep > base.len) keep -= 1;\n"),
    ("iw-order", "records are not in the order of names", "iso_write.zig", "            if (p != q) return p == '.' or (q != '.' and p < q);", "            if (p != q) return p > q;"),
    ("iw-part", "the parts of a file overlap", "iso_write.zig", "                x.start += max_part / f.sector;", "                x.start += max_part / f.sector - 1;"),
    ("iw-table", "what was in the table's place stays", "iso_write.zig", "            @memset(first[8..64], 0);\n", ""),
    ("iw-dev", "device numbers are in halves", "iso_write.zig", "const whole = major != 0 and minor <= 0xff;", "const whole = false;"),
    ("iw-dev-large", "large device numbers are in one half", "iso_write.zig", "const whole = major != 0 and minor <= 0xff;", "const whole = major != 0;"),
    ("iw-shift", "contents are moved from the front", "iso_write.zig", "            at -= part.len;\n            try b.dev.read(at, part);", "            at -= part.len;\n            try b.dev.read(from + (end - at - part.len), part);"),
    ("iw-reserve", "what was reserved for directories is not looked at", "iso_write.zig", "        if (need * f.sector > reserved) {", "        if (reserved == 0) {"),
    ("iw-left", "bytes from before stay in what was reserved", "iso_write.zig", "        while (out.pos() < first_data * f.sector + reserved) {", "        while (false) {"),
    ("iw-sum", "the sum of the boot loader leaves out its end", "iso_write.zig", "const n = @min(4, part.len - i);", "const n = @min(4, part.len - i) / 4 * 4;"),
    ("iw-links", "hard links are not counted", "iso_write.zig", "        b.nodes.items[@intFromEnum(n)].links += 1;", "        b.nodes.items[@intFromEnum(n)].links = 1;"),
    ("iw-same", "two files may have one name", "iso_write.zig", "if (last.dir == e.dir and std.mem.eql(u8, last.name, e.name)) return error.AlreadyExists;", "if (last.dir == e.dir and last.node == e.node) return error.AlreadyExists;"),
    ("iw-name", "a name may lead out of the image", "iso_write.zig", "        if (!unix.safeName(name)) return error.BadName;\n", ""),
]


def main():
    zig, work, rest = os.path.expanduser(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:]
    part, parts = 0, 1
    if rest and re.fullmatch(r"\d+/\d+", rest[0]):
        part, parts = map(int, rest.pop(0).split("/"))
    todo = [m for i, m in enumerate(M) if i % parts == part and (not rest or m[0] in rest)]
    tree = os.path.join(work, "copy")
    shutil.rmtree(tree, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "src"), os.path.join(tree, "src"))

    def test(name=""):
        # What only one kind of filesystem has is for the tests of that one to find.
        only = ["--test-filter", "exFAT"] if name.startswith("exfat") else ["--test-filter", "fat_tests"] if name.startswith("fat") else ["--test-filter", "SquashFS"] if name.startswith(("squashfs", "codec")) else ["--test-filter", "ISO", "--test-filter", "Rock"] if name.startswith("iso") else ["--test-filter", "ISO", "--test-filter", "SquashFS"] if name.startswith("output") else []
        cmd = [zig, "test", "-OReleaseSafe", "-fllvm", "--cache-dir", os.path.join(work, "cache"), *only, "--dep", "zig_inflate", "--dep", "zig_zstd", "-Mroot=src/root.zig", *("-M%s=%s" % (n, os.path.join(HERE, "..", n, "src", f)) for n, f in [("zig_inflate", "lib.zig"), ("zig_zstd", "root.zig")])]
        try:
            p = subprocess.run(cmd, cwd=tree, capture_output=True, text=True, errors="replace", timeout=240)
            return p.returncode, p.stdout + p.stderr
        except subprocess.TimeoutExpired:
            return -1, ""

    # If a test fails already, every mutation would look caught.
    code, out = test()
    if code:
        sys.exit("the unmutated copy is not green:\n" + out[-2000:])
    ok = True
    for ident, what, name, old, new in todo:
        path = os.path.join(tree, "src", name)
        with open(path, encoding="utf-8") as f:
            source = f.read()
        if source.count(old) != 1:
            print(f"| `{ident}`: {what} | `src/{name}` | INVALID | the snippet occurs {source.count(old)} times |", flush=True)
            ok = False
            continue
        with open(path, "w", encoding="utf-8") as f:
            f.write(source.replace(old, new))
        code, out = test(name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(source)
        red = sorted(set(re.findall(r"\d+/\d+ [\w.]*?test\.(.*?)\.\.\.(?!OK)", out)))
        if re.search(r"^src/\S+: error: ", out, re.M) and not red:
            result, tests = "INVALID", "does not compile"
        elif code == 0:
            result, tests = "SURVIVED", ""
        elif code == -1:
            result, tests = "hung", ""
        else:
            result, tests = "red", "; ".join(red)
        ok &= result in ("red", "hung")
        print(f"| `{ident}`: {what} | `src/{name}` | {result} | {tests} |", flush=True)
    sys.exit(not ok)


main()
