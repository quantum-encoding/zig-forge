#!/usr/bin/env python3
"""Turn captures into vectors/messages.txt: each message and what dnspython reads in it.

    python3 -I tools/record.py LABEL=CAPTURE.pcap[=SOURCE] ... > vectors/messages.txt

    m <label> <message>
    q <name> <type> <class>
    r <section> <name> <type> <class> <lifetime> <data>

SOURCE leaves out what others sent. Names and data are in uncompressed wire form, everything in hexadecimal but numbers.
"""
import socket
import struct
import sys

import dns.name
import dns.rdata
import dns.wire

strict = dns.name.from_wire_parser
dns.name.from_wire_parser = lambda parser, decompress=True: strict(parser, True)  # see ask.py

for arg in sys.argv[1:]:
    label, path, source = (arg + "=").split("=")[:3]
    data, at, seen = open(path, "rb").read(), 24, set()
    # LINKTYPE_ETHERNET 1, LINKTYPE_NULL 0
    skip = 14 if struct.unpack("<I", data[20:24])[0] == 1 else 4
    while at + 16 <= len(data):
        size = struct.unpack("<I", data[at + 8:at + 12])[0]
        ip = data[at + 16 + skip:at + 16 + size]
        at += 16 + size
        udp = ip[(ip[0] & 15) * 4:] if ip[0] >> 4 == 4 else ip[40:]
        if source and socket.inet_ntop(*((socket.AF_INET, ip[12:16]) if ip[0] >> 4 == 4 else (socket.AF_INET6, ip[8:24]))) != source:
            continue
        wire = udp[8:struct.unpack("!H", udp[4:6])[0]]
        if wire in seen:
            continue
        seen.add(wire)
        p = dns.wire.Parser(wire, 12)
        counts = struct.unpack("!4H", wire[4:12])
        print("m", label, wire.hex())
        for _ in range(counts[0]):
            print("q", p.get_name().to_wire().hex(), p.get_uint16(), p.get_uint16())
        for n, count in enumerate(counts[1:]):
            for _ in range(count):
                name, (rtype, rclass, ttl, size) = p.get_name(), p.get_struct("!HHIH")
                with p.restrict_to(size):
                    # The top bit is not a part of the class.
                    rdata = dns.rdata.from_wire_parser(rclass & 0x7fff, rtype, p).to_wire()
                print("r", n, name.to_wire().hex(), rtype, rclass, ttl, rdata.hex() or "-")
        assert p.remaining() == 0
