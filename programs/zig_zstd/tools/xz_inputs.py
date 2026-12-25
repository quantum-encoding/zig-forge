"""Inputs for interop-xz.sh: `code DIR` writes data full of what the branch filters look
for, `damage DIR FILE...` writes damaged copies of .xz files."""
import os, random, struct, sys, zlib

def code(r, kind, n):
    out = bytearray()
    while len(out) < n:
        x = r.getrandbits(32)
        k = r.randrange(8)
        if k == 0:
            out += bytes(r.choice((0, 0, 255, r.randrange(256))) for _ in range(r.randrange(1, 9)))
        elif kind == "x86":
            # Opcodes among the operands are what the filter has its mask for.
            some = (0, 0, 255, 255, 0xE8, 0xE9, x & 255)
            out += bytes([r.choice((0xE8, 0xE9))] + [r.choice(some) for _ in range(r.randrange(2, 5))])
        elif kind == "powerpc":
            out += struct.pack(">I", 0x48000001 | x & 0x03FFFFFC)
        elif kind == "arm":
            out += struct.pack("<I", 0xEB000000 | x & 0xFFFFFF)
        elif kind == "thumb":
            out += struct.pack("<HH", 0xF000 | x & 0x7FF, 0xF800 | x >> 11 & 0x7FF)
        elif kind == "sparc":
            out += struct.pack(">I", r.choice((0x40000000, 0x7FC00000)) | x & 0x3FFFFF)
        elif kind == "arm64":
            out += struct.pack("<I", r.choice((0x94000000 | x & 0x03FFFFFF, 0x90000000 | x & 0x60FFFFFF, 0x90000000 | x & 0x601FFFFF)))
        elif kind == "ia64":
            v = r.choice((0x10, 0x12, 0x16, 0x1D, x & 31))
            for s in range(3):
                v |= (5 << 37 | r.getrandbits(1) << 36 | r.getrandbits(20) << 13 | r.getrandbits(9)) << (5 + 41 * s)
            out += v.to_bytes(16, "little")
        elif kind == "riscv":
            rd = r.choice((0, 1, 2, 5, 10))
            if k < 3:
                out += struct.pack("<I", 0xEF | rd << 7 | x & 0xFFFFF000)
            else:
                out += struct.pack("<II", 0x17 | rd << 7 | x & 0xFFFFF000,
                                   r.choice((0x3, 0x67, 0x13, 0x23)) | r.choice((rd, rd, 3)) << 15 | r.getrandbits(3) << 12 | r.getrandbits(12) << 20)
        if k == 1 and r.randrange(20) == 0:
            out += out[-r.randrange(1, 200):] * r.randrange(1, 9)
    return bytes(out[:n])

def resealed(r, b):
    """One change in a header or an index, whose CRC is made right again."""
    if len(b) < 32:
        return b
    index = len(b) - 12 - (struct.unpack("<I", b[-8:-4])[0] + 1) * 4
    parts = [(6, 8, 8), (len(b) - 8, len(b) - 2, len(b) - 12)]
    if b[12]:
        end = 12 + b[12] * 4
        parts += [(12, end, end)] * 4
    if 12 <= index < len(b) - 16:
        parts += [(index, len(b) - 16, len(b) - 16)] * 2
    at, end, crc = r.choice(parts)
    if end + 4 > len(b):
        return b
    k = r.randrange(at, end)
    b[k] = r.choice((b[k] ^ 1 << r.randrange(8), r.randrange(256), b[k] + 1 & 255, 0))
    b[crc:crc + 4] = struct.pack("<I", zlib.crc32(b[at:end]))
    return b

if sys.argv[1] == "code":
    for i, kind in enumerate(("x86", "powerpc", "arm", "thumb", "sparc", "arm64", "ia64", "riscv")):
        with open(os.path.join(sys.argv[2], "code." + kind), "wb") as f:
            f.write(code(random.Random(8879 + i), kind, 200003))
else:
    r = random.Random(5962)
    names = sys.argv[3:]
    for i in range(2400):
        name = names[i % len(names)]
        b = bytearray(open(name, "rb").read())
        for _ in range(r.choice((1, 1, 2, 5))):
            k, at = r.randrange(5), r.randrange(12 if len(b) > 40 else 0, len(b))
            if k < 3: b[at] ^= 1 << r.randrange(8)
            elif k == 3: b[at] = r.randrange(256)
            elif r.randrange(2): del b[at:at + r.randrange(1, 9)]
            else: b[at:at] = b[max(0, at - r.randrange(1, 40)):at]
        if i % 3 == 0:
            b = resealed(r, bytearray(open(name, "rb").read()))
        with open(os.path.join(sys.argv[2], "%04d" % i), "wb") as f:
            f.write(b)
