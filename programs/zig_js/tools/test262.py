#!/usr/bin/env python3
"""Run test262 and tally it per directory.

    python3 -I tools/test262.py <test262 dir> <worker exe> [path prefix ...] [options]

    --jobs N        worker processes (default 2)
    --stress        collect garbage at every allocation
    --sample N      every Nth file only
    --out FILE      write every result line there
    --update        rewrite the list of known failures; refused if the list would grow
    --budget SEC    start no more work after SEC seconds; the result says it is incomplete
    --intl          the tests of ECMA-402 (intl402/) in place of the others; what fails is in
                    test262/intl402.txt, each with its reason
    --report FILE   write the per-directory table as Markdown

A file counts once: it fails if any of its modes fails. Known failures live in
test262/failures.txt; a failure not listed there makes the run fail, so the list can only
shrink. Skipped features, with reasons, are in test262/skip.txt.
"""
import argparse, collections, os, queue, subprocess, sys, threading, time

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ap = argparse.ArgumentParser()
ap.add_argument("root")
ap.add_argument("worker")
ap.add_argument("prefix", nargs="*")
ap.add_argument("--jobs", type=int, default=2)
ap.add_argument("--stress", action="store_true")
ap.add_argument("--sample", type=int, default=1)
ap.add_argument("--timeout", type=float, default=30)
ap.add_argument("--budget", type=float, default=0)
ap.add_argument("--out")
ap.add_argument("--update", action="store_true")
ap.add_argument("--intl", action="store_true")
ap.add_argument("--report")
a = ap.parse_args()
a.root = os.path.abspath(a.root)

files = []
for d, _, names in os.walk(os.path.join(a.root, "test")):
    for n in names:
        if n.endswith(".js") and "_FIXTURE" not in n:
            files.append(os.path.relpath(os.path.join(d, n), os.path.join(a.root, "test")))
# staging holds tests not yet reviewed into the suite.
if a.intl:
    files = sorted(f for f in files if f.startswith("intl402/") and not f.startswith(("intl402/Temporal/", "intl402/DurationFormat/")))
else:
    files = sorted(f for f in files if not f.startswith(("intl402/", "staging/")))
if a.prefix:
    files = [f for f in files if f.startswith(tuple(a.prefix))]
files = files[:: a.sample]
if a.out and os.path.exists(a.out):
    open(a.out, "w").close()  # never leave an older run's results behind

work = queue.Queue()
start = time.time()
for i in range(0, len(files), 20):
    work.put(files[i : i + 20])
results, lock = [], threading.Lock()


def run():
    cmd = [a.worker, a.root, os.path.join(here, "test262", "skip.txt")] + (["--stress"] if a.stress else [])
    while not a.budget or time.time() - start < a.budget:
        try:
            batch = work.get_nowait()
        except queue.Empty:
            return
        while batch:
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")
            state = {"cur": None, "t": time.time()}
            err = []
            feeder = threading.Thread(target=feed, args=(p, batch), daemon=True)
            feeder.start()
            drain = threading.Thread(target=lambda: err.append(p.stderr.read()), daemon=True)
            drain.start()
            hung = []
            watch = threading.Thread(target=watchdog, args=(p, state, hung), daemon=True)
            watch.start()
            done = 0
            for line in p.stdout:
                part = line.rstrip("\n").split("\t")
                if part[0] == "START":
                    if state["cur"] is not None:
                        done += 1
                    state["cur"], state["t"] = part[1], time.time()
                elif len(part) >= 4:
                    with lock:
                        results.append(part[:4])
            p.wait()
            drain.join()
            if p.returncode == 0:
                break
            tail = [l for l in (err[0] if err else "").splitlines() if "panic" in l or "fault" in l or "worker" in l]
            what = "TIMEOUT" if hung else "CRASH " + (tail[0] if tail else "exit %s" % p.returncode)
            with lock:
                results.append(["FAIL", state["cur"] or batch[0], "-", what])
            batch = batch[done + 1 :]


def feed(p, batch):
    try:
        p.stdin.write("\n".join(batch) + "\n")
        p.stdin.close()
    except (BrokenPipeError, ValueError):
        pass


def watchdog(p, state, hung):
    limit = a.timeout * (60 if a.stress else 1)
    while p.poll() is None:
        if time.time() - state["t"] > limit:
            hung.append(True)
            p.kill()
            return
        time.sleep(0.25)


t0 = time.time()
ts = [threading.Thread(target=run) for _ in range(a.jobs)]
[t.start() for t in ts]
[t.join() for t in ts]

status = {}
for kind, path, mode, detail in results:
    old = status.get(path)
    if old is None or kind == "FAIL":
        status[path] = kind
table = collections.defaultdict(collections.Counter)
for path, kind in status.items():
    parts = path.split("/")
    table["/".join(parts[:2]) if len(parts) > 2 else parts[0]][kind] += 1
total = collections.Counter(status.values())
rows = ["| directory | pass | fail | skip |", "|---|---|---|---|"]
rows += ["| %s | %d | %d | %d |" % (d, c["PASS"], c["FAIL"], c["SKIP"]) for d, c in sorted(table.items())]
rows.append("| **total** | %d | %d | %d |" % (total["PASS"], total["FAIL"], total["SKIP"]))
if a.report:
    open(a.report, "w").write("\n".join(rows) + "\n")
if a.out:
    open(a.out, "w").write("\n".join("\t".join(r) for r in sorted(results)) + "\n")
print("files %d  pass %d  fail %d  skip %d  in %.0fs" % (len(files), total["PASS"], total["FAIL"], total["SKIP"], time.time() - t0))
if len(status) != len(files):
    print("MISSING results for %d files" % (len(files) - len(status)))

known_path = os.path.join(here, "test262", "intl402.txt" if a.intl else "failures.txt")
reasons = dict((l.rstrip("\n").split("\t") + [""])[:2] for l in open(known_path)) if os.path.exists(known_path) else None
known = None if reasons is None else set(reasons)
failed = {p for p, k in status.items() if k == "FAIL"}
if a.update:
    whole = not a.prefix and a.sample == 1 and not a.stress
    if not whole or len(status) != len(files):
        sys.exit("--update needs a complete, unsampled run")
    if known is not None and failed - known:
        sys.exit("refused: %d failures are not on the list, e.g. %s" % (len(failed - known), sorted(failed - known)[:3]))
    open(known_path, "w").write("".join(p + ("\t" + reasons[p] if (reasons or {}).get(p) else "") + "\n" for p in sorted(failed)))
elif known is not None:
    new = sorted(failed - known)
    fixed = sorted(p for p in known if status.get(p) == "PASS")
    print("new failures %d, fixed %d" % (len(new), len(fixed)))
    for p in new[:20]:
        print("  NEW", p)
    sys.exit(1 if new or len(status) != len(files) else 0)
