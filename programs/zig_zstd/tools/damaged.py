"""Damages .zst files and compares what zstd and zzstd make of them, without looking at
the checksums: damaged.py ZSTD ZZSTD WORKDIR FILE... WORKDIR has to be new."""
import concurrent.futures as cf, os, random, subprocess, sys, zlib

ref, ours, work = sys.argv[1:4]
files = [open(f, "rb").read() for f in sys.argv[4:]]
os.mkdir(work)
r = random.Random(8878)

def make(i):
    b = bytearray(files[i % len(files)])
    for _ in range(r.choice((1, 1, 1, 2, 4))):
        at = r.randrange(4, min(len(b), r.choice((12, 30, 200, len(b))) + 5))
        k = r.randrange(5)
        if k < 2: b[at] ^= 1 << r.randrange(8)
        elif k == 2: b[at] = r.randrange(256)
        elif k == 3: b[at] = b[at] + r.choice((1, 255)) & 255
        elif r.randrange(2): del b[at:at + r.randrange(1, 5)]
        else: b[at:at] = b[at - 3:at]
    return bytes(b)

def judge(tool, name):
    p = subprocess.run([tool, "-dcq", "--no-check", "--memory=64MB", name], capture_output=True)
    return ("ok", len(p.stdout), zlib.crc32(p.stdout)) if p.returncode == 0 else ("bad",)

def one(x):
    i, b = x
    name = f"{work}/{i:04}.zst"
    with open(name, "wb") as f: f.write(b)
    return i, judge(ref, name), judge(ours, name)

good = differ = 0
with cf.ThreadPoolExecutor(8) as pool:
    for i, a, b in pool.map(one, [(i, make(i)) for i in range(6000)]):
        good += a[0] == "ok"
        if a != b:
            differ += 1
            print(f"{i:04}.zst: zstd {a}, zzstd {b}")
print(f"6000 damaged files, {good} good to zstd, {differ} judged differently")
