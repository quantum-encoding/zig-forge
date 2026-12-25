#!/usr/bin/env python3
"""Every DNS message in an Ethernet capture, one line each, decoded by dnspython."""
import struct
import sys

import dns.message
import dns.name

# dnspython refuses compressed names in NSEC data, as unicast DNS does not have them; multicast
# DNS does (RFC 6762 section 18.14).
strict = dns.name.from_wire_parser
dns.name.from_wire_parser = lambda parser, decompress=True: strict(parser, True)

data = open(sys.argv[1], "rb").read()
at, start = 24, None
while at + 16 <= len(data):
    sec, usec, size, _ = struct.unpack("<IIII", data[at:at + 16])
    frame = data[at + 16:at + 16 + size]
    at += 16 + size
    kind = struct.unpack("!H", frame[12:14])[0]
    if kind == 0x800:
        ip = frame[14:]
        source, hops, udp = ".".join(map(str, ip[12:16])), ip[8], ip[(ip[0] & 15) * 4:]
        to = ".".join(map(str, ip[16:20]))
    elif kind == 0x86dd:
        ip = frame[14:]
        source, hops, udp = ip[8:24].hex(), ip[7], ip[40:]
        to = ip[24:40].hex()
    else:
        continue
    start = start or sec + usec / 1e6
    m = dns.message.from_wire(udp[8:], ignore_trailing=False)
    sections = " | ".join(f"{n}={len(s)}: " + "; ".join(" ".join(r.to_text().split("\n")) for r in s) for n, s in
                          (("qd", m.question), ("an", m.answer), ("ns", m.authority), ("ar", m.additional)))
    print(f"{sec + usec / 1e6 - start:.3f} {source} > {to} hops={hops} {'R' if m.flags & 0x8000 else 'Q'} {sections}")
