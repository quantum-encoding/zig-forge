# How zig_dhcp is tested

`zig build test`: 107 tests and the freestanding compile. The Zig is the forge's patched 0.17.0.

| Anchor | Compared |
|---|---|
| Wireshark 4.0.17 (`tshark`) | 23 recorded messages of dnsmasq, ISC dhcpd and dhclient, Kea, udhcpd, udhcpc, dhcpcd and zdhcp: same options, octet for octet (`vectors/captured.tsv`, made by `tools/vectors.py`) |
| Wireshark 4.0.17 | 36 DHCPv6 messages of dnsmasq (server and relay), Kea, dhclient, dhcpcd, dhcp6c and zdhcp: the same type, identifiers, addresses, prefixes, times, status and settings (`vectors/captured6.tsv`) |
| RFC 3396 8, 3397 3, 3442 | their examples |
| RFC 2131 4.1, 4.3, tables 3 and 4 | which fields and options, which answer in which state |
| RFC 8415 15, 16, 18; 7844 4 | times between tries, what is discarded, which answer to which message, what an anonymous client sends |
| `../zig_ipv6` | the client and server over its UDP, multicast and duplicate detection, with a conflict |

**Against other programs:** `tools/live.py` runs `zdhcp` in network namespaces with each of them. On
25 Dec 2026, on Debian 12: 72 checks, 0 failed.

| | with | checked |
|---|---|---|
| client | dnsmasq 2.90 | all settings applied to the interface, renewal, release, asking for the old address, refusal, conflict and decline |
| client | udhcpd (BusyBox 1.35) | renewal, and giving the address up when the server is gone |
| client | ISC dhcpd 4.4.3, Kea 2.2.0 | an address; with dhcpd anonymously |
| server | udhcpc (BusyBox 1.35) | settings, renewal, the server killed and restarted, release |
| server | ISC dhclient 4.4.3, dhcpcd 9.4.1 | an address with its settings, classless routes |
| server | dnsmasq as relay | an address and a renewal |
| client6 | dnsmasq 2.90 | settings, renewal, release; settings only, anonymously, beside SLAAC; conflict and decline |
| client6 | Kea 2.2.0 | an address and a prefix with rapid commit; giving both up when the server is gone; a prefix only, anonymously |
| server, v6 | ISC dhclient 4.4.3 | an address, a prefix, settings, release |
| server, v6 | dhcpcd 9.4.1 | an address and a prefix, the server killed and restarted, renewal |
| server, v6 | WIDE dhcp6c | an address and a prefix |
| server, v6 | dnsmasq as relay | an address and a renewal |
| both | each other | reservations, v4 and v6 in one process, the link going down and up |

```sh
sudo python3 -I tools/live.py zig-out/bin/zdhcp        # 93 seconds
```

**Power cuts:** 200 random lives with writes that fail at any point, and 100 with DHCPv6.
**Hostile input:** for each protocol 60,000 invented messages to a server and 3,000 client lives, with
every input ending at an unreadable page. Longer: `zig build suite -Doptimize=safe -Dtest-filter=fuzz -Dfuzz=60 -Dfuzz-seed=1`.
**Attacks:** honest clients beside hosts that send anything in anybody's name, for each protocol; no
client loses what it was promised (`-Dtest-filter=attack`). **A second reading:** `tools/compare.py` has invented
messages read by the library and by Python, written from the RFCs alone:
`zig build compare -Doptimize=safe && python3 -I tools/compare.py zig-out/bin/dhcp-read 60 1`.
**Mutations:** 134 rules broken one at a time, each noticed by a test (`MUTATIONS.md`).

RFC texts, `https://www.rfc-editor.org/rfc/rfcNNNN.txt`, sha256:

    2131 a043b705785b81762505ded4cf71d61392b2b1da2b4ce1e32c13bc984de5f4a5
    2132 0cfbedab7cfe859624ae78c07a722bc51bf8ea123a7b43b099fc546ddcf00b90
    3396 1093f376d3937e151cda05567f3b60ce29487c4c010ad77483001e70bfa49623
    3397 00493047cb4915db7753ab959dc7c1c5311a940c73f54a5cf1223345653a3177
    3442 1601791a4a22d08ebb205b4dab88b034e376bdd4c233fb8458b1daeb371e5a0c
    3646 d96648fe122539da800d23ff128d21e3fc962bdc034d571b1b863ce60a1c6a93
    4361 84a37802e74aad730cabcbf5fa3051c8d02ad286c6c46a044b0491bb765637d4
    6842 fa5ee87eac46d97d8e4c6448e5588e9d5f87624622a45137de384873dbe87c4f
    7844 359b456e9be5acaa618d654aa10f0d330696e8c2cf9a09ca6c143df7881fa3c8
    8415 3a3540c90ef2da48caa5cba627455025ef8cff6d1f988c6d0a83305485e4aa0a
