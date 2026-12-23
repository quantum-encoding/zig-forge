#!/usr/bin/env python3
"""Take VP8's probability and quantizer tables out of the text of RFC 6386.
usage: python3 -I tools/gen_webp_tables.py rfc6386.txt > src/image/webp_tables.zig"""
import re, sys

lines = open(sys.argv[1]).read().split("\n")
lines = [l for l in lines if not re.search(r"\[Page \d+\]$", l) and not re.match(r"RFC 6386 ", l) and "\f" not in l]
text = "\n".join(lines)


def table(head, count):
    """The numbers in the braces after the last `head` that has them."""
    for m in reversed(list(re.finditer(head, text))):
        i = text.index("=", m.end()) if "=" in text[m.end():m.end() + 160] else -1
        if i < 0:
            continue
        j = text.index("};", i)
        body = re.sub(r"/\*.*?\*/", "", text[i:j], flags=re.S)
        v = [int(x) for x in re.findall(r"\d+", body)]
        if len(v) == count:
            return v
    raise SystemExit(f"{head}: no table of {count}")


def nest(v, dims):
    if len(dims) == 1:
        return ".{ " + ", ".join(map(str, v)) + " }"
    n = len(v) // dims[0]
    return ".{\n" + ",\n".join(nest(v[i * n:(i + 1) * n], dims[1:]) for i in range(dims[0])) + ",\n}"


out = [
    ("coefficients", r"const Prob default_coeff_probs \[4\] \[8\] \[3\] \[num_dct_tokens - 1\]", (4, 8, 3, 11), "u8"),
    ("coefficient_updates", r"const Prob coeff_update_probs \[4\] \[8\] \[3\] \[num_dct_tokens-1\]", (4, 8, 3, 11), "u8"),
    ("small_modes", r"const Prob kf_bmode_prob \[num_intra_bmodes\] \[num_intra_bmodes\]\s+\[num_intra_bmodes-1\]", (10, 10, 9), "u8"),
    ("dc", r"static const int dc_qlookup\[QINDEX_RANGE\]", (128,), "u16"),
    ("ac", r"static const int ac_qlookup\[QINDEX_RANGE\]", (128,), "u16"),
]
print("//! VP8's tables, from the text of RFC 6386, by `tools/gen_webp_tables.py`.\n")
for name, head, dims, kind in out:
    n = 1
    for d in dims:
        n *= d
    print(f"pub const {name}: " + "".join(f"[{d}]" for d in dims) + f"{kind} = {nest(table(head, n), dims)};\n")
