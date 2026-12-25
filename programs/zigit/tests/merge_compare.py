#!/usr/bin/env python3
"""Let git and zigit merge the same random repositories, and compare what is left.

    python3 tests/merge_compare.py ZIGIT [ROUNDS [SEED]] [--git GIT]

Each round makes a new repository with two branches that change the same few files, and
copies it before anything is tried, so that no repository is ever used twice. In half of the
rounds there are changes that are not committed. Then one of these:

- merge: git in one copy, zigit in the other. Compared are the exit status, every file with
  its permissions, the index with the sides of conflicts, the merge under way and the commit.
  After a conflict zigit goes back, which has to give the state from before the merge; or the
  conflict is settled the same way in both, and the commits are compared.
- rebase: git in one copy, zigit in the other.
- zigit's stash, against what it has to be: the files of HEAD after putting changes away, and
  after getting them back on another commit the result of `git merge-tree`.

Whatever git does, zigit must never lose work that is not committed, and must change nothing
at all when it refuses.

git runs with merge.renames=false: zigit does not look for renames. Prints how often each kind
of outcome came up, so that a comparison that compares nothing is noticed.

Runs only on a machine that can be thrown away, with ZIGIT_TESTS_ON_A_THROWAWAY_MACHINE=yes.
"""
import argparse, collections, os, random, shutil, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from work_folder import WorkFolder, need_git_without_renames

ap = argparse.ArgumentParser()
ap.add_argument("zigit"); ap.add_argument("rounds", nargs="?", type=int, default=300)
ap.add_argument("seed", nargs="?", type=int, default=1)
ap.add_argument("--git", default="git")
opt = ap.parse_args()
zigit = os.path.abspath(opt.zigit)
ENV = dict(PATH=os.environ["PATH"], HOME="/nonexistent", LC_ALL="C", TZ="UTC", GIT_CONFIG_NOSYSTEM="1",
           GIT_CONFIG_GLOBAL=os.devnull,
           # git tidies up in the background, which must not happen while a repository is copied.
           GIT_CONFIG_COUNT="2", GIT_CONFIG_KEY_0="maintenance.auto", GIT_CONFIG_VALUE_0="false", GIT_CONFIG_KEY_1="gc.auto", GIT_CONFIG_VALUE_1="0", GIT_EDITOR="true",
           GIT_AUTHOR_NAME="A", GIT_AUTHOR_EMAIL="a@x", GIT_COMMITTER_NAME="C", GIT_COMMITTER_EMAIL="c@x")
clock = 1_700_000_000
work = WorkFolder("merge-compare-")


def run(repo, *cmd, ok=False):
    env = dict(ENV, GIT_AUTHOR_DATE=str(clock), GIT_COMMITTER_DATE=str(clock))
    p = subprocess.run(cmd, cwd=repo, env=env, capture_output=True, timeout=60)
    if ok and p.returncode:
        raise RuntimeError(f"{cmd}: {p.stderr.decode()}")
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def git(repo, *a, **k):
    return run(repo, opt.git, "-c", "merge.renames=false", *a, **k)


NAMES = ["a", "b.txt", "d/x", "d/y", "e", "e/z", "f g", "\u00e9", "bin", "link", "g/h/i"]
WORDS = ["one", "two", "three", "", "}", "    return;", "<<<<<<< HEAD", "=======", ">>>>>>> topic", "x", "y"]


def text(r):
    n = r.choice([0, 1, 2, 3, 6, 12, 30])
    end = r.choice([b"\n"] * 4 + [b"\r\n"])
    b = b"".join(f"{r.choice(WORDS)} {i if r.random() < .8 else ''}".encode() + end for i in range(n))
    return b[: -len(end)] if b and r.random() < .15 else b


def edit(r, b):
    k = r.random()
    if k < .05: return b""
    if k < .10: return b.replace(b"\r\n", b"\n") if b"\r\n" in b else b.replace(b"\n", b"\r\n")
    if k < .15: return b[:-1] if b.endswith(b"\n") else b + b"\n"
    if k < .17: return b"\0" + b
    l = b.splitlines(True)
    for _ in range(r.choice([1, 1, 1, 2, 3])):
        i = r.randrange(len(l) + 1)
        op = r.random()
        if op < .4: l[i:i] = [f"{r.choice(WORDS)} {r.randrange(5)}\n".encode()]
        elif op < .7: del l[i:i + r.choice([1, 1, 2])]
        elif i < len(l): l[i] = f"{r.choice(['new', 'other'])} {r.randrange(3)}\n".encode()
    return b"".join(l)


def read(p):
    with open(p, "rb") as f: return f.read()


def write(p, b):
    with open(p, "wb") as f: f.write(b)


def room(repo, name):
    """The full path of `name`, with nothing there and its directory made."""
    d = os.path.dirname(name)
    if d:
        q = os.path.join(repo, d)
        if os.path.islink(q) or os.path.isfile(q): work.take_out(q)
        os.makedirs(q, exist_ok=True)
    p = os.path.join(repo, name)
    if os.path.lexists(p): work.take_out(p)
    return p


def is_leaf(p):
    return os.path.islink(p) or os.path.isfile(p)


def change(r, repo, tracked_only=False):
    here = [n for n in NAMES if is_leaf(os.path.join(repo, n))]
    k = r.random()
    if here and (k < .7 or tracked_only):
        n = r.choice(here); p = os.path.join(repo, n)
        if os.path.islink(p):
            os.symlink(r.choice(["a", "nowhere", "d"]), room(repo, n)); return
        if k < .45: write(p, edit(r, read(p)))
        elif k < .55: os.chmod(p, 0o644 if os.stat(p).st_mode & 0o100 else 0o755)
        elif k < .65: work.take_out(p)
        else:
            b = read(p); work.take_out(p); write(room(repo, r.choice([x for x in NAMES if x != n])), b)
    else:
        n = r.choice(NAMES); p = room(repo, n)
        if n == "link" or r.random() < .05: os.symlink(r.choice(["a", "nowhere", "d"]), p)
        else:
            write(p, b"\0bin" + text(r) if n == "bin" else text(r))
            if r.random() < .1: os.chmod(p, 0o755)


def commit(repo, msg):
    global clock
    clock += 60
    git(repo, "add", "-A", ok=True); git(repo, "commit", "-qm", msg, "--allow-empty", ok=True)


def files(repo):
    out = {}
    for d, ds, fs in os.walk(repo):
        if d == repo: ds.remove(".git")
        for f in fs + [x for x in ds if os.path.islink(os.path.join(d, x))]:
            p = os.path.join(d, f); n = os.path.relpath(p, repo)
            out[n] = ("link", os.readlink(p).encode()) if os.path.islink(p) else ("exec" if os.stat(p).st_mode & 0o100 else "file", read(p))
    return out


def rows(text):
    """`ls-files -s` or `ls-tree` rows as path -> {stage: (mode, oid)}."""
    out = {}
    for l in text.split("\0"):
        if not l: continue
        info, path = l.split("\t", 1); info = info.split()
        mode, oid, stage = (info[0], info[1], int(info[2])) if len(info[1]) == 40 else (info[0], info[2], 0)
        out.setdefault(path, {})[stage] = (mode, oid)
    return out


def tree(repo, name):
    return rows(git(repo, "ls-tree", "-r", "-z", name, ok=True)[1])


def tree_files(repo, name):
    out = {}
    for path, s in tree(repo, name).items():
        mode, oid = s[0]
        b = subprocess.run([opt.git, "cat-file", "blob", oid], cwd=repo, env=ENV, capture_output=True, check=True).stdout
        out[path] = ({"100644": "file", "100755": "exec", "120000": "link"}[mode], b)
    return out


def state(repo):
    p = os.path.join(repo, ".git", "MERGE_HEAD")
    return dict(files=files(repo), index=rows(git(repo, "ls-files", "-s", "-z", ok=True)[1]),
                merging=read(p) if os.path.exists(p) else None, head=git(repo, "rev-parse", "HEAD", ok=True)[1])


def make(r, repo):
    git(repo, "init", "-qb", "main", ok=True)
    for _ in range(r.randrange(3, 9)): change(r, repo)
    if r.random() < .15:
        write(room(repo, ".gitattributes"), r.choice([b"a merge=union\n", b"b.txt -merge\n", b"*.txt binary\n", b"/d/* conflict-marker-size=9\n"]))
    commit(repo, "base")
    git(repo, "branch", "topic", ok=True)
    crossed = r.random() < .3
    behind = not crossed and r.random() < .15
    for i in range(r.choice([1, 1, 2, 3]) + crossed):
        for b in ("topic",) if behind else ("topic", "main"):
            git(repo, "switch", "-q", b, ok=True)
            for _ in range(r.randrange(1, 4)): change(r, repo)
            commit(repo, f"{b} {i}")
        # Each merges the other's last commit as it was before, if that goes without conflicts.
        if crossed and i == 0 and git(repo, "merge-tree", "--write-tree", "topic", "main")[0] == 0:
            tips = {b: git(repo, "rev-parse", b, ok=True)[1].strip() for b in ("topic", "main")}
            for b, o in (("topic", "main"), ("main", "topic")):
                git(repo, "switch", "-q", b, ok=True); git(repo, "merge", "-q", "--no-edit", tips[o], ok=True)
    git(repo, "switch", "-q", "main", ok=True)


count = collections.Counter()
notes = []
bad = 0


def note(i, t): notes.append(f"round {i}: {t.strip()[:300]}")


def fail(i, what, want=None, got=None):
    global bad
    bad += 1
    print(f"round {i} (seed {opt.seed}): {what}\n  wanted: {str(want)[:600]}\n  zigit:  {str(got)[:600]}\n  in {work.path}/{i}")


def compare(i, what, want, got, keys):
    for k in keys:
        a, b = want[k], got[k]
        if a == b: continue
        if isinstance(a, dict):
            n = sorted(x for x in set(a) | set(b) if a.get(x) != b.get(x))
            a, b, k = {x: a.get(x) for x in n}, {x: b.get(x) for x in n}, f"{k} {n}"
        fail(i, f"{what}: {k}", a, b)
        return False
    return True


def one(i):
    r = random.Random(f"{opt.seed}/{i}")
    base = os.path.join(work.path, str(i)); G, Z = base + "/git", base + "/zigit"
    os.makedirs(G); make(r, G)
    committed = files(G)
    dirty = r.random() < .5
    if dirty:
        for _ in range(r.randrange(1, 3)):
            change(r, G, r.random() < .6)
            if r.random() < .3: git(G, "add", "-A", ok=True)
    git(G, "status")  # refresh the index, so that times do not matter
    shutil.copytree(G, Z, symlinks=True)
    start = state(Z); mine = start["files"]
    status = [l for l in git(Z, "status", "--porcelain", "-z", "--no-renames", "-uall", ok=True)[1].split("\0") if l]
    changed = [l[3:] for l in status]
    untracked = {l[3:] for l in status if l.startswith("??")}

    def nothing_lost(after, how, paths=changed):
        for n in paths:
            if n in mine and after["files"].get(n) != mine[n]:
                fail(i, f"{how}: uncommitted work in {n!r} is gone", mine[n], after["files"].get(n)); return False
        return True

    kind = r.choice(["merge"] * 6 + ["rebase"] * 2 + ["put away"] * 2)
    if kind == "merge": merge(i, r, G, Z, start, committed, changed, dirty, nothing_lost)
    elif kind == "rebase": rebase(i, G, Z, start, nothing_lost)
    elif changed: put_away(i, Z, start, committed, untracked, nothing_lost)


def merge(i, r, G, Z, start, committed, changed, dirty, nothing_lost):
    if len(git(Z, "merge-base", "--all", "main", "topic")[1].split()) > 1: count["merge: with several bases"] += 1
    gc, go, ge = git(G, "merge", "--no-edit", "topic"); zc, zo, ze = run(Z, zigit, "merge", "topic")
    g, z = state(G), state(Z)
    if zc and z["merging"] is None:
        if z != start: return compare(i, "refused, but changed something", start, z, start)
        if "merge bases" in ze: count["merge: several bases that conflict, refused"] += 1; return
        if gc and g["merging"] is None: count["merge: both refuse"] += 1; return
        if dirty and "would be overwritten" in ze: count["merge: zigit refuses to overwrite, git goes on"] += 1; return note(i, ze)
        return fail(i, "zigit fails", (gc, go, ge), (zc, zo, ze))
    if not nothing_lost(z, "merge"): return
    if gc and g["merging"] is None:
        if "overwritten" in ge or "not uptodate" in ge or "would lose" in ge: count["merge: git refuses, zigit goes on and loses nothing"] += 1; return note(i, ge)
        return fail(i, "git fails", (gc, go, ge), (zc, zo, ze))
    if gc != zc: return fail(i, "exit status", (gc, go, ge), (zc, zo, ze))
    if "distinct types" in go: count["merge: kinds differ, both conflict"] += 1; return
    moved = "Fast" in go or "up to date" in go
    if zc: drawn_otherwise(G, g, z)
    # A file that was staged and is not on disk any more: git can drop it from the index in a
    # fast-forward. zigit keeps what the user staged.
    for n in [n for n in changed if moved and n not in g["index"] and n not in start["files"] and start["index"].get(n) is not None and z["index"].get(n) == start["index"][n]]:
        g["index"][n] = z["index"][n]; count["merge: zigit keeps a staged file that git drops"] += 1
    if not compare(i, "merge", g, z, ["files", "index", "merging"] + ["head"] * moved): return
    if zc == 0:
        if moved: count["merge: fast-forward"] += 1; return
        if same_commit(i, G, Z, "merge"): count["merge: clean"] += 1
        return
    for k in ("content", "add/add", "modify/delete", "file/directory"):
        if f"({k})" in go: count[f"merge: conflict, {k}"] += 1
    if "binary files" in go + ge: count["merge: conflict, binary"] += 1
    if r.random() < .5:
        c = run(Z, zigit, "merge", "--abort"); z = state(Z)
        if c[0]: return fail(i, "abort", 0, c)
        # A file that the user had deleted is back, as it is in HEAD.
        for n in [n for n in z["files"] if n not in start["files"] and n in changed]:
            if z["files"][n] != committed.get(n): return fail(i, f"abort: {n!r}", committed.get(n), z["files"][n])
            del z["files"][n]; count["abort: brings a deleted file back"] += 1
        if compare(i, "abort", start, z, start): count["abort: as before the merge"] += 1
        return
    for n in [n for n, s in g["index"].items() if set(s) != {0}]:
        gone = r.random() < .3
        for repo in (G, Z):
            p = room(repo, n)
            if not gone: write(p, b"decided\n")
        git(G, "add", "-A", "--", n, ok=True)
        c = run(Z, zigit, "add", n)
        if c[0]: return fail(i, f"add {n}", 0, c)
    a, b = git(G, "commit", "--no-edit"), run(Z, zigit, "commit")
    if a[0] or b[0]: return fail(i, "commit after conflicts", a, b)
    if same_commit(i, G, Z, "settled") and compare(i, "settled", state(G), state(Z), ["files", "index", "merging"]):
        count["merge: conflict settled and committed"] += 1


def drawn_otherwise(G, g, z):
    """git and zigit do not always see the same lines as moved or kept, so the same conflict can
    have other borders. That is right as long as every line that a side added is there; then
    zigit's text is taken for git's."""
    for n, s in g["index"].items():
        a, b = g["files"].get(n), z["files"].get(n)
        if set(s) != {1, 2, 3} or z["index"].get(n) != s or None in (a, b) or a == b or a[0] != b[0]: continue
        side = [collections.Counter(subprocess.run([opt.git, "cat-file", "blob", s[k][1]], cwd=G, env=ENV, capture_output=True, check=True).stdout.splitlines()) for k in (1, 2, 3)]
        there = collections.Counter(b[1].splitlines())
        if not b"<<<<<<< HEAD" in b[1] or (side[1] - side[0]) - there or (side[2] - side[0]) - there: continue
        g["files"][n] = b
        count["merge: the same conflict with other borders"] += 1


def same_commit(i, G, Z, how):
    for q in ("HEAD^{tree}", "HEAD^1", "HEAD^2"):
        a, b = git(G, "rev-parse", q, ok=True)[1], git(Z, "rev-parse", q)[1]
        if a != b: fail(i, f"{how}: {q}", a, b); return False
    return True


def rebase(i, G, Z, start, nothing_lost):
    merges = git(Z, "log", "--merges", "--format=%h", "topic..main", ok=True)[1]
    gc, go, ge = git(G, "rebase", "topic"); zc, zo, ze = run(Z, zigit, "rebase", "topic"); z = state(Z)
    if zc and gc == 0 and "previously applied" in ge:
        if compare(i, "rebase refused, but changed something", start, z, start): count["rebase: git skips what is applied, zigit refuses"] += 1
        return
    if zc:
        if not compare(i, "rebase refused, but changed something", start, z, start): return
        count["rebase: both refuse or conflict" if gc else "rebase: only zigit refuses, over merges"] += 1
        if gc == 0 and not merges: fail(i, "rebase", go + ge, zo + ze)
        return
    if not nothing_lost(z, "rebase"): return
    if merges: count["rebase: of merges, not compared"] += 1; return
    if gc: return fail(i, "git does not rebase", (go, ge), (zo, ze))
    if not compare(i, "rebase", state(G), z, ["files", "index"]): return
    if "previously applied" in ge: count["rebase: git skips what is applied, the same files"] += 1; return
    a, b = (git(x, "log", "--format=%T %an %ae %at %cn %s", "HEAD", ok=True)[1] for x in (G, Z))
    if a != b: return fail(i, "rebased commits", a, b)
    count["rebase: the same commits"] += 1


def put_away(i, Z, start, committed, untracked, nothing_lost):
    """zigit's own stash. What it has to give is worked out from commits and trees."""
    zc, zo, ze = run(Z, zigit, "stash", "push"); z = state(Z)
    if "No local changes" in zo:
        if compare(i, "nothing to put away, but changed something", start, z, start): count["stash: nothing to put away"] += 1
        return
    if zc:
        if "overwritten" not in ze: return fail(i, "stash push", 0, (zc, zo, ze))
        if compare(i, "stash push refused, but changed something", start, z, start): count["stash: refuses to overwrite"] += 1; note(i, ze)
        return
    want = {n: v for n, v in committed.items()}
    want.update({n: start["files"][n] for n in untracked if n in start["files"]})
    if not compare(i, "stash push", dict(files=want, index=tree(Z, "HEAD")), z, ["files", "index"]): return

    # Another commit to get it back on. Untracked files can be in the way of that.
    if git(Z, "switch", "-q", "topic")[0]: count["stash: put away, no way to another commit"] += 1; return
    before = state(Z)
    kept = read(os.path.join(Z, ".git", "zigit-stash-list")).decode().split()[0]
    parent = git(Z, "rev-parse", f"{kept}^1", ok=True)[1].strip()
    zc, zo, ze = run(Z, zigit, "stash", "pop"); z = state(Z)
    if zc and "overwritten" in ze:
        if compare(i, "stash pop refused, but changed something", before, z, before): count["stash: pop refused"] += 1; note(i, ze)
        return
    if not nothing_lost(z, "stash pop", untracked): return
    mc, out, me = git(Z, "merge-tree", "--write-tree", "-z", f"--merge-base={parent}", "topic", kept)
    if mc not in (0, 1): return fail(i, "merge-tree", (mc, out, me))
    if "distinct types" in out: count["stash: kinds differ"] += 1; return
    if mc != zc: return fail(i, "stash pop", (mc, out), (zc, zo, ze))
    name, rest = out.split("\0", 1)
    want = tree_files(Z, name)
    want.update({n: start["files"][n] for n in untracked if n in start["files"]})
    # merge-tree names the sides by what it was given.
    got = {n.replace("~Updated upstream", "~topic").replace("~Stashed changes", f"~{kept}"):
           (k, b.replace(b"<< Updated upstream\n", b"<< topic\n").replace(b">> Stashed changes\n", f">> {kept}\n".encode())
            .replace(b"<< Updated upstream\r\n", b"<< topic\r\n").replace(b">> Stashed changes\r\n", f">> {kept}\r\n".encode()))
           for n, (k, b) in z["files"].items()}
    if not compare(i, "stash pop", dict(files=want), dict(files=got), ["files"]): return
    if zc == 0:
        # Left unstaged, except for files that are new.
        idx = tree(Z, "topic"); idx.update({n: s for n, s in tree(Z, name).items() if n not in idx})
        if compare(i, "stash pop", dict(index=idx), z, ["index"]): count["stash: got back"] += 1
        return
    sides = rows(rest.split("\0\0")[0])
    got = {n.replace("~Updated upstream", "~topic").replace("~Stashed changes", f"~{kept}"): s for n, s in z["index"].items() if set(s) != {0}}
    if compare(i, "stash pop", dict(sides=sides), dict(sides=got), ["sides"]): count["stash: got back with conflicts"] += 1


def by_hand():
    """What random rounds meet too rarely."""
    def new(name, base):
        d = os.path.join(work.path, name); os.makedirs(d); git(d, "init", "-qb", "main", ok=True)
        write(d + "/f", base); commit(d, "base"); git(d, "branch", "topic", ok=True)
        return d

    def on(d, branch, content):
        git(d, "switch", "-q", branch, ok=True); write(d + "/f", content); commit(d, branch)

    def want(name, ok, got):
        if ok: count[f"by hand: {name}"] += 1
        else: fail("by hand", name, None, got)

    lines = [f"{n}\n".encode() for n in range(20)]
    def but(**k): return b"".join(k.get(f"l{n}", l) for n, l in enumerate(lines))

    # Two bases that say different things. Each branch settled the conflict its own way.
    d = new("crossed", but())
    on(d, "topic", but(l3=b"three\n")); on(d, "main", but(l3=b"drei\n"))
    tips = {b: git(d, "rev-parse", b, ok=True)[1].strip() for b in ("topic", "main")}
    for b, o in (("topic", "main"), ("main", "topic")):
        git(d, "switch", "-q", b, ok=True); git(d, "merge", "--no-edit", tips[o])
        write(d + "/f", but(l3=b"settled\n")); commit(d, "settled on " + b)
    before = state(d); c = run(d, zigit, "merge", "topic")
    want("bases that conflict are refused", c[0] == 1 and "merge bases" in c[2] and state(d) == before, c)

    # Each program finishes what the other began.
    for begin, end in ((opt.git, zigit), (zigit, opt.git)):
        d = new("begun-by-" + os.path.basename(begin), b"a\nb\nc\n")
        on(d, "topic", b"a\nT\nc\n"); on(d, "main", b"a\nM\nc\n")
        a = run(d, begin, "merge", "topic"); early = run(d, zigit, "commit", "-m", "too early")
        write(d + "/f", b"a\nboth\nc\n")
        x = run(d, end, "add", "f"); y = run(d, end, "commit", *(["--no-edit"] if end == opt.git else []))
        s = state(d); ps = git(d, "rev-list", "--parents", "-1", "HEAD", ok=True)[1].split()
        want(f"{os.path.basename(begin)} begins, {os.path.basename(end)} ends", a[0] == 1 and early[0] == 1 and x[0] == y[0] == 0
             and len(ps) == 3 and s["merging"] is None and not git(d, "status", "--porcelain")[1] and git(d, "fsck")[0] == 0, (a, early, x, y, ps))

    # Nothing else can start while a merge waits, and nothing changes by trying.
    d = new("waiting", b"a\nb\nc\n"); on(d, "topic", b"a\nT\nc\n"); on(d, "main", b"a\nM\nc\n")
    run(d, zigit, "merge", "topic"); before = state(d)
    for args in (["switch", "topic"], ["merge", "topic"], ["rebase", "topic"], ["stash", "push"], ["write-tree"], ["commit", "-m", "x"]):
        c = run(d, zigit, *args)
        want("refused while a merge waits: " + args[0], c[0] != 0 and state(d) == before, c)

    # zigit's prune keeps what is put away and what is staged.
    d = new("pruned", b"a\n"); write(d + "/f", b"work\n"); a = run(d, zigit, "stash", "push")
    write(d + "/new", b"staged\n"); run(d, zigit, "add", "new", ok=True); b = run(d, zigit, "prune")
    c = run(d, zigit, "stash", "pop")
    want("prune keeps what is not committed", a[0] == b[0] == c[0] == 0 and read(d + "/f") == b"work\n"
         and git(d, "show", ":new")[1] == "staged\n", (a, b, c))


need_git_without_renames(opt.git, work, dict(ENV, GIT_AUTHOR_DATE=str(clock), GIT_COMMITTER_DATE=str(clock)))
by_hand()
n = 0
for n in range(1, opt.rounds + 1):
    one(n)
    if bad > 12: break
for k, v in sorted(count.items()): print(f"{v:6}  {k}")
for t in notes[:6]: print("note:", t)
print(f"{bad} differences in {n} rounds")
if bad: print(f"kept in {work.path}")
else: work.done()
sys.exit(bad > 0)
