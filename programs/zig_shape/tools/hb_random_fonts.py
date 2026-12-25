#!/usr/bin/env python3
"""Make fonts with random but well-formed GDEF, GSUB, GPOS and kern tables, and record libharfbuzz's answers.

    python3 -I tools/hb_random_fonts.py <seed> <fonts> <font output directory> > vectors.txt
    zig build hb-conformance -- vectors.txt <font output directory> -v

Every lookup type and format, lookup flags, mark filtering sets, extension lookups, nested lookups
and overlapping features, over text with marks, joiners and hidden characters, in scripts of every
shaper; some fonts vary (HVAR, variation indices in GPOS, FeatureVariations). Needs libharfbuzz
15.2.0 on the library path.
"""
import ctypes
import importlib.util
import os
import random
import struct
import sys

N = 24
LETTERS = range(1, N)
# Script: the features its shaper asks for, and characters of all its syllable categories.
SCRIPTS = {
    "Latn": ("", list(range(0x61, 0x7B))),
    "Arab": ("isol fina medi init rlig rclt calt mset stch", [0x627, 0x628, 0x62F, 0x633, 0x644, 0x645, 0x647, 0x64A, 0x640, 0x64B, 0x651, 0x654, 0x655, 0x670, 0x6CC, 0x6D2, 0x6DD]),
    "Syrc": ("isol fina fin2 fin3 medi med2 init", [0x710, 0x712, 0x715, 0x718, 0x71D, 0x720, 0x72A, 0x730, 0x732, 0x711, 0x640]),
    "Hebr": ("", [0x5D0, 0x5D1, 0x5E9, 0x5D5, 0x5D9, 0x5B4, 0x5B7, 0x5B8, 0x5BC, 0x5BD, 0x5BF, 0x5C1, 0x5C2, 0xFB2A]),
    "Thai": ("", [0xE01, 0xE19, 0xE1B, 0xE0D, 0xE0E, 0xE31, 0xE33, 0xE34, 0xE38, 0xE3A, 0xE40, 0xE48, 0xE4C, 0xE4D]),
    "Deva": ("nukt akhn rphf rkrf pref blwf abvf half pstf vatu cjct pres abvs blws psts haln", [0x915, 0x930, 0x937, 0x924, 0x907, 0x93C, 0x94D, 0x93E, 0x93F, 0x940, 0x941, 0x947, 0x902, 0x903, 0x951, 0x958, 0x964]),
    "Beng": ("nukt akhn rphf blwf half pstf vatu cjct init pres abvs blws psts haln", [0x995, 0x9B0, 0x9AF, 0x9A4, 0x985, 0x9BC, 0x9CD, 0x9BE, 0x9BF, 0x9C7, 0x9CB, 0x9CC, 0x982, 0x9CE, 0x9DF]),
    "Mlym": ("akhn rphf pref blwf half pstf cjct pres abvs blws psts haln", [0xD15, 0xD30, 0xD2F, 0xD35, 0xD32, 0xD4D, 0xD3E, 0xD3F, 0xD46, 0xD47, 0xD4A, 0xD4C, 0xD02, 0xD4E, 0xD7E]),
    "Khmr": ("pref blwf abvf pstf cfar pres abvs blws psts", [0x1780, 0x179A, 0x178F, 0x17D2, 0x17B6, 0x17B7, 0x17BB, 0x17BE, 0x17C1, 0x17C4, 0x17C6, 0x17C9, 0x17CC, 0x17CD, 0x17B4]),
    "Mymr": ("rphf pref blwf pstf pres abvs blws psts", [0x1000, 0x1004, 0x101B, 0x103A, 0x1039, 0x103B, 0x103C, 0x103D, 0x102B, 0x102D, 0x102F, 0x1031, 0x1036, 0x1037, 0x1038, 0x1040]),
    "Hang": ("ljmo vjmo tjmo", [0x1100, 0x1112, 0x1161, 0x1175, 0x11A8, 0x11C2, 0xAC00, 0xAC01, 0xD558, 0x302E, 0x302F, 0xA960, 0xD7B0, 0xD7CB]),
    "Java": ("rphf pref half abvf blwf pstf vatu cjct pres abvs blws psts", [0xA98F, 0xA9AB, 0xA9C0, 0xA9B3, 0xA9B4, 0xA9B6, 0xA9B8, 0xA9BA, 0xA9BC, 0xA9BE, 0xA9BF, 0xA981, 0xA982, 0xA983, 0xA9CF]),
    "Tibt": ("abvs blws", [0xF40, 0xF62, 0xF66, 0xF90, 0xFB2, 0xFB1, 0xF71, 0xF72, 0xF74, 0xF7A, 0xF7E, 0xF39, 0xF0B]),
    "Mong": ("isol fina medi init", [0x1820, 0x1821, 0x1828, 0x182D, 0x1836, 0x180B, 0x180C, 0x180E, 0x180A, 0x1885]),
    "Adlm": ("isol fina medi init", [0x1E900, 0x1E905, 0x1E922, 0x1E928, 0x1E944, 0x1E94A, 0x1E94B]),
}
EXTRA = [0x20, 0x200C, 0x200D, 0x34F, 0xAD, 0x301, 0x25CC]


def u16(*v):
    return struct.pack(f">{len(v)}H", *(x & 0xFFFF for x in v))


def build(*items):
    """Numbers, raw bytes, and one-element lists: a list is an offset from here to its content."""
    size = sum(2 if isinstance(i, (int, list)) or i is None else len(i) for i in items)
    head, tail = b"", b""
    for i in items:
        if i is None:
            head += u16(0)
        elif isinstance(i, int):
            head += u16(i)
        elif isinstance(i, list):
            head += u16(size + len(tail))
            tail += i[0]
        else:
            head += i
    assert size + len(tail) < 65536
    return head + tail


class Maker:
    def __init__(self, r):
        self.r = r
        self.script = r.choice(("Latn", *SCRIPTS)) if r.random() < 0.9 else "Latn"
        features, chars = SCRIPTS[self.script]
        self.wanted = [f.encode() for f in features.split()]
        # The characters of glyphs 1, 2 ...; glyphs past them come only out of lookups.
        self.chars = sorted(r.sample(chars, min(len(chars), r.randint(6, N - 1))))
        self.regions = [[r.choice(((0, 16384, 16384), (-16384, -16384, 0), (0, 8192, 16384), (0, 0, 0), (-16384, 8192, 16384))) for _ in range(2)]
                        for _ in range(r.randint(1, 3))] if r.random() < 0.3 else None
        # Some fonts only build ligatures out of ligatures, over marks, and take them apart again.
        self.stacked = r.random() < 0.15
        pick = r.random()
        self.kinds = {g: r.choices((1, 2, 3, 0), (4, 4, 4, 0) if self.stacked else (6, 1, 3 if pick < 0.7 else 0, 0.5))[0] for g in LETTERS}
        self.marks = [g for g in LETTERS if self.kinds[g] == 3]
        self.sets = [r.sample(self.marks, r.randint(0, len(self.marks))) for _ in range(r.randint(0, 2))]
        self.alphabet = r.sample(range(1, len(self.chars) + 1), min(len(self.chars), r.randint(3, 8)))

    def some(self, lo=1, hi=6, of=None):
        of = list(of if of is not None else (self.alphabet if self.r.random() < 0.8 else LETTERS))
        return sorted(self.r.sample(of, min(len(of), self.r.randint(lo, hi))))

    def one(self):
        return self.r.choice(self.alphabet if self.r.random() < 0.85 else list(LETTERS))

    def coverage(self, glyphs):
        glyphs = sorted(glyphs)
        if self.r.random() < 0.5:
            return u16(1, len(glyphs), *glyphs)
        out, i = [], 0
        while i < len(glyphs):
            j = i
            while j + 1 < len(glyphs) and glyphs[j + 1] == glyphs[j] + 1:
                j += 1
            out += [glyphs[i], glyphs[j], i]
            i = j + 1
        return u16(2, len(out) // 3, *out)

    def classes(self, d):
        if self.r.random() < 0.5:
            lo, hi = (min(d), max(d)) if d else (1, 0)
            return u16(1, lo, hi - lo + 1, *(d.get(g, 0) for g in range(lo, hi + 1)))
        ks = sorted(k for k in d if d[k])
        return u16(2, len(ks), *(x for k in ks for x in (k, k, d[k])))

    def random_classes(self, n):
        return {g: self.r.randrange(n) for g in LETTERS if self.r.random() < 0.8}

    def flag(self):
        r = self.r
        if r.random() < 0.45:
            return 0, []
        f = r.choice((1, 2, 4, 8, 8, 8, 9, 0x100, 0x200, 0x108, 0x10, 0x10, 0x18, 6))
        return f, ([r.randint(0, 2)] if f & 0x10 else [])

    # GSUB

    def single(self):
        c = self.some()
        if self.r.random() < 0.4:
            return build(1, [self.coverage(c)], self.r.choice((1, 2, -1)))
        return build(2, [self.coverage(c)], len(c), *(self.one() for _ in c))

    def sequences(self):
        c = self.some(1, 4)
        return build(1, [self.coverage(c)], len(c), *([u16(n := self.r.choice((0, 1, 2, 2, 3)), *(self.one() for _ in range(n)))] for _ in c))

    def alternates(self):
        c = self.some(1, 4)
        return build(1, [self.coverage(c)], len(c), *([u16(n := self.r.randint(0, 3), *(self.one() for _ in range(n)))] for _ in c))

    def ligatures(self):
        c = self.some(1, 4)
        sets = []
        for _ in c:
            ligs = []
            for _ in range(self.r.randint(1, 3)):
                n = self.r.choice((1, 2, 2, 2, 3, 4))
                ligs.append([u16(self.one(), n, *(self.one() for _ in range(n - 1)))])
            sets.append([build(len(ligs), *ligs)])
        return build(1, [self.coverage(c)], len(c), *sets)

    def reverse(self):
        c = self.some(1, 4)
        side = lambda: [[self.coverage(self.some(1, 8))] for _ in range(self.r.choice((0, 1, 1, 2)))]
        b, a = side(), side()
        return build(1, [self.coverage(c)], len(b), *b, len(a), *a, len(c), *(self.one() for _ in c))

    # Contexts

    def records(self, n):
        out = []
        for _ in range(self.r.choice((0, 1, 1, 2, 3))):
            out += [self.r.randrange(n + (self.r.random() < 0.1)), self.nested()]
        return out

    def nested(self):
        # Mostly on to later lookups, so that recursion is rare but there.
        if self.r.random() < 0.03:
            return self.r.randrange(self.total + 1)
        return self.r.randrange(self.index, self.total) if self.index < self.total - 1 else self.index

    def context(self, chain):
        r = self.r
        kind = r.choice((1, 2, 3))
        sides = lambda f: [f() for _ in range(r.choice((0, 0, 1, 1, 2)))] if chain else []
        if kind == 3:
            inp = [[self.coverage(self.some(1, 8))] for _ in range(r.randint(1, 4))]
            b, a = (sides(lambda: [self.coverage(self.some(2, 10))]) for _ in range(2))
            rec = self.records(len(inp))
            if chain:
                return build(3, len(b), *b, len(inp), *inp, len(a), *a, len(rec) // 2, *rec)
            return build(3, len(inp), len(rec) // 2, *inp, *rec)
        n = r.randint(2, 4)
        value = self.one if kind == 1 else (lambda: r.randrange(n))
        c = self.some(1, 8)

        def rule():
            m = r.choice((1, 1, 2, 2, 3, 4))
            rec = self.records(m)
            inp = [value() for _ in range(m - 1)]
            if not chain:
                return u16(m, len(rec) // 2, *inp, *rec)
            b, a = sides(value), sides(value)
            return u16(len(b), *b, m, *inp, len(a), *a, len(rec) // 2, *rec)

        def rules():
            if r.random() < 0.1:
                return None
            k = r.choice((1, 2, 3, 6))
            return [build(k, *([rule()] for _ in range(k)))]
        if kind == 1:
            return build(1, [self.coverage(c)], len(c), *(rules() for _ in c))
        defs = [[self.classes(self.random_classes(n))] for _ in range(3 if chain else 1)]
        return build(2, [self.coverage(c)], *defs, n, *(rules() for _ in range(n)))

    # GPOS

    def value(self, fmt):
        return [self.r.choice((0, 10, -25, 40, 120, -300)) for b in range(4) if fmt >> b & 1]

    def formats(self):
        return self.r.choice((4, 4, 4, 1, 2, 5, 15, 8, 0))

    def adjust(self):
        c, f = self.some(), self.formats()
        if self.r.random() < 0.5:
            return build(1, [self.coverage(c)], f, *self.value(f))
        return build(2, [self.coverage(c)], f, len(c), *(v for _ in c for v in self.value(f)))

    def pairs(self):
        r, c = self.r, self.some()
        f, g = self.formats(), r.choice((0, 0, 0, 4, 1, 5))
        if r.random() < 0.5:
            sets = []
            for _ in c:
                second = self.some(1, 5)
                sets.append([u16(len(second), *(v for s in second for v in [s, *self.value(f), *self.value(g)]))])
            return build(1, [self.coverage(c)], f, g, len(c), *sets)
        n, m = r.randint(1, 3), r.randint(1, 3)
        return build(2, [self.coverage(c)], f, g, [self.classes(self.random_classes(n))], [self.classes(self.random_classes(m))], n, m,
                     *(v for _ in range(n * m) for v in [*self.value(f), *self.value(g)]))

    def delta_set(self):
        return [u16(self.r.randrange(2), self.r.randrange(5), 0x8000)] if self.r.random() < 0.8 else None

    def store(self):
        """Two subtables of four rows, bytes or words, over the regions."""
        r, n = self.r, len(self.regions)
        subs, off = [], 0
        for _ in range(2):
            used = r.sample(range(n), r.randint(1, n))
            words = r.randint(0, len(used))
            rows = b"".join(struct.pack(">h", r.randint(-300, 300)) if i < words else struct.pack("b", r.randint(-100, 100))
                            for _ in range(4) for i in range(len(used)))
            subs.append(u16(4, words, len(used), *used) + rows)
        regions = u16(2, n) + b"".join(u16(*a) for g in self.regions for a in g)
        head, at = u16(1) + struct.pack(">I", 16) + u16(2), 16 + len(regions)
        for s in subs:
            head += struct.pack(">I", at)
            at += len(s)
        return head + regions + b"".join(subs)

    def feature_variations(self, count):
        """A few records of coordinate ranges, each replacing some features' lookups."""
        r = self.r
        n = r.randint(1, 2)
        head, tail = struct.pack(">HHI", 1, 0, n), b""
        for _ in range(n):
            conds = [u16(1, r.randrange(2), *sorted((r.randrange(-256, 257) * 64, r.randrange(-4, 5) * 4096))) for _ in range(r.randint(0, 2))]
            cs = u16(len(conds)) + b"".join(struct.pack(">I", 2 + 4 * len(conds) + 8 * i) for i in range(len(conds))) + b"".join(conds)
            which = sorted(r.sample(range(count), r.randint(1, count)))
            subst, body = u16(1, 0, len(which)), b""
            for w in which:
                use = sorted(r.sample(range(self.total), r.randint(0, min(2, self.total))))
                subst += u16(w) + struct.pack(">I", 6 + 6 * len(which) + len(body))
                body += u16(0, len(use), *use)
            at = 8 + 8 * n + len(tail)
            head += struct.pack(">II", at, at + len(cs))
            tail += cs + subst + body
        return head + tail

    def anchor(self):
        if self.regions and self.r.random() < 0.4:
            return [build(3, self.r.randrange(-100, 700), self.r.randrange(-200, 900), self.delta_set(), self.delta_set())]
        return [u16(1, self.r.randrange(-100, 700), self.r.randrange(-200, 900))]

    def maybe(self):
        return self.anchor() if self.r.random() < 0.85 else None

    def cursive(self):
        c = self.some(2, 8)
        return build(1, [self.coverage(c)], len(c), *(self.maybe() for _ in range(2 * len(c))))

    def attach(self, kind):
        r, n = self.r, self.r.randint(1, 3)
        marks = self.some(1, 5, self.marks if self.marks and r.random() < 0.9 else None)
        pool = self.marks if kind == 6 and self.marks else [g for g in LETTERS if self.kinds[g] != 3] or list(LETTERS)
        bases = self.some(2, 10, pool)
        array = build(len(marks), *(x for _ in marks for x in (r.randrange(n), self.anchor())))
        if kind == 5:
            ligs = []
            for _ in bases:
                k = r.randint(1, 3)
                ligs.append([build(k, *(self.maybe() for _ in range(k * n)))])
            under = build(len(bases), *ligs)
        else:
            under = build(len(bases), *(self.maybe() for _ in range(len(bases) * n)))
        return build(1, [self.coverage(marks)], [self.coverage(bases)], n, [array], [under])

    def lookup(self, gpos):
        r = self.r
        if gpos:
            kind = r.choice((1, 2, 2, 3, 4, 4, 5, 6, 6, 7, 8))
            make = {1: self.adjust, 2: self.pairs, 3: self.cursive, 7: lambda: self.context(False), 8: lambda: self.context(True)}
            make = make.get(kind) or (lambda: self.attach(kind))
        else:
            kind = r.choice((2, 4) if self.stacked else (1, 2, 3, 4, 4, 5, 6, 6, 8))
            make = {1: self.single, 2: self.sequences, 3: self.alternates, 4: self.ligatures, 5: lambda: self.context(False),
                    6: lambda: self.context(True), 8: self.reverse}[kind]
        subs = [make() for _ in range(r.choice((1, 1, 1, 2, 3)))]
        if r.random() < 0.15:
            subs = [u16(1, kind, 0, 8) + s for s in subs]
            kind = 9 if gpos else 7
        f, tail = self.flag()
        if self.stacked and not gpos and r.random() < 0.5:
            f, tail = 8, []
        return build(kind, f, len(subs), *([s] for s in subs), *tail)

    def layout(self, gpos):
        r = self.r
        self.total = r.randint(1, 7)
        lookups = []
        for self.index in range(1, self.total + 1):
            lookups.append([self.lookup(gpos)])
        tags = r.sample([b"kern", b"mark", b"mkmk", b"curs", b"dist", b"abvm", b"blwm"] if gpos else
                        [b"ccmp", b"liga", b"calt", b"rlig", b"clig", b"rclt", b"locl", b"salt"], r.randint(1, 4))
        if not gpos and self.wanted:
            tags = r.sample(self.wanted, r.randint(1, min(8, len(self.wanted)))) + tags[: r.randint(0, 2)]
            tags = list(set(tags))
        tags.sort()
        feats = []
        for t in tags:
            use = sorted(r.sample(range(self.total), r.randint(1, min(3, self.total))))
            feats += [t, [u16(0, len(use), *use)]]
        required = r.randrange(len(tags)) if r.random() < 0.1 else 0xFFFF
        sys_ = u16(0, required, len(tags), *range(len(tags)))
        new = {"Deva": b"dev2", "Beng": b"bng2", "Mlym": b"mlm2", "Mymr": b"mym2"}
        tag = self.script.lower().encode()
        script = build(1, r.choice((b"DFLT", tag, new.get(self.script, tag), new.get(self.script, tag))), [build([sys_], 0)])
        parts = [script], [build(len(tags), *feats)], [build(len(lookups), *lookups)]
        if not self.regions or r.random() < 0.4:
            return build(1, 0, *parts)
        size = 14 + sum(len(p[0]) for p in parts)
        return build(1, 1, *([p[0]] for p in parts[:2]), [parts[2][0]], struct.pack(">I", size)) + self.feature_variations(len(tags))

    def gdef(self):
        attach = {g: self.r.randrange(3) for g in self.marks}
        sets = None
        if self.sets:
            body = u16(1, len(self.sets))
            off, covs = 4 + 4 * len(self.sets), b""
            for s in self.sets:
                body += struct.pack(">I", off + len(covs))
                covs += self.coverage(s)
            sets = [body + covs]
        parts = [self.classes(self.kinds)], 0, 0, [self.classes(attach)] if attach else None, sets
        if not self.regions:
            return build(1, 2, *parts)
        size = 18 + sum(len(p[0]) for p in parts if p)
        return build(1, 3, *parts, struct.pack(">I", size)) + self.store()

    def kern(self):
        pairs = sorted({(self.one(), self.one()) for _ in range(12)})
        body = u16(len(pairs), 0, 0, 0, *(x for a, b in pairs for x in (a, b, self.r.choice((-81, 31, 200)))))
        return u16(0, 1, 0, 6 + len(body), self.r.choice((1, 1, 1, 5, 9))) + body

    def font(self):
        r = self.r
        cps = {c: i + 1 for i, c in enumerate(self.chars)}
        for i, cp in enumerate(EXTRA):
            if r.random() < 0.6:
                cps[cp] = r.randrange(1, N) if r.random() < 0.3 else N + i
        n = N + len(EXTRA)
        groups = b"".join(struct.pack(">III", k, k, cps[k]) for k in sorted(cps))
        cmap = u16(12, 0) + struct.pack(">III", 16 + len(groups), 0, len(cps)) + groups
        t = {
            b"cmap": u16(0, 1, 3, 10, 0, 12) + cmap,
            b"head": struct.pack(">4H2I2H", 1, 0, 1, 0, 0, 0x5F0F3CF5, 0, 1000).ljust(54, b"\0"),
            b"hhea": u16(1, 0, 800, -200, 0) + bytes(24) + u16(n),
            b"hmtx": b"".join(u16(0 if self.kinds.get(g) == 3 and g % 2 else 400 + 10 * g, 0) for g in range(n)),
            b"maxp": struct.pack(">IH", 0x5000, n),
        }
        if self.regions:
            axis = lambda tag: tag + struct.pack(">iii", -1 << 16, 0, 1 << 16) + u16(0, 256)
            t[b"fvar"] = u16(1, 0, 16, 2, 2, 20, 0, 12) + axis(b"wdth") + axis(b"wght")
            if r.random() < 0.7:
                store, mapping = self.store(), b""
                if r.random() < 0.5:
                    k = r.randint(1, n)
                    mapping = u16(0x0002, k) + bytes(r.choice((0, 1, 2, 3, 8, 9, 10, 11)) for _ in range(k))
                t[b"HVAR"] = u16(1, 0) + struct.pack(">IIII", 20, 20 + len(store) if mapping else 0, 0, 0) + store + mapping
        if self.regions or r.random() < 0.9:
            t[b"GDEF"] = self.gdef()
        if r.random() < 0.75:
            t[b"GSUB"] = self.layout(False)
        if r.random() < 0.75:
            t[b"GPOS"] = self.layout(True)
        if r.random() < 0.25:
            t[b"kern"] = self.kern()
        out, body = b"\0\1\0\0" + u16(len(t), 0, 0, 0), b""
        for k in sorted(t):
            out += k + struct.pack(">III", 0, 12 + 16 * len(t) + len(body), len(t[k]))
            body += t[k] + bytes(-len(t[k]) % 4)
        return out + body

    def text(self):
        r = self.r
        return [r.choice(EXTRA) if r.random() < 0.12 else r.choice(self.chars)
                for _ in range(r.choice((1, 2, 3, 5, 8, 13, 30)))]


def main():
    seed, count, where = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    spec = importlib.util.spec_from_file_location("oracle", os.path.join(os.path.dirname(os.path.abspath(__file__)), "hb_real_fonts.py"))
    oracle = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oracle)
    hb, U = oracle.hb, oracle.U
    hb.hb_font_set_var_coords_normalized.argtypes = [ctypes.c_void_p, ctypes.c_void_p, U]
    if hb.hb_version_string() != b"15.2.0":
        sys.exit("needs libharfbuzz 15.2.0")

    class Feature(ctypes.Structure):
        _fields_ = [(k, U) for k in ("tag", "value", "start", "end")]
    buf = hb.hb_buffer_create()
    out = ctypes.create_string_buffer(1 << 20)
    for i in range(count):
        r = random.Random(f"{seed}/{i}")
        m = Maker(r)
        name = f"r{seed}-{i}.ttf"
        path = os.path.join(where, name)
        with open(path, "wb") as f:
            f.write(m.font())
        f = hb.hb_font_create(hb.hb_face_create(hb.hb_blob_create_from_file(path.encode()), 0))
        hb.hb_ot_font_set_funcs(f)
        scale = r.choice((0, 0, 2048, 777, -1000))
        if scale:
            hb.hb_font_set_scale(f, scale, scale)
        axes = ""
        if m.regions:
            at = [r.choice((-1, -0.5, 0, 0.25, 0.5, 1)) for _ in range(2)]
            axes = f"wdth={at[0]},wght={at[1]}"
            hb.hb_font_set_var_coords_normalized(f, (ctypes.c_int * 2)(*(int(a * 16384) for a in at)), 2)
        for j in range(12):
            t = m.text()
            d, code = r.choice((("l", 4), ("l", 4), ("r", 5), ("t", 6), ("b", 7)))
            level = r.randrange(4)
            wanted = r.sample(["liga=0", "salt=1", "salt=2", "kern=0", "liga[1:3]=0", "salt[0:2]=1", "half=0", "rlig=0", "calt=0", "mark=0"], r.choice((0, 0, 1, 2)))
            fs = (Feature * len(wanted))()
            for k, w in enumerate(wanted):
                assert hb.hb_feature_from_string(w.encode(), -1, ctypes.byref(fs[k]))
            hb.hb_buffer_clear_contents(buf)
            hb.hb_buffer_add_codepoints(buf, (U * len(t))(*t), len(t), 0, len(t))
            hb.hb_buffer_set_direction(buf, code)
            hb.hb_buffer_set_script(buf, int.from_bytes(m.script.encode(), "big"))
            hb.hb_buffer_set_language(buf, None)
            hb.hb_buffer_set_cluster_level(buf, level)
            hb.hb_buffer_set_flags(buf, 0x40 | 0x80)
            assert hb.hb_shape_full(f, buf, fs, len(wanted), oracle.SHAPERS)
            n = hb.hb_buffer_get_length(buf)
            hb.hb_buffer_serialize_glyphs(buf, 0, n, out, 1 << 20, None, f, oracle.TEXT, 0x14)
            shown = ",".join(f"{x.tag:X}:{x.value}:{x.start}:{x.end}" for x in fs)
            print("\t".join([f"s{seed}:{i}/{j}", name, "0", m.script, d, "", f"{scale},{scale}" if scale else "", "", axes, shown,
                             f"cluster-level={level},show-flags", "", " ".join(f"{c:X}" for c in t), "", out.value.decode()[1:-1], ""]))


main()
