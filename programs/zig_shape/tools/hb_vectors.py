#!/usr/bin/env python3
"""Turn HarfBuzz's own shaping tests into vectors for the conformance runner.

    python3 -I tools/hb_vectors.py <harfbuzz-checkout> > vectors.txt
    zig build hb-conformance -- vectors.txt <harfbuzz-checkout>/test/shape/data

The checkout is tag 15.2.0 (commit ed51d202cfd0c29372d3ee056eb0dc715688a410). Every test the
project runs with its OpenType shaper becomes one line. The expected results are the project's,
rewritten only to name glyphs by number: libharfbuzz looks the names up in the font. Options with
no meaning here (font back ends, file loaders) are dropped; a test with an option this package
has no equivalent of is still written, with the option in the last column.

Columns, tab-separated: test file and line, font, face index, script, direction, language, scale,
ppem, variations, features, switches, context before, text, context after, expected, unsupported.
"""
import ctypes
import glob
import os
import re
import shlex
import struct
import sys

hb = ctypes.CDLL("libharfbuzz.so.0")
hb.hb_version_string.restype = ctypes.c_char_p
hb.hb_blob_create_from_file.restype = ctypes.c_void_p
hb.hb_face_create.restype = ctypes.c_void_p
hb.hb_face_create.argtypes = [ctypes.c_void_p, ctypes.c_uint]
hb.hb_font_create.restype = ctypes.c_void_p
hb.hb_font_create.argtypes = [ctypes.c_void_p]
hb.hb_font_glyph_from_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_uint)]
hb.hb_unicode_funcs_get_default.restype = ctypes.c_void_p
hb.hb_unicode_script.argtypes = [ctypes.c_void_p, ctypes.c_uint]
hb.hb_unicode_script.restype = ctypes.c_uint
hb.hb_script_get_horizontal_direction.argtypes = [ctypes.c_uint]
UFUNCS = hb.hb_unicode_funcs_get_default()


class Feature(ctypes.Structure):
    _fields_ = [("tag", ctypes.c_uint), ("value", ctypes.c_uint), ("start", ctypes.c_uint), ("end", ctypes.c_uint)]


FONTS = {}


def font(path, index):
    if (path, index) not in FONTS:
        FONTS[path, index] = hb.hb_font_create(hb.hb_face_create(hb.hb_blob_create_from_file(path.encode()), index))
    return FONTS[path, index]


GLYPH = re.compile(r"^(?P<name>.+?)(?P<rest>(=\d+)?(@-?\d+,-?\d+)?(\+-?\d+(,-?\d+)?)?(#[0-9A-F]+)?(<-?\d+,-?\d+,-?\d+,-?\d+>)?)$")


def by_number(f, text):
    if text == "*":
        return text
    text = text.strip()
    if text == "" or text == "[]":
        return ""
    assert text[0] == "[" and text[-1] == "]", text
    out = []
    for g in text[1:-1].split("|"):
        m = GLYPH.match(g)
        name, gid = m["name"], ctypes.c_uint()
        if name.isdigit():
            gid.value = int(name)
        elif not hb.hb_font_glyph_from_string(f, name.encode(), -1, ctypes.byref(gid)):
            sys.exit(f"no glyph {name}")
        out.append(f"{gid.value}{m['rest']}")
    return "|".join(out)


def codepoints(s):
    return " ".join(f"{int(x.strip().upper().removeprefix('U+'), 16):X}" for x in s.split(",") if x.strip())


def shapers_of(directives):
    allowed = ["ot"]
    for d in directives:
        k, _, v = d.partition("=")
        if k in ("shaper", "shapers"):
            allowed = v.strip().split(",")
    return allowed


def test(where, base, line):
    path, options, unicodes, expected = line.split(";")
    path = os.path.normpath(os.path.join(base, "tests", path.strip().split("@")[0]))
    o = dict(index="0", script="", direction="", language="", scale="", ppem="", variations="", before="", after="")
    features, switches, unsupported = [], [], []
    args = iter(shlex.split(options))
    for a in args:
        k, eq, v = a.partition("=")
        flag = k[2:]

        def value():
            return v if eq else next(args)
        if flag in ("font-funcs", "face-loader"):
            value()
        elif flag in ("shaper", "shapers"):
            if "ot" not in value().split(","):
                return None
        elif flag in ("script", "language", "direction"):
            o[flag] = value()
        elif flag in ("variations", "features"):
            x = value()
            if flag == "variations":
                o["variations"] = x
            else:
                for f in x.replace(" ", ",").split(","):
                    r = Feature()
                    if f and hb.hb_feature_from_string(f.encode(), -1, ctypes.byref(r)):
                        features.append(f"{r.tag:X}:{r.value}:{r.start}:{r.end}")
        elif flag == "font-size":
            o["scale"] = value().replace("upem", "")
        elif flag == "font-ppem":
            o["ppem"] = value()
        elif flag == "face-index":
            o["index"] = value()
        elif flag == "unicodes-before":
            o["before"] = codepoints(value())
        elif flag == "unicodes-after":
            o["after"] = codepoints(value())
        elif flag in ("cluster-level", "not-found-variation-selector-glyph", "invisible-glyph", "not-found-glyph"):
            switches.append(f"{flag}={value()}")
        elif flag in ("no-glyph-names", "single-par", "verify", "font-ptem"):
            if flag == "font-ptem":
                value()
        elif flag in ("no-positions", "no-clusters", "no-advances", "ned", "show-flags", "show-extents", "bot", "eot",
                      "remove-default-ignorables", "preserve-default-ignorables", "unsafe-to-concat", "safe-to-insert-tatweel"):
            switches.append(flag)
        else:
            unsupported.append(a)
            if flag in ("font-slant", "font-bold"):
                value()
    cps = codepoints(unicodes)
    if not o["script"]:
        for c in cps.split():
            s = hb.hb_unicode_script(UFUNCS, int(c, 16)).to_bytes(4, "big").decode()
            if s not in ("Zyyy", "Zinh", "Zzzz"):
                o["script"] = s
                break
    script = (o["script"] or "Zyyy").ljust(4)
    script = script[0].upper() + script[1:].lower()
    direction = o["direction"][:1].lower()
    if not direction:
        d = hb.hb_script_get_horizontal_direction(int.from_bytes(script.encode(), "big"))
        direction = {4: "l", 5: "r"}.get(d, "l")
    exp = by_number(font(path, int(o["index"])), expected)
    rel = os.path.relpath(path, os.path.dirname(base))
    return "\t".join([where, rel, o["index"], script, direction, o["language"], o["scale"], o["ppem"], o["variations"],
                      ",".join(features), ",".join(switches), o["before"], cps, o["after"], exp, " ".join(unsupported)])


def main():
    if hb.hb_version_string() != b"15.2.0":
        sys.exit("needs libharfbuzz 15.2.0 for its glyph names and script guesses")
    data = os.path.join(os.path.abspath(sys.argv[1]), "test", "shape", "data")
    # HarfBuzz lists the imported files it does not pass itself (rounding, a TODO) and skips them.
    skipped = {ln.strip() for ln in open(os.path.join(data, "text-rendering-tests", "DISABLED"))}
    for suite in ("aots", "in-house", "text-rendering-tests"):
        for path in sorted(glob.glob(os.path.join(data, suite, "tests", "*.tests"))):
            if suite == "text-rendering-tests" and "tests/" + os.path.basename(path) in skipped:
                continue
            directives = []
            for n, line in enumerate(open(path, encoding="utf-8"), 1):
                line = line.strip()
                if line.startswith("@"):
                    directives.append(line[1:].split("#")[0].strip())
                if not line or line[0] in "#@" or line.startswith("/"):
                    continue
                if "ot" not in shapers_of(directives) and "--shaper" not in line:
                    continue
                r = test(f"{suite}/{os.path.basename(path)[:-6]}:{n}", os.path.join(data, suite), line)
                if r:
                    print(r)


main()
