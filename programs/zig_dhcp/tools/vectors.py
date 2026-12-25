#!/usr/bin/env python3
"""Turn the captures of tools/live.py into vectors/captured.tsv.

    sudo python3 -I tools/vectors.py <dir of live.py --keep> <out.tsv>

One message of each kind from each program, with what tshark (Wireshark) reads in it:
program, frame, xid, yiaddr, options as code:value in hexadecimal. Our own messages are in it
too: there tshark checks what the library writes.
"""
import os
import struct
import subprocess
import sys

root, out = sys.argv[1:3]
SERVERS = {"client_dnsmasq": "dnsmasq", "client_dnsmasq_wrong_address": "dnsmasq", "client_conflict": "dnsmasq",
           "client_expiry": "udhcpd", "client_dhcpd": "dhcpd", "client_kea": "kea"}
CLIENTS = {"server_udhcpc": "udhcpc", "server_dhclient": "dhclient", "server_dhcpcd": "dhcpcd"}


def frames(path):
    data = open(path, "rb").read()
    order = "<" if data[:4] == b"\xd4\xc3\xb2\xa1" else ">"
    at, result = 24, []
    while at < len(data):
        n = struct.unpack_from(order + "I", data, at + 8)[0]
        result.append(data[at + 16:at + 16 + n])
        at += 16 + n
    return result


rows = {}
for case in sorted(os.listdir(root)):
    if case not in SERVERS and case not in CLIENTS:
        continue
    pcap = os.path.join(root, case, "wire.pcap")
    raw = frames(pcap)
    text = subprocess.run(["tshark", "-r", pcap, "-Y", "dhcp", "-T", "fields", "-e", "frame.number", "-e", "eth.src", "-e", "dhcp.id", "-e", "dhcp.ip.your",
                           "-e", "dhcp.option.type", "-e", "dhcp.option.value"], capture_output=True, text=True, check=True).stdout
    for line in text.splitlines():
        number, src, xid, yiaddr, types, values = line.split("\t")
        codes = [t for t in types.split(",") if t not in ("0", "255")]
        values = ["" if v == "<MISSING>" else v for v in values.split(",")]
        assert len(codes) == len(values), (case, number)
        client = src.startswith("02:00:00:00:")
        program = CLIENTS.get(case, "zdhcp") if client else SERVERS.get(case, "zdhcp")
        options = ",".join(f"{c}:{v}" for c, v in zip(codes, values))
        kind = values[codes.index("53")]
        rows.setdefault((program, client, kind, "anonymous" if case == "client_dhcpd" and client else ""), "\t".join((program, raw[int(number) - 1].hex(), xid[2:], yiaddr, options)))
with open(out, "w") as f:
    f.write("# program, Ethernet frame, xid, yiaddr, options in order: recorded by tools/live.py, read by tshark\n")
    f.write("".join(r + "\n" for _, r in sorted(rows.items())))
print(len(rows), "messages from", ", ".join(sorted({k[0] for k in rows})))
