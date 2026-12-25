#!/usr/bin/env python3
"""Break one rule at a time, run the suites, record what turned red.

    python3 -I tools/mutate.py ZIG WORKDIR CONFORMANCE_DIR [mutation-id ...]

Each mutation replaces one snippet, which must occur exactly once, in a copy of the source below
WORKDIR; the tree itself is not touched. Three run at a time. One that does not compile is a mistake in
the list (tools/mutations.txt), not a catch. CONFORMANCE_DIR is the WORKDIR of an earlier
tools/tuf-conformance.sh. Prints a Markdown table; exit 1 if any mutant survived or did not compile.
"""
import concurrent.futures
import os
import queue
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The later stages cost more, and only run on a mutant that the earlier ones left alive.
STAGES = [["test-anchor_tests", "test-client_tests"], ["test-power_tests", "test-fuzz"]]
WORKERS = 3

# What only a repository of many keys and roles can tell: the conformance suite judges these too.
TUF_FILES = {"tuf.zig", "keys.zig", "json.zig", "time.zig"}


def table():
    with open(os.path.join(HERE, "tools", "mutations.txt"), encoding="utf-8") as f:
        text = f.read()
    out = []
    for part in re.split(r"^=== ", text, flags=re.M)[1:]:
        head, body = part.split("\n", 1)
        name, file, what = head.split(" ", 2)
        old, new = body.split("--->\n")
        out.append((name, file, what, old.rstrip("\n"), new.rstrip("\n")))
    return out


def main():
    zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
    conformance, only = os.path.abspath(sys.argv[3]), sys.argv[4:]
    rows = [m for m in table() if not only or m[0] in only]
    slots = queue.Queue()
    for i in range(WORKERS):
        top = os.path.join(work, f"copy{i}")
        shutil.rmtree(top, ignore_errors=True)
        for d in ("zpkg", "http_sentinel", "zig_inflate"):
            shutil.copytree(os.path.join(HERE, "..", d), os.path.join(top, d), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        slots.put(os.path.join(top, "zpkg"))

    def one(m):
        name, file, what, old, new = m
        path = os.path.join(HERE, "src", file)
        with open(path, encoding="utf-8") as f:
            source = f.read()
        if source.count(old) != 1:
            return name, file, what, f"INVALID: found {source.count(old)} times", []
        tree = slots.get()
        try:
            with open(os.path.join(tree, "src", file), "w", encoding="utf-8") as f:
                f.write(source.replace(old, new))
            red, log = [], ""
            for steps in STAGES:
                p = subprocess.run([zig, "build", *steps, "-j2", "--summary", "all"], cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
                out = p.stdout.decode(errors="replace")
                log += out
                if re.search(r"\d+ compilation errors", out):
                    return name, file, what, "INVALID: does not compile", []
                red += sorted(set(re.findall(r"\w+\.test\.(.+?)' (?:failed|leaked|terminated|crashed|timed)", out)))
                if p.returncode:
                    red = red or ["(crash)"]
                    break
            with open(os.path.join(work, name + ".log"), "w", encoding="utf-8") as f:
                f.write(log)
            if not red and file in TUF_FILES:
                q = subprocess.run([zig, "build", "tuf-client", "-j2"], cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
                if q.returncode:
                    return name, file, what, "INVALID: the conformance client does not compile", []
                q = subprocess.run([f"{conformance}/venv/bin/python", "-m", "pytest", "tuf_conformance", "-q", "-rf", "--entrypoint", os.path.join(tree, "zig-out/bin/tuf-client")],
                                   cwd=f"{conformance}/suite", stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900,
                                   env={**os.environ, "PATH": os.path.join(HERE, "tools") + ":" + os.environ["PATH"]})
                failed = re.findall(r"^FAILED \S*::(\S+)", q.stdout.decode(errors="replace"), re.M)
                red += ["conformance: " + f for f in failed]
            return name, file, what, "red" if red else "SURVIVED", red
        finally:
            with open(os.path.join(tree, "src", file), "w", encoding="utf-8") as f:
                f.write(source)
            slots.put(tree)

    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for name, file, what, result, red in pool.map(one, rows):
            bad += result != "red"
            shown = "; ".join(red[:3]) + (f"; and {len(red) - 3} more" if len(red) > 3 else "")
            print(f"| `{name}`: {what} | `src/{file}` | {result} | {len(red)}: {shown} |", flush=True)
    print(f"\n{len(rows)} mutations, {len(rows) - bad} red")
    return 1 if bad else 0


sys.exit(main())
