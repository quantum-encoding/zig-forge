#!/usr/bin/env python3
"""Name the files of pick.zig after the check that refused them, and drop those that pyarrow
does not refuse: pick.py PICK FOUND OUT. Checks of which none is left are listed."""
import collections, os, shutil, subprocess, sys
import pyarrow.parquet as pq

pick, found, out = sys.argv[1:]
os.makedirs(out, exist_ok=True)


def refuses(path):
    try:
        pq.ParquetFile(path, page_checksum_verification=True).read()
        return False
    except Exception:
        return True


all = collections.defaultdict(list)
names = sorted(os.listdir(found))
at = {}
for a in {n.split(".")[0] for n in names}:
    # The address is the one to return to.
    line = subprocess.run(["addr2line", "-e", pick, hex(int(a, 16) - 1)], capture_output=True, text=True).stdout.split(" ")[0]
    at[a] = os.path.basename(line.strip())
for n in names:
    a, _, error = n.split(".")
    all[at[a]].append((os.path.getsize(os.path.join(found, n)), n, error))
for where, l in sorted(all.items()):
    good = [x for x in sorted(l) if refuses(os.path.join(found, x[1]))]
    if not good:
        print("only here:", where, l[0][2], l[0][1])
    for k, (_, n, error) in enumerate(good[:2]):
        name, line = where.split(":")
        shutil.copyfile(os.path.join(found, n), os.path.join(out, "%s-%s.%d.parquet" % (name.replace(".zig", ""), line, k)))
print(len(all), "checks")
