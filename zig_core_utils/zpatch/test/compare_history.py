#!/usr/bin/env python3
"""Run zpatch over the history of git repositories.

    compare_history.py ZPATCH REPO... [--commits N] [--jobs N]

For each commit: git's own diff to its parent, applied with -p1 to the files as they were,
must give the files as they are after it; then with -R the ones before. And the change
from one version of a file to the next is applied to the version before that one, where
hunks move, need fuzz or fail, by zpatch and by GNU patch, which must do the same.
"""
import argparse, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from compare_gnu import ENV, joined, level, snapshot


def git(repo, *args, data=None):
    return subprocess.run(["git", "-C", repo, *args], input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout


def patch(exe, args, data, cwd):
    p = subprocess.run(["patch", *args], executable=exe, input=data, cwd=cwd, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    return p.returncode, p.stdout, p.stderr


def export(repo, tree, names, d):
    os.mkdir(d)
    for x in git(repo, "ls-tree", "-r", "-z", tree, "--", *names).split(b"\0"):
        if not x:
            continue
        (mode, kind, id_), name = x.split(b"\t", 1)[0].split(), os.fsdecode(x.split(b"\t", 1)[1])
        if kind != b"blob":
            continue
        p = os.path.join(d, name)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        s = git(repo, "cat-file", "blob", id_.decode())
        if mode == b"120000":
            os.symlink(os.fsdecode(s), p)
        else:
            with open(p, "wb") as f:
                f.write(s)
            os.chmod(p, 0o755 if mode == b"100755" else 0o644)


def files(d):
    return {k: v for k, v in snapshot(d).items() if v != "folder"}


def commit(job):
    repo, c, exe, top = job
    names = [os.fsdecode(x) for x in git(repo, "diff", "--name-only", "--no-renames", "-z", c + "^", c).split(b"\0") if x]
    text = git(repo, "diff", "-M", "-C", c + "^", c)
    # What only git can do: binary files and submodules. Links that lead outside are
    # refused on purpose.
    if not names or len(names) > 300 or len(text) > 20 << 20 or b"\nBinary files " in text or b"160000" in text or b"120000" in text:
        return None
    d = os.path.join(top, c)
    os.mkdir(d)
    # A copy can come from a file that did not change.
    extra = [os.fsdecode(l[10:]) for l in text.split(b"\n") if l.startswith(b"copy from ") and not l.endswith(b'"')]
    export(repo, c + "^", names + extra, d + "/old")
    export(repo, c, names + extra, d + "/new")
    shutil.copytree(d + "/old", d + "/now", symlinks=True)
    for args, want in (([], "/new"), (["-R"], "/old")):
        code, out, err = patch(exe, ["-p1", "-s", "-t", *args], text, d + "/now")
        if code or files(d + "/now") != files(d + want):
            return "commit %s %s: exit %d in %s: %s" % (c[:12], args, code, d, (out + err)[:200])
    shutil.rmtree(d)
    return ""


def moved(job):
    k, versions, exe, gnu, top = job
    d = os.path.join(top, "m%d" % k)
    os.mkdir(d)
    for n, s in zip("xab", versions):
        with open(os.path.join(d, n), "wb") as f:
            f.write(s)
    text = subprocess.run(["diff", ["-u", "-c", "-U1"][k % 3], "a", "b"], cwd=d, env=ENV, stdout=subprocess.PIPE).stdout
    got = []
    for name, p in (("gnu", gnu), ("z", exe)):
        os.mkdir(os.path.join(d, name))
        shutil.copy(os.path.join(d, "x"), os.path.join(d, name, "f"))
        got.append(level(patch(p, ["-f", "f"], text, os.path.join(d, name))[:2] + (snapshot(os.path.join(d, name)),), False))
    if got[0] != got[1] and not (got[0][:2] == got[1][:2] and joined(got[0][2]) == joined(got[1][2])):
        return "exit %s" % got[0][0], "a moved change differs in %s" % d
    shutil.rmtree(d)
    return "exit %s" % got[0][0], ""


def main():
    p = argparse.ArgumentParser()
    p.add_argument("zpatch")
    p.add_argument("repo", nargs="+")
    p.add_argument("--commits", type=int, default=500)
    p.add_argument("--jobs", type=int, default=4)
    o = p.parse_args()
    exe, gnu, top, bad = os.path.abspath(o.zpatch), shutil.which("patch"), tempfile.mkdtemp(prefix="zphist-"), []
    serial = 0
    for repo in o.repo:
        commits = git(repo, "rev-list", "--no-merges", "--min-parents=1", "-n", str(o.commits), "HEAD").decode().split()
        with ThreadPoolExecutor(o.jobs) as x:
            done = list(x.map(commit, [(repo, c, exe, top) for c in commits]))
        bad += [r for r in done if r]
        print("%s: %d commits forwards and backwards, %d left out" % (os.path.basename(repo.rstrip("/")), sum(r is not None for r in done), done.count(None)), flush=True)
        versions = {}
        for line in git(repo, "log", "--raw", "--no-abbrev", "--no-renames", "--no-merges", "--format=", "-n", str(o.commits)).decode("utf-8", "replace").splitlines():
            f = line.split(None, 5)
            if len(f) == 6 and f[4] == "M" and f[1] == "100644":
                versions.setdefault(f[5], []).append((f[2], f[3]))
        jobs = []
        for v in versions.values():
            # Newest first: the change of v[i], on what the file was before v[i+1].
            for new, old in zip(v, v[1:]):
                if new[0] == old[1]:
                    s = [git(repo, "cat-file", "blob", i) for i in (old[0], new[0], new[1])]
                    if not any(b"\0" in t or len(t) > 1 << 20 for t in s):
                        jobs.append((serial, s, exe, gnu, top))
                        serial += 1
        with ThreadPoolExecutor(o.jobs) as x:
            done = list(x.map(moved, jobs))
        bad += [m for _, m in done if m]
        print("%s: %d changes applied to an older version; GNU patch: %d fit, %d did not" % (
            os.path.basename(repo.rstrip("/")), len(done), sum(e == "exit 0" for e, _ in done), sum(e != "exit 0" for e, _ in done)), flush=True)
    for b in bad[:12]:
        print(b)
    print("%d differ" % len(bad))
    if not bad:
        shutil.rmtree(top)
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
