"""Sizes, times and memory against bsdiff, zstd --patch-from and xdelta3 on real files:
compare.py ZDELTA DIR NAME...

DIR/NAME/old and DIR/NAME/new are the files. Every result is compared with the new file, and
zdelta also applies the patch of bsdiff. Linux only, for the memory. One at a time, so that
the times mean something."""
import os, subprocess, sys, tempfile, time

exe, root, names = sys.argv[1], sys.argv[2], sys.argv[3:]

def run(*cmd):
    t = time.monotonic()
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    _, status, use = os.wait4(p.pid, 0)
    if status: sys.exit(f"failed: {' '.join(cmd)}")
    return time.monotonic() - t, use.ru_maxrss / 1024

print("| Files | With | Patch, bytes | Make, s | MiB | Apply, s | MiB |\n|---|---|---:|---:|---:|---:|---:|")
with tempfile.TemporaryDirectory() as d:
    p, o = d + "/patch", d + "/out"
    for n in names:
        old, new = f"{root}/{n}/old", f"{root}/{n}/new"
        def row(what, make, apply):
            a, b = run(*make), run(*apply)
            subprocess.run(["cmp", o, new], check=True)
            print(f"| {n} | {what} | {os.path.getsize(p):,} | {a[0]:.1f} | {a[1]:.0f} | {b[0]:.2f} | {b[1]:.0f} |", flush=True)
        row("zdelta", [exe, "diff", old, new, p], [exe, "apply", old, p, o])
        row("bsdiff 4.3", ["bsdiff", old, new, p], ["bspatch", old, o, p])
        run(exe, "apply", old, p, o)
        subprocess.run(["cmp", o, new], check=True)
        row("zstd -19 --patch-from", ["zstd", "-qf19", "--long=31", "--single-thread", "--patch-from=" + old, new, "-o", p],
            ["zstd", "-qfd", "--long=31", "--patch-from=" + old, p, "-o", o])
        row("xdelta3 -9", ["xdelta3", "-f9e", "-s", old, new, p], ["xdelta3", "-fd", "-s", old, p, o])
