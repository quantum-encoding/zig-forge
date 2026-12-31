#!/usr/bin/env python3
"""Write src/intl/zones.txt from the machine's copy of the IANA time zone database.

The database is in the public domain. Of each zone only the rule in force is kept: the POSIX
TZ string that ends its file (RFC 9636, 3.3). Dates before the last change of a zone's rules
therefore get the offsets those rules would give them.

usage: python3 -I tools/gen_zones.py [directory]
"""
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/zoneinfo"
skip = {"Factory", "localtime", "posixrules", "ROC", "ROK", "PRC"}
rows = []
for folder, _, files in os.walk(root, followlinks=True):
    for name in files:
        path = os.path.join(folder, name)
        zone = os.path.relpath(path, root)
        if zone in skip or zone.startswith(("posix/", "right/", "SystemV/", "US/Pacific-New")):
            continue
        with open(path, "rb") as f:
            data = f.read()
        if data[:4] != b"TZif" or data[4:5] < b"2":
            continue
        rule = data[:-1].rsplit(b"\n", 1)[1].decode("ascii")
        assert re.fullmatch(r"[A-Za-z0-9<>+\-:.,/]+", rule), (zone, rule)
        assert "J" not in rule.split(",", 1)[-1] or "," not in rule, (zone, rule)
        rows.append((zone.lower(), zone, rule))
rows.sort()
version = "unknown"
for name in ("+VERSION", "tzdata.zi"):
    path = os.path.join(root, name)
    if os.path.exists(path):
        with open(path) as f:
            version = f.readline().replace("# version", "").strip()
        break
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../src/intl/zones.txt")
with open(out, "w") as f:
    for _, zone, rule in rows:
        f.write(f"{zone} {rule}\n")
print(f"{len(rows)} zones, database {version}, {os.path.getsize(out)} bytes")
