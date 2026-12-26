#!/usr/bin/env python3
"""Several processes of a program that lives machine lives, each from a seed of its own: PROGRAM SECONDS PROCESSES FIRST [ARGUMENT].

One that dies or finds something stops all the others at once, is shown whole, and makes this exit 1. Lives are counted
only from processes that ended well.
"""
import re, subprocess, sys, tempfile, time

program, seconds, n, first = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
runs = []
for i in range(n):
    log = tempfile.TemporaryFile("w+")
    runs.append((first + i * 10_000_000, log, subprocess.Popen([program, str(first + i * 10_000_000), seconds, *sys.argv[5:]], stdout=log, stderr=log)))
lives, left = 0, list(runs)
while left:
    time.sleep(0.5)
    for r in list(left):
        seed, log, p = r
        if p.poll() is None:
            continue
        left.remove(r)
        log.seek(0)
        text = log.read()
        m = re.search(r"(\d+) lives from \d+, 0 bad", text)
        if p.returncode or not m:
            for _, _, q in left:
                q.kill()
            sys.exit(f"STOPPED: the process from seed {seed} ended with {p.returncode}; {lives} lives counted before\n{text[-8000:]}")
        lives += int(m[1])
print(f"{lives} lives in {n} processes, all ended well")
