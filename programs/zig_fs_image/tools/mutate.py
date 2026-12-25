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

    def test():
        cmd = [zig, "test", "-OReleaseSafe", "-fllvm", "--cache-dir", os.path.join(work, "cache"), "src/root.zig"]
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
        code, out = test()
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
