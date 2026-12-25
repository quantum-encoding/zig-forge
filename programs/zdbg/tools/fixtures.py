#!/usr/bin/env python3
"""Makes tests/data: small programs, and what LLVM says about them.

fixtures.py build DIR                 on Linux: the ELF programs
fixtures.py mac DIR                   on macOS: the Mach-O programs
fixtures.py answers ROWS LLVMBIN DIR  their answers, by llvm-symbolizer and llvm-dwarfdump

The compilers put the time, their version and their libraries into the programs, so a new run
makes other files. SHA256SUMS has those that are kept. LLVM has to be version 15 or later."""
import hashlib
import importlib.util
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = os.path.join(HERE, "../tests")


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def sh(*command, **more):
    subprocess.run(command, check=True, **more)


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


def answers(rows, llvm, d):
    import json
    symbols, unwind = load("compare-symbols"), load("compare-unwind")
    names = sorted(n for n in os.listdir(d) if "." not in n and n != "SHA256SUMS")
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
    with open(os.path.join(d, "SHA256SUMS"), "w") as f:
        for n in sorted(os.listdir(d)):
            if n not in ("SHA256SUMS", "data.zig"):
                f.write(f"{hashlib.sha256(open(os.path.join(d, n), 'rb').read()).hexdigest()}  {n}\n")


if __name__ == "__main__":
    os.makedirs(sys.argv[-1], exist_ok=True)
    {"build": build, "mac": mac, "answers": answers}[sys.argv[1]](*sys.argv[2:])
