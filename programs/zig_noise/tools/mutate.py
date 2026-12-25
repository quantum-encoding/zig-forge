#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <work-dir> [mutation-id ...]

Each mutation is applied to a fresh copy of the program under <work-dir>, so the source tree
is never touched and nothing half-mutated can be committed. JOBS of them run at a time (2 unless
set, each with -j1). A mutation that does not compile, or whose snippet is not found exactly once, is an
error of this list and not a catch. Prints the table for MUTATIONS.md; exit 1 unless every
mutation turned the suite red.
"""
import concurrent.futures
import os
import queue
import re
import shutil
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(HERE, "tools"))
from mutations import MUTATIONS  # noqa: E402


WORKERS = int(os.environ.get("JOBS", "2"))


def copy(src, dst):
    shutil.copytree(src, dst, dirs_exist_ok=True, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))


def run(zig, work, m, slot):
    d = os.path.join(work, f"worker-{slot}")
    tree = os.path.join(d, os.path.basename(HERE))
    copy(HERE, tree)
    noise = os.path.join(os.path.dirname(HERE), "zig_noise")
    if noise != HERE:  # path dependency of zig_wireguard
        copy(noise, os.path.join(d, "zig_noise"))
    if m:
        p = os.path.join(tree, m["file"])
        text = open(p, encoding="utf-8").read()
        if text.count(m["find"]) != 1:
            return m, f"snippet occurs {text.count(m['find'])} times", []
        open(p, "w", encoding="utf-8").write(text.replace(m["find"], m["replace"]))
    r = subprocess.Popen([zig, "build", "unit", "-j1", "--cache-dir", os.path.join(d, "cache")], cwd=tree,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out, _ = r.communicate(timeout=300)
    except subprocess.TimeoutExpired:
        os.killpg(r.pid, signal.SIGKILL)  # the test process too, not only `zig build`
        r.communicate()
        return m, "hung for 300 s: mend the mutation", []
    if m is None:
        return m, "green" if r.returncode == 0 else out[-3000:], []
    failed = sorted(set(re.findall(r"error: '([^\n]*?)' (?:failed|timed out|terminated|logged)", out)))
    if r.returncode == 0:
        return m, "survived", []
    if failed:
        return m, "red", [re.sub(r"^.*?\.?test\.", "", f) for f in failed]
    return m, "does not compile or crashed:\n" + out[-1500:], []


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    zig, work, only = sys.argv[1], sys.argv[2], set(sys.argv[3:])
    todo = [m for m in MUTATIONS if not only or m["id"] in only]
    slots = queue.Queue()
    for i in range(WORKERS):
        slots.put(i)

    def job(m):
        slot = slots.get()
        try:
            return run(zig, work, m, slot)
        finally:
            slots.put(slot)

    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        (_, verdict, _), *rows = pool.map(job, [None, *todo])
    if verdict != "green":
        sys.exit("the unmutated suite is not green:\n" + verdict)
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    bad = 0
    for m, verdict, names in rows:
        bad += verdict != "red"
        shown = "; ".join(names[:3]) + (f"; and {len(names) - 3} more" if len(names) > 3 else "")
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {verdict} | {len(names)}: {shown} |")
    print(f"\n{len(rows)} mutations, {len(rows) - bad} red, {bad} not", file=sys.stderr)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
