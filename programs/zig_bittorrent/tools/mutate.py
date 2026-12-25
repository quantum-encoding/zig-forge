#!/usr/bin/env python3
"""Break one rule at a time, run the tests, record what turned red.

    WORKERS=2 python3 -I tools/mutate.py ZIG WORKDIR [mutation-id ...]

Each mutation of tools/mutations.txt replaces one snippet, which must occur exactly once, in a copy
of the source below WORKDIR. One that does not compile is a mistake in the list, not a catch.
Prints a Markdown table; exit 1 if any mutant survived or did not compile.
"""
import concurrent.futures
import os
import queue
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = int(os.environ.get("WORKERS", "2"))


def table():
    with open(os.path.join(HERE, "tools", "mutations.txt"), encoding="utf-8") as f:
        text = f.read()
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
        for d in ("zig_bittorrent", "zig_noise", "http_sentinel", "zig_inflate"):
            if os.path.isdir(os.path.join(HERE, "..", d)):
                shutil.copytree(os.path.join(HERE, "..", d), os.path.join(top, d), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
        slots.put(os.path.join(top, "zig_bittorrent"))

    def one(m):
        name, file, what, old, new = m
        with open(os.path.join(HERE, "src", file), encoding="utf-8") as f:
            source = f.read()
        if source.count(old) != 1:
            return name, file, what, f"INVALID: found {source.count(old)} times", []
        tree = slots.get()
        path = os.path.join(tree, "src", file)
        # A cache for each copy: they would wait for one another's locks.
        env = {**os.environ, "ZIG_GLOBAL_CACHE_DIR": os.path.join(tree, "..", "cache")}
        try:
            with open(path, "w", encoding="utf-8") as f:
                f.write(source.replace(old, new))
            try:
                p = subprocess.run([zig, "build", "suite", "-j2", "-Drounds=40"], cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240, env=env)
                out = p.stdout.decode(errors="replace")
            except subprocess.TimeoutExpired:
                return name, file, what, "red", ["(no end)"]
            if re.search(r"\d+ compilation errors", out):
                return name, file, what, "INVALID: does not compile", []
            red = sorted(set(re.findall(r"\w+\.test\.(.+?)' (?:failed|leaked|terminated|crashed|timed)", out)))
            if p.returncode and not red:
                return name, file, what, "INVALID: no test failed, the build did", []
            with open(os.path.join(work, name + ".log"), "w", encoding="utf-8") as f:
                f.write(out)
            return name, file, what, "red" if red else "SURVIVED", red
        finally:
            with open(path, "w", encoding="utf-8") as f:
                f.write(source)
            slots.put(tree)

    # Unchanged it has to pass, or red means nothing.
    probe = one(("unchanged", "root.zig", "", "pub const limits", "pub const limits"))
    if probe[3] != "SURVIVED":
        sys.exit(f"the unchanged source fails: {probe}")
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for name, file, what, result, red in pool.map(one, rows):
            bad += result != "red"
            shown = "; ".join(red[:3]) + (f"; and {len(red) - 3} more" if len(red) > 3 else "")
            print(f"| `{name}`: {what} | `src/{file}` | {result} | {len(red)}: {shown} |", flush=True)
    print(f"\n{len(rows)} mutations, {len(rows) - bad} red")
    return 1 if bad else 0


sys.exit(main())
