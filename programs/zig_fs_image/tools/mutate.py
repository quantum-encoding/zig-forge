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
        only = ["--test-filter", "exFAT"] if name.startswith("exfat") else ["--test-filter", "fat_tests"] if name.startswith("fat") else ["--test-filter", "SquashFS"] if name.startswith(("squashfs", "codec")) else []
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
