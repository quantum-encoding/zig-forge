#!/usr/bin/env python3
"""Read a zlogd log directory from the format's description alone (README.md, "File format").

    python3 -I tools/check_log.py <log directory>        prints one JSON object per entry

Shares no code with the Zig sources: hashlib's SHA-256, a CRC-32C written from RFC 3720's
polynomial, struct. Exit 1 on the first byte that is not as described.
"""
import hashlib
import json
import os
import struct
import sys

BLOCK, HEADER, HEAD = 65536, 128, 56

TABLE = []
for n in range(256):
    c = n
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    TABLE.append(c)


def crc32c(*parts):
    c = 0xFFFFFFFF
    for data in parts:
        for b in data:
            c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    return c ^ 0xFFFFFFFF


assert crc32c(b"123456789") == 0xE3069283

FIELDS = {1: "message", 16: "unit", 17: "pid", 18: "uid", 19: "gid", 20: "kernel_seq", 32: "tag",
          33: "claimed_pid", 34: "hostname", 35: "msgid", 36: "claimed_time", 64: "structured",
          65: "kernel_dict"}


def need(ok, what):
    if not ok:
        sys.exit(f"check_log: {what}")


def entry(p):
    realtime, mono = struct.unpack_from("<qQ", p)
    severity, facility, source, flags, count, zero = struct.unpack_from("<BBBBHH", p, 32)
    need(zero == 0 and severity < 8 and facility < 24, "bad entry head")
    out = {"realtime": realtime, "monotonic": mono, "boot": p[16:32].hex(), "severity": severity,
           "facility": facility, "source": source, "flags": flags, "fields": []}
    at = 40
    for _ in range(count):
        ident, name_len, value_len = struct.unpack_from("<BBI", p, at)
        at += 6
        name, value = p[at:at + name_len], p[at + name_len:at + name_len + value_len]
        at += name_len + value_len
        value = struct.unpack("<Q", value)[0] if 17 <= ident <= 20 else value.decode("utf-8", "backslashreplace")
        out["fields"].append([FIELDS[ident], name.decode("ascii"), value])
    need(at == len(p), "entry length")
    return out


def main():
    d = sys.argv[1]
    chain = None
    seq = None
    for name in sorted(n for n in os.listdir(d) if n.endswith(".zlog")):
        data = open(os.path.join(d, name), "rb").read()
        h = data[:HEADER]
        need(h[:8] == b"ZLOGSEG\x01" and struct.unpack_from("<II", h, 8) == (1, 128), f"{name}: header")
        number, first = struct.unpack_from("<QQ", h, 16)
        need(f"{number:016x}.zlog" == name, f"{name}: segment number")
        need(struct.unpack_from("<I", h, 124)[0] == crc32c(h[:124]), f"{name}: header checksum")
        need(chain is None or h[56:88] == chain, f"{name}: does not continue the segment before")
        need(seq is None or first == seq + 1, f"{name}: first sequence number")
        seq = first - 1
        chain = hashlib.sha256(b"zlog segment 1" + h[:124]).digest()
        at = HEADER
        while at < len(data):
            block_end = (at // BLOCK + 1) * BLOCK
            if data[at:at + 4] != b"zRec":
                need(not any(data[at:block_end]) and block_end < len(data), f"{name}: not a frame at {at}")
                at = block_end
                continue
            length, n = struct.unpack_from("<IQ", data, at + 4)
            p = data[at + HEAD:at + HEAD + length]
            seq += 1
            need(n == seq, f"{name}: sequence number at {at}")
            chain = hashlib.sha256(b"zlog entry 1" + chain + struct.pack("<QI", n, length) + p).digest()
            need(data[at + 16:at + 48] == chain, f"{name}: chain value at {at}")
            need(struct.unpack_from("<I", data, at + 52)[0] == crc32c(data[at:at + 52], p), f"{name}: checksum at {at}")
            end = at + (HEAD + length + 7) // 8 * 8
            need(end <= block_end, f"{name}: frame crosses a block at {at}")
            need(not any(data[at + HEAD + length:end]), f"{name}: padding at {at}")
            e = entry(p)
            e["seq"] = n
            print(json.dumps(e))
            at = end


main()
