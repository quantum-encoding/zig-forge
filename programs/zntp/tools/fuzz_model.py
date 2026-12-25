#!/usr/bin/env python3
"""zntp's decisions against chronyd's, against another reading of RFC 8915, and against the truth.

    zig build fuzz-probe -Doptimize=ReleaseSafe
    python3 -I tools/fuzz_model.py <zig-out/bin> [seconds] [seed] [chronyd]

Four parts at the same time:
  select   random sets of clocks: chronyd (-Q, never touching this machine's clock) and zntp must
           agree on whether there is a majority and on the time. Only with a chronyd.
  ke       key establishment answers built from records, most of them with something wrong.
  network  simulated networks in which fewer than half of the servers lie, vanish or refuse.
  session  protected answers in and out of order, from a server written in the helper.
"""
import concurrent.futures as cf
import os
import random
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1])
SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 50
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else random.randrange(1 << 32)
CHRONYD = os.path.abspath(sys.argv[4]) if len(sys.argv) > 4 else None
END = time.time() + SECONDS


class Probe:
    def __init__(self):
        self.p = subprocess.Popen([f"{BIN}/fuzz-probe"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def ask(self, line):
        self.p.stdin.write(line + "\n")
        self.p.stdin.flush()
        answer = self.p.stdout.readline().rstrip("\n")
        if not answer:
            raise SystemExit(f"FAIL the helper ended at: {line[:3000]}")
        return answer


# -- selection --

def clocks(rng):
    """Clocks around a few times. Nothing whose intervals nearly touch: chronyd adds a little to them."""
    while True:
        centres = [rng.choice([0, rng.uniform(-3, 3), rng.uniform(-3000, 3000)]) for _ in range(rng.randrange(1, 4))]
        spread = rng.choice([0.001, 0.001, 0.05])
        out = []
        for _ in range(rng.randrange(1, 9)):
            distance = rng.choice([0.05, 0.05, 0.2, 0.5])
            out.append((round(rng.choice(centres[:1] * rng.randrange(1, 4) + centres) + rng.uniform(-spread, spread), 6), distance))
        ends = sorted(o + s * d for o, d in out for s in (-1, 1))
        near = [abs((a + sa * da) - (b + sb * db)) < 0.012 for a, da in out for b, db in out for sa, sb in ((-1, 1),)]
        if len(ends) and not any(near):
            return out


def rfc5905(need, out):
    """Section 11.2.1 by brute force: the interval of a majority with at least `need` in it, or None."""
    m = len(out)
    for wrong in range((m + 1) // 2):
        def deep(x):
            return sum(o - d <= x <= o + d for o, d in out) >= m - wrong
        low = [o - d for o, d in out if deep(o - d)]
        high = [o + d for o, d in out if deep(o + d)]
        if low and high and min(low) <= max(high):
            inside = sum(min(low) <= o <= max(high) for o, _ in out)
            if m - inside <= wrong:
                return (min(low), max(high)) if inside >= need else None
    return None


def by_chrony(need, out):
    """chronyd's rule: only clocks whose interval holds the best interval, or lies in it, count."""
    edges = sorted([(o - d, 0) for o, d in out] + [(o + d, 1) for o, d in out])
    depth = best = 0
    low = high = 0.0
    for at, end in edges:
        if end:
            if depth == best:
                high = at
            depth -= 1
        else:
            depth += 1
            if depth > best:
                best, low = depth, at
    if best <= len(out) // 2:
        return False
    return sum(o - d <= low and o + d >= high or o - d >= low and o + d <= high for o, d in out) >= need


def chrony(d, n, need, out):
    lines = [f"minsources {need}", "cmdport 0", "port 0", f"pidfile {d}/{n}.pid"]
    paths = [f"{d}/{n}-{i}" for i in range(len(out))]
    lines += [f"refclock SOCK {path} poll 0 dpoll -2 filter 4 delay {2 * dist}" for path, (_, dist) in zip(paths, out)]
    with open(f"{d}/{n}.conf", "w") as f:
        f.write("\n".join(lines) + "\n")
    p = subprocess.Popen([CHRONYD, "-Q", "-U", "-t", "12", "-f", f"{d}/{n}.conf"], stderr=subprocess.STDOUT, stdout=subprocess.PIPE, text=True)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    while p.poll() is None:
        for path, (offset, _) in zip(paths, out):
            now = time.time()
            try:
                s.sendto(struct.pack("@qi4xdiiii", int(now), int(now % 1 * 1e6), offset, 0, 0, 0, 0x534F434B), path)
            except OSError:
                pass
        time.sleep(0.1)
    log = p.stdout.read()
    m = re.search(r"System clock wrong by (-?[0-9.]+) seconds", log)
    if not m and "Timeout reached" not in log and "No suitable source" not in log:
        raise SystemExit(f"unexpected chronyd output:\n{log}")
    return float(m[1]) if m else None


def selection():
    rng = random.Random(SEED)
    probe = Probe()
    same = none = stricter = looser = 0
    with tempfile.TemporaryDirectory(prefix="zntp-fuzz-") as d, cf.ThreadPoolExecutor(48) as pool:
        n = 0
        while time.time() < END - 13:
            batch = [(rng.choice([1, 1, 2, 3]), clocks(rng)) for _ in range(48)]
            for (need, out), theirs in zip(batch, pool.map(lambda x: chrony(d, x[0], *x[1]), enumerate(batch, n))):
                ours = probe.ask(f"select {need} " + ",".join(f"{o}:{r}" for o, r in out))
                ours = None if ours == "none" else float(ours.split()[0])
                by_rfc = rfc5905(need, out)
                if (ours is not None) != (by_rfc is not None) or ours is not None and not by_rfc[0] <= ours <= by_rfc[1]:
                    raise SystemExit(f"FAIL seed {SEED}: need {need}, {out}: zntp {ours}, by the RFC's rule {by_rfc}")
                if (ours is None) == (theirs is None):
                    # They may average other clocks, with other weights: each is as good as its clocks' bounds.
                    if ours is not None and abs(ours - theirs) > 0.11 + sum(sorted(r for _, r in out)[-2:]):
                        raise SystemExit(f"FAIL seed {SEED}: need {need}, {out}: chronyd {theirs}, zntp {ours}")
                    same += 1
                    none += ours is None
                elif (theirs is not None) == by_chrony(need, out):
                    stricter += ours is None
                    looser += theirs is None
                else:
                    raise SystemExit(f"FAIL seed {SEED}: need {need}, {out}: chronyd {theirs}, zntp {ours}, and not by the rules")
            n += len(batch)
    return f"select: {same} sets of clocks judged as chronyd does, {none} of them without a majority; {stricter} have a majority only by chronyd's rule, {looser} only by the RFC's"


# -- key establishment --

def record(kind, body, critical=True):
    return struct.pack(">HH", kind | critical << 15, len(body)) + body


def understand(b):
    """What RFC 8915 section 4 makes of an answer to a request for NTPv4 with AEAD 15: None for refusal."""
    seen = {}
    cookies = []
    at = 0
    while True:
        if len(b) - at < 4:
            return None
        kind, size = struct.unpack_from(">HH", b, at)
        critical, kind = kind >> 15, kind & 0x7FFF
        body = b[at + 4:at + 4 + size]
        at += 4 + size
        if len(body) < size:
            return None
        if kind == 0:  # 4.1.1: exactly one, last, critical, no body
            if not critical or size or at != len(b):
                return None
            break
        if kind == 5:  # zntp keeps eight, and those that fit an extension field as they are
            if len(cookies) < 8 and 12 <= size <= 256 and size % 4 == 0:
                cookies.append(body.hex())
        elif kind in (1, 4, 6, 7):
            if kind in seen or kind == 1 and not critical:
                return None
            seen[kind] = body
        elif kind in (2, 3) or critical:
            return None
    if seen.get(1) != b"\0\0" or seen.get(4) != b"\0\x0f" or not cookies:
        return None
    if 7 in seen and (len(seen[7]) != 2 or seen[7] == b"\0\0"):
        return None
    if 6 in seen and not re.fullmatch(rb"(?!-)[A-Za-z0-9.:_-]{1,253}", seen[6]):
        return None
    port = struct.unpack(">H", seen[7])[0] if 7 in seen else 0
    return " ".join([f"ok port={port} server={seen[6].decode() if 6 in seen else '-'}", *cookies])


def establishment():
    rng = random.Random(SEED)
    probe = Probe()
    count = taken = 0
    while time.time() < END:
        for _ in range(500):
            parts = [record(1, b"\0\0"), record(4, b"\0\x0f", rng.random() < 0.5)]
            parts += [record(5, rng.randbytes(rng.choice([100, 100, 100, 12, 8, 256, 260, 101])), rng.random() < 0.1) for _ in range(rng.randrange(10))]
            if rng.random() < 0.4:
                parts.append(record(6, rng.choice([b"time.example", b"::1", b"192.0.2.1", b"", b"-a", b"a b", b"x" * 253, b"x" * 254, b"a\0"]), rng.random() < 0.5))
            if rng.random() < 0.4:
                parts.append(record(7, rng.choice([b"\0\x7b", b"\x10\0", b"\0\0", b"\0", b"\0\0\0"]), rng.random() < 0.5))
            if rng.random() < 0.3:
                parts.append(record(rng.choice([2, 3, 8, 9, 1024, 0x4000, 0x7FFF]), rng.randbytes(rng.randrange(9)), rng.random() < 0.4))
            if rng.random() < 0.3:
                parts[rng.randrange(2)] = record(rng.choice([1, 4]), rng.choice([b"", b"\0\x0f", b"\0\0", b"\0\0\0\x0f", b"\0\x1e"]), rng.random() < 0.8)
            if rng.random() < 0.15:
                parts.append(rng.choice(parts))
            rng.shuffle(parts)
            parts.append(record(0, b"", rng.random() < 0.97))
            b = b"".join(parts)
            whole = understand(b)
            if rng.random() < 0.2:
                m = bytearray(b)
                for _ in range(rng.randrange(1, 4)):
                    m[rng.randrange(len(m))] = rng.randrange(256)
                b = bytes(m)
            elif rng.random() < 0.1:
                b = b[:rng.randrange(len(b))]
                if whole and probe.ask("ke " + b.hex()) != "Incomplete":
                    raise SystemExit(f"FAIL seed {SEED}: a cut answer is not called incomplete: {b.hex()}")
            elif rng.random() < 0.05:
                b += rng.randbytes(rng.randrange(1, 9))
            want, got = understand(b), probe.ask("ke " + b.hex())
            if want != (got if got.startswith("ok") else None):
                raise SystemExit(f"FAIL seed {SEED}: {b.hex()}\n  want {want}\n  got  {got}")
            count += 1
            taken += want is not None
    return f"ke: {count} answers understood as in RFC 8915, {taken} of them good"


def simulated(what, at_once):
    def part():
        probe = Probe()
        n = 0
        while time.time() < END:
            if probe.ask(f"{what} {(SEED << 24) % (1 << 63) + n} {at_once}") != "ok":
                raise SystemExit(f"FAIL {what}")
            n += at_once
        return f"{what}: {n} runs"
    return part


jobs = [establishment, simulated("network", 20), simulated("session", 200)] + ([selection] if CHRONYD else [])
with cf.ThreadPoolExecutor(len(jobs)) as pool:
    for j in [pool.submit(j) for j in jobs]:
        print(j.result(), flush=True)
print(f"seed {SEED}: all agree")
