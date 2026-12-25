# Mutation tests

Each mutation breaks one rule in a copy of this package and runs `zig build test-unit`, then
`zig build test-property` if that stayed green. One that does not compile counts as a failure
of the tool, not as caught. Reproduce with (the work directory holds two copies and their
caches):

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work dir>
```

Recorded 25 Dec 2026 with the patched Zig 0.17.0: 74 mutations, 74 red. The ten `tls-` ones break
`src/secure.zig`, which came last, and were run on their own; nothing the other 64 cover changed
after them. `tls-alert-write` survived at first: its test never had the server write.

The 48 `audit-` ones were written for the audit of 25 Dec 2026 ([AUDIT.md](AUDIT.md)), and all
122 were run against the version it left. Eight of the 48 survived at first. Seven showed a
missing test, which was added: `audit-12`, `-21`, `-26`, `-34`, `-36`, `-44`, `-48`. The eighth,
number 47, showed a condition that could not be true; it is gone, and so is the mutation.

The first run of the author's had 54 red. Three of the other ten did not compile and were rewritten. Seven
survived, and each showed a missing test, which was added: `int-cap`, `size-update-limit`,
`bomb-limit`, `send-conn-window`, `ack-window`, `ignored-hpack`, `buffer-limit`.

| mutation | file | result | tests red |
|---|---|---|---|
| `huff-table`: two symbols of the table swapped ('0' and '1') | `src/huffman.zig` | red | 4: Huffman: EOS, long padding and padding that is not ones are errors; RFC 7541 C.2-C.6: every block decodes to its header list and leaves its table; RFC 7541 C.2-C.6: the encoder writes the RFC's own octets; and 1 more |
| `huff-eos`: EOS in the data is ignored | `src/huffman.zig` | red | 1: Huffman: EOS, long padding and padding that is not ones are errors |
| `huff-pad-long`: padding over 7 bits is accepted | `src/huffman.zig` | red | 1: Huffman: EOS, long padding and padding that is not ones are errors |
| `huff-pad-ones`: padding that is not ones is accepted | `src/huffman.zig` | red | 2: Huffman: EOS, long padding and padding that is not ones are errors; decoder: bad indices, truncated strings, bad Huffman data |
| `int-cap`: integers may have any number of octets | `src/hpack.zig` | red | 1: decoder: integers without end, or past 32 bits, are refused |
| `index-zero`: index 0 is taken as the first static entry | `src/hpack.zig` | red | 1: decoder: bad indices, truncated strings, bad Huffman data |
| `table-overhead`: table entries cost no 32 octets | `src/hpack.zig` | red | 3: RFC 7541 C.2-C.6: every block decodes to its header list and leaves its table; RFC 7541 C.2-C.6: the encoder writes the RFC's own octets; property: random and mutated blocks never crash and keep the table's bounds (200000 blocks) |
| `size-update-late`: a size update after a field is accepted | `src/hpack.zig` | red | 1: decoder: size updates only at the start of a block, never above our limit, and when owed |
| `size-update-limit`: a size update over our limit is accepted | `src/hpack.zig` | red | 1: decoder: size updates only at the start of a block, never above our limit, and when owed |
| `size-update-owed`: a size update the peer owes is not required | `src/hpack.zig` | red | 1: decoder: size updates only at the start of a block, never above our limit, and when owed |
| `bomb-limit`: the header list may pass its limit | `src/hpack.zig` | red | 1: decoder: many small fields count 32 octets each against the list limit |
| `bomb-table`: a literal past the list limit does not enter the table | `src/hpack.zig` | red | 1: HPACK bomb: one-byte references to a big entry stop at the list limit; the table stays right |
| `never-indexed`: authorization may be indexed | `src/hpack.zig` | red | 1: encoder: credentials are never indexed, and size changes are announced |
| `encoder-min`: only the last of two size changes is announced | `src/hpack.zig` | red | 1: encoder: credentials are never indexed, and size changes are announced |
| `frame-padding`: padding may fill the whole payload | `src/frame.zig` | red | 1: http2-frame-test-case: 34 of 34 |
| `frame-settings-ack`: SETTINGS acknowledgement with a payload is accepted | `src/frame.zig` | red | 1: http2-frame-test-case: 34 of 34 |
| `name-upper`: upper-case field names are accepted | `src/fields.zig` | red | 2: regular fields that make a request malformed; smuggling: a malformed request never becomes an event, and the connection goes on |
| `name-token`: any octet but upper case is accepted in a name | `src/fields.zig` | red | 3: regular fields that make a request malformed; responses and trailers; trailers without END_STREAM, or with pseudo-header fields |
| `value-crlf`: CR and LF are accepted in a value | `src/fields.zig` | red | 5: regular fields that make a request malformed; responses and trailers; sending refuses what a peer would have to: response splitting, connection fields; and 2 more |
| `value-blank`: blanks around a value are accepted | `src/fields.zig` | red | 1: regular fields that make a request malformed |
| `te-chunked`: transfer-encoding is accepted | `src/fields.zig` | red | 3: regular fields that make a request malformed; responses and trailers; smuggling: a malformed request never becomes an event, and the connection goes on |
| `te-value`: te may be anything | `src/fields.zig` | red | 1: regular fields that make a request malformed |
| `cl-twice`: two content-lengths are accepted | `src/fields.zig` | red | 1: regular fields that make a request malformed |
| `host-differs`: host may differ from :authority | `src/fields.zig` | red | 1: regular fields that make a request malformed |
| `pseudo-late`: pseudo-header fields after regular ones are accepted | `src/fields.zig` | red | 1: pseudo-header fields that make a request malformed |
| `path-space`: blanks and controls are accepted in :path | `src/fields.zig` | red | 1: pseudo-header fields that make a request malformed |
| `status-101`: 101 is accepted | `src/fields.zig` | red | 1: responses and trailers |
| `first-settings`: the first frame may be anything | `src/connection.zig` | red | 1: server: the preface is checked octet by octet, and SETTINGS must follow |
| `frame-max`: frames may be longer than we said | `src/connection.zig` | red | 1: our own limits: header lists over the peer's, frames over ours |
| `interrupted`: another frame may come inside a header block | `src/connection.zig` | red | 1: a header block may not be interrupted, even by an unknown frame or another stream's |
| `cont-count`: CONTINUATION frames are not counted | `src/connection.zig` | red | 1: CONTINUATION flood: too many frames, or too many octets |
| `cont-size`: one-frame header blocks are not measured | `src/connection.zig` | red | 1: CONTINUATION flood: too many frames, or too many octets |
| `rapid-reset`: resets by the peer are not counted | `src/connection.zig` | red | 1: CVE-2023-44487 rapid reset: ENHANCE_YOUR_CALM after the burst, and the rate refills |
| `made-reset`: resets the peer provokes are not counted | `src/connection.zig` | red | 1: CVE-2025-8671: making the server reset its streams counts the same |
| `overhead`: frames that carry nothing are not counted | `src/connection.zig` | red | 1: floods of frames that carry nothing: PING, SETTINGS, PRIORITY, empty DATA, WINDOW_UPDATE, unknown |
| `empty-data`: empty DATA frames are free | `src/connection.zig` | red | 1: floods of frames that carry nothing: PING, SETTINGS, PRIORITY, empty DATA, WINDOW_UPDATE, unknown |
| `replies`: unread replies are not counted | `src/connection.zig` | red | 1: replies a peer never reads are bounded, whatever the clock says |
| `refill`: the rate limits never refill | `src/connection.zig` | red | 2: CVE-2023-44487 rapid reset: ENHANCE_YOUR_CALM after the burst, and the rate refills; floods of frames that carry nothing: PING, SETTINGS, PRIORITY, empty DATA, WINDOW_UPDATE, unknown |
| `max-streams`: the stream limit is not enforced until the table is full | `src/connection.zig` | red | 1: streams over the limit are refused; after GOAWAY new ones are ignored |
| `old-stream`: a stream number may go back | `src/connection.zig` | red | 1: stream numbers: even, lower than before |
| `even-stream`: a client may open even streams | `src/connection.zig` | red | 1: stream numbers: even, lower than before |
| `half-closed`: DATA after END_STREAM is accepted | `src/connection.zig` | red | 1: frames on idle, half-closed, finished and reset streams |
| `late-frames`: frames on a stream we reset are errors | `src/connection.zig` | red | 2: frames on idle, half-closed, finished and reset streams; smuggling: a malformed request never becomes an event, and the connection goes on |
| `conn-window`: the connection window is not enforced | `src/connection.zig` | red | 1: receiving: the connection window ends the connection, and padding counts |
| `stream-window`: stream windows are not enforced | `src/connection.zig` | red | 2: receiving: a stream opened before our SETTINGS were read has 65535 until they are; receiving: windows are enforced, and given back only when released |
| `padding-credit`: padding is not given back | `src/connection.zig` | red | 1: receiving: the connection window ends the connection, and padding counts |
| `send-stream-window`: we send past a stream's window | `src/connection.zig` | red | 2: sending: both windows, a lowered initial window, and overflow; sending: end of stream needs no window, and output is bounded |
| `send-conn-window`: we send past the connection's window | `src/connection.zig` | red | 1: sending: the connection window holds when the stream's is larger |
| `window-overflow`: a stream window may pass 2^31-1 | `src/connection.zig` | red | 1: sending: both windows, a lowered initial window, and overflow |
| `initial-window`: a new initial window does not change open streams | `src/connection.zig` | red | 2: sending: both windows, a lowered initial window, and overflow; sending: end of stream needs no window, and output is bounded |
| `ack-window`: our stream window does not follow the acknowledgement | `src/connection.zig` | red | 1: receiving: a stream opened before our SETTINGS were read has 65535 until they are |
| `content-length`: content may be shorter than content-length | `src/connection.zig` | red | 1: Content-Length must match the DATA, or the stream is reset |
| `content-length-trailers`: trailers may come before the content is whole | `src/connection.zig` | red | 1: Content-Length must match the DATA, or the stream is reset |
| `trailers-end`: a second header block need not end the stream | `src/connection.zig` | red | 1: trailers without END_STREAM, or with pseudo-header fields |
| `head-content`: a HEAD response may have content | `src/connection.zig` | red | 2: client: stream numbers, 1xx, HEAD, and no DATA where there can be none; server: answers, lengths, HEAD, 204, handler errors and bad fields |
| `push`: PUSH_PROMISE is ignored | `src/connection.zig` | red | 1: client: the server may not push, open streams, or send DATA before a head |
| `ignored-hpack`: header blocks after GOAWAY are not decoded | `src/connection.zig` | red | 1: streams over the limit are refused; after GOAWAY new ones are ignored |
| `send-invalid`: a response head is sent without validation | `src/connection.zig` | red | 2: sending refuses what a peer would have to: response splitting, connection fields; server: answers, lengths, HEAD, 204, handler errors and bad fields |
| `body-limit`: request content is not limited | `src/server.zig` | red | 1: server: content over the limits is 413 or 503 without the handler, and the rest is not wanted |
| `buffer-limit`: content held for all streams is not limited | `src/server.zig` | red | 1: server: content over the limits is 413 or 503 without the handler, and the rest is not wanted |
| `source-length`: a source may end before its content-length | `src/server.zig` | red | 1: server: a source is read to its end, then trailers; a short one resets; both are closed once |
| `source-close`: a source is not closed when its stream is reset | `src/server.zig` | red | 2: server: a reset in the middle frees the exchange; server: a source is read to its end, then trailers; a short one resets; both are closed once |
| `client-limit`: response content is not limited | `src/client.zig` | red | 1: client: how a request can fail |
| `client-goaway`: requests above GOAWAY's last stream are not marked for retry | `src/client.zig` | red | 1: client: how a request can fail |
| `tls-truncated`: a TLS stream cut without close_notify passes for an end | `src/secure.zig` | red | 2: SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay; serveSecure: answers through small buffers, close_notify, truncation, a bad record, a bad peer |
| `tls-alert`: the alert of a failed TLS connection is not sent | `src/secure.zig` | red | 3: SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay; serveSecure: answers through small buffers, close_notify, truncation, a bad record, a bad peer; serveSecure: the alert for a bad record behind a good one goes out before any answer |
| `tls-alert-write`: the same, when writing finds the failure | `src/secure.zig` | red | 1: serveSecure: the alert for a bad record behind a good one goes out before any answer |
| `tls-close`: close_notify is not sent by the server | `src/secure.zig` | red | 1: serveSecure: answers through small buffers, close_notify, truncation, a bad record, a bad peer |
| `tls-partial`: octets TLS did not take are lost | `src/secure.zig` | red | 2: SecureStream: a client's request and answer through small buffers, then close_notify; serveSecure: answers through small buffers, close_notify, truncation, a bad record, a bad peer |
| `tls-client-close`: close_notify is not sent by the client | `src/secure.zig` | red | 1: SecureStream: a client's request and answer through small buffers, then close_notify |
| `tls-client-end`: the client takes a cut or a bad record for a proper end | `src/secure.zig` | red | 1: SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay |
| `tls-client-resend`: a client goes on writing after half a record was sent | `src/secure.zig` | red | 1: SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay |
| `tls-client-reread`: a client goes on reading after a failure | `src/secure.zig` | red | 1: SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay |
| `tls-client-order`: what the writer has buffered is dropped | `src/secure.zig` | red | 1: SecureStream: a buffered writer keeps the order |

## Written for the audit

| mutation | file | result |
|---|---|---|
| `audit-01`: stall: nothing announced at the acknowledgement | `src/connection.zig` | red |
| `audit-02`: excess insertions unbounded | `src/hpack.zig` | red |
| `audit-03`: too-large lists not counted | `src/connection.zig` | red |
| `audit-04`: no authority accepted | `src/fields.zig` | red |
| `audit-05`: content-length in trailers | `src/fields.zig` | red |
| `audit-06`: host in trailers | `src/fields.zig` | red |
| `audit-07`: authority not checked | `src/fields.zig` | red |
| `audit-08`: pseudo after regular in a response | `src/fields.zig` | red |
| `audit-09`: length digit overflow by add | `src/fields.zig` | red |
| `audit-10`: proxy-connection allowed | `src/fields.zig` | red |
| `audit-11`: DEL in a value | `src/fields.zig` | red |
| `audit-12`: reserved bit kept out only of streams | `src/frame.zig` | red |
| `audit-13`: SETTINGS on a stream | `src/frame.zig` | red |
| `audit-14`: PING on a stream | `src/frame.zig` | red |
| `audit-15`: RST_STREAM on stream 0 | `src/frame.zig` | red |
| `audit-16`: SETTINGS acknowledgement with content | `src/frame.zig` | red |
| `audit-17`: SETTINGS length not checked | `src/frame.zig` | red |
| `audit-18`: oversized frame accepted | `src/connection.zig` | red |
| `audit-19`: stream window not charged | `src/connection.zig` | red |
| `audit-20`: connection window not charged | `src/connection.zig` | red |
| `audit-21`: DATA on a refused stream not given back | `src/connection.zig` | red |
| `audit-22`: DATA past END_STREAM accepted | `src/connection.zig` | red |
| `audit-23`: window update not added to the stream | `src/connection.zig` | red |
| `audit-24`: connection send window overflow | `src/connection.zig` | red |
| `audit-25`: stream send window overflow | `src/connection.zig` | red |
| `audit-26`: initial window overflow | `src/connection.zig` | red |
| `audit-27`: lower stream number accepted | `src/connection.zig` | red |
| `audit-28`: even stream accepted | `src/connection.zig` | red |
| `audit-29`: concurrent streams off by one | `src/connection.zig` | red |
| `audit-30`: trailers with a wrong length | `src/connection.zig` | red |
| `audit-31`: END_STREAM on the head with a length | `src/connection.zig` | red |
| `audit-32`: peer resets not counted | `src/connection.zig` | red |
| `audit-33`: our resets not counted | `src/connection.zig` | red |
| `audit-34`: fragments past the block | `src/connection.zig` | red |
| `audit-35`: CONTINUATION count off | `src/connection.zig` | red |
| `audit-36`: window credit never spent | `src/connection.zig` | red |
| `audit-37`: max_output ignored | `src/connection.zig` | red |
| `audit-38`: peer frame size ignored for DATA | `src/connection.zig` | red |
| `audit-39`: dynamic index one off | `src/hpack.zig` | red |
| `audit-40`: integer near u32 wraps | `src/hpack.zig` | red |
| `audit-41`: never-indexed not kept | `src/hpack.zig` | red |
| `audit-42`: credentials indexed | `src/hpack.zig` | red |
| `audit-43`: body limit | `src/server.zig` | red |
| `audit-44`: buffer limit for heads | `src/server.zig` | red |
| `audit-45`: handler sees an unfinished request | `src/server.zig` | red |
| `audit-46`: response limit | `src/client.zig` | red |
| `audit-48`: goaway loses processed requests | `src/client.zig` | red |
| `audit-49`: empty authority | `src/fields.zig` | red |
