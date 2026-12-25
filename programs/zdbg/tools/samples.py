#!/usr/bin/env python3
"""Builds the programs that compare-symbols.py looks at: samples.py DIR

DWARF 2 to 5, GCC and Clang, x86_64 and AArch64, C and C++, optimized and not, and the forms
that linkers and distributions change: compressed sections, 64-bit DWARF, type units, dwz."""
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
CPP = os.path.join(HERE, "../tests/sample.cpp")
C = os.path.join(HERE, "../tests/sample.c")


def main():
    out = os.path.abspath(sys.argv[1])
    os.makedirs(out, exist_ok=True)
    jobs = []

    def add(name, *command, then=None):
        jobs.append((name, command + ("-o", os.path.join(out, name)), then))

    for v in "2345":
        for opt in ("O0", "O2"):
            for cc, cxx in (("gcc", "g++"), ("clang", "clang++")):
                add(f"{cc}-{v}-{opt}-cpp", cxx, f"-gdwarf-{v}", f"-{opt}", CPP)
                add(f"{cc}-{v}-{opt}-c", cc, f"-gdwarf-{v}", f"-{opt}", C)
            add(f"arm-gcc-{v}-{opt}-cpp", "aarch64-linux-gnu-g++", f"-gdwarf-{v}", f"-{opt}", CPP)
            add(f"arm-gcc-{v}-{opt}-c", "aarch64-linux-gnu-gcc", f"-gdwarf-{v}", f"-{opt}", C)
    add("gcc-zlib", "g++", "-g", "-O2", "-gz=zlib", CPP)
    add("gcc-zlib-gnu", "g++", "-g", "-O2", "-gz=zlib-gnu", CPP)
    add("gcc-dwarf64", "gcc", "-gdwarf-5", "-gdwarf64", "-O2", C)
    add("gcc-types-4", "g++", "-gdwarf-4", "-fdebug-types-section", "-O2", CPP)
    add("gcc-types-5", "g++", "-gdwarf-5", "-fdebug-types-section", "-O2", CPP)
    add("gcc-sections", "g++", "-g", "-O2", "-ffunction-sections", "-Wl,--gc-sections", CPP)
    add("clang-lld-sections", "clang++", "-g", "-O2", "-fuse-ld=lld", "-ffunction-sections", "-Wl,--gc-sections", CPP)
    add("clang-lto", "clang++", "-g", "-O2", "-flto", "-fuse-ld=lld", CPP)
    add("gcc-static", "g++", "-g", "-O2", "-static", CPP)
    add("gcc-dwz", "g++", "-g", "-O2", CPP, then=["dwz"])

    def run(job):
        name, command, then = job
        r = subprocess.run(command, capture_output=True, text=True)
        if r.returncode == 0 and then:
            r = subprocess.run(then + [os.path.join(out, name)], capture_output=True, text=True)
        return name, r

    failed = 0
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for name, r in pool.map(run, jobs):
            if r.returncode != 0:
                failed += 1
                print(f"{name}: {r.stderr[:500]}")
    print(f"{len(jobs) - failed} of {len(jobs)} built")
    return failed != 0


if __name__ == "__main__":
    sys.exit(main())
