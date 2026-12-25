"""Compares `zdelta merge` with `git merge-file` on the merges of a real repository:
compare_merge.py ZDELTA REPOSITORY SECONDS [JOBS [KEEP]]

For every merge commit and every file that both sides changed, the base, both sides and the
options below go through both programs. REPOSITORY can be random:SEED, for made-up texts. Text and exit status have to be the same. The three
files of cases that differ are written to the new directory KEEP."""
import concurrent.futures as cf, os, random, subprocess, sys, tempfile, threading, time

exe, repo, seconds = os.path.abspath(sys.argv[1]), sys.argv[2], float(sys.argv[3])
jobs = int(sys.argv[4]) if len(sys.argv) > 4 else os.cpu_count()
keep = sys.argv[5] if len(sys.argv) > 5 else None
if keep: os.mkdir(keep)
WAYS = [[], ["--diff3"], ["--zdiff3"], ["--ours"], ["--theirs"], ["--union"], ["--marker-size=3"]]
LABELS = ["-L", "ours", "-L", "base", "-L", "theirs"]

def git(*a):
    return subprocess.run(["git", "-C", repo, *a], capture_output=True, check=True).stdout

def files(tree_a, tree_b):
    out = git("diff-tree", "-r", "-z", "--no-renames", "--diff-filter=M", tree_a, tree_b).split(b"\0")
    return {out[i + 1]: out[i].split()[3].decode() for i in range(0, len(out) - 1, 2)}, {out[i + 1]: out[i].split()[2].decode() for i in range(0, len(out) - 1, 2)}

seen, lock = set(), threading.Lock()
count = dict(merges=0, files=0, conflicted=0, runs=0, differ=0, clean_differ=0)
by_way = {}
end = time.monotonic() + seconds

def check(texts):
    with tempfile.TemporaryDirectory() as d:
        paths = [d + "/ours", d + "/base", d + "/theirs"]
        for path, t in zip(paths, texts): open(path, "wb").write(t)
        bad = False
        for w in WAYS:
            r = [subprocess.run([*c, *w, "-p", "-q", *LABELS, *paths], capture_output=True) for c in (["git", "merge-file"], [exe, "merge"])]
            same = r[0].stdout == r[1].stdout and r[0].returncode == r[1].returncode
            with lock:
                count["runs"] += 1
                if not w: count["conflicted"] += 0 < r[0].returncode < 128
                if not same:
                    count["differ"] += 1
                    # Without a conflict on either side nobody would look at it.
                    count["clean_differ"] += not w and r[0].returncode == r[1].returncode == 0
                    by_way[" ".join(w) or "merge"] = by_way.get(" ".join(w) or "merge", 0) + 1
                    if keep and not bad:
                        t = f"{keep}/{len(os.listdir(keep))}"
                        os.mkdir(t)
                        for path in paths: open(t + "/" + os.path.basename(path), "wb").write(open(path, "rb").read())
                    bad = True
        with lock: count["files"] += 1

def edited(rng, base):
    out = list(base)
    for _ in range(rng.randrange(5)):
        i = rng.randrange(len(out) + 1)
        k = rng.randrange(4)
        new = [rng.choice(SMALL + ["new %d" % rng.randrange(6)]) for _ in range(rng.randrange(1, 4))]
        if k == 0: out[i:i] = new
        elif k == 1: del out[i:i + rng.randrange(1, 4)]
        else: out[i:i + rng.randrange(1, 3)] = new
    return out

SMALL = ["", "}", "\t{", "--"]

def made_up(n):
    rng = random.Random(f"{repo}:{n}")
    base = [rng.choice(SMALL) if rng.random() < 0.3 else "line %d" % i for i in range(rng.randrange(25))]
    eol = rng.choice(["\n", "\n", "\r\n"])
    def text(l): return (eol.join(l) + (eol if l and rng.random() < 0.8 else "")).encode()
    a, b = edited(rng, base), edited(rng, base)
    check([text(a), text(base), text(b)])

def one(line):
    if time.monotonic() > end: return
    p = line.split()
    if len(p) != 3: return
    try: base = git("merge-base", p[1], p[2]).split()[0].decode()
    except (subprocess.CalledProcessError, IndexError): return
    a, b0 = files(base, p[1])
    b, _ = files(base, p[2])
    with lock: count["merges"] += 1
    for name in a.keys() & b.keys():
        key = (b0[name], a[name], b[name])
        with lock:
            if a[name] == b[name] or key in seen: continue
            seen.add(key)
        check([git("cat-file", "blob", blob) for blob in (a[name], b0[name], b[name])])

if __name__ == "__main__":
    with cf.ThreadPoolExecutor(jobs) as pool:
        if repo.startswith("random:"):
            def many(k):
                n = k
                while time.monotonic() < end:
                    made_up(n)
                    n += jobs
            list(pool.map(many, range(jobs)))
        else: list(pool.map(one, git("rev-list", "--merges", "--parents", "HEAD").decode().splitlines()))
    print(count, by_way)
    sys.exit(count["differ"] != 0)
