#!/usr/bin/env python3
"""Write src/testdata/gnu-patch.txt: files, patches and what GNU patch makes of them.

    gen_vectors.py [PATCH]

Each case is a line "CASE status old-length patch-length new-length" and the three texts.
The files are made here; the patches come from GNU diff, the results from GNU patch -f.
"""
import importlib.util, os, random, subprocess, sys, tempfile

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("compare", os.path.join(here, "../test/compare_gnu.py"))
compare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compare)


def main():
    patch = sys.argv[1] if len(sys.argv) > 1 else "patch"
    version = subprocess.run([patch, "--version"], stdout=subprocess.PIPE).stdout.decode().splitlines()[0]
    assert version.startswith("GNU patch")
    out, seen, n = [], {0: 0, 1: 0}, 0
    while min(seen.values()) < 60:
        n += 1
        r = random.Random(n)
        style = r.choice([["-u"], ["-c"], ["-U1"], ["-C1"], ["-U0"], ["-C0"], ["-U5"], []])
        a = compare.words(r)[:40]
        b = compare.edit(r, a, r.choice([1, 2, 4]))
        now = compare.edit(r, a, r.choice([0, 1, 1, 2]))
        a, b, now = (compare.data(r, x) for x in (a, b, now))
        with tempfile.TemporaryDirectory() as d:
            for name, x in (("a", a), ("b", b), ("f", now)):
                compare.write(os.path.join(d, name), x)
            p = subprocess.run(["diff", *style, "a", "b"], cwd=d, env=compare.ENV, stdout=subprocess.PIPE).stdout
            code = subprocess.run([patch, "-f", "-s", "-r-", "--no-backup-if-mismatch", "f"], cwd=d, env=compare.ENV, input=p,
                                  stdout=subprocess.DEVNULL).returncode
            new = open(os.path.join(d, "f"), "rb").read()
        if not p or code not in seen or seen[code] >= 60:
            continue
        seen[code] += 1
        out.append(b"CASE %d %d %d %d\n%s%s%s" % (code, len(now), len(p), len(new), now.encode(), p, new))
    with open(os.path.join(here, "../src/testdata/gnu-patch.txt"), "wb") as f:
        f.write(b"# %s; written by tools/gen_vectors.py\n" % version.encode() + b"".join(out))


main()
