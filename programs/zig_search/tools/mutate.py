#!/usr/bin/env python3
"""Break one rule at a time (tools/mutations.txt), run the suites, print what turned red.

    python3 -I tools/mutate.py ZIG WORKDIR [mutation ...]

Works on copies below WORKDIR; WORKERS (environment, 1) at a time. Exit 1 if a mutant survived or did
not compile, which is a mistake in the list.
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
WORKERS = int(os.environ.get("WORKERS", "1"))


def table():
    text = open(os.path.join(HERE, "tools", "mutations.txt"), encoding="utf-8").read()
    for part in re.split(r"^=== ", text, flags=re.M)[1:]:
        head, body = part.split("\n", 1)
        name, file, what = head.split(" ", 2)
        old, new = body.split("--->\n")
        yield name, file, what, old.rstrip("\n"), new.rstrip("\n")


def main():
    zig, work, only = sys.argv[1], os.path.abspath(sys.argv[2]), sys.argv[3:]
    rows = [m for m in table() if not only or m[0] in only]
    slots = queue.Queue()
    for i in range(WORKERS):
        top = os.path.join(work, f"copy{i}")
        for d in ("zig_search", "zig_db", "zig_shape"):
            shutil.copytree(os.path.join(HERE, "..", d), os.path.join(top, d), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
        slots.put(os.path.join(top, "zig_search"))

    def one(m):
        name, file, what, old, new = m
        source = open(os.path.join(HERE, "src", file), encoding="utf-8").read()
        if source.count(old) != 1:
            return name, file, what, f"INVALID: found {source.count(old)} times"
        top = slots.get()
        path = os.path.join(top, "src", file)
        try:
            with open(path, "w", encoding="utf-8") as f:
                f.write(source.replace(old, new))
            p = subprocess.Popen([zig, "build", "test-all", "--summary", "all"], cwd=top, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            try:
                out, _ = p.communicate(timeout=400)
            except subprocess.TimeoutExpired:
                # The test program is a grandchild.
                os.killpg(p.pid, signal.SIGKILL)
                p.communicate()
                return name, file, what, "red: does not end"
            if p.returncode == 0:
                return name, file, what, "SURVIVED"
            if "compilation errors" in out:
                return name, file, what, "INVALID: does not compile"
            red = sorted(set(re.findall(r"^error: '(?:\w+\.)*test\.(.+?)' (?:failed|terminated)", out, flags=re.M)))
            return name, file, what, "red: " + ("; ".join(red) or out[-300:].replace("\n", " "))
        finally:
            with open(path, "w", encoding="utf-8") as f:
                f.write(source)
            slots.put(top)

    print("| Mutation | File | What it breaks | Result |\n|---|---|---|---|")
    bad = 0
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for name, file, what, result in pool.map(one, rows):
            bad += not result.startswith("red")
            print(f"| {name} | `{os.path.basename(file)}` | {what} | {result} |", flush=True)
    sys.exit(1 if bad else 0)


main()
