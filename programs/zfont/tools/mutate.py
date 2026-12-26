#!/usr/bin/env python3
"""Break one thing at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [cache-dir] [mutation-id ...]
    python3 -I tools/mutate.py --check     # every snippet occurs exactly once

Ported from programs/zig_tui/tools/mutate.py. Run from programs/zfont with a clean tree.
Each mutation replaces one exact snippet in one source file (it must occur exactly once),
runs `zig build test`, collects the goldens that differ and the tests that failed, and
restores the file whatever happens. Prints a Markdown table for MUTATIONS.md. Exit 1 if any
mutation left the suite green.
"""
import os
import re
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

MUTATIONS = [
    {"id": "contour-ends-unchecked", "what": "contour end points need not increase", "file": "src/truetype.zig",
     "find": "        if (end <= last) return error.BadGlyph;", "replace": "        if (false and end <= last) return error.BadGlyph;"},
    {"id": "depth-off-by-one", "what": "compound glyphs may nest 9 deep", "file": "src/truetype.zig",
     "find": "        if (depth >= limits.max_depth) return error.TooComplex;", "replace": "        if (depth > limits.max_depth) return error.TooComplex;"},
    {"id": "components-uncapped", "what": "no cap on compound components", "file": "src/truetype.zig",
     "find": "            if (components.* > limits.max_components) return error.TooComplex;", "replace": "            if (components.* > 1 << 30) return error.TooComplex;"},
    {"id": "points-uncapped", "what": "a simple glyph may hold more points than the outline", "file": "src/truetype.zig",
     "find": "    if (npts > limits.max_points or base + npts > out.points.len) return error.TooComplex;",
     "replace": "    if (npts > 1 << 20) return error.TooComplex;"},
    {"id": "cmap4-delta-overflow", "what": "cmap format 4 adds idDelta without wrapping", "file": "src/truetype.zig",
     "find": "    if (ro == 0) return c +% delta;", "replace": "    if (ro == 0) return @as(u32, c) + delta;"},
    {"id": "glyph-past-numglyphs", "what": "a cmap glyph past numGlyphs is returned", "file": "src/truetype.zig",
     "find": "        return if (g < self.num_glyphs) @intCast(g) else 0;", "replace": "        return @truncate(g);"},
    {"id": "hmetrics-unshared", "what": "glyphs past numberOfHMetrics read their own advance slot", "file": "src/truetype.zig",
     "find": "        const i = @min(gid, self.num_hmetrics - 1);", "replace": "        const i = gid;"},
    {"id": "kern-search-reversed", "what": "kern binary search goes the wrong way", "file": "src/truetype.zig",
     "find": "            if (k < key) lo = mid + 1 else hi = mid;", "replace": "            if (k > key) lo = mid + 1 else hi = mid;"},
    {"id": "kern-coverage", "what": "the horizontal format-0 kern subtable is not recognised", "file": "src/truetype.zig",
     "find": "cov >> 8, cov & 0x0007 == 0x0001, 6 };", "replace": "cov >> 8, cov & 0x0007 == 0x0003, 6 };"},
    {"id": "loca-backwards", "what": "a loca entry may start after it ends", "file": "src/truetype.zig",
     "find": "        if (start > end or end > self.glyf.len) return error.BadGlyph;", "replace": "        if (end > self.glyf.len) return error.BadGlyph;"},
    {"id": "head-magic", "what": "the head magic number is not checked", "file": "src/truetype.zig",
     "find": "        if (f.head.len < 54 or try u32At(f.head, 12) != 0x5F0F3CF5) return error.BadTable;",
     "replace": "        if (f.head.len < 54) return error.BadTable;"},
    {"id": "cff-accepted", "what": "a CFF table is not refused", "file": "src/truetype.zig",
     "find": "            if (std.mem.eql(u8, tag, \"CFF \") or std.mem.eql(u8, tag, \"CFF2\")) return error.CffOutlines;\n            inline for",
     "replace": "            inline for"},
    {"id": "rule-variable-ok", "what": "the bundled-font rule accepts variation tables", "file": "src/static_check.zig",
     "find": "        if (std.mem.eql(u8, tag, \"fvar\") or std.mem.eql(u8, tag, \"gvar\")) return error.VariableFont;\n", "replace": ""},
    {"id": "raster-area-split", "what": "a single-pixel crossing puts all its area on one side", "file": "src/raster.zig",
     "find": "                a.acc[row + x0i] += d - d * xmf;", "replace": "                a.acc[row + x0i] += d * xmf;"},
    {"id": "raster-no-abs", "what": "coverage ignores contours wound the other way", "file": "src/raster.zig",
     "find": "            data[y * w + x] = @intFromFloat(@min(1, @abs(sum)) * 255 + 0.5);",
     "replace": "            data[y * w + x] = @intFromFloat(@min(1, @max(0, sum)) * 255 + 0.5);"},
    {"id": "raster-offset-unbounded", "what": "a glyph far from the origin is rasterized anyway", "file": "src/raster.zig",
     "find": "    const lim: f32 = 1 << 14;", "replace": "    const lim: f32 = 1 << 24;"},
    {"id": "raster-implied-point", "what": "no implied on-curve point between two off-curve points", "file": "src/raster.zig",
     "find": "                const m = mid(cp, qp);", "replace": "                const m = qp;"},
    {"id": "cache-quarter-offset", "what": "the cache rasterizes quarter offsets as eighths", "file": "src/cache.zig",
     "find": "@as(f32, @floatFromInt(subpx)) / 4,", "replace": "@as(f32, @floatFromInt(subpx)) / 8,"},
    {"id": "cache-no-hit", "what": "the cache rasterizes on every call", "file": "src/cache.zig",
     "find": "        if (self.atlas.get(key)) |e| return e;\n", "replace": "        _ = self.atlas.get(key);\n"},
    {"id": "kern-sign", "what": "kerning moves the pen the wrong way", "file": "src/text.zig",
     "find": "        if (prev) |p| pen += @as(f32, @floatFromInt(face.font.kerning(p, g))) * s;",
     "replace": "        if (prev) |p| pen -= @as(f32, @floatFromInt(face.font.kerning(p, g))) * s;"},
    {"id": "quarter-floor", "what": "pens truncate to the quarter grid instead of rounding", "file": "src/text.zig",
     "find": "@floor(pen * 4 + 0.5)", "replace": "@floor(pen * 4)"},
    {"id": "pen-overflow", "what": "a pen past i32 is converted all the same", "file": "src/text.zig",
     "find": "std.math.lossyCast(i32, @floor(pen * 4 + 0.5))", "replace": "@as(i32, @intFromFloat(@floor(pen * 4 + 0.5)))"},
    {"id": "wrap-width-stale", "what": "a line's width leaves out the words after the first", "file": "src/text.zig",
     "find": "                    run = joined;\n", "replace": ""},
    {"id": "wrap-no-kern-across", "what": "a line's width forgets the glyph before a joined word", "file": "src/text.zig",
     "find": "                var joined = run;\n", "replace": "                var joined = Run{ .width = run.width };\n"},
    {"id": "utf8-overlong-e0", "what": "E0 accepts an overlong second byte", "file": "src/text.zig",
     "find": "            0xE0 => .{ 3, 0xA0, 0xBF },", "replace": "            0xE0 => .{ 3, 0x80, 0xBF },"},
    {"id": "utf8-eats-bad-byte", "what": "replacement swallows the byte that broke the sequence", "file": "src/text.zig",
     "find": "                self.i = at;\n", "replace": "                self.i = @min(at + 1, d.len);\n"},
    {"id": "wrap-first-paragraph", "what": "wrap stops at the first newline", "file": "src/text.zig",
     "find": "        if (para_end == text.len) break;", "replace": "        if (para_end <= text.len) break;"},
    {"id": "atlas-mru", "what": "the atlas evicts the most recently used page", "file": "src/atlas.zig",
     "find": "                if (p.used < self.pages.items[lru].used) lru = i;", "replace": "                if (p.used > self.pages.items[lru].used) lru = i;"},
    {"id": "atlas-empties-kept", "what": "glyphs without a picture are never forgotten", "file": "src/atlas.zig",
     "find": "if (self.empty.items.len >= max_empty) {", "replace": "if (self.empty.items.len >= 1 << 40) {"},
    {"id": "atlas-empties-drop-others", "what": "forgetting them also drops a glyph that got a picture since", "file": "src/atlas.zig",
     "find": "|old| if (old.w == 0) {", "replace": "|old| if (old.w >= 0) {"},
    {"id": "atlas-evict-others", "what": "evicting drops keys that are on another page by now", "file": "src/atlas.zig",
     "find": "if (e.w != 0 and e.page == page) {", "replace": "if (e.w != 0) {"},
    {"id": "atlas-keys-kept", "what": "an evicted page keeps its list of keys", "file": "src/atlas.zig",
     "find": "        p.keys.clearRetainingCapacity();\n", "replace": ""},
    {"id": "cache-size-cap", "what": "sizes over 1024 pixels share a key", "file": "src/cache.zig",
     "find": "@min(face.px * 64, 1 << 31)", "replace": "@min(face.px * 64, 65535)"},
    {"id": "fine-is-coarse", "what": "the fine cut makes about a third of the chords it needs", "file": "src/raster.zig",
     "find": ".fine => .{ 1.0 / 256.0, 256, 256 },", "replace": ".fine => .{ 1.0 / 256.0, 4, 256 },"},
    {"id": "atlas-shelf-overlap", "what": "a shelf one pixel too short is reused", "file": "src/atlas.zig",
     "find": "            if (s.h >= h and s.h <= h + h / 4 + 2 and self.page_size - s.x >= w) {",
     "replace": "            if (s.h + 1 >= h and s.h <= h + h / 4 + 2 and self.page_size - s.x >= w) {"},
]


def limited(cmd, cwd, seconds):
    """Run `cmd`: its exit status, its output, and whether it took too long. Then all of it is
    stopped: `zig build` alone would leave the test it started running for ever."""
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=seconds)[0]
        return p.returncode, out, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, p.communicate()[0], True


def run_suite(zig, cache):
    # A failing test may print the bytes a mutant corrupted: decode them leniently.
    rc, out, hung = limited([zig, "build", "test", "--cache-dir", cache], HERE, 600)
    if hung:
        return rc, [], ["(hangs)"], False, out
    goldens = sorted(set(re.findall(r"golden ([A-Za-z0-9_@.]+) differs", out)))
    tests = sorted(set(re.findall(r"error: '([^']+)' (?:failed|terminated)", out)))
    compile_err = "compilation error" in out
    return rc, goldens, tests, compile_err, out


def check_snippets():
    bad = 0
    for m in MUTATIONS:
        n = open(os.path.join(HERE, m["file"]), encoding="utf-8").read().count(m["find"])
        if n != 1:
            print(f"{m['id']}: snippet occurs {n} times in {m['file']}")
            bad += 1
    print(f"{len(MUTATIONS)} mutations, {bad} bad snippets")
    return bad


def main():
    if sys.argv[1:] == ["--check"]:
        sys.exit(1 if check_snippets() else 0)
    zig = sys.argv[1]
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zfont-mutate-cache")
    only = set(sys.argv[3:])
    if check_snippets():
        sys.exit("fix the snippets first")
    rc, goldens, tests, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.stderr.write(out[-3000:])
        sys.exit("the suite is not green before mutating")
    rows = []
    survived = 0
    for m in MUTATIONS:
        if only and m["id"] not in only:
            continue
        path = os.path.join(HERE, m["file"])
        original = open(path, encoding="utf-8").read()
        try:
            open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
            rc, goldens, tests, compile_err, out = run_suite(zig, cache)
        finally:
            open(path, "w", encoding="utf-8").write(original)
        if compile_err:
            sys.stderr.write(out[-2000:])
            sys.exit(f"{m['id']}: the mutant does not compile; fix the mutation")
        red = rc != 0
        survived += not red
        print(f"{m['id']}: {'RED' if red else 'survived'}; goldens {goldens}; {len(tests)} tests", flush=True)
        rows.append((m, red, goldens, [t.split(".test.")[-1] for t in tests]))
    rc, _, _, _, out = run_suite(zig, cache)
    if rc != 0:
        sys.exit("the suite is not green after restoring")
    print()
    print("| mutation | file | result | goldens that differ | tests red |")
    print("|---|---|---|---|---|")
    for m, red, goldens, tests in rows:
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {'red' if red else '**survived**'} | "
              f"{', '.join(goldens) or 'none'} | {len(tests)}: {'; '.join(tests) or '-'} |")
    sys.exit(1 if survived else 0)


if __name__ == "__main__":
    main()
