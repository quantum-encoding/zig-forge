# 01 Events: the engine's event stream

The runtime reports everything a turn does as a stream of small JSON objects. The same objects
reach every host: AI Conductor decodes them from the FFI callback (`RustAgentEvent.swift`), the
headless CLI appends them to the `--events` file, and the (left-out) HTTP server wraps each in an SSE
frame. This file is the wire. `02-adk-traces.md` covers the per-call records built from it.

## 1. Behaviour

- One event is one JSON object with a string field `type` first, then the event's own fields.
- Every turn emits `session` first and `done` last. Nothing follows `done` for that turn.
- A host-side failure before or around the loop still ends with an `error` then a `done` with reason
  `error` (the "terminal pair").
- Events are emitted in the order things happen. A sink MUST NOT block the loop; if the consumer
  is gone, events are dropped and the turn still runs to the end, so storage stays consistent.
- Transports:
  - **Callback** (FFI and any embedding host): one compact JSON object per call.
  - **Events file** (`--events PATH`): one compact JSON object per line, `\n`-terminated, appended
    and flushed as each event happens (an observer can tail it mid-run).
  - **SSE** (left out with the HTTP server, recorded for completeness): `data: <json>\n\n`.

## 2. Serialization rules (byte compatibility)

The goldens compare masked bytes, so v1 MUST serialize exactly like this:

- Compact JSON: no spaces after `:` or `,`, no trailing newline inside an object.
- Field order: as listed in the tables below, `type` first.
- Optional fields marked *omit* are left out entirely when absent; never written as `null`.
  Fields marked *null* are written as `null` when absent.
- Integers: plain decimal, no exponent, no `.0`.
- Floats (`cost_usd`, `approx_cost`): shortest digits that round-trip to the same f64, with this
  notation (measured on the Rust serializer):

  | value | written |
  |---|---|
  | 0 | `0.0` |
  | 3 | `3.0` (an integral float keeps `.0`) |
  | 0.003735 | `0.003735` |
  | 0.0010002000000000001 | `0.0010002000000000001` |
  | 1e-5 | `0.00001` (decimal from 1e-5 inclusive) |
  | 9.99e-6 | `9.99e-6` (below 1e-5: scientific, no `+`, no padding) |
  | 1.5e-6 | `1.5e-6` |
  | 123456789 | `123456789.0` |
  | 1e15 | `1000000000000000.0` |
  | 1e16 | `1e+16` (from 1e16 up: scientific with `+`) |

  Costs are sums of products of f64s; v1 MUST compute them in f64 in the order `09-usage-cost.md`
  gives, or the last digit differs.
- Strings: UTF-8 written raw (no `\uXXXX` for non-ASCII, `/` not escaped, U+2028 and DEL raw).
  Escaped: `"` → `\"`, `\` → `\\`, and control characters below 0x20: `\b \f \n \r \t` short forms,
  every other one as `\u00XX` with lowercase hex.
- Booleans `true`/`false`.

## 3. The events

Status column: **v1** = MUST emit; **v1-opt** = SHOULD emit, consumers tolerate absence;
**out** = left out of v1 (see section 8).

| `type` | fields, in order | status | when |
|---|---|---|---|
| `session` | `id` string, `model` string | v1 | first event of every turn (new or resumed session) |
| `estimate` | `input_tokens` int, `approx_cost` float | v1-opt | right after `session`, only when the pre-flight estimate exceeds the threshold (§5) |
| `text` | `content` string | v1 | one per streamed text delta, as received |
| `thinking` | `content` string | v1 | one per streamed reasoning delta |
| `steered` | `content` string | v1 | an operator message folded into the running turn entered history (`03-loop.md`) |
| `retry` | `phase` string, `attempt` int, `reason` string | v1 | a request was re-issued (§6) |
| `citation` | `citation` any | out | provider citation delta (Anthropic only) |
| `tool_start` | `id` string, `name` string | v1 | the model began a native tool call (its input may still be streaming) |
| `tool_input_progress` | `id`, `name`, `chars` int, `est_tokens` int, `path` string *omit* | v1-opt | input growth of a streaming tool call (§5) |
| `generating` | `quiet_ms` int, `after` string, `est_tokens` int | v1 | the open model call carried no content for 2 s (§5) |
| `server_tool` | `id`, `name` | out | provider-run tool (Anthropic advisor) |
| `tool_executing` | `id`, `name`, `input` object | v1 | an auto-class call starts executing; `input` is the full, validated input |
| `tool_progress` | `id`, then the progress object's own keys flattened in | v1-opt | live progress from a long tool; a non-object payload is wrapped as `{"value": …}` |
| `tool_result` | `id`, `name`, `preview` string, `data` any | v1 | a call finished (or was refused); `preview` is exactly what the model is sent, `data` the host payload |
| `job_parked` | `id`, `name`, `job` string | out | background-job parking |
| `action_staged` | `id`, `tool` string, `input` object, `description` string | v1 | a confirm-class call is waiting on approval (`07-permissions.md`) |
| `client_tool` | `id`, `tool` string, `input` object | v1 | a host-executed tool must run in the host (`06-tools.md`) |
| `action_resolved` | `id`, `decision` string, `result` any | v1 | a staged action was approved/denied/abandoned |
| `context_window` | `model`, `tokens` int, `previous` int, `source` string | v1-opt | a server reported a window different from the assumed one (`08-compaction.md`) |
| `tool_results_cleared` | `cleared_ids` [string], `kept_recent` int, `tokens_before` int, `tokens_after` int, `context_window` int | v1 | compaction tier 1 (`08`) |
| `compaction` | `dropped_units` int, `tokens_before` int, `tokens_after` int, `handoff` bool, `context_window` int | v1 | compaction tier 2 (`08`) |
| `usage` | see below | v1 | after every completed model call |
| `refusal` | `message` string, `category` string *null* | v1 | the provider refused (stop reason `refusal`) |
| `error` | `message` string | v1 | a failure; always followed (eventually) by `done` |
| `contract` | `schema`, `max_repairs` | out | result contracts |
| `result` | `value` | out | result contracts |
| `result_rejected` | `attempt`, `max_repairs`, `problems` | out | result contracts |
| `todo_nudge` | `attempt`, `max_nudges`, `open`, `total`, `next` *omit*, `unbacked_claim` *omit* | out | todo guard |
| `chronos_tick` | `id` *omit*, `tick`, `sha`, `paths` | out | chronos |
| `chronos_warning` | `kind`, `message` | out | chronos |
| `done` | `reason` string | v1 | last event of every turn |

### `usage`

Fields in order: `tokens_in` int, `tokens_out` int, `context_tokens` int, `cache_read` int,
`cost_usd` float, `cost_is_estimate` bool, `cost_unpriced` bool, `ttft_ms` int *omit*, `call` object
*omit* (v1 always sends it).

| field | meaning | per call or cumulative |
|---|---|---|
| `tokens_in` | prompt tokens of every call in the session so far (fresh + cache read + cache write) | **session cumulative** (seeded from the store on resume) |
| `tokens_out` | output tokens of every call so far | **session cumulative** |
| `context_tokens` | this call's prompt: fresh + cache read + cache write | per call |
| `cache_read` | this call's cache-read tokens | per call |
| `cost_usd` | session-cumulative cost (provider-reported where the dialect sends it, else price-table estimate; unpriced calls add 0) | **session cumulative** |
| `cost_is_estimate` | false only when the just-completed call's cost came from the provider | per call |
| `cost_unpriced` | the just-completed call had no price row and added 0 | per call |
| `ttft_ms` | request sent → first content (text, thinking or tool block) | per call; omitted when the call carried no content |

`call` (one model call on its own, never a total): `model` string, `input_tokens` int (FRESH input,
cache excluded), `cache_read` int, `cache_write` int, `output_tokens` int (reasoning included),
`reasoning_tokens` int *omit* (only when the provider reported it; never a guessed 0), `cost_usd`
float (this call), `duration_ms` int (request sent → end of response), `stop_reason` string *omit*
(canonical: `end_turn`, `tool_use`, `max_tokens`, `refusal`, …), then the local-server measurements,
each *omit*: `prefill_tokens`, `prefill_ms`, `gen_tokens`, `gen_ms`, `model_memory_bytes`
(Ollama-only today; `09-usage-cost.md`).

Invariant: per-call fields never carry session totals. `tokens_in` and `cost_usd` are the only
cumulative fields and are named as such here; a console that wants the session figure for
`cache_read` adds the per-call values up.

### `done.reason`

| reason | v1 | meaning |
|---|---|---|
| `end_turn` | v1 | the model finished |
| `awaiting_confirmation` | v1 | paused on staged actions |
| `max_tokens` | v1 | the call stopped on its output cap; no automatic continuation |
| `max_iterations` | v1 | tool-round cap reached |
| `budget` | v1 | the cost ceiling was reached (paired with `error`) |
| `context_exceeded` | v1 | the window cannot hold the request even after compaction (paired with `error`) |
| `refusal` | v1 | provider refusal (paired with `refusal`, not `error`) |
| `error` | v1 | any failure, cancel included (paired with `error`) |
| `loop_detected` | v1-opt | repeated identical tool calls after a warning (`03-loop.md`) |
| `awaiting_job`, `pause_limit`, `result_submitted`, `schema_invalid` | out | background jobs, pause-turn, result contracts |

AI Conductor maps any reason it does not know to `error`; `loop_detected` and the result-contract
reasons are already in that bucket on today's app.

## 4. Wire examples (from the goldens, masked)

Plain text turn (`conformance/scenarios/plain_text/events.jsonl`):

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"text","content":"Hello"}
{"type":"text","content":" there."}
{"type":"usage","tokens_in":120,"tokens_out":3,"context_tokens":120,"cache_read":0,"cost_usd":0.0,"cost_is_estimate":true,"cost_unpriced":true,"ttft_ms":"<MS>","call":{"model":"conf-model","input_tokens":120,"cache_read":0,"cache_write":0,"output_tokens":3,"cost_usd":0.0,"duration_ms":"<MS>","stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

One tool round (`tool_call_one`): `usage` for the call that asked for the tool comes BEFORE the
tool runs; the cumulative `tokens_in` grows across calls (900, then 900 + 960 = 1860):

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"tool_start","id":"call_1","name":"read_file"}
{"type":"tool_input_progress","id":"call_1","name":"read_file","chars":10,"est_tokens":2}
{"type":"tool_input_progress","id":"call_1","name":"read_file","chars":20,"est_tokens":5,"path":"notes.txt"}
{"type":"usage","tokens_in":900,"tokens_out":20,"context_tokens":900,…,"stop_reason":"tool_use"}}
{"type":"tool_executing","id":"call_1","name":"read_file","input":{"path":"notes.txt"}}
{"type":"tool_result","id":"call_1","name":"read_file","preview":"alpha\nbeta\ngamma","data":{"path":"notes.txt","lines":3,"offset":1,"shown":3}}
{"type":"text","content":"It lists alpha, beta and gamma."}
{"type":"usage","tokens_in":1860,"tokens_out":30,"context_tokens":960,…}
{"type":"done","reason":"end_turn"}
```

A recovered XML tool call has no `tool_start` (it is found after the stream ends) and an id of the
form `xmltool_<20 hex>_<i>` (`xml_tool_recovery`). A failed tool's `preview` is the compact JSON
`{"error":"…"}` and `data` is the same object (`tool_error`). A provider retry (`provider_retry`):

```
{"type":"retry","phase":"establish","attempt":1,"reason":"HTTP 429: {\"error\":{\"message\":\"Rate limit reached\",\"type\":\"rate_limit\"}}"}
```

A provider refusal of the request (`provider_error`):

```
{"type":"error","message":"api error 400: {\"error\":{\"message\":\"model not found: conf-model\",\"type\":\"invalid_request_error\"}}"}
{"type":"done","reason":"error"}
```

## 5. Exact numbers

| item | value |
|---|---|
| `generating` beat | first after 2,000 ms of silence counted from sending the request (or from the latest content), then every 2,000 ms while the silence lasts; never while content keeps arriving |
| `generating.after` | `start` before any content, else the kind that arrived last: `thinking`, `text`, `tool` |
| `generating.est_tokens` | `s = streamed_chars / 4` (integer division; chars = Unicode scalar values of text, thinking and tool-input deltas). If no content yet: 0. If the span first→last content is under 1 s or `s < 8`: `s`. Else `s + floor(s / span_seconds * quiet_seconds)` |
| `tool_input_progress` | at most one per call per 250 ms while the input streams, plus the final count when the call's block closes (only if it grew since the last one sent); `est_tokens = chars / 4`; `path` is the call's `path` or `file_path` argument once the first 4,096 bytes of input name it |
| `estimate` threshold | emitted only when `approx_cost > 0.10` USD, where `approx_cost = input_tokens × input_price_per_Mtok / 1e6` for the session model; never for an unpriced model. `input_tokens` estimates only the new user content: `ceil(chars / 3.8)` over the compact JSON of its content blocks (base64 payloads excluded) plus 1,600 per image. Golden `estimate`: a 40,000-char prompt serializes to 40,028 chars → 10,534 tokens → $0.10534 on `gpt-6-astra` ($10/M). This is the one estimated token count that reaches a host (`09-usage-cost.md`) |
| `ttft_ms` | ms from the request being sent (after any establish backoff) to the first text, thinking or tool block |
| `refusal.message` when the provider gives none | `The model declined this request for safety reasons.` |

## 6. `retry.phase`

| phase | v1 | trigger | attempts |
|---|---|---|---|
| `establish` | v1 | HTTP 429 or 5xx before any stream | up to 7 sends in total (6 retries); `reason` is `HTTP <status>: <first line of body, ≤160 chars>`; wait = `Retry-After` seconds (capped at 60) if sent, else the backoff in `04-streaming.md` |
| `stream` | v1 | headers arrived, then the stream died or closed before its first event | 3 re-issues; `reason` is the transport error text or `connection closed before the first event` |
| `stream_replay` | v1 | the stream died after events were delivered (reset, in-stream error frame, idle timeout, EOF before completion) | 3 re-issues; partial reply discarded; each tool call that had surfaced gets a `tool_result` with preview `not executed: the stream dropped and the request was sent again` and data `{"replayed":true}` first |
| `output_cap` | v1-opt | 400 naming the output cap or window headroom | ≤ 2 |
| `reasoning_replay` | out | Responses-API reasoning items refused | 1 |
| `strict_fast_path` | out | result-contract strict flag refused | 1 |

`attempt` is 1-based: the second send is attempt 1.

## 7. What consumers read

AI Conductor (`RustAgentEvent.swift`, lenient decoder; unknown `type` → ignored):

- Required (decode fails without them): `session.id/model`, `estimate.input_tokens/approx_cost`,
  `text.content`, `thinking.content`, `generating.quiet_ms`, `steered.content`, `tool_start.id/name`,
  `tool_executing.id/name/input`, `tool_progress.id`, `tool_result.id/name/preview`,
  `action_staged.id/tool/description`, `client_tool.id/tool`, `action_resolved.id/decision`,
  `compaction.dropped_units/tokens_before/tokens_after`, `usage.tokens_in/tokens_out`,
  `refusal.message`, `error.message`, `done.reason`.
- Read when present: `generating.after/est_tokens`, `tool_result.data`, `context_window.*`,
  `tool_results_cleared.cleared_ids/tokens_before/tokens_after/context_window`,
  `usage.context_tokens/cache_read/cost_usd/cost_is_estimate/ttft_ms/call`.
- Not read today: `tool_input_progress`, `retry`, `compaction.handoff/context_window`,
  `tool_results_cleared.kept_recent`, `usage.cost_unpriced`. v1 still emits them (other consoles
  and the goldens do read them).

## 8. Invariants

1. `session` first, `done` last, exactly once each per turn.
2. Every `tool_start` id later gets exactly one of: `tool_executing` + `tool_result`,
   `action_staged` (+ later `action_resolved` in the resuming turn), `client_tool`, or a
   `tool_result` that says why it never ran. A host never holds an open tool card.
3. A recovered (XML) call gets no `tool_start`; it goes straight to `tool_executing`.
4. `usage` follows the stream of the call it describes and precedes that call's tool executions.
5. `tokens_in`, `tokens_out` and `cost_usd` never decrease within a session.
6. `error` is always followed by `done` before the turn's events end.
7. `tool_result.preview` is byte-for-byte the tool_result content the next request carries.

## 9. Errors

- A transport or provider failure the loop cannot recover: `error` with the failure text, then
  `done{error}`. Text shapes seen in the goldens: `api error <status>: <body, ≤2,000 chars>` for a
  refused request; `http: error sending request for url (<url>)` for a refused connection.
- Cancel: `error` `Cancelled.` then `done{error}` (`03-loop.md`).
- A sink failure is never an error: events are dropped.

## 10. Left out of v1

- `citation`, `server_tool`: Anthropic-only content types; v1 has no Anthropic dialect.
- `job_parked`, `done{awaiting_job}`: background-job parking of foreground calls.
- `contract`, `result`, `result_rejected`, `done{result_submitted|schema_invalid}`: result contracts
  (`--output-schema`); a separate feature that v1 does not need to run a turn.
- `todo_nudge`: the todo guard (no todo tool in v1).
- `chronos_tick`, `chronos_warning`: chronos is out.
- `retry{reasoning_replay}`, `retry{strict_fast_path}`: Responses API and result contracts.
- `done{pause_limit}`: Anthropic `pause_turn`.
- SSE framing of events (`data: …\n\n`): only the HTTP server used it.

## 11. Sources (reviewer only)

- `crates/agent-core/src/events.rs` (whole file): types, serde attributes, `DoneReason::as_str`.
- `crates/agent-core/src/agent_loop.rs:45-52` (stream restart/replay attempts), `:508-535`
  (stream event → `text`/`thinking`/`tool_start`), `:536-760` (`QUIET_BEAT`, `StreamWatch`,
  `est_tokens`, `ToolInput`, 250 ms throttle, `PATH_SCAN_LIMIT`), `:1711-1800` (establish retry,
  reason clipping), `:1990-2140` (stream/stream_replay), `:826` refusal default.
- `crates/agent-core/src/agent.rs:750-812` (estimate, session-first order); `options.rs:197`
  (`estimate_threshold_usd: 0.1`).
- `crates/agent-core/src/client.rs` (`RETRY_MAX_ATTEMPTS 7`, `retry_after_secs` cap 60).
- `crates/agent-ffi/src/lib.rs:383-388, 1124-1135` (terminal pair, `Cancelled.`).
- Float/string spelling measured with serde_json 1.0.157 (the workspace's) in a scratch program.
- `~/work/apple_apps/aiconductor/aiconductor/aiconductor/Store/RustAgent/RustAgentEvent.swift` @ 435a5a1d.
