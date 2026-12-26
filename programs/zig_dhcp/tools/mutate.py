#!/usr/bin/env python3
"""Break one rule at a time and record which tests turn red.

    python3 -I tools/mutate.py <zig> <scratch dir> [id ...]

Each mutation of tools/mutations.py replaces one snippet, which must occur once, in a copy under
the scratch dir. Half as many run at a time as there are cores. Prints the table of MUTATIONS.md;
exit 1 when one survived or did not compile.
"""
import concurrent.futures as cf
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("mutations", os.path.join(HERE, "tools/mutations.py"))
module = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(module)
zig, scratch, only = os.path.abspath(os.path.expanduser(sys.argv[1])), os.path.abspath(sys.argv[2]), set(sys.argv[3:])
local, counter, lock = threading.local(), iter(range(100)), threading.Lock()


def slot():
    if not hasattr(local, "dir"):
        with lock:
            n = next(counter)
            local.dir = os.path.join(scratch, f"w{n}", "programs", "zig_dhcp")
            local.cache = os.path.join(scratch, f"cache{n}")
        shutil.rmtree(local.dir, ignore_errors=True)
        shutil.copytree(HERE, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        for name in ("zig_toml", "zig_ipv6"):
            shutil.copytree(os.path.join(HERE, "..", name), os.path.join(local.dir, "..", name), dirs_exist_ok=True, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    return local.dir


def run(m):
    ident, name, what, old, new = m
    d = slot()
    source = open(os.path.join(HERE, "src", name)).read()
    if source.count(old) != 1:
        return m, "BAD SNIPPET", [f"occurs {source.count(old)} times"]
    path = os.path.join(d, "src", name)
    try:
        with open(path, "w") as f:
            f.write(source.replace(old, new))
        p = subprocess.run([zig, "build", "suite", "-j1", "--cache-dir", local.cache], cwd=d, capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return m, "red", ["(hung)"]
    finally:
        with open(path, "w") as f:
            f.write(source)
    if p.returncode == 0:
        return m, "SURVIVED", []
    red = sorted(set(re.findall(r"error: '\w+\.test\.(.+?)' (?:failed|terminated|leaked)", p.stderr)))
    return m, ("red" if red else "DOES NOT COMPILE"), red or [p.stderr[:400]]


for m in module.MUTATIONS:
    assert len(m) == 5 and open(os.path.join(HERE, "src", m[1])).read().count(m[3]) == 1, m[0]
chosen = [m for m in module.MUTATIONS if not only or m[0] in only]
bad = 0
with cf.ThreadPoolExecutor(max(1, (os.cpu_count() or 2) // 2)) as pool:
    for (ident, name, what, _, _), result, red in pool.map(run, chosen):
        bad += result != "red"
        more = f"; and {len(red) - 2} more" if len(red) > 2 else ""
        print(f"| `{ident}`: {what} | `{name}` | {result} | {'; '.join(red[:2])}{more} |", flush=True)
print(f"{len(chosen)} mutations, {len(chosen) - bad} red", file=sys.stderr)
sys.exit(bad != 0)
