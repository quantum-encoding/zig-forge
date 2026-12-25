#!/usr/bin/env python3
"""Writes src/vertical.zig from Unicode's VerticalOrientation.txt.

usage: gen_vertical.py VerticalOrientation.txt > src/vertical.zig
"""
import hashlib, re, sys

data = open(sys.argv[1], "rb").read()
value = ["R"] * 0x110000
lines = data.decode().splitlines()
for pattern in (r"# @missing: (\w+)\.\.(\w+); (\w+)", r"(\w+)(?:\.\.(\w+))?\s*;\s*(\w+)"):
    for l in lines:
        m = re.match(pattern, l)
        if not m: continue
        a = int(m[1], 16)
        b = int(m[2] or m[1], 16)
        for c in range(a, b + 1): value[c] = {"Rotated": "R", "Upright": "U"}.get(m[3], m[3])
ranges = []
for c, v in enumerate(value):
    if v != "U": continue
    if ranges and ranges[-1][1] == c - 1: ranges[-1][1] = c
    else: ranges.append([c, c])
print("//! Characters that stay upright in vertical text: Vertical_Orientation=U.")
print("//! Written by tools/gen_vertical.py from %s," % lines[0].lstrip("# "))
print("//! https://www.unicode.org/Public/18.0.0/ucd/VerticalOrientation.txt")
print("//! sha256 %s" % hashlib.sha256(data).hexdigest())
print("""
const std = @import("std");

pub fn upright(cp: u32) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) hi = mid else if (cp > ranges[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

test "upright characters" {
    for ([_]u32{ 0xA7, 0xA9, 0x4E00, 0x3042, 0x1F600, 0xE000, 0x10FFFD }) |c| try std.testing.expect(upright(c));
    // Letters lie on their side, and so do brackets, whose turned forms a font may have.
    for ([_]u32{ 0, 'A', 0xA8, 0x300C, 0x3041, 0x10FFFF }) |c| try std.testing.expect(!upright(c));
}

const ranges = [_][2]u32{""")
for i in range(0, len(ranges), 6):
    print("    " + " ".join(".{ 0x%X, 0x%X }," % tuple(r) for r in ranges[i:i + 6]))
print("};")
