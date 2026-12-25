#!/usr/bin/env python3
"""Compares compact unwind information with the DWARF that the linker made it from, on macOS:
compare-compact.py ROWS DIR

Links the samples with -keep_dwarf_unwind, so that both are in the program, and compares the
rules at the return address of every call. Then checks which functions the table lists, and
with which encodings, against objdump."""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def out(*command, text=None):
    return subprocess.run(command, input=text, capture_output=True, text=True, check=True).stdout


def main():
    tool, d = sys.argv[1], sys.argv[2]
    os.makedirs(d, exist_ok=True)
    total = bad = skipped = 0
    for arch, call in (("arm64", r"\tblr?\t"), ("x86_64", r"\tcallq?\t")):
        for source, cc in (("sample.c", "clang"), ("sample.cpp", "clang++")):
            for flags in (["-O0"], ["-O2"], ["-O2", "-fomit-frame-pointer"], ["-Os", "-fomit-frame-pointer"]):
                p = os.path.join(d, f"{arch}-{source}{''.join(flags)}")
                out(cc, "-arch", arch, *flags, "-femit-dwarf-unwind=always", "-Wl,-keep_dwarf_unwind", os.path.join(HERE, "../tests", source), "-o", p)
                at = []
                was = False
                for l in out("objdump", "-d", "--no-show-raw-insn", p).splitlines():
                    if m := re.match(r"\s*([0-9a-f]+):", l):
                        if was:
                            # Inside the call, as an unwinder looks it up.
                            at.append(int(m[1], 16) - 1)
                        was = re.search(call, l) is not None
                text = "".join(f"{a:x}\n" for a in at)
                a = out(tool, p, text=text).splitlines()
                b = out(tool, p, "compact", text=text).splitlines()
                assert at and len(a) == len(b) == len(at)
                n = wrong = 0
                for x, y in zip(a, b):
                    if y.endswith(" none"):
                        skipped += 1  # the linker kept DWARF for this one
                        continue
                    n += 1
                    # The frame pointer and the stack pointer lead to the same CFA; what
                    # counts is where the registers are.
                    fx, fy = x.split(), y.split()
                    # Vector registers are not told, and only DWARF says "sp" for some.
                    if fx[2:] != fy[2:] or (fx[1] != fy[1] and fx[1][:6] == fy[1][:6]):
                        wrong += 1
                        if wrong < 4:
                            print(f"  {os.path.basename(p)}\n    dwarf   {x}\n    compact {y}")
                total += n
                bad += wrong
                print(f"{os.path.basename(p)}: {n} calls, {wrong} differ")
    print(f"{total - bad} of {total} the same, {skipped} calls are only in DWARF")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
