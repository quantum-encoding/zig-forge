#!/usr/bin/env python3
"""Build the utilities named in ship.txt for one processor into one folder.

  build-all.sh --arch x86_64|aarch64 --out DIR [-j N]     (runs this script)
  dist.py --arch ... --out DIR [-j N] [--tools zls,zcp] [--zig PATH]

DIR/bin gets one static, stripped program per utility. DIR/MANIFEST has a line for
each: name, size, libc (none or musl), and "ok" or what went wrong. DIR/SHA256SUMS
can be checked with sha256sum -c. If any utility fails to build, is not static or is
for another processor, the run names it, shows the compiler's errors, writes no
SHA256SUMS and exits with an error. DIR/log keeps each build's full output.
"""
import argparse, concurrent.futures as cf, hashlib, os, struct, subprocess, sys

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(ROOT, "audit"))
from build import elf_info  # noqa: E402


def ship_list():
    lines = open(os.path.join(ROOT, "ship.txt")).read().splitlines()
    return [l.strip() for l in lines if l.strip() and not l.startswith("#")]


def strip(d):
    """Drop symbols and debug information: all that no program header covers."""
    phoff, = struct.unpack_from("<Q", d, 32)
    phsz, phn = struct.unpack_from("<HH", d, 54)
    end = phoff + phsz * phn
    for i in range(phn):
        off, size = struct.unpack_from("<Q", d, phoff + i * phsz + 8)[0], struct.unpack_from("<Q", d, phoff + i * phsz + 32)[0]
        end = max(end, off + size)
    b = bytearray(d[:end])
    struct.pack_into("<Q", b, 40, 0)       # section header offset
    struct.pack_into("<HHH", b, 58, 64, 0, 0)  # entry size, count, name table
    return bytes(b)


def build(t, a):
    pre = os.path.join(a.out, "tmp", t)
    old = os.path.join(pre, "bin", t)
    if os.path.exists(old):
        os.unlink(old)
    p = subprocess.run([a.zig, "build", f"-Dtarget={a.arch}-linux-musl", "-Dcpu=baseline", "-Doptimize=" + a.optimize,
                        "--cache-dir", os.path.join(a.out, "cache"), "-p", pre],
                       cwd=os.path.join(ROOT, t), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = p.stdout.decode(errors="replace")
    with open(os.path.join(a.out, "log", t + ".txt"), "w") as f:
        f.write(log)
    if p.returncode:
        err = [x for x in log.splitlines() if "error:" in x and "failed command" not in x]
        return t, None, err[:8] or [f"zig exited with {p.returncode}"]
    if not os.path.exists(old):
        return t, None, [f"the build made no program named {t}"]
    i = elf_info(old)
    if not i or i["machine"] != a.arch:
        return t, None, ["not a program for " + a.arch]
    if i["interp"]:
        return t, None, ["not statically linked"]
    d = strip(open(old, "rb").read())
    dst = os.path.join(a.out, "bin", t)
    with open(dst, "wb") as f:
        f.write(d)
    os.chmod(dst, 0o755)
    return t, {"size": len(d), "libc": {True: "musl", False: "none", None: "unknown"}[i["libc"]],
               "sha": hashlib.sha256(d).hexdigest()}, None


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--arch", required=True, choices=["x86_64", "aarch64"])
    p.add_argument("--out", required=True)
    p.add_argument("--tools")
    p.add_argument("--optimize", default="ReleaseSafe")
    p.add_argument("--zig", default=os.environ.get("ZIG", "zig"))
    p.add_argument("-j", "--jobs", type=int, default=4)
    a = p.parse_args()
    a.out = os.path.abspath(a.out)
    names = a.tools.split(",") if a.tools else ship_list()
    for t in names:
        if t not in ship_list():
            sys.exit(f"{t} is not in ship.txt")
    for d in ("bin", "log"):
        os.makedirs(os.path.join(a.out, d), exist_ok=True)
    # Nothing from an earlier run may pass for this one's result.
    for f in [os.path.join("bin", x) for x in os.listdir(os.path.join(a.out, "bin"))] + ["SHA256SUMS", "MANIFEST"]:
        if os.path.exists(os.path.join(a.out, f)):
            os.unlink(os.path.join(a.out, f))
    out = {}
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        for t, info, err in ex.map(lambda t: build(t, a), names):
            out[t] = (info, err)
            print(f"{t:12} {'ok' if info else 'FAILED'}", flush=True)
    git = lambda *x: subprocess.run(["git", *x], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    try:
        commit = git("rev-parse", "HEAD")
        commit = commit + ("-modified" if git("status", "--porcelain", ".") else "") if commit else "unknown"
    except FileNotFoundError:
        commit = "unknown"  # no git here, as when built from an archive
    ver = subprocess.run([a.zig, "version"], capture_output=True, text=True).stdout.strip()
    with open(os.path.join(a.out, "MANIFEST"), "w") as f:
        f.write(f"# commit {commit}\n# zig {ver}\n# target {a.arch}-linux-musl\n# optimize {a.optimize}\n")
        for t, (i, e) in out.items():
            f.write(f"{t} {i['size']} {i['libc']} ok\n" if i else f"{t} - - failed: {e[0]}\n")
    bad = [t for t in names if not out[t][0]]
    if bad:
        for t in bad:
            print(f"\n{t} failed:\n  " + "\n  ".join(out[t][1]), file=sys.stderr)
        sys.exit(f"\n{len(bad)} of {len(names)} failed: {' '.join(bad)}")
    with open(os.path.join(a.out, "SHA256SUMS"), "w") as f:
        f.writelines(f"{i['sha']}  bin/{t}\n" for t, (i, _) in out.items())
    print(f"{len(names)} utilities for {a.arch} in {a.out}")


if __name__ == "__main__":
    main()
