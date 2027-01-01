#!/usr/bin/env python3
"""Show that a Linux ELF is static and carries no C library.

    python3 -I tools/check_static.py zig-out/cross/x86_64-linux-none/zigix_agent ...

For each file: machine, type, whether it has a PT_INTERP (a dynamic loader) or a
PT_DYNAMIC segment (shared-library linking), and whether any libc marker string (glibc
version tags, musl's loader name, libc.so) occurs in it. Exit 1 if any check fails.
"""
import struct
import sys

MACHINES = {0x3E: "x86_64", 0xB7: "aarch64"}
TYPES = {2: "EXEC", 3: "DYN"}
PT_DYNAMIC, PT_INTERP = 2, 3
MARKERS = [b"GLIBC_", b"ld-linux", b"ld-musl", b"libc.so", b"__libc_start_main"]


def check(path):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return False, "not a 64-bit little-endian ELF"
    e_type, e_machine = struct.unpack_from("<HH", data, 16)
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    kinds = [struct.unpack_from("<I", data, e_phoff + i * e_phentsize)[0] for i in range(e_phnum)]
    interp = PT_INTERP in kinds
    dynamic = PT_DYNAMIC in kinds
    markers = [m.decode() for m in MARKERS if m in data]
    ok = not interp and not dynamic and not markers
    desc = (f"{MACHINES.get(e_machine, hex(e_machine))} {TYPES.get(e_type, e_type)}, "
            f"PT_INTERP {'yes' if interp else 'no'}, PT_DYNAMIC {'yes' if dynamic else 'no'}, "
            f"libc markers {markers or 'none'}, {len(data)} bytes")
    return ok, desc


def main():
    bad = 0
    for p in sys.argv[1:]:
        ok, desc = check(p)
        print(f"{'static' if ok else 'NOT STATIC'}: {p}: {desc}")
        bad += not ok
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
