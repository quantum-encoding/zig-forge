#!/usr/bin/env python3
"""Ask libaom about testdata/refused: it must take every unit of a stream but the last.

usage: check_refused.py LIBAOM_SHARED_LIBRARY [DIR]        (3.15.x, built with BUILD_SHARED_LIBS=1)

The streams are damaged copies of streams in testdata/libaom and testdata/cross. Each file is a list
of temporal units, a 24-bit little-endian length before each.
"""
import ctypes, glob, os, sys

ABI_VERSION = 22  # AOM_DECODER_ABI_VERSION
lib = ctypes.CDLL(sys.argv[1])
lib.aom_codec_av1_dx.restype = ctypes.c_void_p
root = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.path.dirname(__file__), "../testdata/refused")
bad = 0
files = sorted(glob.glob(os.path.join(root, "*.units")))
for path in files:
    ctx = ctypes.create_string_buffer(1024)
    if lib.aom_codec_dec_init_ver(ctx, ctypes.c_void_p(lib.aom_codec_av1_dx()), None, ctypes.c_long(0), ABI_VERSION):
        sys.exit("libaom does not start: wrong version?")
    data, answers = open(path, "rb").read(), []
    while data:
        n = int.from_bytes(data[:3], "little")
        unit, data = data[3:3 + n], data[3 + n:]
        answers.append(lib.aom_codec_decode(ctx, unit, ctypes.c_size_t(n), None))
    lib.aom_codec_destroy(ctx)
    ok = answers[-1] != 0 and not any(answers[:-1])
    bad += not ok
    print(f"{'ok ' if ok else 'BAD'} {os.path.basename(path):40} {answers}")
print(f"{len(files) - bad} of {len(files)} as expected")
sys.exit(bad > 0 or not files)
