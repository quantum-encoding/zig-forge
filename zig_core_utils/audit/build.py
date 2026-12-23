#!/usr/bin/env python3
"""Build every utility for each target and report build result and C dependence.

  audit/build.py [--targets native,x86_64-linux,aarch64-linux] [--tools zcat,zls]
                 [--out DIR] [--jobs N] [--optimize ReleaseFast] [--test]

Every build error is kept in OUT/<target>/log/<tool>.txt; nothing is discarded.
Results go to OUT/<target>/results.json. C dependence is read from the finished
ELF file (interpreter, needed libraries, libc symbols) and from the source.
--test also runs `zig build test` on this machine and counts what really ran.
"""
import argparse, concurrent.futures as cf, json, os, re, shutil, struct, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Symbols that only a linked libc defines; Zig's own startup defines none of them.
LIBC_SYMS = {b"__libc_start_main", b"__init_libc", b"__libc", b"_start_c", b"__stdio_exit"}
SRC_C = re.compile(r'std\.c\.|extern\s+"c"|@cImport|linkSystemLibrary|std\.heap\.c_allocator|addCSourceFile')


def tools():
    return sorted(d for d in os.listdir(ROOT)
                  if os.path.isfile(os.path.join(ROOT, d, "build.zig")))


def elf_info(path):
    """Return dict(kind, machine, interp, needed, libc) for an ELF file, or None."""
    d = open(path, "rb").read()
    if d[:4] != b"\x7fELF" or d[4] != 2:
        return None
    machine = {62: "x86_64", 183: "aarch64"}.get(struct.unpack_from("<H", d, 18)[0], "?")
    phoff, shoff = struct.unpack_from("<QQ", d, 32)
    phsz, phn, shsz, shn = struct.unpack_from("<HHHH", d, 54)
    interp = dynamic = False
    for i in range(phn):
        t = struct.unpack_from("<I", d, phoff + i * phsz)[0]
        interp |= t == 3
        dynamic |= t == 2
    syms, symtab = set(), False
    for i in range(shn):
        b = shoff + i * shsz
        typ, = struct.unpack_from("<I", d, b + 4)
        if typ not in (2, 11):
            continue
        symtab |= typ == 2
        off, size, link = struct.unpack_from("<QQI", d, b + 24)
        stroff, = struct.unpack_from("<Q", d, shoff + link * shsz + 24)
        for o in range(off, off + size, 24):
            n, = struct.unpack_from("<I", d, o)
            shndx, = struct.unpack_from("<H", d, o + 6)
            if n and shndx:
                e = d.index(b"\0", stroff + n)
                syms.add(d[stroff + n:e])
    libc = bool(syms & LIBC_SYMS) or interp
    return {"machine": machine, "interp": interp, "dynamic": dynamic,
            "symtab": symtab, "libc": libc if (symtab or interp) else None, "size": len(d)}


def source_c(tool):
    hits = 0
    for dp, _, fs in os.walk(os.path.join(ROOT, tool)):
        if ".zig-cache" in dp or "zig-out" in dp:
            continue
        for f in fs:
            if f.endswith(".zig") and "test" not in f:
                hits += len(SRC_C.findall(open(os.path.join(dp, f), errors="replace").read()))
    return hits


def run(tool, target, a):
    out = os.path.join(a.out, target)
    pre = os.path.join(out, "prefix", tool)
    if os.path.isdir(pre):
        shutil.rmtree(pre)
    os.makedirs(os.path.join(out, "log"), exist_ok=True)
    cmd = [a.zig, "build", "--cache-dir", os.path.join(a.out, "cache", target, tool), "-p", pre,
           "-Doptimize=" + a.optimize, "-j2"]
    if target != "native":
        cmd.append("-Dtarget=" + target)
    r = {"tool": tool, "target": target, "source_c_refs": source_c(tool)}
    try:
        p = subprocess.run(cmd, cwd=os.path.join(ROOT, tool), stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
        log, rc = p.stdout, p.returncode
    except subprocess.TimeoutExpired as e:
        log, rc = (e.stdout or b"") + b"\nTIMEOUT\n", -1
    bins = {}
    bd = os.path.join(pre, "bin")
    for f in sorted(os.listdir(bd)) if os.path.isdir(bd) else []:
        p = os.path.join(bd, f)
        bins[f] = elf_info(p) or {"size": os.path.getsize(p)}
    r["built"] = rc == 0 and bool(bins)
    r["bins"] = bins
    if not r["built"]:
        m = re.findall(r"error: .*", log.decode(errors="replace"))
        r["error"] = m[0] if m else f"exit {rc}"
    if a.test and r["built"]:
        cmd2 = [c for c in cmd if not c.startswith("-Doptimize")] + ["test", "--summary", "all"]
        try:
            p = subprocess.run(cmd2, cwd=os.path.join(ROOT, tool), stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
            t, trc = p.stdout, p.returncode
        except subprocess.TimeoutExpired as e:
            t, trc = (e.stdout or b"") + b"\nTIMEOUT\n", -1
        log += b"\n==== zig build test ====\n" + t
        s = t.decode(errors="replace")
        m = re.search(r"(\d+)/(\d+) tests passed(?:[;,] (\d+) skipped)?(?:[;,] (\d+) failed)?", s)
        r["test"] = {"exit": trc, "summary": m.group(0) if m else
                     ("no test step" if "no step named" in s else "no test count")}
    open(os.path.join(out, "log", tool + ".txt"), "wb").write(log)
    return r


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--targets", default="native,x86_64-linux,aarch64-linux")
    p.add_argument("--tools")
    p.add_argument("--out", default=os.path.join(ROOT, "audit", "out"))
    p.add_argument("--jobs", type=int, default=3)
    p.add_argument("--optimize", default="ReleaseFast")
    p.add_argument("--zig", default=os.environ.get("ZIG", "zig"))
    p.add_argument("--test", action="store_true")
    a = p.parse_args()
    a.out = os.path.abspath(a.out)
    names = a.tools.split(",") if a.tools else tools()
    bad = 0
    for target in a.targets.split(","):
        res = {}
        rf = os.path.join(a.out, target, "results.json")
        if os.path.exists(rf):
            res = json.load(open(rf))
        with cf.ThreadPoolExecutor(a.jobs) as ex:
            for r in ex.map(lambda t: run(t, target, a), names):
                res[r["tool"]] = r
                c = {b: i.get("libc") for b, i in r["bins"].items()}
                print(f"{target:14} {r['tool']:12} {'ok  ' if r['built'] else 'FAIL'} "
                      f"libc={c if target != 'native' else '-'} {r.get('error', '')} "
                      f"{r.get('test', '')}", flush=True)
                bad += not r["built"]
        with open(rf, "w") as f:
            json.dump(res, f, indent=1, sort_keys=True)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
