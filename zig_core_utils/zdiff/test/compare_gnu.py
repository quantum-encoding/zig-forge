#!/usr/bin/env python3
"""Compare zdiff with GNU diff, byte for byte: output, messages and exit status.

    compare_gnu.py ZDIFF [--gnu DIFF] [--seconds N] [--jobs N] [--seed N] [--trees]

Generated texts with random options, or with --trees generated folders. Every difference
is printed with its seed, and the pair is kept in the folder named at the end.
"""
import argparse, os, random, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ProcessPoolExecutor

FLAGS = ["-i", "-E", "-Z", "-b", "-w", "-B", "-d", "-a", "--strip-trailing-cr", "-H", "-t", "-T",
         "--suppress-blank-empty", "-p", "-s", "--color=always", "-Fa", "-Ia", "-I^$", "--tabsize=3", "-q"]
STYLES = [[], [], ["-u"], ["-u"], ["-u"], ["-c"], ["-U0"], ["-U1"], ["-C1"], ["-U7"], ["-C0"], ["-u", "-5"], ["-9", "-c"]]
NAMES = ["a", "b", "B", "c d", "e:f", "g\th", "it's", "#x", "zz", "Makefile", "é", "k~", "l\nm"]


def run(program, args, env, cwd):
    p = subprocess.run(["diff"] + args, executable=program, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    return p.returncode, p.stdout, p.stderr


def pool(r):
    kind = r.randrange(6)
    if kind == 0:
        return [b"a", b"b", b"c"][: r.randint(1, 3)]
    if kind == 1:
        return [b"%d" % i for i in range(r.choice([5, 20, 200, 5000]))]
    if kind == 2:
        parts = [b" ", b"\t", b"  ", b"a", b"A", b"b", b"", b"\r", b"\v", b"\f", b"\b", b"x y"]
        return [b"".join(r.choice(parts) for _ in range(r.randint(0, 5))) for _ in range(30)]
    if kind == 3:
        parts = ["é", "É", "\u2003", "\u3000", "漢", "\u0301", " ", "\t", "a", "Σ", "σ", "\u00a0", "ß", "ẞ"]
        out = ["".join(r.choice(parts) for _ in range(r.randint(0, 5))).encode() for _ in range(25)]
        return out + [bytes(r.choice(b"\xff\xc3\xa9 \ta\x80\xe2") for _ in range(4)) for _ in range(5)]
    if kind == 4:
        return [b"", b"", b"{", b"}", b"\treturn;", b"int f(void)"] + [b"\tx%d = %d;" % (i, i) for i in range(60)]
    return [bytes(r.choice(b"ab \t") for _ in range(r.randint(0, 3))) for _ in range(12)]


def texts(r):
    words = pool(r)
    n = r.choice([0, 1, 3, 10, 40, 150, 600, 3000 if r.random() < .3 else 300])
    a = [r.choice(words) for _ in range(n)]
    if r.random() < .15:
        b = [r.choice(words) for _ in range(n)]
    else:
        b = list(a)
        for _ in range(r.choice([0, 1, 2, 5, 20, n // 3])):
            i = r.randint(0, len(b))
            k = r.choice([1, 1, 2, 5, 30])
            what = r.randrange(5)
            if what == 0:
                del b[i:i + k]
            elif what == 1:
                b[i:i] = [r.choice(words) for _ in range(k)]
            elif what == 2:
                b[i:i + k] = [r.choice(words) for _ in range(k)]
            elif what == 3:
                j = r.randint(0, len(b))
                b[j:j] = b[i:i + k]
            elif i < len(b):
                b[i] = b[i].replace(b" ", b"  ").swapcase() + r.choice([b"", b" ", b"\r", b"\t"])
    out = []
    for t in (a, b):
        s = b"\n".join(t)
        if t and r.random() < .85:
            s += b"\n"
        if r.random() < .02:
            s = s[:r.randint(0, len(s))] + b"\0" + s
        out.append(s)
    return out


def tree(r, d, names, depth=0):
    os.mkdir(d)
    for name in r.sample(names, r.randint(0, 8)):
        p, k = os.path.join(d, name), r.randrange(14)
        if k < 2 and depth < 3:
            tree(r, p, names, depth + 1)
        elif k == 2:
            os.symlink(r.choice(["a", "zz", ".", "..", "nowhere"]), p)
        elif k == 3:
            os.mkfifo(p)
        else:
            with open(p, "wb") as f:
                f.write(r.choice([b"", b"1\n", b"1\n", b"2\n", b"1\n2\n3", b"a\0b", b"a\0c", b"x\n" * 30]))
            os.utime(p, (r.randrange(2 ** 31), r.randrange(2 ** 31)))


def case(r, d, trees):
    loc = r.choice(["C", "C", "C.UTF-8"])
    env = {"LC_ALL": loc, "TZ": r.choice(["UTC0", "Europe/Paris", "XYZ-5:30"]), "TERM": "xterm", "PATH": "/usr/bin"}
    args = list(r.choice(STYLES))
    if trees:
        for f in ("-r", "-r", "-N", "-P", "-q", "-s", "--no-dereference", "-xa", "-x*:*", "-Sb", "-i", "--ignore-file-name-case"):
            if r.random() < .3:
                args.append(f)
        # GNU cannot read a link that is absent and says so; zdiff says "Only in".
        if "--no-dereference" in args:
            args = [a for a in args if a not in ("-N", "-P")]
        # lib/core quotes a path with both ' and an inner # or ~ in another way than GNU.
        without = set(r.choice(["'", "#~"]))
        # GNU leaves names that differ only in case in the order of the directory.
        if "--ignore-file-name-case" in args:
            without.add("b")
        names = [n for n in NAMES if not set(n) & without]
        tree(r, os.path.join(d, "x"), names)
        tree(r, os.path.join(d, "y"), names)
    else:
        for name, s in zip("xy", texts(r)):
            with open(os.path.join(d, name), "wb") as f:
                f.write(s)
            os.utime(os.path.join(d, name), (r.randrange(2 ** 33), r.randrange(2 ** 33)))
        for _ in range(r.choice([0, 0, 1, 1, 2, 4])):
            args.append(r.choice(FLAGS))
        # In UTF-8 locales GNU -Z takes "a<space><tab>" and "a<tab><space>" for different
        # (3.12; not in the C locale), and [[:alpha:]] of lib/core is only close to glibc's.
        if loc != "C":
            args = [a for a in args if a not in ("-Z", "-p")]
        # Together they make GNU tell <tab>b from <space><tab>b, which -E alone does not.
        if "-Z" in args:
            args = [a for a in args if a != "-E"]
        if r.random() < .1:
            args += ["--label", "one", "--label=t w\"o"][: r.choice([2, 3])]
    r.shuffle(args) if not any(a.startswith("--label") for a in args) else None
    return env, args + ["x", "y"]


def sortErr(e):
    # GNU quotes with its locale's marks; only the text matters.
    return e.replace("‘".encode(), b"'").replace("’".encode(), b"'")


def worker(job):
    seed, seconds, zdiff, gnu, trees, keep = job
    end, n, bad = time.time() + seconds, 0, []
    while time.time() < end:
        s = "%d.%d" % (seed, n)
        d = tempfile.mkdtemp(dir=keep)
        env, args = case(random.Random(s), d, trees)
        n += 1
        try:
            want, got = run(gnu, args, env, d), run(zdiff, args, env, d)
            same = want[0] == got[0] and sortErr(want[1]) == sortErr(got[1]) and sortErr(want[2]) == sortErr(got[2])
        except subprocess.TimeoutExpired:
            want, got, same = None, None, False
        if same:
            shutil.rmtree(d)
        else:
            bad.append((s, d, env["LC_ALL"], args, want and want[0], got and got[0]))
            if len(bad) >= 5:
                break
    return n, bad


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zdiff")
    p.add_argument("--gnu", default=shutil.which("diff"))
    p.add_argument("--seconds", type=float, default=20)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--seed", type=int, default=random.randrange(10 ** 6))
    p.add_argument("--trees", action="store_true")
    o = p.parse_args()
    if not o.gnu or b"GNU diffutils" not in subprocess.run([o.gnu, "--version"], stdout=subprocess.PIPE).stdout:
        print("skipped: there is no GNU diff here")
        return
    keep = tempfile.mkdtemp(prefix="zdiff-")
    jobs = [(o.seed * 1000 + j, o.seconds, os.path.abspath(o.zdiff), o.gnu, o.trees, keep) for j in range(o.jobs)]
    with ProcessPoolExecutor(o.jobs) as x:
        done = list(x.map(worker, jobs))
    bad = [b for _, l in done for b in l]
    for b in bad:
        print("DIFFERS seed %s in %s, LC_ALL=%s: diff %s: GNU %s, zdiff %s" % (b[0], b[1], b[2], " ".join(map(repr, b[3])), b[4], b[5]))
    print("%d pairs, %d differ (seed %d)" % (sum(n for n, _ in done), len(bad), o.seed))
    if not bad:
        shutil.rmtree(keep)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
