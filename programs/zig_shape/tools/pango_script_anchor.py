#!/usr/bin/env python3
"""Write testdata/unicode/script-pango.txt: how Pango's PangoScriptIter cuts mixed-script text.

    python3 -I tools/pango_script_anchor.py > testdata/unicode/script-pango.txt

Each line: code points; then start-end:Script for each run. The characters used have no
Script_Extensions (Pango does not read that property; zig_shape does), so on this text the two
must agree. The strings come from a fixed seed.
"""
import ctypes
import random

pango = ctypes.CDLL("libpango-1.0.so.0")
glib = ctypes.CDLL("libglib-2.0.so.0")
pango.pango_version_string.restype = ctypes.c_char_p
pango.pango_script_iter_new.restype = ctypes.c_void_p
pango.pango_script_iter_new.argtypes = [ctypes.c_void_p, ctypes.c_int]
pango.pango_script_iter_get_range.argtypes = [ctypes.c_void_p] + [ctypes.c_void_p] * 3
pango.pango_script_iter_next.argtypes = [ctypes.c_void_p]
pango.pango_script_iter_free.argtypes = [ctypes.c_void_p]
glib.g_unicode_script_to_iso15924.restype = ctypes.c_uint32

POOLS = ["abcXYZé", "абвЖ", "αβγΩ", "אבגש", "ابتثج", "कखगघ", "กขคง", "漢字体", "ひらが", "カタナ", "한글말", "கஅஆ"]
COMMON = " .,!?-0123+=/"
MARKS = "\u0327\u0339"
BRACKETS = ["()", "[]", "{}", "⟦⟧"]


def runs(text):
    raw = text.encode("utf-8")
    buf = ctypes.create_string_buffer(raw)
    base = ctypes.addressof(buf)
    it = pango.pango_script_iter_new(base, len(raw))
    out = []
    while True:
        s, e, sc = ctypes.c_void_p(), ctypes.c_void_p(), ctypes.c_int()
        pango.pango_script_iter_get_range(it, ctypes.byref(s), ctypes.byref(e), ctypes.byref(sc))
        tag = glib.g_unicode_script_to_iso15924(sc.value).to_bytes(4, "big").decode()
        a = len(raw[: s.value - base].decode("utf-8"))
        b = len(raw[: e.value - base].decode("utf-8"))
        if b > a:
            out.append(f"{a}-{b}:{tag}")
        if not pango.pango_script_iter_next(it):
            break
    pango.pango_script_iter_free(it)
    return out


def main():
    r = random.Random(18)
    print(f"# PangoScriptIter, Pango {pango.pango_version_string().decode()}; tools/pango_script_anchor.py")
    for _ in range(600):
        text, open_ = "", []
        for _ in range(r.randint(1, 9)):
            k = r.random()
            if k < 0.5:
                pool = r.choice(POOLS)
                for _ in range(r.randint(1, 4)):
                    text += r.choice(pool)
                    if r.random() < 0.15:
                        text += r.choice(MARKS)
            elif k < 0.7:
                text += "".join(r.choice(COMMON) for _ in range(r.randint(1, 3)))
            elif k < 0.87 or not open_:
                b = r.choice(BRACKETS)
                open_.append(b)
                text += b[0]
            else:
                text += open_.pop()[1]
        print(" ".join(f"{ord(c):04X}" for c in text) + "; " + " ".join(runs(text)))


main()
