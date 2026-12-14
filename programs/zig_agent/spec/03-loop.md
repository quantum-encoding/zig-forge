# 03 The loop: one turn from `session` to `done`

A **turn** starts when the host sends an operator message (or resolves the last open approval card)
and ends at the next `done` event. Inside a turn the runtime runs **iterations**: one model call, then
whatever that reply asks for (a tool round, a nudge, a retry). This file fixes the order of those steps
and the events each one emits. Event shapes are in `crates/agent-core/src/events.rs` (wire names used
below). Streaming, dialects and the canonical stream events are 04/05/06. Permissions and cards are
07. Compaction is 08. Usage and cost numbers are 09. The store is 10. Builtins are 11. The host
interface is 12.

## 1. Behaviour

### 1.1 Turn entry (before the loop)

When the host sends a message, the runtime does these steps in this order. Each one MUST happen in
v1 unless marked otherwise.

1. Refuse an empty message (text trimmed empty and no attachments) with the host-level error
   `Message required`. No events are emitted.
2. Get or create the session. Take the session lock (10). If the lock is held, the error is
   `session is busy: another turn is running`. No events.
3. Hooks: SessionStart, then UserPromptSubmit (07). A blocked prompt is a host-level error with no
   events. Left out unless 07 keeps hooks.
4. **Dangling cards.** Every action still pending from a previous paused turn is resolved
   `rejected` with the payload `{"rejected":true,"reason":"User continued the conversation without
   confirming this action."}`. Then a tool-results message is appended for the latest assistant
   message's tool calls (see 1.5, "Results into history").
5. **Unpaired repair.** If the latest assistant message still has tool calls with no result anywhere
   later, results are inserted immediately after it (not at the tail). Each result comes from the
   action ledger, or is synthesized (1.5).
6. Append the user message (attachments first, then text). Page context, if any, follows as a
   system-channel message `<page-context>…</page-context>`.
7. Emit `session {id, model}`. This is the first event of every loop run.
8. Emit `estimate` only when the session's model is priced and the estimate exceeds $0.10 (09).
9. Run the loop.
10. If the loop fails with an infrastructure error, emit `error {message: <error text>}` then
    `done {reason: "error"}` (section 5).

A **resume** (the last open card resolved, 07) skips steps 1 to 6. It appends the tool-results
message for the paused assistant message, emits `session`, and runs the loop in resume mode (1.9).

### 1.2 Loop start

- With a result contract only: emit `contract {schema, max_repairs}`. This comes after `session` and
  after any `estimate`. (The source comment says "first event after Session". It comes after
  `estimate` when one is sent. Code wins.)
- Resume mode only: rebuild the turn counters from history (1.9).

### 1.3 One iteration, in order

The iteration counter `iter` runs from its start value (0, or the resume value) up to
`max_iterations - 1`. **Every** path that "goes round again" spends one iteration, including retries
that never reached the model and nudges. [accretion] One counter covers model calls, retries and
nudges, and the CLI flag text calls it "tool-chain rounds".

1. **Steer drain.** Take every queued operator message. For each, append a plain `user` message with
   the exact text, then emit `steered {content}` (1.6).
2. **Token budget.** If the session has a token budget > 0 and the session's cumulative output
   tokens are at or past it: `error` + `done budget` (section 5). Zero means no budget.
3. **Cost ceiling.** If a ceiling > 0 is set and the session's cumulative cost is at or past it:
   `error` + `done budget`.
4. **Lock refresh** (10). If the refresh is lost: `error` + `done error`.
5. Self-hosted window probe, first iteration only (08). Left out of v1 (see 6).
6. **Load history** from the store, then client compaction or emergency trimming (08). These may
   emit `compaction` and `tool_results_cleared`. Compaction resets the loop-guard counts (1.7).
7. Snapshot what the guards read from history before this reply: nudges already spent (1.8).
8. If an interject cut is raised (Left out of v1, 1.6): go round again without calling the model.
9. **Build the request.** On the last allowed iteration (`iter == max_iterations - 1`), the request
   carries `tool_choice: none` (the OpenAI wire sends `"tool_choice":"none"`). Under a result
   contract it instead keeps only the `submit_result` tool. The output cap is in section 4.
10. **Establish** the stream, with status retries (1.10). `generating` beats run while waiting for
    headers (1.11).
11. **Consume** the stream. Forward live events in arrival order:
    - `text {content}`, one per text delta, verbatim;
    - `thinking {content}`, one per reasoning delta;
    - `citation` (Anthropic only);
    - `tool_start {id, name}` when a tool-call block opens;
    - `server_tool` (Anthropic only);
    - `tool_input_progress` (1.11);
    - `generating` during silences (1.11).

    Stream restarts and replays happen here (1.10).
12. **Persist** the assistant message: all blocks verbatim (thinking, text, tool calls). Two cases
    persist nothing: a reply with no content at all, and a reply cut off at the output limit while
    holding only reasoning.
13. **Account** usage (09). Emit `usage` once per completed model call. It comes before any
    stop-reason handling and before any tool runs.
14. Interject-cut reply: go round again (Left out of v1).
15. Self-hosted window and truncation checks (08). Left out of v1.
16. **Stop reason**, checked in this order:
    - `refusal`: emit `refusal {message, category}` then `done refusal`. There is no `error` event.
      `message` is the provider's explanation, else `The model declined this request for safety
      reasons.` `category` is `null` when absent and is always serialized.
    - `model_context_window_exceeded`: `error` + `done context_exceeded`.
    - `pause_turn`: go round again, at most 5 times; the 6th → `error` + `done pause_limit`. Left out
      of v1 (Anthropic server tools only).
    - `max_tokens`: see 1.12.
17. **No tool calls** (the stop reason is not `tool_use`, or the reply holds no tool calls). The
    end-of-turn checks run in this order, and the first that fires goes round again:
    1. the result-contract bounce (Left out of v1);
    2. the ending guard (1.8), only when the reply holds no tool calls;
    3. the todo guard (1.8);
    4. the Stop hook (07).

    If none fires: `done end_turn`.
18. **Loop guard** counting (1.7).
19. **Tool round** (1.5). It ends in one of three ways:
    - `done awaiting_confirmation`: a card was staged or a client tool was handed out;
    - `done awaiting_job`: Left out;
    - the tool-results message is appended.
20. Contract settlement (Left out of v1).
21. **Loop-guard stop.** If every call in this message was a loop-guard rejection: `error` +
    `done loop_detected`.
22. **Loop-guard warning.** Append it as a system-channel message (1.7) if one is due.
23. Next iteration.

When the iterations are used up: `done max_iterations` with no `error` event. Under a contract it is
`error` + `done schema_invalid` instead.

### 1.4 The terminal event

Every loop run ends with exactly one `done`. A host-level refusal (steps 1 to 3 of 1.1, or a confirm
that leaves other cards open) emits no `done`. When other cards are still open, a confirm emits only
`action_resolved` (07). The Rust can emit `chronos_tick` / `chronos_warning` **after** `done` in a
chronos-enabled repository. v1 leaves Chronos out, so in v1 `done` is last.

### 1.5 Tool rounds

The assistant message's tool calls are handled in **two passes**. The order is observable and v1
MUST keep it.

**Pass 1: classification, in message order.** Each call gets exactly one outcome:

| Outcome | Events | Ledger status |
|---|---|---|
| loop-guard reject (1.7) | `tool_result` now | rejected |
| `submit_result` under a contract | `tool_result` now (+ `result_rejected`) | auto / rejected. Left out |
| PreToolUse hook block (07) | `tool_result` now | rejected |
| schema refusal (input fails the tool's schema, 06/11) | `tool_result` now | rejected |
| operator deny rule, no card (07) | `tool_result` now | rejected |
| staged behind a card (07) | `action_staged {id, tool, input, description}` | pending |
| client-executed tool (07) | `client_tool {id, tool, input}` | pending |
| auto (or fast-pathed confirm) | queued for pass 2 | — |

So a refused call later in the message emits its `tool_result` **before** an earlier auto call
starts executing.

**Pass 2: auto calls**, in message order. A run of consecutive **parallel-safe** calls (read-only
tools: `read_file`, `glob`, `grep`, `list_dir`, web fetch and search; the list is per tool in 11)
executes concurrently in the Rust. Any other call is a barrier: everything before it finishes, then
it runs alone. Per call, in this order:

1. `tool_executing {id, name, input}`. `input` is the input the tool will run with: hook-replaced
   and schema-coerced, which is not always byte-identical to the model's.
2. zero or more `tool_progress {id, …}`. The tool's progress object is flattened into the event. A
   non-object payload is wrapped as `{"value": …}`.
3. `tool_result {id, name, preview, data}`. `preview` is the first 400 chars of the model-facing text.
   `data` is the client payload.

An unknown tool name is still an auto call. Its `tool_result` carries the unknown-tool error (11).

**Ordering guarantees.**
- MUST: for one call, `tool_start` < `tool_input_progress`* < `usage` < (`tool_executing` <
  `tool_progress`* < `tool_result`).
- MUST: pass-1 events for all calls come before any pass-2 event of the same message.
- The Rust makes no promise about how two calls of one concurrent batch interleave. With
  `--db none` and the read builtins it emits strictly sequential pairs, as the `tool_calls_parallel`
  golden shows. With the SQLite store, interleaving such as
  `executing A, executing B, result B, result A` is possible.
- **v1 runs pass 2 sequentially in message order.** This is one of the orders the Rust can produce,
  and it is exactly the `--db none` golden. Goldens recorded against a yielding store must compare a
  concurrent batch per call, not as one sequence.

**What genuinely needs concurrency.** Only wall-clock time on slow parallel-safe calls (fetches,
delegations), and background jobs (Left out). Everything else a single-threaded runtime does
sequentially with identical events:
- Progress needs no channel: the tool calls the event sink directly while it runs.
- The `generating` heartbeat and steer/cancel polling need a read with a deadline (1.11, 1.13), not a
  second thread.

**Results into history.** After pass 2, if nothing is pending, one `user` message of tool results is
appended:
- It holds one result per tool call, **in the order of the calls in the assistant message**, never in
  completion order.
- Each result is read back from the action ledger by call id.
- A rejected or abandoned row is sent with `is_error: true`.
- A row that **executed** is sent without `is_error`, even when its text is an `{"error": …}`
  payload. (An auto call's error output is not flagged as an error to the model.)
- A missing row is sent with `is_error: true` and the text
  `{"error":"No result recorded for this tool call: the host stopped before it finished. Do not assume it ran; call it again if it is still needed."}`.

**Pausing.** If any call was staged or handed to the client, the turn ends `done
awaiting_confirmation` straight after pass 2. Auto calls in the same message have already run and
their results are in the ledger. The results message is assembled only when the last card resolves
(07). A card outranks a parked job.

### 1.6 Steering

- The host can queue operator text at any time, even while no turn runs. Blank or whitespace-only
  text is ignored.
- The queue belongs to the agent (handle), not the turn.
- **Where it lands:** only at the top of an iteration (1.3 step 1). That is after the previous tool
  round's results message, or after the user prompt on iteration 0, or after the confirm-resume
  results message. It never lands mid-stream.
- Each queued text becomes its own plain `user` message (no wrapper) and its own
  `steered {content}` event, in typed order.
- **What the model sees on the next request:** `…, assistant(tool calls), user(tool results),
  [system-channel nudges], user(steer text)`.
- A steer is an **operator message**. It starts a new operator turn for every guard that counts
  "since the operator's last message": ending, todo, contract budgets and the resume iteration count.
- **Text queued before `send`** folds at iteration 0, right after the prompt. Events: `session`,
  `steered`, then the stream. This is the one deterministic way to golden a steer.
- **A turn that ends with text still queued** leaves it for the next turn. The host can take it back
  (FFI `agent_take_pending_steer`, returns the texts in typed order and empties the queue). An
  embedder that cancels calls this right after.
- v1 MUST: queue, drain point, `steered`, take-back. The queue must accept pushes from another host
  thread while the loop runs (the FFI host calls `agent_steer` from a second thread while
  `agent_send` blocks). A lock-free or locked queue is fine; the loop itself stays on one thread.

**Interject** (Left out of v1). The interject variant also raises a cut. The in-flight establish or
stream is dropped. The text that had arrived is salvaged into history:
- non-empty text blocks only, partial last block included;
- thinking and tool-call blocks are dropped.

Each tool call that had surfaced gets `tool_result {preview: "not executed: interrupted by the
operator", data: {"interrupted":true}}`. Then `usage`, then the next iteration folds the text
(`steered`). A tool already executing is never cut. Only the TUI calls it; the FFI exposes plain
steer only.

### 1.7 Loop guard (v1 MUST)

The behavioural safeguard that replaces an iteration cap.

- **Fingerprint:** `(tool name, the input as the model sent it re-serialized compactly)`. Object key
  order is preserved: `{"a":1,"b":2}` and `{"b":2,"a":1}` are different fingerprints.
- **Two maps:** `seen` (fingerprint → count this turn) and `since_progress` (fingerprint → count since
  the last progress).
- **Per assistant message with tool calls:**
  1. *Progress* = any call whose fingerprint is not in `seen`. If there is progress, clear
     `since_progress`.
  2. For each call in order, increment both maps. Identical calls inside one message count
     separately.
  3. If `since_progress ≥ 5`, the call is **rejected**. Else if it is exactly 3, its name joins the
     warn list.
- A polling call to `task_output` on a still-running task is neither counted nor progress (Left out
  with background tasks).
- **Rejected call:**
  - ledger row rejected;
  - `tool_result` with `data: {"loop_guard":true,"repeats":N}` and `preview` (first 400 chars of)
    `Loop guard: this exact NAME call (byte-identical input) has been issued N times this turn. The result has not changed, so it was not executed. Change the input, use a different tool, or explain what is blocking you.`
- **After results are appended:**
  - If **every** call in the message was rejected: `error` + `done loop_detected` (5).
  - Otherwise, if the warn list is non-empty: append the system-channel message
    `<loop-guard>You have called NAMES with byte-identical input 3 times this turn — the result does not change on repetition. If the earlier output is gone from context it may have been compacted; otherwise change the input, use a different tool, or explain what is blocking you.</loop-guard>`.
    `NAMES` is the warn list sorted, deduplicated and joined with `, `.
- Both maps are cleared whenever compaction (08) actually removes context.
- The same identical call every iteration gives:
  - calls 1 to 4 executed;
  - the warning after call 3;
  - call 5 rejected, then `loop_detected`;
  - 5 model requests in all.

### 1.8 Guards at the end of a turn

**Ending guard.** v1 SHOULD build the classifier; the reasoning-loop watcher is Left out.
It applies when a reply has no tool calls and its stop reason is not `refusal`. It classifies the
reply as not a final answer when:
- **Unparsed call:** the text contains `<tool_call>`, `<function=`, `<invoke ` (with the space),
  `<invoke>` or `<parameter=`.
- **Empty:** the text trims to empty and there is no other non-text block. If the reasoning contains
  that markup, it is an unparsed call in reasoning instead.
- **Announced:** the trimmed text ends with `:`. The quote is the last line, at most 80 chars.
- **Cut off reasoning:** a `max_tokens` reply holding only reasoning (1.12).

Such a reply is sent back to the model:
- with a system-channel message `<reply-incomplete>BODY (Retry K of M.)</reply-incomplete>`;
- the budget is `M = 2` per operator turn, counted from those tags in history since the operator's
  last message;
- no event is emitted; the only trace is one more `usage` and model call.

The bodies are fixed strings. They are listed in Sources; a builder copies them from section 2.6.

**Goldens trap:** a scripted final reply ending in `:` or empty causes an extra request.

The Rust also stops a reply mid-stream when one prose sentence repeats 12 times in its reasoning
(`retry {phase:"reasoning_loop"}`). This is Left out [accretion].

**Todo guard** (Left out of v1) [accretion]. It applies to a prose ending while the newest
`todo_write` list has open items, when the reply asks the user nothing (English regexes). The reply
is bounced with `<todo-guard>…</todo-guard>` and a `todo_nudge` event, at most 3 times per operator
turn. It needs `todo_write`; the conformance runs deny that tool.

**Verify-on-stop** (Left out of the runtime) [open]. It is not in the loop. The **CLI host**:
- tracks `write_file`/`edit_file` paths and `run_command` exit codes from confirmed or inline-run
  actions;
- when the turn ends with a code file edited and nothing green since, sends **one new operator
  message** (`[verify-on-stop] You edited …`). That is a second `session … done` sequence in the same
  events file, with a fresh iteration budget.

`--no-verify` turns it off. Doc paths (`.md .markdown .txt .rst .adoc .org`, `README*` …) are exempt.
Goldens that write code must pass `--no-verify`.

**Result contract** (Left out of v1) [open]. It applies with `--output-schema`:
- the run offers `submit_result`;
- a prose ending is bounced (`<result-contract>…`, `result_rejected`);
- an invalid call costs a correction (default 7);
- the turn can only end `result_submitted` (after `result {value}`) or `schema_invalid`.

Whether flow nodes need it in Zig v1 is for the operator.

### 1.9 Resume mode

A resumed turn rebuilds its counters from history since the operator's last message:
- `iter` starts at the number of assistant messages persisted since then;
- the loop-guard maps are rebuilt from the active epoch;
- clip continuations and contract repairs are recounted.

So `max_iterations` binds across card pauses, but only counts **persisted** replies. Retries and
dropped replies are not recounted. [accretion]

Known Rust bug: the rebuild looks for the tag `incomplete-reply`, but the ending guard writes
`reply-incomplete`. Dropped reasoning-only replies are therefore never recounted. v1 counts persisted
assistant messages plus `reply-incomplete` nudges that follow a non-assistant row.

### 1.10 Retries visible in the loop

The HTTP client silently retries a **transport** failure (no headers at all) up to 7 attempts; that is
04. The loop handles everything that came back with a status, and every stream death. All of these
spend an iteration.

| phase | trigger | max | wait before reissue | v1 |
|---|---|---|---|---|
| `establish` | status 429 or 500 to 599 before the stream starts | 7 attempts = 6 retries (`attempt` 1..6) | the provider's `Retry-After` seconds (capped at 60) if sent, else backoff(attempt-1) | MUST |
| `stream` | 200 arrived, then the stream closed or errored or hit the first-event timeout before **any** event | 3 restarts | backoff(restart-1) | MUST |
| `stream_replay` | the stream died **after** ≥1 event (error frame, reset, idle timeout, close before message stop) | 3 replays | backoff(replay-1) | SHOULD |
| `reasoning_replay` | the OpenAI Responses provider refused replayed reasoning items | 1 per turn | none | Left out |
| `output_cap` | a 400 naming the output-token cap, or input+cap over the window | 2 per turn | none | Left out [open] |
| `strict_fast_path` | a 400 mentioning `strict` under a contract | 1 | none | Left out |
| `reasoning_loop` | reasoning repeated a sentence 12 times | ending budget | none | Left out |

(The `events.rs` doc names only `stream` and `reasoning_replay`. The code emits all seven; code wins.)

**Retry reasons.**
- `establish`: `HTTP <status>: <first line of the body, at most 160 chars>`.
- `stream`: `connection closed before the first event`, or the error text
  (`stream: no data from the provider for 900s`, `http: …`, `stream: <provider error frame>`).
- `stream_replay`: `the stream dropped after N events (REASON); the partial reply is discarded and the request sent again`.
  `N` counts **canonical** stream events (04), an implementation detail. Goldens SHOULD mask `N`.
  [accretion]

**What a replay does to events already sent.**
- Before a `stream_replay` retry, each tool call that had surfaced gets `tool_result
  {preview: "not executed: the stream dropped and the request was sent again", data: {"replayed":true}}`.
- `text` and `thinking` events already sent are **not** retracted: the replayed reply streams again in
  full, so a consumer sees the partial text twice. v1 SHOULD match. [accretion]

**When retries run out**, the failure is the turn's error (section 5): `api error 429: …`,
`stream: stream ended before message_stop`, and so on.

**Backoff(k)** for k = 0, 1, 2 …:
- `cap = min(500 × 2^k, 8000)` ms;
- the wait is `cap/2 + jitter`, with jitter uniform in `[0, cap/2)`. So 250–500, 500–1000, 1000–2000,
  2000–4000, then 4000–8000 ms.
- A full run of 6 establish retries waits about 11.75–23.5 s.
- The jitter needs a host random or clock source (12).
- The client comment says `Retry-After` cannot cross to the loop. It does; code wins.

### 1.11 Live progress events

**`generating {quiet_ms, after, est_tokens}`** (v1 SHOULD).
- Emitted once per `QUIET_BEAT = 2000 ms` of silence on an open model call. That covers both the
  wait for response headers and the gaps between stream events. It is never emitted during a backoff
  sleep or a tool round.
- Each establish or restart attempt restarts the quiet clock.
- Only content events reset it: a block start, or a text/thinking/input/other delta. A block stop,
  message start, message delta or ping does not.
- `quiet_ms` is the time since the last content, or since the request was sent.
- `after` is `start` before any content, else the kind of the latest content: `thinking`, `text` or
  `tool` (a tool block or argument delta).
- `est_tokens`:
  - `streamed = chars streamed so far / 4` (text, thinking and tool-argument characters; integer
    division);
  - if nothing has streamed yet → `0`;
  - else if the span between the first and last content is under 1 s, or `streamed < 8` → `streamed`;
  - else `streamed + floor(streamed / span_seconds × quiet_seconds)`.
- The next beat is due 2000 ms after the latest content or the latest beat.
- v1 needs a read with a deadline from the host (12) to do this on one thread. On Zigix a signal will
  not interrupt a blocked read, so the runtime MUST never block on a read without a deadline.

**`tool_input_progress {id, name, chars, est_tokens, path?}`** (v1 MUST; every tool golden has it).
- Per tool call: `chars` counts the argument characters so far (Unicode scalars). `est_tokens` is
  `chars / 4`.
- Sent on the first argument delta. Then at most once per 250 ms while deltas arrive. Then once more
  at the call's block stop if `chars` grew since the last one sent.
- On the OpenAI wire every block stop arrives at stream end, so a call whose arguments came in two
  fragments shows a partial count, then the final count after all calls have started (see the
  `tool_calls_parallel` golden).
- `path` appears once the partial input holds a complete string value for a `"path"` or
  `"file_path"` key (looked for only after `{` or `,`, within the first 4096 bytes). It is omitted
  until then.

### 1.12 Output limit (`max_tokens`)

The provider's `finish_reason: "length"` (or `max_output_tokens`) maps to `max_tokens`, and
`content_filter` maps to `refusal` (05). There is **no auto-continue for prose.**

- **Text reply cut off** (no tool calls): `done max_tokens`. No `error` event.
- **Reasoning only, cut off** (reasoning, no text, no calls):
  - nothing is persisted;
  - if ending nudges remain, a `<reply-incomplete>` cut-off nudge is appended and the loop goes round
    again;
  - otherwise `done max_tokens`.
- **Cut off inside a tool chain** (complete calls, or a partial call whose arguments do not parse):
  1. The partial call is dropped from the message and gets `tool_result {preview: "not executed:
     clipped by the output-token limit", data: {"clipped":true}}`. It is never in history.
  2. While fewer than 3 clip continuations have been used this operator turn: each **complete** call
     is recorded rejected and gets `tool_result {preview: "Not executed: the response hit the
     output-token limit before the tool chain could run.", data: {"clipped":true}}`. Then the results
     message is appended and the system-channel message
     `<output-limit>Your previous message was clipped by the output-token limit before its tool calls could run. Nothing was executed. Re-issue the work in smaller pieces — split large file writes into several smaller writes or edits, and don't restate long content you already have.</output-limit>`
     follows. The loop goes round again.
  3. When the clip budget is spent: `done max_tokens`. The complete calls stay unpaired in history
     and are repaired at the next send (1.1 step 5).
- v1 MUST: prose → `done max_tokens`. v1 SHOULD: the clip continuation.

### 1.13 Cancel

**The Rust has no cancel inside the loop.** A host aborts the turn's task. Observable behaviour:

- **FFI** (`agent_cancel`, AI Conductor):
  - the blocked call receives `error {"message":"Cancelled."}` then `done {"reason":"error"}`, and
    returns code 4;
  - the abort lands at the next await point, effectively at once (mid-read, mid-backoff, or inside a
    tool's await; a running child process is killed with its future).
  - Streamed `tool_start` cards are **not** closed with a `tool_result`.
- **TUI:** aborts and draws its own cancel line; no engine event.
- **Headless CLI:** no handler at all (see the harness notes).

**State left behind**:
- **Mid-stream:** nothing of the partial reply is persisted. Text already emitted stays emitted.
  There is no usage row for the call. The prompt and any folded steers stay in history.
- **Mid tool round:**
  - the assistant message (with its calls) is persisted;
  - calls that finished have ledger rows with results;
  - staged calls are pending;
  - the call in flight has no row;
  - no results message exists.
  The next send repairs it: pending cards are auto-rejected (1.1 step 4); finished calls pair with
  their real results; the in-flight call gets the "No result recorded…" error (1.5).
  (The host's "abandon pending" operation is the alternative: payload
  `{"error":"<ABANDONED_REASON>","abandoned":true,"not_run":true}`, 07.)
- The session lock is released on abort. A killed process leaves it for its TTL (300 s, 10).
- The steer queue is kept (1.6).

**v1 MUST.**
- `cancel` is a host request. The host may call it from another thread; on Zigix it is a flag the
  host sets.
- The loop polls it at every read deadline (at most one `QUIET_BEAT`), between stream events, at the
  top of each iteration, and between tool calls.
- On seeing it, emit `error {"message":"Cancelled."}` + `done {"reason":"error"}` and stop. Persist
  nothing more, and leave the store as above.
- A tool that runs a child process MUST poll the flag and kill the child (11/12).

### 1.14 The headless CLI around the loop

`rust-agent` runs one send.
- Each staged card is answered by the CLI's tier policy (07). This happens **after** `done
  awaiting_confirmation`, by confirming in issue order (FIFO).
- Each confirm emits `action_resolved` and, after the last one, a resumed loop run (`session …
  done`). A confirmed call is executed inside the confirm, so it gets **no** `tool_executing` /
  `tool_result`, only `action_resolved {result: <client payload>}`.
- The `--events` file gets every event of every run in the process, one compact JSON object per line,
  flushed per event.
- The process exit code is decided after the last run (section 5).

## 2. Wire examples

Masks as in the recorded goldens: `<UUID_1>` session id, `<MS>` timings. `<DESCRIPTION>` and
`<FOR_CLIENT>` are per tool (07/11). Lines are compact JSON in field order. In `usage`, the
`call` field is per 09.

### 2.1 Plain text reply (CLI, `--tools none`)

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"text","content":"Hello"}
{"type":"text","content":" there."}
{"type":"usage","tokens_in":120,"tokens_out":3,"context_tokens":120,"cache_read":0,"cost_usd":0.0,"cost_is_estimate":true,"cost_unpriced":true,"ttft_ms":"<MS>","call":{"model":"conf-model","input_tokens":120,"cache_read":0,"cache_write":0,"output_tokens":3,"cost_usd":0.0,"duration_ms":"<MS>","stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

### 2.2 One tool round (`--tools ro`; arguments in two fragments)

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"tool_start","id":"call_1","name":"read_file"}
{"type":"tool_input_progress","id":"call_1","name":"read_file","chars":10,"est_tokens":2}
{"type":"tool_input_progress","id":"call_1","name":"read_file","chars":20,"est_tokens":5,"path":"notes.txt"}
{"type":"usage", … "stop_reason":"tool_use"}}
{"type":"tool_executing","id":"call_1","name":"read_file","input":{"path":"notes.txt"}}
{"type":"tool_result","id":"call_1","name":"read_file","preview":"alpha\nbeta\ngamma","data":{"path":"notes.txt","lines":3,"offset":1,"shown":3}}
{"type":"text","content":"It lists alpha, beta and gamma."}
{"type":"usage", … "stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

The second request's history ends with the assistant message (one tool call), then one tool-results
message holding `call_1`'s result.

### 2.3 Parallel calls in one assistant message

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"tool_start","id":"call_a","name":"read_file"}
{"type":"tool_input_progress","id":"call_a","name":"read_file","chars":8,"est_tokens":2}
{"type":"tool_start","id":"call_b","name":"read_file"}
{"type":"tool_input_progress","id":"call_b","name":"read_file","chars":8,"est_tokens":2}
{"type":"tool_input_progress","id":"call_a","name":"read_file","chars":16,"est_tokens":4,"path":"a.txt"}
{"type":"tool_input_progress","id":"call_b","name":"read_file","chars":16,"est_tokens":4,"path":"b.txt"}
{"type":"usage", … "stop_reason":"tool_use"}}
{"type":"tool_executing","id":"call_a","name":"read_file","input":{"path":"a.txt"}}
{"type":"tool_result","id":"call_a","name":"read_file","preview":"first file","data":{"path":"a.txt","lines":1,"offset":1,"shown":1}}
{"type":"tool_executing","id":"call_b","name":"read_file","input":{"path":"b.txt"}}
{"type":"tool_result","id":"call_b","name":"read_file","preview":"second file","data":{"path":"b.txt","lines":1,"offset":1,"shown":1}}
{"type":"text","content":"a.txt says first file; b.txt says second file."}
{"type":"usage", … "stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

The results message holds `call_a` then `call_b`, whatever order they finished in.

Mixed message `[read_file A (auto), write_file B (bad schema)]`: the order is `tool_result B`
(schema refusal), then `tool_executing A`, then `tool_result A`.

### 2.4 Confirm-staged call (CLI `--tools rw --no-verify`, `write_file` to `notes.md`, one fragment)

```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"tool_start","id":"call_1","name":"write_file"}
{"type":"tool_input_progress","id":"call_1","name":"write_file","chars":34,"est_tokens":8,"path":"notes.md"}
{"type":"usage", … "stop_reason":"tool_use"}}
{"type":"action_staged","id":"call_1","tool":"write_file","input":{"path":"notes.md","content":"hi"},"description":"<DESCRIPTION>"}
{"type":"done","reason":"awaiting_confirmation"}
{"type":"action_resolved","id":"call_1","decision":"confirm","result":<FOR_CLIENT>}
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"text","content":"Saved."}
{"type":"usage", … "stop_reason":"end_turn"}}
{"type":"done","reason":"end_turn"}
```

A rejected card instead resolves as
`{"type":"action_resolved","id":"call_1","decision":"reject","result":{"rejected":true,"reason":"<REASON>"}}`.
The model then gets that payload as an `is_error` result. Under `--tools yolo`, the same call runs
inline: `tool_executing` + `tool_result`, no card, no second `session`.

### 2.5 Steer, retry, beat, cancel, limits

Steer queued before the send (FFI `agent_steer`, then `agent_send`):
```
{"type":"session","id":"<UUID_1>","model":"conf-model"}
{"type":"steered","content":"check the tests first"}
{"type":"text","content":"…"}
```

Establish retry (429 with `Retry-After: 0`):
```
{"type":"retry","phase":"establish","attempt":1,"reason":"HTTP 429: {\"error\":{\"message\":\"Rate limit reached\",\"type\":\"rate_limit\"}}"}
```

Empty 200 body:
```
{"type":"retry","phase":"stream","attempt":1,"reason":"connection closed before the first event"}
```

Silence of 2 s before the first byte:
```
{"type":"generating","quiet_ms":"<MS>","after":"start","est_tokens":0}
```

FFI cancel mid-stream:
```
{"type":"text","content":"Partial"}
{"type":"error","message":"Cancelled."}
{"type":"done","reason":"error"}
```

Loop guard, fifth identical call:
```
{"type":"tool_result","id":"call_5","name":"read_file","preview":"Loop guard: this exact read_file call (byte-identical input) has been issued 5 times this turn. The result has not changed, so it was not executed. Change the input, use a different tool, or explain what is blocking you.","data":{"loop_guard":true,"repeats":5}}
{"type":"error","message":"The agent kept repeating identical tool calls and made no progress; stopping."}
{"type":"done","reason":"loop_detected"}
```

Refusal (`finish_reason: content_filter`):
```
{"type":"refusal","message":"The model declined this request for safety reasons.","category":null}
{"type":"done","reason":"refusal"}
```

### 2.6 Ending-guard nudge bodies (system channel; `K`, `M` = 1-based attempt, budget 2)

Each is wrapped `<reply-incomplete>BODY (Retry K of M.)</reply-incomplete>`:
- Empty, reasoned: `Your last reply ended after its reasoning, with no answer and no tool call, so nothing ran. If the task is not finished, continue now with a tool call. If it is, give your final answer as text.`
- Empty: `Your last reply was empty: no answer and no tool call, so nothing ran. If the task is not finished, continue now with a tool call. If it is, give your final answer as text.`
- Unparsed call: `Your last reply wrote a tool call as text (such as <tool_call> or <function=...>) that could not be read, so nothing ran. Make the call through the tools interface, with complete arguments. If you were only showing an example, give your final answer again without it.`
- Unparsed, in reasoning: `Your reasoning drafted a tool call, but your reply made none, so nothing ran. Make the call now through the tools interface, or give your final answer.`
- Announced: `Your last reply announced a next step ("LINE") but made no tool call, so nothing ran. Do that step now with a tool call, or give your final answer.`
- Cut-off reasoning: `Your last reply spent the whole output limit reasoning, with no answer and no tool call, so nothing ran, and that reasoning was set aside. Take the next concrete step now with a tool call, and keep your reasoning short.`

### 2.7 Headless CLI `--json` on a parked card (exit 3)

```
{"parked":{"action_id":"call_1","session_id":"<UUID_1>","tool":"run_command","description":"<DESCRIPTION>","reason":"<REASON>","destructive":true},"text":"…","actions":[…],"ticks":[],"chronos_warnings":[]}
```

## 3. Invariants

1. Every loop run emits `session` first and exactly one `done` last (Chronos aside, Left out).
2. `usage` is emitted once per completed model call, after its last stream event and before any
   tool event of that reply.
3. Every `tool_start` is answered in the same run by exactly one of: `tool_executing` … `tool_result`;
   a pass-1 `tool_result`; `action_staged`; `client_tool`; or a clip/replay/interject `tool_result`.
   The exceptions are a cancel and a stream death that ends the turn.
4. History invariant: every persisted tool call is followed by exactly one result, in call order,
   before the next model request. A pause ends the turn **before** the pairing; resume or the next
   send pairs it.
5. No message enters history while a model call is in flight. Steers fold only at an iteration's top.
6. Tools run only after the reply is complete (`message_stop`). A reply that never completed runs
   nothing.
7. The iteration counter never exceeds `max_iterations`. The last allowed iteration requests
   `tool_choice: none`. If the provider calls tools anyway they run, then `done max_iterations`
   follows.
8. A model call that produced no content persists no assistant row.
9. Text events are never retracted (replay duplicates them, 1.10).

## 4. Numbers

| Item | Value |
|---|---|
| `max_iterations` default | unlimited; CLI `--max-iterations N`, `N ≥ 1` (0 is an argv error, exit 2) |
| Output cap per request | 128,000 by default, lowered to the model's registry ceiling and to a cap already learned for this backend and model (05/08); CLI `--max-output-tokens N` |
| Output cap window clamp | once the prompt is measured: `clamp(window − projected − 2,048, min(4,096, cap), cap)`; only when the window ≥ 8,192 (08) |
| Pause continuations | 5 (`pause_turn`), the 6th fails |
| Clip continuations | 3 per operator turn |
| Ending-guard nudges | 2 per operator turn (an option; 0 disables) |
| Todo-guard nudges | 3 per operator turn (Left out) |
| Contract corrections | 7 (Left out) |
| Loop guard | warn at 3, reject at 5 repeats since progress |
| `QUIET_BEAT` | 2,000 ms |
| Tool-input progress throttle | 250 ms per call; path scan 4,096 bytes |
| Tool result preview | first 400 chars |
| Establish attempts | 7 (6 `retry` events); retryable: 429, 500–599 |
| `Retry-After` cap | 60 s |
| Backoff | `cap = min(500·2^k, 8000)` ms, wait `cap/2 + U[0, cap/2)` |
| Stream restarts / replays | 3 / 3 |
| First-event timeout | 900 s (an option; 0 = none) |
| Idle timeout once streaming | 300 s (an option; 0 = none) |
| Retry reason clip | establish: first line, 160 chars; error body in `api error`: 2,000 chars |
| Session lock TTL | 300 s, refreshed every iteration (10) |
| Estimate threshold | $0.10 (09) |
| Reasoning-loop repeats | 12 (Left out) |

## 5. Errors

### Done reasons

| `done.reason` | Trigger | Preceding event(s) | v1 |
|---|---|---|---|
| `end_turn` | reply without tool calls, no guard fired | — | MUST |
| `awaiting_confirmation` | a card staged or a client tool handed out | `action_staged` / `client_tool` | MUST |
| `awaiting_job` | the last auto call parked on a background job | `job_parked` | Left out |
| `budget` | token budget reached | `error` `Session token budget reached — raise it in Settings to continue.` | MUST |
| `budget` | cost ceiling reached | `error` `Session cost ceiling reached ($C of $L) — raise --max-cost / AGENT_MAX_COST_USD to continue.`, C to 4 decimals, L to 2 | MUST |
| `refusal` | stop reason `refusal` | `refusal {message, category}` (no `error`) | MUST |
| `context_exceeded` | stop reason `model_context_window_exceeded` | `error` `This conversation has outgrown the model's context window. Start a new chat — I can carry a summary over.` | MUST |
| `context_exceeded` | served window too small or the prompt was truncated (08) | `error` (08's texts) | Left out |
| `pause_limit` | 6th `pause_turn` | `error` `Server tool loop did not settle; stopping.` | Left out |
| `max_tokens` | output limit with no recoverable tool chain (1.12) | — | MUST |
| `max_iterations` | iterations used up | — | MUST |
| `loop_detected` | every call of a message loop-guard rejected | `error` `The agent kept repeating identical tool calls and made no progress; stopping.` | MUST |
| `error` | infrastructure failure | `error` with the failure's text, below | MUST |
| `error` | session lock lost | `error` `Session lock lost to a newer turn — stopping to keep the history consistent.` | MUST (10) |
| `error` | host cancel | `error` `Cancelled.` | MUST |
| `result_submitted` / `schema_invalid` | contract | `result` / `error` | Left out |

**Infrastructure error texts** have the form `<kind>: <detail>`:
- `api error <status>: <response body, at most 2,000 chars>`. A transport failure after 7 attempts
  is `api error 0: sending request failed after 7 attempts: <cause>`.
- `http: …`, `stream: …` (e.g. `stream: stream ended before message_stop`), `json: …`,
  `storage: …`, `auth: …`, `config: …`, or a bare message.

A 400 that names a context overflow and cannot be fixed by compaction surfaces as `done error`, not
`context_exceeded` (08).

The three bare unfinished reasons (`max_iterations`, `max_tokens`, `refusal`) carry no `error` event.
Every other non-success reason comes paired with one.

### Headless CLI exit codes (`rust-agent`)

| Exit | When |
|---|---|
| 0 | The run ended and recorded no error: no `error` event in any run of the process, and no `done` of `max_iterations`, `max_tokens` or `refusal`. Normally the last `done` is `end_turn` (or `result_submitted`). |
| 1 | Any `error` event in the process. Any unfinished `done` (`max_iterations`, `max_tokens`, `refusal`); the CLI adds its own error text to the `--json` `errors`. A host-level failure (`send failed: <error>`, e.g. `send failed: session is busy: another turn is running`; `confirm failed: …`; a bad `--confirm-action` target). |
| 2 | Argv or usage error, unreadable config refusing the run, no prompt, a bad `--role-file` or `--output-schema`. Nothing runs; no events file is written by the arg parser. |
| 3 | A card parked (`--approvals park` or `auto`): `{"parked":…}` on stdout; the action stays staged in the store. |
| signal | SIGINT/SIGTERM: no handler. The process dies with the default action (shell `130`/`143`; Python `returncode` −2/−15). The events file holds every line up to the kill and **no `done`**. `--json` prints nothing. |

The CLI's unfinished texts in `--json.errors`:
- `max_iterations`: `the run used every tool-chain iteration it was granted without finishing (raise --max-iterations, or narrow the task)`.
- `max_tokens`: `the model's reply was cut off at the output token limit and the turn did not finish`.
- `refusal`: `the model refused the request; nothing was done`.

Exit is 1 whenever `errors` is non-empty. That includes a failed verify-on-stop bounce, despite the
source comment saying it "must not sink a finished turn"; code wins.

**`--json` shapes.**
- Success or unfinished: `{ok, outcome, result, last_rejection, text, model, session_id, backend,
  provider, tools, usage{input,output,cache_read,cost_usd,cost_unpriced}, actions, ticks,
  chronos_warnings, refusal, errors, verification{summary,code_edits,verified,bounced},
  kept_running}`.
- Host-level failure: `{"ok":false,"outcome":<last done or null>,"text":…,"error":<message>}`.

## 6. Left out of v1

- **Interject** (cut a live call): TUI-only; the FFI exposes steer only. [open] whether AI Conductor
  wants it.
- **Job parking / `awaiting_job` / `job_parked`**: needs a background pool and a host that outlives
  the turn; the one-shot CLI never installs it.
- **Result contract** (`contract`, `result`, `result_rejected`, `submit_result`, `result_submitted`,
  `schema_invalid`, `strict_fast_path`). [open]
- **Todo guard** and `todo_nudge`: English regex heuristics. [accretion]
- **Reasoning-loop watcher** (`reasoning_loop`): calibrated on one model's traces. [accretion]
- **Verify-on-stop and the background-task reminder**: CLI host features, not loop. [open] for the
  Zig CLI.
- **`pause_turn` / `pause_limit`, `server_tool`, `citation`, advisor**: Anthropic server tools.
- **`reasoning_replay`**: OpenAI Responses carried reasoning (05).
- **`output_cap` 400 recovery and the learned-cap memory**: pattern-matches provider prose. v1 sends
  the host's cap and surfaces the 400. [open] whether the 128,000 default stays.
- (Not left out, for the record: the self-hosted window probe, `context_window` and truncation
  detection are SHOULD in `08-compaction.md` §1.8-1.9, which owns them; the `context_exceeded`
  golden exercises them. The Rust probes `GET /api/ps`, `GET {base}/models` and `GET /props` on
  loopback or private base URLs, up to 3 times per run; the fake provider answers them, 404 unless
  a scenario serves a window.)
- **Hooks** (SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop): per 07.
- **Chronos ticks** (can follow `done`).
- **Concurrent execution of parallel-safe calls**: v1 is sequential (1.5).

## 7. Sources (reviewer only)

- `crates/agent-core/src/events.rs:10-69` `DoneReason`, `is_unfinished`; `:130-427` `AgentEvent`
  (field order); `:169-178` `Retry` doc (stale phase list).
- `crates/agent-core/src/agent_loop.rs`:
  - `:45-62` restart/replay/loop-guard constants; `:65-169` `SteerQueue`;
  - `:457-505` `build_request` (last-iteration `tool_choice`); `:508-536` `forward_stream_event`;
  - `:540-546` `QUIET_BEAT`, `INPUT_PROGRESS_EVERY`, `PATH_SCAN_LIMIT`; `:551-667` `StreamWatch`
    (`observe`, `beat`, `est_tokens`); `:686-701` `with_heartbeat`; `:704-803` `ToolInput`,
    `path_argument`;
  - `:826-844` refusal text; `:963-998` `initial_max_tokens`, `clamp_max_tokens_to_window`;
    `:1016-1199` `reconstruct_turn_state` (tag bug `:1064`);
  - `run_agent_loop_inner` `:1311`: steer drain `:1467`; budget `:1478`; cost `:1497`; lock `:1517`;
    compaction `:1555-1660`; cut check `:1668`; last iteration `:1672`; establish `:1712-1798`;
    special 4xx arms `:1800-1994`; stream loop `:1999-2171`; reasoning loop `:2176-2214`; salvage
    `:2218-2232`; persist `:2245`; `Usage` `:2373`; stop reasons `:2448-2597`; end of turn
    `:2603-2737`; loop guard `:2746-2781`; dispatch passes `:2794-3271`; `run_one` `:3272`; batching
    `:3423-3443`; pause `:3445`; results `:3462`; contract settle `:3467`; loop_detected `:3492`; warn
    `:3502`; `MaxIterations` `:3543`;
  - `append_tool_results` `:3553-3593`; `fail` `:4014`.
- `crates/agent-core/src/ending_guard.rs:32-52` tag, budget, markup, `LOOP_REPEATS`; `:139-187`
  `classify`; `:190-218` budgets; `:221-268` message bodies.
- `crates/agent-core/src/todo_guard.rs:33-40` tag/budget; `:143-174` `judge`; `:218-235`
  `is_operator_message`.
- `crates/agent-core/src/verify.rs` (CLI-enforced; `nudge` `:150`).
- `crates/agent-core/src/submit_result.rs:21-31` name, `DEFAULT_MAX_REPAIRS`, `MAX_RESULT_BYTES`.
- `crates/agent-core/src/jobs.rs:1-40` parking model.
- `crates/agent-core/src/options.rs:177-221` defaults (`max_iterations`, `max_pause_continuations`,
  `max_clip_continuations`, `max_tokens`, `lock_ttl_secs`, `stream_idle_secs`,
  `stream_first_event_secs`, nudges).
- `crates/agent-core/src/client.rs:82-124` `RETRY_MAX_ATTEMPTS`, `status_is_retryable`,
  `retry_after_secs` (60 s cap), `backoff_delay`; `:55-68` stale Retry-After comment; `:38`
  `ERROR_BODY_CLIP`.
- `crates/agent-core/src/error.rs:5-50` error Display forms.
- `crates/agent-core/src/stream.rs:488-539` clip handling; `:673-722` `next_event`,
  `into_interrupted`.
- `crates/agent-core/src/dialects/mod.rs:251-266` `map_finish_reason`;
  `crates/agent-core/src/dialects/openai_chat.rs:322-330` `tool_choice: none`; `:665-735` tool-call
  deltas; `:752-779` stops at stream end.
- `crates/agent-core/src/tools.rs:186` `parallel_safe` default; `:347-375` `prepare_input`,
  `execute`.
- `crates/agent-core/src/history.rs:22` missing-result text; `:154` `unpaired_tool_use`.
- `crates/agent-core/src/served_window.rs:145-254` probe and `self_hosted_url`.
- `crates/agent-core/src/agent.rs:131` `ABANDONED_REASON`; `:226-256` `steer`, `interject`,
  `take_pending_steer`; `:545-821` `send`/`send_locked` (dangling `:666`, unpaired `:699`, `Session`
  `:799`, fail `:812`); `:834-883` `abandon_pending`; `:1161` `ActionResolved`; `:1186-1245`
  `resume_locked`.
- `crates/agent-ffi/src/lib.rs:1113-1148` `drive_turn` (`Cancelled.`); `:1348` `agent_cancel`;
  `:1378` `agent_steer`; `include/agent_ffi.h:34,136-185`.
- `crates/agent-cli/src/lib.rs`:
  - `:1328-1451` `cli_main` (current-thread runtime, exit 2); `:578-587` `--max-iterations`;
    `:1989` stdin read whole;
  - `:2407-2900` card drain (FIFO, `return 3` `:2596`, verify bounce `:2825`); `:2955` exit 0/1;
  - `:3104-3118` `fail`; `:3128-3172` `Journal`; `:3177-3350` collector; `:3353-3369`
    `unfinished_message`. No signal handling anywhere in `agent-cli` except `batch.rs`.
- `crates/agent-sdk/src/headless.rs` (SDK unattended turns; same tier policy, no exit codes).
- `crates/agent-store-sqlite/src/lib.rs:894-915` lock TTL.
- `crates/agent-core/src/driver.rs`: lane selection only, nothing loop-related (04/12).
