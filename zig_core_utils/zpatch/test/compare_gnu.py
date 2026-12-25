#!/usr/bin/env python3
"""Compare zpatch with GNU patch: what it says, its exit status and every file it leaves.

    compare_gnu.py ZPATCH [--gnu PATCH] [--seconds N] [--jobs N] [--seed N]

Makes a file, an edited copy and a patch between them with GNU diff, changes the first
file some more so that hunks move, need fuzz or fail, and applies the patch with both.
"""
import argparse, os, random, re, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ProcessPoolExecutor

ENV = {"LC_ALL": "C", "TZ": "UTC0", "PATH": "/usr/bin"}


def words(r):
    k = r.choice([2, 5, 30, 1000])
    return [r.choice(["", "}", "\t"]) + "w%d" % r.randrange(k) + r.choice(["", "", "  x", " "]) for _ in range(r.choice([0, 1, 4, 12, 50, 200]))]


def edit(r, a, n):
    b = list(a)
    for _ in range(n):
        i, k = r.randint(0, len(b)), r.choice([1, 1, 2, 4])
        what = r.randrange(4)
        if what == 0:
            del b[i:i + k]
        elif what == 1:
            b[i:i] = ["new%d" % r.randrange(50) for _ in range(k)]
        elif what == 2:
            b[i:i + k] = ["ch%d" % r.randrange(50)]
        else:
            b[i:i] = b[r.randint(0, len(b)):][:k]
    return b


def data(r, lines):
    s = "\n".join(lines)
    return s + ("\n" if lines and r.random() < .9 else "")


def write(path, s):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="") as f:
        f.write(s)


def snapshot(d):
    out = {}
    for top, dirs, files in os.walk(d):
        for n in dirs:
            out[os.path.relpath(os.path.join(top, n), d)] = "folder"
        for n in files:
            p = os.path.join(top, n)
            out[os.path.relpath(p, d)] = os.readlink(p) if os.path.islink(p) else (oct(os.stat(p).st_mode & 0o777), open(p, "rb").read())
    return out


def case(r, d, cut):
    """Fill d/in and write d/p; return the arguments."""
    style = r.choice([["-u"], ["-u"], ["-c"], ["-U1"], ["-C1"], ["-U0"], ["-U6"], []])
    parts, names, args = [], ["f"] if not style else r.sample(["f", "g", "s/h", "s/t/i"], r.choice([1, 1, 2, 3])), []
    for n in names:
        a = words(r)
        b = edit(r, a, r.choice([1, 1, 2, 5]))
        if style and r.random() < .1:
            a = None
        elif style and r.random() < .1:
            b = None
        for side, x in (("a", a), ("b", b)):
            if x is not None:
                write(os.path.join(d, side, n), data(r, x))
        now = a if a is not None else []
        if a is not None or r.random() < .15:
            if r.random() < .6:
                now = edit(r, now, r.choice([1, 1, 2, 5]))
            if r.random() < .06:
                now = b or []
            if r.random() < .95 or not style:
                write(os.path.join(d, "in", n), data(r, now))
        p = subprocess.run(["diff", "-N", *style, "a/" + n, "b/" + n], cwd=d, env=ENV, stdout=subprocess.PIPE).stdout
        if style and r.random() < .1:
            # A second name, perhaps of another file that is there.
            other = r.choice(["f", "g", "s/h", "s/t/i"]).encode()
            p = re.sub(rb"(?m)^((?:\+\+\+|---) b/)\S+", rb"\g<1>" + other, p)
        parts.append(r.choice([b"", b"", b"Index: %s\n" % n.encode(), b"some words\nabout it\n"]) + p)
    s = b"".join(parts)
    if r.random() < .05:
        s = s.replace(b"\n", b"\r\n")
    if cut and s:
        s = s[: r.randint(0, len(s))]
    with open(os.path.join(d, "p"), "wb") as f:
        f.write(s)
    os.makedirs(os.path.join(d, "in"), exist_ok=True)
    for f in ("-f", "-t", "-N", "-R", "-l", "-E", "-b", "-F0", "-F1", "-F3", "--no-backup-if-mismatch", "--verbose", "-s", "--posix",
              "--reject-format=context", "--reject-format=unified", "-rr", "-z.old", "-Vnumbered"):
        if r.random() < .1:
            args.append(f)
    if not style:
        args.append("f")
    else:
        args.append(r.choice(["-p1", "-p1", "-p1", "-p1", "-p0", "-p2"]))
    return args + ["-i", "../p"], s


def level(result, normal):
    """Leave out what GNU patch 2.8 gets wrong, or says in other places."""
    code, out, files = result
    # It does not count lines with "\ No newline" in the numbers of input lines.
    out = re.sub(rb"at input line \d+", b"at input line N", out).replace(b"patch unexpectedly ends in middle of line\n", b"").replace(b"\r\n", b"\n")
    # Files are removed at another moment, and old-style context diffs have a name of their own.
    out = re.sub(rb"(?m)^(Removing file|Removed empty directory) .*\n", b"", out).replace(b"a new-style context", b"a context")
    out = re.sub(rb"\(Fascinating[^)]*\)\n", b"", out)
    out = re.sub(rb"Cannot stat file .*, skipping backup\n", b"", out)
    # Whether a file that never existed gets an empty backup depends on the diff's format.
    for n in sorted(files, reverse=True):
        x = files[n]
        # It numbers a second backup of a file in the same run.
        if re.search(r"\.~[2-9]~$", n):
            del files[n]
            continue
        if x == "folder" and not any(m.startswith(n + "/") for m in files) or x[1] == b"" and re.search(r"\.(orig|old|~\d+~)$", n):
            del files[n]
    for n, x in list(files.items()):
        if n == "r" or n.endswith(".rej"):
            # It writes no newline at all after such a line, which joins it to the next;
            # and rejects of normal diffs have no stars after the numbers.
            # So does a hunk turned into a context diff; an empty range is "0" there, not the
            # line before it.
            t = re.sub(rb"(?m)^((?:\*\*\*|---) \d+(?:,\d+)?)(?: [*-]+)?$", rb"\1", x[1].replace(b"\n\\ No newline at end of file\n", b""))
            # Under --posix it can show the "Index:" of an earlier file.
            t = re.sub(rb"(?m)^Index: .*\n", b"", t)
            t = re.sub(rb"(?m) -----?$", b"", t)
            files[n] = "rejects" if normal else re.sub(rb"(\*\*\*|---) \d+$", rb"\1 N", t, flags=re.M)
    if code == 2:  # what was done before the fatal error counts, not all that was said
        out = b""
    return code, out, files


def joined(files):
    return {n: x[1].replace(b"\n", b"") if isinstance(x, tuple) else x for n, x in files.items()}


def worker(job):
    seed, seconds, zpatch, gnu, keep = job
    end, n, bad, skipped = time.time() + seconds, 0, [], 0
    while time.time() < end and len(bad) < 5:
        s = "%d.%d" % (seed, n)
        n += 1
        d = tempfile.mkdtemp(dir=keep)
        # Of a patch that was cut off only this is asked: neither a crash nor a hang.
        cut = n % 20 == 0
        args, _ = case(random.Random(s), d, cut)
        got = []
        for name, exe in (("gnu", gnu), ("z", zpatch)):
            w = os.path.join(d, name)
            shutil.copytree(os.path.join(d, "in"), w, symlinks=True)
            try:
                p = subprocess.run(["patch"] + args, executable=exe, cwd=w, env=ENV, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, timeout=20, start_new_session=True)
                # The words for a fatal error are compared by exit status only.
                got.append((p.returncode, p.stdout, snapshot(w)))
            except subprocess.TimeoutExpired:
                got.append(("timeout", b"", {}))
        if cut:
            if got[1][0] in (0, 1, 2):
                shutil.rmtree(d)
            else:
                bad.append((s, d, "crash", args))
            continue
        got = [level(g, args[-3] == "f") for g in got]
        # GNU offers to reverse a patch in more cases than it could be applied reversed.
        unsure = got[0][1].count(b"patch detected!") > got[1][1].count(b"patch detected!")
        # It can join a line to the last one of a file without a newline.
        if got[0] != got[1] and got[0][:2] == got[1][:2] and joined(got[0][2]) == joined(got[1][2]):
            unsure = True
        # With --posix it keeps the carriage return in the name after "Index:".
        if "--posix" in args and (b"patch detected!" in got[0][1] + got[1][1] or b"\r\n" in open(os.path.join(d, "p"), "rb").read()):
            unsure = True
        skipped += unsure
        if unsure or got[0] == got[1]:
            shutil.rmtree(d)
        else:
            what = "exit status" if got[0][0] != got[1][0] else "words" if got[0][1] != got[1][1] else "files"
            bad.append((s, d, what, args))
    return n, bad, skipped


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zpatch")
    p.add_argument("--gnu", default=shutil.which("patch"))
    p.add_argument("--seconds", type=float, default=20)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--seed", type=int, default=random.randrange(10 ** 6))
    o = p.parse_args()
    if not o.gnu or b"GNU patch" not in subprocess.run([o.gnu, "--version"], stdout=subprocess.PIPE).stdout:
        print("skipped: there is no GNU patch here")
        return
    keep = tempfile.mkdtemp(prefix="zpatch-")
    jobs = [(o.seed * 1000 + j, o.seconds, os.path.abspath(o.zpatch), o.gnu, keep) for j in range(o.jobs)]
    with ProcessPoolExecutor(o.jobs) as x:
        done = list(x.map(worker, jobs))
    bad = [b for _, l, _ in done for b in l]
    for b in bad:
        print("DIFFERS in %s: seed %s in %s: patch %s" % (b[2], b[0], b[1], " ".join(b[3])))
    print("%d patches, %d differ, %d left out for known faults of GNU patch (seed %d)" % (sum(x[0] for x in done), len(bad), sum(x[2] for x in done), o.seed))
    if not bad:
        shutil.rmtree(keep)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
