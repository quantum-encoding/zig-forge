#!/usr/bin/env python3
"""ICU's NFKC_Casefold(NFD(x)), for tests/unicode.zig. Needs PyICU.

    python3 tools/icu_fold.py > tests/icu-fold.txt

Every character whose folding is not itself, unless a pair of lower and upper case with the usual
distance of 32 or 1 already shows the rule, and 3,000 random strings; only characters that ICU's Unicode version assigns.
"""
import random
import icu

fold = icu.Normalizer2.getNFKCCasefoldInstance()
nfd = icu.Normalizer2.getNFDInstance()
print("# ICU", icu.ICU_VERSION, "Unicode", icu.UNICODE_VERSION)


def ok(c):
    return not 0xD800 <= c <= 0xDFFF and icu.Char.isdefined(c)


def show(s):
    return " ".join(f"{ord(c):04X}" for c in s)


def f(s):
    return fold.normalize(nfd.normalize(s))


chars = [c for c in range(0x110000) if ok(c)]
interesting = []
for c in chars:
    s = chr(c)
    r = f(s)
    if r != s:
        interesting.append(c)
        if len(r) == 1 and ord(r) - c in (1, 32) and c % 7:
            continue
        print(show(s) + ";" + show(r))
rnd = random.Random(1)
marks = [c for c in chars if icu.Char.getCombiningClass(c)]
for _ in range(3000):
    s = "".join(chr(rnd.choice(rnd.choice([interesting, marks, chars]))) for _ in range(rnd.randint(2, 6)))
    print(show(s) + ";" + show(f(s)))
