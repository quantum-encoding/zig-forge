#!/usr/bin/env python3
"""Mutation-test zig_db's external anchors: break what each anchor guards, require the
anchor test to fail, restore, require it to pass. Prints one MUTATIONS.md row per case.

Run from programs/zig_db: python3 -I tools/mutate_anchors.py <zig> <cache-dir>
"""
import os
import subprocess
import sys

ZIG, CACHE = sys.argv[1], sys.argv[2]
OPTS = os.path.join(CACHE, "anchor-opts.zig")
os.makedirs(CACHE, exist_ok=True)
with open(OPTS, "w") as f:
    f.write('pub const mutation = "none";\n')


def test_cmd(root, filt):
    return [ZIG, "test", "--cache-dir", CACHE, "--test-filter", filt,
            "--dep", "zig_db_options", f"-Mroot={root}", f"-Mzig_db_options={OPTS}"]


CASES = [
    ("crc32c: table polynomial 0x82F63B78 -> 0xEDB88320 (CRC-32/IEEE)", "src/crc32c.zig",
     "const poly: u32 = 0x82F63B78;", "const poly: u32 = 0xEDB88320;",
     "src/crc32c.zig", "RFC 3720 B.4 vectors on the table path"),
    ("crc32c: ARMv8 path uses crc32x (IEEE) instead of crc32cx", "src/crc32c.zig",
     "crc32cx %[out:w], %[c:w], %[v:x]", "crc32x %[out:w], %[c:w], %[v:x]",
     "src/crc32c.zig", "RFC 3720 B.4 vectors on the selected path"),
    ("crc32c: final inversion dropped", "src/crc32c.zig",
     "    return ~updateAny(0xFFFFFFFF, data);", "    return updateAny(0xFFFFFFFF, data);",
     "src/crc32c.zig", "RFC 3720 B.4 vectors on the selected path"),
    ("bm25: tf saturation numerator loses (k1 + 1)", "src/text.zig",
     ".score = (tf * (p.k1 + 1)) /", ".score = (tf * p.k1) /",
     "src/text.zig", "BM25 matches SQLite FTS5"),
    ("bm25: length normalisation inverted (avgdl / dl)", "src/text.zig",
     "p.b * dl / avgdl", "p.b * avgdl / dl",
     "src/text.zig", "BM25 matches SQLite FTS5"),
    ("bm25: FTS5 idf floor removed", "src/text.zig",
     "break :blk if (v <= 0) 1e-6 else v;", "break :blk v;",
     "src/text.zig", "BM25 matches SQLite FTS5"),
    ("bm25: document frequency counted once per query, not per term", "src/text.zig",
     "const df: f64 = @floatFromInt(contrib.items.len - first);",
     "const df: f64 = @floatFromInt(contrib.items.len);",
     "src/text.zig", "BM25 matches SQLite FTS5"),
    ("tokeniser: ASCII case folding off", "src/text.zig",
     "        'A'...'Z' => cp + 32,", "        'A'...'Z' => cp,",
     "src/text.zig", "BM25 matches SQLite FTS5"),
]


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    return r.returncode == 0


ok = True
for name, path, old, new, root, filt in CASES:
    src = open(path).read()
    if src.count(old) != 1:
        print(f"| {name} | SKIP: pattern not found exactly once |")
        ok = False
        continue
    try:
        open(path, "w").write(src.replace(old, new))
        red = not run(test_cmd(root, filt))
    finally:
        open(path, "w").write(src)
    green = run(test_cmd(root, filt))
    verdict = "red, then green after revert" if red and green else f"FAILED (red={red}, green={green})"
    ok = ok and red and green
    print(f"| {name} | `{filt}` | {verdict} |")
sys.exit(0 if ok else 1)
