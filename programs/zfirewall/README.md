# zfirewall

`zfirewall` is a stateful packet filter library for a single host: given an IPv4 or IPv6
packet, its direction and the time, it answers accept or drop, and why. It comes with a rule
language, a compiler for it, and the `zfw` command to check, load, list and explain rules.

The core does no I/O, allocates nothing, reads no clock and needs no libc: the caller passes
packets and time, and owns the memory. It is written for Zigix, which does not use it yet. It was audited on 25 Dec 2026:
[AUDIT.md](AUDIT.md) says what was checked and what was not.

```sh
zig build                         # zig-out/bin/zfw, and the freestanding check
zig build test                    # the tests that need no network namespace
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

## More

- [What it does with a packet](docs/DESIGN.md), and how it behaves under a SYN flood
- [How it is tested](docs/TESTING.md) against Linux nftables
- [The source files](docs/FILES.md)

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
