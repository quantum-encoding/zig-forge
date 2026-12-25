#!/usr/bin/env python3
"""Mutation tests: break one rule at a time and see which checks notice.

usage: mutate.py ZIG WORKDIR [NAME_FILTER [ARGON_DIR]]        (from programs/zig_video)

Each mutant is built in a copy of the sources under WORKDIR (the tree itself is never touched) as
a Debug `zvideo`, and run over the same files with the same expectations as `zig build test`:
testdata/libaom (frame MD5s published by libaom), testdata/cross (dav1d's output) and
testdata/containers (ffprobe's packet lists), smallest file first, up to the first one that turns
red. With ARGON_DIR, a mutant those miss is tried on 40 streams of the Argon suite, which is too
large to commit and has its own licence. A mutant that does not compile is an error of this
list, not a caught mutant. Prints a table for MUTATIONS.md.
"""
import glob, os, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

M = [
    # name, file, old text (must occur once), new text
    ("bits-ns", "av1/bits.zig", "return @intCast((@as(u64, v) << 1) - m + extra);", "return @intCast((@as(u64, v) << 1) - m + extra + 1);"),
    ("obu-operating-point", "av1/obu.zig", "return temporal == 1 and spatial == 1;", "return temporal == 1 or spatial == 1;"),
    ("header-superres-denominator", "av1/header.zig", "r.int(u3, 3)) + 9;", "r.int(u3, 3)) + 8;"),
    ("header-skip-mode-second", "av1/header.zig", "if (seq.relativeDist(hint, forward_hint) < 0 and", "if (seq.relativeDist(hint, forward_hint) <= 0 and"),
    ("header-global-motion-ref", "av1/header.zig", "p.prev_gm = prev.gm_params;", "_ = prev.gm_params;"),
    ("header-lf-deltas-load", "av1/header.zig", "h.lf.deltas = prev.lf_deltas;", "_ = prev.lf_deltas;"),
    ("header-lr-unit-size", "av1/header.zig", "lr.size_log2[0] = 6 + shift;", "lr.size_log2[0] = 7 + (shift >> 1);"),
    ("symbol-rate", "av1/symbol.zig", "@intFromBool(count > 31)", "@intFromBool(count > 30)"),
    ("symbol-min-prob", "av1/symbol.zig", "4 * (n - 1 - s)", "3 * (n - 1 - s)"),
    ("cdf-counter-reset", "av1/cdf.zig", "ptr[a.len - 1] = 0;", "ptr[a.len - 1] |= 0;"),
    ("cdf-frame-end-tile", "av1/decoder.zig", "index == h.tile_info.context_update_tile_id", "index == 0"),
    ("intra-edge-filter", "av1/intra.zig", "if (d >= 40) 1 else 0;\n        if (blk <= 24)", "if (d >= 48) 1 else 0;\n        if (blk <= 24)"),
    ("intra-edge-upsample", "av1/intra.zig", "if (d == 0 or d >= 40) return false;", "if (d == 0 or d >= 36) return false;"),
    ("intra-corner-filter", "av1/intra.zig", "and blk >= 24)", "and blk >= 32)"),
    ("intra-smooth-neighbour", "av1/tile.zig", "if (f.ss_y == 1 and b.mi_row & 1 == 1) r -= 1;", "if (f.ss_y == 1 and b.mi_row & 1 == 0) r -|= 0;"),
    ("intra-cfl-round", "av1/intra.zig", "(s + 32) >> 6;\n            d.*", "(s + 31) >> 6;\n            d.*"),
    ("intra-recursive-round", "av1/intra.zig", "else (s + 8) >> 4;", "else (s + 7) >> 4;"),
    ("above-right", "av1/tile.zig", "x == 0 or x - 1 < w;", "x == 0 or x - 1 <= w;"),
    ("palette-cache", "av1/tile.zig", "if (b.mi_row % 16 != 0 and b.avail_u)", "if (b.avail_u)"),
    ("palette-context", "av1/tile.zig", "scores[map[at - 65]] += 1;", "scores[map[at - 65]] += 2;"),
    ("transform-rect-scale", "av1/transform.zig", "if (diff == 1) for", "if (diff == 2) for"),
    ("transform-row-shift", "av1/transform.zig", "const rnd = splat((@as(i32, 1) << shift) >> 1);", "const rnd = splat(0 * (@as(i32, 1) << shift));"),
    ("transform-flip", "av1/transform.zig", ".{ .row = I, .col = A, .flip_ud = true, .flip_lr = false }, // V_FLIPADST", ".{ .row = I, .col = A, .flip_ud = false, .flip_lr = false }, // V_FLIPADST"),
    ("transform-wht", "av1/transform.zig", "if (p.lossless) wht(&T, 2)", "if (p.lossless) wht(&T, 1)"),
    ("dequant-qm", "av1/tile.zig", "tx_type < transform.idtx and qm_level", "tx_type <= transform.idtx and qm_level"),
    ("dequant-shift", "av1/tile.zig", "3, 9, 10, 17, 18 => 1,", "3, 9, 10 => 1,"),
    ("dequant-clamp", "av1/tile.zig", "const dq_max = (@as(i32, 1) << (7", "const dq_max = (@as(i32, 1) << (6"),
    ("coef-golomb", "av1/tile.zig", "level = (x + 14) & 0xfffff;", "level = (x + 13) & 0xfffff;"),
    ("coef-dc-category", "av1/tile.zig", "if (pos == 0) dc_category = if (negative) 1 else 2;", "if (pos == 0 and level < 15) dc_category = if (negative) 1 else 2;"),
    ("coef-cumulative-level", "av1/tile.zig", "@memset(above, @intCast(@min(63, cul_level)));", "@memset(above, @intCast(@min(3, cul_level)));"),
    ("segment-id-context", "av1/tile.zig", "or prev_u == prev_l) 1 else 0;", ") 1 else 0;"),
    ("delta-q-clamp", "av1/tile.zig", "std.math.clamp(q, 1, 255)", "std.math.clamp(q, 0, 255)"),
    ("delta-lf", "av1/tile.zig", "self.delta_lf[i] = @intCast(std.math.clamp(v, -63, 63));", "self.delta_lf[i] = @intCast(std.math.clamp(v, 0, 63));"),
    ("mv-stack-weight", "av1/mvpred.zig", "if (b.bw4 >= 16) len = @max(4, len);", ""),
    ("mv-stack-near-category", "av1/mvpred.zig", "for (s.weight[0..num_nearest]) |*w| w.* += ref_cat_level;", "for (s.weight[0..num_nearest]) |*w| w.* += 0;"),
    ("mv-extra-sign-bias", "av1/frame.zig", "return .{ .row = -%a.row", "return .{ .row = a.row"),
    ("mv-clamp", "av1/mvpred.zig", "const border = 128 +", "const border = 64 +"),
    ("mv-temporal", "av1/mvpred.zig", "if (d.f.hdr.use_ref_frame_mvs) temporalScan(d);", ""),
    ("motion-field-stamp", "av1/mvpred.zig", "var stamp: i32 = 1;", "var stamp: i32 = 0;"),
    ("motion-field-offset", "av1/mvpred.zig", "projectPos(x8, proj.col, dst_sign, w8, 8)", "projectPos(x8, proj.col, dst_sign, w8, 0)"),
    ("saved-mv-limit", "av1/mvpred.zig", "if (r <= header.intra_frame or !behind[@intCast(r)]) continue;", "if (r <= header.intra_frame) continue;"),
    ("warp-sample-threshold", "av1/mvpred.zig", "std.math.clamp(@max(b.bw4, b.bh4) * 4, 16, 112)", "std.math.clamp(@max(b.bw4, b.bh4) * 4, 32, 112)"),
    ("warp-shear", "av1/inter.zig", "const valid = 4 * @abs(alpha) + 7 * @abs(beta) < 1 << 16", "const valid = 4 * @abs(alpha) + 7 * @abs(beta) < 1 << 12"),
    ("warp-local-fit", "av1/inter.zig", "a[0][1] += ls(sx, sy) + 4;", "a[0][1] += ls(sx, sy) + 8;"),
    ("scaled-reference", "av1/inter.zig", ".x = round2Signed(orig_x * s.x - (8 << 14), 8) + 32,", ".x = round2Signed(orig_x * s.x - (8 << 14), 8),"),
    ("obmc-limit", "av1/inter.zig", "const limit = @min(4, t.mi_width_log2[b.size]);", "const limit = @min(1, t.mi_width_log2[b.size]);"),
    ("wedge-sign", "av1/inter.zig", "e.flip != (b.wedge_sign == 1)", "e.flip"),
    ("difference-weight", "av1/inter.zig", "38 + diff / 16", "37 + diff / 16"),
    ("interintra-smooth", "av1/inter.zig", "3 => t.ii_weights_1d[@min(i, j) * scale],", "3 => 32,"),
    ("distance-weights", "av1/inter.zig", "if (if (order == 1) c0 > c1 else c0 < c1) break;", "if (if (order == 1) c0 < c1 else c0 > c1) break;"),
    ("small-block-filter", "av1/inter.zig", "if (len > 4) return filter;", "if (len > 2) return filter;"),
    ("deblock-chroma-size", "av1/deblock.zig", "if (plane > 0) .chroma else", ""),
    ("deblock-flat2", "av1/deblock.zig", "if (flat2) return wide(data, pos, step, 6, 1, 4);", "if (flat2) return wide(data, pos, step, 3, 0, 3);"),
    ("deblock-previous-level", "av1/deblock.zig", "if (lvl == 0) lvl = filterLevel(f, prev, plane, pass);", "if (lvl == 0) lvl = 0 & filterLevel(f, prev, plane, pass);"),
    ("cdef-variance", "av1/cdef.zig", "pri = (y_pri * (4 + strength) + 8) >> 4;", "pri = y_pri + 0 * strength;"),
    ("cdef-edge", "av1/cdef.zig", "const right: usize = if (x0 + w >= full_w) 0 else pad;", "const right: usize = if (x0 + w >= full_w + 8) 0 else pad;"),
    ("cdef-uv-damping", "av1/cdef.zig", "uv_pri, uv_sec, damping - 1, uv_dir", "uv_pri, uv_sec, damping, uv_dir"),
    ("superres-edge", "av1/restore.zig", "@intCast(decoded_w - 1);", "down - 1;"),
    ("restore-stripe-rows", "av1/restore.zig", "sy = @max(start - 2, sy);", "sy = @max(start - 3, sy);"),
    ("restore-deblocked-rows", "av1/restore.zig", "sy = @min(end + 1, sy);\n            from = deblocked;", "sy = @min(end + 1, sy);"),
    ("restore-wiener-clip", "av1/restore.zig", "std.math.clamp(s >> 3, -offset, limit - offset);", "std.math.clamp(s >> 3, -offset, @divTrunc(limit, 4));"),
    ("restore-box-weight", "av1/restore.zig", "if (y & 1 == 1) {\n                    bits = 4;", "if (y & 1 == 1) {\n                    bits = 5;"),
    ("grain-overlap", "av1/grain.zig", "if (sx == 1) .{ 23, 22 }", "if (sx == 1) .{ 22, 23 }"),
    ("grain-random", "av1/grain.zig", "(num * 173 + 105) & 255", "(num * 173 + 106) & 255"),
    ("grain-chroma-luma", "av1/grain.zig", "luma[@min(lx + 1, luma.len - 1)] + 1) >> 1", "luma[@min(lx + 1, luma.len - 1)]) >> 1"),
    ("grain-absent-plane", "av1/grain.zig", "@memcpy(out, in);\n        return;", "@memset(out, in[0]);\n        return;"),
    ("output-highest-layer", "av1/decoder.zig", "if (!self.options.all_layers and items.len", "if (self.options.all_layers and items.len"),
    ("segment-map-kept", "av1/decoder.zig", "if (h.seg.enabled and !h.seg.update_map) {", "if (false) {"),
    ("webm-cluster-time", "container/webm.zig", "std.math.add(i64, base, relative)", "std.math.add(i64, base, 0 * @as(i64, relative))"),
    ("mp4-sample-to-chunk", "container/mp4.zig", "self.stsc.get(self.stsc_index + 1, 0) <= self.chunk + 1", "self.stsc.get(self.stsc_index + 1, 0) <= self.chunk"),
    ("mp4-run-offset", "container/mp4.zig", "self.base_offset = self.moof_offset;", "self.base_offset = 0;"),
]


def checks():
    out = []
    for f in sorted(glob.glob("testdata/libaom/*.ivf") + glob.glob("testdata/libaom/*.mkv")):
        out.append(("libaom", f, [l.split()[0] for l in open(f + ".md5")]))
    for f in sorted(glob.glob("testdata/cross/*.ivf") + glob.glob("testdata/cross/*.obu")):
        out.append(("cross", f, open(f + ".md5").read().strip()))
    for f in sorted(glob.glob("testdata/containers/*.packets")):
        out.append(("containers", f[:-8], [l.strip() for l in open(f)]))
        # They all hold this stream; a wrong offset shows only in the payload.
        out.append(("payload", f[:-8], open("testdata/cross/screen-128.ivf.md5").read().strip()))
    return sorted(out, key=lambda c: (c[0] not in ("containers", "payload"), os.path.getsize(c[1])))


# dav1d 1.5.5 --oppoint 2 --alllayers 0; the test suite has all eight combinations.
OPERATING_POINT = ("oppoint", "testdata/libaom/av1-1-b8-22-svc-L2T2-2.ivf", "8443d3cacdcee6b7ee3d699013845525")


def argon_checks(root):
    """The 38 smallest streams of profile0_core, one that predicts across an inner tile edge, and
    one that wraps a DC coefficient to zero."""
    files = sorted(glob.glob(os.path.join(root, "profile0_core/streams/*.obu")), key=os.path.getsize)[:38]
    files += [os.path.join(root, "profile0_core/streams", n) for n in ("test10051.obu", "test10289_9893.obu")]
    return [("argon", f, open(f.replace("/streams/", "/md5_ref/")[:-4] + ".md5").read().split()[0]) for f in files]


def passes(exe, check):
    kind, path, want = check
    cmd = [exe, "packets" if kind == "containers" else "md5", path] + ([] if kind == "containers" else ["--threads", "1"]) + (["--oppoint", "2"] if kind == "oppoint" else ["--all-layers"] if kind == "argon" else [])
    try:
        lines = subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout.splitlines()
    except subprocess.TimeoutExpired:
        return False
    if kind == "libaom":
        return [l.split()[0] for l in lines if not l.endswith("total")] == want
    if kind in ("cross", "payload", "oppoint", "argon"):
        return bool(lines) and lines[-1].split()[0] == want
    return [f"{l.split()[0]},{l.split()[2]}" for l in lines] == want


def main():
    zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
    pat = sys.argv[3] if len(sys.argv) > 3 else ""
    todo = [("none", None, "", "")] + [m for m in M if re.search(pat, m[0])]
    all_checks = checks() + [OPERATING_POINT]
    argon = argon_checks(sys.argv[4]) if len(sys.argv) > 4 else []
    survived = broken = 0
    print("| mutation | file | result | first red check |\n|---|---|---|---|", flush=True)
    for name, file, old, new in todo:
        tree = os.path.join(work, "tree")
        shutil.rmtree(tree, ignore_errors=True)
        shutil.copytree("src", os.path.join(tree, "src"))
        for f in ("build.zig", "build.zig.zon"):
            shutil.copy(f, tree)
        if file:
            p = os.path.join(tree, "src", file)
            s = open(p).read()
            if s.count(old) != 1:
                sys.exit(f"{name}: the old text occurs {s.count(old)} times in {file}")
            open(p, "w").write(s.replace(old, new))
        b = subprocess.run([zig, "build", "-j2", "--cache-dir", os.path.join(work, "cache"), "--prefix", os.path.join(work, "out")],
                           cwd=tree, capture_output=True, text=True)
        if b.returncode:
            print(f"| `{name}` | `src/{file}` | does not compile | |", flush=True)
            broken += 1
            continue
        exe = os.path.join(work, "out", "bin", "zvideo")
        red = []
        with ThreadPoolExecutor(2) as ex:
            for i in range(0, len(all_checks), 4):
                part = all_checks[i:i + 4]
                red = [c for c, ok in zip(part, ex.map(lambda c: passes(exe, c), part)) if not ok]
                if red:
                    break
            if file and not red:
                red = [c for c, ok in zip(argon, ex.map(lambda c: passes(exe, c), argon)) if not ok]
        if name == "none":
            if red:
                sys.exit(f"the unmutated tree fails: {red[0][1]}")
            print(f"| none | | green | all {len(all_checks)} pass |", flush=True)
            continue
        survived += not red
        print(f"| `{name}` | `src/{file}` | {'red' if red else '**SURVIVED**'} | {('Argon ' if red[0][0] == 'argon' else '') + os.path.basename(red[0][1]) if red else ''} |", flush=True)
    print(f"\n{len(todo) - 1} mutations, {survived} survived, {broken} did not compile")
    sys.exit(survived + broken > 0)


if __name__ == "__main__":
    main()
