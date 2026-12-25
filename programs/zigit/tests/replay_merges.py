#!/usr/bin/env python3
"""Make the merges of a real repository again with zigit, and compare with git.

    python3 tests/replay_merges.py ZIGIT REPOSITORY [--limit N] [--git GIT]

REPOSITORY is only cloned from. Every merge gets a clone of its own, so the disk needs room
for N working trees. git's answer comes from `git merge-tree`, without looking for renames.

Runs only on a machine that can be thrown away, with ZIGIT_TESTS_ON_A_THROWAWAY_MACHINE=yes.
"""
import argparse, collections, os, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from work_folder import WorkFolder, need_git_without_renames

ap = argparse.ArgumentParser()
ap.add_argument("zigit"); ap.add_argument("repository"); ap.add_argument("--limit", type=int, default=1000); ap.add_argument("--git", default="git")
opt = ap.parse_args()
zigit, source = os.path.abspath(opt.zigit), os.path.abspath(opt.repository)
ENV = dict(PATH=os.environ["PATH"], HOME="/nonexistent", LC_ALL="C", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
           # git tidies up in the background, which must not happen while a repository is copied.
           GIT_CONFIG_COUNT="2", GIT_CONFIG_KEY_0="maintenance.auto", GIT_CONFIG_VALUE_0="false", GIT_CONFIG_KEY_1="gc.auto", GIT_CONFIG_VALUE_1="0",
           GIT_AUTHOR_NAME="a", GIT_AUTHOR_EMAIL="a", GIT_COMMITTER_NAME="a", GIT_COMMITTER_EMAIL="a", GIT_AUTHOR_DATE="1700000000", GIT_COMMITTER_DATE="1700000000")
work = WorkFolder("replay-merges-")
count = collections.Counter()
slowest = 0.0


def run(where, *cmd, ok=False):
    p = subprocess.run(cmd, cwd=where, env=ENV, capture_output=True)
    if ok and p.returncode: raise RuntimeError(f"{cmd}: {p.stderr.decode(errors='replace')}")
    return p.returncode, p.stdout, p.stderr.decode(errors="replace")


def wrong(m, what, want, got):
    count["DIFFERENT"] += 1
    print(f"{m}: {what}\n  git:   {str(want)[:500]}\n  zigit: {str(got)[:500]}")


need_git_without_renames(opt.git, work, ENV)
merges = [l.split() for l in run(source, opt.git, "rev-list", "--merges", "--parents", "HEAD", ok=True)[1].decode().splitlines()]
merges = [m for m in merges if len(m) == 3][: opt.limit]
for m, ours, theirs in merges:
    d = os.path.join(work.path, m[:12])
    git = lambda *a, **k: run(d, opt.git, *a, **k)
    run(work.path, opt.git, "clone", "-q", "--no-checkout", source, d, ok=True)
    git("switch", "-q", "-c", "ours", ours, ok=True); git("branch", "topic", theirs, ok=True)
    code, out, err = git("-c", "merge.renames=false", "merge-tree", "--write-tree", "-z", "--name-only", "--no-messages", "ours", "topic")
    if code not in (0, 1): count["git cannot"] += 1; print(m, err[:200]); continue
    names = [n for n in out.split(b"\0") if n]
    tree, conflicts = names[0].decode(), sorted(set(names[1:]))
    began = time.monotonic(); zc, zo, ze = run(d, zigit, "merge", "topic"); slowest = max(slowest, time.monotonic() - began)
    if "merge bases" in ze: count["several bases, refused"] += 1; continue
    if zc != code: wrong(m, "exit status", (code, conflicts), (zc, zo, ze)); continue
    status = [l for l in git("status", "--porcelain", "-z", "--no-renames", ok=True)[1].split(b"\0") if l]
    if code == 0:
        got = git("rev-parse", "HEAD^{tree}", ok=True)[1].decode().strip()
        if got != tree or status: wrong(m, "clean merge", tree, (got, status))
        else: count["clean, the same tree"] += 1
        continue
    unmerged = sorted(l[3:] for l in status if l[:2] in (b"UU", b"AA", b"UD", b"DU", b"AU", b"UA", b"DD"))
    if unmerged != conflicts: wrong(m, "conflicts", conflicts, unmerged); continue
    differ = []
    for n in conflicts:
        c, want, _ = git("cat-file", "blob", tree + ":" + os.fsdecode(n))
        p = os.path.join(d, os.fsdecode(n))
        if c == 0 and os.path.isfile(p):
            with open(p, "rb") as f: got = f.read()
            # merge-tree calls our side by its branch.
            if want.replace(b"<<<<<<< ours\n", b"<<<<<<< HEAD\n") != got: differ.append(n)
    if differ: wrong(m, "text of conflicts", differ, None); continue
    back = run(d, zigit, "merge", "--abort")
    after = git("status", "--porcelain", ok=True)[1]
    if back[0] or after or git("rev-parse", "HEAD", ok=True)[1].decode().strip() != ours: wrong(m, "going back", "", (back, after))
    else: count["conflicts, the same, and back again"] += 1
for k, v in sorted(count.items()): print(f"{v:6}  {k}")
print(f"{len(merges)} merges; the slowest took zigit {slowest:.2f} s")
if count["DIFFERENT"]: print(f"kept in {work.path}"); sys.exit(1)
work.done()
