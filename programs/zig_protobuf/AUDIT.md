# Audit of zig_protobuf

26 December 2026, of commit 31c1cfaf, by someone who did not write it. The fixes named here are in
the commits before the one that adds this file. Zig 0.17.0 with the forge's patch, Linux x86_64.

**Verdict: promote, for exactly this:** reading and writing Protocol Buffers of proto2, proto3 and edition
2023 in the binary and JSON forms, with the code that `zprotoc` generates; `zprotoc` for .proto files; the
gRPC client and server, one connection each. `../zig_http2` below them has its own audit.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the limits against the source |
| Source | all of `src/` and the tools read, asking what the writer of a message, a JSON text, a .proto file, a client or a server can do |
| Conformance | the suite of protobuf 37.1 again: 5,786 pass, none fails, 4 skipped; the text format is not supported |
| Another reader | `tools/codec.py`, written for this: 1.6 million binary messages, random and damaged, and 2.9 million JSON texts to this library and to Google's Python runtime. No difference but those below |
| Clients that cost much | `grpc-attack`, written for this: five floods, whole and in small pieces, with a client that reads and one that does not |
| The author's fuzzers, new seeds | `protobuf-fuzz` 27.8 million inputs, `grpc-fuzz` 294,000 conversations, ReleaseSafe, no finding |
| Mutations | the author's 62 and 2 new ones: 64 of 64 red ([MUTATIONS.md](MUTATIONS.md)) |

The tests are 54, all pass.

## What was fixed

It has a test that failed before.

- A gRPC client that began calls and did not read how they ended made the server hold the answers without a
  limit: 24.5 MiB after 32 MiB of requests. Flow control does not cover headers, and a client that takes an
  octet now and then never met `write_timeout_ms`. Beyond 4 MiB (`max_unsent`) the connection is given
  up, and nothing more is heard from it.
- `Status.message` was described as UTF-8. From a peer it can be anything, control characters too.

## What stays

- 1 MiB of answers can wait in each of 100 calls, and one answer may be larger: a service that sends what the
  client names a size for held 287 MiB for 100 requests of 41 octets. A server bounds what it answers.
- A call without a deadline lasts as long as its client answers pings.
- One HEADERS frame of 17 octets costs the server about 3 µs: 1 MiB of them 0.2 s.
- Differences from Google's Python that are meant: a length may be written in up to ten octets, as in Go,
  where C++ takes five; the limit of nesting is 100 messages, there 101; strings of proto2 that are not
  UTF-8 are not written as JSON; in JSON `true` is not a number, nor is a number beyond 32 bits an enum value.

## What was not checked

- The author's comparisons with protoc over googleapis and with grpc-go were not run again.
- How much stack 100 nested messages take when the message types are large.
- Editions after 2023, which are refused.
- Platforms other than Linux x86_64; the freestanding build was only compiled.
