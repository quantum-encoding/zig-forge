#!/usr/bin/env python3
"""The order in which `zlog` prints the two logs, against the order in which things happened.

    zig build -Doptimize=safe && python3 -I tools/fuzz_merge.py zig-out/bin [seconds] [seed]

Writes logs from README.md's "File format" alone: entries of several boots, some with a wrong
clock, each in the system's log or the users'. `zlog` must print all of them in the order they were
made, and with -n the last ones. Shares no code with the sources.
"""
import json
import os
import random
import struct
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1])
SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 50
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else random.randrange(1 << 32)
rng = random.Random(SEED)
BLOCK = 65536
SEC = 10**9

TABLE = []
for n in range(256):
    c = n
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    TABLE.append(c)


def crc32c(data):
    c = 0xFFFFFFFF
    for b in data:
        c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    return struct.pack("<I", c ^ 0xFFFFFFFF)


class Writer:
    def __init__(self, d):
        self.d, self.seq, self.number, self.data = d, 0, 0, None
        os.mkdir(d)

    def add(self, boot, real, mono, n):
        # A small file now and then, so that there are several.
        if self.data is None or rng.random() < 0.05:
            self.close()
            self.number += 1
            h = b"ZLOGSEG\x01" + struct.pack("<IIQQq", 1, 128, self.number, self.seq + 1, real) + boot
            h = h.ljust(124, b"\0")
            self.data = bytearray(h + crc32c(h))
        text = b"%d" % n
        p = struct.pack("<qQ", real, mono) + boot + struct.pack("<BBBBHH", 6, 1, 1, 0, 1, 0) + struct.pack("<BBI", 1, 0, len(text)) + text
        self.seq += 1
        head = b"zRec" + struct.pack("<IQ", len(p), self.seq) + bytes(36)  # `zlog` prints entries whatever their chain value
        self.data += head + crc32c(head + p) + p + bytes(-len(p) % 8)

    def close(self):
        if self.data is not None:
            with open(f"{self.d}/{self.number:016x}.zlog", "wb") as f:
                f.write(self.data)


def one(d):
    """Returns the numbers of the entries in the order they were made."""
    boots = [rng.randbytes(16) for _ in range(rng.randrange(1, 6))]
    system, users = Writer(f"{d}/log"), Writer(f"{d}/log/user")
    now, n = 1_790_000_000 * SEC, 0
    order = []
    for boot in boots:
        now += rng.randrange(SEC, 10**6 * SEC)
        start = now - rng.randrange(SEC)
        wrong = rng.choice([0, 0, rng.randrange(-10**9, 10**8) * SEC])
        for i in range(rng.randrange(1, 40)):
            now += rng.choice([1, 1000, SEC, rng.randrange(1, 5000 * SEC)])
            if wrong and rng.random() < 0.05:
                wrong = 0  # the clock is set right
            n += 1
            # zlogd's own "started" is the first entry of every boot.
            (system if i == 0 or rng.random() < 0.5 else users).add(boot, now + wrong, now - start, n)
            order.append(n)
    system.close()
    users.close()
    return order


def shown(d, *args):
    p = subprocess.run([f"{BIN}/zlog", "-o", "json", "--dir", f"{d}/log", *args], capture_output=True, text=True, timeout=30)
    assert p.returncode == 0 and not p.stderr, f"zlog: exit {p.returncode}, {p.stderr[-500:]}; seed {SEED}"
    return [int(json.loads(x)["message"]) for x in p.stdout.splitlines()]


runs = total = 0
end = time.time() + SECONDS
while time.time() < end:
    with tempfile.TemporaryDirectory(prefix="zlog-merge-") as tmp:
        want = one(tmp)
        got = shown(tmp)
        assert got == want, f"order: {got}, not {want}; seed {SEED}, run {runs}"
        k = rng.randrange(len(want) + 3)
        assert shown(tmp, "-n", str(k)) == want[max(0, len(want) - k):], f"-n {k}; seed {SEED}, run {runs}"
        # Files gone from the front of the users' log leave the rest in order.
        files = sorted(x for x in os.listdir(f"{tmp}/log/user") if x.endswith(".zlog"))
        for x in files[:rng.randrange(len(files) + 1)]:
            os.unlink(f"{tmp}/log/user/{x}")
        left = shown(tmp)
        assert left == [x for x in want if x in set(left)], f"order after files are gone: {left}; seed {SEED}, run {runs}"
    runs += 1
    total += len(want)
print(f"seed {SEED}: {runs} pairs of logs, {total} entries, all in the order they were made")
