# Audit of zats

26 December 2026, of commit 49ec5694, by someone who did not write it. The fixes named here are in
the history of this directory since then. Zig 0.17.0 with the forge's patch, Linux x86_64; the tests on macOS (aarch64) too.

**Verdict: promote, for exactly this:** a NATS server on one machine for core messages, with a token or without,
in a network of one's own, and its client. JetStream as far as the README says, for data that can be made again: not
as the only place of a message. Not on a public network: there is no TLS.

## What was checked, and how

| | |
|---|---|
| README | rewritten: it promised more than there was |
| Source | all of `src/` read, asking what a client without a login, a client with one, a server that lies to the client, and a damaged file can do |
| Partner | nats-server 2.15.4 and nats-py 2.17.0. `tools/official_client.py` on both servers: the answers are the same but for the bytes of a stream |
| Against a model | `attack core`: 738,354 rounds of subscriptions, queue groups, limits and messages in pieces of any size; every message to whom it belongs and nobody else |
| Bytes | `attack bytes`: 469,553 rounds of damaged commands, API requests with any numbers, little memory |
| Files | `attack store`: 902,565 rounds of a log that is cut, damaged and opened again, against a model of what must be left |
| Streams | `attack streams`: 5,090,747 rounds of streams and consumers against a model |
| Mutations | 82 of 82 red ([MUTATIONS.md](MUTATIONS.md)) |

The attacks ran in ReleaseSafe for 30 minutes, before the last change of how the client sends and connects, two seeds of each and eight of `store`. Earlier runs
found two faults in the mended code, which are mended too: a request that failed for want of memory was counted twice,
and a damaged length could pass over good records of the log without a word.

## What was fixed

Each has a test.

- With `--token`, a client that sent no CONNECT could subscribe and publish.
- `PUB x 18446744073709551615`, before any login, ended the server. So did a subject of 900,000 tokens, and
  JetStream requests with large numbers.
- Commands that arrived together damaged each other's bytes.
- Payloads from 65,000 bytes to the promised 1 MiB were not delivered.
- Memory of closed connections stayed: 189 MiB after 3000. There was no limit for all connections together.
- 100,000 UNSUB took 19 s. Names chosen to collide in the hash tables made 25,000 SUB take 5 to 7 s;
  the tables are keyed with a secret now, and it takes 0.05 s.
- Lines that are not the protocol got no answer, and ids that are not numbers were ignored.
- JetStream kept pointers into a request that was gone. A stream's name could be a path. A message refused with
  `-NAK` many times was queued as often.
- The log: a message read moved the place where the next was written, and destroyed others; one damaged byte
  emptied the file. Now a damaged record costs itself, and what cannot be read is set aside.
- The client waited without an end for a server that took its bytes slowly, and on macOS for one that did not
  accept.
- The client did not notice the end of a connection, nor a refused login; it sent subjects with line ends in them,
  and ignored messages with headers.

## What stays

- Streams are there again only when they are created again; consumers begin anew.
- A damaged record of a deletion is skipped like others: then its message is there again.
- An answer to a publish comes before the message is on the disk: that takes up to a second, and a crash of the machine
  can lose what was confirmed in it.
- Everybody with the token may do everything, `$JS.API` included.
- A token in `--token` is seen by other users of the machine (`--token-file` keeps it from them). Any token is seen by
  whoever can read the network.
- Without a login set, who connects 1024 times and stays keeps others out. nats-server does the same at its limit.
- The server is one thread: a purge or a rewrite of a large log holds up everybody for as long as it takes.

## What was not checked

- macOS: only the tests were run there (247 of 249; two need Linux), not the attacks, the official client or the
  mutations. Zig 0.16: nothing was built with it.
- Speed against nats-server, and streams near the limits of 16 GiB and 1000 streams.
- A loss of power on a real disk: cuts were made in files.
