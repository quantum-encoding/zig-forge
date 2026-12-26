#!/usr/bin/env python3
"""Break the code in one place at a time and see whether a test notices:
mutate.py ZIG WORKDIR [JOBS [PATTERN]], with the changes of mutations.txt. WORKDIR gets a copy of
the program for each. Linux with node; `zig build wasm` first, for the worker's test."""
import concurrent.futures, os, re, shutil, subprocess, sys

zig, work = sys.argv[1:3]
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
changes = [l.rstrip("\n").split(" ==> ") for l in open(here + "/tools/mutations.txt") if l.strip() and l[0] != "#"]


def tests(name, d):
    if name.startswith("worker/"):
        return [["node", "worker/test.mjs"]]
    all_of_them = [[zig, "build", "test", "-j4", "--summary", "failures"]]
    if name == "tools/secrets.zig":
        exe = d + "/secrets"
        all_of_them += [[zig, "build-exe", "-lc", "-fllvm", "-flld", "tools/secrets.zig", "-femit-bin=" + exe], ["bash", "tools/secrets_cli.sh", exe, d + "/run"]]
    return all_of_them


def one(i):
    name, old, new = changes[i]
    d = f"{work}/{i}"
    shutil.copytree(here, d, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    os.makedirs(d + "/zig-out/bin")
    shutil.copy(here + "/zig-out/bin/quantum_vault.wasm", d + "/zig-out/bin/")
    text = open(f"{d}/{name}").read()
    assert old in text, (name, old)
    open(f"{d}/{name}", "w").write(text.replace(old, new))
    out = "SURVIVED"
    for command in tests(name, d):
        r = subprocess.run(command, cwd=d, capture_output=True, text=True)
        if r.returncode != 0:
            text = r.stdout + r.stderr
            if "compilation errors" in text:
                out = "DID NOT COMPILE"
            else:
                by = re.findall(r"error: '(?:[^']*\.test\.)?([^']+)' failed", text) + re.findall(r"^WRONG: ([^:]+)", text, re.M)
                out = "; ".join(sorted(set(by))) or ("worker/test.mjs" if command[0] == "node" else "crash")
            break
    return f"| `{name}` | `{(old + ' => ' + new.strip()).replace('|', chr(92) + '|')}` | {out} |"


chosen = [i for i, c in enumerate(changes) if pattern.search(c[0] + " " + c[1])]
with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
    lines = []
    for line in pool.map(one, chosen):
        print(line, flush=True)
        lines.append(line)
unnoticed = sum("| SURVIVED |" in l or "| DID NOT COMPILE |" in l for l in lines)
print(f"{len(lines)} mutations, {unnoticed} not noticed or not built")
