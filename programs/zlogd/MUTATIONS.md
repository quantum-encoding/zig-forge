# Mutation tests

Each mutation breaks one rule in the source and runs the tests. It must compile, and at least one
test must fail. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zlogd
```

The list is `tools/mutations.json`. The test file named there runs first and the whole suite only if
that stays green, so "tests red" counts that file's tests. Recorded 25 Dec 2026 with Zig 0.17.0 (patched
forge toolchain): 65 mutations, 65 red. `5424-timestamp`, the three `time-` ones, `kmsg-escape` and
`storage-symlink` were run again after the code or tests they touch had changed.

Four mutations survived at first and showed what the tests missed:

- `seq-backwards`: nothing put a valid older frame after a newer one.
- `rotate-no-sync`: the crash test looked only at the last durable entry, not for holes before it.
- `rotate-header-sync`: nothing checked that a segment's header is durable before its entries.
- `5424-timestamp`: RFC 5424's example of an invalid timestamp is also too long, so the length limit
  refused it before the timestamp was looked at.

The tests found two defects while they were being written: recovery took a torn frame that had been
moved to the next block for whole entries, and formatting the smallest possible time overflowed. The live
test found that SIGTERM hung while a service's inherited pipe was open.

| mutation | file | result | tests red |
|---|---|---|---|
| `frame-crc`: a frame with a wrong checksum is read | `src/format.zig` | red | 3: a frame hidden in a message is never read as an entry, whatever is damaged around it; damage in the middle costs the rest of its block and is reported; recovery keeps whole entries that lie behind a damaged one in the last block |
| `frame-crc-head`: the checksum does not cover the frame head | `src/format.zig` | red | 6: a full disk: the entry is refused, nothing of it stays, and the log goes on when there is room; an older frame after a newer one is damage, not an entry; chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head; and 3 more |
| `frame-cross-block`: a frame may cross a block boundary | `src/format.zig` | red | 3: chain: removed entries and segments are found; damage in the middle costs the rest of its block and is reported; size limits: the total stays under the maximum and the oldest go first |
| `frame-length`: the payload length is not limited | `src/format.zig` | red | 2: a frame hidden in a message is never read as an entry, whatever is damaged around it; fuzz: any bytes as a segment are read without a crash and without an endless loop |
| `chain-order`: the chain leaves out the previous value | `src/format.zig` | red | 1: chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head |
| `chain-payload`: the chain leaves out the payload | `src/format.zig` | red | 1: chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head |
| `resync-anywhere`: after damage the reader looks for the next frame magic instead of the next block | `src/reader.zig` | red | 3: a frame hidden in a message is never read as an entry, whatever is damaged around it; damage in the middle costs the rest of its block and is reported; recovery keeps whole entries that lie behind a damaged one in the last block |
| `damage-silent`: damage is skipped without a report | `src/reader.zig` | red | 1: damage in the middle costs the rest of its block and is reported |
| `seq-backwards`: an old entry behind a newer one is accepted | `src/reader.zig` | red | 1: an older frame after a newer one is damage, not an entry |
| `recover-no-cut`: the torn tail is left in place and written after | `src/log.zig` | red | 3: crash: a cut at every operation and every byte of every write loses only what was not synced; crash: rotation and removal of old segments, cut at every operation; crash: unsynced sectors lost, zeroed or replaced by noise in any combination |
| `recover-cut-everything`: whole entries behind a damaged one are cut off | `src/log.zig` | red | 1: recovery keeps whole entries that lie behind a damaged one in the last block |
| `recover-pad-magic`: a torn frame in a new block is taken for whole entries | `src/log.zig` | red | 2: crash: rotation and removal of old segments, cut at every operation; crash: a second cut during recovery |
| `recover-seq`: numbering restarts after recovery | `src/log.zig` | red | 5: crash: a cut at every operation and every byte of every write loses only what was not synced; crash: rotation and removal of old segments, cut at every operation; crash: a second cut during recovery; and 2 more |
| `recover-chain`: the chain restarts after recovery | `src/log.zig` | red | 5: crash: a cut at every operation and every byte of every write loses only what was not synced; crash: rotation and removal of old segments, cut at every operation; crash: a second cut during recovery; and 2 more |
| `torn-header`: a half-made segment is kept | `src/log.zig` | red | 3: crash: a cut at every operation and every byte of every write loses only what was not synced; crash: rotation and removal of old segments, cut at every operation; crash: a second cut during recovery |
| `rotate-header-sync`: the header of a new segment is not synced | `src/log.zig` | red | 1: crash: unsynced sectors lost, zeroed or replaced by noise in any combination |
| `rotate-names-sync`: the name of a new segment is not synced | `src/log.zig` | red | 1: crash: unsynced sectors lost, zeroed or replaced by noise in any combination |
| `rotate-no-sync`: rotation does not sync the old segment | `src/log.zig` | red | 1: crash: unsynced sectors lost, zeroed or replaced by noise in any combination |
| `append-no-undo`: a write that failed half way is left | `src/log.zig` | red | 1: a full disk: the entry is refused, nothing of it stays, and the log goes on when there is room |
| `append-undo-failed`: the segment stays open when the undo fails | `src/log.zig` | red | 1: a full disk: the entry is refused, nothing of it stays, and the log goes on when there is room |
| `sync-failed`: the segment is used again after a failed sync | `src/log.zig` | red | 1: after a failed sync the segment is not trusted again |
| `limit-total`: the total size limit is not applied | `src/log.zig` | red | 1: size limits: the total stays under the maximum and the oldest go first |
| `limit-count`: the segment count limit is not applied | `src/log.zig` | red | 1: the segment count limit holds |
| `limit-segment`: a segment grows past its limit | `src/log.zig` | red | 2: a full disk during rotation leaves no half-made segment; size limits: the total stays under the maximum and the oldest go first |
| `verify-altered`: a wrong chain value is not reported | `src/verify.zig` | red | 1: chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head |
| `verify-missing`: missing entries are not reported | `src/verify.zig` | red | 1: chain: removed entries and segments are found |
| `verify-expect`: a recorded head is not compared | `src/verify.zig` | red | 1: chain: an entry changed with a correct checksum is found, and rewriting the rest is found only by a recorded head |
| `entry-value-length`: a field value may run past the entry | `src/entry.zig` | red | 1: fuzz: entry decoder |
| `storage-symlink`: a symbolic link is followed | `src/std_storage.zig` | red | 1: a symbolic link in a segment's place is not followed |
| `pri-range`: a priority over 191 is accepted | `src/syslog.zig` | red | 2: fuzz: message parsers; priorities: RFC 5424 §6.2.1 |
| `pri-zero`: a priority may start with 0 | `src/syslog.zig` | red | 1: priorities: RFC 5424 §6.2.1 |
| `5424-timestamp`: a bad timestamp is accepted | `src/syslog.zig` | red | 1: RFC 5424 grammar: messages that break it are kept whole |
| `5424-bracket`: an unescaped ']' in a value is accepted | `src/syslog.zig` | red | 1: RFC 5424 grammar: messages that break it are kept whole |
| `5424-bom`: the BOM stays in the text | `src/syslog.zig` | red | 2: RFC 5424 §6.5 example 1; RFC 5424 §6.5 examples 3 and 4: structured data, with and without a message |
| `5424-sd-name`: names in structured data may be longer than 32 | `src/syslog.zig` | red | 1: RFC 5424 grammar: messages that break it are kept whole |
| `sd-escape`: a backslash before any character is removed | `src/syslog.zig` | red | 1: RFC 5424 §6.3.3: escapes, and a backslash that escapes nothing stays |
| `bsd-host`: a hostname is taken for part of the text | `src/syslog.zig` | red | 2: RFC 3164 §5.4 examples; datagrams captured from util-linux logger |
| `bsd-address`: an address before a tagless message is not a hostname | `src/syslog.zig` | red | 1: RFC 3164 §5.4 examples |
| `time-offset`: the zone offset is added instead of subtracted | `src/time.zig` | red | 1: RFC 5424 §6.2.3.1 timestamps |
| `time-second-60`: a leap second is accepted | `src/time.zig` | red | 1: RFC 5424 §6.2.3.1 timestamps |
| `time-civil`: centuries are not corrected | `src/time.zig` | red | 1: times agree with CPython's datetime |
| `kmsg-escape`: kernel escapes are left in the text | `src/kmsg.zig` | red | 1: /dev/kmsg: the example in Documentation/ABI/testing/dev-kmsg |
| `claims-kern`: a sender may use the kernel facility | `src/ingest.zig` | red | 1: a datagram becomes one entry: the kernel's word and the sender's kept apart |
| `claims-pid`: the sender's pid is stored as the attested one | `src/ingest.zig` | red | 3: a datagram becomes one entry: the kernel's word and the sender's kept apart; no sender can produce an attested field; structured data becomes fields, unescaped |
| `kmsg-source`: a record written by a process counts as the kernel | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-repeat`: kernel records are stored again after a restart | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-gap`: overwritten kernel records are not mentioned | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-time`: kernel records get the time they were read | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `unit-removed`: a unit outlives its registration | `src/ingest.zig` | red | 1: a registered process's datagrams carry its unit until it is removed |
| `line-limit`: a line is cut without saying so | `src/ingest.zig` | red | 1: output lines longer than the limit come in marked pieces |
| `line-last`: an unfinished last line is lost | `src/ingest.zig` | red | 1: output lines: any split of the stream gives the same lines |
| `lost-uncounted`: entries that could not be written are not counted | `src/ingest.zig` | red | 1: entries lost to a full disk are counted and reported once there is room |
| `limit-off`: the rate limit does nothing | `src/ratelimit.zig` | red | 4: rate limit: frequent small steps of time still refill; rate limit: large messages cost more; rate limit: more senders than the table holds; and 1 more |
| `limit-size`: size does not count towards the limit | `src/ratelimit.zig` | red | 1: rate limit: large messages cost more |
| `limit-refill`: time under a thousandth of a unit is thrown away | `src/ratelimit.zig` | red | 1: rate limit: frequent small steps of time still refill |
| `limit-table`: senders beyond the table are not limited | `src/ratelimit.zig` | red | 1: rate limit: more senders than the table holds |
| `text-newline`: a newline is printed as it is | `src/render.zig` | red | 2: text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `text-backslash`: a backslash is not doubled | `src/render.zig` | red | 1: text: one line, whatever the message holds |
| `text-bidi`: text reordering characters are printed | `src/render.zig` | red | 2: text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `text-c1`: C1 control characters are printed | `src/render.zig` | red | 2: text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `filter-unit`: --unit matches a claimed name | `src/filter.zig` | red | 1: filter |
| `bind-live`: a live socket is replaced | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `bind-file`: a file in the way is removed | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `no-passcred`: credentials are not asked for | `src/linux.zig` | red | 1: receive: the kernel's credentials; attached descriptors are never kept |
| `receive-cut`: a cut datagram is not marked | `src/linux.zig` | red | 1: receive: a datagram longer than the buffer is marked cut |
