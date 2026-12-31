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

## More

- [How it works](docs/DESIGN.md): what is checked in messages from strangers, leases and power cuts, and where it
  differs from the RFCs
- [How it is tested](docs/TESTING.md), with `zig build test` and against other clients and servers

DHCP has no authentication in use: any host on the link can answer as a server.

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
