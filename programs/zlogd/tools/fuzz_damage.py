#!/usr/bin/env python3
"""Damaged logs and full disks, checked by a second reading of README.md's "File format".

    zig build -Doptimize=safe && python3 -I tools/fuzz_damage.py zig-out/bin [seconds] [seed]
    sudo python3 -I tools/fuzz_damage.py zig-out/bin [seconds] [seed] full

First form: logs that zlogd wrote are damaged (bytes, sectors, blocks, whole files; frames and
blocks of the same log put elsewhere). `zlog` must show exactly the entries `salvage` below finds,
and a zlogd started on the damaged log must keep all of them and add new ones after them.
Second form: zlogd writes to a small tmpfs that is filled up and freed at random; the log must
stay whole, and what it says was lost must be what is missing. Shares no code with the sources.
"""
import json
import os
import random
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1])
SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 50
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else random.randrange(1 << 32)
rng = random.Random(SEED)
BLOCK, HEADER, HEAD = 65536, 128, 56

TABLE = []
for n in range(256):
    c = n
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    TABLE.append(c)
checked = {}


def crc_ok(frame, at, length):
    """The checksum over the frame without the four bytes at `at`; remembered, as frames recur."""
    key = (frame, at)
    if key not in checked:
        c = 0xFFFFFFFF
        for b in frame[:at] + (frame[HEAD:HEAD + length] if at == 52 else b""):
            c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
        checked[key] = c ^ 0xFFFFFFFF == struct.unpack_from("<I", frame, at)[0]
    return checked[key]


def salvage(d):
    """(seq, message) of every entry that can still be read, by the rules of README.md."""
    out = []
    for name in sorted(n for n in os.listdir(d) if re.fullmatch("[0-9a-f]{16}\\.zlog", n)):
        data = open(f"{d}/{name}", "rb").read()
        last = 0
        for start in range(0, len(data), BLOCK):
            at, end = max(start, HEADER), min(start + BLOCK, len(data))
            while at + HEAD <= end and data[at:at + 4] == b"zRec":
                length, seq = struct.unpack_from("<IQ", data, at + 4)
                stop = at + (HEAD + length + 7) // 8 * 8
                if length > 49152 or stop > end or seq <= last or not crc_ok(data[at:stop], 52, length):
                    break
                if any(data[at + 48:at + 52]) or any(data[at + HEAD + length:stop]):
                    break
                p, f = data[at + HEAD:at + HEAD + length], 40
                message = None
                while f < length:
                    ident, name_len, value_len = struct.unpack_from("<BBI", p, f)
                    if ident == 1:
                        message = p[f + 6 + name_len:f + 6 + name_len + value_len]
                    f += 6 + name_len + value_len
                out.append((seq, message))
                last, at = seq, stop
    return out


def shown(d):
    """What `zlog` prints of the log in `d`, a stream of its parent when that has two."""
    whole = os.path.basename(d) == "user"
    p = subprocess.run([f"{BIN}/zlog", "-o", "json", "--dir", os.path.dirname(d) if whole else d], capture_output=True, timeout=30)
    assert p.returncode == 0, f"zlog: exit {p.returncode}, {p.stderr[-800:]}; seed {SEED}"
    # A message that is not UTF-8 is an array of its bytes.
    return [(int(e["seq"]), e["message"].encode() if isinstance(e["message"], str) else bytes(e["message"])) for e in map(json.loads, p.stdout.splitlines()) if not whole or e["stream"] == "user"]


user = None  # with "full": who zlogd runs as
# Where what this script sends is kept: root's messages are the system's.
LOG = "log" if os.getuid() == 0 else "log/user"


def start(d, *extra):
    r, w = os.pipe()
    p = subprocess.Popen([f"{BIN}/zlogd", "--dir", f"{d}/log", "--socket", f"{d}/s", "--kmsg", "none", "--ready-fd", str(w), "--rate", "4000000000",
                          "--burst", "4000000000", "--user-size", str(1 << 34), "--user-daily", str(1 << 40), *extra], pass_fds=(w,), stderr=subprocess.PIPE, user=user)
    os.close(w)
    ready = os.read(r, 1)
    os.close(r)
    assert ready == b"\n", f"zlogd did not start: {p.stderr.read()[-800:]}; seed {SEED}"
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    s.connect(f"{d}/s")
    return p, s


def stop(p):
    p.send_signal(signal.SIGTERM)
    assert p.wait(30) == 0, f"zlogd ended with {p.returncode}: {p.stderr.read()[-800:]}; seed {SEED}"


frames = [b"zRec" * 20]
count = 0


def message():
    """Numbered, so none is mistaken for another; some hold a real frame of this log."""
    global count
    count += 1
    body = rng.choice([b"", rng.choice(frames), b"zRec" * rng.randrange(400), bytes(rng.randrange(12000)), b"x" * rng.randrange(20000)])
    return b"%d:" % count + (b" " * rng.randrange(9) + body + b".").replace(b"\n", b"~")


def write_log(d):
    os.mkdir(d)
    p, s = start(d, "--segment-size", str(rng.choice([2, 3, 5]) * BLOCK), "--total-size", str(1 << 34))
    for _ in range(rng.randrange(5, 150)):
        s.send(message())
    stop(p)


def damage(log):
    names = sorted(n for n in os.listdir(log) if n.endswith(".zlog"))
    for _ in range(rng.choice([1, 1, 2, 5])):
        name = rng.choice(names + names[-1:] * 3)
        path = f"{log}/{name}"
        if not os.path.exists(path):
            continue
        b = bytearray(open(path, "rb").read())
        there = sorted(n for n in os.listdir(log) if n.endswith(".zlog"))
        other = open(f"{log}/{rng.choice(there)}", "rb").read()
        spots = [m.start() for m in re.finditer(b"zRec", b)] or [0]
        at = rng.choice([rng.randrange(len(b) + 1), rng.choice(spots), spots[-1], rng.randrange(0, HEADER)])
        kind = rng.randrange(10)
        if kind == 0:
            b = b[:at]
        elif kind == 1 and b:
            b[min(at, len(b) - 1)] ^= 1 << rng.randrange(8)
        elif kind == 2:
            at = at // 512 * 512
            b[at:at + 512] = rng.choice([bytes, rng.randbytes])(len(b[at:at + 512]))
        elif kind == 3:
            at = at // BLOCK * BLOCK
            b[at:at + BLOCK] = rng.choice([bytes, rng.randbytes])(len(b[at:at + BLOCK]))
        elif kind == 4:
            src = rng.randrange(len(other) // BLOCK + 1) * BLOCK
            at = at // BLOCK * BLOCK
            b[at:at + BLOCK] = other[src:src + BLOCK]
        elif kind == 5:
            src = rng.choice([m.start() for m in re.finditer(b"zRec", other)] or [0])
            piece = other[src:src + rng.choice([60, 600, 6000])]
            b[at:at + len(piece)] = piece
        elif kind == 6:
            b += rng.choice([bytes(rng.randrange(200000)), rng.randbytes(rng.randrange(3000)), b"zRec", other[HEADER:HEADER + rng.randrange(70000)]])
        elif kind == 7:
            # A longer file than any the sizes given allow, and mostly a hole.
            b += bytes(BLOCK - len(b) % BLOCK) + bytes(BLOCK * rng.randrange(20)) + other[HEADER:]
        elif kind == 8:
            os.rename(path, f"{log}/{rng.choice([0, rng.randrange(1 << 64), int(name[:16], 16) + 1]):016x}.zlog")
            continue
        else:
            b[8 if at % 7 else 16:at % HEADER] = b""
            if struct.unpack_from("<I", bytes(b[8:12]).ljust(4, b"\0"))[0] == 1:
                b[8:12] = b"\0\0\0\0"
        with open(path, "wb") as f:
            f.write(b)


def damaged(tmp):
    runs = kept = 0
    end = time.time() + SECONDS
    while time.time() < end:
        write_log(f"{tmp}/base")
        whole = salvage(f"{tmp}/base/{LOG}")
        assert whole == shown(f"{tmp}/base/{LOG}"), f"an undamaged log is read differently; seed {SEED}"
        for name in ["0000000000000001.zlog"]:
            data = open(f"{tmp}/base/{LOG}/{name}", "rb").read()
            frames[:] = [data[m.start():m.start() + 400] for m in re.finditer(b"zRec", data)][:20]
        for _ in range(12):
            runs += 1
            shutil.copytree(f"{tmp}/base/log", f"{tmp}/x/log")
            damage(f"{tmp}/x/{LOG}")
            before = salvage(f"{tmp}/x/{LOG}")
            real = set(whole)
            assert all(e in real for e in before), f"the damage made an entry; seed {SEED}, run {runs}"
            got = shown(f"{tmp}/x/{LOG}")
            assert got == before, f"zlog shows {len(got)} entries, {len(before)} are there; seed {SEED}, run {runs}"
            p, s = start(f"{tmp}/x", "--segment-size", str(2 * BLOCK), "--total-size", str(1 << 34))
            new = [message() for _ in range(rng.randrange(12))]
            for m in new:
                s.send(m)
            stop(p)
            after = salvage(f"{tmp}/x/{LOG}")
            assert after[:len(before)] == before, f"entries are gone after a restart; seed {SEED}, run {runs}"
            assert [m for _, m in after[len(before):] if m in set(new)] == new, f"new entries are missing; seed {SEED}, run {runs}"
            assert shown(f"{tmp}/x/{LOG}") == after, f"read differently after a restart; seed {SEED}, run {runs}"
            kept += len(before)
            shutil.rmtree(f"{tmp}/x")
        shutil.rmtree(f"{tmp}/base")
    print(f"seed {SEED}: {runs} damaged logs, {kept} entries read from them and kept")


def full(tmp, seconds):
    got.clear()
    subprocess.run(["mount", "-t", "tmpfs", "-o", "size=3m", "zlogd-fuzz", tmp], check=True)
    os.chown(tmp, user, -1)
    try:
        p, s = start(tmp, "--segment-size", str(4 * BLOCK), "--total-size", str(1 << 34))
        sent = []
        end = time.time() + seconds
        fills = 0
        while time.time() < end:
            size = rng.randrange(3 << 20)
            with open(f"{tmp}/ballast", "wb", buffering=0) as f:
                try:
                    while size > 0:
                        size -= f.write(bytes(min(size, 4096)))
                except OSError:
                    fills += 1
            for _ in range(rng.randrange(60)):
                m = message()
                s.send(m)
                sent.append(m)
            time.sleep(rng.random() / 20)
            os.unlink(f"{tmp}/ballast")
            # Keep the log itself from being what fills it: the oldest file goes, as an administrator would have it.
            names = sorted(os.listdir(f"{tmp}/log"))
            for old in [n for n in names if n.endswith(".zlog")][:-3]:
                stop(p)
                got.extend(salvage_one(f"{tmp}/log", old))
                os.unlink(f"{tmp}/log/{old}")
                p, s = start(tmp, "--segment-size", str(4 * BLOCK), "--total-size", str(1 << 34))
        time.sleep(3)
        stop(p)
        got.extend(salvage(f"{tmp}/log"))
        places = {m: i for i, m in enumerate(sent)}
        real = [m for _, m in got if m in places]
        lost = sum(int(x[1]) for _, m in got if (x := re.fullmatch(rb"(\d+) messages were lost: writing to the log failed", m)))
        order = [places[m] for m in real]
        assert order == sorted(set(order)), f"entries twice or out of order; seed {SEED}"
        assert [n for n, _ in got] == list(range(1, len(got) + 1)), f"numbers are missing; seed {SEED}"
        assert len(real) + lost == len(sent), f"{len(sent)} sent, {len(real)} there, {lost} said to be lost; seed {SEED}"
        v = subprocess.run([f"{BIN}/zlog", "verify", "--dir", f"{tmp}/log"], capture_output=True, text=True)
        assert v.returncode == 0, v.stdout
        return fills, len(sent), len(real), lost
    finally:
        subprocess.run(["umount", "-l", tmp], check=True)


got = []


def salvage_one(d, name):
    with tempfile.TemporaryDirectory() as t:
        shutil.copy(f"{d}/{name}", t)
        return salvage(t)


with tempfile.TemporaryDirectory(prefix="zlogd-damage-") as tmp:
    if "full" in sys.argv[4:]:
        os.chmod(tmp, 0o755)
        user = 65534
        stop_at = time.time() + SECONDS
        total = [0] * 4
        while (left := stop_at - time.time()) > 0:
            total = [a + b for a, b in zip(total, full(tmp, min(left, 60)))]
        print("seed {}: disk full {} times, {} sent, {} there, {} reported lost".format(SEED, *total))
    else:
        damaged(tmp)
