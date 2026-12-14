# 10 Session record

The Rust agent keeps every session in a store behind one storage interface (SQLite on disk, an
in-memory map for tests). v1 keeps the same facts as an append-only JSON Lines log, one log per
session, written and read through the host (`12-host-interface.md`, capability `session_log`). This
file specifies the record, not SQL: which facts v1 appends, how a reader rebuilds the session from
them, and what the Rust persists that v1 drops.

## 1. Behaviour

### 1.1 What a session is

A session is: an id, a scope, its sticky settings, an ordered list of message rows, the ledger of
tool calls (staged and executed), the per-call usage ledger, and at most one compaction epoch
(a boundary seq plus a summary). Everything else the Rust keeps about a session either lives in
process memory or is left out of v1 (section 6).

- **Id.** A UUID v4 string minted by the runtime when a send names no session; a caller-supplied id
  is honoured as is (the CLI's `--session S` on an id that does not exist creates a session with id
  `S`). Randomness comes from the host. MUST.
- **Scope.** A tenant namespace string on the session. The CLI's default is `cli`; the Rust `Agent`'s
  default is `default`, the SDK's `sdk`, the baton lane passes `fleet`. A session whose scope differs
  from the reader's scope reads as ABSENT (no error that would reveal it exists). Creating a session
  whose id already exists under another scope is an error. MUST.
- **One log per session.** v1 stores each session as its own log, keyed by session id. A reader
  never needs another session's log except to fork. **Decided (operator, 15 Dec 2026).** (The
  Rust keeps every session of a `--db` file in one database; one log per session gives crash
  isolation, and a fork is the only cross-session read.)

### 1.2 Sticky settings

Settings live on the session and persist until changed:

| Setting | Set at creation from | Changed later by |
|---|---|---|
| `model` | the send's model, else the runtime's default model (CLI: the resolved lane's model) | a send that names a model |
| `effort` | the send's effort when it names one (an explicit clear stores `null`); else the registry's per-model default effort for that model, when the registry records one; else `null` | a send that names an effort (set or clear) |
| `token_budget` | the send's budget, else `null` | a send that names one (set or clear) |
| `advisor` / `advisor_model` | the send's advisor pair, else `false` / `null` | a send that names it |

A patch distinguishes three states per field: unchanged (field absent), set (value), cleared
(`null`). Last writer wins per field. MUST.

Effort is sticky: the CLI's `--effort E` on a resumed session stores `E` and every later run uses it
without the flag. The CLI sends an effort only when `--effort` is given. MUST.

The CLI never sends a model on a send. A resumed session therefore keeps the model it was created
with: `--model M` on a resume run still picks the lane (backend), but the request carries the
STORED model id. v1 MUST reproduce this for golden parity. [open] whether that is intended.

### 1.3 Message rows

Each row is `(seq, role, content)`:

- `role` is `user`, `assistant` or `system`. `system` rows are the operator channel (page context,
  SessionStart hook output, loop-guard and ending-guard nudges, `<output-limit>`); at load they are
  sent as system messages to models that take mid-conversation system messages, and otherwise
  rewritten to a user message with one text block `<system-context>{texts joined by "\n"}</system-context>`.
- `content` is the list of content blocks exactly as the runtime holds them: text, tool_use,
  tool_result, thinking (signature included), server_tool_use, and every other block kind kept
  verbatim (images, documents, redacted thinking, provider compaction blocks). History must replay
  1:1; a block kind v1 does not model is stored and replayed byte-faithfully. MUST.
- `seq` is a number. An append takes `floor(max seq in the session) + 1`, the first row `1`. A REPAIR
  inserts at a fractional seq (`after_seq + 0.5`) so a missing tool result lands right after its
  assistant row. Two rows may not share a seq: the FIRST written wins and later writes at that seq
  are ignored (two instances of the same repair racing). Rows are read in ascending seq order. MUST.
- Each row carries the wall-clock time it was written (ms since the Unix epoch, from the host clock).
  The Rust stores it and uses it for event timing on reopen and for per-row cost attribution in a
  browse view. v1 SHOULD write it; nothing in v1 reads it for behaviour.

What a turn writes, in order (send path):

1. If the session has PENDING actions (a previous turn paused on cards and the user typed past
   them): each is resolved `rejected` with the payload in 2.4, then ONE user row is appended holding
   a tool_result for every tool_use id of the LATEST assistant row, each taken from that id's action
   record (rule 1.5).
2. If the latest assistant row (over ALL rows, not just the epoch) has tool_use ids with no
   tool_result in any later row: a user row of tool_results for exactly those ids is inserted at
   `that row's seq + 0.5`.
3. A `system` row `<session-start-hook>{context}</session-start-hook>`, when a SessionStart hook
   returned context (hooks are another file's subject).
4. The user row: attachments first (in request order), then the trimmed message text as one text
   block. An empty send (no text after trimming and no attachment) is refused before anything is
   written.
5. A `system` row `<page-context>{json}</page-context>`, when the send carried page context.
6. Per model call: the assistant row with the reply's content verbatim. A reply with NO content
   writes no row; a reply cut off while still reasoning (reasoning only, stopped by the output
   limit) writes no row either.
7. Per tool round: one action record per tool_use (1.4), then, once none is pending, one user row of
   tool_results (1.5). Guard nudges are `system` rows appended between.

### 1.4 The action ledger

Every tool_use the model issues gets an action record keyed by its tool_use id (globally unique):
`tool`, `input`, `status`, `result` (the string fed back to the model), `result_client` (a JSON value
for a UI card; never enters the model context).

Statuses: `auto` (ran without a card; result present), `pending` (staged behind an approval card, or
waiting for a client-executed result), `confirmed`, `rejected` (a person, a rule, the loop guard or
the output-limit clip said no; result present), `abandoned` (never decided: the host stopped or the
turn was torn down; NOT run).

- Re-recording an id replaces it only while its current status is `pending` or `auto`; a resolved
  action is never downgraded. MUST.
- Resolving sets status, result, result_client, and replaces the input when the person edited it.
  MUST.
- `pending` actions are listed in the order they were first recorded. MUST.
- v1 MUST record `auto` actions too, not only staged ones: a turn that mixes auto calls with a card
  can pause (CLI `--approvals park` exits 3 and a different process resumes it), and the tool_result
  row is assembled from the ledger only once the last card resolves.

### 1.5 Assembling a tool_result row

For a list of tool_use ids, in that order: `result` from the id's action record; `is_error: true`
when the status is `rejected` or `abandoned`, omitted otherwise. An id with no record (or a record
with no result) gets the result string `{"error":"No result recorded for this tool call: the host stopped before it finished. Do not assume it ran; call it again if it is still needed."}`
and `is_error: true`. The block's `content` is that STRING (not an array). MUST.

### 1.6 Usage ledger

After every model call, append one usage record: model, raw `input_tokens`, `output_tokens`,
`cache_read_tokens`, `cache_write_tokens`, `cost_usd` booked for the call, whether the cost is an
estimate, whether the model was unpriced, the selling lane, the seq of the assistant row the call
wrote (absent when it wrote none), the call's duration in ms. MUST.

The Rust keeps two things in step: running counters on the session and a ledger row per call. v1
keeps only the ledger; the counters are derived:

- `tokens_in` = Σ (`input_tokens` + `cache_read_tokens` + `cache_write_tokens`).
- `tokens_out` = Σ `output_tokens`.
- `cost_usd` = Σ `cost_usd`.

Flat-rate (subscription) lanes book `0` per call; the Rust still writes the ledger row (a comment
in `options.rs` says it writes nothing there; the code writes the row with cost 0 — the code wins).
A resumed session's running cost starts at the ledger total, so `usage` events and the
`--max-cost` ceiling continue where the last run stopped. MUST.

### 1.7 Compaction epoch

A compaction (client-side; the compaction file owns WHEN and WHAT) moves the epoch: it records a
boundary `before_seq` and the full replacement summary. Rows with `seq < before_seq` stay in the log
but are no longer sent. A later compaction replaces both (its summary already carries the earlier
one inside it). Last writer wins. MUST.

Provider-side compaction (Anthropic's server compaction blocks) is not an epoch: its blocks ride in
the assistant row verbatim and replay as written.

### 1.8 Rebuilding history for a request

Each model call (every loop iteration, not once per turn) rebuilds the history from the log:

1. Rows with `seq >= before_seq` (all rows when there is no epoch), ascending.
2. Tool-pair sanitising: collect every tool_result block across those rows by tool_use_id (a later
   occurrence overwrites an earlier one); walk the rows; after each assistant row with tool_use
   blocks, emit ONE user message holding the results for its ids in tool_use order (missing ones
   synthesized as in 1.5, `is_error: true`); drop tool_result blocks from every other user/system row
   and skip a row left empty. Idempotent. MUST.
3. When an epoch exists, cap the oversized first unit of the epoch (the anchor) at 76,000 chars
   (the compaction file specifies the cap). MUST.
4. When a summary exists, prepend a user message with one text block holding the summary. MUST.
5. System rows adapted as in 1.3. MUST.

The second run of `--session S "next"` therefore sends the WHOLE current epoch from the store: the
first run's user row, its assistant rows (thinking included, replayed per dialect), tool rounds, and
the new user row.

### 1.9 What resume reads (send on an existing session)

In order: the session (scope-checked); the settings patch, applied and re-read; the per-session lock;
the pending actions; ALL rows (for the unpaired check); the ledger total (seeded cost); then every
iteration reads the current epoch as in 1.8.

A resumed confirm (a card answered) additionally rebuilds turn-scoped counters by scanning the rows
since the last OPERATOR message (a user row that holds no tool_result and has a text block not
starting with `<system-context>`, or only non-text blocks): assistant rows count iterations; system
rows tagged `<output-limit>`, `<stop-hook>`, `<result-contract>`, `<incomplete-reply>` count their
budgets. Those counters are not persisted; they are re-derived from rows. MUST (for the budgets the
loop file names).

### 1.10 Forks

`--fork-from S [--at-seq N] [--session NEW] PROMPT` branches session `S` (in the run's scope) into a
NEW session and runs the prompt on the fork. The source log is never written.

- The fork id is `--session` when given, else a fresh UUID v4. It must not exist in ANY scope. MUST.
- `N` is an integer; rows with `seq <= N` are copied (fractional repair rows included, seqs and row
  times preserved). No `--at-seq` means a full copy. `N < 0` is an error. `--at-seq` without
  `--fork-from` is refused at argument parsing. MUST.
- Copied: settings (model, effort, token_budget, advisor). The epoch (boundary and summary) is copied
  only when `N > before_seq`; at or before it the fork starts with no epoch. NOT copied: usage (the
  fork starts at zero), action records, lock state. MUST.
- The Rust appends ` (fork)` to the first non-empty text block of the first copied user row that
  has one (rows in seq order), so a session list shows "<title> (fork)". This changes what the
  model reads on every later call of the fork. [open] v1 copies verbatim, or reproduces the
  suffix if a fork golden is recorded. [accretion]
- The CLI prints `[forked S @ seq N → new session NEW]` (or `(full copy)` in place of `@ seq N`) on
  stderr unless `--json`. SHOULD.

### 1.11 Parked turns across processes

`--approvals park`: a card the policy leaves for a person stays `pending` in the log; the process
exits 3 printing `{"parked":{"action_id","session_id","tool","description","reason","destructive"}}`.
A later process runs `--session S --confirm-action A --decision approve|deny` (no prompt). It reads
the pending actions from the log, decides `A` with the verdict, the rest by policy, in recorded
order; when the last pending one resolves, the tool_result row is assembled (1.5) and the loop
resumes. A new prompt on that session instead auto-rejects the cards (1.3 step 1). MUST.

### 1.12 Concurrency

The Rust holds a per-session lock in the store (holder token, 300 s TTL refreshed every loop
iteration, fencing: refresh and release act only for the holder; an expired lock can be taken over;
the old holder that loses its lock stops the turn with `Session lock lost to a newer turn — stopping
to keep the history consistent.`). A second send on a busy session fails with `session is busy:
another turn is running`.

v1 MUST refuse a second concurrent turn on one session within its process with that error.
**Decided (operator, 15 Dec 2026): one writer per log, by construction.** A session's log is written
only by the process that holds that session; the host guarantees it (one agent process per session,
or one process owning all of them). v1 writes no lock records and relies on no OS lock: on Zigix
x86, `fcntl` locks are stubs that report success and `O_EXCL` is not in the kernel (`12` §1.9). No
cross-process TTL takeover.

### 1.13 Prompt meter and served windows are not persisted

The Rust's prompt meter (the last exact prompt count, the estimate it carried, the smoothed ratio)
and the probed served-window cache live in process memory, keyed by (session, model) and
(endpoint, model), shared across runs of the loop in ONE process (a confirm resume reuses them), at
most 512 and 256 entries. A new process starts with none. v1 MUST NOT persist them: a resumed CLI
run starts unanchored, exactly like the Rust, or compaction timing diverges from the goldens.

## 2. Wire examples

Every line is one JSON object ending in `\n`. `kind` names the record. Numbers: seq is written as a
JSON number (`1`, `2`, `18.5`); times are integer ms since the Unix epoch.

Header (first line of every log):

```json
{"kind":"session","v":1,"id":"<SESSION_ID>","scope":"cli","model":"glm-5.3","effort":"high","token_budget":null,"advisor":false,"advisor_model":null,"forked_from":null,"at_ms":<TIME_MS>}
```

A fork's header (then its copied rows follow as `message` lines, then a `compaction` line if the
epoch was carried):

```json
{"kind":"session","v":1,"id":"<SESSION_ID>","scope":"cli","model":"glm-5.3","effort":"high","token_budget":null,"advisor":false,"advisor_model":null,"forked_from":{"session":"<SESSION_ID>","at_seq":4},"at_ms":<TIME_MS>}
```

Settings patch (a later `--effort max`; absent fields unchanged, `null` clears):

```json
{"kind":"settings","effort":"max","at_ms":<TIME_MS>}
```

Messages:

```json
{"kind":"message","seq":1,"role":"user","content":[{"type":"text","text":"what does this repo do?"}],"at_ms":<TIME_MS>}
{"kind":"message","seq":2,"role":"assistant","content":[{"type":"thinking","thinking":"Look at the README first.","signature":"sig"},{"type":"text","text":"Reading it."},{"type":"tool_use","id":"call_1","name":"read_file","input":{"path":"README.md"}}],"at_ms":<TIME_MS>}
```

Action records and the tool_result row they produce:

```json
{"kind":"action","id":"call_1","tool":"read_file","input":{"path":"README.md"},"status":"auto","result":"# Repo\nA tool.","result_client":{"path":"README.md","bytes":15},"at_ms":<TIME_MS>}
{"kind":"message","seq":3,"role":"user","content":[{"type":"tool_result","tool_use_id":"call_1","content":"# Repo\nA tool."}],"at_ms":<TIME_MS>}
```

A staged card, then its resolution:

```json
{"kind":"action","id":"call_2","tool":"run_command","input":{"command":"cargo test"},"status":"pending","result":null,"result_client":null,"at_ms":<TIME_MS>}
{"kind":"resolve","id":"call_2","status":"rejected","result":"{\"rejected\":true,\"reason\":\"User continued the conversation without confirming this action.\"}","result_client":{"rejected":true,"reason":"User continued the conversation without confirming this action."},"edited_input":null,"at_ms":<TIME_MS>}
```

The fixed resolution payloads (result string = the compact JSON of result_client):

| Case | status | result_client |
|---|---|---|
| User typed past the card | `rejected` | `{"rejected":true,"reason":"User continued the conversation without confirming this action."}` |
| Person rejected with no reason | `rejected` | `{"rejected":true,"reason":"User rejected this action."}` |
| Person rejected with reason R (trimmed, non-empty) | `rejected` | `{"rejected":true,"reason":"R"}` |
| Abandoned (host stopped) | `abandoned` | `{"error":"This action was never decided: the host stopped, or the turn was torn down, before anyone answered the approval. It was NOT run. Call it again if it is still needed.","abandoned":true,"not_run":true}` |
| Output-limit clip | `rejected` | `{"clipped":true}`, result `Not executed: the response hit the output-token limit before the tool chain could run.` |

A repair row (the process died after the assistant row at seq 18):

```json
{"kind":"message","seq":18.5,"role":"user","content":[{"type":"tool_result","tool_use_id":"call_9","content":"{\"error\":\"No result recorded for this tool call: the host stopped before it finished. Do not assume it ran; call it again if it is still needed.\"}","is_error":true}],"at_ms":<TIME_MS>}
```

Usage, one per model call:

```json
{"kind":"usage","model":"glm-5.3","input_tokens":1840,"output_tokens":212,"cache_read_tokens":0,"cache_write_tokens":0,"cost_usd":0.0021,"estimated":true,"unpriced":false,"lane":"zai","row_seq":2,"duration_ms":4211,"stop_reason":"tool_use","at_ms":<TIME_MS>}
```

Compaction epoch:

```json
{"kind":"compaction","before_seq":14,"summary":"[Original task — still to be completed in full:]\ninspect dump\n[Handoff — written by qwen4:]\ndone","at_ms":<TIME_MS>}
```

## 3. Invariants

- The first line is the header; `v` is 1. A log whose header `v` is greater than the reader's is
  refused, never adopted (the Rust refuses a database stamped with a newer schema the same way).
- Replay is a fold over lines in file order:
  - `settings`: per field, last writer wins.
  - `message`: kept unless its seq is already taken (first writer wins); sorted by seq for reading.
  - `action`: creates the record, or replaces it only while the existing status is `pending` or
    `auto`.
  - `resolve`: sets status, result, result_client; replaces input when `edited_input` is not null.
  - `usage`: summed (1.6).
  - `compaction`: last writer wins.
- After any sequence of appends the rebuilt history (1.8) satisfies: every assistant tool_use is
  immediately followed by one user message carrying exactly its results, in tool_use order.
- An unknown `kind` under a known `v` is a storage error, not skipped: a silently dropped line could
  be a tool result.
- The log is never rewritten in place by v1. Nothing is deleted.
- Session ids, action ids and the scope check are as in 1.1 and 1.4.

### Crash consistency

- Each record is appended with ONE host write of the whole line including its `\n`.
- A final line with no `\n`, or one that does not parse, is a write the process did not finish: the
  reader ignores it, and the writer's next append first writes a `\n` so the fragment stays a line
  of its own. MUST.
- A line that does not parse ANYWHERE ELSE is a storage error; the session does not load. (The Rust
  returns a storage error for a corrupted row rather than skipping it.) MUST.
- The gaps a crash can leave are repaired by the read rules, not by rewriting: a tool_use with no
  result is paired at read time (1.8) and repaired on disk at the next send (1.3 step 2); pending
  cards are auto-rejected at the next send; usage written without its assistant row, or the reverse,
  only skews totals by one call.
- Durability: the Rust commits every write before returning. **Decided (operator, 15 Dec 2026):
  v1 asks the host to make the log durable (fsync) once per turn**: when the turn ends (any `done`)
  and before a parked turn's process exits. A crash mid-turn can lose that turn's records; the read
  rules above repair what is left.

## 4. Numbers

| What | Value |
|---|---|
| First seq | 1 |
| Next seq | floor(max seq) + 1 |
| Repair seq | assistant row's seq + 0.5 |
| Lock TTL (Rust) | 300 s, refreshed every loop iteration |
| Prompt meters kept per process | 512 (session, model) pairs |
| Served-window cache per process | 256 (endpoint, model) pairs |
| Anchor cap on load of a compacted epoch | 76,000 chars |
| Session list title | first non-empty text block among the session's first 3 user rows |
| CLI default scope | `cli` |
| Fork default boundary | full copy (`i64::MAX` in the Rust) |
| Estimate event threshold | 0.10 USD pre-flight |

## 5. Errors

| Condition | Text |
|---|---|
| Empty send | `Message required` |
| Session busy | `session is busy: another turn is running` |
| Id taken in another scope (create) | `session id '<id>' already exists under a different scope` |
| Confirm on unknown id, other session or other scope | `Unknown action` |
| Confirm on a resolved action | `Action already <status>` |
| Fork source missing | `session <id> not found` |
| Fork negative boundary | `fork boundary must be >= 0, got <n>` |
| Fork id taken, same scope | `session <id> already exists in scope <scope> — pick another id` |
| Fork id taken, other scope | `session id '<id>' already exists under a different scope` |
| `--at-seq` not an integer | `--at-seq needs an integer row number, got '<v>'` |
| `--at-seq` alone | `--at-seq needs --fork-from <session-id> to branch` |
| CLI fork failure prefix | `fork failed: <error>` (exit 2) |
| `--confirm-action` on nothing pending | `no staged action '<id>' in session <sid> — it may have expired or been decided already` |
| Lock lost mid-turn (Rust only) | `Session lock lost to a newer turn — stopping to keep the history consistent.` |
| Newer log version | v1's own text naming the version; the run refuses |

## 6. Left out of v1

- **SQL schema, WAL, read pool, schema migrations, `user_version`.** The JSONL header `v` replaces
  them.
- **Lock rows in the record** (`busy_until_ms`, `lock_holder`, TTL takeover). Host exclusive open
  instead. [open]
- **Separate running counters** (`tokens_in`/`tokens_out` on the session). Derived from usage lines.
- **Memory files** (`memory` tool store, per scope). Not a session fact; the memory tool is not in
  v1's lean set.
- **Skills** (`write_skill`/`read_skill`, the system prompt's `## Skills` listing). With no skills
  the Rust's CLI sends no skills section, which is v1's only state.
- **Audit log** (actor, tool, args digest, verdict per call). Nothing in the CLI path reads it.
- **Rewind and undo-rewind** (soft truncate into checkpoints, `rc-<uuid>` ids, counters reset to 0).
  TUI feature.
- **Verbatim branch** (`branch_session`, exclusive fractional bound). FFI/ADK feature.
- **Delete messages / delete session.** ADK console feature; an append-only log is deleted whole by
  the host.
- **Agent bus** (inter-pane messages). TUI feature.
- **Timeline with per-row cost attribution.** Browse surface; row times are kept so it can be added.
- **Session listing** (`list_sessions` with titles). A host can list logs; the title rule is in 4.
- **Seed a session from authored turns** (`seed_session`). Prompt-lab feature.
- **Parked background jobs** (`pending` rows carrying a `job` marker, `complete_job`). In-process
  host feature.
- **Per-process session memory** (SessionStart fired once per session per process; Chronos stampers;
  idle sweep every ≤60 s). Process state, not record.
- **Interaction `detail` extras** (advisor calls, server_tool_use, ttft, prefill/gen stats, reasoning
  tokens). Only `estimated`, `unpriced`, `lane`, `row_seq`, `stop_reason` are kept.
- **File permission hardening** (dir 0700, file 0600, narrowing on open). The host's job
  ([OS: POSIX]); `12-host-interface.md` asks for it.

## 7. Sources (reviewer only)

- Records and trait: `crates/agent-core/src/storage.rs:27-53` (`SessionRecord`), `:78-85`
  (`SessionPatch`), `:94-128` (`ActionStatus`), `:134-146` (`ActionRecord`), `:170-182`
  (`InteractionRecord`), `:389-446` (fork/branch contract), `:543-569` (cost seed, ledger rows,
  message times).
- SQLite semantics: `crates/agent-store-sqlite/src/lib.rs:49` (`SCHEMA_VERSION` 3), `:55-161`
  (schema), `:425-560` (`branch`: scope check, `<=` vs `<`, ` (fork)` suffix, epoch carry, zeroed
  counters), `:733-781` (list titles, first 3 user rows), `:783-818` (create OR IGNORE), `:894-962`
  (lock CAS, fencing), `:991-1017` (`floor(max)+1`), `:1019-1043` (repair OR IGNORE), `:1572-1611`
  (no downgrade of resolved), `:1613-1650` (resolve, edited input), `:1667-1684` (pending order),
  `:1940-1985` (ledger, cost sum), `:337-350` (newer schema refused). Ledger written on flat-rate
  lanes: `crates/agent-core/src/agent_loop.rs:2269-2352` vs the stale comment at
  `crates/agent-core/src/options.rs:57-63`.
- Block shapes: `crates/agent-core/src/types.rs:68-274`, `Usage::total_input` `:383-385`.
- History rebuild: `crates/agent-core/src/history.rs:22-117` (missing-result text, sanitiser,
  epoch load, summary prepend), `:154-180` (unpaired check); anchor cap
  `crates/agent-core/src/compaction.rs:103`, `:1453`.
- Turn writes: `crates/agent-core/src/agent.rs:545-611` (`send`, lock), `:666-752` (dangling reject
  payload, unpaired repair, hook row, user row, page context), `:745-749` (cost seed), `:834-883`
  (abandoned payload, `ABANDONED_REASON` `:131`), `:886-958` (confirm checks), `:1128-1150`
  (reject payload), `:1506-1556` (get-or-create, scope collision), `:1882-1896` (patch),
  `:1940-1951` (initial effort).
- Loop writes: `crates/agent-core/src/agent_loop.rs:2240-2256` (assistant row, empty and
  reasoning-only cut-off skipped), `:2269-2352` (usage + ledger row with `row_seq`), `:2523-2560`
  (clip rejection), `:3170-3215` (pending staging), `:3549-3593` (`append_tool_results`),
  `:1004-1100` (`reconstruct_turn_state`), `:404-435` (system-row adaptation), `:1398-1399` and
  `crates/agent-core/src/compaction.rs:1015-1045` (in-memory meters, 512),
  `crates/agent-core/src/served_window.rs:44-76` (256). Operator-message rule:
  `crates/agent-core/src/todo_guard.rs:204-243`.
- Compaction epoch: `crates/agent-core/src/agent_loop.rs:3740-3754`,
  `crates/agent-core/src/compaction.rs:1-20`.
- CLI: `crates/agent-cli/src/lib.rs:793-828` (`--db`, default path, `none`), `:861-869` (fork id and
  default boundary), `:2070-2085` (fork before the turn, stderr line), `:2250-2280` (resume from
  pending), `:2297-2320` (send carries only session, message, effort; usage baseline seeded),
  `:2556-2595` (parked JSON, exit 3), `:2952` (resume hint); `--at-seq` parsing `:570-575`,
  `:639-641`.
- Lock error text: `crates/agent-core/src/error.rs:45`; `UNATTRIBUTED_REJECTION`
  `crates/agent-core/src/tiers.rs:26`.
- Session memory (not persisted): `crates/agent-core/src/session_memory.rs:1-126`.
