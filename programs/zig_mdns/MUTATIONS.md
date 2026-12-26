# Mutation tests

Each mutation breaks one rule in a scratch copy of the source and runs `zig build suite` there.
Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch dir>
```

Recorded 26 December 2026 with the patched forge Zig 0.17.0. The table is one run of all 77.
Thirteen survived at first and got tests: `message-authoritative`, `cache-top-bit`, `cache-bytes`,
`cache-source`, `cache-entries`, `trust-group`, `claim-tiebreak-class`, `answer-known`,
`answer-known-half`, `answer-legacy-ttl`, `answer-legacy-flush`, `answer-legacy-id`, `ask-evicted`.

One rule has no test here because it changes cost, not behaviour: proposals are compared once per
message. `fuzz cost` prints how long expensive messages take.

| mutation | file | result | tests red |
|---|---|---|---|
| `name-control`: characters that move the cursor are printed as they are | `src/name.zig` | red | 1: names cannot drive a terminal |
| `message-long`: messages of any length are read | `src/message.zig` | red | 1: damaged messages are refused as a whole |
| `message-records`: records are not checked before use | `src/message.zig` | red | 1: damaged messages are refused as a whole |
| `message-a`: an A record may have any length | `src/message.zig` | red | 1: a record with unfit data is left out, and those after it are read |
| `message-aaaa`: an AAAA record may have any length | `src/message.zig` | red | 1: a record with unfit data is left out, and those after it are read |
| `message-run-past`: a name may run past its record | `src/message.zig` | red | 2: a record with unfit data is left out, and those after it are read; hostile messages |
| `message-behind`: bytes after a name are let through | `src/message.zig` | red | 1: a record with unfit data is left out, and those after it are read |
| `message-nsec-block`: an NSEC record's length is not checked | `src/message.zig` | red | 1: NSEC data: the restricted form of RFC 6762 section 6.1 |
| `message-reset`: a record that does not fit stays in part | `src/message.zig` | red | 1: a writer that is full leaves the message as it was |
| `message-compress`: names in SRV data are never compressed | `src/message.zig` | red | 1: messages of Avahi and python-zeroconf read as dnspython reads them |
| `message-authoritative`: responses lack the AA bit | `src/message.zig` | red | 10: RFC 6762 section 6.6: our record outlives a goodbye or a short lifetime from others; RFC 6762 section 7.1: an answer the querier has is left out, unless it is about to expire; RFC 6762 section 7.4: the same answer by another host is not repeated; RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart; a flood of questions: every record once a second; after the link was down, names are probed again and the cache is empty; new attributes and new addresses are announced without probing; services of one type share its entry in the list of types; the tiebreak compares whole sets in order; what is not a conflict |
| `cache-top-bit`: lifetimes of 2^31 and more are believed | `src/cache.zig` | red | 1: RFC 2181 section 8: a lifetime with the top bit set is zero |
| `cache-cap`: lifetimes are not capped | `src/cache.zig` | red | 1: a flood of answers: limits hold, and others still get in |
| `cache-goodbye`: goodbye takes effect at once | `src/cache.zig` | red | 2: RFC 6762 section 10.1: goodbye takes effect after a second, unless somebody objects; RFC 6762 section 10.2: cache-flush removes what is older than a second |
| `cache-flush-second`: cache-flush removes what came in the last second | `src/cache.zig` | red | 1: RFC 6762 section 10.2: cache-flush removes what is older than a second |
| `cache-flush`: cache-flush is ignored | `src/cache.zig` | red | 2: RFC 6762 section 10.2: cache-flush removes what is older than a second; new attributes and new addresses are announced without probing |
| `cache-schedule`: asked again at 50 % | `src/cache.zig` | red | 2: RFC 6762 section 5.2: a record is asked for again at 80, 85, 90 and 95 percent, then removed; nobody is asked about records that no one here wants |
| `cache-entries`: the number of entries has no limit | `src/cache.zig` | red | 2: a flood of small records fills the entries first; an answer that had to give way is asked for again |
| `cache-bytes`: the bytes have no limit | `src/cache.zig` | red | 1: a flood of answers: limits hold, and others still get in |
| `cache-fair`: a sender with most entries keeps them | `src/cache.zig` | red | 3: a flood of answers: limits hold, and others still get in; a flood of small records fills the entries first; an answer that had to give way is asked for again |
| `cache-fair-own`: a sender may push out others | `src/cache.zig` | red | 1: a flood of answers: limits hold, and others still get in |
| `cache-source`: removed records still count | `src/cache.zig` | red | 1: hostile messages |
| `cache-clock`: a lifetime beyond 32 bits is a crash | `src/cache.zig` | red | 1: the clock may show any time |
| `trust-port`: responses from any port are believed | `src/engine.zig` | red | 1: RFC 6762 sections 6 and 11: which responses are believed |
| `trust-unicast`: unicast responses are believed unasked | `src/engine.zig` | red | 2: RFC 6762 sections 6 and 11: which responses are believed; a unicast response has to be about what was asked |
| `trust-link`: unicast responses from other links are believed | `src/engine.zig` | red | 1: RFC 6762 sections 6 and 11: which responses are believed |
| `trust-hops`: unicast responses that passed a router are believed | `src/engine.zig` | red | 1: RFC 6762 sections 6 and 11: which responses are believed |
| `trust-late`: unicast responses are believed at any time | `src/engine.zig` | red | 2: RFC 6762 sections 6 and 11: which responses are believed; a unicast response has to be about what was asked |
| `trust-opcode`: operation and response codes are not checked | `src/engine.zig` | red | 1: operation codes, response codes and limits |
| `trust-stranger`: questions from other links are answered | `src/engine.zig` | red | 2: RFC 6762 sections 5.5 and 11: which questions are answered, and how; an address without a network prefix does not make groups and nobody neighbours |
| `trust-broadcast`: answers may go to the broadcast address | `src/engine.zig` | red | 1: RFC 6762 sections 5.5 and 11: which questions are answered, and how |
| `trust-group`: answers may go to a group or to 0.0.0.0 | `src/engine.zig` | red | 1: an address without a network prefix does not make groups and nobody neighbours |
| `trust-port-zero`: answers may go to port 0 | `src/engine.zig` | red | 1: RFC 6762 sections 5.5 and 11: which questions are answered, and how |
| `trust-wanted`: what nobody asked for is kept | `src/engine.zig` | red | 1: answers that nobody asked for are not kept |
| `trust-known`: records of any class count | `src/engine.zig` | red | 1: what is not a conflict |
| `flood-unicast`: unicast answers without limit | `src/engine.zig` | red | 1: forged questions get twenty unicast answers a second, no more |
| `flood-multicast`: records are multicast as often as asked for | `src/engine.zig` | red | 1: a flood of questions: every record once a second |
| `flood-query`: more than one query a second | `src/engine.zig` | red | 1: records that live for a moment do not make us ask more than once a second |
| `flood-slow`: names are tried without limit | `src/engine.zig` | red | 1: fifteen conflicts in ten seconds slow it down to one attempt in five |
| `flood-looks`: matches in one message have no limit | `src/engine.zig` | red | 1: one question a thousand times over uses up the attention a message gets |
| `flood-known`: known answers in one message are compared without limit | `src/engine.zig` | red | 1: records without end use up the attention a message gets |
| `flood-heard`: answers in one message are compared without limit | `src/engine.zig` | red | 1: records without end use up the attention a message gets |
| `claim-probes`: two probes | `src/engine.zig` | red | 3: RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart; the tiebreak compares whole sets in order; what is not a conflict |
| `claim-gap`: probes 200 ms apart | `src/engine.zig` | red | 1: RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart |
| `claim-interval`: announcements at a constant interval | `src/engine.zig` | red | 1: RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart |
| `claim-tiebreak`: the earlier data wins | `src/engine.zig` | red | 2: RFC 6762 section 8.2: of two hosts probing at once, 169.254.200.50 beats 169.254.99.200; the tiebreak compares whole sets in order |
| `claim-tiebreak-more`: more records do not win | `src/engine.zig` | red | 1: the tiebreak compares whole sets in order |
| `claim-tiebreak-class`: proposals of another class count | `src/engine.zig` | red | 1: the tiebreak compares whole sets in order |
| `claim-lost`: a name in use is not given up | `src/engine.zig` | red | 3: RFC 6762 section 8.2: of two hosts probing at once, 169.254.200.50 beats 169.254.99.200; a name in use is found, defended at once, and the newcomer takes another; two that both hold a name when their links join: one keeps it |
| `claim-goodbye`: a goodbye is a conflict | `src/engine.zig` | red | 2: new attributes and new addresses are announced without probing; what is not a conflict |
| `claim-elsewhere`: our address on another link is a conflict | `src/engine.zig` | red | 1: what is not a conflict |
| `claim-same`: our own data is a conflict | `src/engine.zig` | red | 19: RFC 6762 section 6.6: our record outlives a goodbye or a short lifetime from others; RFC 6762 section 6.7: what a legacy resolver gets; RFC 6762 section 7.1: an answer the querier has is left out, unless it is about to expire; RFC 6762 section 7.2: a long list of known answers goes out in several packets; RFC 6762 section 7.4: the same answer by another host is not repeated; RFC 6762 section 8.2: of two hosts probing at once, 169.254.200.50 beats 169.254.99.200; RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart; RFC 6762 sections 5.5 and 11: which questions are answered, and how; a flood of questions: every record once a second; a legacy answer that does not fit in 512 bytes says so; a name in use is found, defended at once, and the newcomer takes another; an address without a network prefix does not make groups and nobody neighbours; forged questions get twenty unicast answers a second, no more; new attributes and new addresses are announced without probing; one question a thousand times over uses up the attention a message gets; operation codes, response codes and limits; records without end use up the attention a message gets; the tiebreak compares whole sets in order; what is not a conflict |
| `claim-restart`: names are kept after the link was down | `src/engine.zig` | red | 1: after the link was down, names are probed again and the cache is empty |
| `claim-unique`: probes carry the cache-flush bit | `src/engine.zig` | red | 1: RFC 6762 section 8: three probes 250 ms apart, then announcements a second apart |
| `answer-known`: known answers are sent again | `src/engine.zig` | red | 2: RFC 6762 section 7.1: an answer the querier has is left out, unless it is about to expire; records without end use up the attention a message gets |
| `answer-known-half`: known answers count at any age | `src/engine.zig` | red | 1: RFC 6762 section 7.1: an answer the querier has is left out, unless it is about to expire |
| `answer-known-more`: further packets of known answers are ignored | `src/engine.zig` | red | 1: RFC 6762 section 7.2: a long list of known answers goes out in several packets |
| `answer-rescue`: a goodbye for our record is left alone | `src/engine.zig` | red | 2: RFC 6762 section 6.6: our record outlives a goodbye or a short lifetime from others; records without end use up the attention a message gets |
| `answer-duplicate`: an answer another host gave is repeated | `src/engine.zig` | red | 1: RFC 6762 section 7.4: the same answer by another host is not repeated |
| `answer-legacy-ttl`: legacy resolvers get full lifetimes | `src/engine.zig` | red | 1: RFC 6762 section 6.7: what a legacy resolver gets |
| `answer-legacy-flush`: legacy resolvers get the cache-flush bit | `src/engine.zig` | red | 1: RFC 6762 section 6.7: what a legacy resolver gets |
| `answer-legacy-size`: legacy resolvers get more than 512 bytes | `src/engine.zig` | red | 1: a legacy answer that does not fit in 512 bytes says so |
| `answer-legacy-id`: legacy answers lack the query's id | `src/engine.zig` | red | 1: RFC 6762 section 6.7: what a legacy resolver gets |
| `answer-large`: a goodbye is not sent | `src/engine.zig` | red | 1: services of one type share its entry in the list of types |
| `ask-interval`: queries at a constant interval | `src/engine.zig` | red | 3: RFC 6762 section 5.2: a record is asked for again at 80, 85, 90 and 95 percent, then removed; RFC 6762 section 5.2: queries after 1, 2, 4 seconds and so on, at most every hour; RFC 6762 section 7.3: the same question by another host counts as ours, once |
| `ask-hour`: queries ever more rarely | `src/engine.zig` | red | 1: RFC 6762 section 5.2: queries after 1, 2, 4 seconds and so on, at most every hour |
| `ask-settled`: asked again though the answer is complete | `src/engine.zig` | red | 5: RFC 6762 section 10.4: a doubted record is asked for twice and dropped after ten seconds; RFC 6762 section 5.2: a record is asked for again at 80, 85, 90 and 95 percent, then removed; an answer that had to give way is asked for again; nobody is asked about records that no one here wants; word that there is no such record ends the asking too |
| `ask-pause`: refresh times that passed are made up for one by one | `src/engine.zig` | red | 1: after a pause one query makes up for all the missed ones |
| `ask-known`: our known answers are not listed | `src/engine.zig` | red | 1: RFC 6762 section 7.2: a long list of known answers goes out in several packets |
| `ask-truncated`: more known answers follow unannounced | `src/engine.zig` | red | 1: RFC 6762 section 7.2: a long list of known answers goes out in several packets |
| `ask-stand-in`: others' questions do not count | `src/engine.zig` | red | 1: RFC 6762 section 7.3: the same question by another host counts as ours, once |
| `ask-stand-in-twice`: others can keep us from asking | `src/engine.zig` | red | 1: RFC 6762 section 7.3: the same question by another host counts as ours, once |
| `ask-differs`: a question by one who knows more stands in for ours | `src/engine.zig` | red | 1: RFC 6762 section 7.3: the same question by another host counts as ours, once |
| `ask-reconfirm`: a doubted record stays | `src/engine.zig` | red | 1: RFC 6762 section 10.4: a doubted record is asked for twice and dropped after ten seconds |
| `ask-evicted`: an answer pushed out is not asked for again | `src/engine.zig` | red | 1: an answer that had to give way is asked for again |
| `txt-withdrawn`: attributes of a withdrawn service leak | `src/engine.zig` | red | 1: attributes of a service that was withdrawn |
| `txt-valid`: attributes may lie about their length | `src/txt.zig` | red | 2: RFC 6763 section 6: attributes; new attributes and new addresses are announced without probing |

75 mutations, 75 red, 0 not.
