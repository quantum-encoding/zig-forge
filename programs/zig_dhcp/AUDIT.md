# Audit of zig_dhcp

26 December 2026, of commit 31c1cfaf, by someone who did not write it. The fixes named here are in
the commits before the one that adds this file. Zig 0.17.0 with the forge's patch, Linux x86_64.

**Verdict: promote, for exactly this:** DHCPv4 and DHCPv6 clients and servers as cores without I/O,
and `zdhcp` on Linux, on links where the switch keeps strangers from acting as a server or a relay.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the claims about hostile hosts against the source |
| Source | all of `src/` read, asking what a host can do that writes any message in any name |
| Attacks | `tests/attack_test.zig`: honest clients beside hosts that send any message with others' identifiers, addresses and relays, against a model of what each client was promised, for each protocol: 72,000,000 messages, three seeds, ReleaseSafe; no lease lost |
| A second reading | `tools/compare.py`: invented messages read by the library and by Python, written from the RFCs; 51,027,600 understood alike |
| The author's fuzzers | `-Dfuzz=40`, a new seed, ReleaseSafe: clean |
| Mutations | the author's 128 and 6 new ones: 134 of 134 red ([MUTATIONS.md](MUTATIONS.md)) |
| Other implementations | `tools/live.py` on Debian 12, against dnsmasq, Kea 2.2.0, ISC dhclient and dhcpd, dhcpcd, udhcpc and udhcpd, WIDE dhcp6c: all 72 checks pass. The three that need Kea's DHCPv6 server passed in a second run, after its missing state directory was made |

## What was fixed

Each has a test that failed before.

- DHCPv4 server: an answer to a message with an address outside the subnet in `ciaddr` was sent to that address.
- DHCPv4 server: another host with a client's identifier could release or decline its lease, or free it
  by asking for another address. The lease now stays with the MAC that got it.
- DHCPv6 server: a renewal with a client's DUID from another link-local address moved the lease to that
  address, which could then release it.
- DHCPv4 server: a new host name with each renewal cost a write each time.

## What stays

- A host on the link can answer as a server or speak as a configured relay, and `giaddr` is believed.
- Whoever sends a client's identifier is told its address; whoever comes first with one has it.
- Releasing and asking again costs a write each time.
- When a DHCPv6 pool is nearly full, a request looks at up to 1024 places in each range for a free one.
  The time that takes was not measured.

## What was not checked

- Platforms other than Linux x86_64; the freestanding build was only compiled.
- A power cut of a real machine; the journal was tested with failing writes.
- `zdhcp`'s sockets and privileges under attack: they were read, and used in the live runs.
