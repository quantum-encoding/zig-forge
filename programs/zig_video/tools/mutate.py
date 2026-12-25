#!/usr/bin/env python3
"""Mutation tests: break one rule at a time and see which checks notice.

usage: mutate.py ZIG WORKDIR [NAME_FILTER [ARGON_DIR]]        (from programs/zig_video)

Each mutant is built in a copy of the sources under WORKDIR (the tree itself is never touched) as
a Debug `zvideo`, and run over the same files with the same expectations as `zig build test`:
testdata/libaom (frame MD5s published by libaom), testdata/cross (dav1d's output) and
testdata/containers (ffprobe's packet lists), smallest file first, up to the first one that turns
red. With ARGON_DIR, a mutant those miss is tried on 40 streams of the Argon suite, which is too
large to commit and has its own licence. A mutant that does not compile is an error of this
list, not a caught mutant. WORKERS (environment) sets how many are tried at a time. Prints a table for MUTATIONS.md.
"""
import glob, os, re, shutil, subprocess, sys, threading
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
    # By the audit: what is refused, and what is kept between frames. These run `zig build test-state` first.
    ("audit-alignment-bits", "av1/bits.zig", "while (self.pos & 7 != 0) if (try self.bit() != 0) return error.InvalidBitstream;", "while (self.pos & 7 != 0) _ = try self.bit();"),
    ("audit-trailing-one", "av1/bits.zig", "if (try self.bit() != 1) return error.InvalidBitstream;", "_ = try self.bit();"),
    ("audit-trailing-zeros", "av1/bits.zig", "if (!std.mem.allEqual(u8, self.data[self.pos >> 3 ..], 0)) return error.InvalidBitstream;", ""),
    ("audit-trailing-sequence", "av1/header.zig", "        try r.trailingBits();\n", ""),
    ("audit-trailing-frame", "av1/decoder.zig", "        if (alone) try r.trailingBits();\n", ""),
    ("audit-profile", "av1/header.zig", "if (s.seq_profile > 2) return error.InvalidBitstream;", ""),
    ("audit-reduced-still", "av1/header.zig", "if (s.reduced_still_picture_header and !s.still_picture) return error.InvalidBitstream;", ""),
    ("audit-frame-id-length", "av1/header.zig", "if (s.frame_id_length > 16) return error.InvalidBitstream;", ""),
    ("audit-existing-id", "av1/header.zig", "if (id != ref.frame_id)", "if (id > 1 << 16)"),
    ("audit-existing-showable", "av1/header.zig", "if (!ref.valid or !ref.showable_frame)", "if (!ref.valid)"),
    ("audit-frame-size-max", "av1/header.zig", "if (s.frame_width > p.seq.max_frame_width or s.frame_height > p.seq.max_frame_height)", "if (s.frame_width > 1 << 17)"),
    ("audit-ref-id", "av1/header.zig", "if (expected != ref.frame_id)", "if (expected > 1 << 16)"),
    ("audit-ref-valid", "av1/header.zig", "            if (!ref.valid) return error.InvalidBitstream;", ""),
    ("audit-ref-ratio-down", "av1/header.zig", "if (2 * s.frame_width < rs.upscaled_width or 2 * s.frame_height < rs.frame_height or", "if (4 * s.frame_width < rs.upscaled_width or 4 * s.frame_height < rs.frame_height or"),
    ("audit-ref-ratio-up", "av1/header.zig", "s.frame_width > 16 * rs.upscaled_width or s.frame_height > 16 * rs.frame_height", "s.frame_width > 16 * rs.upscaled_width or s.frame_height > 17 * rs.frame_height"),
    ("audit-short-signaling", "av1/header.zig", "if (shifted[last] >= cur or shifted[gold] >= cur) return error.InvalidBitstream;", ""),
    ("audit-context-tile", "av1/header.zig", "if (t.context_update_tile_id >= t.cols * t.rows) return error.InvalidBitstream;", ""),
    ("audit-grain-order", "av1/header.zig", "if (i > 0 and pt.value <= points[i - 1].value)", "if (i > 0 and pt.value < points[i - 1].value)"),
    ("audit-grain-ref", "av1/header.zig", "if (std.mem.indexOfScalar(u3, &h.ref_frame_idx, idx) == null) return error.InvalidBitstream;", ""),
    ("audit-grain-pair", "av1/header.zig", "if (is_420 and (g.num_cb_points == 0) != (g.num_cr_points == 0)) return error.InvalidBitstream;", ""),
    ("audit-overrun", "av1/tile.zig", "                if (self.sd.overrun()) return error.InvalidBitstream;\n", ""),
    ("audit-overrun-late", "av1/tile.zig", "                if (self.sd.overrun()) return error.InvalidBitstream;\n            }\n        }\n", "            }\n        }\n        if (self.sd.overrun()) return error.InvalidBitstream;\n"),
    ("audit-overrun-slack", "av1/symbol.zig", "self.data.len) * 8 + 14", "self.data.len) * 8 + 64"),
    ("audit-segment-id", "av1/tile.zig", "if (v < 0 or v > last) return error.InvalidBitstream;\n        b.segment_id = @intCast(v);", "b.segment_id = @intCast(std.math.clamp(v, 0, last));"),
    ("audit-intrabc", "av1/tile.zig", "if (b.use_intrabc and !self.intrabcValid()) return error.InvalidBitstream;", ""),
    ("audit-golomb", "av1/tile.zig", "if (length > 20) return error.InvalidBitstream;", "if (length > 19) return error.InvalidBitstream;"),
    ("audit-tile-order", "av1/decoder.zig", "if (first != p.tiles.items.len or last < first or last >= count)", "if (last < first or last >= count)"),
    ("audit-open-frame", "av1/decoder.zig", "        if (self.pending != null) return error.InvalidBitstream;\n        self.seen_frame_header = false;\n    }", "        self.seen_frame_header = false;\n    }"),
    ("audit-frame-after-header", "av1/decoder.zig", "if (self.seen_frame_header) return error.InvalidBitstream;", ""),
    ("audit-existing-in-frame", "av1/decoder.zig", "if (!alone) return error.InvalidBitstream;", ""),
    ("audit-new-sequence", "av1/decoder.zig", "if (!old.sameSequence(&s)) self.forgetRefs(0xff);", "_ = old;"),
    ("audit-same-sequence", "av1/decoder.zig", "if (!old.sameSequence(&s)) self.forgetRefs(0xff);", "_ = old;\n            self.forgetRefs(0xff);"),
    ("audit-failed-slots", "av1/decoder.zig", "if (self.pending) |p| self.forgetRefs(p.hdr.refresh_frame_flags);", ""),
    ("audit-forget-all", "av1/decoder.zig", "if (self.pending) |p| self.forgetRefs(p.hdr.refresh_frame_flags);", "if (self.pending != null) self.forgetRefs(0xff);"),
    ("audit-layers-unscalable", "av1/decoder.zig", "self.max_spatial_id = if (layers == 0) 0 else", "self.max_spatial_id = if (layers == 0) 3 else"),
    ("audit-unit-delimiter", "av1/decoder.zig", "                self.seen_frame_header = false;\n                self.unit_start = self.queue.items.len;", "                self.seen_frame_header = false;"),
    ("audit-queue-front", "av1/decoder.zig", "self.queue.replaceRangeAssumeCapacity(0, self.queue_head, &.{});\n        self.queue_head = 0;", ""),
    ("audit-size-limit", "av1/decoder.zig", "if (@as(u64, size.upscaled_width) * size.frame_height >", "if (@as(u64, size.upscaled_width) * size.frame_height / 1000 >"),
    ("audit-lost-size-limit", "av1/decoder.zig", "if (@as(u64, s.upscaled_width) * s.frame_height >", "if (@as(u64, s.upscaled_width) * s.frame_height / 1000 >"),
    ("audit-whole-row", "av1/inter.zig", "@intCast(v << 4)", "@intCast(v << 3)"),
    ("audit-whole-column", "av1/inter.zig", "src[3 * max_block ..][0..w]) |*o, v|", "src[4 * max_block ..][0..w]) |*o, v|"),
    ("audit-whole-round", "av1/inter.zig", "const rnd = (@as(i32, 1) << shift) >> 1;\n            for (pred", "const rnd = (@as(i32, 1) << shift) >> 2;\n            for (pred"),
    ("audit-warp-round", "av1/inter.zig", "column[i] = @intCast((dot8(src[j..][0..8], taps) + 4) >> 3);", "column[i] = @intCast(dot8(src[j..][0..8], taps) >> 3);"),
    ("audit-blend-round", "av1/inter.zig", "v = (v + @as(V, @splat(rnd))) >> @splat(shift);", "v = (v + @as(V, @splat(rnd >> 1))) >> @splat(shift);"),
    ("audit-blend-weights", "av1/inter.zig", "blendRow(default_lanes, dst[i * p.stride ..][0..w], s.preds[0][at..][0..w], s.preds[1][at..][0..w], wt,", "blendRow(default_lanes, dst[i * p.stride ..][0..w], s.preds[1][at..][0..w], s.preds[0][at..][0..w], wt,"),
    ("audit-superres-same", "av1/header.zig", "return self.frame_width != self.upscaled_width;", "return self.superres_denom != 8;"),
    ("audit-superres-narrow", "av1/header.zig", ", @min(16, s.upscaled_width));", ", 1);"),
    ("audit-queue-limit", "av1/decoder.zig", "if (h.show_frame) try self.checkQueue(pictureCost(size));", ""),
    ("audit-queue-padding", "av1/decoder.zig", "frame.paddedSamples(size.upscaled_width, size.frame_height))", "@as(u64, size.upscaled_width) * size.frame_height)"),
    ("audit-queue-once", "av1/decoder.zig", "self.queued_samples += entry_cost + if (pic.waiting == 0)", "self.queued_samples += entry_cost + if (pic.waiting < 1000)"),
    ("audit-queue-taken", "av1/decoder.zig", "        self.countOut(q.pic);\n        self.shown = q;", "        self.shown = q;"),
    ("audit-refused-slots", "av1/decoder.zig", "        errdefer self.forgetRefs(h.refresh_frame_flags);\n", ""),
    ("audit-key-shown-twice", "av1/decoder.zig", "metas[slot].showable_frame = false;", ""),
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
    jobs, lock = list(enumerate(todo)), threading.Lock()

    def attempt(where, name, file, old, new):
        tree = os.path.join(where, "tree")
        shutil.rmtree(tree, ignore_errors=True)
        shutil.copytree("src", os.path.join(tree, "src"))
        os.symlink(os.path.abspath("testdata"), os.path.join(tree, "testdata"))
        for f in ("build.zig", "build.zig.zon"):
            shutil.copy(f, tree)
        if file:
            p = os.path.join(tree, "src", file)
            s = open(p).read()
            if s.count(old) != 1:
                return "invalid", f"the old text occurs {s.count(old)} times"
            open(p, "w").write(s.replace(old, new))
        base = [zig, "build", "-j2", "--cache-dir", os.path.join(where, "cache"), "--prefix", os.path.join(where, "out")]
        b = subprocess.run(base, cwd=tree, capture_output=True, text=True)
        if b.returncode:
            return "invalid", "does not compile"
        if name == "none" or name.startswith("audit-"):
            try:
                r = subprocess.run(base + ["test-state"], cwd=tree, capture_output=True, text=True, timeout=240)
            except subprocess.TimeoutExpired:
                return "red", "test-state: timeout"
            if r.returncode:
                t = re.search(r"error: .(?:\w+\.)*test\.(.+?). (?:failed|terminated|leaked)", r.stderr)
                return ("red", "test-state: " + t[1]) if t else ("invalid", "test-state does not compile")
        exe = os.path.join(where, "out", "bin", "zvideo")
        with ThreadPoolExecutor(2) as ex:
            for i in range(0, len(all_checks), 4):
                part = all_checks[i:i + 4]
                red = [c for c, ok in zip(part, ex.map(lambda c: passes(exe, c), part)) if not ok]
                if red:
                    return "red", os.path.basename(red[0][1])
            if file:
                red = [c for c, ok in zip(argon, ex.map(lambda c: passes(exe, c), argon)) if not ok]
                if red:
                    return "red", "Argon " + os.path.basename(red[0][1])
        return "green", f"all {len(all_checks)} pass"

    def worker(n):
        nonlocal survived, broken
        while True:
            with lock:
                if not jobs:
                    return
                _, m = jobs.pop(0)
            result, why = attempt(os.path.join(work, str(n)), *m)
            with lock:
                if m[0] == "none":
                    if result != "green":
                        jobs.clear()
                        print(f"the unmutated tree fails: {why}", flush=True)
                        broken += 1
                    continue
                survived += result == "green"
                broken += result == "invalid"
                shown = {"green": "**SURVIVED**", "invalid": "**invalid**"}.get(result, result)
                print(f"| `{m[0]}` | `src/{m[1]}` | {shown} | {why if result != 'green' else ''} |", flush=True)

    threads = [threading.Thread(target=worker, args=(n,)) for n in range(int(os.environ.get("WORKERS", "1")))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    print(f"\n{len(todo) - 1} mutations, {survived} survived, {broken} did not compile")
    sys.exit(survived + broken > 0)


if __name__ == "__main__":
    main()
