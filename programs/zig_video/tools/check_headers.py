#!/usr/bin/env python3
"""Compare `zvideo headers` with ffmpeg's trace_headers bitstream filter, field by field.

usage: check_headers.py ZVIDEO FILE...      (needs ffmpeg on PATH)
"""
import json, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

LINE = re.compile(r"\] \d+\s+(\S+)\s+[01]* = (-?\d+)$")


def expected(path):
    """One dict of raw syntax elements per frame header."""
    err = subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "trace", "-i", path, "-c", "copy",
         "-bsf:v", "trace_headers", "-f", "null", "-"], capture_output=True, text=True).stderr
    # The same filter code also runs while ffmpeg probes; keep only the filter's own lines.
    frames, cur = [], None
    for line in err.splitlines():
        if "trace_headers" not in line:
            continue
        if line.endswith("] Frame Header") or "Redundant Frame Header" in line:
            cur = {}
            frames.append(cur)
        elif line.endswith("] Sequence Header") or line.endswith("] Tile Group") or line.endswith("] Metadata"):
            cur = None
        m = LINE.search(line)
        if m and cur is not None and m.group(1) not in cur:
            cur[m.group(1)] = int(m.group(2))
    return [f for f in frames if f]


def actual(zvideo, path):
    out = subprocess.run([zvideo, "headers", path], capture_output=True, text=True)
    if out.returncode:
        raise SystemExit(f"{path}: {out.stderr.strip().splitlines()[:1]}")
    return [json.loads(l[6:]) for l in out.stdout.splitlines() if l.startswith("frame ")]


TYPES = {"key": 0, "inter": 1, "intra_only": 2, "switch": 3}
TX = {"largest": 0, "select": 1}


def view(h):
    """Our header, renamed to raw syntax elements."""
    if h["show_existing_frame"]:
        return {"show_existing_frame": 1, "frame_to_show_map_idx": h["frame_to_show_map_idx"]}
    q, lf, c, g, seg = h["quant"], h["lf"], h["cdef"], h["film_grain"], h["seg"]
    v = {
        "show_existing_frame": 0, "frame_type": TYPES[h["frame_type"]], "show_frame": h["show_frame"],
        "showable_frame": h["showable_frame"], "error_resilient_mode": h["error_resilient_mode"],
        "disable_cdf_update": h["disable_cdf_update"], "allow_screen_content_tools": h["allow_screen_content_tools"],
        "order_hint": h["order_hint"], "primary_ref_frame": h["primary_ref_frame"],
        "refresh_frame_flags": h["refresh_frame_flags"], "allow_intrabc": h["allow_intrabc"],
        "allow_high_precision_mv": h["allow_high_precision_mv"],
        "is_motion_mode_switchable": h["is_motion_mode_switchable"], "use_ref_frame_mvs": h["use_ref_frame_mvs"],
        "disable_frame_end_update_cdf": h["disable_frame_end_update_cdf"],
        "context_update_tile_id": h["tile_info"]["context_update_tile_id"],
        "base_q_idx": q["base_q_idx"], "using_qmatrix": q["using_qmatrix"], "qm_y": q["qm"][0], "qm_u": q["qm"][1],
        "segmentation_enabled": seg["enabled"], "segmentation_update_map": seg["update_map"],
        "delta_q_present": h["delta_q_present"], "delta_q_res": h["delta_q_res"],
        "delta_lf_present": h["delta_lf_present"], "delta_lf_multi": h["delta_lf_multi"],
        "loop_filter_sharpness": lf["sharpness"], "loop_filter_delta_enabled": lf["delta_enabled"],
        "cdef_damping_minus_3": c["damping"] - 3, "cdef_bits": c["bits"],
        "tx_mode_select": TX.get(h["tx_mode"]), "reference_select": h["reference_select"],
        "skip_mode_present": h["skip_mode_present"], "allow_warped_motion": h["allow_warped_motion"],
        "reduced_tx_set": h["reduced_tx_set"], "apply_grain": g["apply_grain"], "grain_seed": g["grain_seed"],
        "frame_width_minus_1": h["size"]["upscaled_width"] - 1, "frame_height_minus_1": h["size"]["frame_height"] - 1,
        "render_width_minus_1": h["size"]["render_width"] - 1, "render_height_minus_1": h["size"]["render_height"] - 1,
        "coded_denom": h["size"]["superres_denom"] - 9,
    }
    if g["update_grain"]:
        for k in ("num_y_points", "num_cb_points", "num_cr_points", "grain_scaling_minus_8", "ar_coeff_lag",
                  "ar_coeff_shift_minus_6", "grain_scale_shift", "cb_mult", "cb_luma_mult", "cb_offset", "cr_mult",
                  "cr_luma_mult", "cr_offset", "overlap_flag", "clip_to_restricted_range"):
            v[k] = g[k]
        for i in range(24):
            v[f"ar_coeffs_y_plus_128[{i}]"] = g["ar_coeffs_y"][i] + 128
    for i in range(4):
        v[f"loop_filter_level[{i}]"] = lf["level"][i]
    for i in range(8):
        v[f"cdef_y_pri_strength[{i}]"] = c["y_pri"][i]
        v[f"cdef_uv_sec_strength[{i}]"] = min(c["uv_sec"][i], 3)
        for j in range(8):
            v[f"feature_value[{i}][{j}]"] = seg["params"]["feature_data"][i][j]
    for i in range(7):
        v[f"ref_frame_idx[{i}]"] = h["ref_frame_idx"][i]
    gm = h["gm_params"]
    for i in range(1, 8):
        v[f"is_global[{i}]"] = gm[i]["type"] != "identity"
        v[f"is_rot_zoom[{i}]"] = gm[i]["type"] == "rotzoom"
    return v


def check(args):
    zvideo, path = args
    exp, act = expected(path), [view(h) for h in actual(zvideo, path)]
    bad, fields = [], 0
    if len(exp) != len(act):
        bad.append(f"{len(act)} frame headers, ffmpeg says {len(exp)}")
    for n, (e, a) in enumerate(zip(exp, act)):
        for k, want in e.items():
            if k in a:
                fields += 1
                if a[k] is None or int(a[k]) != want:
                    bad.append(f"frame {n} {k}: got {a[k]}, ffmpeg says {want}")
    return path, len(exp), fields, bad


if __name__ == "__main__":
    with ThreadPoolExecutor(8) as ex:
        res = list(ex.map(check, [(sys.argv[1], p) for p in sys.argv[2:]]))
    for path, _, _, bad in res:
        for b in bad[:5]:
            print(path.rsplit("/", 1)[-1], b)
    print(f"{sum(not r[3] for r in res)}/{len(res)} files agree, {sum(r[1] for r in res)} frame headers, "
          f"{sum(r[2] for r in res)} fields compared")
    sys.exit(any(r[3] for r in res))
