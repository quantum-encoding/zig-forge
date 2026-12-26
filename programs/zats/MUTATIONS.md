# Mutation tests

Each mutation of `tools/mutations.txt` breaks one rule in a copy of the source and runs the tests.
One that does not compile is a mistake in the list, not a catch. Reproduce with:

```sh
WORKERS=2 python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [mutation-id ...]
```

Recorded 26 Dec 2026 with Zig 0.17.0-p2 on Linux x86_64, in one run: 82 mutations, 82 red.

| mutation | file | result | tests red |
|---|---|---|---|
| `line-limit`: a control line of any length | `src/protocol.zig` | red | 1: a length is up to nine digits, and what is over the limits is refused at the line |
| `payload-pub`: PUB of any size | `src/protocol.zig` | red | 3: a length is up to nine digits, and what is over the limits is refused at the line; what cannot be understood ends the connection; without its login a connection gets and gives nothing |
| `payload-msg`: MSG of any size | `src/protocol.zig` | red | 1: a length is up to nine digits, and what is over the limits is refused at the line |
| `in-stays`: the bytes of a command are taken away while it is in use | `src/connection.zig` | red | 3: commands that arrive together keep their bytes until the next is asked for; echo, headers and nobody there, as the client asked; when all is too much, who has most waiting goes first |
| `out-limit`: any amount waits for a slow reader | `src/connection.zig` | red | 2: a slow reader is left, and nobody else; over its limit, a slow reader gets the message begun and then the error |
| `fail-cuts`: a message on its way is cut off by the error | `src/connection.zig` | red | 1: over its limit, a slow reader gets the message begun and then the error |
| `fail-keeps`: all that waits is still sent after the error | `src/connection.zig` | red | 3: a slow reader is left, and nobody else; over its limit, a slow reader gets the message begun and then the error; when all is too much, who has most waiting goes first |
| `out-given-back`: a buffer that was large stays large | `src/connection.zig` | red | 1: memory of a big message is given back |
| `auth-first`: before the login everything is done | `src/server.zig` | red | 1: without its login a connection gets and gives nothing |
| `auth-payload`: before the login large payloads are kept | `src/server.zig` | red | 1: without its login a connection gets and gives nothing |
| `auth-checked`: any login will do | `src/server.zig` | red | 1: without its login a connection gets and gives nothing |
| `auth-timeout`: who does not log in stays | `src/server.zig` | red | 1: who does not log in is timed out, and makes room before |
| `auth-half`: a name without a password | `src/server.zig` | red | 1: half a login is refused as configuration |
| `room`: who has logged in makes room too | `src/server.zig` | red | 1: who does not log in is timed out, and makes room before |
| `ping`: who no longer answers stays | `src/server.zig` | red | 1: who no longer answers is asked and then left |
| `shed`: all together may take any amount | `src/server.zig` | red | 1: when all is too much, who has most waiting goes first |
| `shed-worst`: it does not hit the slowest | `src/server.zig` | red | 1: when all is too much, who has most waiting goes first |
| `echo`: who asked for no echo gets it | `src/server.zig` | red | 1: echo, headers and nobody there, as the client asked |
| `headers-asked`: headers for who did not ask | `src/server.zig` | red | 2: echo, headers and nobody there, as the client asked; requests with any numbers, and with none |
| `pull-canTake`: a pull may end its connection | `src/server.zig` | red | 1: a pull gets what was asked for, and is told when there is no more |
| `push-interest`: messages are pushed to nobody | `src/server.zig` | red | 1: messages are pushed when somebody is there, all of them |
| `batch-negative`: a negative batch | `src/server.zig` | red | 1: a pull gets what was asked for, and is told when there is no more |
| `token-count`: subjects of any depth | `src/trie.zig` | red | 1: trie refuses a subject too deep to follow |
| `trie-prune`: empty nodes stay | `src/trie.zig` | red | 3: subjects that two streams would share, or that are the API's; trie is as it was when memory ends during insert; trie keeps nothing of what was removed |
| `star-twice`: a published "*" is delivered twice | `src/trie.zig` | red | 1: a published wildcard is delivered once |
| `wildcard-tail`: ">" in the middle | `src/subject.zig` | red | 1: subjects as nats-server takes and refuses them |
| `empty-token`: empty tokens | `src/subject.zig` | red | 3: subjects as nats-server takes and refuses them; subjects that cannot be are refused; subjects that two streams would share, or that are the API's |
| `overlap`: wildcards on the other side are not seen | `src/subject.zig` | red | 2: overlap; subjects that two streams would share, or that are the API's |
| `hash-known`: a hash that everybody can compute | `src/hash.zig` | red | 1: the hash depends on a secret, the number and the text |
| `sub-limit-conn`: one connection may have any number of subscriptions | `src/router.zig` | red | 1: subscriptions are paid for, and what is paid comes back |
| `sub-limit-all`: all may have any number of subscriptions | `src/router.zig` | red | 1: subscriptions are paid for, and what is paid comes back |
| `sid-twice`: a sid that is in use makes a second subscription | `src/router.zig` | red | 5: a pull gets what was asked for, and is told when there is no more; a sid in use keeps its subscription; a stream outlives the connection that made it; and 2 more |
| `group-each-pattern`: a member of a group that sits out gets its message all the same | `src/router.zig` | red | 1: router queue group round robin |
| `settle`: a subscription outlives its last message | `src/router.zig` | red | 2: an ended subscription takes no memory; router max_msgs auto unsub |
| `name-slash`: a stream's name is a path | `src/stream.zig` | red | 1: a name cannot leave the store directory |
| `name-length`: a stream's name of any length | `src/stream.zig` | red | 1: a name cannot leave the store directory |
| `config-own`: the stream's name is its maker's | `src/stream.zig` | red | 6: a pull gets what was asked for, and is told when there is no more; a stream keeps its configuration when that of its maker is gone; a stream outlives the connection that made it; and 3 more |
| `age-clock`: a clock that goes back puts times out of order | `src/stream.zig` | red | 1: age, at the greatest numbers too |
| `age-saturate`: the greatest age overflows | `src/stream.zig` | red | 1: age, at the greatest numbers too |
| `big-message`: one that is too big empties the stream | `src/stream.zig` | red | 1: max_bytes on disk keeps what fits |
| `retention-refused`: a retention that is not done is taken | `src/stream.zig` | red | 2: js_api refuses what it would not do; retention that is not done is refused |
| `dedup-restart`: after a restart a duplicate is stored | `src/stream.zig` | red | 1: a message is a duplicate after a restart too |
| `seq-restart`: after a restart sequences are used again | `src/stream.zig` | red | 1: stream with file store, opened again and deleted |
| `nak-queue`: each refusal delivers once more | `src/consumer.zig` | red | 1: a message is refused once, however often that is said |
| `max-deliver`: delivered for ever | `src/consumer.zig` | red | 1: delivered no more often than allowed |
| `max-pending`: any number not answered | `src/consumer.zig` | red | 1: consumer max_ack_pending |
| `ack-wait-saturate`: the longest wait overflows | `src/consumer.zig` | red | 1: any numbers in a configuration |
| `cursor-clamp`: a start behind the end | `src/consumer.zig` | red | 1: any numbers in a configuration |
| `filter-index`: the filter is forgotten | `src/consumer.zig` | red | 1: consumer filter subject |
| `ack-other`: what is not understood is a yes | `src/consumer.zig` | red | 1: an answer with options is not taken for a yes |
| `js-memory`: streams take any memory | `src/jetstream.zig` | red | 1: what all streams take is limited, and why a message is not kept is said |
| `js-streams`: subjects that two streams share | `src/jetstream.zig` | red | 1: subjects that two streams would share, or that are the API's |
| `js-api-subject`: a stream keeps the requests of the API | `src/jetstream.zig` | red | 1: subjects that two streams would share, or that are the API's |
| `js-consumers`: any number of consumers | `src/jetstream.zig` | red | 1: what all streams take is limited, and why a message is not kept is said |
| `js-count`: what a deleted stream took is never given back | `src/jetstream.zig` | red | 1: what all streams take is limited, and why a message is not kept is said |
| `js-orphans`: consumers outlive their stream | `src/jetstream.zig` | red | 2: deleting a stream takes all of its consumers, whatever its name's length; jetstream delete stream removes consumers |
| `api-name`: a stream gets another name than was asked for | `src/js_api.zig` | red | 1: requests with any numbers, and with none |
| `api-page`: lists of any length | `src/js_api.zig` | red | 1: js_api lists in pages |
| `api-keep`: a purge that should keep some takes all | `src/js_api.zig` | red | 1: js_api refuses what it would not do |
| `log-magic`: a file of somebody else is written over | `src/store/file_store.zig` | red | 1: a log with any one byte damaged loses at most one message, or all is still there |
| `log-crc`: checksums are not looked at | `src/store/file_store.zig` | red | 2: a log with any one byte damaged loses at most one message, or all is still there; a wrong length doesn't pass over good records unsaid |
| `log-lengths`: a record's data may be shorter than it says | `src/store/file_store.zig` | red | 2: a record whose lengths do not agree is damage, whatever its checksum; a wrong length doesn't pass over good records unsaid |
| `log-headers`: a record's headers may be longer than it | `src/store/file_store.zig` | red | 2: a log with any one byte damaged loses at most one message, or all is still there; a record whose lengths do not agree is damage, whatever its checksum |
| `log-aside`: what cannot be read is thrown away | `src/store/file_store.zig` | red | 4: a log cut at any byte keeps what was whole, sets the rest aside, and goes on; a log with any one byte damaged loses at most one message, or all is still there; a record whose lengths do not agree is damage, whatever its checksum; and 1 more |
| `log-skip`: one damaged record ends the log | `src/store/file_store.zig` | red | 1: a log with any one byte damaged loses at most one message, or all is still there |
| `log-tail`: what cannot be read stays before the next record | `src/store/file_store.zig` | red | 1: a log with any one byte damaged loses at most one message, or all is still there |
| `log-lock`: two write one log | `src/store/file_store.zig` | red | 1: one log has one writer |
| `log-compact`: space never comes back | `src/store/file_store.zig` | red | 1: space of deleted messages comes back |
| `log-last-seq`: a rewritten log forgets the last sequence | `src/store/file_store.zig` | red | 1: file store delete, purge and counting |
| `log-files`: the files of a deleted stream stay | `src/store/file_store.zig` | red | 2: a store that is destroyed leaves nothing; stream with file store, opened again and deleted |
| `index-forget`: subjects stay when their messages are gone | `src/store/index.zig` | red | 1: the last message of a subject when later ones go |
| `client-end`: the end of the connection is not seen | `src/client.zig` | red | 1: the end of the connection is noticed |
| `client-garbage`: what is not the protocol is waited out | `src/client.zig` | red | 1: what is not the protocol ends the connection |
| `client-subject`: any subject is sent | `src/client.zig` | red | 1: what cannot be said is refused, and nothing is sent |
| `client-reply`: any reply subject is sent | `src/client.zig` | red | 1: what cannot be said is refused, and nothing is sent |
| `client-503`: that nobody listens is an answer | `src/client.zig` | red | 1: a request that nobody answers ends at once |
| `header-line`: a header's value may hold lines | `src/headers.zig` | red | 1: headers that do not fit, or would be more than they say |
| `api-count`: a request that fails is counted twice | `src/js_api.zig` | red | 1: a request that fails is counted once, answered or not |
| `log-length`: a damaged record is believed about its length | `src/store/file_store.zig` | red | 1: a wrong length doesn't pass over good records unsaid |
| `send-end`: a server that takes no more holds the client | `src/client.zig` | red | 1: a server that takes little or nothing doesn't hold the client |
| `send-whole-end`: each piece has the whole time again | `src/client.zig` | red | 1: a server that takes little or nothing doesn't hold the client |
| `connect-end`: connecting has no end | `src/client.zig` | red | 1: connecting ends when nobody accepts |
