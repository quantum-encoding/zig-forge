# What zfirewall does with a packet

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

## Under a SYN flood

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
