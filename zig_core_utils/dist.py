#!/usr/bin/env python3
"""Build the libc-free utilities for one processor into one folder.

  zig_core_utils/dist.py --arch x86_64|aarch64 --out DIR [--tools zls,zcp]
                         [--optimize ReleaseSafe] [--zig PATH] [--jobs N]

DIR/bin gets one static program per utility, DIR/manifest.json describes them and
DIR/SHA256SUMS can be checked with sha256sum -c. A utility that fails to build,
is not static, is for another processor or contains libc makes the run fail, with
the reason; DIR/log keeps each build's output. Only converted utilities, those
whose build.zig comes from lib/build.zig.in, are included.
"""
import argparse, concurrent.futures as cf, hashlib, json, os, shutil, subprocess, sys

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(ROOT, "audit"))
from build import elf_info, tools  # noqa: E402

MARK = "Written by ../lib/convert-build.sh"


def converted():
    return [t for t in tools() if MARK in open(os.path.join(ROOT, t, "build.zig")).read()]


def build(t, a):
    pre = os.path.join(a.out, "tmp", t)
    # With symbols first, so that a libc cannot hide; then the stripped program.
    for extra, dst in ((["-Dstrip=false"], "check"), (["-Dstrip=true"], "ship")):
        p = subprocess.run([a.zig, "build", f"-Dtarget={a.arch}-linux", "-Dcpu=baseline", "-Doptimize=" + a.optimize,
                            "--cache-dir", os.path.join(a.out, "cache"), "-p", os.path.join(pre, dst), *extra],
                           cwd=os.path.join(ROOT, t), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        with open(os.path.join(a.out, "log", f"{t}-{dst}.txt"), "wb") as f:
            f.write(p.stdout)
        if p.returncode:
            err = [x for x in p.stdout.decode(errors="replace").splitlines() if "error:" in x]
            return t, None, err[0] if err else f"zig exited with {p.returncode}"
    i = elf_info(os.path.join(pre, "check", "bin", t))
    if not i or i["machine"] != a.arch:
        return t, None, "not a program for " + a.arch
    if i["interp"] or i["dynamic"]:
        return t, None, "not statically linked"
    if i["libc"] is not False:
        return t, None, "contains libc"
    f = os.path.join(a.out, "bin", t)
    shutil.copyfile(os.path.join(pre, "ship", "bin", t), f)
    os.chmod(f, 0o755)
    d = open(f, "rb").read()
    return t, {"name": t, "file": "bin/" + t, "replaces": t[1:], "size": len(d),
               "sha256": hashlib.sha256(d).hexdigest(), "static": True, "libc": False}, None


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--arch", required=True, choices=["x86_64", "aarch64"])
    p.add_argument("--out", required=True)
    p.add_argument("--tools")
    p.add_argument("--optimize", default="ReleaseSafe")
    p.add_argument("--zig", default=os.environ.get("ZIG", "zig"))
    p.add_argument("--jobs", type=int, default=4)
    a = p.parse_args()
    a.out = os.path.abspath(a.out)
    names = a.tools.split(",") if a.tools else converted()
    for t in names:
        if t not in converted():
            sys.exit(f"dist.py: {t} is not a converted utility")
    for d in ("bin", "log"):
        os.makedirs(os.path.join(a.out, d), exist_ok=True)
    done, bad = [], []
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        for t, info, err in ex.map(lambda t: build(t, a), names):
            print(f"{t:12} {'ok' if info else 'FAILED: ' + err}", flush=True)
            done.append(info) if info else bad.append({"name": t, "error": err})
    rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    ver = subprocess.run([a.zig, "version"], capture_output=True, text=True).stdout.strip()
    with open(os.path.join(a.out, "manifest.json"), "w") as f:
        json.dump({"arch": a.arch, "optimize": a.optimize, "zig": ver, "commit": rev, "utilities": done, "failed": bad}, f, indent=1)
        f.write("\n")
    with open(os.path.join(a.out, "SHA256SUMS"), "w") as f:
        f.writelines(f"{x['sha256']}  {x['file']}\n" for x in done)
    print(f"{len(done)} built, {len(bad)} failed, {sum(x['size'] for x in done)} bytes, in {a.out}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
