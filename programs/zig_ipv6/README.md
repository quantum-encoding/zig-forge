# zig_ipv6

An IPv6 host stack core for one Ethernet interface, in pure Zig: it parses, reassembles and sends
IPv6 packets, and does ICMPv6, neighbour discovery, address autoconfiguration, path MTU, multicast
listening and address selection; it is not a router and has no TCP, UDP sockets or DHCPv6.

It does no I/O, allocates nothing, reads no clock and calls no OS. The caller hands in frames, the
time in milliseconds and a random seed. It was written for the Zigix kernel; how to adopt it
there is at the end.

## Use

```zig
const ipv6 = @import("zig_ipv6");
var host: ipv6.Host(.{}) = undefined; // 110 KB; the sizes are options

host.init(now, .{ .addresses = .{ .mac = mac }, .seed = seed }); // seed: 32 secret random octets

// A frame came in:
if (host.receive(now, frame)) |event| switch (event) {
    .datagram => |d| {},   // TCP or UDP, checksum verified; or host.reject(now, d, .{ .unreachable_ = .port })
    .echo_reply => |e| {},
    .failure => |f| {},    // an ICMPv6 error, or no answer from the neighbor
};
// When host.nextDeadline() is reached:
while (host.poll(now)) |event| { ... }
// After any of these, and after sending:
while (host.nextFrame()) |f| nic.transmit(f);

try host.send(now, .{ .dst = dst, .protocol = 17, .checksum_at = 6 }, udp_datagram);
```

Slices in events and frames are valid until the next call. The host is not thread-safe: hold one
lock around every call. Take all frames before letting time pass; with no frame free, timers wait.
The parts can be used alone:

| File | What | Rules from |
|---|---|---|
| `src/address.zig` | `Address`, `Prefix`: parse, canonical text, types, scope | RFC 4291, 5952, 2464, 5453 |
| `src/checksum.zig` | Internet checksum with the IPv6 pseudo-header | RFC 1071, 8200 |
| `src/packet.zig` | the header; `walk` for the extension header chain, with limits | RFC 8200, 7112, 8504 5.3 |
| `src/reassembly.zig` | `Reassembler`, `Fragmenter` | RFC 8200 4.5, 5722, 6946 |
| `src/icmpv6.zig` | errors in and out, when one may be sent, rate limit | RFC 4443 |
| `src/nd.zig` | Neighbor Discovery messages and their validity checks | RFC 4861, 6980 |
| `src/neighbor.zig` | the Neighbor Cache state machine | RFC 4861 7, appendix C |
| `src/route.zig` | router and prefix lists, destination cache, path MTU | RFC 4861 5 and 6.3, 8201 |
| `src/addrconf.zig` | SLAAC, duplicate detection, stable and temporary addresses | RFC 4862, 7527, 7217, 8981 |
| `src/mld.zig` | multicast listener, MLDv2 with MLDv1 fallback | RFC 9777, 2710 |
| `src/select.zig` | source and destination address selection | RFC 6724 |
| `src/host.zig` | all of it on one interface | |

## Tests and anchors

`zig build test` runs 96 tests and compiles the core for x86_64- and aarch64-freestanding. The Zig
is `~/.local/zig-0.17.0-p2/zig`; 0.16.0 passes them too. Expected values come from outside:

| Anchor | Compared | Where |
|---|---|---|
| Linux 7.3.10, recorded | 94 frames, normal and hostile, given to Linux and to `Host`: the same 47 answers, octet for octet (random fragment identifications masked), and the same 49 silences | `vectors/linux_answers.tsv` |
| Linux 6.1, live | random header chains, options, fragments and neighbor messages, given to Linux and to `Host`; see below | `tools/linux_diff.py` |
| Linux, recorded | the frames sent when an interface comes up (DAD nonce masked) | `vectors/linux_startup.tsv` |
| Linux, recorded | the source address chosen for 403 destinations | `vectors/linux_source.tsv` |
| CPython 3.14.10 `ipaddress` | 1500 address texts, valid and mangled | `vectors/addresses.tsv` |
| scapy 2.8.0 | 28 packets with extension headers, 4 fragmented datagrams both ways, 79 ND, MLD and ICMPv6 frames | `vectors/packets.tsv`, `vectors/messages.tsv` |
| RFC 6724 section 10 | all 9 source and 23 destination examples | `tests/select_test.zig` |
| RFC 4861 appendix C | the state table, row by row | `tests/neighbor_test.zig` |
| RFC 5952, 4291, 2464, 1071 | their examples | `tests/address_test.zig`, `tests/packet_test.zig` |

The recordings are made by `tools/linux_vectors.py`, the scapy and CPython ones by
`tools/gen_vectors.py`. scapy is `scapy-2.8.0-py3-none-any.whl`, sha256
`abf855145ee829a42b2eb28983cd6a0a52b12a31d3f861cb7be36791195ed9aa` (matches PyPI); its output is
data here, none of its code is.

**Live, against Linux:** `tools/demo.py` puts the host on a TAP interface in network namespaces of
its own (no root; the machine's network is not touched) with Linux as neighbor, router, MLD querier
and far host behind a link of MTU 1300. 40 checks, 0 failed on 25 Dec 2026: ping both ways up to
4000 octets, neighbor discovery, SLAAC, UDP echo up to 5000 octets, Port Unreachable both ways, a
real Packet Too Big and Redirect, duplicate detection both ways, bridge snooping, temporary
addresses. Linux sends no Router Advertisements itself, so scapy builds them.

```sh
zig build demo
unshare -Urn --map-root-user <venv with scapy>/bin/python -I tools/demo.py
```

**Random frames, against Linux:** `tools/linux_diff.py` sends the same frames to Linux and to
`Host` and compares the answers octet for octet. 160,000 cases (201,287 frames) on 25 Dec 2026:
55,692 with the same answer, 98,909 with none from either, 5,399 different, every one for a reason
that the tool works out from the frames: those under "Limits and choices", and four habits of
Linux's own (it answers an echo request with a code, takes a UDP length of 0, ignores a Routing
header to a group, and is silent about some faulty fragments).

```sh
zig build answers -Doptimize=safe
sudo unshare -n python3 -I tools/linux_diff.py --seed 1 --cases 20000
```

**Fuzzing:** four seeded tests in the suite (header chains, fragments against a model, mutated
frames into a whole `Host` with its clock jumping, and storms of well-formed control messages after
which the host must still work). Longer runs, 60 times the default (900,000 mutated frames, 1.8
million control messages, 180,000 packets in fragments, 1.2 million chains) with safety checks on,
were clean for three seeds:
`zig build suite -Doptimize=safe -Dtest-filter=fuzz -Dfuzz=60 -Dfuzz-seed=1`.

**Mutations:** 176, all caught; see `MUTATIONS.md`.

RFC texts used, `https://www.rfc-editor.org/rfc/rfcNNNN.txt`, sha256:

    1071 e10dfd6816447843d47a7f1b990eba756a791a6308fd5b698a6276075a8e4f9b
    2464 f9554329ef1f4e093513e5b6f7af00bb5d206710e0c61d08bd578fa5f00aee9a
    4291 4d58dff6b432d5d524bf3a3b7f0337a4177fa65f92ed72f2a92e97b471de48b2
    4443 f20d1de8878e1142000bfeaa3ad1b0540fab7653a395cf7b07e81d2da2f650bf
    4861 1a4309c117d765a7c0edfcb2297fc90c3c09f0fcae255f15e53b20748bcc09fb
    4862 6d3d2af5d2f6c9109b4ebd038ff7a6cec56771bbb0b5d8bd520357e03f097aa2
    5722 c92412b441d6abeb820b97d05536fd61c89904131273d8e08ec25be72e2bbb8f
    5952 c75e82c5f53bcec8148820fadf0d65935336ee2031fa6ce10504797ed4c1979d
    6724 deab574626b2bc886748401617f29a33cf97927f3690dba2fb183d31315741f6
    7217 00c9bbd863d51112268934a456eea2c5d41a8bc9de9d85ee44895ee3965439e0
    8200 371ae3f133d562db5d6385e6def4ca9914c4f831be228ea7779fd28799c2f490
    8201 96c2ea7ac1bf5810f6b817d4ac372a35f68231d2bd0e2675740f1268eb9ac752
    8981 18f61209d7abc7a9aa8f758ca823de10c1c3a24b272c4262064b84dd703c9a01
    9777 ad42a2cc1847291a6aad867ec646594c2626e0709b90ad9bf1d9e72d052ba040

## Limits and choices

Every table is fixed; `host.Options` sets the sizes. When full:

- neighbors: hosts go before routers, those with no known address first, then unconfirmed ones, then
  the least recently used; packets that waited for one come back as a `failure`;
- destinations: those that only got answers from this node (echo replies, errors, `send` with
  `.unproven`) go first, and never push out one this node sends to for itself;
- routers, prefixes, addresses: new ones are ignored, so forged advertisements cannot displace
  the ones in use;
- fragments: the oldest unfinished packet is dropped (4 packets of up to 8192 octets, 64 fragments);
- frames: 8 wait per unresolved neighbor and half the pool for all; `send` says `QueueFull`.

Stricter than the RFCs, on purpose:

- at most 8 extension headers, 512 octets of them, 8 options each; padding over 7 octets or not
  zero is refused; so is a Fragment header inside a reassembled packet;
- a link-layer address option that is not 8 octets long voids its message;
- no error is sent about an ICMPv6 packet whose type cannot be seen, being cut off or in another
  fragment;
- an error costs one or two tokens at random, so bursts are 5 to 10 and the count tells nobody
  what others were sent (CVE-2020-25705);
- a Router Advertisement cannot set the hop limit under 32 (CVE-2015-2922), nor RetransTimer
  outside 0.1 to 60 seconds;
- an exact duplicate of a fragment is ignored only if its octets are the same;
- ICMPv6 errors are believed only about destinations sent to; the caller should still check ports
  or sequence numbers in `Failure.payload`.

Where RFC 4861's text and its appendix C disagree (an unsolicited advertisement without Override and
with another link-layer address), the text counts, as in Linux: REACHABLE becomes STALE.

ECN: a congestion mark on any fragment marks the packet put together, and fragments of which only
some are marked as capable of ECN are dropped (RFC 3168 section 5.3), as in Linux.

## What the caller must guarantee

- One lock around every call, frames drained after each, slices used before the next.
- A seed nobody can guess, new at each start. Without a real source of randomness, leave IPv6 off.
- `now` never goes back.
- `.unproven = true` on whatever answers a stranger: SYN-ACK, RST, replies of UDP servers. Without
  it, forged sources can push the path MTUs of real peers out of the destination cache.
- TCP ignores datagrams with `link_multicast` set or a multicast `dst`. Before believing a
  `Failure`, compare the ports, and for TCP the sequence number, in its `payload`.
- Addresses set by hand are added before the link is up: advertisements can fill the table (16),
  and one with an infinite lifetime stays until the next `init`. Call `init` on every link change.
- `.identifier = .stable`. With `.eui64` a single forged reply during duplicate detection turns
  IPv6 off, as RFC 4862 section 5.4.5 says it must.
- Tables sized for the network: `neighbors` and `destinations` for the peers in use at once,
  `reassembly.slots` for what fragments matter. Anyone can keep all reassembly slots busy.
- Stack: 4 KB for the largest frame in release modes, 14 KB in Debug (SHA-256). `memcpy`, `memmove`
  and `memset` are expected from the kernel.
- Hosts on the same link can still forge Neighbor Discovery; that takes RA Guard and the like in
  the switch.

## Not supported

- Forwarding, sending Router Advertisements, proxy and anycast addresses.
- More than one interface per `Host`; link layers other than Ethernet; an MTU over 1500; jumbograms.
- DHCPv6, and DNS servers from Router Advertisements (RFC 8106). A name server has to be configured.
- Router preferences and routes (RFC 4191), Router Solicitation beyond three tries (RFC 7559),
  optimistic DAD (RFC 4429), SEND (RFC 3971), IPsec (ESP and AH are answered as unknown protocols).
- Source-specific multicast: a group is listened to from everyone.
- Routing headers with segments left, of any type.
- Loopback: `send` to an own address or ::1 returns an error; that is the caller's to deliver.
- Zones (`%eth0`) in address text.
- Mobile IPv6; the home address rules of RFC 6724 are there for callers that need them.
- It has not run on Zigix, nor on real network hardware, only on TAP.

## Adopting it in the Zigix kernel

Written from `zigix_dev/kernel` as of 25 Dec 2026. None of it is done; it is a plan. IPv4 keeps
working unchanged at every step.

1. **Module.** In `zigix_dev/build.zig` add `zig_ipv6` like `klog` and `acpi`: a `createModule` on
   `../programs/zig_ipv6/src/root.zig` with the kernel's target, then `module.addImport`. It imports
   nothing but `std`, and uses `std.crypto` and `std.Random` for ChaCha and HMAC-SHA-256.
2. **`net/ipv6.zig`**, new: one `var host: Host(.{}) = undefined` in .bss (110 KB; 25 KB with two
   reassembly slots of 2048 and small tables), and a spinlock around every use of it. The lock is
   needed: `net.poll` runs under `poll_busy` on one CPU, but system calls send from any CPU.
   Take it with interrupts off, since the timer tick takes it too. Never hold it while calling
   `tcp.zig` or a socket: copy the event's payload or finish with it first, because slices die at the
   next call. `now` is `idt.getTickCount() * 10`; 100 Hz is fine for every timer here.
3. **Start.** After `nic` is up and before `setPhase(.running)`, call `host.init` with `nic.mac`.
   The seed must be unpredictable: `hwrng.fillRandom` on aarch64, `arch/x86_64/cpurng.zig` on
   x86_64. Both have a fallback that is not (a timer, and in `sysGetrandom` an LCG) for CPUs without
   RNDR or RDRAND: on those leave IPv6 off until there is a real source, since temporary addresses,
   fragment identifications and DAD nonces come from it. Use `.identifier = .stable` with a secret
   kept on disk, or `.eui64` until there is a place for one.
4. **Receive.** In both `net.poll` switches (`net/net.zig` and `arch/aarch64/net.zig`) add
   `ETH_P_IPV6 = 0x86dd => ipv6.receive(pkt.data)`: the whole frame, not `parsed.payload`. At the
   end of `net.poll`, if `nextDeadline` has passed, run `poll` until null. After each, drain
   `nextFrame` into `nic.transmit`. If `transmit` refuses a frame it is lost, as on a wire.
5. **Multicast in the driver.** Neighbour discovery needs frames to 33:33:xx:xx:xx:xx.
   `virtio_net.zig` negotiates no receive filter. Whether gVNIC delivers them is not known: test
   it first, with a frame counter on ethertype 0x86dd.
6. **Ping.** At this point `ping6` to the kernel works, with SLAAC on a network that has a router.
   Test in QEMU with a TAP or `-netdev user,ipv6=on`, and repeat the checks of `tools/demo.py`.
7. **UDP.** `Socket.remote_ip`, `UdpDatagram.src_ip` and the `deliver` callbacks are `u32`. Widen
   them to `ipv6.Address`, with IPv4 as `Address.fromV4`, rather than adding a second set of
   fields: `AF_INET6` sockets with IPv4 peers then need no extra code. `udp.send` picks by
   `isV4Mapped`. Unclaimed datagrams go to `host.reject(.{ .unreachable_ = .port })`.
8. **TCP.** `tcp.zig` keeps `local_ip` and `remote_ip` as `u32` and computes its own pseudo-header
   in three places. Widen as above. Ask `sourceFor` once per connection and pass it as `src`, since
   a temporary address may be replaced during its life; pass `checksum_at = 16` and
   drop the local checksum for IPv6. Set `.unproven` until the handshake is done. The segment size is `pathMtu(dst) - 60`, asked again after a `packet_too_big`
   failure. `resolveBlocking` has no counterpart and needs none: the frame waits inside the host.
   Call `confirmReachable` when an ACK covers new data.
9. **System calls.** `AF_INET6` (10) with the 28-octet `sockaddr_in6` in `socket`, `bind`, `connect`,
   `accept`, `sendto`, `recvfrom`, `getsockname`; `IPV6_V6ONLY`; `IPV6_JOIN_GROUP` to `host.join`.
   Copy the address in once, then check it. Loopback: hand packets for ::1 and own addresses to the
   existing loopback ring; `send` returns `error.Local` or `error.Invalid` for them.
10. **Resolver.** `lib/dns.zig` asks for A records only. Add AAAA and order the results with
    `select.sortDestinations`.

Steps 1 to 6 change no existing structure and can land alone.
