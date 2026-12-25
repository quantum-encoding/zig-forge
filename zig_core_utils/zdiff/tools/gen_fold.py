#!/usr/bin/env python3
"""Write src/fold.zig: what the C library's towlower and iswspace answer in a UTF-8 locale."""
import ctypes, locale, os, platform, sys
locale.setlocale(locale.LC_ALL, "C.UTF-8")
c = ctypes.CDLL(None)
c.towlower.argtypes = c.iswspace.argtypes = [ctypes.c_uint]
c.towlower.restype = ctypes.c_uint
runs = []  # lo, hi, step, delta
for x in range(0x80, 0x110000):
    d = c.towlower(x) - x
    if d == 0:
        continue
    if runs:
        lo, hi, step, delta = runs[-1]
        gap = x - hi
        if delta == d and (gap == step or (lo == hi and gap in (1, 2))):
            runs[-1] = (lo, x, gap, delta)
            continue
    runs.append((x, x, 1, d))
spaces = [x for x in range(0x110000) if c.iswspace(x)]
out = [
    "//! Lower case and white space beyond ASCII, as %s's towlower and iswspace answer in" % " ".join(platform.libc_ver()),
    "//! a UTF-8 locale. Written by tools/gen_fold.py; do not edit.",
    "",
    "const Run = struct { u21, u21, u2, i32 };",
    "",
    "/// First and last character, distance between them, and what to add for lower case.",
    "const runs = [_]Run{",
]
out += ["    .{ 0x%x, 0x%x, %d, %d }," % r for r in runs]
out += ["};", "", "pub fn lower(c: u21) u21 {", "    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;",
        "    var lo: usize = 0;", "    var hi: usize = runs.len;", "    while (lo < hi) {",
        "        const mid = (lo + hi) / 2;", "        if (c > runs[mid][1]) lo = mid + 1 else hi = mid;", "    }",
        "    if (lo == runs.len) return c;", "    const r = runs[lo];",
        "    if (c < r[0] or (c - r[0]) % r[2] != 0) return c;",
        "    return @intCast(@as(i32, c) + r[3]);", "}", "", "pub fn space(c: u21) bool {", "    return switch (c) {"]
parts, i = [], 0
while i < len(spaces):
    j = i
    while j + 1 < len(spaces) and spaces[j + 1] == spaces[j] + 1:
        j += 1
    parts.append("0x%x" % spaces[i] if i == j else "0x%x...0x%x" % (spaces[i], spaces[j]))
    i = j + 1
out += ["        " + ", ".join(parts) + " => true,", "        else => false,", "    };", "}", ""]
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../src/fold.zig"), "w").write("\n".join(out))
