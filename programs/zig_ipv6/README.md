# zig_ipv6

An IPv6 host stack core for one Ethernet interface, in pure Zig: it parses, reassembles and sends
IPv6 packets, and does ICMPv6, neighbour discovery, address autoconfiguration, path MTU, multicast
listening and address selection; it is not a router and has no TCP, UDP sockets or DHCPv6.

It does no I/O, allocates nothing, reads no clock and calls no OS. The caller hands in frames, the
time in milliseconds and a random seed. It was written for the Zigix kernel, which
does not use it yet.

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

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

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
