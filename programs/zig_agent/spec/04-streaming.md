# 04 Streaming: from response bytes to a finished assistant message

Every dialect (`05-dialects.md`) turns its provider's stream into one canonical event sequence, and
one accumulator turns that sequence into the assistant message the loop stores and acts on. This
file specifies the shared parts: the SSE framer, the canonical events, the accumulator, tool-call
assembly, XML tool-call recovery, stream timeouts and the retry/backoff numbers.

## 1. Behaviour

### 1.1 SSE framing (MUST)

Input is a byte stream in arbitrary chunks. The framer buffers raw bytes and only decodes a frame
once it is complete, so a multi-byte UTF-8 sequence split across chunks is never corrupted.

- A line ends at `\n`, `\r\n` or a lone `\r`. A `\r` that is the last buffered byte is not yet a
  terminator (it may be the first half of `\r\n`): wait for more bytes.
- A blank line ends a frame. Lines before it are the frame's fields.
- A line starting with `:` is a comment: ignored.
- `field:value`: one space directly after the colon is removed; anything else is kept. A line
  with no colon is a field with an empty value.
- Fields used: `event` (last one wins) and `data` (several `data` lines join with `\n`). `id`,
  `retry` and unknown fields are ignored.
- A frame with neither `event` nor `data` is dropped.
- Bytes are decoded as UTF-8 with invalid sequences replaced by U+FFFD.
- At end of input, a partial frame without its blank line is discarded.

The number of canonical events a stream yields depends only on its frames, never on how the bytes
were split into TCP reads (the goldens record chunk boundaries; v1 must give the same events for
any split).

The quantum gateway is the exception: its client reads **lines**, not frames (`05-dialects.md`).

### 1.2 Canonical stream events (internal; MUST in substance)

Every dialect adapter emits this sequence for one model call:

```
message_start {id, model, usage?}
( content_block_start {index, block} content_block_delta {index, delta}* content_block_stop {index} )*
message_delta {stop_reason?, usage?}*
message_stop
```

- `block` is one of: `text {text:""}`, `thinking {thinking:""}`, `tool_use {id, name, input:{}}`
  (plus an opaque `extra` map carrying a thought signature or a provider call id).
- `delta` is one of: `text`, `thinking`, `input_json` (a fragment of the call's argument JSON),
  `signature` (a thought signature for the block), `citation` (left out).
- An in-stream provider error is the canonical `error {error}` event; it aborts the stream
  (`1.7`).
- Block indexes are assigned by the adapter in order of first appearance starting at 0; the final
  message orders blocks by index.

These events are not on any wire. What the host sees is derived from them (`01-events.md`):

| canonical event | host event |
|---|---|
| `content_block_delta` text | `text {content}` (one per delta, unmodified) |
| `content_block_delta` thinking | `thinking {content}` |
| `content_block_start` tool_use | `tool_start {id, name}` |
| `content_block_delta` input_json | `tool_input_progress` (throttled, `01` §5) |
| anything with content | resets the `generating` beat |

### 1.3 The accumulator (MUST)

- `message_start`: take `id`, `model` and any seed `usage`.
- `content_block_start`: (re)place the block at that index, discard any argument buffer for it.
- `content_block_delta` for an index never started: **protocol error**, the stream fails with
  `content_block_delta for unstarted index <n>`.
- text/thinking deltas append to the block's text. `input_json` fragments append to the index's
  argument buffer. `signature` attaches to the block (thinking: its signature; text and tool_use: the
  `extra` thought-signature key). Unknown deltas are ignored.
- `content_block_stop`: parse that index's argument buffer into the call's `input`:
  - empty buffer: keep the start block's input (`{}`);
  - one JSON value: that value;
  - several complete JSON values back to back (a server restating the whole object after its
    fragments) and nothing else: the **last** value;
  - anything else: remember the parse error and the raw buffer; decided at `message_stop`.
- `message_delta`: set `stop_reason` when present; merge usage as a **snapshot**, not a sum:
  `output_tokens` always replaces; `input_tokens` replaces only when > 0; `cache_read`,
  `cache_write` and server stats replace when present; other keys merge.
- `message_stop`: parse every buffer still open, settle broken arguments, order the blocks by
  index, mark the message complete.
  - Broken arguments when `stop_reason` is `max_tokens`: the call was cut off. Drop the block and
    record `{id, name}` in the message's clipped list (`03-loop.md` §1.12 handles it).
  - Broken arguments otherwise: keep the call; its input becomes
    `{"__unparsed_arguments__":{"error":<parse error>,"received":<first 1,500 chars>,"received_cut":<bool>}}`.
    The tool layer refuses it before anything runs (`06-tools.md` §1.4).
- The final message exists only if `message_stop` arrived; otherwise the call failed with
  `stream ended before message_stop`. (Every v1 adapter synthesizes `message_stop` at the
  provider's end marker **or at EOF**, so a cleanly closed connection always completes.)
- Recovery of XML tool calls (§1.5) runs once, on the final message.

### 1.4 Tool-call assembly per dialect (MUST)

| dialect | how a call arrives | id |
|---|---|---|
| openai_chat | `delta.tool_calls[]` fragments keyed by `index`; the first fragment for an index carries `id` and `function.name`, later ones `function.arguments` pieces | the provider's `id`; if absent, `call_<index>` |
| openai_chat, no `index` | a fragment with an `id` starts a new call; one without continues the last call seen | as above |
| quantum | `tool_use_start {id,name}`, `tool_use_input_delta {id, partial_json}`*, `tool_use_complete {id,name,input}`, then usually an atomic `tool_use {id,name,input,thought_signature?}` | the gateway's `id` |
| generate_content | one `functionCall {name, args, id?}` part arrives whole | the part's `id` if non-empty, else `call_<responseId>_<n>` (n counts calls in this response from 1; `responseId` from the first chunk, else a hex nanosecond timestamp) |

Quantum specifics (the gateway restates the call):
- `tool_use_complete`'s `input` is authoritative: when it differs from the parsed fragments, or the
  call carries a non-empty signature, the block is restarted with that input (Rust emits a second
  `tool_start` for the same id here; v1 MUST emit only one, see §6).
- `tool_use_complete` without a signature holds the block open until the atomic `tool_use` (which
  carries the signature) or the end of the stream; a `tool_use` for an already-closed id is
  dropped; a `tool_use` for an unknown id synthesizes the whole call.

### 1.5 XML tool-call recovery (MUST)

Runs on the final message only when it has **no** native tool calls. The text blocks are joined
with `\n` and searched, in this order, stopping at the first shape that yields at least one call:

1. **Claude-style**: `<invoke name="NAME">` … `</invoke>`, parameters
   `<parameter name="KEY">VALUE</parameter>`. Attribute values may use `"` or `'`, with whitespace
   around `=`. Values are entity-decoded: `&lt;` `&gt;` `&quot;` `&#39;` `&apos;` then `&amp;`
   **last** (so `&amp;lt;` becomes `&lt;`). Names are decoded the same way.
2. **Qwen-style** (only if the text contains `<function=`): `<function=NAME>` … `</function>`,
   parameters `<parameter=KEY>` VALUE `</parameter>`; NAME and KEY trimmed and stripped of
   surrounding quotes; one leading and one trailing `\n` removed from VALUE; **no** entity decoding.
3. **Hermes JSON** (only if the text contains `<tool_call>`): `<tool_call>` JSON `</tool_call>` where
   JSON is an object with `name` and `arguments` (or `parameters`): an object, or a string holding a
   JSON object; absent means `{}`. Anything else in a body is skipped.

Unclosed tags stop the scan (calls before them are kept). Every parameter value is a **string**;
type coercion happens later against the tool's schema (`06-tools.md`).

For the recovered calls, in order: append a `tool_use` block with id
`xmltool_<N>_<i>` where `<N>` is the first 20 lowercase hex digits of a fresh random UUID v4
(32-hex form) and `<i>` counts from 0, and set `stop_reason` to `tool_use`. The text block, XML
included, **stays** in the message and is replayed verbatim. The id is minted once and stored; it
is never re-derived on replay. No `tool_start` event is emitted for a recovered call (it is found
after streaming ended), see the `xml_tool_recovery` golden.

### 1.6 Stream timeouts (MUST)

| limit | default | on expiry |
|---|---|---|
| connect | 10 s | transport error |
| first event after headers | 900 s | `no data from the provider for 900s` (a stream error) |
| between events | 300 s | `no data from the provider for 300s` |
| TCP keepalive | idle 15 s, interval 15 s, 3 probes | transport error |

A timeout is a stream error and goes through §1.7.

### 1.7 Retries and backoff (MUST)

Three replay points, all invisible to history (nothing partial is stored):

1. **Establish.** The request was answered with HTTP 429 or any 5xx before a stream existed.
   Up to 7 sends in total. Event `retry {phase:"establish", attempt:k, reason:"HTTP <status>: <first
   line of body, at most 160 chars>"}`. Wait: the response's `Retry-After` (integer seconds, capped
   at 60) when present, else `backoff(k-1)`.
2. **Stream restart.** Headers arrived but the stream failed (transport error, stream error, or a
   clean close) before its first canonical event. Up to 3 re-sends. Event `retry {phase:"stream",
   attempt:k, reason:<error text or "connection closed before the first event">}`, wait
   `backoff(k-1)`.
3. **Stream replay.** The stream failed after events were delivered (transport error, in-stream
   error frame, idle timeout, or EOF without completion). Up to 3 re-sends. The partial reply is
   discarded; each tool call that had surfaced gets `tool_result {preview:"not executed: the stream
   dropped and the request was sent again", data:{"replayed":true}}`; then `retry
   {phase:"stream_replay", attempt:k, reason:"the stream dropped after <n> events (<error>); the
   partial reply is discarded and the request sent again"}`; wait `backoff(k-1)`. Text already
   emitted is **not** retracted; the replayed text streams again.
   `<n>` counts canonical events delivered, `message_start` included (the `quantum_stream_error`
   golden has `1`).

`backoff(a)`: `capped = min(500 ms × 2^min(a,10), 8,000 ms)`; wait `capped/2 + jitter` with jitter
uniform in `[0, capped/2)`. So a = 0..4 waits in [250,500), [500,1000), [1000,2000), [2000,4000),
[4000,8000) ms, and every later attempt in [4000,8000) ms. Jitter comes from the host's randomness.

A transport failure **sending** the request (connection refused, DNS) is not retried on the
openai_chat and generate_content wires: it surfaces at once as `http: error sending request for url
(<url>)` (observed). Other 4xx are not retried; the loop's special 400 handlers (output cap, context
overflow) are in `03-loop.md` and `08-compaction.md`.

### 1.8 Thinking (MUST)

Reasoning arrives as its own canonical block and reaches hosts as `thinking` events:
openai_chat `delta.reasoning_content`, or `delta.reasoning` when the `reasoning_content` key is
absent (a present but null or non-string `reasoning_content` yields nothing; an empty string is
ignored), quantum
`thinking_delta`, generate_content parts with `thought: true`. How thinking is replayed on the next
request is per dialect (`05-dialects.md`).

## 2. Wire examples

openai_chat, as recorded in `conformance/scenarios/thinking/exchanges/*.response.json` (each line
one HTTP chunk):

```
data: {"id":"chatcmpl-1",…,"choices":[{"index":0,"delta":{"role":"assistant","content":null,"reasoning_content":"The user asks 2+2. "},"finish_reason":null}]}

data: {…"delta":{"role":"assistant","content":null,"reasoning_content":"That is 4."}…}

data: {…"delta":{"role":"assistant","content":"4"}…}

data: {…"delta":{},"finish_reason":"stop"}]}

data: {…,"choices":[],"usage":{"prompt_tokens":130,"completion_tokens":25,"total_tokens":155,"completion_tokens_details":{"reasoning_tokens":20}}}

data: [DONE]

```

Host events: `thinking` ×2, `text`, `usage`, `done{end_turn}`.

Parallel tool-call fragments (`tool_calls_parallel`):

```
data: {…"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"read_file","arguments":""}}]}…}
data: {…"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\""}}]}…}
data: {…"delta":{"tool_calls":[{"index":0,"function":{"arguments":":\"a.txt\"}"}}]}…}
data: {…"delta":{"tool_calls":[{"index":1,"id":"call_b",…
```

XML recovery input text (`xml_tool_recovery`), streamed as two `text` events:

```
I will read it.
<invoke name="read_file">
<parameter name="path">notes.txt</parameter>
</invoke>
```

becomes a call `xmltool_<NONCE>_0` `read_file {"path":"notes.txt"}`; the next request replays the
assistant message as `content` (the XML text) plus `tool_calls` with that id.

## 3. Invariants

1. Canonical events, and so host events, do not depend on chunk boundaries.
2. Block order in the stored message = index order = first-appearance order.
3. A tool call is executed only with an input that parsed (or was recovered); a broken input never
   reaches a tool, and a clipped one never reaches history.
4. A retried request is byte-identical to the one it replaces, apart from `max_tokens` when the loop
   clamped it.
5. No partial reply is ever persisted.
6. The xmltool nonce is drawn once per recovered message; ids are unique across turns.

## 4. Numbers

| item | value |
|---|---|
| establish attempts | 7 sends total |
| stream restarts / replays | 3 / 3 |
| backoff base / cap | 500 ms / 8,000 ms; wait in [cap/2, cap) |
| `Retry-After` cap | 60 s |
| `retry.reason` clip (establish) | first line, 160 chars |
| error body kept | first 2,000 chars |
| first-event / idle limits | 900 s / 300 s |
| connect timeout | 10 s |
| unparsed-argument excerpt | 1,500 chars |
| xmltool nonce | 20 hex chars |

## 5. Errors

| condition | text |
|---|---|
| delta for an unstarted block | `content_block_delta for unstarted index <n>` |
| no `message_stop` (adapter without EOF synthesis) | `stream ended before message_stop` |
| idle/first-event timeout | `no data from the provider for <n>s` |
| refused HTTP status | `api error <status>: <body, ≤2,000 chars>` |
| send failed (openai_chat, generate_content) | `http: error sending request for url (<url>)` |
| in-stream error object (openai_chat `error`, generate_content `error`, quantum `error`/`invalid_request`/`rate_limit`) | stream error carrying the error object; replayed per §1.7, else surfaced |
| generate_content `finishReason: MALFORMED_FUNCTION_CALL` | stream error `{"type":"malformed_function_call","message":"the model produced a function call the service could not parse"}` |

## 6. Left out of v1

- Anthropic Messages, OpenAI Responses and Gemini Interactions stream formats: those dialects are
  out (`05-dialects.md`).
- `citation` deltas and `server_tool_use` blocks: Anthropic only.
- The reasoning-loop watcher that cuts a stream whose thinking repeats (12 repeated sentences) and
  the interject salvage of a cut stream: [accretion]-grade heuristics; the operator can add them
  later.
- The duplicate `tool_start` the Rust emits when a quantum call is restarted by its atomic
  `tool_use` (`quantum_tool_call` golden): v1 emits one; the conformance comparator collapses a
  repeated `tool_start` for the same id.
- `retry` phases `reasoning_replay`, `strict_fast_path`.

## 7. Sources (reviewer only)

- `crates/agent-core/src/stream.rs:1-738` (framer, canonical events, accumulator, snapshot usage,
  broken JSON, `into_interrupted`).
- `crates/agent-core/src/xml_tool_calls.rs:1-299`.
- `crates/agent-core/src/tools.rs:540-586` (`__unparsed_arguments__`, 1,500 chars).
- `crates/agent-core/src/client.rs` (constants `RETRY_MAX_ATTEMPTS`, `RETRY_BASE_MS`,
  `RETRY_CAP_MS`, keepalive, connect timeout, `retry_after_secs`, `ERROR_BODY_CLIP`).
- `crates/agent-core/src/agent_loop.rs:45-52, 1711-2140` (establish/stream/stream_replay loops),
  `:2660-2680` (`next_within` timeout text); `options.rs:214-215` (900/300 s).
- `crates/agent-core/src/dialects/openai_chat.rs:545-760`, `quantum.rs:420-700`,
  `generate_content.rs:340-560` (adapters).
- Goldens: `thinking`, `tool_calls_parallel`, `xml_tool_recovery`, `quantum_tool_call`,
  `quantum_stream_error`, `provider_retry`, `provider_error`.
