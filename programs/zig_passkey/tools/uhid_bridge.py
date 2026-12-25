#!/usr/bin/env python3
"""Gives a software authenticator that speaks CTAPHID over UDP a /dev/hidraw device (Linux, root).
Usage: uhid_bridge.py [PORT_OF_AUTHENTICATOR PORT_IT_ANSWERS_TO] ; the defaults are CanoKey's."""
import os, select, socket, struct, sys

to, back = (int(a) for a in sys.argv[1:3]) if len(sys.argv) > 2 else (8111, 7112)
# CTAP 2.1 section 11.2.8.2, with reports of 64 bytes.
descriptor = bytes.fromhex("06d0f10901a1010920150026ff007508954081020921150026ff00750895409102c0")
CREATE2, OUTPUT, INPUT2 = 11, 6, 12
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", back))
f = os.open("/dev/uhid", os.O_RDWR)
event = struct.pack("<I128s64s64sHHIIII", CREATE2, b"software authenticator", b"", b"", len(descriptor), 3, 0xf1d0, 1, 0, 0)
os.write(f, event + descriptor.ljust(4096, b"\0"))
print("ready", flush=True)
while True:
    for x in select.select([f, s], [], [])[0]:
        if x is s:
            report = s.recv(64)
            os.write(f, struct.pack("<IH", INPUT2, len(report)) + report.ljust(4096, b"\0"))
        else:
            e = os.read(f, 4380)
            if struct.unpack_from("<I", e)[0] == OUTPUT:
                size = struct.unpack_from("<H", e, 4 + 4096)[0]
                s.sendto(e[4:4 + size][-64:], ("127.0.0.1", to))
