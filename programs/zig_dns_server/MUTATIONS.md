# Mutations

Each row breaks one check in the source; `red` means that `zig build test` then fails. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Result |
|---|---|---|
| `src/server/server.zig` | an answer is answered | red |
| `src/server/server.zig` | other opcodes are taken for queries | red |
| `src/server/server.zig` | several questions | red |
| `src/server/server.zig` | records in a query's answer section | red |
| `src/server/server.zig` | bytes after the query | red |
| `src/server/server.zig` | a second OPT | red |
| `src/server/server.zig` | class not looked at | red |
| `src/server/server.zig` | transfers and such answered | red |
| `src/server/server.zig` | a client's size is not raised to 512 | red |
| `src/server/server.zig` | a client's size is not limited | red |
| `src/server/server.zig` | 512 without EDNS | red |
| `src/server/server.zig` | BADVERS | red |
| `src/server/server.zig` | DS asked of the child | red |
| `src/server/server.zig` | a referral is authoritative | red |
| `src/server/server.zig` | no code at the end of a chain | red |
| `src/server/server.zig` | ANY gives everything there is no one type for | red |
| `src/server/server.zig` | a set cut in two | red |
| `src/server/server.zig` | TC | red |
| `src/server/server.zig` | no glue | red |
| `src/server/server.zig` | negative TTL | red |
| `src/server/server.zig` | DO not returned | red |
| `src/server/server.zig` | only-truncated keeps the counts | red |
| `src/server/server.zig` | only-truncated keeps the records | red |
| `src/server/server.zig` | the limit is for each address, not network | red |
| `src/server/server.zig` | the limit | red |
| `src/server/server.zig` | the second does not end | red |
| `src/zones/zone.zig` | records outside the zone | red |
| `src/zones/zone.zig` | a CNAME with others | red |
| `src/zones/zone.zig` | others with a CNAME | red |
| `src/zones/zone.zig` | names between have no node | red |
| `src/zones/zone.zig` | below a cut answered | red |
| `src/zones/zone.zig` | the lowest cut, not the highest | red |
| `src/zones/zone.zig` | a wildcard of any encloser | red |
| `src/zones/zone.zig` | parentheses do not join | red |
| `src/zones/zone.zig` | an open parenthesis at the end | red |
| `src/zones/zone.zig` | \# not checked by type | red |
| `src/zones/zone.zig` | trailing data | red |
| `src/zones/zone.zig` | signs and underscores in numbers | red |
| `src/zones/zone.zig` | no room for the data | red |
| `src/zones/zone.zig` | a longer label | red |
| `src/zones/zone.zig` | leading zeros | red |
| `src/zones/zone.zig` | no name servers | red |
| `src/protocol/parser.zig` | size of an MX | red |
| `src/protocol/parser.zig` | pointers go forward | red |
| `src/protocol/types.zig` | room for an SOA | red |
| `src/protocol/types.zig` | DNAME and questions' types in zones | red |
| `src/protocol/types.zig` | a name's last bytes, not its labels | red |
| `src/transport/dot.zig` | limit for each client | red |
| `src/transport/dot.zig` | the wait for a client that takes nothing | red |
| `src/security/dnssec.zig` | key tag's carry | red |
| `src/security/dnssec.zig` | key tag's order | red |
| `src/security/dnssec.zig` | DS of a name as written | red |
