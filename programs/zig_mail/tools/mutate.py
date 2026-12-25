#!/usr/bin/env python3
"""Break one rule at a time, run the suite, record what turned red.

    python3 -I tools/mutate.py <zig> <new work dir> [jobs [file or mutation-id ...]]

Each mutation of tools/mutations.json replaces one snippet, which must occur exactly once, in a
private copy of the programs this one is built from, and runs `zig build test
-Dtest-optimize=debug` there. Only a named failing test counts as caught, or a suite that hangs
or crashes; a mutation that does not compile is reported as invalid. Prints a Markdown table for
MUTATIONS.md; exits 1 if any mutation survived or was invalid.
"""
import json, os, queue, re, shutil, subprocess, sys, threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROGRAMS = os.path.dirname(HERE)
SKIP = shutil.ignore_patterns(".zig-cache", "zig-out")


def run(zig, box, m):
    name, what, path, find, replace = m
    # Copied without times, so that unchanged files keep their place in the cache.
    for p in ("zig_mail", "zig_tls"):
        shutil.copytree(os.path.join(PROGRAMS, p), os.path.join(box, p), ignore=SKIP, dirs_exist_ok=True)
    target = os.path.join(box, "zig_mail/src", path)
    text = open(target).read()
    if text.count(find) != 1:
        return "INVALID", "snippet occurs %d times" % text.count(find)
    open(target, "w").write(text.replace(find, replace))
    step = [zig, "build", "test", "-j2", "-Dtest-optimize=debug", "-Dfuzz-share=2", "-Dtest-freestanding=false", "--cache-dir", os.path.join(box, "cache")]
    p = subprocess.run(["timeout", "-k", "5", "240"] + step, cwd=os.path.join(box, "zig_mail"), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = p.stdout.decode("utf-8", "replace")
    if p.returncode == 124:
        return "red", "the suite hung"
    if "compilation errors" in out:
        e = re.search(r"^.*error: .*$", out, re.M)
        return "INVALID", e.group(0) if e else "does not compile"
    if p.returncode == 0:
        return "SURVIVED", ""
    names = sorted(set(re.findall(r"^error: '(.+?)' (?:failed|leaked|crashed|terminated|logged)", out, re.M)))
    names = [n.replace(".test.", ": ").replace("|", "\\|") for n in names]
    return ("red", "; ".join(names[:3]) + (" and %d more" % (len(names) - 3) if len(names) > 3 else "")) if names else ("INVALID", out.strip()[-200:].replace("\n", " "))


def main():
    zig, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    jobs, only = int(sys.argv[3]) if len(sys.argv) > 3 else 2, set(sys.argv[4:])
    os.makedirs(work)
    every = json.load(open(os.path.join(HERE, "tools/mutations.json")))
    chosen = [m for m in every if not only or m[0] in only or m[2] in only]
    todo, bad, lock = queue.Queue(), [], threading.Lock()
    for m in chosen:
        todo.put(m)
    print("| mutation | file | result | tests red |\n|---|---|---|---|", flush=True)

    def worker(i):
        while True:
            try:
                m = todo.get_nowait()
            except queue.Empty:
                return
            result, detail = run(zig, os.path.join(work, str(i)), m)
            with lock:
                if result != "red":
                    bad.append(m[0])
                print("| `%s`: %s | `%s` | %s | %s |" % (m[0], m[1], m[2], result, detail), flush=True)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(jobs)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    print("\n%d mutations, %d not caught: %s" % (len(chosen), len(bad), " ".join(bad)), file=sys.stderr)
    return 1 if bad else 0


sys.exit(main())
