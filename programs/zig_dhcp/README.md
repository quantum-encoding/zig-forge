# zig_dhcp

DHCP clients and servers for IPv4 and IPv6 in pure Zig: cores without I/O that take messages, the
time and random numbers and give back messages to send and settings to apply, and `zdhcp`, a program
for Linux built on them.

The clients get an address, renew, rebind, decline and release it; the DHCPv6 one also gets a
delegated prefix, or settings only. The servers give out addresses, and prefixes, on their own links
and behind relays; a lease is on disk before the client hears of it. The cores allocate nothing
after `Server.init`, call no OS and compile for freestanding targets. SLAAC and duplicate detection
for IPv6 are in `../zig_ipv6`, which is the only import.

## The program

```sh
zig build -Doptimize=safe          # zig-out/bin/zdhcp; on Linux static, without libc
sudo zdhcp client eth0 --resolv /etc/resolv.conf --state /var/lib/zdhcp/eth0
sudo zdhcp client6 eth0 --prefix 56          # or --stateless, --no-address
sudo zdhcp server zdhcp.toml
zdhcp check zdhcp.toml ; zdhcp leases /var/lib/zdhcp/leases
```

`zdhcp --help` lists the clients' options. On macOS only `check` and `leases` work.

```toml
lease_file = "/var/lib/zdhcp/leases"   # and .lock and .new beside it
user = 990                             # give up root for this id; it must be able to write there

[[subnet]]
interface = "eth0"
network = "192.0.2.0/24"
server = "192.0.2.1"                   # this machine's address on it
ranges = ["192.0.2.100-192.0.2.199"]
routers = ["192.0.2.1"]
dns = ["192.0.2.53"]
domain = "example.net"
search = ["example.net"]
routes = ["198.51.100.0/24 192.0.2.7"] # clients then ignore `routers`: add 0.0.0.0/0 too
lease = 3600                           # also min_lease, max_lease, crowded_lease
ntp = ["192.0.2.1"]
mtu = 1400
known_only = false                     # serve only the hosts below
authoritative = true                   # false when another server serves this network too
relays = []                            # with addresses here, the network is behind these relays

[[subnet.host]]
mac = "02:00:5e:00:53:01"              # or identifier = "ff0000..." (hexadecimal, whole option)
address = "192.0.2.10"
name = "printer"

[[subnet.option]]
code = 66
text = "tftp.example.net"              # or hex = "..."
```

For DHCPv6 there are `[[subnet6]]` tables, in the same file or another, served by the same process:

```toml
lease_file6 = "/var/lib/zdhcp/leases6" # not the same file as lease_file
duid = "00030001025e00005301"          # the server's identifier; else made of the first MAC address

[[subnet6]]
interface = "eth0"
network = "2001:db8:1::/64"
ranges = ["2001:db8:1::1000-2001:db8:1::ffff:ffff"]
delegations = ["2001:db8:8000::/40 56"]   # prefixes of length 56 out of this one
dns = ["2001:db8::53"]
search = ["example.net"]
lease = 7200                           # also preferred, crowded_lease, max_leases (4096), refresh
rapid_commit = false                   # only where there is one server
preference = 0                         # also known_only, authoritative, relays, [[subnet6.option]]

[[subnet6.host]]
duid = "0003000102005e005301"
address = "2001:db8:1::10"
prefix = "2001:db8:9000::/48"
```

`client6` sets addresses as /128: what is on the link, and the default route, come from router
advertisements, which the kernel handles and `zdhcp` does not send. Delegated prefixes are printed
and given to the script; dividing them among interfaces is the script's work, and routing them to the
client is the work of whoever runs the server's router.

A script (`--script`) is started directly, without a shell, with `bound`, `renewed` or `lost` as its
argument and the settings in `ZDHCP_ADDRESS`, `_PREFIX`, `_SERVER`, `_LEASE`, `_ROUTERS`, `_ROUTES`,
`_DNS`, `_NTP`, `_SEARCH`, `_DOMAIN`, `_HOSTNAME`, `_MTU`, `_INTERFACE`. It has 30 seconds. From
`client6` it gets `ZDHCP_ADDRESSES` and `_PREFIXES` (each `address/length,preferred,valid`, in seconds),
`_SERVER` (the DUID), `_DNS`, `_SEARCH`, `_INTERFACE`, and the event can be `settings`.

## The library

```zig
var c = try dhcp.Client.init(.{ .mac = mac }, random);   // random must be cryptographic
c.start(now, null);                                      // now: milliseconds, never going back
// a frame came in: c.receive(now, frame, .verify);
// after either, and when c.nextDeadline() is reached:
while (c.poll(now, &buf)) |o| switch (o) {
    .send => |frame| nic.transmit(frame),
    .event => |e| switch (e) {
        .bound => |lease| {},     // configure: address, len, routers or routes, dns, mtu ...
        .renewed => |lease| {},   // only the times changed
        .lost => |l| {},          // stop using the address now
        .conflict => |x| {},
    },
};
```

`dhcp.v6.Client` is used the same way, but takes and gives UDP payloads: the IP stack below sends them
from its link-local address to `ff02::1:2` port 547, checks new addresses for duplicates and reports
one with `client.conflict(now, address)`. `tests/v6_test.zig` runs it on two `zig_ipv6` hosts.

`Server.receive(now, request, &out)` answers one message or returns null, with the reason in
`note`. Its `Storage` is four functions; `src/linux.zig` has one for files.

| File | What | Rules from |
|---|---|---|
| `src/message.zig` | header, options, classless routes | RFC 2131, 2132, 3396, 3442 |
| `src/text.zig` | names: what may go into a file, a variable, a log | RFC 1035, 3397 |
| `src/frame.zig` | Ethernet, ARP, IPv4, UDP | |
| `src/client.zig` | the client | RFC 2131 4.4, 4361, 6842, 7844, 5227 2.1 |
| `src/server.zig` | the server | RFC 2131 4.3, 3046 2.2, 6842 |
| `src/v6/message.zig` | DHCPv6 messages, options, relay envelopes | RFC 8415 7 to 9, 21, 3646 |
| `src/v6/client.zig` | the DHCPv6 client | RFC 8415 15, 16, 18.2, 7844 4 |
| `src/v6/server.zig` | the DHCPv6 server | RFC 8415 13, 16, 18.3, 19.3 |
| `src/table.zig`, `src/journal.zig` | leases in memory and on disk, for both | |

## What is checked

Everyone on the link is taken to be hostile. DHCP has no authentication in use, so whoever answers
first with the right transaction id is the server; the cores limit what that is worth.

- **Client.** Transaction ids come from the caller's random numbers. Answers must have the id, the
  MAC and any echoed client identifier, and once a server is chosen its address. Addresses must be
  ones a host can have; names only letters, digits, `-`, `_` and `.`; an option of the wrong size
  is ignored; leases under 60 seconds are refused, and so are times that would make the client
  send all the time. Refusals and conflicts are answered ever more slowly. `--server` listens to one
  server; `--no-routes` keeps a server from steering traffic around a VPN with option 121.
- **Server.** An address is never taken from the client that has it. Offers use memory only and are
  reused after 2 seconds when the pool is full. The MAC in a message must be the frame's. When less
  than a fifth of a pool is free, first leases last 10 minutes. At most a quarter of a pool
  can be declined. A lease is given back, or changed for another address, only by the MAC that got it,
  whoever sends its client identifier. Asking for a renewal again and again costs no writes. Answers go
  only to configured relays and to addresses inside the subnet. All tables have a fixed size.
- **DHCPv6 client.** Answers must have the transaction id and this client's DUID and IAID, come to the
  link-local address, and bring only what was asked for. Addresses and prefixes must be ones that can be
  used, lifetimes in order and at least 60 seconds, T1 no sooner than 30 seconds. At most 20 messages in
  a burst, then one a second. `--server` listens to one DUID, which can be forged.
- **DHCPv6 server.** New addresses and prefixes are picked with a secret, not in order. A message gets
  at most four addresses and four prefixes. A lease can be released and declined only from the
  link-local address that got it; renewing it from another does not change that. Relayed messages are
  taken only from configured agents, at most 8 deep. The limits on short pools, declines, offers and
  writes are those of the DHCPv4 server.
- **Not stopped:** a client that changes its MAC or DUID with every request can take every free address, and
  a host on the link can answer in the server's name, or speak as a configured relay. Releasing and
  asking again costs a write each time. That takes port security and DHCP snooping in the switch.

## Leases and power cuts

A lease is one record of 128 octets with a checksum, appended and flushed (`fdatasync`) before the
acknowledgement goes out. If that fails, the client gets no answer. At start, damaged and cut
records are passed over and the file is written anew, whole or not at all. The server's
clock is the wall clock at start plus a monotonic one; if the wall clock was reset, time goes on
from the last record, so leases neither end early nor last forever.

This holds as far as the disk keeps what it said it stored. It was tested with a simulated disk,
and with `SIGKILL`, not by cutting the power of a machine.

## Tests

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

## Where it differs from the RFCs

- The client does not wait 1 to 10 seconds at start (RFC 2131 4.4.1 SHOULD), and takes the first
  acceptable offer; `collect_ms` waits for more.
- Address probes go out 200 ms apart, not 1 to 2 seconds (RFC 5227), so an address is ready within a
  second. The caller can set both.
- Without `identifier`, the client identifier is the MAC address, as most clients send, not the
  DUID that RFC 4361 asks for. The program has no option for a DUID.
- A client whose MAC changes while its lease runs, but not its identifier, keeps the address, and cannot
  release it or change it for another until it ends.
- The server does not look whether an address is in use before it offers it.
- DHCPv6: the default DUID is made of the MAC address (type 3), so it changes with the network card.
- DHCPv6: when one of several leases is lost to a conflict, the client asks for another after a minute.
- DHCPv6: IAs beyond the fourth of a kind get no answer at all, not a status.
- DHCPv6: a release or decline from another link-local address is answered with success, but ignored.

## Not supported

- DHCPv6: Reconfigure and authentication, temporary addresses (IA_TA), the unicast option, FQDN (RFC
  4704), NTP servers (RFC 5908), leasequery, exclusion of a prefix (RFC 6603), a relay agent. More than
  one address per IA from the server. A state file for the client: after a restart the server
  knows it by its DUID.
- Sending router advertisements; starting `client6` by their M and O flags.
- Authentication (RFC 3118), forced renewal (RFC 3203), rapid commit (RFC 4039), leasequery,
  failover between servers, dynamic DNS, DHCPINFORM as a client, BOOTP clients.
- Link layers other than Ethernet, VLAN tags, IP fragments.
- Defending an address after it is bound (RFC 5227 2.4).
- Relay options other than sending option 82 back; the relay itself.
- `resolv.conf` is replaced when there are name servers; it is not put back when the lease ends.
- It has not run on Zigix.

## Replacing the client in the Zigix kernel

A plan, from `zigix_dev/kernel` as of 25 Dec 2026; none of it is done. Today `net/dhcp.zig` and
`arch/aarch64/dhcp.zig` send one DISCOVER with a constant transaction id and take the address out of
the first OFFER. They never send a REQUEST, so the server has not leased the address, may give it to
another host, and the kernel uses it without end. There is no retransmission.

1. **Module.** Add `zig_dhcp` to `build.zig` as `zig_ipv6`'s README describes for itself. The client
   is about 6 KB in .bss and needs a 1514-octet buffer. It imports only `std`.
2. **`net/dhcp.zig`**, one file for both architectures: `var client: Client`, a spinlock taken with
   interrupts off, and `step(now)`, which polls until null, gives frames to `nic.transmit` and acts
   on events. `now` is ticks times 10; 100 Hz is enough. Random numbers: a `DefaultCsprng` seeded
   from `hwrng.fillRandom` or `cpurng.zig`. Where these have no real source, the id can be
   guessed, which is no worse than the constant there is now.
3. **Boot.** Keep the exclusive phase: while `.dhcp`, the loop that owns the receive ring hands
   every frame to `client.receive(now, frame, .verify)` and calls `step`, until `.bound` or a
   timeout. Then `setPhase(.running)` in either case. This replaces `discover(500)` in
   `kernel/main.zig` and `boot.zig`. The timeout no longer needs a default address: the client goes on.
4. **Running.** In both `net.poll` functions hand ARP frames, and UDP to port 68, to the client
   before anything else, and call `step` when `nextDeadline` has passed. Filter by the destination
   port before the check of the destination address: answers come to an address the kernel does not
   have yet.
5. **Events.** `.bound`: `ipv4.our_ip`, `subnet_mask`, `gateway_ip` (the first router, or the gateway
   of the 0.0.0.0/0 route), `dns_ip`, `arp.setOurIp`, `dns.init`. On Google Cloud the prefix is
   /32 with the gateway outside it: resolve the gateway by ARP on the link anyway. `.lost`: set
   `our_ip` to 0 and reset connections, since their address is gone. Neither may be done with the
   client's lock held if `tcp.zig` can call back into the network.
6. **virtio.** QEMU's user network has a DHCP server at 10.0.2.2: with step 3 used there too, the
   static 10.0.2.15 can go.
7. **Test.** QEMU against its own server first; then a TAP with `zdhcp server` and `lease = 120`,
   and see a renewal after a minute, the address given up after the server is stopped, and another
   one after a restart of the server with other ranges; then Google Cloud.

**DHCPv6** comes after steps 1 to 7 of the plan in `../zig_ipv6/README.md`, which give the kernel a
link-local address, SLAAC and UDP. Then `net/dhcp6.zig`: a `dhcp.v6.Client`, used like the one above
under the same lock as `ipv6.host`. Call `start` once `host.addresses.linkLocal()` is there, when a router
advertisement has the M flag, or `inform` when it has only the O flag; `zig_ipv6` does not report the
flags today, so that is a small addition there. `.send`: `host.send` to `message.servers` from port 546 to
547, with `checksum_at = 6`. Datagrams to port 546: `client.receive`, if they came to the link-local
address. `.bound`: `host.addAddress(now, address, 128)`, and remove what is no longer in the lease; when an
entry's state becomes `.duplicate`, remove it and call `client.conflict`. The test "over zig_ipv6" in
`tests/v6_test.zig` does all of this.

A server on Zigix needs `src/linux.zig` replaced: a raw socket, and a `Storage` whose `append` is
durable, which takes `fsync` to reach the disk.
