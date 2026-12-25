#!/usr/bin/env python3
"""Type the same keys into zless and less and compare every screen, marks included.

    compare_less.py ZLESS [--less LESS] [--seconds N] [--jobs N] [--seed N] [--show N]
    compare_less.py ZLESS --replay SEED
"""
import argparse, os, random, re, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from screen import Pager

KEYS = [" ", " ", "j", "j", "j", "k", "k", "b", "d", "u", "g", "G", "f", "y", "e", "\x04", "\x15", "\x02", "\x06", "\r",
        "5j", "3k", "12 ", "7d", "4u", "20g", "3G", "50p", "7%", "90p", "/a\r", "/b.*c\r", "?a\r", "/x+\r", "2/a\r", "/!a\r", "?!b\r", "/zq\r",
        "/\r", "n", "n", "n", "N", "N", "2n", "3N", "\x1bu", "ma", "mb", "'a", "'b", "''", "-S\r", "-N\r", "-i\r", "/A\r", "=", "=", "r", "\x0c",
        "\x1bOC", "\x1bOC", "\x1bOD", "\x1b(", "\x1b)", "10\x1b)", "z", "w", "\x1b[6~", "\x1b[5~", "\x1bOA", "\x1bOB", "'z", "m1", "'^", "'$", "x", ":n", ":p", ":x"]


def text(r):
    kind = r.randrange(7)
    n = r.choice([0, 1, 3, 9, 10, 11, 25, 60, 300])
    if kind == 0:
        lines = ["line %d" % (i + 1) for i in range(n)]
    elif kind == 1:
        lines = [" ".join(r.choice(["a", "bb", "abc", "xx", "word"]) for _ in range(r.choice([0, 1, 5, 30, 90]))) for _ in range(n)]
    elif kind == 2:
        lines = ["x" * r.choice([0, 38, 39, 40, 41, 80, 81, 200]) + r.choice(["", "a"]) for _ in range(n)]
    elif kind == 3:
        parts = ["a", "\t", " ", "漢", "é", "e\u0301", "b", "x" * 20, "ß"]
        lines = ["".join(r.choice(parts) for _ in range(r.randrange(40))) for _ in range(n)]
    elif kind == 4:
        parts = ["a", "b\bb", "_\bx", "\x07", "\x7f", "\x01", "\x1b[31m", "\x1b[0m", "\x1b[1;32m", "\x1b[2J", "x\by", "word ", "\x1b"]
        lines = ["".join(r.choice(parts) for _ in range(r.randrange(25))) for _ in range(n)]
    elif kind == 5:
        lines = [r.choice(["", "", "a", "b"]) for _ in range(n)]
    else:
        lines = [r.choice(["a" * r.randrange(300), "b c", "", "x\r"]) for _ in range(n)]
    s = "\n".join(lines)
    data = (s + ("\n" if n and r.random() < .85 else "")).encode()
    if kind == 4 and r.random() < .5:
        data = data.replace(b"\x01", b"\xff").replace(b"\x07", b"\xc2\x85")
    return data


def level(x):
    """Whether a text shorter than the screen stands at its head or foot does not matter."""
    if not isinstance(x, list):
        return x
    rows = [y for y in x[:-1] if y != "{b|~|}"]
    while rows and not rows[0]:
        rows.pop(0)
    while rows and not rows[-1]:
        rows.pop()
    return rows + x[-1:]


def screens(program, case, cwd, limit=None):
    args, keys, rows, cols, piped = case
    stdin = os.open("f0", os.O_RDONLY, dir_fd=os.open(cwd, os.O_RDONLY)) if piped else None
    p = Pager(["less"] + args, rows, cols, cwd=cwd, stdin=stdin, exe=program)
    if stdin is not None:
        os.close(stdin)
    out = [p.screen.marked() if p.status is None else p.status]
    for k in keys:
        if p.status is not None:
            break
        if isinstance(k, tuple):
            p.resize(*k)
        else:
            p.key(k)
        out.append(p.screen.marked() if p.status is None else p.status)
    odd = p.screen.odd
    p.close()
    return out, odd


def make(r, d):
    n = r.choice([1, 1, 1, 2, 3])
    for i in range(n):
        with open(os.path.join(d, "f%d" % i), "wb") as f:
            f.write(text(r))
    args = ["-f"]
    for o, p in (("-N", .2), ("-S", .25), ("-R", .4), ("-i", .15), ("-s", .15), ("-M", .1), ("-x4", .1), ("-~", .05), ("-I", .05)):
        if r.random() < p:
            args.append(o)
    piped = False
    args += [] if piped else ["f%d" % i for i in range(n)]
    keys = [r.choice(KEYS) for _ in range(r.randint(3, 14))]
    side = {"\x1bOC", "\x1bOD", "\x1b(", "\x1b)", "10\x1b)"}
    # When folding changes, less goes on from the byte in the corner of the screen and zless
    # from the row that holds it. And less moves sideways to show what a search found.
    if side & set(keys):
        keys = [k for k in keys if k not in ("n", "N", "2n", "3N") and k[0] not in "/?2" and k != "-S\r"]
    # Which of several empty lines a place within them stands for is left open.
    if "-s" in args:
        args = [a for a in args if a not in ("-M", "-N")]
        keys = [k for k in keys if k not in ("=", "n", "N", "2n", "3N", "'a", "'b", "''", "'$", "G") and k[0] not in "/?2"]
        keys = [k for k in keys if k[-1] not in "p%"]
    sizes = [open(os.path.join(d, "f%d" % i), "rb").read() for i in range(n)]
    if any(s.count(b"\n") < 4 for s in sizes):
        keys = [k for k in keys if k != "3G"]
    if any(len(l) > 60 for s in sizes for l in s.split(b"\n")):
        keys = [k for k in keys if k != "''"]
    # less keeps marks from file to file; and a first screen that is not full has rules of
    # its own for a search backwards, until it is drawn again.
    if any(k[0] == ":" for k in keys):
        keys = [k for k in keys if k[0] != "'"]
    if any(k[0] in "?m" for k in keys):
        keys.insert(0, "\x0c")
        # less does not find a last line without a newline then.
        for i in range(n):
            with open(os.path.join(d, "f%d" % i), "ab") as f:
                f.write(b"\n")
    # Where "<U+0085>" and the like are cut in two is no matter. Module tests cover it.
    if any(re.search(rb"[\x00-\x08\x0b-\x1f\x7f\xff]|\xc2\x85", open(os.path.join(d, "f%d" % i), "rb").read()) for i in range(n)):
        args = [a for a in args if a != "-S"]
    # Where matches can be cut off, less looks for one that shows.
    if "-S" in args or any(k[1:2] == "!" for k in keys):
        keys = [k for k in keys if k != "/\r"]
    if "-S" in args and any(len(l) > 60 for i in range(n) for l in open(os.path.join(d, "f%d" % i), "rb").read().split(b"\n")):
        keys = [k for k in keys if k not in ("n", "N", "2n", "3N") and k[0] not in "/?2"]
    if "-S" not in args:
        keys = [k for k in keys if k not in side and k not in ("-S\r", "-N\r")]
    elif "-S\r" in keys:
        keys = keys[: keys.index("-S\r") + 1]
    if "-R" in args:
        # less -R swallows what follows a lone ESC, and struck characters lose their colour.
        for i in range(n):
            p = os.path.join(d, "f%d" % i)
            with open(p, "rb") as f:
                s = re.sub(rb"\x1b(?!\[)", b"", f.read().replace(b"b\bb", b"").replace(b"_\bx", b"").replace(b"x\by", b""))
            with open(p, "wb") as f:
                f.write(s)
    return args, keys, r.choice([5, 11, 11, 24]), 80, piped


def run(job):
    seed, end, zless, less, keep = job
    n, bad = 0, []
    while time.time() < end and len(bad) < 4:
        s = "%d.%d" % (seed, n)
        n += 1
        d = tempfile.mkdtemp(dir=keep)
        case = make(random.Random(s), d)
        want, _ = screens(less, case, d)
        got, odd = screens(zless, case, d)
        # Which matches are marked after a search for lines that do not match is left open.
        k = next((i for i, x in enumerate(case[1]) if x[1:2] == "!"), None)
        if k is not None:
            plain = lambda l: [[re.sub(r"\{[a-z0-9]+\||\|\}", "", y) for y in x] if isinstance(x, list) and i > k else x for i, x in enumerate(l)]
            want, got = plain(want), plain(got)
        want, got = [level(x) for x in want], [level(x) for x in got]
        if "-s" in case[0]:
            # With it less does not always know that it is at the end.
            want, got = ([x[:-1] if isinstance(x, list) else x for x in l] for l in (want, got))
        first = next((i for i in range(max(len(want), len(got))) if i >= len(want) or i >= len(got) or want[i] != got[i]), None)
        if first is None and not odd:
            shutil.rmtree(d)
        else:
            bad.append((s, d, case, first, want[first] if first is not None and first < len(want) else None, got[first] if first is not None and first < len(got) else None, odd))
    return n, bad


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zless")
    p.add_argument("--less", default=shutil.which("less"))
    p.add_argument("--seconds", type=float, default=20)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--seed", type=int, default=random.randrange(10 ** 6))
    p.add_argument("--replay", metavar="SEED", help="show every screen of one session")
    p.add_argument("--show", type=int, default=3)
    o = p.parse_args()
    if not o.less or not subprocess.run([o.less, "--version"], stdout=subprocess.PIPE, env={}).stdout.startswith(b"less "):
        print("skipped: there is no less here")
        return
    if o.replay:
        with tempfile.TemporaryDirectory() as d:
            case = make(random.Random(o.replay), d)
            print(case)
            want, got = screens(o.less, case, d)[0], screens(os.path.abspath(o.zless), case, d)[0]
            for i, (a, b) in enumerate(zip(want, got)):
                print("-- start" if i == 0 else "-- %r" % (case[1][i - 1],))
                for x, y in zip(a, b):
                    print("  %-60s %s %s" % (x[:60], "|" if x == y else "≠", y[:60]))
        return
    keep = tempfile.mkdtemp(prefix="zless-")
    end = time.time() + o.seconds
    with ThreadPoolExecutor(o.jobs) as x:
        done = list(x.map(run, [(o.seed * 1000 + j, end, os.path.abspath(o.zless), o.less, keep) for j in range(o.jobs)]))
    bad = [b for _, l in done for b in l]
    for s, d, case, i, want, got, odd in bad[: o.show]:
        print("DIFFERS seed %s in %s: %s %dx%d%s, keys %s%s" % (s, d, " ".join(case[0]), case[2], case[3], " piped" if case[4] else "", case[1][: i or 0], "" if not odd else ", odd %r" % odd[:3]))
        for a, b in zip(want if isinstance(want, list) else [str(want)] * case[2], got if isinstance(got, list) else [str(got)] * case[2]):
            print("  %-50s %s %s" % (a[:100], "|" if a == b else "≠", b[:100]))
    print("%d sessions, %d differ (seed %d)" % (sum(n for n, _ in done), len(bad), o.seed))
    if not bad:
        shutil.rmtree(keep)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
