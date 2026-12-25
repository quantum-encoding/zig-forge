# Mutation tests

Each mutation breaks one rule in the source and runs the tests. It must compile, and at least one
test must fail. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig      # from programs/zlogd
```

The list is `tools/mutations.json`. The test file named there runs first and the whole suite only if
that stays green, so "tests red" counts that file's tests. Recorded 25 Dec 2026 with Zig 0.17.0 (patched
forge toolchain): 129 mutations, 129 red; the 65 up to `receive-cut` are the author's, the rest the
audit's (AUDIT.md). Those of `src/linux.zig` were run again after its last change. `MUTATE_JOBS=5` runs five
at a time.

Four mutations survived at first and showed what the tests missed:

- `seq-backwards`: nothing put a valid older frame after a newer one.
- `rotate-no-sync`: the crash test looked only at the last durable entry, not for holes before it.
- `rotate-header-sync`: nothing checked that a segment's header is durable before its entries.
- `5424-timestamp`: RFC 5424's example of an invalid timestamp is also too long, so the length limit
  refused it before the timestamp was looked at.

The audit's list had two more: `trim-nul`, as no captured datagram ended with a NUL, and
`recover-dirty`, as nothing checked that entries found on opening are synced. A third survivor was
code that could not run, and is gone.

Of the 19 for the two logs (from `stream-root` on) two survived at first: `day-forgotten`, as nothing
filled the table after a sender had used its space, and `day-report-free`, as nothing looked at what a
report costs.

The tests found two defects while they were being written: recovery took a torn frame that had been
moved to the next block for whole entries, and formatting the smallest possible time overflowed. The live
test found that SIGTERM hung while a service's inherited pipe was open.

| mutation | file | result | tests red |
|---|---|---|---|
| `frame-crc`: a frame with a wrong checksum is read | `src/format.zig` | red | 3: a frame hidden in a message is never read as an entry, whatever is damaged around it; damage in the middle costs the rest of its block and is reported; recovery keeps whole entries that lie behind a damaged one in the last block |
| `frame-crc-head`: the checksum does not cover the frame head | `src/format.zig` | red | 9: a full disk: the entry is refused, nothing of it stays, and the log goes on when there is room; a segment header is taken only as README.md describes it; an older frame after a newer one is damage, not an entry; and 6 more |
| `frame-cross-block`: a frame may cross a block boundary | `src/format.zig` | red | 4: chain: removed entries and segments are found; damage in the middle costs the rest of its block and is reported; size limits: the total stays under the maximum and the oldest go first; and 1 more |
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
| `limit-segment`: a segment grows past its limit | `src/log.zig` | red | 3: a full disk during rotation leaves no half-made segment; growth: exactly what appending adds, with padding and new segments; size limits: the total stays under the maximum and the oldest go first |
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
| `bsd-address`: an address before a tagless message is not a hostname | `src/syslog.zig` | red | 2: RFC 3164 §5.4 examples; an address after the timestamp is the sender's host |
| `time-offset`: the zone offset is added instead of subtracted | `src/time.zig` | red | 1: RFC 5424 §6.2.3.1 timestamps |
| `time-second-60`: a leap second is accepted | `src/time.zig` | red | 1: RFC 5424 §6.2.3.1 timestamps |
| `time-civil`: centuries are not corrected | `src/time.zig` | red | 1: times agree with CPython's datetime |
| `kmsg-escape`: kernel escapes are left in the text | `src/kmsg.zig` | red | 1: /dev/kmsg: the example in Documentation/ABI/testing/dev-kmsg |
| `claims-kern`: a sender may use the kernel facility | `src/ingest.zig` | red | 1: a datagram becomes one entry: the kernel's word and the sender's kept apart |
| `claims-pid`: the sender's pid is stored as the attested one | `src/ingest.zig` | red | 3: a datagram becomes one entry: the kernel's word and the sender's kept apart; no sender can produce an attested field; structured data becomes fields, unescaped |
| `kmsg-source`: a record written by a process counts as the kernel | `src/ingest.zig` | red | 2: kernel records: injected priorities, records that are too long, and a flood; kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-repeat`: kernel records are stored again after a restart | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-gap`: overwritten kernel records are not mentioned | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `kmsg-time`: kernel records get the time they were read | `src/ingest.zig` | red | 1: kernel records: source, time of the event, dictionary, gaps, no repeats |
| `unit-removed`: a unit outlives its registration | `src/ingest.zig` | red | 1: a registered process's datagrams carry its unit until it is removed |
| `line-limit`: a line is cut without saying so | `src/ingest.zig` | red | 2: output lines longer than the limit come in marked pieces; service output: the rest of a long line keeps its severity and is not searched for another |
| `line-last`: an unfinished last line is lost | `src/ingest.zig` | red | 1: output lines: any split of the stream gives the same lines |
| `lost-uncounted`: entries that could not be written are not counted | `src/ingest.zig` | red | 1: entries lost to a full disk are counted and reported once there is room |
| `limit-off`: the rate limit does nothing | `src/ratelimit.zig` | red | 5: kernel records: injected priorities, records that are too long, and a flood; rate limit: frequent small steps of time still refill; rate limit: large messages cost more; and 2 more |
| `limit-size`: size does not count towards the limit | `src/ratelimit.zig` | red | 2: kernel records: injected priorities, records that are too long, and a flood; rate limit: large messages cost more |
| `limit-refill`: time under a thousandth of a unit is thrown away | `src/ratelimit.zig` | red | 1: rate limit: frequent small steps of time still refill |
| `limit-table`: senders beyond the table are not limited | `src/ratelimit.zig` | red | 1: rate limit: more senders than the table holds |
| `text-newline`: a newline is printed as it is | `src/render.zig` | red | 3: JSON: attested and claimed apart, repeated names kept, not UTF-8 as numbers; text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `text-backslash`: a backslash is not doubled | `src/render.zig` | red | 2: JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same; text: one line, whatever the message holds |
| `text-bidi`: text reordering characters are printed | `src/render.zig` | red | 3: JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same; text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `text-c1`: C1 control characters are printed | `src/render.zig` | red | 3: JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same; text: escaping is safe for any bytes; text: one line, whatever the message holds |
| `filter-unit`: --unit matches a claimed name | `src/filter.zig` | red | 1: filter |
| `bind-live`: a live socket is replaced | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `bind-file`: a file in the way is removed | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `no-passcred`: credentials are not asked for | `src/linux.zig` | red | 2: a datagram comes with the process that sent it; receive: the kernel's credentials; attached descriptors are never kept |
| `receive-cut`: a cut datagram is not marked | `src/linux.zig` | red | 1: receive: a datagram longer than the buffer is marked cut |
| `json-c1`: JSON output carries C1 controls and reordering marks raw | `src/render.zig` | red | 1: JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same |
| `json-pair`: a surrogate pair is computed wrongly | `src/render.zig` | red | 1: JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same |
| `json-quote`: a quote ends the JSON string | `src/render.zig` | red | 2: JSON: attested and claimed apart, repeated names kept, not UTF-8 as numbers; JSON: nothing that moves a terminal's cursor or reorders text is written raw, and the string is the same |
| `piece-severity`: a severity is read from the middle of a long line | `src/ingest.zig` | red | 1: service output: the rest of a long line keeps its severity and is not searched for another |
| `piece-forgets`: the rest of a long line gets the default severity | `src/ingest.zig` | red | 1: service output: the rest of a long line keeps its severity and is not searched for another |
| `piece-limited`: a dropped piece leaves the severity of the line behind | `src/ingest.zig` | red | 1: service output: the rest of a long line keeps its severity and is not searched for another |
| `kernel-length`: a kernel record of any length is unescaped into the buffer | `src/ingest.zig` | red | 1: kernel records: injected priorities, records that are too long, and a flood |
| `kernel-limit`: kernel messages are not rate limited | `src/ingest.zig` | red | 1: kernel records: injected priorities, records that are too long, and a flood |
| `urgent`: critical messages do not hurry the sync | `src/ingest.zig` | red | 1: service output: unit, severity prefix |
| `limit-by-pid`: each process has a rate limit of its own | `src/ingest.zig` | red | 2: rate limit: one sender's flood is cut and reported, others are not touched; what the daily limit drops is reported, once an hour and out of the same space |
| `register-extra`: words after a registration are ignored | `src/ingest.zig` | red | 1: registration lines |
| `report-early`: dropped messages are reported one by one | `src/ratelimit.zig` | red | 1: rate limit: one sender's flood is cut and reported, others are not touched |
| `report-overflow`: what the shared bucket drops is not reported | `src/ratelimit.zig` | red | 1: rate limit: more senders than the table holds |
| `pid-length`: a claimed pid may be longer than 32 bytes | `src/syslog.zig` | red | 1: a tag of 64 bytes and a pid of 32 are the longest |
| `sd-space`: text may follow structured data without a space | `src/syslog.zig` | red | 1: RFC 5424 grammar: messages that break it are kept whole |
| `header-length`: a header field may have any length | `src/syslog.zig` | red | 1: RFC 5424 grammar: messages that break it are kept whole |
| `trim-nul`: the NUL glibc ends a message with is kept | `src/syslog.zig` | red | 1: the NUL and newlines a message ends with are not part of it |
| `time-range`: a month may have a day too many | `src/time.zig` | red | 2: RFC 5424 §6.2.3.1 timestamps; times people type |
| `kmsg-facility`: an injected facility wraps round to the kernel | `src/kmsg.zig` | red | 1: kernel records: injected priorities, records that are too long, and a flood |
| `message-cut-silent`: a cut message is not flagged | `src/entry.zig` | red | 1: sizes: a huge message is cut, a hostile number of fields is dropped, both flagged |
| `fields-unlimited`: an entry may have any number of fields | `src/entry.zig` | red | 1: sizes: a huge message is cut, a hostile number of fields is dropped, both flagged |
| `unit-dot`: a unit name may begin with a dot | `src/entry.zig` | red | 2: registration lines; unit names |
| `decode-source`: an entry may name any source | `src/entry.zig` | red | 1: an entry is taken only as README.md describes it |
| `decode-flags`: reserved flags are ignored | `src/entry.zig` | red | 1: an entry is taken only as README.md describes it |
| `decode-twice`: a field may be given twice | `src/entry.zig` | red | 1: an entry is taken only as README.md describes it |
| `decode-int`: an integer may have any size | `src/entry.zig` | red | 1: an entry is taken only as README.md describes it |
| `decode-rest`: bytes after the last field are ignored | `src/entry.zig` | red | 2: an entry is taken only as README.md describes it; fuzz: entry decoder |
| `header-crc`: a segment header is not checked | `src/format.zig` | red | 1: a segment header is taken only as README.md describes it |
| `header-version`: a later format is read as this one | `src/format.zig` | red | 1: a segment header is taken only as README.md describes it |
| `header-reserved`: reserved header bytes are ignored | `src/format.zig` | red | 1: a segment header is taken only as README.md describes it |
| `frame-padding`: the bytes after a frame are not checked | `src/format.zig` | red | 1: a segment header is taken only as README.md describes it |
| `options-total`: one segment may be larger than the whole | `src/log.zig` | red | 1: options that cannot hold are refused |
| `recover-dirty`: entries found after a crash are not synced again | `src/log.zig` | red | 1: the first sync after opening makes the entries found there durable |
| `rotate-remains`: a segment that could not be finished stays | `src/log.zig` | red | 1: a full disk during rotation leaves no half-made segment |
| `verify-link`: a segment need not continue the one before | `src/verify.zig` | red | 1: verify: a segment under another's number, or that does not continue the one before, is reported |
| `verify-number`: a segment may lie under another number | `src/verify.zig` | red | 1: verify: a segment under another's number, or that does not continue the one before, is reported |
| `verify-entry`: contents that are not an entry are not reported | `src/verify.zig` | red | 1: verify: a frame that is right around contents that are not an entry |
| `storage-replace`: a new segment replaces a file | `src/std_storage.zig` | red | 1: a new segment never replaces a file, and only a regular file is one |
| `storage-kind`: a directory passes as a segment | `src/std_storage.zig` | red | 1: a new segment never replaces a file, and only a regular file is one |
| `storage-mode`: everybody can read the log | `src/std_storage.zig` | red | 1: a log in a real directory: append, reopen, rotate, verify, mode 0640 |
| `bind-path-mode`: the socket gets a mode of its own instead of the one asked for | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `bind-umask`: the umask takes away the right to send | `src/linux.zig` | red | 1: bind: replaces a dead socket, not a live one, not a file, and sets the mode |
| `receive-rights`: descriptors a sender attaches stay open | `src/linux.zig` | red | 1: receive: the kernel's credentials; attached descriptors are never kept |
| `seq-end`: numbering goes past the largest number | `src/log.zig` | red | 1: a log whose numbers are used up refuses entries |
| `address-groups`: an address may have more than eight groups | `src/syslog.zig` | red | 1: an address after the timestamp is the sender's host |
| `stream-root`: what root says is kept with the users' messages | `src/ingest.zig` | red | 2: a crowd of users leaves the system's senders their own limits; nothing users send removes what the kernel, root and units said |
| `stream-unit`: what a unit says in datagrams is kept with the users' messages | `src/ingest.zig` | red | 2: a registered process's datagrams carry its unit until it is removed; nothing users send removes what the kernel, root and units said |
| `stream-unknown`: a datagram without credentials is the system's | `src/ingest.zig` | red | 1: nothing users send removes what the kernel, root and units said |
| `stream-one`: users' messages go to the system's log | `src/ingest.zig` | red | 6: a crowd of users leaves the system's senders their own limits; a process that only has a unit's old number does not speak for it; entries lost to a full disk are counted and reported once there is room; and 3 more |
| `stream-table`: users share the system's table of limits | `src/ingest.zig` | red | 4: a crowd of users leaves the system's senders their own limits; one user fills a small part of the users' log a day, however large the messages; rate limit: one sender's flood is cut and reported, others are not touched; and 1 more |
| `stream-notes`: what the limits dropped of a user's is noted in the system's log | `src/ingest.zig` | red | 2: rate limit: one sender's flood is cut and reported, others are not touched; what the daily limit drops is reported, once an hour and out of the same space |
| `day-off`: no limit by the day | `src/ingest.zig` | red | 2: one user fills a small part of the users' log a day, however large the messages; what the daily limit drops is reported, once an hour and out of the same space |
| `day-payload`: padding and frames are not counted | `src/ingest.zig` | red | 1: one user fills a small part of the users' log a day, however large the messages |
| `day-range`: each number of a range has a limit of its own | `src/ingest.zig` | red | 2: one user fills a small part of the users' log a day, however large the messages; what the daily limit drops is reported, once an hour and out of the same space |
| `day-refill`: the day's space comes back in an hour | `src/ratelimit.zig` | red | 3: a report takes its space from the sender it is about; one user fills a small part of the users' log a day, however large the messages; what the daily limit drops is reported, once an hour and out of the same space |
| `day-never`: the day's space never comes back | `src/ratelimit.zig` | red | 3: a report takes its space from the sender it is about; one user fills a small part of the users' log a day, however large the messages; what the daily limit drops is reported, once an hour and out of the same space |
| `day-forgotten`: a sender that has used its space is forgotten when the table is full | `src/ratelimit.zig` | red | 1: a sender that has used its day's space is not forgotten for others |
| `day-silent`: what the daily limit drops is not counted | `src/ratelimit.zig` | red | 2: a report takes its space from the sender it is about; what the daily limit drops is reported, once an hour and out of the same space |
| `day-report-early`: it is reported like the other limit | `src/ratelimit.zig` | red | 1: what the daily limit drops is reported, once an hour and out of the same space |
| `day-report-free`: reports do not count as the sender's | `src/ratelimit.zig` | red | 1: a report takes its space from the sender it is about |
| `lost-flood`: losses are reported every time | `src/ingest.zig` | red | 1: entries lost to a full disk are counted and reported once there is room |
| `reused-ignored`: a later process with the number of a unit has its name | `src/ingest.zig` | red | 1: a process that only has a unit's old number does not speak for it |
| `growth-padding`: the padding before an entry is not counted | `src/log.zig` | red | 1: growth: exactly what appending adds, with padding and new segments |
| `growth-header`: a new file's header is not counted | `src/log.zig` | red | 1: growth: exactly what appending adds, with padding and new segments |
