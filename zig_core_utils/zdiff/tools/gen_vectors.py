#!/usr/bin/env python3
"""Write src/testdata/gnu-diff.txt: what GNU diff answers for texts that tests.zig makes too.

    gen_vectors.py [DIFF]

Each line: seed, lines, distinct lines, percent changed, options, SHA-256 of the output.
"""
import hashlib, os, subprocess, sys, tempfile

OPTIONS = ["-", "u", "c", "U0", "C1", "u,d", "u,H", "i", "u,b", "w", "u,Z", "E", "B", "u,B", "c,B,w", "T,u", "t,c", "p,u"]
SHAPES = [(0, 5, 0), (1, 1, 100), (12, 3, 30), (40, 4, 20), (40, 40, 10), (300, 6, 15), (300, 90, 40), (2500, 30, 8), (2500, 900, 60), (400, 100400, 50), (900, 100300, 70)]
# Large enough to reach the point where GNU gives up looking; dear, so few options.
LARGE, LARGE_OPTIONS = [(9000, 5000, 100), (12000, 2, 100), (9000, 900, 100), (11000, 30, 100), (12000, 8, 100)], ["-", "u,H"]


class Random:
    def __init__(self, seed):
        self.x = seed

    def below(self, n):
        self.x = (self.x * 6364136223846793005 + 1442695040888963407) % 2 ** 64
        return (self.x >> 33) % n


def line(r, kinds):
    if kinds > 100000:  # many lines without a counterpart among very common ones
        kinds -= 100000
        if r.below(100) < 35:
            return b"}"
        return b"only %d" % r.below(1000000) if r.below(3) else b"%d" % r.below(kinds)
    k = r.below(kinds)
    return [b"%d", b"\tf%d();", b"  X%d ", b"x%d\t y"][k % 4] % k if k % 7 else b"  "[: k % 3]


def texts(seed, n, kinds, percent):
    r = Random(seed)
    a, b = [line(r, kinds) for _ in range(n)], []
    for l in a:
        if r.below(100) >= percent:
            b.append(l)
            continue
        what = r.below(4)
        if what == 0:
            b.append(line(r, kinds))
        elif what == 1:
            b += [l, line(r, kinds)]
        elif what == 2:
            b.append(b" " + l.swapcase() + b" ")
    ends = [b"" if r.below(5) == 0 else b"\n" for _ in "ab"]
    return [b"\n".join(t) + e if t else b"" for t, e in zip((a, b), ends)]


def main():
    diff = sys.argv[1] if len(sys.argv) > 1 else "diff"
    version = subprocess.run([diff, "--version"], stdout=subprocess.PIPE).stdout.decode().splitlines()[0]
    assert "GNU diffutils" in version
    out = ["# %s; written by tools/gen_vectors.py" % version]
    with tempfile.TemporaryDirectory() as d:
        seed = 0
        for shape in SHAPES + LARGE:
            for o in LARGE_OPTIONS if shape in LARGE else OPTIONS:
                seed += 1
                for name, s in zip("ab", texts(seed, *shape)):
                    with open(os.path.join(d, name), "wb") as f:
                        f.write(s)
                args = ["-" + x for x in o.split(",") if x != "-"]
                p = subprocess.run([diff, "-a", "--label", "a", "--label", "b", *args, "a", "b"], cwd=d, stdout=subprocess.PIPE, env={"LC_ALL": "C"})
                assert p.returncode in (0, 1)
                out.append("%d %d %d %d %s %s" % (seed, *shape, o, hashlib.sha256(p.stdout).hexdigest()))
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../src/testdata/gnu-diff.txt")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")


main()
