# zig_mdns

Multicast DNS (RFC 6762) and DNS-based service discovery (RFC 6763), asking and answering, in pure Zig: an engine without I/O, and `zmdns`, a tool like `dns-sd` for Linux and macOS.

The engine (`src/root.zig`) does no I/O and reads no clock. The caller supplies packets, a
millisecond clock that never goes back, an allocator and a random source. It compiles for x86_64
and aarch64 freestanding. DNS names and message framing come from `../zig_dns_server`.

## The tool

```sh
zmdns browse _http._tcp                       # list services, + when they come and - when they go
zmdns -1 resolve "Office Printer" _ipp._tcp   # host, port, attributes, addresses
zmdns query printer.local AAAA                # any record
zmdns types                                   # which service types there are
zmdns register "My Files" _http._tcp 8080 path=/files   # offer a service until interrupted
```

`zmdns --help` lists the options. Names in the output use the DNS escapes `\.`, `\\` and `\DDD`;
control characters and characters that reorder or hide text are always escaped.

## The engine

One `Engine` for each link, IPv4 and IPv6 together:

```zig
var e = try mdns.Engine.init(gpa, random, .{});
try e.setHost(now, "my-host", addresses);              // null: only ask
const id = try e.offer(now, .{ .instance = "My Files", .type = try .parse("_http._tcp"), .port = 8080 });
_ = try e.ask(now, try mdns.name.parse("_http._tcp.local"), .PTR);

while (true) {
    while (nextPacket()) |p| e.receive(now, p);        // source, port, multicast?, hops, bytes
    while (e.poll(now, &buf)) |out| send(out);         // to == null: both groups, port 5353, TTL 255
    while (e.nextEvent(now)) |event| handle(event);    // added, removed, claimed, renamed, overflow
    sleepUntil(e.nextWake());
}
```

The caller must give `Packet` its true source, and say whether it was sent to the multicast
group: the checks below rest on that. `src/net.zig` shows how on Linux and macOS.

What it does, with the sections of RFC 6762:

- **Claiming names** (8, 9): three probes, the tiebreak between simultaneous probes, announcements,
  a new name after a conflict ("Name (2)", "host-2"), at most one attempt in five seconds after
  fifteen conflicts in ten.
- **Answering** (6, 7): known answers are left out, also when they come in several packets; answers
  another host gave are not repeated; shared answers are delayed at random; each record is
  multicast at most once a second; legacy resolvers get answers they understand.
- **Asking** (5, 7): intervals that double up to an hour, refresh at 80 to 95 % of the lifetime,
  known answers listed, questions other hosts just asked not repeated.
- **Cache** (10): goodbye, cache-flush, reconfirmation. Only what was asked for is kept, and what
  such records point to.
- **Service discovery** (RFC 6763): instances, subtypes, attributes, the list of service types.

## Limits

| | default | |
|---|---|---|
| cached records, their bytes | 1024, 256 KiB | when full, whoever sent the most gives way first |
| lifetime believed | 75 minutes | |
| message read, sent | 8972, 1452 bytes | |
| services, questions | 64, 64 | at most 512 each |
| addresses, subtypes of a service | 16, 8 | |
| unicast answers | 20 a second | only to addresses on the link |
| our records compared with one message | 8192 | for its questions, its known answers and its answers |

Unicast responses are believed only for two seconds after a question that invited them, from an
address on the link, with 255 hops left (a null hop count is let through, so supply it).

Multicast DNS has no authentication: any machine on the link can answer for any name. Do not
base access decisions on what it says.

## Not supported

- Names outside `.local`, DNS over unicast to a server, wide-area service discovery.
- Records for other hosts (proxying), and records other than those of a host and its services.
- Watching other hosts' failures to answer (section 10.5); call `reconfirm` when a connection fails.
- NSEC records for reverse names; HINFO.
- Messages over the payload size: attributes are limited to what one packet holds.
- Names of 256 bytes: the limit is 255, as in unicast DNS.
- Goodbye for the entry in the list of service types, since other hosts may share it.
- In a legacy query, questions after the first that has an answer.
- A shared daemon: each `zmdns` holds its own sockets and cache. Where another responder has the
  port too, unicast answers are not asked for (section 15.1).
- Zigix: the engine compiles freestanding, but there is no socket layer for it here.

## Tests

```sh
zig build test                              # vectors, simulated links, hostile input, compile checks
zig build fuzz -Doptimize=ReleaseSafe && zig-out/bin/fuzz 40 1
zig-out/bin/fuzz flood 1 25                 # what others can make an engine send
zig-out/bin/fuzz cost                       # how long expensive messages take
zig build compare -Doptimize=ReleaseSafe && python3 -I tools/compare.py zig-out/bin/mdns-read 60 1
sudo python3 -I tools/avahi.py zig-out/bin/zmdns --python <python with zeroconf and dnspython>
```

`tools/compare.py` reads invented messages a second time, in Python written from the RFCs.
`tools/avahi.py` needs Linux, Avahi and root: it runs both in network namespaces with no way out.
`ANCHORS.md` says where the expected values come from, `MUTATIONS.md` which test guards which rule.
