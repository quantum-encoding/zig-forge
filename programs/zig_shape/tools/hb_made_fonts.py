#!/usr/bin/env python3
"""Make tiny fonts for rules the packed test suites do not reach, and record libharfbuzz's answers.

    python3 -I tools/hb_made_fonts.py <font output directory> > vectors.txt

The fonts are ours; what they do to the text is libharfbuzz 15.2.0's word. Letters a, b, c ... map
to glyphs 1, 2, 3 ... Each text is shaped in both directions, some of them
vertically too, at every cluster level.
"""
import ctypes
import os
import struct
import sys

U16 = lambda *v: struct.pack(f">{len(v)}H", *(x & 0xFFFF for x in v))


def coverage(*g):
    return U16(1, len(g), *sorted(g))


def lookup(kind, flag, *subtables):
    off, body = 6 + 2 * len(subtables), b""
    head = U16(kind, flag, len(subtables))
    for s in subtables:
        head += U16(off + len(body))
        body += s
    return head + body


def table(feature, features_lookups, lookups):
    """GSUB or GPOS with one DFLT script, one feature and its lookups; the rest are nested."""
    script = U16(1) + b"DFLT" + U16(8) + U16(4, 0) + U16(0, 0xFFFF, 1, 0)
    feats = U16(1) + feature + U16(8) + U16(0, len(features_lookups), *features_lookups)
    off, body = 2 + 2 * len(lookups), b""
    head = U16(len(lookups))
    for lk in lookups:
        head += U16(off + len(body))
        body += lk
    return U16(1, 0, 10, 10 + len(script), 10 + len(script) + len(feats)) + script + feats + head + body


def single(pairs):
    ks = sorted(pairs)
    head = U16(2, 6 + 2 * len(ks), len(ks), *(pairs[k] for k in ks))
    return head + coverage(*ks)


def multiple(g, out):
    return U16(1, 8, 1, 8 + 6) + coverage(g) + U16(len(out), *out)


def ligature(parts, lig):
    return U16(1, 8, 1, 8 + 6) + coverage(parts[0]) + U16(1, 4) + U16(lig, len(parts), *parts[1:])


def chain(back, inp, ahead, records):
    """Chained context, format 3; each position is one glyph, or several."""
    n = 2 + sum(2 + 2 * len(x) for x in (back, inp, ahead)) + 2 + 4 * len(records)
    out, tail = U16(3), b""
    for part in (list(reversed(back)), inp, ahead):
        out += U16(len(part))
        for g in part:
            out += U16(n + len(tail))
            tail += coverage(*(g if isinstance(g, tuple) else (g,)))
    out += U16(len(records), *(x for r in records for x in r))
    return out + tail


def reverse_chain(g, ahead, to):
    head = 2 + 2 + 2 + 2 + 2 + 2 + 2
    return U16(1, head, 0, 1, head + 6, 1, to) + coverage(g) + coverage(ahead)


def anchor(x, y):
    return U16(1, x, y)


def cursive(records):
    ks = sorted(records)
    base = 6 + 4 * len(ks)
    body, offs = b"", []
    for k in ks:
        for a in records[k]:
            offs.append(base + len(body) if a else 0)
            body += anchor(*a) if a else b""
    return U16(1, base + len(body), len(ks), *offs) + body + coverage(*ks)


def mark_attach(marks, bases):
    """MarkBasePos or MarkMarkPos with one class."""
    mk, bk = sorted(marks), sorted(bases)
    mcov, bcov = coverage(*mk), coverage(*bk)
    marr, tail = U16(len(mk)), b""
    for k in mk:
        marr += U16(0, 2 + 4 * len(mk) + len(tail))
        tail += anchor(*marks[k])
    marr += tail
    barr, tail = U16(len(bk)), b""
    for k in bk:
        barr += U16(2 + 2 * len(bk) + len(tail))
        tail += anchor(*bases[k])
    barr += tail
    o = 12
    return U16(1, o, o + len(mcov), 1, o + len(mcov) + len(bcov), o + len(mcov) + len(bcov) + len(marr)) + mcov + bcov + marr + barr


def mark_to_ligature(marks, ligs):
    """MarkLigPos with one class; `ligs` gives each ligature's anchors by component."""
    mk, lk = sorted(marks), sorted(ligs)
    mcov, lcov = coverage(*mk), coverage(*lk)
    marr, tail = U16(len(mk)), b""
    for k in mk:
        marr += U16(0, 2 + 4 * len(mk) + len(tail))
        tail += anchor(*marks[k])
    marr += tail
    larr, tail = U16(len(lk)), b""
    for k in lk:
        larr += U16(2 + 2 * len(lk) + len(tail))
        n = len(ligs[k])
        tail += U16(n, *(2 + 2 * n + 6 * i for i in range(n))) + b"".join(anchor(*a) for a in ligs[k])
    larr += tail
    o = 12
    return U16(1, o, o + len(mcov), 1, o + len(mcov) + len(lcov), o + len(mcov) + len(lcov) + len(marr)) + mcov + lcov + marr + larr


def place(g, x, y):
    """SinglePos: move one glyph."""
    return U16(1, 10, 3, x, y) + coverage(g)


def font(gsub=None, gpos=None, marks=(), ligatures=(), gdef=True):
    n = 13
    classes = [3 if g in marks else 2 if g in ligatures else 1 for g in range(1, n)]
    t = {
        b"GDEF": U16(1, 0, 12, 0, 0, 0) + U16(1, 1, n - 1, *classes),
        b"cmap": U16(0, 1, 3, 1) + struct.pack(">I", 12) + U16(6, 10 + 2 * (n - 1), 0, ord("a"), n - 1, *range(1, n)),
        b"head": struct.pack(">4H2I2H16x4h4H", 1, 0, 1, 0, 0, 0x5F0F3CF5, 0, 1000, 0, 0, 0, 0, 0, 0, 0, 0)[:54].ljust(54, b"\0"),
        b"hhea": U16(1, 0, 800, -200, 0) + bytes(24) + U16(n),
        b"hmtx": b"".join(U16(0 if g in marks else 400 + 10 * g, 0) for g in range(n)),
        b"maxp": struct.pack(">IH", 0x00005000, n),
    }
    if not gdef:
        del t[b"GDEF"]
    if gsub:
        t[b"GSUB"] = gsub
    if gpos:
        t[b"GPOS"] = gpos
    out, body = b"\0\1\0\0" + U16(len(t), 0, 0, 0), b""
    for k in sorted(t):
        out += k + struct.pack(">III", 0, 12 + 16 * len(t) + len(body), len(t[k]))
        body += t[k] + bytes(-len(t[k]) % 4)
    return out + body


RTL_FLAG = 1
VERTICAL = {"cursive", "cursive-rtl", "cursive-moved"}
SWASH = {1: ((10, 50), (410, 150)), 2: ((20, -30), (400, 70)), 3: ((30, 20), (390, -80))}
FONTS = {
    # Reverse chaining: b becomes c before c, so a run of b's before a c all change.
    "reverse": (font(gsub=table(b"rlig", [0], [lookup(8, 0, reverse_chain(2, 3, 3))])), ["bbc", "abbcb", "bcbbbc", "bb"]),
    # A context whose first action adds or removes glyphs, moving what the later ones aim at.
    "grow": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [1, 2, 3], [], [(0, 1), (1, 2), (2, 2), (3, 2)])),
        lookup(2, 0, multiple(1, [1, 4])), lookup(1, 0, single({2: 5, 3: 6, 4: 7}))])), ["abc", "aabcc", "abcabc"]),
    "shrink": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [1, 2, 3, 2], [], [(0, 1), (1, 2), (2, 2)])),
        lookup(4, 0, ligature([1, 2], 8)), lookup(1, 0, single({2: 5, 3: 6}))])), ["abcb", "aabcbb"]),
    "delete": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([3], [1, 2], [3], [(0, 1), (1, 2), (0, 2)])),
        lookup(2, 0, multiple(1, [])), lookup(1, 0, single({2: 5, 3: 6}))])), ["cabc", "abc", "cabcabc"]),
    "cursive": (font(gpos=table(b"curs", [0], [lookup(3, 0, cursive(SWASH))])), ["abc", "cba", "aabb", "abdc"]),
    "cursive-rtl": (font(gpos=table(b"curs", [0], [lookup(3, RTL_FLAG, cursive(SWASH))])), ["abc", "cba", "aabb", "abdc"]),
    # Two lookups pulling the same glyphs into chains with different parents.
    "cursive-both": (font(gpos=table(b"curs", [0, 1], [
        lookup(3, 0, cursive({k: SWASH[k] for k in (1, 2)})), lookup(3, RTL_FLAG, cursive({k: SWASH[k] for k in (2, 3)}))])),
        ["abc", "abcb", "bacb"]),
    # f and g are marks, h the ligature of a and a (skipping marks): marks on different
    # components must not stack on each other.
    "mark-components": (font(
        gsub=table(b"rlig", [0], [lookup(4, 8, ligature([1, 1], 8))]),
        gpos=table(b"mark", [0, 1], [
            lookup(4, 0, mark_attach({6: (5, 0), 7: (6, 1)}, {1: (200, 700), 2: (210, 710), 8: (300, 720)})),
            lookup(6, 0, mark_attach({6: (5, 0), 7: (6, 1)}, {6: (8, 150), 7: (9, 160)}))]),
        marks=(6, 7), ligatures=(8,)), ["afag", "affag", "afg", "aafg", "bfgaf", "afagfg"]),
    # The same with three components, so that marks sit on two of them, inside the ligature.
    "mark-three": (font(
        gsub=table(b"rlig", [0], [lookup(4, 8, ligature([1, 1, 1], 9))]),
        gpos=table(b"mark", [0, 1], [
            lookup(4, 0, mark_attach({6: (5, 0), 7: (6, 1)}, {1: (200, 700), 9: (300, 720)})),
            lookup(6, 0, mark_attach({6: (5, 0), 7: (6, 1)}, {6: (8, 150), 7: (9, 160)}))]),
        marks=(6, 7), ligatures=(9,)), ["afaga", "affaga", "afagga", "aafga"]),
}

SINGLE = font(gsub=table(b"liga", [0], [lookup(1, 0, single({2: 5, 3: 6}))]))
FONTS.update({
    "feature-off": (SINGLE, ["abcb"], ["liga=0"]),
    "feature-range": (SINGLE, ["abcb", "bbbb"], ["liga[1:3]=0"]),
    "feature-range-on": (SINGLE, ["abcb", "bbbb"], ["liga=0", "liga[1:3]=1"]),
    "feature-last-wins": (SINGLE, ["abcb"], ["liga[1:3]=0", "liga=1"]),
})


def extension(kind, sub):
    return U16(1, kind, 0, 8) + sub


# Limits and corners of matching: what fits, and what a nested lookup may do.
FONTS.update({
    "longest": (font(gsub=table(b"rlig", [0], [lookup(4, 0, ligature([1] * 64, 8))])), ["a" * 64, "a" * 63]),
    "too-long": (font(gsub=table(b"rlig", [0], [lookup(4, 0, ligature([1] * 65, 8))])), ["a" * 65]),
    # The second action would grow the match past 64 glyphs, and ends it.
    "grow-past": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [1, 1], [], [(0, 1), (1, 1), (0, 2)])), lookup(2, 0, multiple(1, [1] * 40)), lookup(1, 0, single({1: 5}))])), ["aab"]),
    # A nested ligature eats glyphs past the end of the match that called it.
    # Starting over from an earlier glyph would change the first one twice.
    "eat-past": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [(1, 4), (2, 8)], [], [(0, 2), (1, 1)])), lookup(4, 0, ligature([2, 3, 3], 8)), lookup(1, 0, single({1: 4, 4: 5}))])), ["abcc", "abccabccb"]),
    # Ligatures made of ligatures, with marks between, after and on them.
    "ligature-of-ligatures": (font(
        gsub=table(b"rlig", [0, 1, 2], [
            lookup(4, 8, ligature([1, 1], 8)), lookup(4, 8, ligature([8, 2], 9), ligature([3, 8], 10)), lookup(4, 8, ligature([10, 4], 11))]),
        gpos=table(b"mark", [0], [lookup(5, 0, mark_to_ligature({6: (5, 0), 7: (6, 1)}, {
            8: [(100, 700), (300, 710)], 9: [(100, 720), (300, 730), (500, 740)], 10: [(110, 750), (310, 760), (510, 770)],
            11: [(120, 780), (320, 790), (520, 800), (720, 810)]}))]),
        marks=(6, 7), ligatures=(8, 9, 10, 11)), ["caafdg", "cafadfg", "afagbf", "cfafag", "aafbg", "caafg", "cagaf"]),
    # A glyph on its own must not join a mark that sits on a component of a ligature.
    "ligature-over-attached": (font(
        gsub=table(b"rlig", [0, 1], [lookup(4, 8, ligature([1, 1], 8)), lookup(4, 4, ligature([3, 6], 11))]),
        marks=(6, 7), ligatures=(8,)), ["cafa", "cf", "caaf"]),
    # Without GDEF the shaper remembers what is a ligature, and that its parts are not.
    "ligature-apart": (font(
        gsub=table(b"rlig", [0, 1, 2], [lookup(4, 0, ligature([1, 1], 8)), lookup(2, 0, multiple(8, [1, 2])), lookup(1, 4, single({1: 5, 2: 6, 8: 7}))]),
        gdef=False), ["aa", "aab", "ab"]),
    "cursive-moved": (font(gpos=table(b"curs", [0, 1], [
        lookup(1, 0, place(1, 7, 11), place(2, 13, 17), place(3, 19, 23)), lookup(3, 0, cursive(SWASH))])), ["abc", "cbaa"]),
    "reverse-nested": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [2], [], [(0, 1)])), lookup(8, 0, reverse_chain(2, 3, 5))])), ["bc", "abcb"]),
    "extension-mixed": (font(gsub=table(b"rlig", [0], [
        lookup(7, 0, extension(1, single({1: 5})), extension(2, multiple(2, [3, 4])))])), ["ab"]),
    "extension-mixed-nested": (font(gsub=table(b"rlig", [0], [
        lookup(6, 0, chain([], [1], [], [(0, 1)])), lookup(7, 0, extension(1, single({1: 5})), extension(2, multiple(2, [3, 4])))])), ["ab"]),
})


def main():
    import importlib.util
    spec = importlib.util.spec_from_file_location("oracle", os.path.join(os.path.dirname(os.path.abspath(__file__)), "hb_real_fonts.py"))
    oracle = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oracle)
    hb, U = oracle.hb, oracle.U
    if hb.hb_version_string() != b"15.2.0":
        sys.exit("needs libharfbuzz 15.2.0")
    buf = hb.hb_buffer_create()
    for name, (data, texts, *features) in FONTS.items():
        class Feature(ctypes.Structure):
            _fields_ = [(k, U) for k in ("tag", "value", "start", "end")]
        wanted = features[0] if features else []
        fs = (Feature * len(wanted))()
        for i, w in enumerate(wanted):
            assert hb.hb_feature_from_string(w.encode(), -1, ctypes.byref(fs[i]))
        shown = ",".join(f"{x.tag:X}:{x.value}:{x.start}:{x.end}" for x in fs)
        path = os.path.join(sys.argv[1], name + ".ttf")
        open(path, "wb").write(data)
        f = hb.hb_font_create(hb.hb_face_create(hb.hb_blob_create_from_file(path.encode()), 0))
        hb.hb_ot_font_set_funcs(f)
        for text in texts:
            for d, code in (("l", 4), ("r", 5), ("t", 6), ("b", 7))[:4 if name in VERTICAL else 2]:
                for level in range(4):
                    t = [ord(c) for c in text]
                    hb.hb_buffer_clear_contents(buf)
                    hb.hb_buffer_add_codepoints(buf, (U * len(t))(*t), len(t), 0, len(t))
                    hb.hb_buffer_set_direction(buf, code)
                    hb.hb_buffer_set_script(buf, int.from_bytes(b"Latn", "big"))
                    hb.hb_buffer_set_language(buf, None)
                    hb.hb_buffer_set_cluster_level(buf, level)
                    hb.hb_buffer_set_flags(buf, 0x40 | 0x80)
                    assert hb.hb_shape_full(f, buf, fs, len(wanted), oracle.SHAPERS)
                    out = ctypes.create_string_buffer(1 << 12)
                    n = hb.hb_buffer_get_length(buf)
                    hb.hb_buffer_serialize_glyphs(buf, 0, n, out, 1 << 12, None, f, oracle.TEXT, 0x14)
                    print("\t".join([f"{name}:{text}/{d}{level}", name + ".ttf", "0", "Latn", d, "", "", "", "", shown,
                                     f"cluster-level={level},show-flags", "", " ".join(f"{c:X}" for c in t), "", out.value.decode()[1:-1], ""]))


main()
