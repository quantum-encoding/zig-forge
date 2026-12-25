"""Finds small damaged files for each check of the decoders that zstd or xz refuses too:
pick_damaged.py WHERE TOOL OUTDIR COUNT SEED FILE... WHERE is a debug build of where.zig,
TOOL the zstd or xz of the reference. What it accepts goes to OUTDIR/strict."""
import collections, concurrent.futures as cf, os, random, re, struct, subprocess, sys, zlib

where, tool, out, count, seed = sys.argv[1:6]
files = [open(f, "rb").read() for f in sys.argv[6:]]
xz = files[0][:1] == b"\xfd"
work = out + ".all"
os.mkdir(work); os.mkdir(out); os.mkdir(out + "/strict")
r = random.Random(int(seed))

def damage(b, lo, hi):
    at = r.randrange(lo, min(len(b), max(lo + 1, hi)))
    k = r.randrange(6)
    if k < 2: b[at] ^= 1 << r.randrange(8)
    elif k == 2: b[at] = r.randrange(256)
    elif k == 3: b[at] = b[at] + r.choice((1, 255)) & 255
    elif k == 4: del b[at:at + r.randrange(1, 5)]
    else: b[at:at] = bytes(r.choice((0, 1, 128, 255)) for _ in range(r.randrange(1, 4)))

def make_zstd():
    b = bytearray(r.choice(files))
    for _ in range(r.choice((1, 1, 2, 3))):
        damage(b, 4, r.choice((9, 14, 24, 60, len(b))))
    if r.randrange(3) == 0:
        # A first block that ends early, with its size made right.
        at = 5 + (not b[4] & 32) + (0, 1, 2, 4)[b[4] & 3] + ((b[4] >> 5 & 1), 2, 4, 8)[b[4] >> 6]
        if at + 3 < len(b):
            h = int.from_bytes(b[at:at + 3], "little")
            if h >> 1 & 3 == 2 and h >> 3:
                n = r.randrange(1, min(h >> 3, r.choice((4, 12, 1 << 20))) + 1)
                b = b[:at] + (n << 3 | 5).to_bytes(3, "little") + b[at + 3:at + 3 + n] + (b[-4:] if b[4] & 4 else b"")
    return bytes(b)

def make_xz():
    b = bytearray(r.choice(files))
    head = 12 + (b[12] + 1) * 4 if len(b) > 40 else 12
    k = r.randrange(5)
    index = len(b) - 12 - (struct.unpack("<I", b[-8:-4])[0] + 1) * 4
    if k == 0 and len(b) > 40:
        at = r.randrange(13, head - 4)
        b[at] = r.choice((b[at] ^ 1 << r.randrange(8), r.randrange(256), 255, 0))
        b[head - 4:head] = struct.pack("<I", zlib.crc32(b[12:head - 4]))
    elif k == 1:
        a, e, c = r.choice(((6, 8, 8), (len(b) - 8, len(b) - 2, len(b) - 12)))
        b[r.randrange(a, e)] ^= 1 << r.randrange(8)
        b[c:c + 4] = struct.pack("<I", zlib.crc32(b[a:e]))
    elif k == 2 and 12 <= index:
        b[r.randrange(index, len(b) - 16)] ^= 1 << r.randrange(8)
        b[-16:-12] = struct.pack("<I", zlib.crc32(b[index:-16]))
    else:
        damage(b, head if r.randrange(4) else 0, r.choice((head + 8, len(b))))
    return bytes(b)

def one(i):
    name = f"{work}/{i:05}"
    p = subprocess.run([where, name], capture_output=True, text=True)
    if p.returncode == 0: return i, None, False
    m = re.search(r"src/(\w+)\.zig:(\d+):\d+: 0x", p.stderr)
    e = re.search(r"error: (\w+)", p.stderr)
    if e and e[1] in ("Truncated", "WindowTooLarge", "DictionaryMissing", "MemoryLimit", "NotXz"): return i, None, False
    if xz: q = subprocess.run([tool, "-dcqq", "--memlimit=128MiB", "--ignore-check", name], capture_output=True)
    else: q = subprocess.run([tool, "-dcqq", "--no-check", "--memory=8MB"], stdin=open(name, "rb"), capture_output=True)
    return i, f"{m[1]}-{m[2]}" if m else "none", q.returncode == 0

for i in range(int(count)):
    with open(f"{work}/{i:05}", "wb") as f: f.write(make_xz() if xz else make_zstd())
found = collections.defaultdict(list)
with cf.ThreadPoolExecutor(8) as pool:
    for i, at, accepted in pool.map(one, range(int(count))):
        if at: found[at, accepted].append((os.path.getsize(f"{work}/{i:05}"), i))
for (at, accepted), l in sorted(found.items()):
    l.sort()
    keep = l[:3] + (random.Random(1).sample(l[3:60], min(3, len(l) - 3)) if len(l) > 3 else [])
    print(at, "accepted by the reference" if accepted else "refused", len(l), "smallest", l[0][0])
    if accepted: keep = keep[:1]
    for j, (_, i) in enumerate(keep):
        data = open(f"{work}/{i:05}", "rb").read()
        with open(f"{out}/{'strict/' if accepted else ''}{at}.{j}{'.xz' if xz else '.zst'}", "wb") as f: f.write(data)
