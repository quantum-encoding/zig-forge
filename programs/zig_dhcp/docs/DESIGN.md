# How zig_dhcp works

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
