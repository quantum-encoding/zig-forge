#!/usr/bin/env python3
"""Break one thing at a time, run the suite, record what turned red, put it back.

    python3 -I tools/mutate.py <zig> [cache-dir] [mutation-id ...]
    python3 -I tools/mutate.py --check     # every snippet occurs exactly once

Ported from programs/zig_tui/tools/mutate.py. Run from programs/zraster with a clean tree.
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
    {"id": "div255-floor", "what": "div255 truncates instead of rounding", "file": "src/color.zig",
     "find": "    return (x + 128 + ((x + 128) >> 8)) >> 8;", "replace": "    return x / 255;"},
    {"id": "over-no-saturate", "what": "scalar source-over drops the 255 clamp", "file": "src/color.zig",
     "find": "        out |= @as(u32, @min(255, s + div255(d * inv))) << shift;",
     "replace": "        out |= @as(u32, @as(u8, @intCast(s + div255(d * inv)))) << shift;"},
    {"id": "overV-no-saturate", "what": "vector source-over drops the 255 clamp", "file": "src/ops.zig",
     "find": "        out |= shl(@min(ff, s + div255V(d * inv)), sh);", "replace": "        out |= shl(s + div255V(d * inv), sh);"},
    {"id": "maskV-ignores-coverage", "what": "vector mask blend ignores coverage", "file": "src/ops.zig",
     "find": "            dst[i..][0..lanes].* = overV(scaleV(cv, k), d);",
     "replace": "            dst[i..][0..lanes].* = overV(cv, d) | (k & @as(V, @splat(0)));"},
    {"id": "blit-clip-offset", "what": "blit forgets the source offset of a clipped corner", "file": "src/ops.zig",
     "find": "    const sx0: usize = @as(usize, @intCast(sr.x)) + p.sx;", "replace": "    const sx0: usize = @as(usize, @intCast(sr.x));"},
    {"id": "coverage-offset", "what": "scalar coverage is clamp(1 - d) instead of clamp(0.5 - d)", "file": "src/shape.zig",
     "find": "    return @min(@max(0.5 - d, 0), 1);", "replace": "    return @min(@max(1.0 - d, 0), 1);"},
    {"id": "coverageV-centre", "what": "vector coverage samples a quarter pixel off centre", "file": "src/shape.zig",
     "find": "            const px = @as(F, @floatFromInt(xi)) + @as(F, @splat(0.5));",
     "replace": "            const px = @as(F, @floatFromInt(xi)) + @as(F, @splat(0.25));"},
    {"id": "radius-clamp", "what": "corner radius is not clamped to half the short side", "file": "src/shape.zig",
     "find": "        return .{ .cx = rect.x + hx, .cy = rect.y + hy, .hx = hx, .hy = hy, .r = std.math.clamp(radius, 0, r_max) };",
     "replace": "        return .{ .cx = rect.x + hx, .cy = rect.y + hy, .hx = hx, .hy = hy, .r = @max(radius, 0) + 0 * r_max };"},
    {"id": "kernel-residue", "what": "gaussian kernel centre does not take the rounding residue", "file": "src/shape.zig",
     "find": "    out[p] = 65536 - sum;", "replace": "    out[p] = @intFromFloat(@round(1.0 / total * 65536));"},
    {"id": "blur-rounding", "what": "column blur truncates instead of rounding", "file": "src/shape.zig",
     "find": "        for (out, acc) |*o, a| o.* = @intCast((a + 32768) >> 16);",
     "replace": "        for (out, acc) |*o, a| o.* = @intCast(a >> 16);"},
    {"id": "shadow-lru-mru", "what": "shadow cache evicts the most recently used mask", "file": "src/shape.zig",
     "find": "                if (e.used < self.entries[lru].used) lru = i;", "replace": "                if (e.used > self.entries[lru].used) lru = i;"},
    {"id": "shadow-bytes", "what": "shadow cache has no limit in bytes", "file": "src/shape.zig",
     "find": "bytes > max_bytes", "replace": "bytes > max_bytes * 1024"},
    {"id": "shadow-corner", "what": "the repeated middle of a shadow starts in the blur of the corner", "file": "src/shape.zig",
     "find": " + key.pad() + 1;", "replace": " + 1;"},
    {"id": "shadow-last-rows", "what": "a shadow's lower corners are one row off", "file": "src/shape.zig",
     "find": "m.height - (full_h - y) else half_h", "replace": "m.height - @min(m.height, full_h - y + 1) else half_h"},
    {"id": "dash-small", "what": "dashes in a cell without room for them", "file": "src/boxdraw.zig",
     "find": "    const whole = len <= n;", "replace": "    const whole = len < n;"},
    {"id": "rect-too-wide", "what": "a rectangle that is too wide keeps its far left", "file": "src/geom.zig",
     "find": "if (b - start > max) @max(start, -(1 << 30)) else start", "replace": "if (b - start > 2 * @as(i64, max)) @max(start, -(1 << 30)) else start"},
    {"id": "bilinear-truncate", "what": "bilinear result truncates instead of rounding", "file": "src/scale.zig",
     "find": "    return (top * (256 - fy) + bot * fy + 32768) >> 16;", "replace": "    return (top * (256 - fy) + bot * fy) >> 16;"},
    {"id": "nearest-corner", "what": "nearest samples pixel corners, not centres", "file": "src/scale.zig",
     "find": "    return @intCast(((2 * i + 1) * s) / (2 * d));", "replace": "    return @intCast((i * s) / d);"},
    {"id": "region-lossy-merge", "what": "region merges rectangles whose union wastes area", "file": "src/region.zig",
     "find": "    return waste(a, b) == 0 and", "replace": "    return waste(a, b) <= 4 and"},
    {"id": "region-exact-too-wide", "what": "a union that does not fit counts as exact", "file": "src/region.zig",
     "find": " and a.unionBounds(b).containsRect(a) and a.unionBounds(b).containsRect(b);", "replace": ";"},
    {"id": "region-clip-keeps", "what": "clip keeps rectangles instead of intersecting them", "file": "src/region.zig",
     "find": "            const c = r.intersect(to);", "replace": "            const c = r.unionBounds(r.intersect(to));"},
    {"id": "age-ignores-history", "what": "buffer age repaints only this frame's damage", "file": "src/damage.zig",
     "find": "            g.addRegion(&self.frames[(self.head + depth - 1 - k) % depth]);",
     "replace": "            _ = &self.frames[(self.head + depth - 1 - k) % depth];"},
    {"id": "age-history-depth", "what": "an age older than the history is treated as known", "file": "src/damage.zig",
     "find": "        if (age == 0 or age - 1 > self.count) return Region.fromRect(screen);",
     "replace": "        if (age == 0 or age - 1 > depth) return Region.fromRect(screen);"},
    {"id": "scanout-no-aging", "what": "present does not age the other buffer", "file": "src/scanout.zig",
     "find": "        if (self.ages[other] != 0) self.ages[other] +|= 1;", "replace": "        if (self.ages[other] == 255) self.ages[other] +|= 1;"},
    {"id": "scanout-resize-keeps-age", "what": "resize keeps the old ages", "file": "src/scanout.zig",
     "find": "        self.ages = .{ 0, 0 };", "replace": "        self.ages = self.ages;"},
    {"id": "box-double-near-far", "what": "a double arm's stroke stops at the far stroke instead of the near one",
     "file": "src/boxdraw.zig",
     "find": "    if (p == .double) return e(near, toward_end);", "replace": "    if (p == .double) return e(.{ far[0] + 0 * near[0], far[1] }, toward_end);"},
    {"id": "box-no-crossing", "what": "a single line does not cross a double one's gap", "file": "src/boxdraw.zig",
     "find": "        if (opposite) return pick.edge(own, toward_end);\n", "replace": "        _ = opposite;\n"},
    {"id": "box-weight-rounding", "what": "light weight truncates the eighth of the cell", "file": "src/boxdraw.zig",
     "find": "    const light = @max(@as(u32, @max(scale, 1)), (short + 4) / 8);",
     "replace": "    const light = @max(@as(u32, @max(scale, 1)), short / 8);"},
    {"id": "box-band-centre", "what": "horizontal bands round the other way", "file": "src/boxdraw.zig",
     "find": "        const y0 = (g.h - t) / 2;", "replace": "        const y0 = (g.h - t + 1) / 2;"},
    {"id": "box-eighth-rounding", "what": "block eighths truncate", "file": "src/boxdraw.zig",
     "find": "    return (len * e + 4) / 8;", "replace": "    return len * e / 8;"},
    {"id": "box-table-cross", "what": "the table gives the light cross a heavy up arm", "file": "src/boxdraw_table.zig",
     "find": "    .{ .up = .light, .right = .light, .down = .light, .left = .light, .kind = .lines }, // 253C",
     "replace": "    .{ .up = .heavy, .right = .light, .down = .light, .left = .light, .kind = .lines }, // 253C"},
    {"id": "surface-overflow", "what": "fromSlice multiplies rows in u32", "file": "src/surface.zig",
     "find": "        const rows = std.math.mul(u64, height - 1, stride) catch return error.InvalidSize;",
     "replace": "        const rows: u64 = (height - 1) * stride;"},
    {"id": "intersect-max", "what": "intersect takes the larger right edge", "file": "src/geom.zig",
     "find": "        return fromEdges(@max(a.x, b.x), @max(a.y, b.y), @min(a.right(), b.right()), @min(a.bottom(), b.bottom()));",
     "replace": "        return fromEdges(@max(a.x, b.x), @max(a.y, b.y), @max(a.right(), b.right()), @min(a.bottom(), b.bottom()));"},
    {"id": "hash-big-endian", "what": "golden hash reads pixels big-endian", "file": "src/testing/harness.zig",
     "find": "            std.mem.writeInt(u32, &b, p, .little);", "replace": "            std.mem.writeInt(u32, &b, p, .big);"},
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
    cache = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.environ.get("TMPDIR", "/tmp"), "zraster-mutate-cache")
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
