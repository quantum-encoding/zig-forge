#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record which tests turn red.

    python3 -I tools/mutate.py <zig> <work-dir> [mutation-id ...]

Run from programs/zedit. The source tree is never touched: each of two workers has a copy of
this program (and links to its siblings) under <work-dir>, outside the repository. A mutation
replaces one exact snippet, which must occur exactly once, and runs the suites it names, or all of them. One that
does not compile is reported as invalid, not as caught. Prints a Markdown table for
MUTATIONS.md; exit 1 if any mutation left the suite green or did not compile.
"""
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = 2


def limited(cmd, cwd, seconds):
    p = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         encoding="utf-8", errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=seconds)[0]
        return p.returncode, out, False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        return -1, p.communicate()[0], True


def run_suite(zig, tree, suite=("unit",)):
    rc, out, hung = limited([zig, "build", *suite, "-j1", "--cache-dir", os.path.join(tree, "cache")], tree, 300)
    if hung:
        return "red", ["(hangs)"], out
    tests = sorted(set(re.findall(r"error: '(.+?)' (?:failed|terminated|timed)", out)))
    if rc == 0:
        return "survived", [], out
    if tests:
        return "red", [t.split(".test.")[-1] for t in tests], out
    if re.search(r"terminated (?:unexpectedly )?with signal|panic:", out):
        return "red", ["(crash)"], out
    return "does not compile", [], out


def worker(zig, base, jobs, results, lock):
    n = threading.current_thread().name
    root = os.path.join(base, n, "programs")
    tree = os.path.join(root, "zedit")
    os.makedirs(root, exist_ok=True)
    for sib in ("zig_tui",):
        link = os.path.join(root, sib)
        if not os.path.lexists(link):
            os.symlink(os.path.join(os.path.dirname(HERE), sib), link)
    shutil.copytree(HERE, tree, dirs_exist_ok=True, ignore=shutil.ignore_patterns(".zig-cache", "zig-out", "__pycache__"))
    while True:
        try:
            m = jobs.get_nowait()
        except queue.Empty:
            return
        if m is None:
            verdict, tests, out = run_suite(zig, tree)
            with lock:
                results["baseline-" + n] = (verdict, tests)
            continue
        path = os.path.join(tree, m["file"])
        original = open(path, encoding="utf-8").read()
        open(path, "w", encoding="utf-8").write(original.replace(m["find"], m["replace"]))
        verdict, tests, out = run_suite(zig, tree, m.get("suites", ["unit"]))
        open(path, "w", encoding="utf-8").write(original)
        with lock:
            print(f"{m['id']}: {verdict}; {len(tests)} tests", file=sys.stderr, flush=True)
            if verdict == "does not compile":
                sys.stderr.write(out[:1500] + "\n")
            results[m["id"]] = (verdict, tests)


def main():
    zig, base = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    only = set(sys.argv[3:])
    with open(os.path.join(HERE, "tools", "mutations.json"), encoding="utf-8") as f:
        mutations = [m for m in json.load(f) if not only or m["id"] in only]
    ids = [m["id"] for m in mutations]
    if len(set(ids)) != len(ids):
        sys.exit("duplicate mutation id")
    for m in mutations:
        n = open(os.path.join(HERE, m["file"]), encoding="utf-8").read().count(m["find"])
        if n != 1:
            sys.exit(f"{m['id']}: snippet occurs {n} times in {m['file']}")
    jobs = queue.Queue()
    jobs.put(None)
    for m in mutations:
        jobs.put(m)
    results, lock = {}, threading.Lock()
    ts = [threading.Thread(target=worker, args=(zig, base, jobs, results, lock), name=f"w{i}") for i in range(WORKERS)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    for k, (v, tests) in results.items():
        if k.startswith("baseline-") and v != "survived":
            sys.exit(f"the unmutated suite is not green: {tests}")
    print("| mutation | file | result | tests red |")
    print("|---|---|---|---|")
    bad = 0
    for m in mutations:
        verdict, names = results[m["id"]]
        bad += verdict != "red"
        shown = "; ".join(names[:3]) + (f"; and {len(names) - 3} more" if len(names) > 3 else "")
        print(f"| `{m['id']}`: {m['what']} | `{m['file']}` | {'red' if verdict == 'red' else '**' + verdict + '**'} | {len(names)}: {shown} |")
    print(f"\n{len(mutations)} mutations, {len(mutations) - bad} red.")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
