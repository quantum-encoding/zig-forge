# zfirewall

`zfirewall` is a stateful packet filter library for a single host: given an IPv4 or IPv6
packet, its direction and the time, it answers accept or drop, and why. It comes with a rule
language, a compiler for it, and the `zfw` command to check, load, list and explain rules.

The core does no I/O, allocates nothing, reads no clock and needs no libc: the caller passes
packets and time, and owns the memory. It is written for Zigix, which has no firewall yet; see
[Adopting it in Zigix](#adopting-it-in-zigix). It was audited on 25 Dec 2026: [AUDIT.md](AUDIT.md)
says what was checked and what was not.

```sh
zig build                         # zig-out/bin/zfw, and the freestanding check
zig build test                    # everything below that needs no namespace
zig-out/bin/zfw check examples/host.zfw
python3 -I tools/tap_demo.py zig-out/bin/zfw      # Linux: two network stacks with zfw between
```

Built and tested with the forge's patched Zig 0.17.0; the tests also pass with Zig 0.16.0.

## Rules

```
set admins = { 192.0.2.0/24, 2001:db8:a::/48 }

skip on lo
default in drop
default out accept

accept in tcp from $admins to port 22 limit 10/minute burst 5 per source label "ssh"
accept in tcp to port { 80, 443 }
accept in icmpv6 type neighbour-solicitation
```

The first rule that matches decides; if none does, the default for the direction applies.
Without `default` lines, inbound is dropped and outbound accepted. `examples/host.zfw` is a
complete file.

**Rules are asked only about packets that start something.** A packet of a tracked connection,
in either direction, and an ICMP error about one, pass without a rule. A packet that fits no
connection and cannot start one is dropped without a rule. So there is no `established`
keyword, and one rule per service is enough.

```
file       = { statement (newline | ";") }            # to the end of the line: a comment
statement  = "set" NAME "=" "{" item { "," item } "}"
           | "skip" "on" INTERFACE                    not filtered or tracked at all
           | "default" ("in" | "out") ("accept" | "drop")
           | ("accept" | "drop") ("in" | "out") { clause }
clause     = "on" INTERFACE                           a name, quoted if need be
           | "ipv4" | "ipv6"
           | "tcp" | "udp" | "icmp" | "icmpv6" | "proto" NUMBER
           | "type" (NAME | NUMBER)                   with icmp or icmpv6
           | "from" [addresses] ["port" ports]        port: with tcp or udp
           | "to"   [addresses] ["port" ports]
           | "limit" N "/" ("second" | "minute" | "hour" | "day") ["burst" N] ["per" "source"]
           | "label" STRING
addresses  = "any" | ["!"] (ADDRESS ["/" LENGTH] | "$" NAME | "{" ... "}")
ports      = ["!"] (PORT ["-" PORT] | "$" NAME | "{" ... "}")
```

Clauses come in any order, each at most once. A set holds addresses or ports, not both, and is
defined before it is used. A list may span lines.

- **`limit`** belongs on accept rules. Past the limit the rule does not match and the packet
  falls to the next one. The default burst is 5. `per source` counts each IPv4 address, or each
  IPv6 /64, by itself. It counts new connections, not packets.
- **ICMP types** a rule can name are requests, redirects, and router, neighbour and listener
  messages. Replies and errors are connection tracking's business, and naming one is an error.
- **IPv6 needs neighbour discovery**, which nothing lets in by itself. `zfw check` warns when a
  rule set admits IPv6 but not neighbour solicitations, and when a rule can never be reached. The
  search for those is bounded; when it gives up, it says so.

Mistakes are reported with line and column: ports without a protocol, `10.0.0.1/8`, rules that
mix IPv4 and IPv6 and could never match, and so on. The limits are 256 rules, 1024 addresses,
512 ports or ranges, 64 rate limits, 64 sets, 8 skipped interfaces, and 256 KiB of text.

## The library

```zig
const zfw = @import("zfirewall");

var memory: zfw.Memory(.{ .connections = 4096 }) = undefined;       // static, say
var fw = zfw.Firewall.init(memory.storage(), .{ .hash_key = random_16_bytes });

var report: zfw.Report = .{};
fw.load(rule_text, &report, .recheck, now) catch { ... report.problem, .line, .column ... };

const d = fw.filter(ip_packet, .{ .direction = .in, .iface = zfw.Iface.init("eth0").?, .now = now });
if (d.accepted()) ...
```

- Until a rule set is loaded, everything is dropped, both ways.
- **Replacing rules is all or nothing.** `load` compiles into a second table and switches only
  when that succeeds; on any error the rules in force stay. To compile outside the lock, call
  `compile(text, fw.standby(), &report)` without it and `fw.commit(...)` with it. A table whose
  compilation failed is refused by `commit`.
- **What happens to existing connections** is the third argument. `.recheck` (the default in
  `zfw`) judges each one by the new rules when its next packet comes, so taking a service away
  cuts its connections. `.keep` leaves them; `.flush` forgets them.
- `explain` gives the decision `filter` would make and fills in a `Trace`. It is the same code
  with the writes left out, and the tests hold the two together on every packet.
- Calls must not overlap. The caller holds one lock around them.
- `hash_key` must be random and secret, or an attacker can aim connections at one hash bucket.
- `now` is in nanoseconds and must not go back.

## What the caller must guarantee

- **Every path is filtered.** A packet that reaches the host or the wire another way was not judged.
  Loopback is left out with `skip on`, not sent through the rules: 127.0.0.1 is refused elsewhere.
- **One call at a time.** One lock around every call; only `compile` into `standby()` may run outside
  it, and only one loader at a time.
- **A random, secret `hash_key`**, drawn anew at every start.
- **A clock that never goes back** and that all CPUs share.
- **`verify_checksum` is off only** where the network card has checked, or will fill in, the checksum.
- **The packet does not change** between the verdict and its use: filter the copy the host reads.
- **The host does its own part.** Reassembly refuses overlapping fragments and checks the checksum of
  the whole; TCP makes its own acceptance tests; the IP layer decides whether an address belongs to
  the interface a packet came in on. A connection is not tied to the interface it began on.
- **Rules are sized for the work.** A packet that starts something is compared with every rule before
  the one that matches and, in each, with up to all the prefixes of its lists: put frequent rules
  first and keep lists short. A packet of a known connection costs one hash lookup, a fragment
  a walk over the fragment table (64 slots by default).
- **Rate limits per source** guard against real hosts that open connections until the inbound share
  is full; nothing else does.

## What it does with a packet

1. **Soundness.** Lengths, IPv4 header checksum, IPv4 options, the IPv6 extension header chain
   (at most 8, hop-by-hop only first), TCP, UDP and ICMP headers, transport checksums (unless
   the caller says the network card handles them), and TCP flag combinations. Source routing is
   refused: IPv4 LSRR and SSRR, and any IPv6 routing header with segments left. So are addresses
   no packet on a link can have, whatever the rules say: loopback, IPv4 written as IPv6, a
   multicast or broadcast source, an unspecified destination, IPv6 multicast of scope 0 or 1.
2. **Fragments** are not buffered. The first must hold the whole transport header; its verdict
   covers the rest. Later ones pass only after it, in any order. A repeat is dropped, and a
   partial overlap condemns the datagram. The transport checksum of a fragmented datagram is
   left to the receiving host. When the table is full the oldest inbound datagram gives way;
   inbound ones never replace the host's own. IPv6 neighbour discovery is refused in fragments
   (RFC 6980).
3. **Connection tracking.** TCP is followed by state and sequence window; a RST ends a
   connection only at exactly the next expected number. UDP, ICMP queries and other protocols
   are followed by address, port or identifier. A packet that claims to come from the wrong side
   is dropped.
4. **The rules**, for whatever is left.

### Under a SYN flood

The connection table is fixed. When it is full, a new connection takes the place of the oldest
one that has proven nothing: half-open or finished TCP, or UDP and ICMP. Established TCP is
never evicted. Inbound connections may hold three quarters of the table, and inbound traffic
never evicts what the host itself started. A repeated SYN does not move back in the queue. So a
handshake survives a flood if it finishes before the flood replaces the whole inbound share: with
12,288 inbound slots and 100,000 SYNs a second, that is about 120 ms.

What this does not stop: real hosts that complete enough handshakes to fill the inbound share
with established connections. Then new inbound connections are refused until some end; use
`limit ... per source`. A flood of spoofed sources can also push real sources out of the
per-source table, which gives them a fresh allowance rather than locking them out.

## Where the evidence comes from

| Anchor | What runs | Where |
|---|---|---|
| Linux nftables verdicts on scapy's packets, recorded | 122 cases, 2574 packets, 0 mismatches; 63 of them "stricter", below | `zig build test` |
| The same, live, any seed | `tools/oracle.py`, then `replay` | by hand: Linux, nft, scapy |
| Linux nftables verdicts on packets made to be awkward, recorded | 55 cases, 1409 packets, 0 mismatches; 26 stricter | `zig build test` |
| The same, live, any seed | `tools/walk.py`, then `replay` | by hand: Linux, nft |
| RFC 9293 figures 6 to 13, 3.10.7.3, 3.10.7.4, 3.8.6.1; RFC 5961 3.2 and 5.2; RFC 7323 2.2 | 19 tests in `src/tcp_test.zig` | `zig build test` |
| `std.Io.net`'s address parser | 200,000 strings, same answer | `zig build test` |
| Two Linux network stacks with `zfw run` between them | 24 checks, among them 60,000 spoofed SYNs | `tools/tap_demo.py` |
| Mutation tests | 111 mutations, 111 red | `MUTATIONS.md` |

The oracle works in a network namespace of its own, with the kernel routing between two TUN
devices. Each random rule set is written twice, for zfirewall and for nftables, and NFLOG says
what the kernel decided and by which rule. The comparison covers the verdict and, where both
name one, the rule. The last live run, seeds 901 to 906 on Linux 6.1 with nftables 1.0.6, was
1500 cases and 32,489 packets with no mismatch.

```sh
python3 tools/oracle.py --seed 7 --cases 200 /tmp/a.vec     # a Python that has scapy
zig build replay && zig-out/bin/replay /tmp/a.vec
```

`tools/walk.py` was written separately, builds its packets itself, and aims at edges: of overlapping
prefixes and port ranges, of the TCP window, of quotations in ICMP errors, and of rule sets that
change under open connections. It cannot know beforehand which packets this filter refuses on
purpose, so the replay counts them by reason. Where Linux refuses and this filter accepts is a
mismatch, except for a TCP SYN or RST: those are counted too, and explained below. The last live run
was 5200 cases and 189,298 packets: three mismatches, all TCP, all of the last two kinds below.

The packets of `oracle.py` come from scapy 2.8.0 (sha256 of the wheel
`abf855145ee829a42b2eb28983cd6a0a52b12a31d3f861cb7be36791195ed9aa`) and Linux 7.3.10 with
nftables 1.1.7. The RFC texts and their hashes are named in `src/tcp_test.zig`.

Fuzzing: `zig build test` runs 60,000 mutated rule files and twelve mutations of every recorded
packet. Zig's own fuzzer runs with `zig build test -Dllvm "-Dfilter=fuzz: any bytes" --fuzz=200K` (or `any text`); the last
runs were 404,246 rule files and 203,174 packet sequences, without a failure. Another test keeps a
model of what the host has said, sends random traffic between a few hosts, and insists that with
no accept rule only answers come in.

### Stricter than Linux, on purpose

These the kernel lets through and zfirewall drops. The corpus marks each such packet when it is
made, and the replay insists on the drop and its reason.

- A datagram whose first fragment does not arrive first. Linux waits and reassembles.
- TCP segments more than a window old, RSTs outside the window once a FIN has been seen, and a
  RST in answer to a SYN that does not acknowledge it.
- UDP over IPv6 with a zero checksum (RFC 8200 section 8.1).
- IPv6 hop-by-hop options after another header; routing headers with segments left.
- ICMP address mask requests (RFC 6918), and errors that quote fewer than eight
  transport bytes.

- Addresses no packet on a link can have; Linux leaves those to its routing.

### Where Linux refuses and this does not

- A SYN or SYN,ACK on a live connection passes when its sequence number is the connection's own; the
  receiver answers it, and nothing here changes.
- A SYN after a RST is put to the rules, from either side; Linux allows it from the opener alone.
- A RST with exactly the next sequence number ends the connection whatever it acknowledges (RFC 9293
  section 3.10.7.4 looks at the RST first).
- SCTP, DCCP and GRE are judged by address here; Linux reads their headers.
- Linux passes some segments without recording what they acknowledge or offer, so its window can be
  narrower.
- An empty segment one octet past a closed window passes; the receiver refuses it.

Not compared with the kernel, and different: neighbour discovery needs hop limit 255 and code
0; ICMPv4 redirects go to the rules; source quench and information requests are dropped;
a UDP packet longer than its UDP length says is accepted when the shorter part's checksum is
right; timeouts are this library's own.

## Not supported

- Forwarding, NAT, bridging, marks, logging, and `reject`: a dropped packet gets no answer.
- Matching on users, processes, TCP options, packet contents, MAC addresses or VLANs.
- Application helpers. Active FTP and the like need their own rules.
- SCTP and DCCP states: they are followed by address alone, like any unknown protocol.
- DHCP and multicast discovery replies: they come from another address than the request went to,
  so they need a rule (`examples/host.zfw` has one for DHCP).
- Picking up connections that began before the filter: their packets are dropped.
- IPv6 jumbograms, and tracking what a tunnel carries.
- Protecting a Linux or macOS host. `zfw run` filters between two TAP devices, as a test bed.
- `check`, `list FILE` and `explain FILE` use only `std.Io` and are meant to work on macOS too,
  but only Linux was tried.

## Adopting it in Zigix

Nothing here was done: `zigix_dev/kernel` belongs to another session. This is what its code
looks like it needs, from reading `kernel/net` and `kernel/arch/aarch64`.

1. **Where.** Inbound, in `ipv4.handleIpv4(data)`, before `parse`: `data` starts at the IP
   header. Outbound, in `ipv4.send`, once the header is built and before `sendFrame`; return
   false on a drop. `loopbackEnqueue` and `loopbackDrain` handle traffic to the host itself: do
   not filter it, which is what `skip on lo` says elsewhere. riscv64 has its own copy.
2. **What it does not reach.** `zcnet` hands frames straight to a process. Either filter in
   `deliverRxPacket` and `net_ring`'s transmit, or refuse to attach a ring while rules are
   loaded. The DHCP client at boot also sends and receives below `ipv4`.
3. **Lock.** `net.poll` runs on one CPU, but `ipv4.send` runs in system calls on any. Put one
   spinlock, taken with interrupts off, around `filter` and `commit`. Nothing in the filter
   blocks. It must never be held across `sendFrame`. Only one loader at a time may compile into
   `standby()`.
4. **Memory.** `Memory(.{})` holds 4096 connections in 1.1 MB (240 bytes each, and two
   rule tables of 42 KB). Make it a static.
   `filter` keeps its state there. The largest stack frame of the x86_64 ReleaseSmall core is
   5.5 KB, in `Firewall.init`; `load` has one of 2 KB and `explain` one of 1.2 KB. The object needs
   `memcpy`, `memmove`, `memset` and compiler-rt's 128-bit shifts.
5. **Randomness and time.** 16 bytes for `hash_key` from `cpurng.fill` or `hwrng.fillRandom`,
   and a monotonic clock in nanoseconds that all CPUs agree on.
6. **Checksums.** Zigix fills in its own, so `verify_checksum` can stay on.
7. **Loading.** One privileged system call or file write that takes the rule *text* and compiles
   it in the kernel. The compiler is bounded, allocates nothing and is fuzzed, and the kernel
   then never has to trust a table made elsewhere. `describe.zig` prints problems, rules,
   connections and explanations into any buffer for the same interface. Then `zfw load` and
   `zfw list` need a Zigix back end beside `daemon.zig`.
8. **At boot.** Load the rules before the first interface comes up. Loading later drops
   connections that already exist.

Two things to fix there first, filed as C9C5A833: `ipv4.parse` does not check that the total
length covers the header, so a crafted packet can panic the kernel, and it hands later
fragments to TCP as if they began with a header.

## Files

| | |
|---|---|
| `src/firewall.zig` | the filter: order of judgement, rule sets, `explain` |
| `src/packet.zig` | reading packets |
| `src/tcp.zig` | the TCP tracker, a pure function |
| `src/conntrack.zig`, `src/fragments.zig`, `src/limit.zig` | the fixed tables |
| `src/lang.zig`, `src/table.zig` | the language and what it compiles to |
| `src/describe.zig` | output for people |
| `src/main.zig`, `src/daemon.zig` | `zfw`, and its Linux TAP bridge |
| `src/replay.zig`, `tools/oracle.py`, `tools/walk.py`, `src/testdata/` | the comparisons with Linux |
| `src/audit_test.zig` | tests from the audit |
