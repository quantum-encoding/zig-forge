#!/usr/bin/env python3
"""Break one rule at a time, run the tests, record what turned red.

    python3 -I tools/mutate.py <zig> [mutation-id ...]

Each mutation replaces one exact snippet (it must occur exactly once) in a private copy of this
directory, so the source tree is never touched, and two run at once. A mutation that
does not compile is a fault of the list, not a catch. The test file a mutation names runs first;
if that stays green the whole suite runs, so "tests red" lists that file's tests only. Prints a Markdown table for MUTATIONS.md;
exit 1 if any mutation left the suite green or did not compile.
"""
import concurrent.futures
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = 1 + int(os.environ.get("MUTATE_JOBS", "2"))  # one tree for the first run, the rest at work
MUTATIONS = json.load(open(os.path.join(HERE, "tools", "mutations.json"), encoding="utf-8"))


def run_suite(zig, tree, step="test"):
    p = subprocess.Popen([zig, "build", step, "-Dquick", "-j1", "--cache-dir", os.path.join(tree, ".cache")], cwd=tree,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                         start_new_session=True)
    try:
        out = p.communicate(timeout=300)[0]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, ["(hangs)"], p.communicate()[0]
    tests = sorted(set(re.findall(r"error: '(.+?)' (?:failed|terminated|leaked)", out)))
    return p.returncode, tests, out


def main():
    zig = os.path.abspath(sys.argv[1])
    only = set(sys.argv[2:])
    todo = [m for m in MUTATIONS if not only or m["id"] in only]
    for m in todo:
        n = open(os.path.join(HERE, m["file"]), encoding="utf-8").read().count(m["find"])
        if n != 1:
            sys.exit(f"{m['id']}: snippet occurs {n} times in {m['file']}")
    base = tempfile.mkdtemp(prefix="zlogd-mutate-")
    local = threading.local()
    names = iter(range(WORKERS))
    lock = threading.Lock()

    def tree():
        if not hasattr(local, "tree"):
            with lock:
                local.tree = os.path.join(base, str(next(names)))
            shutil.copytree(HERE, local.tree, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        return local.tree

    def one(m):
        t = tree()
        path = os.path.join(t, m["file"])
        original = open(path, encoding="utf-8").read()
        open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
        try:
            # The file expected to catch it first; the whole suite before calling it a survivor.
            rc, tests, out = run_suite(zig, t, m["suite"])
            if rc == 0:
                rc, tests, out = run_suite(zig, t)
        finally:
            open(path, "w", encoding="utf-8").write(original)
        if "compilation errors" in out:
            verdict = "does not compile"
        elif rc != 0 and tests:
            verdict = "red"
        else:
            verdict = "survived" if rc == 0 else "build failed"
        found = [t.split("test.")[-1] for t in tests]
        print(f"{m['id']}: {verdict}; {len(found)} tests", file=sys.stderr, flush=True)
        if verdict not in ("red", "survived"):
            sys.stderr.write(out[-1500:])
        return m, verdict, found

    try:
        rc, tests, out = run_suite(zig, tree())
        if rc != 0:
            sys.exit(f"the suite is not green before mutating\n{out[-3000:]}")
        with concurrent.futures.ThreadPoolExecutor(WORKERS - 1) as pool:
            rows = list(pool.map(one, todo))
    finally:
        shutil.rmtree(base, ignore_errors=True)
    print("| mutation | file | result | tests red |")
    print("|---|---|---|---|")
    for m, verdict, found in rows:
        shown = "; ".join(found[:3]) + (f"; and {len(found) - 3} more" if len(found) > 3 else "")
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {'red' if verdict == 'red' else f'**{verdict}**'} | {len(found)}: {shown} |")
    sys.exit(any(v != "red" for _, v, _ in rows))


main()
