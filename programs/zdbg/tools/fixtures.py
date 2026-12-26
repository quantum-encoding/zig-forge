#!/usr/bin/env python3
"""Makes tests/data: small programs, and what LLVM says about them.

fixtures.py build DIR                 on Linux: the ELF programs
fixtures.py crash DIR                 on Linux: programs that crashed, their core files, and
                                      gdb's answers about their variables
fixtures.py mac DIR                   on macOS: the Mach-O programs
fixtures.py sums DIR                  SHA256SUMS
fixtures.py answers ROWS LLVMBIN DIR  their answers, by llvm-symbolizer and llvm-dwarfdump

The compilers put the time, their version and their libraries into the programs, so a new run
makes other files. SHA256SUMS has those that are kept. LLVM has to be version 15 or later."""
import hashlib
import importlib.util
import os
import re
import resource
import shutil
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = os.path.normpath(os.path.join(HERE, "../tests"))


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def sh(*command):
    # From here, so that the prefix map covers the directory of the compilation as well.
    subprocess.run(command, check=True, cwd=TESTS)


def build(d):
    m = f"-ffile-prefix-map={TESTS}=/src"
    c, cpp = f"{TESTS}/sample.c", f"{TESTS}/sample.cpp"
    o = lambda n: ["-o", os.path.join(d, n)]
    sh("gcc", "-O2", "-gdwarf-4", m, c, *o("gcc4"))
    sh("clang", "-O2", "-gdwarf-5", m, c, *o("clang5"))
    sh("clang", "-O0", "-gdwarf-2", m, c, *o("clang2"))
    sh("gcc", "-O2", "-gdwarf-5", "-gdwarf64", m, c, *o("gcc5-wide"))
    sh("aarch64-linux-gnu-gcc", "-O2", "-g", "-mbranch-protection=standard", m, c, *o("arm5"))
    sh("g++", "-O2", "-g", "-fdebug-types-section", "-gz=zlib", m, cpp, *o("cpp5-zlib"))
    sh("objcopy", "--compress-debug-sections=zstd", os.path.join(d, "gcc4"), os.path.join(d, "gcc4-zstd"))


def mac(d):
    for arch, flags in (("arm64", ["-O2"]), ("x86_64", ["-Os", "-fomit-frame-pointer"])):
        p = os.path.join(d, "mac-" + arch)
        sh("clang", "-arch", arch, "-g", *flags, f"-ffile-prefix-map={TESTS}=/src", "-c", f"{TESTS}/sample.c", "-o", p + ".o")
        sh("clang", "-arch", arch, p + ".o", "-o", p)
        sh("dsymutil", "--flat", p, "-o", p + ".dwarf")
        os.remove(p + ".o")


def crash(d):
    """The core files are the kernel's own. /proc/sys/kernel/core_pattern has to be "core"."""
    import gzip, platform, tempfile
    arch = {"x86_64": "x64", "aarch64": "arm"}[platform.machine()]
    gdb = load("compare-gdb")
    for name, flags in ((f"{arch}-crash0", ["-O0"]), (f"{arch}-crash2", ["-O2"])):
        exe = os.path.join(d, name)
        sh("gcc", *flags, "-g", "-static", "-nostdlib", "-ffreestanding", "-fno-stack-protector", f"-ffile-prefix-map={TESTS}=/src", f"{TESTS}/crash.c", "-o", exe)
        with tempfile.TemporaryDirectory() as t:
            # The core file has the environment and the name of the program.
            shutil.copy(exe, t)
            subprocess.run([f"./{name}"], cwd=t, env={}, preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_CORE, (resource.RLIM_INFINITY,) * 2))
            core = next(os.path.join(t, f) for f in os.listdir(t) if f.startswith("core"))
            script = os.path.join(t, "dump.py")
            open(script, "w").write(gdb.DUMP)
            out = gdb.run(["gdb", "-nx", "-q", "-batch", "-ex", "set backtrace past-main on", "-ex", f"python exec(open({script!r}).read())", "-ex", "python dump()", exe, core])
            with open(exe + ".variables.txt", "w") as f:
                for l in out[out.index("@0 "):].splitlines():
                    # The shortest digits, as zdbg has them.
                    f.write(re.sub(r"(?<= )F(-?[\d.]+(?:e[+-]\d+)?)", lambda m: re.sub(r"\.0$", "", m.group(1)).replace("e+", "e"), l) + "\n")
            wanted = [f"crash.c:{n + 1}" for n in range(open(f"{TESTS}/crash.c").read().count("\n"))] + ["add", "twice", "walk", "begin"]
            found = gdb.gdb_places(exe, wanted)
            with open(exe + ".places.txt", "w") as f:
                for w in wanted:
                    f.write(" ".join([w, *(f"{a:x}" for a in sorted(found.get(w, ())))]) + "\n")
            with open(exe + ".core.gz", "wb") as f:
                f.write(gzip.compress(without_kernel_code(open(core, "rb").read()), 9, mtime=0))


def without_kernel_code(b):
    """The core file has the vDSO, which is the kernel's: zeros in its place."""
    b = bytearray(b)
    at, size, n = struct.unpack_from("<Q", b, 32)[0], *struct.unpack_from("<HH", b, 54)
    heads = [struct.unpack_from("<IIQQQQQQ", b, at + i * size) for i in range(n)]
    note = next(h for h in heads if h[0] == 4)
    p, vdso = note[2], None
    while p < note[2] + note[5]:
        name, desc, kind = struct.unpack_from("<III", b, p)
        p += 12 + (name + 3 & ~3)
        if kind == 6:
            vdso = dict(struct.iter_unpack("<QQ", b[p:p + desc])).get(33)
        p += desc + 3 & ~3
    for h in heads:
        if h[0] == 1 and h[3] == vdso:
            b[h[2]:h[2] + h[5]] = bytes(h[5])
    return bytes(b)


def answers(rows, llvm, d):
    import json
    symbols, unwind = load("compare-symbols"), load("compare-unwind")
    names = sorted(n for n in os.listdir(d) if "." not in n and n != "SHA256SUMS" and "crash" not in n)
    for n in names:
        p = os.path.join(d, n)
        at = symbols.addresses(p, 100 if n.startswith("cpp") else 400)
        text = "".join(f"0x{a:x}\n" for a in at)
        obj = p + ".dwarf" if os.path.exists(p + ".dwarf") else p
        out = symbols.run([f"{llvm}/llvm-symbolizer", "--output-style=JSON", "--no-demangle", f"--obj={obj}"], text)
        lines = []
        for a, l in zip(at, out.splitlines(), strict=True):
            frames = json.loads(l).get("Symbol", [])
            if not frames or frames[-1]["Line"] == 0 and len(frames) == 1:
                continue
            lines.append(f"{a:x}" + "".join(f"|{f['FunctionName']};{f['FileName']}:{f['Line']}:{f['Column']}:{f.get('Discriminator', 0)}:{f['StartLine']}" for f in frames))
        assert len(lines) > 60, (n, len(lines))
        with open(p + ".lines.txt", "w") as f:
            f.write("\n".join(lines) + "\n")
        if n.startswith("mac"):
            continue
        want = unwind.expected(p, f"{llvm}/llvm-dwarfdump")
        with open(p + ".rows.txt", "w") as f:
            f.write("".join(f"{a:x} {want[a]}\n" for a in sorted(want)))
    sums(d)


def sums(d):
    with open(os.path.join(d, "SHA256SUMS"), "w") as f:
        for n in sorted(os.listdir(d)):
            if n not in ("SHA256SUMS", "data.zig"):
                f.write(f"{hashlib.sha256(open(os.path.join(d, n), 'rb').read()).hexdigest()}  {n}\n")


if __name__ == "__main__":
    sys.argv[-1] = os.path.abspath(sys.argv[-1])
    os.makedirs(sys.argv[-1], exist_ok=True)
    {"build": build, "crash": crash, "mac": mac, "sums": sums, "answers": answers}[sys.argv[1]](*sys.argv[2:])
