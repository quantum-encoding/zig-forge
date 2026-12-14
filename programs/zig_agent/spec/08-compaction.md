# 08 Compaction and context

How the runtime knows how full the context is, decides when to shrink it, shrinks it, and what it
does when a provider or server says the prompt does not fit. Read with `00-conventions.md`.

The Rust is read at `3ff2cfd4`. The compaction numbers changed three times on 13 Dec 2026: the
defaults the operator brief quotes (reply reserve 22,000, summary headroom 20,000, trigger 220,144
on a 262,144 window) are from `8b2c06f3`. They were replaced the same evening by `ebba67ce`, which
set the HEAD defaults this file describes (44,000 / 32,000, trigger 186,144 on 262,144) and added
the soft trigger and wide-window damping. **Decided (operator, 15 Dec 2026): v1 adopts HEAD.**
`ebba67ce` is a deliberate fix: compaction fired so late that a long reply after it still tripped
the window limit, so it now fires earlier. The defaults, the damping and the soft trigger are design,
not accretion.

## 1. Behaviour

### 1.1 Where compaction runs at all

- The client-side cycle runs only when the wire has no server-side compaction AND the host option
  `client_compaction` is on (default on). Every wire except the Anthropic API with a Claude 5 model
  lacks server-side compaction: OpenAI chat, OpenAI Responses, Gemini, Vertex, Cloudflare, the
  Quantum gateway. So for the conformance lane (OpenAI chat) it always runs.
- On the Anthropic API with a Claude 5 model the Rust sends the `compact-2026-01-12` beta and
  `"context_management": {"edits": [{"type": "compact_20260112"}]}` and lets the server compact; the
  client cycle, tier 1 and overflow recovery are all off there. **Left out** of v1; [open] question 4.
- All client work happens at the top of a loop iteration, between model calls, never while a
  request is in flight. Order at the top of an iteration: fold queued operator messages, budget
  checks, session-lock refresh, the served-window probe (first iteration of a run only), load
  history, **tier 2 check**, **tier 1 check**, then clamp `max_tokens`, build the request, pre-flight.
- A compaction never happens after the final response of a turn: the check runs only when the loop
  goes round again (after a tool round, a guard nudge, an overflow retry).

### 1.2 Units (MUST)

A **unit** is the atom compaction keeps or drops, computed over the stored rows of the current
epoch in order:

- An assistant row carrying at least one `tool_use` block, plus every immediately following user
  row that carries at least one `tool_result` block, is one unit (the "anchor" unit).
- Every other row (user text, assistant text, a system row) is its own unit.

Invariants that follow: an epoch boundary always lands on the first row of a unit, so a tool call
is never separated from its result; dropping is always whole units; blanking (tier 1) edits only the
content of a `tool_result`, never removes the block.

### 1.3 The prompt meter (MUST)

The size compaction judges is the **projected prompt**, in real (server) tokens:

- After every response whose usage reports a prompt count > 0, the meter records an **anchor**:
  `(exact_prompt, est_sent)`. `exact_prompt` is the server's prompt count with any cached prefix
  included (OpenAI chat: `usage.prompt_tokens`; `prompt_tokens_details.cached_tokens` is a subset,
  never added). `est_sent` is the estimate of the message history that request carried.
- `est(messages)` = sum over messages of `ceil(chars / 3.8)`, where `chars` is the character count
  of the JSON rendering of that message's content blocks (Anthropic block shape), except that each
  base64 image counts a flat 1,600 tokens and its payload characters are left out. The system
  prompt and tool schemas are NOT in the estimate: they cancel out because they are inside every
  exact count.
- **Projection**: unanchored, `projected = est`. Anchored at `(P0, E0)`,
  `projected = max(0, P0 + ratio × (est − E0))`, truncated to an integer.
- **Ratio** (real tokens per estimated token, default 1.0) is learned only from differences between
  consecutive anchors: when a new count `(P1, E1)` arrives and `|E1 − E0| ≥ 2,000` and
  `P1 − P0` has the same sign as `E1 − E0`, `r = clamp((P1 − P0)/(E1 − E0), 0.2, 3.0)`;
  first measurement sets the ratio to `r`, later ones to `0.7 × old + 0.3 × r`. [accretion] SHOULD.
- **Inverse** (the "estimate units for a real target"):
  `units_for(est_now, real_target) = max(0, est_now − (projected(est_now) − real_target) / ratio)`.
- After any compaction the anchor is dropped (the ratio is kept): the next check is unanchored
  until the next response reports a count.
- **Persistence**: one meter per `(session id, model)`, held by the agent instance for its
  lifetime and shared by every run of the loop on it (a turn that parks on an approval resumes in a
  new run and MUST keep its meter; without it a 262,144-token run compacted at 258,432 instead of
  its trigger). Saved after every observed count and after every anchor reset. At most 512 entries;
  past that an arbitrary entry is evicted. Nothing is written to storage: a new process starts every
  session unanchored. Whether v1 persists meters across processes is [open] question 5.

Where the Rust still estimates (the brief said "counts come from the server, no chars/4"; that is
true only of the anchor):

| Use | Basis |
|---|---|
| Change since the last count (every anchored decision) | `ceil(chars/3.8)` of message JSON, × ratio |
| Any decision before the first count of a run (unanchored) | the whole history at `ceil(chars/3.8)`, compared against the whole window |
| Unit sizes for keep/drop, condensed handoff budget, event `tokens_after`, tier-1 savings | `ceil(chars/3.8)` |
| Tier-1 slice length when shrinking a large result | `excess_tokens × 4` characters [accretion] |
| Pre-flight and truncation detection (1.9) | `floor(chars/4)` over system + tools (`fixed`) and messages (`total`) |

v1 MUST anchor on the server count and estimate only the change; SHOULD use `ceil(chars/3.8)` of the
message JSON so its decisions land where the Rust's do; MUST compare an unanchored estimate against
the whole window, not the trigger (the chars estimate over-counts code about 1.7×).

### 1.4 Knobs and triggers (MUST; HEAD values, decided)

Operator knobs, `[agent.compaction]` in config.toml (project file may set them), each replacing its
default; a legacy settings.toml `[compaction]` is read where config.toml is silent:

| Key | v1 default (HEAD) | superseded `8b2c06f3` default, for reference |
|---|---|---|
| `reply_reserve` | 44,000 | 22,000 |
| `summary_headroom` | 32,000 | 20,000 |
| `keep_tokens` | 20,000 | 25,000 |
| `keep_turns` | 1 | 1 |
| `summary_max_tokens` | 24,000 | 20,000 |

Before use the knobs are bounded for the window `W` (all integer arithmetic, `half = floor(W/2)`):

- `rr = max(1,000, min(reply_reserve, floor(half/2)))`
- `sh = max(1,000, min(summary_headroom, floor(half/4)))`
- `hard = W − (rr + sh)` (saturating at 0); if `W > 264,000` then
  `hard = min(hard, 188,000 + floor((W − 264,000) × 52 / 100))` (wide-window damping; v1 MUST)
- `soft = floor(hard × 84 / 100)` (v1 MUST)
- `keep_tokens' = min(keep_tokens, floor(hard/3))`, `keep_turns' = max(1, keep_turns)`,
  `summary_max' = max(500, min(summary_max_tokens, sh))`
- tier-1 limit `fits = W − rr` when anchored, `W` when unanchored.

Trigger table at HEAD defaults is in section 4.

### 1.5 Tier 2: the cliff (MUST)

**When.** Tier 2 fires when ALL of:

1. the meter is anchored and `projected ≥ hard`, OR anchored and `projected ≥ soft` and the history
   is at a phase boundary (below), OR unanchored and `projected (= est) ≥ W`;
2. at least 3 iterations remain: `max_iterations − iter ≥ 3` (iterations are 0-based; the default
   limit is unbounded so this only binds under `--max-iterations`) [accretion];
3. a plan exists (at least 2 units);
4. no operator interject is pending.

**Phase boundary** (soft trigger only; MUST, the soft trigger is kept): history has ≥ 3
messages and either the newest message is an operator message (a user message with no
`tool_result` and some text not starting `<system-context>`, or only images/documents), or the newest
assistant message's tool calls were: a `todo_write` whose result is not an error; or a batch whose
every `run_command` returned a string result exactly `exit 0` or starting `exit 0\n`, none an error,
with at least one command the verify classifier counts as a build or test.

**Verify classifier** (MUST, used only here in v1). A command line is split into stages at every
`\n`, `;`, `|` and `&`; each stage is trimmed and split on whitespace; `bin` is the first word's
last `/`-separated component, `sub` the second word (empty if none), `third` the third. The line
counts as a build or test when any stage is one of:

| bin | condition | kind |
|---|---|---|
| `cargo` | `sub` = `test` / `build` or `check` | test / build |
| `make` | `sub` = `test` or `check` / anything else (none included) | test / build |
| `npm` `yarn` `pnpm` `bun` | `sub` = `test`; or `sub` = `run` and `third` = `test` or `check` / `run` and `third` = `build` | test / build |
| `pytest` `ctest` | any | test |
| `go` | `sub` = `test` / `build` or `vet` | test / build |
| `swift` | `sub` = `test` / `build` | test / build |
| `zig` | `sub` = `build` and `third` = `test` / `sub` = `build` otherwise | test / build |
| `tsc` `cmake` `rustc` `gcc` `clang` | any | build |
| `python` `python3` | `sub` = `-m` and `third` = `pytest` or `unittest` | test |

(Lint kinds, `cargo clippy|fmt`, `eslint`, `ruff`, `golangci-lint`, `swiftlint`, `shellcheck`,
`npm run lint`, do not count.) Source: `verify.rs:42-100` (`classify`, `classify_line`).

**Plan.** Over the epoch's stored rows: keep the newest unit always; keep older units, newest first,
while fewer than `keep_turns'` units are kept and the running estimate plus the next unit stays
within `keep_est`, where `keep_est = min(est_rows, units_for(est_rows, keep_tokens'))`.
At the default `keep_turns = 1` exactly one unit survives and `dropped_units = units − 1`. The new
boundary is the first row of the first kept unit.

**Pins** (taken from the dropped units, each only the first time it is dropped, then carried from
the previous summary):

- *Task*: the text of the first unit containing user text (user rows' text blocks joined by `\n`;
  a SessionStart hook's row ahead of it is not the task), capped at 16,000 characters (a cut gets `…`).
- *Session context*: a system row whose text is `<session-start-hook>…</session-start-hook>`,
  unwrapped and trimmed, capped at 4,000 characters.

**The summary request** (MUST). The session's own next request, unchanged (same system prompt,
same tool definitions, same effort/thinking settings, the whole in-memory history, so the prefix is
a cache hit), plus:

- one more user message, exactly the cliff instruction (2.4);
- `tool_choice` none (OpenAI chat: `"tool_choice": "none"`; tools stay declared);
- `max_tokens = clamp(min(summary_max', registry output ceiling of the model,
  learned output ceiling), projected, W, anchored)` (the window clamp, 1.7) where `anchored` = meter anchored or a served
  window known (1.8).

The call is retried once: if the first attempt is refused with HTTP 400 and the text names an
`input + max_tokens` overrun (1.10) the cap becomes `max(1,024, min(cap, named headroom))`; if it is
an output-cap refusal the cap becomes the named ceiling (or half) and is remembered for the model.
Any other failure, a stream error, a stream timeout, reasoning that loops (the ending guard's
repeated-sentence watch), or a reply whose text is empty after XML tool-call markup is stripped,
falls to the condensed draft. Tool-call blocks in the reply are ignored and never reach the event
stream. If a served window is known and the summary request looks front-truncated (1.9), its reply
is discarded and the condensed draft used. The reply text (text blocks joined by `\n`, XML tool-call
spans removed, trimmed) is capped at 80,000 characters.

The summary call streams no `text` events. It emits `generating` heartbeats every 2 s of silence
like any call, and no `usage` event, but its usage is booked to the session's `tokens_in` /
`tokens_out` and cost, so the next `usage` event's cumulative totals include it.

**Condensed draft** (SHOULD; MUST if overflow recovery 1.11 is built). A separate request with no
tools: system = the handoff prompt (2.5); messages = one user opener
`Conversation to summarize for the handoff:` (plus `\n\n[Earlier epoch summary to carry forward:]\n`
and the previous summary capped at 24,000 characters, when there is one), then whole units chosen
newest first while their estimate stays within 36,000 (stopping at the first that does not fit),
plus the task unit, in document order; a final anchor unit with no result is dropped. System rows
travel as user `<system-context>` blocks. All but the newest 6 tool results are blanked (1.6
placeholder, unconditionally), and if the estimate still exceeds 36,000 the largest results are
sliced (1.6). `max_tokens = max(1,024, cap)`; an output-cap 400 halves or clamps and retries while
the cap is above 2,000. Same text rules as above. Its usage is NOT booked in the Rust [accretion];
v1 matches unless the operator decides otherwise ([open] question 9).

**Summary text.** With a handoff (from either call), the epoch's summary is, in order, each section
present only when non-empty:

```
[Session context — from the SessionStart hook, not the user:]\n<context>\n
[Original task — still to be completed in full:]\n<task>\n
[Todo state — carried across compaction:]\n<todo lines>\n
[Harness state — live at compaction:]\n<harness lines>\n
[Dead ends — cumulative across compactions; do not repeat:]\n<ledger>\n
[Handoff — written by <model> at compaction (turns below are the most recent step(s) executed just before compaction; continue from where they end without re-running them):]\n<handoff, trimmed>
```

- Todo lines (SHOULD): from the newest `todo_write` call in the epoch whose result was not an error
  (error = `is_error` true or a string result starting `{"error"`), one line per item
  `- [in_progress|pending|completed] <text with newlines as spaces>`; an explicitly empty list
  clears it; no `todo_write` in the epoch carries the previous summary's section.
- Harness lines (SHOULD; host input): `- workdir: <dir> (each foreground command starts here)` and,
  when background tasks run, `- active background tasks: <id>: \`<command, 100 chars>\` (running)`
  (or `(running, keep_running log: <path>)`), tasks joined by `; `.
- Dead-ends ledger (SHOULD): lines under a `## Dead End…` / `### Dead end…` heading of the handoff
  (case-insensitive) are moved out of the handoff into the ledger; the section ends at the next
  `##`/`###`/`#` heading. Each entry becomes `- <body>`; bodies `none`, `none yet`, `n/a`, `nil`,
  `nothing`, `no dead ends`, `no dead ends yet` (trailing `.` ignored) are dropped. The previous
  ledger comes first, then the new entries; duplicates (lower-cased, whitespace collapsed) dropped;
  each entry capped at 600 characters; the newest entries kept within 8,000 characters (counting one
  per line break). If the handoff held nothing but dead ends it is kept whole.
- The previous summary's prose is superseded, not stacked: only its pins, todo section and ledger
  carry forward.

**Stub fallback** (MUST: a compaction never strands). If no handoff text was obtained the summary
is: the pins (new or carried), then the previous summary's text after its pins, then
`[Earlier context was compacted. Dropped turns:]\n` and one stub per dropped unit other than the
pinned task and context units, joined by `\n`:
`[compacted turn <k> · <speaker>] <body>`, `k` the 1-based index among dropped units, `speaker`
`tool call` (unit has a `tool_use`), `user`, `assistant`, `hook` (a system row whose text opens with
a `<…-hook>` tag) or `system`. Body for a tool unit: `name(<input, 40>)` joined by `, `, then `: `,
then result previews (80) and text previews (80) joined by ` | `; otherwise text previews joined by
` | `. A preview is the trimmed text with newlines as spaces, cut at N characters plus `…`; a
non-string value is previewed as its JSON. No todo, harness or ledger sections in this shape
[accretion]. `handoff` is `false` on the event.

**Apply.** Persist `(boundary seq, summary)` to the session (storage owns `compacted_before_seq` and
`compaction_summary`), drop the meter anchor and save the meter, clear the loop guard's
repeated-call counts and the turn's clamped output cap, reload history, emit `compaction`
(2.1). `tokens_before` is the projection that triggered it; `tokens_after` is
`min(keep_tokens', projected) + ceil(chars(summary)/3.8)`, an assumption rather than a measure
[accretion]. PreCompact hook fires with trigger `auto` before the summary request (hooks spec).

**Replay of a compacted epoch** (MUST). History = stored rows with `seq ≥ boundary`, repaired so
every `tool_use` is followed by its results; then the first unit is bounded (SHOULD, [accretion]):
if its string tool results total more than 76,000 characters, each one longer than
`max(1,024, floor(76,000 / count))` is sliced head 40% / tail 60% (1.6); then the summary is
inserted as message 0, a user message with one text block. The bounded bytes are the same on every
load, so the prefix stays cache-stable.

### 1.6 Tier 1: emergency blanking (MUST)

Runs every iteration on the client-compaction path, after the tier-2 check, on the in-memory
request history only (storage keeps full results):

1. `est` = estimate of the history (after any compaction this iteration), `projected` from the
   meter. If `projected ≤ fits`, nothing happens.
2. `target = units_for(est, hard)` (estimate units).
3. Walk all `tool_result` blocks in document order except the newest 6 (`kept_recent`, a literal,
   not a knob); stop as soon as the running estimate ≤ target. Skip a result already equal to the
   placeholder or whose JSON rendering is ≤ 50 bytes (a string of ≤ 48 plain bytes). Replace the
   content with the string `[Old tool result content cleared to save context.]` and subtract
   `estimate(old content) − ceil(50/3.8)` from the running estimate.
4. If the projection is still above `fits`, slice (SHOULD): walk every string `tool_result` (the
   newest 6 included) in document order while the estimate is above target; skip results of
   ≤ 4,000 characters; slice each to `max(4,000, chars − (estimate − target) × 4)` characters,
   head 40% / tail 60% joined by
   `\n…[compaction cap: <omitted> of <total> characters omitted from middle; re-read or narrow the command if needed]…\n`
   (head = `floor(2N/5)` characters, tail = the rest of `N`).
5. Emit `tool_results_cleared` (2.2) listing only ids not already reported in this run of the loop
   (history is reloaded and re-blanked each iteration). `tokens_before = projected`,
   `tokens_after = projected(estimate after blanking)`. If anything was blanked, clear the loop
   guard's repeated-call counts.
6. The request is sent regardless; tier 1 never ends the turn.

Because `hard ≤ fits` always, an anchored run reaches tier 1 only when tier 2 could not run (no
runway, a single unit, an interject) or after a cliff whose kept unit is itself huge.

### 1.7 `max_tokens` per request (MUST)

- Turn start: `max_tokens = min(configured, registry output ceiling for the model, ceiling a provider
  named earlier for this backend and model)`. Configured default 128,000 (`agent.max_output_tokens`,
  CLI `--max-output-tokens`).
- Every request (and the summary request) then goes through
  the window clamp `clamp(m, projected, W, anchored)`:
  - if not anchored (no meter anchor and no served window) or `W < 8,192`: `m` unchanged;
  - else `clamp(W − projected − 2,048 (saturating at 0), min(4,096, m), m)`.
  - `projected` here is the meter's projection of the estimate actually sent (after tier 1).
- Consequence for tests: with `--max-output-tokens 4096` or less, normal requests always carry
  exactly that value.

### 1.8 Context window per model (MUST, probe SHOULD)

Window `W` for a model, first hit wins:

1. a runtime override (served-window probe, a provider-named overflow limit, a provider-named
   `input + max_tokens` window), each held to the operator cap when one exists;
2. operator `[agent.context_windows] <model> = N` (positive integer; anything else warned and
   ignored) or CLI `--context-window N` (applies to the run's model). Both also become the **cap**:
   nothing the server reports raises the window past it;
3. the host's registry table (host input; folded to the smallest figure when routes disagree);
4. default **200,000**.

Lookup tolerance for windows: exact id, then lower-case, then without a `:cloud` suffix, then the
part after the last `/` compared with each key's same part. Caps match exact or lower-case only
[accretion].

**Served-window probe** (SHOULD; all HTTP through the host transport, 3 s timeout each). Only on the
OpenAI-chat wire. `origin` = base URL without trailing `/` and without a trailing `/v1`;
`base` = base URL without trailing `/`. In order, first answer wins:

| Request | Read | Kind |
|---|---|---|
| `GET {origin}/api/ps` | `models[]` entry whose `name` (else `model`) equals the model, a bare name matching `name:latest`; its `context_length` > 0 | allocation, source `ollama /api/ps` |
| `GET {base}/models` | `data[]` entry with `id` exactly the model; `max_model_len` > 0 | allocation, `vllm /v1/models` |
| `GET {origin}/props` | `default_generation_settings.n_ctx`, else top-level `n_ctx`, > 0 (no model match) | allocation, `llama.cpp /props` |
| `POST {origin}/api/show` body `{"model": "<model>"}` | first `model_info` key ending `.context_length` > 0 | trained maximum, `ollama /api/show (trained max)` |

A non-2xx status or unparsable body is "no answer". When asked: at the top of the first iteration
of a run if the endpoint is self-hosted (host is loopback, private, link-local or 100.64/10 IPv4;
loopback, unique-local or link-local IPv6; `localhost`, a name ending `.localhost`, `.local`, `.lan`,
`.internal`, `.ts.net`, or a single-label name), and after every response on any OpenAI-chat
endpoint (the Rust also probes hosted providers this way [accretion], [open] question 7), until an allocation is found
or 3 asks have been made. Asks, the answer and the resulting window are cached per
`(base URL, model)` (at most 256) and shared across runs.

On an answer: `tokens = min(reported, cap)`. If it is an allocation and differs from the current
window, or a trained maximum below it, the window becomes `tokens` and `context_window` is emitted
(2.3). A known allocation also counts as "anchored" for the `max_tokens` clamp and enables 1.9.

### 1.9 Pre-flight and truncation detection (SHOULD)

Only when the server reported an allocation `w` (uncapped value):

- **Pre-flight**, before each send: `fixed = floor(chars(system + tool definitions)/4)` (all JSON
  strings, keys and number text; base64 sources count 0). If `w < fixed + 2,048`, fail with the
  too-small message, `done` `context_exceeded`, nothing sent.
- **After each response**: the prompt was cut if `prompt + 1 ≥ w`, or
  `total > w and prompt < floor(total/2)` (`total` = `fixed` plus the messages, chars/4). Then fail
  `context_exceeded` with the too-small message if `w < fixed + 2,048`, else the truncation message.
  The reply is persisted but its tool calls are not run.

### 1.10 Provider errors about size (SHOULD)

Recognition works on the raw HTTP error body (first 2,000 characters), the same for every wire.
Checked in this order for an `Api` error after the transport's own retries (429/5xx are retried
first, up to 7 attempts):

1. **`input + max_tokens` overrun** (HTTP 400, at most 2 such retries per turn): the body names
   `maximum context length is <W>` and an input count as the number right before ` in the messages`,
   ` in your messages`, ` input tokens` or ` prompt tokens`; and `W − input ≥ 4,096`. Then the
   model's window becomes `min(W, cap)`, this turn's output cap becomes
   `max(1,024, min(max_tokens, max(1,024, W − input − 256)))`, emit `retry` with phase `output_cap`,
   and resend. Not a compaction.
2. **Context overflow** (any status; only on the client-compaction path): the lower-cased body
   contains `context length`, `context_length_exceeded`, `range of input length`, `too many tokens`,
   `input is too long`, `reduce the length` or `reduce your prompt`, or a limit is named
   (`[1, <N>]` as DashScope writes it, or `maximum context length is <N>` as OpenAI/vLLM write it).
   Go to 1.11.
3. **Output-cap refusal** (HTTP 400, at most 2 per turn): names `max_tokens`, `max_output_tokens`,
   `maxoutputtokens`, `max_completion_tokens`, `output tokens` or `completion tokens` AND says
   `maximum`, `too large`, `at most`, `above maximum`, `less than or equal`, `exceed`, ` > ` or
   `supported range`, AND is not a context overflow. New cap = the smallest number in 1,024…2,000,000
   in the text (one less if followed by `(exclusive)`) if below the current cap, else half; floor
   1,024; remembered per (backend, model) for the process. `retry` phase `output_cap`. (Errors spec
   owns the retry event; listed here because the order matters.)

None of these strings occurs in overflow texts of the form `prompt is too long: N tokens > M maximum`
(Anthropic style) or `The input token count (N) exceeds the maximum number of tokens allowed (M)`
(Gemini style); such an overflow ends the turn as `error`. Whether v1 adds them is [open] question 8.

The stop reason `model_context_window_exceeded` (Anthropic wire only; no OpenAI `finish_reason` maps
to it) ends the turn `context_exceeded`.

### 1.11 Overflow recovery (SHOULD)

On a recognised overflow: if a limit was named, the window becomes `min(limit, cap)`. Plan as the
cliff does but with `keep_est = keep_tokens'` taken directly (no meter conversion), using the knobs
bounded for the (possibly lowered) window. No plan (fewer than 2 units) → the error surfaces:
`error` event `api error <status>: <body>` then `done` `error`. Otherwise PreCompact `auto`, the
condensed draft (never the full-prefix cliff: that prefix just overflowed), summary as in 1.5 with
todos, harness state and ledger, persist, emit `compaction` with `tokens_before` = estimate of the
epoch rows plus the previous summary and `tokens_after = min(keep_tokens', tokens_before) +
ceil(chars(summary)/3.8)`, drop the meter anchor, clear loop-guard counts and the turn's output cap,
and go round the loop (this consumes one iteration). Each pass moves the boundary forward, so a
repeat overflow either compacts further or surfaces.

### 1.12 When the loop gives up versus compacts

| Situation | Result |
|---|---|
| Projected at/over the trigger, ≥ 2 units, runway | tier 2, turn continues |
| Over `fits` with no tier 2 possible | tier 1, request sent anyway |
| Provider overflow, ≥ 2 units | overflow recovery, turn continues |
| Provider overflow, < 2 units, or text not recognised | `error` + `done` `error` |
| Served window smaller than tools + system + 2,048 | `error` + `done` `context_exceeded`, no request |
| Server count pinned at or far under what was sent | `error` + `done` `context_exceeded` |
| Stop reason `model_context_window_exceeded` | `error` + `done` `context_exceeded` |

### 1.13 `context_status` tool (SHOULD; builtins spec owns the tool)

Reads a gauge the loop writes: the model, `W` (updated after a probe), the turn's `max_tokens`
(before the per-request clamp), the last response's prompt count, session totals, the turn's
tool-call count (sum of the loop guard's counts, so it drops to 0 after a compaction [accretion]),
and `compacted` (the session has a boundary). Text, numbers with `,` thousands separators:
`Context: <used> of <W> tokens used by the last request (<pct>%), <free> free. Output cap per response: <max> tokens. This turn: <n> tool call<s> in <secs>s. Session totals: <in> in, <out> out.`
plus ` Earlier context has been compacted into a summary.` when compacted and
` There is ample room: keep working; do not wrap up on account of context.` when pct < 50
(`pct` rounded). Elapsed seconds need the host clock.

### 1.14 Host inputs

The runtime reads none of these itself (`12-host-interface.md`): `[agent.compaction]` knobs,
`[agent.context_windows]` / `--context-window`, `agent.max_output_tokens`, `max_iterations`,
`client_compaction`; the registry's model windows and output ceilings; HTTP for the probe; the
session store (`compacted_before_seq`, `compaction_summary`, rows); the workdir and background-task
list for the harness lines; the clock for `context_status` elapsed time and stream timeouts.

### 1.15 [open] questions for the operator

1. ~~Defaults~~ Decided 15 Dec 2026: HEAD (`ebba67ce`): 44,000 / 32,000 / keep 20,000 / summary
   24,000; on 262,144 the hard trigger is 186,144.
2. ~~Wide-window damping~~ Decided: keep (part of the same fix; a 1M window compacts at 595,979).
3. ~~Soft trigger at 84%~~ Decided: keep, with the phase-boundary test.
4. Anthropic server-side compaction: build it, or run the client cycle on every wire (a deliberate
   difference from the Rust on Claude)?
5. Prompt meters: in-memory per agent (Rust), or persisted with the session so a new process starts
   anchored?
6. Manual `/compact` and model-switch carry-over: does any console need them in v1?
7. Probing hosted OpenAI-chat providers after their first responses: keep (Rust) or self-hosted only?
8. Recognise `prompt is too long` and `exceeds the maximum number of tokens` as overflow?
9. Book the condensed draft's usage (the Rust does not; goldens' `tokens_in` would change)?

### 1.16 [accretion] summary

(The soft trigger, its phase-boundary test and wide-window damping were listed here; the operator
confirmed them as the deliberate fix of `ebba67ce`, 15 Dec 2026.) Ratio learning in the meter; the
3-iteration runway rule; three summary shapes (cliff handoff, stub, legacy handoff with recent calls)
and two near-identical handoff prompts; `tokens_after` assumed rather than measured; tier 1's fixed
`kept_recent` 6 and its `× 4` slice arithmetic beside a `/3.8` estimator and a `/4` pre-flight
estimator; the 76,000-character anchor-unit cap on every replay; unbooked condensed-draft usage;
probing hosted endpoints; window lookup tolerant of spelling but caps exact; the legacy planner kept
alive for manual compaction and carry-over; `context_status` call count resetting on compaction.

## 2. Wire examples

### 2.1 `compaction`

```json
{"type":"compaction","dropped_units":1,"tokens_before":<EST_TOKENS>,"tokens_after":<EST_TOKENS>,"handoff":true,"context_window":100000}
```

`handoff` is `false` when the stub fallback was used.

### 2.2 `tool_results_cleared`

```json
{"type":"tool_results_cleared","cleared_ids":["<TOOL_ID>"],"kept_recent":6,"tokens_before":<EST_TOKENS>,"tokens_after":<EST_TOKENS>,"context_window":100000}
```

### 2.3 `context_window`

```json
{"type":"context_window","model":"M","tokens":50000,"previous":100000,"source":"vllm /v1/models"}
```

### 2.4 The cliff instruction (exact text, final user message of the summary request)

```
[Context compaction] This conversation is being compacted into a fresh epoch. Everything above — except the original task (pinned automatically) and the final turn right above this message (kept verbatim) — will be replaced by the handoff you write now.

Do NOT call any tools. Keep internal thinking brief (< 800 words): extract facts directly from the context above without re-solving the task. Write ONLY the structured handoff below — dense operational state, exact literals, no narrative preamble:

## Completed & Verified
- Files created, edited, or deleted (exact paths and what changed).
- Commands, builds, and tests run with exact outcomes (exit codes, what passed, what remains unverified).

## Codebase Facts & Invariants
- Exact file paths, symbols, line numbers, config keys, ports, schemas, and values discovered. Quote critical literals verbatim — anything paraphrased is lost. For large files needed later, write `re-read <path>:<start>-<end>`.

## Dead Ends (Do Not Repeat)
- Carry forward ALL earlier dead ends verbatim, plus every hypothesis, patch, command, or flag tried in this epoch that failed and the exact error/reason why.

## In Flight & Immediate Next Step
- What the final turn above just did, any active error/blocker, and the exact next tool call to make. (Do not paste raw output from the final turn above — it stays visible verbatim right after this handoff.)
```

On OpenAI chat the summary request body differs from the session's normal next request only by
that appended `{"role":"user","content":"[Context compaction] …"}`, `"tool_choice":"none"` and
`max_tokens`.

### 2.5 The condensed draft's system prompt (exact)

```
You are writing a technical HANDOFF SUMMARY so a fresh model instance can continue this work seamlessly. Keep internal thinking brief (< 800 words): extract facts directly without re-solving the problem. Write ONLY the structured handoff — no preamble, no markdown fences, no questions:

## Completed & Verified
- Files created, edited, or deleted (exact paths and what changed).
- Commands, builds, and tests run with exact outcomes (exit codes, what passed, what is unverified).

## Codebase Facts & Invariants
- Exact file paths, identifiers, line numbers, config flags, and values discovered (quote critical literals verbatim). Note `re-read <path>:<start>-<end>` for anything that must be inspected again.

## Dead Ends (Do Not Repeat)
- Carry forward ALL earlier dead ends verbatim, plus every approach, patch, command, or flag tried that failed and the exact error/reason why.

## In Flight & Immediate Next Step
- Most recent step and exact outcome, active blockers, and the exact next actions in order.
```

OpenAI chat body: `{"role":"system","content":"You are writing a technical HANDOFF SUMMARY…"}`,
then `{"role":"user","content":"Conversation to summarize for the handoff:"}`, then the chosen
units; no `tools`, no `tool_choice`.

### 2.6 The epoch opener after a cliff (CLI run, one dropped task unit)

```
[Original task — still to be completed in full:]
<the -p prompt>
[Harness state — live at compaction:]
- workdir: <WORKDIR> (each foreground command starts here)
[Handoff — written by M at compaction (turns below are the most recent step(s) executed just before compaction; continue from where they end without re-running them):]
<handoff text>
```

Sent on OpenAI chat as the first non-system message, `{"role":"user","content":"<that text>"}`,
followed by the kept unit (the assistant `tool_calls` message and its `role: tool` messages).

### 2.7 Terminal pairs

```json
{"type":"error","message":"The server cut this prompt to fit its 50000-token window (49999 tokens arrived) — the start of the conversation, the instructions included, was dropped without an error. Compact the conversation or start a new chat."}
{"type":"done","reason":"context_exceeded"}
```

Too-small message: `This server is serving a <w>-token context window, but this agent's
instructions and tools alone take about <fixed> tokens, so it needs at least ~<ceil((fixed+2048)/1000)>K. <ways>`
where `<ways>` is `Use a model or server with a larger window, switch tools off, or raise
OLLAMA_CONTEXT_LENGTH on the machine running Ollama.` when the source starts with `ollama`, else
`Use a model or server with a larger window, or switch tools off.`

Stop-reason message: `This conversation has outgrown the model's context window. Start a new chat — I can carry a summary over.`

### 2.8 Conformance triggers through the CLI (scripted OpenAI-chat fake)

Common setup: `rust-agent --base-url http://127.0.0.1:PORT/v1 --api-format openai --model M
--context-window 100000 --max-output-tokens 4096 --tools ro --events FILE --json -p …`, with `HOME`
and `BATON_HOME` pointing at empty temp dirs and a `--cwd` with no context files above it (so no
system prompt and no stray config). `--tools ro` is needed: the default `none` offers no tools, and
without a tool round the loop never reaches a second iteration. With `--context-window 100000` and
HEAD defaults: `rr 25,000`, `sh 12,500`, hard **62,500**, soft **52,500**, `fits` **75,000**,
`keep_tokens' 20,000`, `summary_max' 12,500`.

- The fake reports the anchor in the final SSE chunk:
  `data: {"id":"c1","object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":70000,"completion_tokens":20,"total_tokens":70020}}`
  then `data: [DONE]`.
- Probe traffic (127.0.0.1 is self-hosted): each ask is `GET /api/ps`, `GET /v1/models`,
  `GET /props`, `POST /api/show`; answer 404 (or a `/v1/models` list with no `max_model_len`) for a
  run with no served window. Asks happen before request 1 and after the next two responses, then
  stop. Answer within 3 s.
- Answer every chat call within 2 s or `generating` heartbeats appear.
- Keep each tool result under 4,000 characters and each step's history growth under ~7,600
  characters, so the slice pass and the ratio never engage and decisions depend on
  `prompt_tokens` alone.

**Tier 2 (cliff with handoff).** 3 chat calls.
1. Request 1 → one tool call (e.g. `read_file` of a fixture), usage `prompt_tokens: 70000`.
2. After the tool runs, projected ≈ 70,000 + a few hundred ≥ 62,500 → request 2 is the summary
   request: same messages + the instruction user message, `"tool_choice":"none"`,
   `"max_tokens":12500` (holds while 70,000 + growth ≤ 85,452). Detect it by the last message
   starting `[Context compaction]`. Answer with text (e.g. `## Completed & Verified\n- read it`);
   usage optional, and if sent it is added to later `usage.tokens_in/out`.
3. Event `compaction` with `dropped_units 1`, `handoff true`, `context_window 100000`. Request 3 is
   `[user opener 2.6, assistant tool call, tool result]`, unanchored, `"max_tokens":4096`. Answer with
   final text → `done` `end_turn`.
   For the stub path instead: answer request 2 with empty text, then the condensed request 3
   (system starts `You are writing a technical HANDOFF SUMMARY`, `"max_tokens":12500`) with an HTTP
   500 or empty text; `handoff` becomes `false` and the opener uses the stub shape.

**Tier 1 (blanking, no summary call).** Add `--max-iterations 2` (iterations 0 and 1 both have fewer
than 3 left, so the cliff never runs). 2 chat calls.
1. Request 1 → 7 tool calls in one message with distinct inputs (identical calls trip the loop
   guard), each result longer than 48 characters, usage `prompt_tokens: 80000`.
2. projected ≈ 80,000 + growth > 75,000 → the oldest result is blanked (7 − 6 = 1) → event
   `tool_results_cleared` with `cleared_ids` = the first call's id, `kept_recent 6`. Request 2 is
   the last iteration: `"tool_choice":"none"`, that tool message's content
   `[Old tool result content cleared to save context.]`, `"max_tokens":4096`. Answer with text →
   `done` `end_turn`.

**Overflow recovery (provider 400).** 4 chat calls.
1. Request 1 → one tool call, usage `prompt_tokens: 1000`.
2. Request 2 → HTTP 400, body
   `{"error":{"message":"This model's maximum context length is 65536 tokens. However, your messages resulted in 70000 tokens.","type":"invalid_request_error","code":"context_length_exceeded"}}`
   (no input count in a recognised phrase, so it is not taken for an `input + max_tokens` overrun).
3. Window → 65,536 (`hard 40,960`, `keep_tokens' 13,653`, `summary_max' 8,192`). Request 3 is the
   condensed draft (`"max_tokens":8192`, no tools). Answer with text. Event `compaction` with
   `dropped_units 1`, `handoff true`, `context_window 65536`. No `retry` and no `context_window`
   event.
4. Request 4 carries the opener → answer text → `done` `end_turn`.

**`context_window` + truncation.** Serve `GET /v1/models` →
`{"data":[{"id":"M","max_model_len":50000}]}`. `context_window` {tokens 50000, previous 100000}
appears before request 1. Answer request 1 with usage `prompt_tokens: 49999` → error 2.7 and
`done` `context_exceeded`. With `max_model_len: 1000` and `--tools none`: `context_window` {tokens
1000}, then the too-small error naming `about 0 tokens` and `~3K`, `done` `context_exceeded`, zero
chat calls.

Placeholders used above for `../conformance/README.md` "Masks": `<EST_TOKENS>` (any estimate-derived
token count: `tokens_before`, `tokens_after`), `<TOOL_ID>`, `<WORKDIR>`.

## 3. Invariants

- A tool call and its results are never split: by the boundary, by the condensed draft, or on the
  wire (tier 1 changes content only).
- The boundary only moves forward; storage keeps every row; the summary is always message 0 of the
  epoch as a user message.
- Below the triggers the history is append-only: nothing earlier in the request is edited, so every
  request is a prefix-cache extension of the previous one. The summary request shares the session
  request's whole prefix.
- A compaction always completes once a plan exists: handoff, else condensed draft, else stubs.
- The original task and SessionStart context, once pinned, appear at the head of every later
  summary.
- Every compaction drops the meter anchor; the next decision is unanchored until a count arrives.
- Tier 1 output is recomputed from storage every iteration and each blanked id is reported once
  per run of the loop.

## 4. Numbers

Trigger points at HEAD defaults (all tokens; `fits` = tier-1 limit when anchored):

| Window | rr | sh | hard | soft | fits | keep_tokens' | summary_max' |
|---|---|---|---|---|---|---|---|
| 32,000 | 8,000 | 4,000 | 20,000 | 16,800 | 24,000 | 6,666 | 4,000 |
| 32,768 | 8,192 | 4,096 | 20,480 | 17,203 | 24,576 | 6,826 | 4,096 |
| 100,000 | 25,000 | 12,500 | 62,500 | 52,500 | 75,000 | 20,000 | 12,500 |
| 128,000 | 32,000 | 16,000 | 80,000 | 67,200 | 96,000 | 20,000 | 16,000 |
| 131,072 | 32,768 | 16,384 | 81,920 | 68,812 | 98,304 | 20,000 | 16,384 |
| 200,000 | 44,000 | 25,000 | 131,000 | 110,040 | 156,000 | 20,000 | 24,000 |
| 262,144 | 44,000 | 32,000 | 186,144 | 156,360 | 218,144 | 20,000 | 24,000 |
| 512,000 | 44,000 | 32,000 | 316,960 | 266,246 | 468,000 | 20,000 | 24,000 |
| 524,288 | 44,000 | 32,000 | 323,349 | 271,613 | 480,288 | 20,000 | 24,000 |
| 1,048,576 | 44,000 | 32,000 | 595,979 | 500,622 | 1,004,576 | 20,000 | 24,000 |

The brief's 156k/186k (262,144) and 266k/317k (512,000) are confirmed for HEAD. Its 220,144 on
262,144 is the `8b2c06f3` value (22,000 + 20,000 reserved, same `half` bounds, no soft trigger, no
damping): at `8b2c06f3` the hard trigger was 90,000 on 128,000 (`sh` bounded to 16,000), 158,000 on
200,000, 220,144 on 262,144, 470,000 on 512,000 and 1,006,576 on 1,048,576.

Formula: `hard(W) = min(W − rr − sh, W ≤ 264,000 ? ∞ : 188,000 + floor((W − 264,000) × 52/100))`,
`soft(W) = floor(hard × 84/100)`, `fits(W) = W − rr`, with `rr`, `sh` bounded as in 1.4. Example:
262,144 → 262,144 − 44,000 − 32,000 = 186,144; soft 156,360. 1,048,576 → damping
188,000 + floor(784,576 × 0.52) = 595,979 (not the 900k the legacy 0.90 ceiling describes).

Other constants:

| Name | Value |
|---|---|
| Default window | 200,000 |
| Default `max_tokens` | 128,000 |
| Estimator | `ceil(chars/3.8)`, image 1,600 |
| Meter ratio: min delta, clamp, smoothing | 2,000; 0.2…3.0; 0.7 old + 0.3 new |
| Meter store size | 512 (session, model) pairs |
| Runway for tier 2 | ≥ 3 iterations left |
| Tier-1 `kept_recent` | 6 |
| Placeholder | `[Old tool result content cleared to save context.]` (50 chars) |
| Slice floor per result | 4,000 characters; head 40% / tail 60% |
| Anchor-unit cap on replay | 76,000 characters, per result ≥ 1,024 |
| Handoff text cap | 80,000 characters |
| Pinned task / context caps | 16,000 / 4,000 characters |
| Dead-ends ledger | 8,000 characters, 600 per entry |
| Condensed draft budget / kept results / previous-summary cap | 36,000 est tokens / 6 / 24,000 characters |
| Clamp margin / floor / minimum window | 2,048 / 4,096 / 8,192 |
| `input + max_tokens` overrun: min headroom, margin, floor | 4,096 / 256 / 1,024 |
| Output-cap plausible range | 1,024…2,000,000 |
| Probe: timeout, asks, cache size | 3 s, 3, 256 |
| Pre-flight working room | 2,048 |
| Error body kept | 2,000 characters |
| Soft trigger | 84% of hard |
| Wide-window damping | pivot 264,000, base 188,000, slope 52% |

## 5. Errors

- Overflow or `input + max_tokens` text that is recognised: handled in 1.10/1.11, never surfaced
  unless no plan exists.
- Summary call failures: never surfaced; they select the next fallback.
- A storage failure while persisting a compaction ends the turn as an infrastructure error
  (`error` + `done` `error`).
- `context_exceeded` messages: 2.7.

## 6. Left out of v1

- Anthropic server-side compaction (beta `compact-2026-01-12`): v1 targets the client cycle; [open] 4.
- The legacy planner: a trigger at 0.8 of the window (bounded 0.6…0.9),
  slack 16,000, keep 40% of the window, a floor of the newest 20 tool-call units capped at 60%, and a
  `[Recent tool calls (results dropped — re-run if needed):]` section. No loop caller remains.
- Manual compaction (`/compact` in the TUI, the FFI's compact-now call): uses that legacy planner with a keep target of
  40% of `min(W, current size)` and the condensed draft; [open] 6 whether a console needs it.
- Model-switch carry-over (new session opened with the old one rendered as prose, budget
  `min(40% of W, legacy trigger)`): a separate feature; [open] 6.
- Learned output ceilings and the `output_cap` retry belong to the errors spec; only their order
  relative to overflow recovery is fixed here.

## 7. Sources (reviewer only)

- `crates/agent-core/src/compaction.rs` (rust_agent @ 3ff2cfd4): legacy constants and
  `trigger_tokens` 43-107; `group_units` 159-181; `speaker` 215-235; `user_text`/`session_start_text`/
  `task_unit` 248-283; `stub_for` 285-314; `plan_compaction*`/`plan_ignoring_trigger`/
  `plan_with_target` 322-449; `finish_plan` 452-520; `plan_cliff` 525-551;
  `compose_cliff_summary_full` 589-618; headers and pin parsing 620-748; `todos_for_compaction`
  752-795; `format_harness_state` 827-859; dead ends 863-965; `compose_stub_summary` 968-980;
  `MICROCOMPACT_PLACEHOLDER` 1004; `PromptMeters` 1015-1047; `PromptMeter` 1055-1109;
  `CompactionKnobs` + `Default` + `trigger`/`soft_trigger`/`for_window` 1121-1209 (the doc comment
  at 1136-1145 matches the code); `at_phase_boundary` 1215-1286; `CLIFF_INSTRUCTION` 1292-1317;
  `microcompact` 1343-1372; `microcompact_to_target` 1385-1426; `slice_head_tail` 1431-1445;
  `cap_anchor_messages` 1453-1498; `cap_oversized_results_to_target` 1503-1549; `overflow_limit`
  1562-1583; `is_context_overflow` 1589-1599; `output_cap_limit` 1612-1640; learned caps
  1645-1666; `completion_headroom_limit` 1683-1697; `is_output_cap_error` 1717-1734;
  `HANDOFF_SYSTEM` 1738-1756; `draft_handoff_with_options` 1779-1909; `compose_handoff_summary`
  1914-1946; `maybe_compact*` (dead) 1953-1993; `compact_now*` 2000-2040; `apply_plan` 2044-2112;
  knob test 2308-2344.
- `crates/agent-core/src/agent_loop.rs`: `build_request` (last iteration `tool_choice` none)
  457-503; `QUIET_BEAT` 540; `initial_max_tokens` 963-973; `clamp_max_tokens_to_window` 982-998;
  `WindowProbe` 1202-1298; meter and `reported_cleared` setup 1390-1401; probe at top 1531-1541;
  client compaction block (cliff check, runway, tier 1) 1552-1653; per-request clamp 1676-1689;
  pre-flight 1699-1708; headroom 400 1839-1876; overflow recovery 1885-1935; output-cap 400
  1940-1965; assistant persisted 2244-2254; `usage` event 2373-2409; meter observe 2412-2416;
  probe after response and truncation 2427-2446; `model_context_window_exceeded` 2458-2465;
  `env_harness_state` 3605-3614; `record_compaction_usage` 3618-3676; `overflow_compact`
  3681-3753; `cliff` 3756-4012; `fail` 4014-4019.
- `crates/agent-core/src/served_window.rs`: probe 145-210; parsers 81-135; `self_hosted_url`
  224-255; `WORKING_ROOM` 259; `estimate_request` 274-286; `looks_truncated` 311-315;
  `too_small_message` 326-340; cache 31-78.
- `crates/agent-core/src/history.rs`: `sanitize_tool_pairs` 31-82; `load_messages` 87-118.
- `crates/agent-core/src/options.rs`: `max_tokens` 128,000, `client_compaction`,
  `default_context_window` 200,000 (Default impl 174-221); `context_window`/`context_window_cap`/
  `known_context_window` 275-322. The `client_compaction` doc comment naming `TRIGGER_FRACTION` is
  stale; code wins.
- `crates/agent-core/src/driver.rs`: `COMPACTION_KEYS` 143-149; `compaction()` 154-176;
  `from_loaded` (context windows, knobs, max_output_tokens) 210-272; `RunSettings::apply` 442-460.
- `crates/agent-config/src/schema.rs`: `agent.context_windows.*` 417-428; `agent.compaction.*`
  455-515 (44000/32000/20000/1/24000, set by `ebba67ce`; `f69edffe`'s message describing
  22000/20000 is stale).
- `crates/agent-cli/src/lib.rs`: flags 544-586; `apply_limits` 704-713; options wiring 2163-2195;
  `--tools` default `none` 157.
- `crates/agent-core/src/events.rs`: `DoneReason` 12-35; `ContextWindow`/`ToolResultsCleared`/
  `Compaction` 274-309.
- `crates/agent-core/src/backend.rs`: `estimate_text_tokens` 381-383; `IMAGE_ESTIMATE_TOKENS`;
  `estimate_content_tokens` 395-409; `effective_caps` 1394-1460.
- `crates/agent-core/src/client.rs`: `ERROR_BODY_CLIP` 38; `RETRY_MAX_ATTEMPTS` 82;
  `status_is_retryable` 89-91; `establish` 172-225.
- `crates/agent-core/src/dialects/openai_chat.rs`: `chat_body_on` 276-331; tool/user messages
  434-500; `usage_from_chat` 801-838. `dialects/mod.rs` `map_finish_reason` 251-266.
  `types.rs` `total_input` 383-385, `CONTEXT_EXCEEDED` 396.
- `crates/agent-core/src/todo_guard.rs` `is_operator_message` 204-221.
- `crates/agent-core/src/builtins/context_status.rs` 19-170.
- `crates/agent-core/src/carryover.rs` (left out; its doc comment's 4,000-char handoff cap is stale,
  code is 80,000): `carry_budget` 54-57, `plan_carryover` 78-115.
- Tests confirming behaviour: `crates/agent-core/tests/loop_units.rs` 634, 918-1092 (cliff, tier 1
  with `max_iterations = 2`), 1164-1330 (probe before check, resumed meter, soft trigger), 1963-2003
  (overflow), 3402-3450 (condensed fallback), 3460-3520 (clamp); `tests/e2e_agent.rs` 3767
  (headroom 400: `262,144 − 135,000 − 256`).
- History: `8b2c06f3` (22,000/20,000 defaults), `c7696c35` (meter store), `408ed226` (probe before
  check, operator caps), `ebba67ce` (HEAD defaults, soft trigger, damping, condensed fallback).
