#!/usr/bin/env python3
"""Real processes that are killed again and again, for tools/judge.

    python3 -I tools/kill.py BINDIR OUTDIR SECONDS NODES SEED

Starts NODES kv-server, runs `history` against them, and meanwhile ends nodes with SIGKILL, stops them for a while
with SIGSTOP, or kills all at once. OUTDIR gets history.jsonl and the nodes' logs. At the end all must answer.
"""
import os
import random
import secrets
import signal
import subprocess
import sys
import time

bins, out, seconds, count, seed = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
chance = random.Random(seed)
os.makedirs(out)
base = 20000 + (seed * 16) % 20000
address = {i: f"127.0.0.1:{base + i}" for i in range(1, count + 1)}
for name in "peer.key", "client.key":
    with open(os.open(f"{out}/{name}", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        f.write(secrets.token_hex(32))
nodes = {}


def start(i, *more):
    args = [f"{bins}/kv-server", "--id", str(i), "--data", f"{out}/{i}", "--listen", address[i], "--peer-key", f"{out}/peer.key", "--client-key", f"{out}/client.key", *more]
    for k in address:
        if k != i:
            args += ["--peer", f"{k}={address[k]}"]
    nodes[i] = subprocess.Popen(args, stderr=open(f"{out}/{i}.log", "a"))


for i in address:
    start(i, "--init")
time.sleep(2)
with open(f"{out}/history.jsonl", "w") as f:
    work = subprocess.Popen([f"{bins}/history", str(seconds), "8", str(seed), f"{out}/client.key", *address.values()], stdout=f)
kills = stops = 0
while work.poll() is None:
    time.sleep(chance.uniform(0.1, 2.5))
    kind = chance.randrange(10)
    some = list(address) if kind == 0 else [chance.choice(list(address))]
    if kind < 7:
        for i in some:
            nodes[i].kill()
            nodes[i].wait()
            kills += 1
        time.sleep(chance.uniform(0, 1))
        for i in some:
            start(i)
    else:
        nodes[some[0]].send_signal(signal.SIGSTOP)
        time.sleep(chance.uniform(0.5, 3))
        nodes[some[0]].send_signal(signal.SIGCONT)
        stops += 1
time.sleep(3)
dead = [i for i, p in nodes.items() if p.poll() is not None]
flags = [x for a in address.values() for x in ("--node", a)]
last = subprocess.run([f"{bins}/kv-client", *flags, "--key", f"{out}/client.key", "set", "last", "1"], capture_output=True, text=True)
for p in nodes.values():
    p.terminate()
codes = [p.wait() for p in nodes.values()]
print(f"seed {seed}: {count} nodes, {kills} killed, {stops} stopped for a while, dead {dead}, last answer {last.returncode}, ends {codes}")
sys.exit(bool(dead or last.returncode or any(codes)))
