# 02 ADK envelope, per-call records and traces

Scope: how engine events become ADK events (the wire the fleet's consoles read), the per-call
record that rides on them, the spans behind the consoles' Traces tab, the stored-session
projection, and who consumes each. The engine events themselves (`usage`, `tool_executing`, …) are
defined by the event-stream area; this file only says what the ADK layer reads from them.

## 1. Behaviour

### 1.1 Where this exists at all

- The `rust-agent` CLI emits **no** ADK events and **no** spans. `--json` and `--events` carry
  engine data only (see 1.10). The ADK layer lives in the SDK's HTTP launcher and is served on:
  - the `agent-launcher` binary (`/api/...`), and
  - **defense-node**, which links the SDK in-process, builds a launcher and mounts its router at
    `/agents` behind its own session auth plus a per-start bearer. The web console's base is
    `/agents/api`, so it calls `/agents/api/run_sse`, `/agents/api/apps/{app}/users/{user}/sessions/{id}`
    and `/agents/api/debug/trace/session/{id}`. Records travel over HTTP: live over SSE, stored ones
    from the session store (SQLite `agents.db`), spans from process memory. No file, no bucket.
- The FFI's inspect call returns the same stored event projection (1.7) **without** the per-call
  fields: its per-call data is a separate snake_case `interactions` array (1.9).
- v1 split: the runtime MUST provide the translator (1.3), the per-call record (1.4) and the span
  builder (1.5) as pure functions over engine events plus host-supplied clock and ids. Serving the
  HTTP routes (1.8) is a host job: SHOULD, [open] which host does it.

### 1.2 Host inputs (none read directly)

| Input | Used for | Host interface name (see `12-host-interface.md`) |
|---|---|---|
| wall clock, ns since the Unix epoch | span `start_time`/`end_time`; event `timestamp` (= ns / 1e9 as a float) | `clock.wall_ns` |
| UUID v4 source | event `id`, `invocationId`, span/trace ids, ADK session ids | `random.uuid_v4` |
| message rows (`seq`, role, blocks) and their write times (ms) | stored projection | `store.message_rows`, `store.message_times` |
| interaction ledger rows | per-call fields on stored events | `store.session_interactions` |
| action ledger, pending actions | approval marks, waiting cards | `store.session_actions`, `store.pending_actions` |
| span sink | where finished spans go | `trace.record(session, spans)` |
| event sink | where ADK events go (SSE writer) | `adk.emit(event)` |

`durationMs` and `ttftMs` are measured by the engine loop on its monotonic clock and arrive on the
`usage` event; this layer never times a model call itself.

### 1.3 Engine event → ADK event (the translator) — MUST

One translator per run (one `run_sse` request, one confirmation answer, one auto-judge pass). At
creation it fixes: `invocationId` = `"inv-"` + UUID v4 (hyphenated, lowercase), a trace id, a root
span id, and its start time. Every event it emits gets that `invocationId`.

Every ADK event starts from this base, keys in this order:

```
{"id":<UUID>,"invocationId":<inv>,"author":<a>,"timestamp":<secs float>,"partial":<bool>,"content":{"role":<r>,"parts":[...]}}
```

`id` is a fresh UUID v4 per frame. `author` is the app (profile) name for everything the engine
says, `"user"` for echoed answers, `"approval judge"` for judge notes. `role` is `"model"` on every
live event except the user echo (`"user"`). `timestamp` is taken when the event object is built.

The translator buffers streamed text and thought, and keeps at most one **pending call** (the
per-call record from the latest `usage` event, plus the wall time it arrived).

| Engine event | ADK output |
|---|---|
| `session` | nothing; adopts `id` as the session for spans only if the request named none |
| `text` | append to text buffer; emit a partial: `parts:[{"text":<delta>}]`, `partial:true` |
| `thinking` | append to thought buffer; emit a partial: `parts:[{"text":<delta>,"thought":true}]` |
| `usage` with `call` present | if a call is still pending: flush (below); if still pending after that, emit an empty non-partial model event to carry it. Then the new call becomes pending. Emits nothing itself. |
| `usage` without `call` | ignored |
| `tool_executing` | flush; remember (tool id → now, name); emit `parts:[{"functionCall":{"id","name","args":<input>}}]` |
| `tool_result` | flush; emit `parts:[{"functionResponse":{"id","name","response":R}}]`, R = `{"result":<preview>}` when `data` is JSON null, else `{"result":<data>,"preview":<preview>}`; if the id was seen in `tool_executing`, close an `execute_tool` span |
| `action_staged` | remember (action id → tool); flush; emit `parts:[{"functionCall":{"id":<action id>,"name":"adk_request_confirmation","args":{"hint":<description>,"originalFunctionCall":{"name":<tool>,"args":<input>}}}}]` |
| `action_resolved` | look up and forget the tool name for the id (`""` if unknown); flush; emit `parts:[{"functionResponse":{"id","name":<tool>,"response":{"result":<result>}}}]` |
| `client_tool` | emit `parts:[{"functionCall":{"id","name":<tool>,"args":<input>}}]` (no flush, no answer) |
| `refusal` | emit model event, empty parts, then `"errorCode":<category or "REFUSAL">,"errorMessage":<message>` |
| `error` | emit model event, empty parts, then `"errorCode":"RUN_ERROR","errorMessage":<message>` (no flush first) |
| `retry` with `phase` `stream_replay` or `reasoning_loop` | clear both buffers (the discarded reply's text never reaches a consolidated event) |
| `done` | once per translator: flush with `turnComplete` |
| every other event | ignored (`estimate`, `steered`, `citation`, `tool_start`, `tool_input_progress`, `generating`, `server_tool`, `tool_progress`, `job_parked`, `context_window`, `tool_results_cleared`, `compaction`, `contract`, `result`, `result_rejected`, `todo_nudge`, `chronos_tick`, `chronos_warning`, other `retry` phases) |

**Flush** (consolidate): take both buffers. Parts = `[{"text":<thought>,"thought":true}]` if thought
is non-empty, then `[{"text":<text>}]` if text is non-empty. If no parts and not turn-complete: emit
nothing. Otherwise emit one non-partial model event with those parts; on turn-complete append
`"turnComplete":true`.

**Attaching the pending call:** every emitted event that is non-partial **and** whose author is not
`"user"` takes the pending call if there is one (1.4 `apply`) and records its `generate_content`
span. So a call lands on the first such event after its `usage`: the consolidated text when the
model wrote text before a tool call, else the `functionCall`, the confirmation card, the error, the
refusal, or the turn-complete event. A call is never attached twice; partials never carry one.

**Finish** (end of the run, after the engine returns): if `done` was not seen, flush with
`turnComplete` (an event with empty parts if nothing is buffered). Then record the run's spans once.

**Pre-run failure** (the engine refused the send, e.g. session busy): emit the `RUN_ERROR` event with
the error text, then Finish (an empty `turnComplete` event).

Consequences worth knowing (all observed, MUST be reproduced for byte-compat):
- A tool call refused before it ran (deny list, schema) has a `tool_result` and no
  `tool_executing`: the live stream shows its `functionResponse` with no `functionCall`, and no
  `execute_tool` span is recorded.
- A confirm-class call that is approved runs under the card: `action_resolved` gives a
  `functionResponse` but no `execute_tool` span.
- Parallel tool calls: one `functionCall` event per `tool_executing`, one `functionResponse` per
  `tool_result` in completion order; never several parts in one event.
- `error`/`refusal` do not flush: text streamed before them lands on the `turnComplete` event that
  follows. The console then shows that text twice (once under the error row it merges into, once as
  the final row). [open] whether v1 flushes before an error (breaks byte-compat, fixes the console).
- On `stream_replay` the engine first emits a `tool_result` (`data:{"replayed":true}`) for each tool
  call the dropped stream had started; that `tool_result` flushes the discarded text before the
  `retry` clears the buffers, so in that case the discarded text does reach a consolidated event.
  [accretion]

### 1.4 The per-call record — MUST

Built from one `usage` event: its `call` object, its `ttft_ms`, `cost_is_estimate`,
`cost_unpriced`. Fields and derivation:

| Field | From | Note |
|---|---|---|
| model | `call.model` | |
| prompt | `call.input_tokens + call.cache_read + call.cache_write` | the whole prompt, cached prefix included |
| cached | `call.cache_read` | |
| cache_write | `call.cache_write` | |
| output | `call.output_tokens` | everything generated, reasoning included |
| reasoning | `call.reasoning_tokens` | absent ≠ 0 |
| cost_usd | `call.cost_usd` | this call only, never the session total on the `usage` event |
| cost source | `"unpriced"` if `cost_unpriced`; else `"estimate"` if `cost_is_estimate`; else `"provider"` | unpriced wins |
| duration_ms | `call.duration_ms` | |
| ttft_ms | `usage.ttft_ms` (top level, not in `call`) | optional |
| stop_reason | `call.stop_reason` | optional |
| prefill_tokens, prefill_ms, gen_tokens, gen_ms, model_memory_bytes | same names in `call` | optional; only local servers report them |

It goes onto the closing event as four keys, appended in this order after whatever the event
already has:

1. `usageMetadata`, keys in this order:
   - `promptTokenCount` = prompt
   - `candidatesTokenCount` = output − reasoning (saturating at 0; reasoning absent counts as 0)
   - `totalTokenCount` = prompt + output
   - `cachedContentTokenCount` = cached, **only if cached > 0**
   - `thoughtsTokenCount` = reasoning, **only if reasoning is present** (present 0 is emitted as 0)
2. `modelVersion` = model
3. `finishReason`, only if stop_reason is present:

   | stop_reason | finishReason |
   |---|---|
   | `end_turn`, `tool_use`, `stop_sequence`, `pause_turn`, `stop` | `STOP` |
   | `max_tokens`, `length` | `MAX_TOKENS` |
   | `refusal`, `content_filter` | `SAFETY` |
   | anything else | the value ASCII-uppercased |
4. `customMetadata`: the event's existing `customMetadata` object (if any) with key `call` set to,
   keys in this order:
   - `model`, `durationMs`, `costUsd`, `cost` — always
   - `ttftMs` — if present
   - `stopReason` — if present (the engine's spelling, e.g. `end_turn`)
   - `cacheWriteTokens` — only if cache_write > 0
   - `prefillTokens`, `prefillMs`, `genTokens`, `genMs`, `modelMemoryBytes` — each only if present

Session running totals (`tokens_in`, `tokens_out`, the session `cost_usd`, `context_tokens`) never
reach this record: a console adds the per-call figures up, so totals here would compound.

Flat-rate lanes (the engine's subscription lane) book 0: the record says `costUsd` 0.0 with `cost`
`"estimate"`, while the `usage` event's own `cost_usd` carries the list-price estimate. [open] keep.

### 1.5 Spans — MUST shape, SHOULD store

Three kinds, ADK's `/debug/trace` shape. One object per span, keys in this order:

```
{"name","start_time","end_time","span_id","trace_id","parent_span_id","attributes"}
```

- `start_time`, `end_time`: integer ns since the epoch. `end_time` is clamped to ≥ `start_time`.
- `span_id`: the first 16 chars of a UUID v4 in 32-hex form (lowercase). `trace_id`: a UUID v4 in
  32-hex form. One trace id and one root span per translator (run).
- `parent_span_id`: `""` (empty string, not null) for the root; the root's id for every other span.
  The tree is always two levels.
- `attributes`: an object whose values are **all JSON strings** (numbers as decimal text). Every
  span starts with `gcp.vertex.agent.invocation_id` (= the run's `invocationId`) and
  `gcp.vertex.agent.session_id` (the session id known at that moment; `""` if none yet).
- No status, no `logs`, no `error.type`, no events. A failed model call produces no span at all.

| Span | name | timing | attributes after the two common ones, in order |
|---|---|---|---|
| root | `invoke_agent <app>` | start = translator creation; end = Finish | `gen_ai.operation.name`=`invoke_agent`, `gen_ai.agent.name`=app |
| model call | `generate_content <model>` | end = wall time the `usage` event reached the translator; start = end − duration_ms × 1,000,000 (saturating at 0) | `gen_ai.operation.name`=`generate_content`, `gen_ai.request.model`, `gen_ai.usage.input_tokens` (= prompt), `gen_ai.usage.output_tokens` (= output), `gen_ai.response.finish_reasons` (the finishReason string, `""` if none; a string, not an array), `gcp.vertex.agent.event_id` (= id of the event the call attached to) |
| tool | `execute_tool <tool>` | start = `tool_executing` arrival; end = `tool_result` arrival | `gen_ai.operation.name`=`execute_tool`, `gen_ai.tool.name`, `gen_ai.tool.call.id`, `gcp.vertex.agent.event_id` (= id of the `functionResponse` event) |

Order handed to the sink at Finish: root first, then model and tool spans in the order they closed
(a model span closes when its call attaches, not when `usage` arrives). Nothing is recorded if the
session id is still empty or the list is empty.

Rust's store (SHOULD for whichever host keeps spans): in memory, keyed by session id; at most
**2,000 spans per session** (oldest dropped first) and **256 sessions** (the session first seen
earliest is dropped). A restart forgets every span; the per-call fields survive on stored events.
`GET .../debug/trace/session/{id}` answers the JSON array, `[]` for an unknown session (200, never
404). Read by session id alone, behind the same bearer as the rest of `/api`. [open] persist spans.

### 1.6 Confirmation and auto-judge envelopes — SHOULD

- The console answers a card by posting a `functionResponse` named `adk_request_confirmation` with
  `response.confirmed` (bool; missing or non-bool = false). The run echoes it first as
  `author:"user"`, `role:"user"`, `parts:[{"functionResponse":{"id","name":"adk_request_confirmation","response":{"confirmed":<b>}}}]`,
  then streams the resumed turn under a new translator (new `invocationId`, new trace).
- Auto-judge echoes are the same with `response:{"confirmed":<b>,"by":<judge>,"why":<text>}`; a
  card the judge looked at and left gets a note: `author:"approval judge"`, `role:"model"`,
  `parts:[{"text":"<judge> left this <tool> for you: <why>"}]`. The judge itself is Left out (see
  the approvals area).

### 1.7 Stored-session projection — SHOULD

What `GET .../sessions/{id}` returns as `events`, one event per stored message row:

- `id` = `"row-"` + the row's `seq` formatted as a decimal with no trailing `.0` (`seq` 1.0 → `row-1`,
  2.5 → `row-2.5`). Stable across reads.
- `invocationId` `""`, `partial` false, no `turnComplete`.
- author/role: user and system rows → `"user"`/`"user"`; assistant rows → app/`"model"`; a row
  holding any `functionResponse` part has author = app (its role stays `"user"`).
- `timestamp`: the row's write time (ms / 1000 as a float) when the store has it, else read time.
- Parts per block: text → `{"text"}`; thinking → `{"text","thought":true}`; tool use →
  `{"functionCall":{"id","name","args"}}`; server tool use → the same plus sibling `"serverSide":true`;
  tool result → `{"functionResponse":{"id":<tool_use_id>,"name":"","response":{"result":<content>}},"isError":<bool, default false>}`;
  image/document/audio/video with a base64 source → `{"inlineData":{"mimeType","data"}}`; anything
  else → `{"raw":<block>}`.
- Per-call fields: each ledger row whose `detail.row_seq` names an assistant row's seq goes on that
  row's event (same four keys as 1.4). If any ledger row lacks `row_seq`, pair by position instead,
  and only if the assistant-row count equals the ledger-row count; otherwise attach nothing. [accretion]
  Ledger → record: prompt = input + cache_read + cache_write columns; reasoning, ttft, stop reason
  and the five server figures from `detail` keys `reasoning_tokens`, `ttft_ms`, `stop_reason`,
  `prefill_tokens`, `prefill_ms`, `gen_tokens`, `gen_ms`, `model_memory_bytes`; cost source from
  `detail.cost.estimated` / `detail.cost.unpriced` (each defaulting to false, so a row with no
  `detail` reads `"provider"`; [open] that overclaims).
- `customMetadata.approvals`: on each event carrying `functionResponse` parts, a map call id →
  `"approved"` (action confirmed) or `"declined"` (action rejected and its stored result parses as
  JSON with `"rejected":true`). Other rejections (refused before a card) are unmarked.
- Waiting cards appended at the end, one event each: id `"staged-<action id>"`, author app, role
  `"model"`, the `adk_request_confirmation` call as in 1.3 with the tool registry's description as
  `hint`. Parked jobs and client-executed tools are excluded.
- Envelope: `{"id","appName","userId","lastUpdateTime","events","state":{}}`; `lastUpdateTime` =
  latest row write time in seconds, else read time if there are rows, else 0.

v1 makes this possible by writing, on every ledger row, `detail` with: `cost:{"estimated","unpriced"}`,
`lane` (if known), `advisor:{"calls","model"}` (if advisor calls > 0), `server_tool_use` (if the
provider reported it), `ttft_ms`, `reasoning_tokens`, `stop_reason`, `row_seq`, and the five server
figures, each only when present. MUST if v1 keeps an interaction ledger.

Live vs stored differ: a live `functionResponse` carries the tool name, role `"model"` and a
`preview`; a stored one has name `""`, role `"user"` and a sibling `isError`. [accretion]

### 1.8 HTTP routes (under the launcher's `/api`) — SHOULD, host

| Route | Answer |
|---|---|
| `POST /run_sse` | body `appName`/`app_name`, `userId`/`user_id`, `sessionId`/`session_id` (optional), `newMessage`/`new_message` `{role, parts}`, optional `model` (a lane), `effort` (one word: ≤16 chars, all lowercase ASCII letters, else 400), `streaming` (ignored). Parts: `text` (joined with `\n`), `inlineData` (attachments), `functionResponse` (only `adk_request_confirmation`, needs `sessionId`). 200 `text/event-stream`, headers `cache-control: no-cache`, `x-accel-buffering: no`, one `data: <compact JSON>\n\n` frame per event. Errors before streaming: JSON `{"error":"..."}` with 400 (no text or file, bad effort, bad part, unknown lane, workflow app), 404 (unknown app), 500. |
| `GET /debug/trace/session/{session}` | the span array (1.5) |
| `GET/POST /apps/{app}/users/{user}/sessions` | list (title = first user text, trimmed, first 120 chars, omitted when empty) / create (UUID v4 id) |
| `GET/DELETE /apps/{app}/users/{user}/sessions/{session}` | 1.7 / delete (404, 409 while a turn runs, 501 if the store cannot) |
| `DELETE /apps/{app}/users/{user}/sessions/{session}/events/row-<seq>` | delete the turn starting at that user row; `{"deleted":n}` |
| `GET /list-apps`, `/console/apps`, `/console/me`; `GET /run_live` | host / Left out |

Sessions are scoped `<sdk scope>/<app>/<user>`.

### 1.9 FFI inspect document — SHOULD (if v1 exposes inspect)

`{"session":{...},"app","events":<1.7 events without per-call fields, approvals or waiting cards>,"actions":[{"id","tool","status","input","result","result_client"}],"interactions":[{"model","input_tokens","output_tokens","cache_read_tokens","cache_write_tokens","cost_usd","duration_ms","detail"}],"checkpoints":[...],"cost_usd"}`.
Events are camelCase ADK; everything around them snake_case.

### 1.10 The CLI (`rust-agent`)

- `--events P`: creates/truncates P, writes every engine event as one compact JSON line, flushed per
  line; an unwritable path is reported once on stderr and the run continues. The `usage` lines are
  the complete input to 1.4:
  `{"type":"usage","tokens_in","tokens_out","context_tokens","cache_read","cost_usd","cost_is_estimate","cost_unpriced","ttft_ms"?,"call":{"model","input_tokens","cache_read","cache_write","output_tokens","reasoning_tokens"?,"cost_usd","duration_ms","stop_reason"?,"prefill_tokens"?,"prefill_ms"?,"gen_tokens"?,"gen_ms"?,"model_memory_bytes"?}}`
  (`?` = omitted when absent).
- `--json`: one object on stdout, shaped by the CLI, no ADK: `ok`, `outcome`, `result`,
  `last_rejection`, `text`, `model`, `session_id`, `backend`, `provider`, `tools`,
  `usage:{input,output,cache_read,cost_usd,cost_unpriced}`, `actions`, `ticks`,
  `chronos_warnings`, `refusal`, `errors`, `verification:{summary,code_edits,verified,bounced}`,
  `kept_running`. `usage.cache_read` is the sum of per-call `cache_read`; `input`/`output`/`cost_usd`
  are deltas of the session running totals over this run. A parked run prints
  `{"parked":{...},"text","actions","ticks","chronos_warnings"}`; a hard failure
  `{"ok":false,"outcome","text","error"}`. Defined in the CLI area; listed here only to say it
  carries no per-call record.

### 1.11 Consumers (defense-node web console)

**Per-call details** (read off one event; null = the event closes no call):

| Read | Type | Missing renders as |
|---|---|---|
| `usageMetadata.promptTokenCount` | finite number | required: without it the event is not a call at all |
| `usageMetadata.cachedContentTokenCount`, `candidatesTokenCount`, `totalTokenCount` | number | 0 |
| `usageMetadata.thoughtsTokenCount` | number | "not reported" (or "included in output" on a local call) |
| `customMetadata.call.model`, else `modelVersion` | non-empty string | "—" |
| `customMetadata.call.durationMs` | number | "—"; also no start time |
| `timestamp` | number (seconds) | start time "—"; start = timestamp × 1000 − durationMs |
| `customMetadata.call.ttftMs` | number | "—" |
| `customMetadata.call.costUsd` | number | "—" |
| `customMetadata.call.cost` | exactly `provider`/`estimate`/`unpriced` | treated as absent: no cost in the one-line summary, and the detail row's hint says "As the provider reported it". v1 MUST always send it. |
| `finishReason` | non-empty string | "—" (the stop reason shows only beside a finish) |
| `customMetadata.call.stopReason` | non-empty string | omitted |
| `customMetadata.call.prefillTokens`/`prefillMs`/`genTokens`/`genMs`/`modelMemoryBytes` | number; snake_case spellings also accepted | the call is "local" only when genTokens and genMs > 0 are present; local calls show speed instead of cost; a prefill rate is shown only from 256 prompt tokens up |
| `customMetadata.approvals` | map id → `approved`/`declined` | no marks |

Session spend = sum of `costUsd` over calls whose `cost` ≠ `unpriced`; "est." if any call is an
estimate.

**Stream merging** (MUST hold for the transcript to render once): a non-partial event replaces the
partial run before it only when author and `invocationId` match the run's; it keeps the run's
content when it has no body of its own. Hence one `invocationId` per run and author = app on every
engine-authored event.

**Traces tab**: reads `name`, `start_time`, `end_time` (ns), `span_id`, `parent_span_id`, and
attributes `gen_ai.operation.name` (kind), `gen_ai.agent.name`, `gen_ai.request.model`,
`gen_ai.tool.name` (labels), `gen_ai.usage.input_tokens`/`output_tokens` (parsed as numbers, else 0),
`gcp.vertex.agent.event_id`, `gcp.vertex.agent.invocation_id` (distinct count), and for errors
`error.type` or a `logs[].body` matching /error|exception/i. A 404 or 405 means "no trace API".

**Read by the console, never emitted by Rust's text surface:** `branch`, `nodeInfo`,
`actions.stateDelta`, `actions.artifactDelta` (the console derives this itself from
`save_artifact` results), `usageMetadata.trafficType`, span `logs` and `error.type`, and on
`run_sse` the transcription/`interrupted` fields (live only). **Emitted, not read:** span attributes
`gcp.vertex.agent.session_id`, `gen_ai.response.finish_reasons`, `gen_ai.tool.call.id`; parts'
`serverSide`, `isError`, `raw`; `functionResponse.response.preview`.

A second consumer, the console's batch view, reads `call` objects in the engine's snake_case
spelling plus `ttft_ms` from the batch area's records, not ADK events; there `cost` is guessed
(`estimate` when `cost_usd` > 0) because the provenance flags are not carried. [accretion]

## 2. Wire examples

All examples: app `support`, model `fake-1`. `#n` numbers distinct values so cross-references
stay checkable.

### 2.0 Masks used in the examples below

The examples use these illustrative placeholders. The recorded goldens (`conformance/scenarios/adk_*`:
`adk-run.sse`, `adk-trace.json`, `adk-session.json`, recorded from agent-launcher at `3ff2cfd4`)
use the conformance masks instead (`../conformance/README.md` "Masks"): `<UUID#n>` → `<UUID_n>`,
`<SPAN_ID#n>` → `<SPAN_ID_n>`, `<TRACE_ID#n>` → `<TRACE_ID_n>`, `<SESSION>` → its `<UUID_n>`,
`<DURATION_MS>`/`<TTFT_MS>` → `"<MS>"`, `<TS_SECS>`/`<TS_NS>` → `"<TS_SECS>"`/`"<TS_NS>"`; costs are
not masked. Where an example here and a golden disagree, the golden is the recorded truth.

| Placeholder | Field(s) | Check before masking |
|---|---|---|
| `<UUID#n>` | live event `id`; `gcp.vertex.agent.event_id` | 36-char v4; number by first appearance so span → event links survive |
| `inv-<UUID#n>` | `invocationId`, `gcp.vertex.agent.invocation_id` | same value on every event and span of a run |
| `<TS_SECS>` | event `timestamp`, `lastUpdateTime` | float, non-decreasing within a run |
| `<TS_NS>` | span `start_time`, `end_time` | integer; `end ≥ start` |
| `<SPAN_ID#n>` | `span_id`, `parent_span_id` | 16 hex |
| `<TRACE_ID#n>` | `trace_id` | 32 hex, one per run |
| `<SESSION>` | session ids, `gcp.vertex.agent.session_id` | v4 UUID |
| `<DURATION_MS>` | `customMetadata.call.durationMs`; `--events` `call.duration_ms` | integer ≥ `ttftMs` |
| `<TTFT_MS>` | `customMetadata.call.ttftMs`; `--events` `ttft_ms` | integer |
| `<COST_USD>` | `costUsd`, `cost_usd` | only when the lane's price table can drift between recordings |

### 2.1 One model call, text only (unpriced model)

Engine events in (`--events` lines, abridged to what the translator reads):

```
{"type":"session","id":"<SESSION>","model":"fake-1"}
{"type":"text","content":"Hel"}
{"type":"text","content":"lo"}
{"type":"usage","tokens_in":12,"tokens_out":2,"context_tokens":12,"cache_read":0,"cost_usd":0.0,"cost_is_estimate":true,"cost_unpriced":true,"ttft_ms":<TTFT_MS>,"call":{"model":"fake-1","input_tokens":12,"cache_read":0,"cache_write":0,"output_tokens":2,"cost_usd":0.0,"duration_ms":<DURATION_MS>,"stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

SSE out:

```
data: {"id":"<UUID#1>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"Hel"}]}}

data: {"id":"<UUID#2>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"lo"}]}}

data: {"id":"<UUID#3>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"text":"Hello"}]},"turnComplete":true,"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":2,"totalTokenCount":14},"modelVersion":"fake-1","finishReason":"STOP","customMetadata":{"call":{"model":"fake-1","durationMs":<DURATION_MS>,"costUsd":0.0,"cost":"unpriced","ttftMs":<TTFT_MS>,"stopReason":"end_turn"}}}

```

Spans (`GET /api/debug/trace/session/<SESSION>`; one line here, compact on the wire):

```json
[{"name":"invoke_agent support","start_time":<TS_NS>,"end_time":<TS_NS>,"span_id":"<SPAN_ID#1>","trace_id":"<TRACE_ID#1>","parent_span_id":"","attributes":{"gcp.vertex.agent.invocation_id":"inv-<UUID#0>","gcp.vertex.agent.session_id":"<SESSION>","gen_ai.operation.name":"invoke_agent","gen_ai.agent.name":"support"}},
 {"name":"generate_content fake-1","start_time":<TS_NS>,"end_time":<TS_NS>,"span_id":"<SPAN_ID#2>","trace_id":"<TRACE_ID#1>","parent_span_id":"<SPAN_ID#1>","attributes":{"gcp.vertex.agent.invocation_id":"inv-<UUID#0>","gcp.vertex.agent.session_id":"<SESSION>","gen_ai.operation.name":"generate_content","gen_ai.request.model":"fake-1","gen_ai.usage.input_tokens":"12","gen_ai.usage.output_tokens":"2","gen_ai.response.finish_reasons":"STOP","gcp.vertex.agent.event_id":"<UUID#3>"}}]
```

### 2.2 Two model calls around one tool call (cache, reasoning, estimated cost)

Engine events in:

```
{"type":"session","id":"<SESSION>","model":"fake-1"}
{"type":"thinking","content":"need the file"}
{"type":"text","content":"Reading it."}
{"type":"tool_start","id":"call_1","name":"read_file"}
{"type":"usage", ..., "ttft_ms":<TTFT_MS>,"call":{"model":"fake-1","input_tokens":20,"cache_read":80,"cache_write":0,"output_tokens":50,"reasoning_tokens":30,"cost_usd":0.0012,"duration_ms":<DURATION_MS>,"stop_reason":"tool_use"}}   (cost_is_estimate true, cost_unpriced false)
{"type":"tool_executing","id":"call_1","name":"read_file","input":{"path":"a.txt"}}
{"type":"tool_result","id":"call_1","name":"read_file","preview":"3 lines","data":{"lines":3}}
{"type":"text","content":"It has 3 lines."}
{"type":"usage", ..., "ttft_ms":<TTFT_MS>,"call":{"model":"fake-1","input_tokens":30,"cache_read":100,"cache_write":0,"output_tokens":8,"cost_usd":0.0004,"duration_ms":<DURATION_MS>,"stop_reason":"end_turn"}}   (cost_is_estimate true, cost_unpriced false)
{"type":"done","reason":"end_turn"}
```

SSE out:

```
data: {"id":"<UUID#1>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"need the file","thought":true}]}}

data: {"id":"<UUID#2>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"Reading it."}]}}

data: {"id":"<UUID#3>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"text":"need the file","thought":true},{"text":"Reading it."}]},"usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":20,"totalTokenCount":150,"cachedContentTokenCount":80,"thoughtsTokenCount":30},"modelVersion":"fake-1","finishReason":"STOP","customMetadata":{"call":{"model":"fake-1","durationMs":<DURATION_MS>,"costUsd":0.0012,"cost":"estimate","ttftMs":<TTFT_MS>,"stopReason":"tool_use"}}}

data: {"id":"<UUID#4>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"functionCall":{"id":"call_1","name":"read_file","args":{"path":"a.txt"}}}]}}

data: {"id":"<UUID#5>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"functionResponse":{"id":"call_1","name":"read_file","response":{"result":{"lines":3},"preview":"3 lines"}}}]}}

data: {"id":"<UUID#6>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"It has 3 lines."}]}}

data: {"id":"<UUID#7>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"text":"It has 3 lines."}]},"turnComplete":true,"usageMetadata":{"promptTokenCount":130,"candidatesTokenCount":8,"totalTokenCount":138,"cachedContentTokenCount":100},"modelVersion":"fake-1","finishReason":"STOP","customMetadata":{"call":{"model":"fake-1","durationMs":<DURATION_MS>,"costUsd":0.0004,"cost":"estimate","ttftMs":<TTFT_MS>,"stopReason":"end_turn"}}}

```

Without the text and thought before the tool call, `<UUID#3>` would not exist and the call's four
keys would sit on the `functionCall` event instead.

Spans: root, then in closing order:

```json
[{"name":"invoke_agent support", ... "span_id":"<SPAN_ID#1>","trace_id":"<TRACE_ID#1>","parent_span_id":"", ...},
 {"name":"generate_content fake-1","start_time":<TS_NS>,"end_time":<TS_NS>,"span_id":"<SPAN_ID#2>","trace_id":"<TRACE_ID#1>","parent_span_id":"<SPAN_ID#1>","attributes":{"gcp.vertex.agent.invocation_id":"inv-<UUID#0>","gcp.vertex.agent.session_id":"<SESSION>","gen_ai.operation.name":"generate_content","gen_ai.request.model":"fake-1","gen_ai.usage.input_tokens":"100","gen_ai.usage.output_tokens":"50","gen_ai.response.finish_reasons":"STOP","gcp.vertex.agent.event_id":"<UUID#3>"}},
 {"name":"execute_tool read_file","start_time":<TS_NS>,"end_time":<TS_NS>,"span_id":"<SPAN_ID#3>","trace_id":"<TRACE_ID#1>","parent_span_id":"<SPAN_ID#1>","attributes":{"gcp.vertex.agent.invocation_id":"inv-<UUID#0>","gcp.vertex.agent.session_id":"<SESSION>","gen_ai.operation.name":"execute_tool","gen_ai.tool.name":"read_file","gen_ai.tool.call.id":"call_1","gcp.vertex.agent.event_id":"<UUID#5>"}},
 {"name":"generate_content fake-1","start_time":<TS_NS>,"end_time":<TS_NS>,"span_id":"<SPAN_ID#4>","trace_id":"<TRACE_ID#1>","parent_span_id":"<SPAN_ID#1>","attributes":{"gcp.vertex.agent.invocation_id":"inv-<UUID#0>","gcp.vertex.agent.session_id":"<SESSION>","gen_ai.operation.name":"generate_content","gen_ai.request.model":"fake-1","gen_ai.usage.input_tokens":"130","gen_ai.usage.output_tokens":"8","gen_ai.response.finish_reasons":"STOP","gcp.vertex.agent.event_id":"<UUID#7>"}}]
```

The same session read back (1.7), assuming rows 1 (user), 2 (assistant), 3 (tool result), 4
(assistant), ledger rows carrying `row_seq` 2 and 4:

```
{"id":"row-1","invocationId":"","author":"user","timestamp":<TS_SECS>,"partial":false,"content":{"role":"user","parts":[{"text":"read a.txt"}]}}
{"id":"row-2","invocationId":"","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"text":"need the file","thought":true},{"text":"Reading it."},{"functionCall":{"id":"call_1","name":"read_file","args":{"path":"a.txt"}}}]},"usageMetadata":{...as <UUID#3>...},"modelVersion":"fake-1","finishReason":"STOP","customMetadata":{"call":{...}}}
{"id":"row-3","invocationId":"","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"user","parts":[{"functionResponse":{"id":"call_1","name":"","response":{"result":<stored tool result content>}},"isError":false}]}}
{"id":"row-4", ... second call's four keys ...}
```

### 2.3 Errors

Provider failure mid-text (engine: `session`, `text "Let me"`, `error`, `done error`):

```
data: {"id":"<UUID#1>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":true,"content":{"role":"model","parts":[{"text":"Let me"}]}}

data: {"id":"<UUID#2>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[]},"errorCode":"RUN_ERROR","errorMessage":"<ERROR_TEXT>"}

data: {"id":"<UUID#3>","invocationId":"inv-<UUID#0>","author":"support","timestamp":<TS_SECS>,"partial":false,"content":{"role":"model","parts":[{"text":"Let me"}]},"turnComplete":true}

```

`<ERROR_TEXT>` is the engine `error` event's `message`, verbatim (its wording is the errors
area's). Spans: the root alone (no call completed, so no `generate_content`, and no error marker
anywhere in the trace). A call that did complete before the error (a `usage` then `error`) attaches
to the `RUN_ERROR` event.

Refusal (engine: `usage` with stop `refusal`, `refusal{message,category:null}`, `done refusal`):
the refusal event carries the call:
`{"id",...,"partial":false,"content":{"role":"model","parts":[]},"errorCode":"REFUSAL","errorMessage":"<message>","usageMetadata":{...},"modelVersion":"fake-1","finishReason":"SAFETY","customMetadata":{"call":{...,"stopReason":"refusal"}}}`,
then the `turnComplete` event.

Send refused before the loop (e.g. busy session): `RUN_ERROR` event with the error text, then
`{"id",...,"partial":false,"content":{"role":"model","parts":[]},"turnComplete":true}`. No spans
are stored when no session id was known.

## 3. Invariants

- Compact JSON (no spaces). Key order exactly as listed: event base keys, then `turnComplete` or
  `errorCode`/`errorMessage`, then `usageMetadata`, `modelVersion`, `finishReason`, `customMetadata`.
  Overwriting an existing key (`invocationId`, `customMetadata`) keeps its position.
- Floats (`costUsd`, `timestamp`, stored `timestamp`, `lastUpdateTime`) print as the shortest text
  that round-trips an IEEE double, always with a fraction or exponent: `0.0`, `1.0`, `0.0012`,
  `0.00001`; values below 1e-5 switch to exponent form without `+` or padding (`1e-6`, `1.5e-6`);
  values ≥ 1e21 likewise (`1e21`). Integers (`u64` counts, ns times) print as integers.
- The `row-<seq>` id prints `seq` (a double) in plain decimal: shortest round-trip digits, never an
  exponent, no trailing `.0` (`1.0` → `row-1`, `2.5` → `row-2.5`).
- Within one run: one `invocationId`, one `trace_id`; every non-root span's parent is the root.
- Each completed model call appears on exactly one event; Σ `totalTokenCount` over a run = Σ
  (prompt + output) of its calls.
- `generate_content`: `end_time − start_time = durationMs × 1,000,000` unless clamped at 0.
- `gcp.vertex.agent.event_id` of a model span equals the `id` of the event carrying that call's
  `usageMetadata`; of a tool span, the `id` of its `functionResponse` event.
- Partials never carry `usageMetadata`, `turnComplete` or an error.
- Exactly one `turnComplete:true` per translator.

## 4. Numbers

| What | Value |
|---|---|
| spans kept per session | 2,000 (oldest dropped) |
| sessions kept in the span store | 256 (earliest-seen dropped) |
| span id | 16 lowercase hex chars (first half of a v4 UUID, so char 13 is always `4`) |
| trace id | 32 lowercase hex chars (v4 UUID, no hyphens) |
| event id | 36-char hyphenated v4 UUID; stored: `row-<seq>`; waiting card: `staged-<action id>` |
| invocation id | `inv-` + 36-char UUID (40 chars); live voice `live-` + UUID (Left out) |
| span times | ns since epoch, integer |
| event time | seconds since epoch, float; stored rows: write ms / 1000 |
| model span duration | `duration_ms × 1,000,000` ns |
| session list title | first 120 chars of the trimmed first user text |
| `effort` on `run_sse` | ≤ 16 chars, lowercase ASCII letters only |
| console: prefill rate shown from | 256 prompt tokens read |
| console: memory unit | GB = 1024³ bytes, one decimal |

## 5. Errors

| Situation | Wire |
|---|---|
| engine `error` | model event, empty parts, `errorCode:"RUN_ERROR"`, `errorMessage` |
| engine `refusal` | `errorCode`: the category, else `"REFUSAL"` |
| send refused before the loop | `RUN_ERROR` then empty `turnComplete` |
| confirmation answer fails to apply | `RUN_ERROR` with the error, then `turnComplete` |
| request invalid before streaming | HTTP 400/404/500, body `{"error":"<text>"}` (no SSE) |
| model call failed | no `generate_content` span; nothing in the trace marks the failure |
| span store poisoned/unreachable | Rust recovers the lock; v1: spans are best-effort, never fail a run |

## 6. Left out of v1

- `run_live` (voice WebSocket bridge: PCM in, `inlineData` audio, `inputTranscription`/
  `outputTranscription`, `interrupted`, `LIVE_OPEN_FAILED`/`LIVE_ERROR`): needs a live-audio
  provider session; no v1 consumer.
- Auto-mode card judging inside the ADK stream: belongs to the approvals area; v1 emits only the
  envelopes in 1.6 if it has a judge.
- `/console/me` (identity-proxy headers), `/console/apps`, `/list-apps`, Twilio routes: host concerns.
- Positional pairing of ledger rows without `row_seq`: only for rows older stores wrote; v1 always
  writes `row_seq`.
- `inlineData` attachment decoding on `run_sse`: attachments area.
- Emitting `error.type`/`logs` on spans: Rust does not; [open].

## 7. Sources (reviewer only)

- `rust_agent/crates/agent-sdk/src/adk/trace.rs`: `CallMeta` 31-57, `cost_label` 59-67, `live` 70-94,
  `stored` 99-128, `usage_metadata` 130-143, `finish_reason` 147-158, `custom` 160-188, `apply`
  191-204, `attach_stored` 217-241, `now_ns`/`span_id`/`trace_id` 250-263, `span` 267-289,
  `SPANS_PER_SESSION`/`SESSIONS` 291-292, `TraceStore` 300-333, tests 339-530.
- `rust_agent/crates/agent-sdk/src/adk.rs`: mapping table 11-23, `router` 70-90, `LIST_TITLE_CHARS`
  151, `session_json` 153-162, `list_sessions` 174-202, `create_session` 204-236, `decision`
  243-255, `mark_decisions` 262-286, `waiting_approvals` 294-326, `get_session` 328-379,
  `stamp_times` 384-395, `delete_session` 402-425, `delete_turn` 437-522, `session_trace` 525-527,
  `event` 532-541, `RunBody` 548-571, `run_sse` 674-854 (effort check 802-811), `Watch` 861-904,
  `judge_cards` 918-1056, `sse` 1058-1068, `Translator` 1073-1420 (`new` 1102-1121, `span_attrs`
  1124-1129, `attach_call` 1133-1164, `record_trace` 1168-1195, `emit_raw` 1197-1203, `flush`
  1210-1230, `error` 1232-1237, `finish` 1239-1245, `absorb` 1247-1419), `run_live`/`bridge`
  1439-1669, translator tests 1765-2041 (the `usage()` helper 2017-2040 gives the 42-token sum).
  Comment/code mismatch: the `ClientTool` arm's comment (1355-1356) says it answers the call; the
  code only emits the `functionCall`.
- `rust_agent/crates/agent-core/src/inspect.rs`: `block_to_part` 43-64, `inline_part` 67-80, `event`
  85-94, `rows_to_events` 101-117, `inspect` 129-226.
- `rust_agent/crates/agent-core/src/events.rs`: `CallUsage` 92-128, `Retry` 169-181 (its doc names
  phases `stream`/`reasoning_replay` only; the loop emits `establish`, `reasoning_replay`,
  `output_cap`, `strict_fast_path`, `stream`, `stream_replay`, `reasoning_loop`), `Usage` 329-362.
  The `CallUsage` doc says the prompt is `input_tokens + cache_read`; code adds `cache_write` too
  (`types.rs` `total_input` 383-385, `trace.rs` 78) — code wins.
- `rust_agent/crates/agent-core/src/agent_loop.rs`: `reasoning_tokens` 851-855, `build_detail`
  873-923, ttft 660-663, `started` 1710, Retry phases 1767/1826/1871/1958/1984/2046/2115/2200,
  replayed tool results before `stream_replay` 2100-2120, ledger row 2302-2352 (`row_seq` 2335),
  `Usage` emission 2373-2410, refusal 2452-2455, `fail` 4014-4019.
- `rust_agent/crates/agent-core/src/agent.rs`: `Session` then loop then `fail` on error 798-818.
- `rust_agent/crates/agent-core/src/backend.rs`: `Bill` and `is_estimate`/`is_unpriced` 248-294.
- `rust_agent/crates/agent-sdk/src/launcher.rs`: `AppState.traces` 93-99, `router` 157-199 (ADK
  merged under `/api`, behind the bearer).
- `rust_agent/crates/agent-core/Cargo.toml:56`: `serde_json` `preserve_order` (insertion-ordered keys
  workspace-wide).
- `rust_agent/crates/agent-cli/src/lib.rs`: flags 212-213, 525-526; `build_run_json` 2997-3035,
  `kept_running` 2913-2925, parked 2557-2574, `fail` 3104-3118, `Journal` 3120-3175, `collector`
  3177-3330 (usage deltas 3241-3256).
- `rust_agent/crates/agent-ffi/src/lib.rs`: `agent_inspect` 1641-1680.
- `rust_agent/crates/agent-launcher/src/main.rs`: usage 25-60.
- `defense-node/Cargo.toml:22` (agent-sdk path dep); `src/agents.rs` 20, 791-808; `src/main.rs`
  1412; `web/src/lib/adk.ts` 35-83 (types), 98 (`/agents/api`), 174-180 (`sessionSpans`), 367-379,
  1155-1229 (`mergeEvent`); `web/src/lib/calls.ts` 1-220; `web/src/lib/traces.ts` (whole file);
  `web/src/lib/render.ts` 142-205; `web/src/lib/batch.ts` 141-156, 227-252.
