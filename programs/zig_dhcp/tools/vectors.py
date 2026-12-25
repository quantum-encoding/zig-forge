#!/usr/bin/env python3
"""Turn the captures of tools/live.py into vectors/captured.tsv, or captured6.tsv for DHCPv6.

    sudo python3 -I tools/vectors.py <dir of live.py --keep> <out.tsv> [6]

One message of each kind from each program, with what tshark (Wireshark) reads in it:
program, frame, xid, yiaddr, options as code:value in hexadecimal. Our own messages are in it
too: there tshark checks what the library writes.

For DHCPv6: program, UDP payload, then the fields of FIELDS6, each a list with commas. The MAC
addresses of the recording machine are replaced before tshark reads the capture.
"""
import os
import struct
import subprocess
import sys
import tempfile

root, out = sys.argv[1:3]

FIELDS6 = ["msgtype", "hopcount", "linkaddr", "peeraddr", "xid", "option.type", "option.length", "duid.bytes", "iaid", "iaid.t1", "iaid.t2",
           "iaaddr.ip", "iaaddr.pref_lifetime", "iaaddr.valid_lifetime", "iaprefix.pref_addr", "iaprefix.pref_len", "iaprefix.valid_lifetime",
           "status_code", "dns_server", "search_list_entry"]
# Who answers, and who asks.
WHO6 = {"client6_dnsmasq": ("dnsmasq", "zdhcp"), "client6_stateless": ("dnsmasq", "zdhcp"), "client6_conflict": ("dnsmasq", "zdhcp"),
        "client6_kea": ("kea", "zdhcp"), "client6_kea_anonymous": ("kea", "zdhcp"), "server6_dhclient": ("zdhcp", "dhclient"),
        "server6_dhcpcd": ("zdhcp", "dhcpcd"), "server6_wide": ("zdhcp", "dhcp6c"), "server6_relay": ("zdhcp", "dnsmasq-relay")}


def six():
    macs = [bytes.fromhex(open(f"/sys/class/net/{i}/address").read().strip().replace(":", "")) for i in os.listdir("/sys/class/net") if i != "lo"]
    rows = {}
    for case, (server, client) in sorted(WHO6.items()):
        data = open(os.path.join(root, case, "relay.pcap" if case == "server6_relay" else "wire.pcap"), "rb").read()
        for m in macs:
            data = data.replace(m, bytes.fromhex("02005e005301"))
        with tempfile.NamedTemporaryFile(suffix=".pcap") as t:
            t.write(data)
            t.flush()
            names = [x for f in FIELDS6 for x in ("-e", "dhcpv6." + f)]
            text = subprocess.run(["tshark", "-r", t.name, "-Y", "dhcpv6", "-T", "fields", "-e", "udp.payload", *names], capture_output=True, text=True, check=True).stdout
        for line in text.splitlines():
            payload, *fields = line.split("\t")
            program = server if int(payload[:2], 16) in (2, 7, 13) else client
            rows.setdefault((program, fields[0], fields[5] if program == "zdhcp" else ""), "\t".join((program, payload, *fields)))
    with open(out, "w") as f:
        f.write("# program, payload, " + ", ".join(FIELDS6) + ": recorded by tools/live.py, read by tshark\n")
        f.write("".join(r + "\n" for _, r in sorted(rows.items())))
    print(len(rows), "messages from", ", ".join(sorted({k[0] for k in rows})))


if sys.argv[3:] == ["6"]:
    six()
    sys.exit()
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
