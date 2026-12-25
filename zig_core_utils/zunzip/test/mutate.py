#!/usr/bin/env python3
"""Break one rule at a time, run the tests, record what turned red, put it back.

    python3 -I test/mutate.py ZIG MUTATIONS.json CACHE-DIR [id ...]

Run in a clean tree from a tool's directory. The JSON is a list of objects: id, what (the
rule that is broken), file, find (exactly once in the file), replace, and optionally suite:
"test" (zig build test, the default) or "anchors". A mutation that does not compile is
invalid, not caught. Prints a Markdown table. Exit 1 if any survived or was invalid.
"""
import json, os, re, subprocess, sys

zig, table, cache = os.path.abspath(sys.argv[1]), sys.argv[2], os.path.abspath(sys.argv[3])
only = sys.argv[4:]
bad = 0
print("| mutation | file | suite | result | red |\n|---|---|---|---|---|", flush=True)
for m in json.load(open(table)):
    if only and m["id"] not in only:
        continue
    text = open(m["file"]).read()
    if text.count(m["find"]) != 1:
        print(f"| {m['id']} | {m['file']} | | INVALID: found {text.count(m['find'])} times | |", flush=True)
        bad += 1
        continue
    suite = m.get("suite", "test")
    try:
        open(m["file"], "w").write(text.replace(m["find"], m["replace"]))
        p = subprocess.run([zig, "build", "-j4", "--cache-dir", cache, suite], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    finally:
        open(m["file"], "w").write(text)
    out = p.stdout.decode(errors="replace")
    red = re.findall(r"'(?:[\w]+\.)*test\.([^']+)' (?:failed|leaked|terminated|timed)", out) + re.findall(r"^FAIL (.*?)(?: [\[\({].*)?$", out, re.M)
    if re.search(r"compilation errors", out):
        result, ok = "INVALID: does not compile", False
    elif p.returncode == 0:
        result, ok = "SURVIVED", False
    else:
        result, ok = "red", True
    bad += not ok
    names = "; ".join(dict.fromkeys(red))
    print(f"| {m['id']}: {m['what']} | `{m['file']}` | {suite} | {result} | {names[:160]}{'…' if len(names) > 160 else ''} |", flush=True)
sys.exit(1 if bad else 0)
