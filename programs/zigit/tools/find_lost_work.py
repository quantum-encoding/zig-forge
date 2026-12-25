#!/usr/bin/env python3
"""Look through a repository for work that an earlier zigit may have lost while merging.

    python3 -I tools/find_lost_work.py [REPOSITORY] [REVISION ...]     (default: . --all)

Changes nothing. Needs git 2.38 or later. zigit before 26 December 2026 could lose work in
two ways that left a trace in the history:

1. A merge took lines from one side although the other had deleted or changed them, and
   reported no conflict. Every merge commit is made again with git; those where git finds a
   conflict or gets another result are listed.
2. The commit after a merge, pull or rebase put files back to what they were before it. Commits
   are listed that set files back to the versions of an earlier first parent. After a merge
   that is almost certain; elsewhere it can be a revert that somebody wanted.

A commit in the list need not be zigit's, nor wrong: conflicts that people solved are in it,
too. What zigit overwrote before it was ever committed left no trace and cannot be found.
"""
import subprocess, sys

args = sys.argv[1:]
repo = args.pop(0) if args else "."
revs = args or ["--all"]


def git(*a, ok=(0,)):
    p = subprocess.run(["git", "-C", repo, "-c", "core.quotepath=false", *a], capture_output=True)
    if p.returncode not in ok:
        sys.exit(f"git {' '.join(a)}: {p.stderr.decode(errors='replace')}")
    return p.returncode, p.stdout.decode(errors="replace")


def title(c):
    return git("log", "-1", "--format=%h %cs %cn: %s", c)[1].strip()


def changed(a, b):
    """path -> (blob in a, blob in b), modes included."""
    out = git("diff-tree", "-r", "-z", "--no-renames", a, b)[1].split("\0")
    return {out[i + 1]: (l.split()[0][1:] + l.split()[2], l.split()[1] + l.split()[3]) for i, l in enumerate(out[:-1]) if l.startswith(":")}


commits = [l.split() for l in git("rev-list", "--topo-order", "--parents", *revs)[1].splitlines()]
parents = {c[0]: c[1:] for c in commits}
found = 0
for c, ps in parents.items():
    if len(ps) == 2:
        code, out = git("merge-tree", "--write-tree", "--name-only", "--no-messages", *ps, ok=(0, 1, 128))
        if code == 128: continue  # no common history
        lines = out.splitlines()
        if code == 1 or lines[0] != git("rev-parse", c + "^{tree}")[1].strip():
            found += 1
            print(f"merge     {title(c)}")
            for f in sorted(set(lines[1:]) if code else changed(lines[0], c)):
                print(f"            {f}" + ("  (git: conflict)" if code else "  (git: another result)"))
            print(f"          look: git show --remerge-diff {c[:12]}")
    if len(ps) == 1 and ps[0] in parents and parents[ps[0]]:
        p = ps[0]; before = parents[p][0]
        came = changed(before, p)
        back = [f for f, (_, new) in changed(p, c).items() if f in came and came[f][0] == new]
        # After a merge, one file is reason enough; otherwise all that came has to be gone.
        if back and (len(parents[p]) > 1 or len(back) == len(came)):
            found += 1
            print(f"put back  {title(c)}\n          what came with {title(p)}")
            for f in sorted(back): print(f"            {f}")
            print(f"          look: git diff {c[:12]}^ {c[:12]}")
print(f"{found} to look at, of {len(commits)} commits")
