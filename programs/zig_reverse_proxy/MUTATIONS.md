# Mutations

Each row breaks one check in the source; `red` means that `zig build test` then fails. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Result |
|---|---|---|
| `src/http/parser.zig` | words after the version | red |
| `src/http/parser.zig` | any method | red |
| `src/http/parser.zig` | two hosts | red |
| `src/http/parser.zig` | no host | red |
| `src/http/parser.zig` | any host | red |
| `src/http/parser.zig` | any character in a target | red |
| `src/http/parser.zig` | two lengths | red |
| `src/http/parser.zig` | two codings | red |
| `src/http/parser.zig` | length and chunks, or chunks in HTTP/1.0 | red |
| `src/http/parser.zig` | a response with length and chunks | red |
| `src/http/parser.zig` | a response's lengths differ | red |
| `src/http/parser.zig` | a body for HEAD | red |
| `src/http/parser.zig` | Connection as one word | red |
| `src/http/parser.zig` | headers named in Connection stay | red |
| `src/http/parser.zig` | any header name | red |
| `src/http/parser.zig` | control characters in values | red |
| `src/http/parser.zig` | numbers by parseInt | red |
| `src/http/parser.zig` | parameters hide dots | red |
| `src/http/parser.zig` | decoded once | red |
| `src/http/parser.zig` | dots | red |
| `src/http/parser.zig` | backslash | red |
| `src/http/parser.zig` | control characters in a path | red |
| `src/http/parser.zig` | two slashes | red |
| `src/net.zig` | a chunk without its end | red |
| `src/net.zig` | any trailer | red |
| `src/net.zig` | CR without LF ends a chunk's line | red |
| `src/net.zig` | control characters in a chunk's line | red |
| `src/net.zig` | blank after a chunk's size | red |
| `src/net.zig` | the limit on chunks together | red |
| `src/net.zig` | the limit | red |
| `src/net.zig` | the budget | red |
| `src/net.zig` | the budget is not given back | red |
| `src/net.zig` | the deadline | red |
| `src/proxy/backend.zig` | a kept connection is not looked at | red |
| `src/proxy/backend.zig` | no rest | red |
| `src/proxy/backend.zig` | no end of the rest | red |
| `src/proxy/backend.zig` | weights | red |
| `src/lib.zig` | extra bytes from a backend | red |
| `src/lib.zig` | closed backends are kept | red |
| `src/lib.zig` | another protocol | red |
| `src/lib.zig` | the client's word for its address | red |
| `src/lib.zig` | names with _ | red |
| `src/lib.zig` | X-Real-IP | red |
| `src/lib.zig` | TRACE | red |
| `src/lib.zig` | the limit for each client | red |
| `src/lib.zig` | a body after HEAD | red |
| `src/lib.zig` | no 100 Continue | red |
| `src/lib.zig` | 100 Continue for too much | red |
| `src/proxy/router.zig` | hosts with port | red |
| `src/proxy/router.zig` | hosts by case | red |
| `src/proxy/router.zig` | a pattern's ends overlap | red |
| `src/http/parser.zig` | a broken escape ends the second look | red |
| `src/http/parser.zig` | broken escapes in a path | red |
