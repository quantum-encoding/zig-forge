#!/usr/bin/env python3
"""Break one rule at a time, run the suites, record what turned red.

    python3 -I tools/mutate.py ZIG WORKDIR CONFORMANCE_DIR [mutation-id ...]

Each mutation replaces one snippet, which must occur exactly once, in a copy of the source below
WORKDIR; the tree itself is not touched. WORKERS run at a time (1), each program with at most 6 GiB. First the unchanged source has to pass
everything, twice. A mutation is red only if the test program ended with an error and named a test that failed. One
that does not compile is a mistake in the list (tools/mutations.txt), not a catch. `check-comment` changes a
comment only: it has to survive, or this tool sees red where nothing is. CONFORMANCE_DIR is the WORKDIR of an earlier
tools/tuf-conformance.sh. Prints a Markdown table; exit 1 if any mutant survived or did not compile.
"""
import concurrent.futures
import os
import queue
import re
import resource
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The later stages cost more, and only run on a mutant that the earlier ones left alive.
# "quick" is all of src/quick_tests.zig in one program. ReleaseSafe keeps every check.
STAGES = ["quick", "conformance", ["test-power_tests", "test-fuzz", "test-walk"]]
if os.environ.get("QUICK"):
    STAGES = STAGES[:1]  # who survives this needs the full run
WORKERS = int(os.environ.get("WORKERS", "1"))  # each takes two processors

# What only a repository of many keys and roles can tell: the conformance suite judges these too.
TUF_FILES = {"tuf.zig", "keys.zig", "json.zig", "time.zig"}


# A mutant may ask for memory without end, and take the machine with it.
MEMORY = 6 << 30
SECONDS = 900
# macOS has no such limit to set: there each program is looked at once a second.
WATCHED = sys.platform == "darwin"


def ran(command, cwd, env):
    """Exit code, or None if it had to be stopped, and output. What it started ends with it."""
    p = subprocess.Popen(command, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env, start_new_session=True,
                         preexec_fn=None if WATCHED else lambda: resource.setrlimit(resource.RLIMIT_DATA, (MEMORY, MEMORY)))
    end = time.monotonic() + SECONDS
    while True:
        try:
            out, _ = p.communicate(timeout=1 if WATCHED else SECONDS)
            return p.returncode, out.decode(errors="replace")
        except subprocess.TimeoutExpired:
            if time.monotonic() < end and not (WATCHED and held(p.pid) > MEMORY):
                continue
            os.killpg(p.pid, signal.SIGKILL)
            out, _ = p.communicate()
            return None, out.decode(errors="replace")


def held(group):
    """Bytes in memory of the largest program in the process group."""
    out = subprocess.run(["ps", "-A", "-o", "pgid=,rss="], stdout=subprocess.PIPE, check=True).stdout.decode()
    return max((int(rss) << 10 for g, rss in map(str.split, out.splitlines()) if int(g) == group), default=0)


# Changes nothing, so it has to survive.
CHECK = "check-comment"


def failed_quick(out):
    """The tests that did not end with OK or SKIP; a test may print something before that."""
    parts = re.split(r"^\d+/\d+ \w+\.test\.(.+?)\.\.\.", out, flags=re.M)
    return [name for name, said in zip(parts[1::2], parts[2::2]) if not re.search(r"(OK|SKIP)$", said, re.M)]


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

    def stages(tree, env, tuf):
        """What the suites say of the source in `tree`: a verdict, the tests that failed, and all output."""
        log = ""
        for stage in STAGES:
            if stage == "conformance":
                if not tuf:
                    continue
                code, out = ran([zig, "build", "tuf-client", "-j2"], tree, env)
                if code != 0:
                    return "INVALID: the conformance client does not compile", [], log + out
                code, out = ran([f"{conformance}/venv/bin/python", "-m", "pytest", "tuf_conformance", "-q", "-rf", "-p", "no:cacheprovider",
                                    "--entrypoint", os.path.join(tree, "zig-out/bin/tuf-client")],
                                f"{conformance}/suite", env)
                failed = ["conformance: " + f for f in re.findall(r"^FAILED \S*::(\S+)", out, re.M)]
            else:
                command = [zig, "test", "-OReleaseSafe", "--dep", "testdata", "-Mroot=src/quick_tests.zig", "-Mtestdata=tests/data.zig"] if stage == "quick" else [zig, "build", *stage, "-j2", "--summary", "all"]
                code, out = ran(command, tree, env)
                if re.search(r"\d+ compilation errors", out) or (stage == "quick" and code and not re.search(r"^\d+/\d+ ", out, re.M)):
                    return "INVALID: does not compile", [], log + out
                failed = failed_quick(out) if stage == "quick" else sorted(set(re.findall(r"\w+\.test\.(.+?)' (?:failed|leaked|terminated|crashed|timed)", out)))
            log += out
            if code is None:
                return f"UNCLEAR: stopped, after {SECONDS} s or for its memory", [], log
            if code:
                return ("red" if failed else "UNCLEAR: it failed and named no test"), failed, log
        return "SURVIVED", [], log

    def inside(tree):
        # A cache for each copy: they would wait for one another's locks.
        return {**os.environ, "ZIG_GLOBAL_CACHE_DIR": os.path.join(tree, "..", "cache"), "PATH": os.path.join(HERE, "tools") + ":" + os.environ["PATH"]}

    def unchanged(_):
        tree = slots.get()
        try:
            return stages(tree, inside(tree), any(m[1] in TUF_FILES for m in rows))
        finally:
            slots.put(tree)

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
            verdict, failed, log = stages(tree, inside(tree), file in TUF_FILES)
            with open(os.path.join(work, name + ".log"), "w", encoding="utf-8") as f:
                f.write(log)
            return name, file, what, verdict, failed
        finally:
            with open(os.path.join(tree, "src", file), "w", encoding="utf-8") as f:
                f.write(source)
            # Each mutant leaves some hundred megabytes.
            shutil.rmtree(os.path.join(tree, ".zig-cache"), ignore_errors=True)
            slots.put(tree)

    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for verdict, failed, log in pool.map(unchanged, range(2)):
            if verdict != "SURVIVED":
                print(log[-4000:])
                sys.exit(f"the unchanged source is not green: {verdict} {failed}")
    print("the unchanged source is green, twice", flush=True)

    bad = 0
    print("| mutation | file | result | tests red |\n|---|---|---|---|")
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        for name, file, what, result, red in pool.map(one, rows):
            bad += result != ("SURVIVED" if name == CHECK else "red")
            shown = "; ".join(red[:3]) + (f"; and {len(red) - 3} more" if len(red) > 3 else "")
            print(f"| `{name}`: {what} | `src/{file}` | {result} | {len(red)}: {shown} |", flush=True)
    print(f"\n{len(rows)} mutations, {len(rows) - bad} as they have to be")
    return 1 if bad else 0


sys.exit(main())
