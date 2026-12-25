#!/usr/bin/env python3
"""Compare zdiff with GNU diff on the changes in git repositories.

    compare_history.py ZDIFF REPO... [--limit N] [--jobs N]

Takes every changed text file of the last N commits of each repository, and compares the
output of both programs byte for byte in one of several styles. The unified output is also
applied with GNU patch, which must give the new version.
"""
import argparse, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

STYLES = [["-u"], [], ["-c"], ["-u", "-p"], ["-U0"], ["-ub"], ["-uw"], ["-uB"], ["-ui"], ["-ud"], ["-uE"]]


def git(repo, *args, **kw):
    return subprocess.run(["git", "-C", repo, *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, **kw).stdout


def pairs(repo, limit):
    seen = {}
    log = git(repo, "log", "-n", str(limit), "--raw", "--no-abbrev", "--no-renames", "--format=", "-m", "--first-parent")
    for line in log.decode("utf-8", "replace").splitlines():
        f = line.split(None, 5)
        if len(f) == 6 and f[4] == "M" and f[0] != ":160000":
            seen[f[2], f[3]] = True
    return list(seen)


def blobs(repo, ids):
    data = git(repo, "cat-file", "--batch", input="\n".join(ids).encode() + b"\n")
    out, i = {}, 0
    for x in ids:
        end = data.index(b"\n", i)
        head = data[i:end].split()
        if len(head) != 3:
            i = end + 1
            continue
        n = int(head[2])
        out[x] = data[end + 1:end + 1 + n]
        i = end + n + 2
    return out


def check(job):
    k, a, b, zdiff, top = job
    d = os.path.join(top, str(k))
    os.mkdir(d)
    for name, s in (("a", a), ("b", b)):
        with open(os.path.join(d, name), "wb") as f:
            f.write(s)
        os.utime(os.path.join(d, name), (0, 0))
    style = STYLES[k % len(STYLES)]
    env = {"LC_ALL": "C", "TZ": "UTC0", "PATH": "/usr/bin"}
    got = [subprocess.run(["diff", *style, "a", "b"], executable=p, cwd=d, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
           for p in (shutil.which("diff"), zdiff)]
    problem = None
    if got[0].returncode != got[1].returncode or got[0].stdout != got[1].stdout:
        problem = "output differs"
    elif b"\0" not in a[:4096] + b[:4096]:
        u = subprocess.run([zdiff, "-u", "a", "b"], cwd=d, stdout=subprocess.PIPE).stdout
        subprocess.run(["patch", "-s", "--posix", "-o", "c", "a"], input=u, cwd=d, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if u and open(os.path.join(d, "c"), "rb").read() != b:
            problem = "GNU patch does not get the new version from it"
    if problem:
        return "%s: diff %s in %s" % (problem, " ".join(style), d)
    shutil.rmtree(d)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zdiff")
    p.add_argument("repo", nargs="+")
    p.add_argument("--limit", type=int, default=2000)
    p.add_argument("--jobs", type=int, default=4)
    o = p.parse_args()
    top, zdiff, total, bad = tempfile.mkdtemp(prefix="zhist-"), os.path.abspath(o.zdiff), 0, []
    for repo in o.repo:
        ps, n = pairs(repo, o.limit), 0
        for i in range(0, len(ps), 500):
            part = ps[i:i + 500]
            data = blobs(repo, sorted({x for p in part for x in p}))
            jobs = [(total + k, data[a], data[b], zdiff, top) for k, (a, b) in enumerate(part) if a in data and b in data]
            total += len(part)
            n += len(jobs)
            with ThreadPoolExecutor(o.jobs) as x:
                bad += [r for r in x.map(check, jobs) if r]
        print("%s: %d changed files" % (os.path.basename(repo.rstrip("/")), n), flush=True)
    for b in bad[:20]:
        print(b)
    print("%d differ" % len(bad))
    if not bad:
        shutil.rmtree(top)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
