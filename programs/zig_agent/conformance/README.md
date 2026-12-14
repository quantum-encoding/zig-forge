# zig_agent conformance goldens

Recorded behaviour of the Rust agent (`rust_agent`), for the Zig runtime to be held to. Each
scenario directory says what a scripted provider answered, what the agent sent it, and what the
agent reported. A replayer that knows nothing else can serve the same responses to another
implementation and compare what comes back. Under zig-forge's promotion rules (`CLAUDE.md`,
"External anchors") these are the anchors `zig_agent` is promoted against: inputs and expected
outputs come from another implementation, not from the Zig author.

## What was recorded, with what

| piece | identity |
|---|---|
| `rust-agent` CLI (CLI and quantum/Gemini scenarios) | `rust_agent` commit `85c70e1f`, release build, sha256 `2f371f969b9332a0dfb06bc898eaa2277b142d59e0c4209241a535a3f511cb64`, `--features managed`. agent-core, agent-sdk and agent-cli are identical at `85c70e1f` and `3ff2cfd4` (the commit the spec was read at). |
| `agent-launcher` (the `adk_*` scenarios) | built from `3ff2cfd4` (debug), sha256 `c6588eafbd9635f40d824959c13407e61f75d9a26519e769af1844286f28a04a`; siblings blueprint-core `9c0bab4`, baton `58ec06d9`, qe-git `e8f819e` |
| `libagent_ffi.a` (the `ffi_*` scenarios) | built from `3ff2cfd4` (debug), sha256 `7f61dd838bae31ca51a8d4ff2679750fdec1e329d360c28b9288c0990bc68905`, linked into `harness/ffi_driver.c` |
| platform | macOS 27.2 arm64, 14 Dec 2026 |

## Layout

```
conformance/
  harness/
    fake_provider.py     scripted provider: serves script.json, records every exchange
    run_scenario.py      runs one scenario against a binary, masks, writes the goldens
    build_scenarios.py   the source of every scenario.json / script.json / fixture
    ffi_driver.c         drives an agent through the C ABI (agent_ffi.h)
    record_all.sh        rebuild and re-record everything
  scenarios/<name>/
    scenario.json        how to run the agent (inputs; see "Drivers")
    script.json          what the provider answers (inputs; see "The script")
    fixtures/            files copied into the empty working directory before the run
    baton-home/          files copied into the pinned config home (Gemini/Vertex only)
    exchanges/
      NNN.request.json   request NNN as received: method, path (with query), headers (masked),
                         body parsed as JSON (`body_json`) or text (`body_text`), `served_by`
      NNN.request.body   the request body's exact bytes (masked)
      NNN.response.json  response NNN exactly as sent (see "Serving a response")
    events.jsonl         the agent's event stream (`--events`, or the FFI callback), masked
    events.N.jsonl       the same, per run, when the scenario has several runs
    result.json          the CLI's `--json` stdout (single line, masked)
    stdout.txt           non-JSON stdout (the FFI driver's `rc <step> <verb> <code>` lines)
    stderr.txt           the agent's stderr (masked; informational, never compared)
    adk-run.sse          launcher scenarios: the raw `POST /api/run_sse` body
    adk-trace.json       launcher scenarios: `GET /api/debug/trace/session/<id>`
    adk-session.json     launcher scenarios: `GET /api/apps/conf/users/u1/sessions/<id>`
    run.json             exit codes, argv or FFI plan, environment (masked), binary sha256
```

`NNN` counts every request the provider received in arrival order, side requests included.

## The script

`script.json`:

```json
{"main": {"method": "POST", "path": "/v1/chat/completions"},
 "side": [{"match": {"method": "GET", "path": "/api/ps"}, "response": RESPONSE}, …],
 "responses": [RESPONSE, …]}
```

- **main**: the model-call route. Matchers: `method`, and one of `path` (exact, query ignored),
  `path_prefix`, `path_contains`. The *k*-th request matching it gets `responses[k]`.
- **side**: answered any number of times, at any point, checked **before** main. These are the
  Rust's probes (Ollama `/api/show` and `/api/ps`, the served-window probes `/v1/models` and
  `/props`, the Vertex metadata token). An implementation that never sends them still conforms.
- A request matching nothing gets `404 Not Found`, body `fake provider: no rule for this request`;
  a main request past the end of `responses` gets `500 Internal Server Error`, body
  `fake provider: script exhausted`. `run.json` `unanswered_requests` counts both (0 in every
  golden).

## Serving a response

`NNN.response.json` is exactly what was sent:

```json
{"seq": 6, "status": 200, "reason": "OK",
 "headers": [["content-type", "text/event-stream"]],
 "chunks": [{"after_ms": 0, "text": "data: {…}\n\n"}, {"after_ms": 100, "hold": true}],
 "aborted": true}
```

Serve it as HTTP/1.1:

1. Status line `HTTP/1.1 <status> <reason>`, the listed headers in order, then
   `transfer-encoding: chunked`, then a blank line. No other header is sent.
2. For each chunk in order: wait `after_ms` milliseconds, then write `text` (UTF-8) as **one**
   HTTP chunk (`<hex length>\r\n<bytes>\r\n`) and flush. The split matters: the scenarios check that
   the agent's output does not depend on it, and a replayer must reproduce it.
3. A chunk `{"hold": true}`: write nothing more; keep the connection open until the client closes
   it (cancel scenarios).
4. Then the terminating `0\r\n\r\n`, unless `aborted` is true: then close the connection without
   it.
5. Keep-alive is allowed; the client may reuse the connection.

A replayer serves a recorded scenario by reading `script.json` (or, equivalently, the
`*.response.json` files: side responses are the ones whose request has `served_by: "side"`; main
responses are the `served_by: "main#k"` ones, in `k` order).

## Drivers

`scenario.json` describes one or more **runs** (`"runs": [...]`, or the top level is the single
run). Placeholders: `{PORT}` the provider's port, `{WORKDIR}` the working directory (fixtures copied
in, otherwise empty, outside any directory holding `BATON.md`/`AGENTS.md`/`CLAUDE.md`/`QWEN.md`),
`{HOME}`, `{BATON_HOME}`, `{EVENTS}` the run's events file, `{SESSION_ID}` and `{ACTION_ID}` the
session and the parked/staged action of the previous run.

- **CLI runs** (`"args": [...]`): the Rust CLI's argv, run with cwd `{WORKDIR}` and only the
  environment in `run.json` (plus `env` from `scenario.json`). A Zig CLI host takes the same
  flags it supports; the flags used are `--base-url`, `--api-format openai`, `--model`, `--db`,
  `--events`, `--json`, `--tools`, `--deny`, `--approvals park`, `--no-verify`, `--session`,
  `--confirm-action`, `--decision`, `--max-iterations`, `--max-cost`, `--context-window`,
  `--max-output-tokens`. The quantum scenarios select the gateway with `AI_PROVIDER=quantum`,
  `QUANTUM_API_KEY`, `QUANTUM_BASE_URL`; the Gemini ones with the Vertex variables (see the
  scenario's `env`; v1 replaces this with its own Gemini lane, `spec/05-dialects.md` §3.1).
  The `--deny` list on tool scenarios removes every builtin v1 does not build, so the request's
  `tools` array holds exactly the v1 set.
- **FFI runs** (`"ffi": {"config", "plan"}`): `ffi_driver CONFIG PLAN EVENTS TRIGGERS` against the
  implementation's C ABI (`agent_create/send/confirm/steer/cancel/destroy`, `agent_ffi.h`). Plan
  steps: `send JSON`, `confirm JSON`, `steer TEXT`, `steer_on SUB TEXT`, `cancel_on SUB`. `*_on`
  waits until the provider's trigger log has a line containing `SUB` (`_` matches a space):
  `request <seq> <served_by> <path>`, `chunk <seq> <i>`, `hold <seq> <i>`, `closed <seq>`. So
  `steer_on main#1 …` fires when the first model call arrives and `cancel_on hold_` when the
  provider starts holding the stream.
- **Launcher runs** (`"launcher": {...}`): agent-launcher serves one profile on the `splash`
  provider, which is fixed at `http://127.0.0.1:8000/v1`, so these scenarios pin the provider to
  port 8000 (`provider_port`). The driver creates a session, posts `run_sse`, then reads the trace
  and the stored session. A Zig host that serves ADK must answer the same routes
  (`spec/02-adk-traces.md` §1.8); a Zig runtime without an HTTP host checks its ADK translator by
  feeding the scenario's model exchanges through it and comparing with `adk-*.json/sse`.

Every recording runs with `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` set to a dead loopback port and
`NO_PROXY=127.0.0.1,localhost`, so nothing can leave the machine.

## Masks

Applied to the text of every golden file, in this order: exchanges in file-name order
(`001.request.body`, `001.request.json`, `001.response.json`, `002…`), then per run its events,
its stdout/result, its saved ADK files, its stderr. Numbered placeholders count first appearances
across that whole sequence, so a value that recurs (a session id echoed in a later run) keeps its
number. To compare, mask the candidate's outputs with the same rules in the same order.

| placeholder | replaces |
|---|---|
| `<UUID_n>` | any lowercase hyphenated UUID |
| `xmltool_<NONCE_n>_` | the 20-hex nonce of a recovered XML tool-call id |
| `"<MS>"` | the number after `duration_ms`, `ttft_ms`, `quiet_ms`, `elapsed_ms`, `latency_ms`, `prefill_ms`, `gen_ms`, `wall_ms`, `started_at_ms`, `ended_at_ms`, `ts_ms`, `time_ms`, `durationMs`, `ttftMs` (the quotes make it a JSON string) |
| `"<TS_SECS>"` | the number after `timestamp`, `lastUpdateTime`, `last_update_time`, `create_time`, `update_time` |
| `"<TS_NS>"` | the number after `start_time`, `end_time` |
| `<SPAN_ID_n>`, `<TRACE_ID_n>` | 16-hex `span_id`/`parent_span_id`, 32-hex `trace_id` |
| `<TS>` | an RFC 3339 timestamp |
| `127.0.0.1:<PORT>` | any loopback address with a port |
| `turn=<TURN>` | an 8-hex turn tag in log lines |
| `<WORKDIR>`, `<HOME>`, `<BATON_HOME>`, `<ROOT>`, `<RAW>` | the run's directories (also their `/private` real paths) |
| `Bearer <KEY>`, `<KEY>` | `authorization`, `x-api-key`, `x-goog-api-key`, `api-key` header values; any env var whose name contains KEY or TOKEN in `run.json` |
| `<UUID>` | the `idempotency-key` header (fresh per send) |

## What a conforming implementation must match

1. **Model requests** (`served_by: main#k`): same count and order. Bodies compared as JSON values
   (key order free), except:
   - `tools`: the same tool names in the same order with identical `parameters` /
     `input_schema` / `parametersJsonSchema`; descriptions are compared against `spec/11-builtins.md`
     §2.1, not byte-for-byte here.
   - The Gemini URL and auth header differ by design (`spec/05-dialects.md` §3.1).
   Headers: `content-type`, the auth header's presence, and for quantum `accept` and
   `idempotency-key` presence. Side requests are not compared.
2. **Events**: line for line, byte for byte after masking, with these normalisations applied to
   both sides first:
   - drop `generating` lines (wall-clock beats; none occur in the goldens, but a slow machine adds
     them);
   - drop `tool_input_progress` lines except the last one per call id (the rest are throttled by
     wall time, `spec/01-events.md` §5);
   - collapse a `tool_start` that repeats the previous `tool_start` of the same id (a Rust quirk on
     the quantum wire, `spec/04-streaming.md` §6);
   - replace the integers in `compaction.tokens_before/tokens_after` and
     `tool_results_cleared.tokens_before/tokens_after` with `0` (they are the engine's estimates,
     not server counts; `spec/08-compaction.md`).
3. **CLI hosts**: exit codes and `result.json` (byte for byte after masking); a parked run's
   `{"parked":{…}}` included.
4. **FFI hosts**: the `rc` lines in `stdout.txt` (return codes of `agent_send`/`agent_confirm`).
5. **ADK hosts**: `adk-run.sse`, `adk-trace.json`, `adk-session.json` byte for byte after masking.
6. `stderr.txt` is never compared.

## Input-shape adapter (`run_command`)

The Rust's `run_command` takes one string (`{"command": "…"}`); v1's takes `argv` or `pipeline`
(`spec/11-builtins.md` §1.11, decided). Every `run_command` call in the goldens has an exact v1
equivalent:

| scenario | call id | Rust input (`command`) | v1 input |
|---|---|---|---|
| `builtins_tour` | `call_09` | `echo hello \| tr a-z A-Z` | `{"pipeline":[["echo","hello"],["tr","a-z","A-Z"]]}` |
| `builtins_tour` | `call_10` | `cat missing.txt` | `{"argv":["cat","missing.txt"]}` |
| `builtins_tour` | `call_11` | `sleep 1` | `{"argv":["sleep","1"]}` |
| `builtins_tour` | `call_12` | `cat docs/a.md` | `{"argv":["cat","docs/a.md"]}` |
| `approval_allow`, `approval_deny` | `call_r` | `python3 -c 'print(1)'` | `{"argv":["python3","-c","print(1)"]}` |
| `tier_change_mid_turn` | `call_a` / `call_b` | `python3 -c 'print(1)'` / `python3 -c 'print(2)'` | `{"argv":["python3","-c","print(1)"]}` / `…print(2)…` |
| `approval_tier_auto` | `call_r` | `mkdir out` | `{"argv":["mkdir","out"]}` |

A replayer serving a v1 implementation:

1. **Serves** each of these calls with the v1 input as the call's arguments (one `arguments`
   fragment holding the compact JSON), in place of the recorded `{"command":…}` fragments.
2. **Compares** the candidate's later requests with the table applied in reverse: the replayed
   assistant `tool_calls[].function.arguments` for these ids must be the v1 input.
3. **Compares events** with these ids' `tool_executing.input` and `action_staged.input` read through
   the table, and drops their `tool_input_progress` lines (the argument length differs).
4. Expects everything else **unchanged**: the tool result text (`exit 0\nHELLO\n`, …), the
   `for_client` payload (whose `command` is the display string of `spec/11` §1.11, the same text
   as recorded), the `action_staged.description`, the guard's reasons.
5. Compares the `tools` array's `run_command` entry against `spec/11` §1.11, not the recording.

## Known divergences (v1 deliberately differs from a golden)

| scenario | what | recorded (Rust) | v1 expects |
|---|---|---|---|
| `quantum_plain_text` | the `usage` line: the stream's `reasoning_tokens` belongs in output (`spec/09`, verified against the gateway) | `"tokens_out":3`, `call.output_tokens 3`, `reasoning_tokens 4` | `"tokens_out":7`, `call.output_tokens 7`, `reasoning_tokens 4`; costs unchanged |
| `builtins_tour` `call_11` | the off-allowlist refusal names the Rust's config file (`[agent.exec] extra_allow` in `$BATON_HOME/config.toml`), which v1 does not have | the full Rust sentence | the same text up to the first ` — `: `run_command: command not in allowlist: sleep` |
| any `tool_calls` scenario | the background tools are not offered (`spec/11` §1.12) | the goldens already deny them | — |

## Scenarios

| scenario | wire / driver | covers |
|---|---|---|
| `plain_text` | openai, CLI | one prompt, two text deltas, usage on the final chunk |
| `thinking` | openai, CLI | `reasoning_content` → `thinking`, `reasoning_tokens` |
| `tool_call_one` | openai, CLI | one `read_file` round; argument fragments; cumulative usage |
| `tool_calls_parallel` | openai, CLI | two calls in one message; results in call order |
| `xml_tool_recovery` | openai, CLI | `<invoke>` in text → `xmltool_<nonce>_0`, replayed beside the text |
| `tool_error` | openai, CLI | a missing file; an unknown tool name with the near-miss hint |
| `builtins_tour` | openai, CLI `--tools yolo` | write, edit hit/miss, glob, grep, list_dir, read window, read outside the workdir, `run_command` pipe, failing command, off-allowlist program, plain read |
| `max_tokens` | openai, CLI | `finish_reason: length` → `done max_tokens`, exit 1 |
| `max_iterations` | openai, CLI | `--max-iterations 2`, `tool_choice:"none"` on the last request |
| `budget` | openai, CLI | `--max-cost` on a priced model → `error` + `done budget` |
| `estimate` | openai, CLI | a 40,000-char prompt on `gpt-6-astra` → `estimate` event |
| `usage_cache` | openai, CLI | cache read + cache write on `deepseek-chat`, estimated cost |
| `provider_retry` | openai, CLI | 429 then 503 with `Retry-After: 0` → two `retry` events |
| `provider_error` | openai, CLI | non-retryable 400 → `error` + `done error` |
| `approval_allow` / `approval_deny` | openai, CLI `--tools rw --approvals park` | a call the guard holds for approval parks (exit 3); a second process decides it |
| `approval_tier_auto` | openai, CLI `--tools rw` | a guard-allowed write is staged and confirmed by the host in the same run |
| `tier_change_mid_turn` | openai, CLI | parked under `rw`, resumed under `yolo`: the next risky call runs inline |
| `session_resume` | openai, CLI | `--session` replays the stored history |
| `compaction_tier1` | openai, CLI | `tool_results_cleared` (tier 1) |
| `compaction_tier2` | openai, CLI | the handoff summary call and `compaction{handoff:true}` (tier 2) |
| `context_overflow_compaction` | openai, CLI | a 400 naming the real window → forced compaction and re-send |
| `context_exceeded` | openai, CLI | `/v1/models` reports a smaller window (`context_window` event) → `done context_exceeded` |
| `quantum_plain_text` | quantum, CLI | gateway events, provider-reported cost (`cost_ticks`) |
| `quantum_tool_call` | quantum, CLI | the tool triplet + atomic `tool_use` with a thought signature, replayed |
| `quantum_stream_error` | quantum, CLI | in-stream `rate_limit` → `retry stream_replay` → success |
| `gemini_plain_text` | generate_content, CLI (Vertex) | thought part, cumulative `usageMetadata` |
| `gemini_tool_call` | generate_content, CLI (Vertex) | whole `functionCall` part, `functionResponse` replay, signature |
| `ffi_client_tool` | openai, FFI | a host-executed tool: `client_tool`, result posted with `agent_confirm` |
| `ffi_approval_allow` / `ffi_approval_deny` | openai, FFI | a confirm-class host tool: `action_staged`, confirm / reject |
| `ffi_steer_queued` | openai, FFI | `agent_steer` before `agent_send` → `steered` first |
| `ffi_steer_mid_turn` | openai, FFI | `agent_steer` during the first model call → lands before the next call |
| `ffi_cancel` | openai, FFI | `agent_cancel` while the stream is held → `error Cancelled.` + `done error`, rc 4 |
| `adk_plain_text` / `adk_tool_call` / `adk_error` | openai, launcher | ADK events, spans, stored session |

Scenarios that run real programs need a POSIX userland on the machine under test:
`builtins_tour` (`echo`, `tr`, `cat`, `ls`), `approval_*` and `tier_change_mid_turn` (`python3`),
`approval_tier_auto` (`mkdir`). Their outputs (`exit 0\nHELLO\n`,
`cat: missing.txt: No such file or directory`) are the same with BSD and GNU tools; on Zigix they
need those programs installed, or are skipped with a note.

## Not recorded, and why

- **Cancel and steer through the CLI**: `rust-agent` has neither (no signal handler, no steer
  input); SIGINT kills it mid-write. Both are recorded through the FFI instead.
- **ADK from the CLI**: the CLI emits no ADK; the launcher scenarios cover it.
- **Interactions-API Gemini, Anthropic, OpenAI Responses**: out of v1.
- **Timing-dependent events** (`generating`, throttled `tool_input_progress`): normalised away above.

## Recording again

```
harness/record_all.sh RUST_AGENT FFI_DRIVER AGENT_LAUNCHER [SCENARIO …]
```

Needs Python 3, port 8000 free, and the three binaries above. Build the launcher and the FFI
library from a `git archive` of `rust_agent` (never inside the checkout) with
`CARGO_TARGET_DIR=<elsewhere> cargo build --offline --locked -p agent-launcher -p agent-ffi`, the
sibling repos (`siblings.lock`) next to the extracted tree, and link the driver with
`clang -I <rust_agent>/crates/agent-ffi/include -o ffi_driver harness/ffi_driver.c libagent_ffi.a -framework Security -framework CoreFoundation -framework SystemConfiguration -liconv -lresolv -lc++ -lsqlite3`.
Two consecutive recordings produce identical files (checked when these goldens were made); the
previous recording goes to the system trash.
