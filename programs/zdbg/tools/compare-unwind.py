#!/usr/bin/env python3
"""Compares the unwind rows of .eh_frame and .debug_frame with llvm-dwarfdump's:
compare-unwind.py ROWS FILE...

ROWS is the program made from tools/rows.zig. Every row of every function is looked up at
its first and its last address. LLVM 14 is too old: its rows after DW_CFA_restore_state keep
the wrong CFA (readelf and later versions restore it)."""
import argparse
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

NAMES = {
    "x86_64": {"RAX": "rax", "RBX": "rbx", "RCX": "rcx", "RDX": "rdx", "RSI": "rsi", "RDI": "rdi", "RBP": "rbp", "RSP": "rsp", "RIP": "rip", **{f"R{i}": f"r{i}" for i in range(8, 16)}},
    "aarch64": {"WSP": "sp", "SP": "sp", "LR": "x30", "FP": "x29", "PC": "pc", **{f"X{i}": f"x{i}" for i in range(31)}, **{f"W{i}": f"x{i}" for i in range(31)}},
}
DWARF_X86 = ["rax", "rdx", "rcx", "rbx", "rsi", "rdi", "rbp", "rsp"] + [f"r{i}" for i in range(8, 16)] + ["rip"]


def rule(text):
    m = re.fullmatch(r"\[CFA([+-]\d+)?\]", text)
    if m:
        return f"[{int(m[1] or 0)}]"
    if m := re.fullmatch(r"CFA([+-]\d+)?", text):
        return str(int(m[1] or 0))
    if re.fullmatch(r"\w+", text) and text not in ("undefined", "same"):
        return "register"
    return {"undefined": "undefined", "same": "same"}.get(text, "expression" if text.startswith("[") else "val_expression")


def expected(path, dump):
    head = subprocess.run([dump, "--eh-frame", path], capture_output=True, text=True).stdout
    arch = "aarch64" if re.search(r"file format.*(?:aarch64|arm64)", head) else "x86_64"

    def register(n):
        if m := re.fullmatch(r"reg(\d+)", n):
            i = int(m[1])
            if arch == "x86_64":
                return DWARF_X86[i] if i < 17 else None
            return ("sp" if i == 31 else f"x{i}") if i <= 31 else None
        return NAMES[arch].get(n)

    want = {}
    end = None
    rows = []

    def finish():
        for i, (at, text) in enumerate(rows):
            stop = rows[i + 1][0] if i + 1 < len(rows) else end
            if stop is None or stop <= at:
                continue
            for a in (at, stop - 1):
                want.setdefault(a, text)

    for l in head.splitlines():
        if m := re.match(r"[0-9a-f]+ .* FDE .*pc=([0-9a-f]+)\.\.\.([0-9a-f]+)", l):
            finish()
            rows, end = [], int(m[2], 16)
            if int(m[1], 16) == 0:
                end = None
        elif re.match(r"[0-9a-f]+ .* (CIE|ZERO)", l):
            finish()
            rows, end = [], None
        elif end is not None and (m := re.match(r"\s+0x([0-9a-f]+): CFA=(.*)", l)):
            cfa, _, rest = m[2].partition(": ")
            c = re.fullmatch(r"(\w+)([+-]\d+)?", cfa.rstrip(":"))
            out = {}
            signed = ""
            for part in re.findall(r"(\w+)=(\[.*?\](?:\+\d+)?|[^,]+)(?:, |$)", rest):
                if part[0] in ("reg34", "RA_SIGN_STATE"):
                    signed = " signed" if part[1] == "1" else ""
                    continue
                n = register(part[0])
                if n:
                    out[n] = rule(part[1])
            order = DWARF_X86 if arch == "x86_64" else [f"x{i}" for i in range(31)] + ["sp", "pc"]
            text = f"cfa={register(c[1])}{int(c[2] or 0)}" if c else "cfa=expression"
            rows.append((int(m[1], 16), text + "".join(f" {n}={out[n]}" for n in order if n in out) + signed))
    finish()
    return want


def compare(tool, dump, path):
    want = expected(path, dump)
    at = sorted(want)
    assert at, "nothing to compare"
    r = subprocess.run([tool, path], input="".join(f"{a:x}\n" for a in at), capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr[-800:])
    wrong = []
    for a, l in zip(at, r.stdout.splitlines(), strict=True):
        got = l.split(" ", 1)[1]
        if got != want[a]:
            wrong.append((hex(a), got, want[a]))
    return path, len(at), wrong


def main():
    p = argparse.ArgumentParser()
    p.add_argument("tool")
    p.add_argument("files", nargs="+")
    p.add_argument("--llvm", default="llvm-dwarfdump")
    o = p.parse_args()
    total = bad = 0
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for path, n, wrong in pool.map(lambda f: compare(o.tool, o.llvm, f), o.files):
            total += n
            bad += len(wrong)
            print(f"{os.path.basename(path)}: {n} rows, {len(wrong)} differ")
            for a, got, want in wrong[:3]:
                print(f"  {a}\n    here {got}\n    llvm {want}")
    print(f"{total - bad} of {total} the same")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
