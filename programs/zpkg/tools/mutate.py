#!/usr/bin/env python3
"""Break one rule at a time, run the suites, record what turned red.

    python3 -I tools/mutate.py ZIG WORKDIR CONFORMANCE_DIR [mutation-id ...]

Each mutation replaces one snippet, which must occur exactly once, in a copy of the source below
WORKDIR; the tree itself is not touched. WORKERS run at a time (1). One that does not compile is a mistake in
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
# "quick" is anchor, client, boot, edge, rule and room tests in one program, by the compiler's own fast backend.
STAGES = ["quick", "conformance", ["test-power_tests", "test-fuzz", "test-walk"]]
if os.environ.get("QUICK"):
    STAGES = STAGES[:1]  # who survives this needs the full run
WORKERS = int(os.environ.get("WORKERS", "1"))  # each takes two processors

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
        for d in ("zpkg", "http_sentinel", "zig_inflate"):
            shutil.copytree(os.path.join(HERE, "..", d), os.path.join(top, d), ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
        slots.put(os.path.join(top, "zpkg"))

    def one(m):
        name, file, what, old, new = m
        path = os.path.join(HERE, "src", file)
        with open(path, encoding="utf-8") as f:
            source = f.read()
        if source.count(old) != 1:
            return name, file, what, f"INVALID: found {source.count(old)} times", []
        tree = slots.get()
        # A cache for each copy: they would wait for one another's locks.
        env = {**os.environ, "ZIG_GLOBAL_CACHE_DIR": os.path.join(tree, "..", "cache"), "PATH": os.path.join(HERE, "tools") + ":" + os.environ["PATH"]}
        try:
            with open(os.path.join(tree, "src", file), "w", encoding="utf-8") as f:
                f.write(source.replace(old, new))
            red, log = [], ""
            for stage in STAGES:
                if stage == "conformance":
                    if file not in TUF_FILES:
                        continue
                    p = subprocess.run([zig, "build", "tuf-client", "-j2"], cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900, env=env)
                    if p.returncode:
                        return name, file, what, "INVALID: the conformance client does not compile", []
                    p = subprocess.run([f"{conformance}/venv/bin/python", "-m", "pytest", "tuf_conformance", "-q", "-rf", "-p", "no:cacheprovider",
                                        "--entrypoint", os.path.join(tree, "zig-out/bin/tuf-client")],
                                       cwd=f"{conformance}/suite", stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900, env=env)
                    out = p.stdout.decode(errors="replace")
                    red = ["conformance: " + f for f in re.findall(r"^FAILED \S*::(\S+)", out, re.M)]
                else:
                    command = [zig, "test", "--dep", "testdata", "-Mroot=src/quick_tests.zig", "-Mtestdata=tests/data.zig"] if stage == "quick" else [zig, "build", *stage, "-j2", "--summary", "all"]
                    p = subprocess.run(command, cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900, env=env)
                    out = p.stdout.decode(errors="replace")
                    if re.search(r"\d+ compilation errors", out) or (stage == "quick" and p.returncode and not re.search(r"^\d+/\d+ ", out, re.M)):
                        return name, file, what, "INVALID: does not compile", []
                    red = re.findall(r"^\d+/\d+ \w+\.test\.(.+?)\.\.\.(?!OK$)", out, re.M) if stage == "quick" else sorted(set(re.findall(r"\w+\.test\.(.+?)' (?:failed|leaked|terminated|crashed|timed)", out)))
                    if p.returncode and not red:
                        red = ["(crash)"]
                log += out
                if red:
                    break
            with open(os.path.join(work, name + ".log"), "w", encoding="utf-8") as f:
                f.write(log)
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
