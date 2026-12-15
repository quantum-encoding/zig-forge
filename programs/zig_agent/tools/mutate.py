#!/usr/bin/env python3
"""Mutation-test the conformance anchors: for each entry of mutations.json,
apply the change, build, replay the scenarios that guard it (and run
`zig build test` when its guards name "unit"), and expect red;
restore the file whatever happens. Finally rebuild and replay everything,
which must be green.

    tools/mutate.py ZIG CACHE_DIR [ID ...]
"""
import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def build(zig, cache, prefix):
    r = subprocess.run([zig, "build", "install", "--cache-dir", cache, "--prefix", prefix],
                       cwd=ROOT, capture_output=True, text=True, timeout=900)
    return r.returncode == 0, r.stderr[-2000:]


def unit(zig, cache):
    r = subprocess.run([zig, "build", "test", "--cache-dir", cache], cwd=ROOT, capture_output=True, text=True, timeout=900)
    return r.returncode == 0


def replay(prefix, names):
    b = os.path.join(prefix, "bin")
    cmd = [os.path.join(b, "zig-agent-replay"), "--scenarios", os.path.join(ROOT, "conformance", "scenarios"),
           "--cli", os.path.join(b, "zig-agent"), "--ffi-driver", os.path.join(b, "zig-agent-ffi-driver")] + names
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=600)
    return r.returncode, r.stdout


def main():
    zig, cache = sys.argv[1], sys.argv[2]
    only = set(sys.argv[3:])
    prefix = os.path.join(cache, "out")
    muts = json.load(open(os.path.join(HERE, "mutations.json")))
    rows = []
    for m in muts:
        if only and m["id"] not in only:
            continue
        path = os.path.join(ROOT, m["file"])
        original = open(path, encoding="utf-8").read()
        n = original.count(m["old"])
        if n != 1:
            rows.append((m["id"], m["file"], "-", "site found %d times" % n))
            print("SKIP %s: site found %d times" % (m["id"], n), flush=True)
            continue
        t0 = time.time()
        print("... %s: mutate %s, build" % (m["id"], m["file"]), flush=True)
        try:
            open(path, "w", encoding="utf-8").write(original.replace(m["old"], m["new"]))
            ok, err = build(zig, cache, prefix)
            if not ok:
                verdict, detail = "killed (compile)", err.strip().splitlines()[-1] if err.strip() else ""
            else:
                scenarios = [g for g in m["guards"] if g != "unit"]
                failed = []
                if scenarios:
                    print("... %s: replay %s" % (m["id"], " ".join(scenarios)), flush=True)
                    code, out = replay(prefix, scenarios)
                    failed = [l.split()[1] for l in out.splitlines() if l.startswith("FAIL ")]
                if "unit" in m["guards"]:
                    print("... %s: zig build test" % m["id"], flush=True)
                    if not unit(zig, cache):
                        failed.append("zig build test")
                verdict = "killed" if failed else "SURVIVED"
                detail = "red: " + ", ".join(failed) if failed else "all green"
        finally:
            open(path, "w", encoding="utf-8").write(original)
        rows.append((m["id"], m["file"], " ".join(m["guards"]), "%s (%s)" % (verdict, detail)))
        print("%s %s %s (%.0fs)" % (verdict.split()[0].upper(), m["id"], detail, time.time() - t0), flush=True)
    print("... restored; rebuild and replay all", flush=True)
    ok, err = build(zig, cache, prefix)
    code, out = replay(prefix, []) if ok else (1, err)
    print(out.strip().splitlines()[-1] if out.strip() else "no output", flush=True)
    print("\n| mutation | file | guarded by | result |\n|---|---|---|---|")
    for r in rows:
        print("| `%s` | `%s` | %s | %s |" % r)
    return 0 if ok and code == 0 and all("SURVIVED" not in r[3] for r in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
