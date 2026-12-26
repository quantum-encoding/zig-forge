# zig_dns_server

An authoritative DNS server that answers for the zone files it is given over UDP, TCP and TLS, and its parts as a library: messages, zone files, answers, and Ed25519 keys for DNSSEC.

It is not a resolver, does not sign zones and does not transfer them. IPv4 only.

- **Messages** (`src/protocol/`): reading and writing, with compressed names (RFC 1035).
- **Zone files** (`src/zones/`): RFC 1035 master files with `$ORIGIN` and `$TTL`, for A, AAAA, NS, CNAME, SOA, PTR, MX, TXT, SPF, SRV, CAA, DS, CDS, SSHFP, TLSA, SMIMEA, and any other type but DNAME as `TYPE123 \# …` (RFC 3597). A file with an error, `$INCLUDE` or `$GENERATE` is refused with its line; no record is left out in silence.
- **Answers** (`src/server/`): wildcards (RFC 4592), names without records (RFC 8020), referrals with glue, chains of CNAMEs inside a zone, EDNS(0) with at most 1232 bytes over UDP, one set of records for ANY (RFC 8482).
- **Limits**: over UDP, `--rate-limit` answers a second to one /24, beyond which half are only "ask over TCP" and half are not sent. Over TCP and TLS, 256 connections, 32 from one address, and a time limit for each query and answer.
- **TCP and TLS** (`src/transport/dot.zig`): RFC 7766 and RFC 7858, the latter on the in-tree TLS 1.3 server `../zig_tls` ([audit](../zig_tls/AUDIT.md)). Certificates are Ed25519 or ECDSA P-256. Queries are answered in their order, without padding (RFC 8467).
- **DNSSEC keys** (`src/security/dnssec.zig`): key tag, DS and signature over given bytes, for Ed25519 (RFC 8080).

## Build and run

```sh
zig build              # dns-server
zig build test
dns-server -b 127.0.0.1 -p 5353 -z example.com.zone
dns-server --dot --tls-cert chain.pem --tls-key key.pem -z example.com.zone
dns-server --help
```

Without zones every query is refused. Zones are read once, at the start.

## Library

```zig
const dns = @import("dns");

var zones = dns.ZoneStore.init(allocator);
defer zones.deinit();
try zones.loadFile(io, "example.com.zone", .{}, null);

var server = dns.Server.init(allocator, &zones, .{ .listen_addr = "127.0.0.1", .port = 5353, .tcp_port = 5353 });
defer server.deinit();
try server.start();
try server.run();
```

`dns.QueryHandler.answer` makes an answer without any socket.

## Tests

`zig build test`. What was compared with other servers, and what was not looked at, is in [AUDIT.md](AUDIT.md).
