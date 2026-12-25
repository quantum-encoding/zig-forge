#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record which tests turned red.

    python3 -I tools/mutate.py <zig> [mutation-id ...]       # from programs/zig_ipv6

Each mutation replaces one exact snippet, which must occur exactly once, in a private copy of
the program, so the working tree is never touched. Four copies run at a time, each with one
build job. A mutation that does not compile is reported as invalid, not as caught. Prints a
Markdown table for MUTATIONS.md; exit 1 if any mutation survived or was invalid.
"""
import concurrent.futures
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKERS = 4


def load():
    """tools/mutations.txt: blocks of `id | file | what`, `-old`, `+new` lines."""
    out, cur = [], None
    for line in open(os.path.join(HERE, "tools", "mutations.txt"), encoding="utf-8"):
        line = line.rstrip("\n")
        if line.startswith("#") or not line:
            continue
        if line.startswith("@ "):
            ident, path, what = (x.strip() for x in line[2:].split("|", 2))
            cur = {"id": ident, "file": path, "what": what, "find": [], "replace": []}
            out.append(cur)
        elif line[0] == "-":
            cur["find"].append(line[1:])
        elif line[0] == "+":
            cur["replace"].append(line[1:])
        else:
            sys.exit("mutations.txt: cannot read: " + line)
    ids = [m["id"] for m in out]
    assert len(ids) == len(set(ids)), "duplicate mutation id"
    return out


class Copies:
    """One private copy of the program per worker thread, kept for its build cache."""

    def __init__(self, root):
        self.root, self.local, self.n, self.lock = root, threading.local(), 0, threading.Lock()

    def get(self):
        if not hasattr(self.local, "dir"):
            with self.lock:
                self.n += 1
                d = os.path.join(self.root, "w%d" % self.n)
            shutil.copytree(HERE, d, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
            self.local.dir = d
        return self.local.dir


def run(zig, copies, m):
    d = copies.get()
    path = os.path.join(d, m["file"])
    source = open(path, encoding="utf-8").read()
    if m["id"] != "baseline":
        find, replace = "\n".join(m["find"]), "\n".join(m["replace"])
        if source.count(find) != 1:
            return m, "invalid: snippet occurs %d times" % source.count(find), []
        open(path, "w", encoding="utf-8").write(source.replace(find, replace))
    try:
        p = subprocess.run([zig, "build", "suite", "-j1", "--summary", "all"], cwd=d, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
        text = p.stdout
    except subprocess.TimeoutExpired:
        return m, "red", ["(the suite never ended)"]
    finally:
        open(path, "w", encoding="utf-8").write(source)
    if p.returncode == 0:
        return m, "green", []
    red = sorted(set(re.findall(r"error: '[a-z0-9_]+\.test\.(.+?)' (?:failed|terminated|leaked|timed)", text)))
    if not red:
        return m, "invalid: " + " / ".join(re.findall(r"error: .*", text)[:2]), []
    return m, "red", red


def main():
    zig, only = os.path.abspath(sys.argv[1]), set(sys.argv[2:])
    todo = [m for m in load() if not only or m["id"] in only]
    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    with tempfile.TemporaryDirectory(dir=os.environ.get("MUTATE_TMP")) as tmp:
        copies = Copies(tmp)
        _, state, red = run(zig, copies, {"id": "baseline", "file": "src/root.zig"})
        if state != "green":
            sys.exit("the suite is not green to begin with: %s %s" % (state, red))
        with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
            for m, state, red in pool.map(lambda m: run(zig, copies, m), todo):
                bad += state != "red"
                names = "; ".join(red[:3]) + ("; and %d more" % (len(red) - 3) if len(red) > 3 else "")
                print("| `%s`: %s | `%s` | %s | %s |" % (
                    m["id"], m["what"], m["file"], state if state == "red" else "**%s**" % state,
                    "%d: %s" % (len(red), names) if red else ""), flush=True)
    print("\n%d mutations, %d not red" % (len(todo), bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
