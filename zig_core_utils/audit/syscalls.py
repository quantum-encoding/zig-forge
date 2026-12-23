#!/usr/bin/env python3
"""List the system calls and system files each utility uses, by tracing its cases.

  sudo audit/syscalls.py --bin DIR --out syscalls.json [--tools zcat,zls]

Runs the cases of audit/cases once with ours under strace, in the same disposable
machine and with the same safeguards as parity.py. Only what our program does is
counted: a process stops counting when it becomes another program. A call never
exercised by a case is not listed, so this is a lower bound.
"""
import argparse, json, os, re, shutil, sys
import parity

SYSTEM = re.compile(r'^/(proc|sys|etc|dev|usr/share/zoneinfo)(/|$)')


def place(f):
    """Name a system file without what belongs to one case only."""
    if f.startswith("/usr/share/zoneinfo/"):
        return "/usr/share/zoneinfo/*"
    if f.startswith(("/dev/shm/", "/dev/pts/")) or "nosuch" in f:
        return f.split("/")[1] and "/".join(f.split("/")[:3])
    return re.sub(r"/\d+", "/[pid]", f) if f.startswith("/proc/") else f


def scan(text):
    calls, files, started = {}, set(), {}
    first = None
    for l in text.splitlines():
        m = re.match(r"(\d+) +(?:<\.\.\. (\w+) resumed>|(\w+)\()(.*)", l)
        if not m:
            continue
        pid, name, rest = m[1], m[2] or m[3], m[4]
        first = first or pid
        if name in ("clone", "clone3", "fork", "vfork"):
            # A child of another program is not ours either.
            k = re.search(r"= (\d+)$", rest)
            if k and started.get(pid) == "other":
                started[k[1]] = "other"
        if started.get(pid) == "other":
            continue
        ok = not re.search(r"= -1 ", rest) and "unfinished" not in rest
        if name == "execve" and ok:
            if pid == first and pid not in started:
                started[pid] = "ours"
                continue
            started[pid] = "other"
        started.setdefault(pid, "ours")
        if m[3]:
            calls.setdefault(name, set())
        e = re.search(r"= -1 (E\w+)", rest)
        if e:
            calls.setdefault(name, set()).add(e[1])
        if m[3] in ("openat", "readlinkat", "statx", "faccessat2"):
            p = re.search(r'"((?:[^"\\]|\\.)*)"', rest)
            if p and SYSTEM.match(p[1]):
                files.add(place(p[1]))
    return calls, files


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--bin", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--tools")
    p.add_argument("--work", default=parity.WORK)
    a = p.parse_args()
    if os.geteuid() != 0 or not os.path.exists("/etc/zcu-test-vm"):
        sys.exit("syscalls.py: needs root on a disposable test machine (/etc/zcu-test-vm)")
    lock = parity.claim(a.work)  # held until the program ends
    sys.setrecursionlimit(20000)
    trace, wrap = parity.WORK + "/trace", parity.WORK + "/wrap"
    os.makedirs(wrap, exist_ok=True)
    names = a.tools.split(",") if a.tools else sorted(os.listdir(a.bin))
    result = {}
    for t in names:
        case = f"{parity.HERE}/cases/{t}.t"
        if not os.path.exists(case):
            continue
        shutil.rmtree(trace, ignore_errors=True)
        os.mkdir(trace)
        os.chmod(trace, 0o777)
        w = f"{wrap}/{t}"
        with open(w, "w") as f:
            f.write(f'#!/bin/sh\nexec strace -f -qq -s 200 -o {trace}/$$ {os.path.abspath(a.bin)}/{t} "$@"\n')
        os.chmod(w, 0o755)
        _, _, cases, _ = parity.parse(case)
        calls, files = {}, set()
        for c in cases:
            try:
                parity.once("s0", c, w, t)
            except Exception as e:
                print(f"{t}:{c['line']}: {e}", file=sys.stderr)
            for f in os.listdir(trace):
                c2, f2 = scan(open(f"{trace}/{f}", errors="replace").read())
                for k, v in c2.items():
                    calls.setdefault(k, set()).update(v)
                files |= f2
                os.unlink(f"{trace}/{f}")
        result[t] = {"syscalls": {k: sorted(v) for k, v in sorted(calls.items())}, "files": sorted(files), "cases": len(cases)}
        print(t, " ".join(sorted(calls)), "|", " ".join(sorted(files)), flush=True)
    json.dump(result, open(a.out, "w"), indent=1)


if __name__ == "__main__":
    main()
