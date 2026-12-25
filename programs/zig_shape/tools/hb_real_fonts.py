#!/usr/bin/env python3
"""Shape generated text with libharfbuzz and real fonts, as vectors for the conformance runner.

    python3 -I tools/hb_real_fonts.py <seed> <lines per font and size> <font.ttf=Scrp>... > vectors.txt
    zig build hb-conformance -- vectors.txt /

For each font, strings of its script's characters: plausible words (letters with the marks,
viramas and joiners the script uses), plain noise, and the sentences of phrases.txt. What is expected is whatever libharfbuzz
15.2.0 makes of them with its OpenType shaper and font functions, flags included.
"""
import ctypes
import os
import random
import sys
import unicodedata

hb = ctypes.CDLL("libharfbuzz.so.0")
P, U, I = ctypes.c_void_p, ctypes.c_uint, ctypes.c_int
for name, res, args in (
    ("hb_version_string", ctypes.c_char_p, []), ("hb_blob_create_from_file", P, [ctypes.c_char_p]),
    ("hb_face_create", P, [P, U]), ("hb_font_create", P, [P]), ("hb_buffer_create", P, []),
    ("hb_buffer_add_codepoints", None, [P, P, I, U, I]), ("hb_buffer_clear_contents", None, [P]),
    ("hb_buffer_set_direction", None, [P, I]), ("hb_buffer_set_script", None, [P, U]),
    ("hb_buffer_set_language", None, [P, P]), ("hb_buffer_set_flags", None, [P, U]), ("hb_buffer_set_cluster_level", None, [P, U]),
    ("hb_shape_full", I, [P, P, P, U, P]), ("hb_buffer_serialize_glyphs", U, [P, U, U, P, U, P, P, I, U]),
    ("hb_buffer_get_length", U, [P]), ("hb_font_set_scale", None, [P, I, I]), ("hb_ot_font_set_funcs", None, [P]),
    ("hb_unicode_funcs_get_default", P, []), ("hb_unicode_script", U, [P, U]),
    ("hb_script_get_horizontal_direction", I, [U]), ("hb_set_create", P, []), ("hb_face_collect_unicodes", None, [P, P]),
    ("hb_set_next", I, [P, ctypes.POINTER(U)]),
):
    f = getattr(hb, name)
    f.restype, f.argtypes = res, args

SHAPERS = (ctypes.c_char_p * 2)(b"ot", None)
TEXT = int.from_bytes(b"TEXT", "big")
VIRAMA = {"Deva": 0x94D, "Beng": 0x9CD, "Guru": 0xA4D, "Gujr": 0xACD, "Orya": 0xB4D, "Taml": 0xBCD, "Telu": 0xC4D,
          "Knda": 0xCCD, "Mlym": 0xD4D, "Sinh": 0xDCA, "Khmr": 0x17D2, "Mymr": 0x1039, "Bali": 0x1B44, "Java": 0xA9C0}


def pools(face, script):
    s = hb.hb_set_create()
    hb.hb_face_collect_unicodes(face, s)
    u, letters, marks, other = U(0xFFFFFFFF), [], [], []
    uf = hb.hb_unicode_funcs_get_default()
    while hb.hb_set_next(s, ctypes.byref(u)):
        c = u.value
        if hb.hb_unicode_script(uf, c).to_bytes(4, "big").decode() != script or 0xE000 <= c < 0xF900 or c >= 0xFB00:
            continue
        g = unicodedata.category(chr(c))
        (marks if g[0] == "M" else letters if g[0] == "L" else other).append(c)
    return letters, marks, other


def word(r, script, letters, marks):
    out = []
    for _ in range(r.randint(1, 5)):
        out.append(r.choice(letters))
        while script in VIRAMA and r.random() < 0.35:
            out.append(VIRAMA[script])
            if r.random() < 0.12:
                out.append(r.choice((0x200C, 0x200D)))
            out.append(r.choice(letters))
        while marks and r.random() < 0.45:
            out.append(r.choice(marks))
    return out


def main():
    if hb.hb_version_string() != b"15.2.0":
        sys.exit("needs libharfbuzz 15.2.0")
    r = random.Random(int(sys.argv[1]))
    buf = hb.hb_buffer_create()
    phrases = {}
    for ln in open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "phrases.txt"), encoding="utf-8"):
        k, t = ln.rstrip("\n").split("\t")
        phrases.setdefault(k, []).append([ord(c) for c in t])
    print("# libharfbuzz 15.2.0, seed " + sys.argv[1])
    for spec in sys.argv[3:]:
        path, script = spec.split("=")
        face = hb.hb_face_create(hb.hb_blob_create_from_file(path.encode()), 0)
        letters, marks, other = pools(face, script)
        if not letters:
            continue
        rtl = hb.hb_script_get_horizontal_direction(int.from_bytes(script.encode(), "big")) == 5
        for scale in ("", "1000", "-777"):
            font = hb.hb_font_create(face)
            hb.hb_ot_font_set_funcs(font)
            if scale:
                hb.hb_font_set_scale(font, int(scale), int(scale))
            for n in range(-len(phrases.get(script, [])), int(sys.argv[2])):
                t = phrases[script][n][:] if n < 0 else []
                for _ in range(r.randint(1, 3) if n >= 0 else 0):
                    if r.random() < 0.8:
                        t += word(r, script, letters, marks)
                    else:
                        t += [r.choice(letters + marks * 3 + other + [0x200C, 0x200D, 0x25CC, 0x34F, 0xA0, 0x2060]) for _ in range(r.randint(1, 7))]
                    if r.random() < 0.6:
                        t.append(0x20)
                level = r.randrange(4)
                hb.hb_buffer_clear_contents(buf)
                arr = (U * len(t))(*t)
                hb.hb_buffer_add_codepoints(buf, arr, len(t), 0, len(t))
                hb.hb_buffer_set_direction(buf, 5 if rtl else 4)
                hb.hb_buffer_set_script(buf, int.from_bytes(script.encode(), "big"))
                hb.hb_buffer_set_language(buf, None)
                hb.hb_buffer_set_cluster_level(buf, level)
                hb.hb_buffer_set_flags(buf, 0x40 | 0x80)
                assert hb.hb_shape_full(font, buf, None, 0, SHAPERS)
                out = ctypes.create_string_buffer(1 << 16)
                k = hb.hb_buffer_get_length(buf)
                got = hb.hb_buffer_serialize_glyphs(buf, 0, k, out, 1 << 16, None, font, TEXT, 0x04 | 0x10)
                assert got == k
                print("\t".join([f"{os.path.basename(path)}:{scale or 'upem'}/{n}", path.lstrip("/"), "0", script, "r" if rtl else "l", "",
                                 scale, "", "", "", f"cluster-level={level},show-flags", "", " ".join(f"{c:X}" for c in t), "",
                                 out.value.decode()[1:-1], ""]))


if __name__ == "__main__":
    main()
