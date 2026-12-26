# Mutations

Each row breaks one rule in the source; the tests named turned red. Made by

    python3 -I tools/mutate.py <zig> <scratch dir>

on 26 Dec 2026, with Zig 0.17.0 (patched) on x86_64 Linux. 134 mutations, 134 red. `(hung)`: the
broken code loops forever, and the run was stopped after 30 seconds. The mutations themselves are
in `tools/mutations.py`.

| Mutation | File | Result | Tests |
|---|---|---|---|
| `mask-holes`: a netmask with holes is taken | `ip4.zig` | red | netmasks and networks; offers that no host could use |
| `host-loopback`: 127/8 counts as a host's address | `ip4.zig` | red | offers that no host could use; settings: what is unusable is left out, the rest stays |
| `host-multicast`: multicast counts as a host's address | `ip4.zig` | red | offers that no host could use; settings: what is unusable is left out, the rest stays |
| `net-broadcast`: a broadcast address can be a host | `ip4.zig` | red | configurations that are refused; netmasks and networks; and 2 more |
| `name-space`: any printable character is allowed in a name | `text.zig` | red | configurations that are refused; names on the wire: pointers go back only, lengths are bounded; and 3 more |
| `name-dash`: a label may start with a dash | `text.zig` | red | names: only what can go into resolv.conf, a shell variable or a log |
| `name-label`: a label may be longer than 63 | `text.zig` | red | names: only what can go into resolv.conf, a shell variable or a log |
| `name-pointer`: a pointer may go forward | `text.zig` | red | (hung) |
| `name-wire`: a name may be longer than 255 octets | `text.zig` | red | names on the wire: pointers go back only, lengths are bounded |
| `name-pointer-v6`: pointers are followed where they are not allowed | `text.zig` | red | names on the wire: pointers go back only, lengths are bounded |
| `option-bounds`: an option may run past its field | `message.zig` | red | fuzz: a client under invented answers never takes a setting that was not checked; fuzz: a server under invented messages keeps its table and its promises; and 1 more |
| `option-join`: only the last piece of an option counts | `message.zig` | red | RFC 2131 section 4.1: options, then file, then sname, joined in that order; RFC 3396 section 8: a split option is one value; and 2 more |
| `option-length`: a fixed-size option may be shorter | `message.zig` | red | options of a fixed size: neither shorter nor longer |
| `overload-order`: sname is read before file | `message.zig` | red | RFC 2131 section 4.1: options, then file, then sname, joined in that order |
| `overload-value`: overload 0 is accepted | `message.zig` | red | messages that are refused |
| `cookie`: the magic cookie is not checked | `message.zig` | red | messages that are refused |
| `write-pieces`: the space for the pieces' headers is not counted | `message.zig` | red | fuzz: a server under invented messages keeps its table and its promises; options: those asked for, once, in that order; what does not fit is left out |
| `route-len`: a route's prefix may be longer than 32 | `message.zig` | red | RFC 3442: the examples of destination descriptors, both ways; fuzz: a client under invented answers never takes a setting that was not checked |
| `route-mask`: bits after a route's prefix stay | `message.zig` | red | RFC 3442: the examples of destination descriptors, both ways |
| `ip-checksum`: the IP header's checksum is not checked | `frame.zig` | red | fuzz: frames of random octets and every cut of a good one |
| `udp-checksum`: the UDP checksum is not checked | `frame.zig` | red | fuzz: frames of random octets and every cut of a good one |
| `udp-length`: the UDP length may go past the packet | `frame.zig` | red | fuzz: a client under invented answers never takes a setting that was not checked; fuzz: frames of random octets and every cut of a good one |
| `fragment`: fragments are read as whole | `frame.zig` | red | frames: a fragment is not a datagram |
| `client-xid`: the transaction id is not checked | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-chaddr`: another client's answer is taken | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-id-echo`: an answer with another client identifier is taken | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-servers`: servers not on the list are heard | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-ack-server`: an ack from a server not chosen is taken | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-ack-address`: an ack may bring another address | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-nak-server`: any server can end an exchange | `client.zig` | red | answers that are not for this exchange, this client or from a listed server |
| `client-nak-renew`: any server can end a lease that is being renewed | `client.zig` | red | while renewing, only the server that gave the lease can end it; while rebinding, any |
| `client-from`: a lease counts from the ack | `client.zig` | red | a lease counts from the request, and one without end needs no timers |
| `client-short`: leases may be as short as they like | `client.zig` | red | fuzz: a client under invented answers never takes a setting that was not checked; offers that no host could use |
| `client-t1`: any T1 is taken | `client.zig` | red | T1 and T2: the server's when they make sense, else a half and seven eighths |
| `client-t2`: T2 may be before T1 or after the end | `client.zig` | red | T1 and T2: the server's when they make sense, else a half and seven eighths; fuzz: a client under invented answers never takes a setting that was not checked |
| `client-dns`: name servers are not checked | `client.zig` | red | fuzz: a client under invented answers never takes a setting that was not checked; settings: what is unusable is left out, the rest stays |
| `client-route-loop`: routes to loopback and half the world are taken | `client.zig` | red | settings: what is unusable is left out, the rest stays |
| `client-static`: static_routes = false is ignored | `client.zig` | red | static_routes = false leaves only the default route |
| `client-routes-win`: the router option counts next to classless routes | `client.zig` | red | settings: what is unusable is left out, the rest stays |
| `client-mtu`: any MTU is taken | `client.zig` | red | settings: what is unusable is left out, the rest stays |
| `client-backoff`: retries do not slow down | `client.zig` | red | RFC 2131 section 4.1: 4, 8, 16, 32, 64 seconds between tries, give or take one |
| `client-renew-min`: renewals may be sent all the time | `client.zig` | red | RFC 2131 section 4.4.5: renewing halves the time left, not under a minute |
| `client-setback`: a refusal starts over at once | `client.zig` | red | refusals: each time it waits longer to start over; sim: an address in use elsewhere is declined, and another one taken after ten seconds |
| `client-reboot-keep`: an unanswered check gives the running lease up | `client.zig` | red | a running lease outlives an unanswered check after the link came back |
| `client-conflict-own`: its own ARP packets are conflicts | `client.zig` | red | RFC 5227 section 2.1.1: what is a conflict, and what is not |
| `client-conflict-probe`: another host's probe is no conflict | `client.zig` | red | RFC 5227 section 2.1.1: what is a conflict, and what is not |
| `client-anonymous-id`: an anonymous client sends its identifier | `client.zig` | red | sim: an anonymous client sends only what RFC 7844 lists |
| `client-anonymous-order`: an anonymous client's options keep their order | `client.zig` | red | sim: an anonymous client sends only what RFC 7844 lists |
| `client-anonymous-routes`: shuffled requests may put the router first | `client.zig` | red | sim: an anonymous client sends only what RFC 7844 lists |
| `server-mac`: a message may name another's MAC | `server.zig` | red | a client is who sent the frame, and has one individual Ethernet address |
| `server-relay`: any relay is answered | `server.zig` | red | attack: what other hosts send does not cost a client its lease; relays: only those configured; option 82 comes back last; a nak is broadcast |
| `server-routed`: a routed renewal may have another source | `server.zig` | red | relays: only those configured; option 82 comes back last; a nak is broadcast |
| `server-durable`: a lease is confirmed though it was not stored | `server.zig` | red | a lease that could not be stored is as it was before; journal: after a write that failed half way, later leases are still found; and 1 more |
| `server-clock`: a clock behind the journal is believed | `server.zig` | red | power: a clock that was reset neither stops time nor ends leases |
| `server-reserved`: reserved addresses go to anyone | `server.zig` | red | attack: what other hosts send does not cost a client its lease; reservations: by MAC or identifier, and never given to others |
| `server-steal`: fresh offers are taken back | `server.zig` | red | offers: free again after half a minute, reused after two seconds when all are out |
| `server-crowded`: the last addresses are leased for long | `server.zig` | red | leases of new clients are short when the pool is nearly full |
| `server-held`: anyone can release or decline a lease | `server.zig` | red | decline and release: only by the holder, to this server; a quarter of the pool at most |
| `server-held-place`: a lease can be given back from another MAC | `server.zig` | red | a client identifier sent by another host does not free or move the lease; attack: what other hosts send does not cost a client its lease |
| `server-move-place`: another MAC can change the lease for another | `server.zig` | red | a client identifier sent by another host does not free or move the lease; attack: what other hosts send does not cost a client its lease |
| `server-renew-place`: a renewal from another MAC takes the lease over | `server.zig` | red | a client identifier sent by another host does not free or move the lease; attack: what other hosts send does not cost a client its lease |
| `server-reflect`: answers go to any address that a message names | `server.zig` | red | attack: what other hosts send does not cost a client its lease; no answer leaves for an address outside the subnet |
| `server-name-writes`: another name with a renewal costs a write | `server.zig` | red | another name with every renewal costs no writes |
| `server-held-server`: messages for another server count | `server.zig` | red | decline and release: only by the holder, to this server; a quarter of the pool at most |
| `server-decline-cap`: declines can empty the pool | `server.zig` | red | decline and release: only by the holder, to this server; a quarter of the pool at most |
| `server-inform`: answers go to an address that did not ask | `server.zig` | red | inform: settings without a lease, to the address that asked |
| `server-nak-relay`: a relayed nak is not broadcast | `server.zig` | red | relays: only those configured; option 82 comes back last; a nak is broadcast |
| `server-silent`: unknown clients are refused, not ignored | `server.zig` | red | RFC 2131 section 4.3.2: requests in every state |
| `server-writes`: every renewal is written | `server.zig` | red | another name with every renewal costs no writes; renewing again and again writes nothing; a real renewal does |
| `server-slack`: a lease ends a second early on the server | `server.zig` | red | a lease ends when it was granted to, not a second before |
| `server-known`: known_only lets old clients in | `server.zig` | red | reservations: by MAC or identifier, and never given to others |
| `server-size`: answers may be larger than the client takes | `server.zig` | red | options: those asked for, once, in that order; what does not fit is left out |
| `table-close`: removing leaves later entries unreachable | `table.zig` | red | (hung) |
| `table-old-key`: a client keeps its older entry's key | `table.zig` | red | attack: what other hosts send does not cost a client its lease; table: a client that gets another address leaves the first one without an owner |
| `journal-crc`: damaged records are read | `journal.zig` | red | journal: one changed octet, anywhere, is noticed |
| `journal-broken`: after a failed write, more is added behind it | `journal.zig` | red | journal: after a write that failed half way, later leases are still found |
| `journal-growth`: the file grows forever | `journal.zig` | red | journal: written anew when it has grown, and leases of a changed configuration dropped |
| `v6-option-bounds`: an option may run past its field | `v6/message.zig` | red | v6 fuzz: a client under invented answers never takes what was not checked; v6 fuzz: a server under invented messages keeps its table and its promises; and 1 more |
| `v6-option-twice`: of an option that is there twice, the last counts | `v6/message.zig` | red | v6: messages that are refused |
| `v6-duid-length`: an identifier may be longer than 130 octets | `v6/message.zig` | red | v6: messages that are refused |
| `v6-prefix-item`: the length of a delegated prefix is read from another octet | `v6/message.zig` | red | attack: v6: what other hosts send does not cost a client its lease; v6 captured: every message reads as Wireshark reads it; and 5 more |
| `v6-client-xid`: the transaction id is not checked | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-id`: another client's answer is taken | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-id-anonymous`: an anonymous client does not mind being named | `v6/client.zig` | red | v6: an anonymous client sends only what RFC 7844 lists |
| `v6-client-servers`: servers not on the list are heard | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-chosen`: a reply from a server not chosen is taken | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-renew-server`: any server may answer a renewal | `v6/client.zig` | red | v6: what a renewal can do: end one address, bring another, say no |
| `v6-client-rapid`: a reply is taken without having asked for one | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-sol-max`: SOL_MAX_RT has no bounds | `v6/client.zig` | red | v6: SOL_MAX_RT counts within its bounds only, even with a refusal |
| `v6-client-preference`: the last advertisement wins | `v6/client.zig` | red | v6: the best advertisement of the first second is taken |
| `v6-client-iaid`: another association is taken for ours | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-kind`: a prefix that was not asked for is taken | `v6/client.zig` | red | v6: answers that are not for this exchange or this client |
| `v6-client-t1-t2`: T1 may be later than T2 | `v6/client.zig` | red | v6: addresses and prefixes that nobody can use |
| `v6-client-lifetimes`: preferred may be longer than valid | `v6/client.zig` | red | v6 fuzz: a client under invented answers never takes what was not checked; v6: addresses and prefixes that nobody can use |
| `v6-client-usable`: any address is taken | `v6/client.zig` | red | v6: addresses and prefixes that nobody can use |
| `v6-client-min-lease`: any lifetime is taken | `v6/client.zig` | red | v6: addresses and prefixes that nobody can use |
| `v6-client-busy`: a server can make the client renew all the time | `v6/client.zig` | red | v6: T1 and T2: the server's when they make sense, never all the time |
| `v6-client-ended`: an address with a lifetime of 0 is kept | `v6/client.zig` | red | v6: the link came back: confirm for addresses, rebind for a prefix; v6: what a renewal can do: end one address, bring another, say no |
| `v6-client-expiry`: addresses are kept after their end | `v6/client.zig` | red | v6 fuzz: a client under invented answers never takes what was not checked; v6: renewed at T1; without a server rebinds, expires, and comes back with the same address |
| `v6-client-bucket`: messages are not counted | `v6/client.zig` | red | v6: section 14.1: no more than 20 messages at once, whatever a server does |
| `v6-client-backoff`: the wait between tries does not grow | `v6/client.zig` | red | v6: RFC 8415 section 15: how long between solicits; v6: renewed at T1; without a server rebinds, expires, and comes back with the same address |
| `v6-client-most`: the wait between tries has no end | `v6/client.zig` | red | v6: RFC 8415 section 15: how long between solicits |
| `v6-client-first-wait`: the first solicit may wait less than a second | `v6/client.zig` | red | v6: RFC 8415 section 15: how long between solicits |
| `v6-client-setbacks`: conflicts are not answered more slowly | `v6/client.zig` | red | v6: a neighbour that claims every address slows the client down |
| `v6-client-shuffle`: an anonymous client's options have an order | `v6/client.zig` | red | v6: an anonymous client sends only what RFC 7844 lists |
| `v6-client-anonymous-iaid`: an anonymous client sends its own IAID | `v6/client.zig` | red | v6: an anonymous client sends only what RFC 7844 lists |
| `v6-client-dns`: any address can be a name server | `v6/client.zig` | red | v6 fuzz: a client under invented answers never takes what was not checked |
| `v6-server-relays`: anyone may be a relay agent | `v6/server.zig` | red | v6: section 19: through relay agents, and back the same way |
| `v6-server-depth`: relay agents may be nested without end | `v6/server.zig` | red | v6 fuzz: a server under invented messages keeps its table and its promises; v6: a relay chain has an end, and so has the answer |
| `v6-server-inner-link`: the outermost relay agent names the link | `v6/server.zig` | red | v6: section 19: through relay agents, and back the same way |
| `v6-server-source`: messages from other networks are answered | `v6/server.zig` | red | v6: section 16: messages a server discards |
| `v6-server-id-present`: a solicit may name a server | `v6/server.zig` | red | v6: section 16: messages a server discards |
| `v6-server-id`: messages for another server are taken | `v6/server.zig` | red | v6: section 16: messages a server discards |
| `v6-server-unicast`: unicast is answered like multicast | `v6/server.zig` | red | v6: section 16: messages a server discards |
| `v6-server-known`: strangers are served where only known clients are | `v6/server.zig` | red | v6: reservations: for their client, over a restart, and for nobody else |
| `v6-server-associations`: one message may ask for any number of leases | `v6/server.zig` | red | v6: a client gets a few leases per message, and the message always has an end |
| `v6-server-on-link`: NotOnLink is never said to a request | `v6/server.zig` | red | v6: request for an address of another link |
| `v6-server-rebind`: leases are made for a rebind where other servers may be | `v6/server.zig` | red | v6: section 18.3.5: rebind without a binding; v6: the link came back: confirm for addresses, rebind for a prefix |
| `v6-server-silent`: a server that is not authoritative ends another's leases | `v6/server.zig` | red | v6: section 18.3.5: rebind without a binding |
| `v6-server-times`: T1 and T2 are left at 0 | `v6/server.zig` | red | v6: section 18.3.4: renew: extended, wrong addresses ended, a new binding made |
| `v6-server-journal`: a lease that could not be stored is given | `v6/server.zig` | red | v6 power: every lease a client was told of is there after a cut, at any write; v6: nothing is promised that cannot be stored |
| `v6-server-renew-writes`: every request costs a write | `v6/server.zig` | red | v6: an offer costs no write; a lease is on the disk first; v6: renewing in another's name from elsewhere does not make the lease that place's |
| `v6-server-crowded`: leases are as long when the pool is nearly used up | `v6/server.zig` | red | v6: a full pool: told so; offers make room, leases do not |
| `v6-server-steal`: a fresh offer is taken away | `v6/server.zig` | red | v6: a full pool: told so; offers make room, leases do not |
| `v6-server-place`: addresses are given out in order | `v6/server.zig` | red | v6: addresses cannot be guessed from one another, and hints are honoured when free |
| `v6-server-reserved`: a reservation is given to others | `v6/server.zig` | red | v6: reservations: for their client, over a restart, and for nobody else |
| `v6-server-reserved-iid`: reserved interface identifiers are given out | `v6/server.zig` | red | v6: RFC 5453: reserved interface identifiers are not given out |
| `v6-server-renew-place`: a renewal from elsewhere takes the lease over | `v6/server.zig` | red | attack: v6: what other hosts send does not cost a client its lease; v6: renewing in another's name from elsewhere does not make the lease that place's |
| `v6-server-release-place`: a lease can be given back from elsewhere | `v6/server.zig` | red | attack: v6: what other hosts send does not cost a client its lease; v6: release and decline: by the holder only; and 1 more |
| `v6-server-release-address`: a release need not name the address | `v6/server.zig` | red | v6: release and decline: by the holder only |
| `v6-server-decline-cap`: every address can be declined | `v6/server.zig` | red | v6: declines cannot use a pool up |
| `v6-server-asked`: settings are sent without being asked for | `v6/server.zig` | red | v6: settings are sent when asked for |
| `v6-server-load`: leases of a changed configuration are kept | `v6/server.zig` | red | v6: leases of a changed configuration are dropped |
| `v6-resolv-link`: a link-local name server is written without its link | `resolv.zig` | red | v6: resolv.conf: a link-local name server has its link beside it |
