# zig_agent spec (clean-room, reader side)

What `rust_agent` does, written down so a builder can write a pure-Zig agent runtime without
opening the Rust. The spec is a filter: what is not in it does not get built. Each area file says
what v1 MUST/SHOULD build and lists what it leaves out; `00-conventions.md` defines the words and
markers. The recorded behaviour the Zig runtime is held to is in `../conformance/`.

## What was read

- `rust_agent` at **`3ff2cfd4`** (HEAD of `~/work/baton_group/rust_agent`, clean). agent-core,
  agent-sdk, agent-cli and model-pricing are identical at `85c70e1f`, the commit of the release
  binary the CLI goldens were recorded with (the diff `85c70e1f..3ff2cfd4` touches only agent-tui,
  docs and scripts).
- Not the installed `/usr/local/bin/rust-agent` (`3d879d5c`): it predates `--base-url`
  (`c8538a23`) and the compaction changes after it, so it cannot be pointed at a fake provider by
  URL. The launcher and FFI goldens come from builds of `3ff2cfd4` (`../conformance/README.md`).
- quantum-sdk-rs at `9b5b1aa` (the gateway wire lives there), AI Conductor's
  `RustAgentEvent.swift` at `435a5a1d`, defense-node's `web/src/lib/calls.ts` and `adk.ts`.
- Nothing in `rust_agent` was changed; builds ran from a `git archive` copy with a separate target
  directory.

## Scope of v1 and where each area is

| area | file | Rust it came from (for the reviewer) |
|---|---|---|
| conventions | `00-conventions.md` | |
| 1. events | `01-events.md` | `agent-core/src/events.rs`, `agent_loop.rs` (StreamWatch, retries), `agent.rs` (estimate), AI Conductor `RustAgentEvent.swift` |
| 2. ADK envelope, per-call records, spans | `02-adk-traces.md` | `agent-sdk/src/adk.rs`, `adk/trace.rs`, `launcher.rs`; defense-node `calls.ts`, `adk.ts` |
| 3. the loop | `03-loop.md` | `agent_loop.rs`, `driver.rs`, `agent.rs`, `options.rs`, `ending_guard.rs`, `todo_guard.rs`, `verify.rs`, `submit_result.rs`, `jobs.rs`, `agent-sdk/src/headless.rs`, `agent-cli/src/lib.rs` |
| 4. streaming | `04-streaming.md` | `stream.rs`, `xml_tool_calls.rs`, `client.rs`, `agent_loop.rs` (establish/stream retries) |
| 5. dialects | `05-dialects.md` | `dialects/{mod,openai_chat,quantum,generate_content}.rs`, `vertex.rs`, `driver.rs` (`ApiFormat`), quantum-sdk `chat.rs`, `client.rs`, `error.rs`, `provider-catalog` |
| 6. tools | `06-tools.md` | `tools.rs`, `schema.rs`, `agent.rs` (confirm door), `agent-ffi/src/lib.rs` (client tools) |
| 7. permissions, approvals, guard | `07-permissions.md` | `permissions.rs`, `guard.rs`, `tiers.rs`, `access.rs`, `protected.rs`, `deny_record.rs`, `agent.rs`, `agent-cli` |
| 8. compaction and context | `08-compaction.md` | `compaction.rs`, `served_window.rs`, `carryover.rs`, `history.rs`, `options.rs`, `builtins/context_status.rs` |
| 9. usage and cost | `09-usage-cost.md` | `model-pricing`, `token-usage`, `backend.rs` (`call_cost_usd`), `agent_loop.rs` (Usage), dialect usage parsers |
| 10. session record | `10-session.md` | `storage.rs`, `agent-store-sqlite`, `history.rs`, `types.rs`, `session_memory.rs`, `agent.rs` |
| 11. builtin tools | `11-builtins.md` | `builtins/{mod,files,search,exec,background,leftovers}.rs`, `background.rs`, `jobs.rs`, `sandbox.rs` |
| host interface, environment | `12-host-interface.md` | `config_home.rs`, `settings.rs`, `options.rs`, `context_files.rs`, `system.rs`, every `env::var` in agent-core/agent-cli/agent-sdk headless |

Added to the brief's eleven areas, because a turn cannot be reproduced without them:

- **The C ABI host seam** (`06` §1.6, `12`): `agent_create/send/confirm/steer/cancel` and the event
  callback. AI Conductor embeds the runtime this way, and it is the only way the Rust exposes
  steer and cancel, so those goldens go through it.
- **Context files into the system prompt** (`12` §1.6): `BATON.md`/`AGENTS.md`/`CLAUDE.md`/`QWEN.md`
  from the workdir up (8,192 bytes each, 24,576 total). Request bodies depend on it; with none
  found the Rust sends no system message at all.
- **The loop guard and the ending guard** (`03` §1.7-1.8): they change how many requests a turn
  makes, so the goldens depend on them.
- **The action ledger** (`10`): a parked turn is resumed by a different process; the ledger is
  what makes that work.
- **Byte-level JSON rules** (`01` §2): float spelling and string escaping, measured on the Rust's
  serializer, because the goldens compare bytes.

## The four things the Zig runtime cannot take from its host

- **Shell** (`11` §1.10-1.12). The Rust `run_command` takes **one string**: a tokenizer splits it,
  `|`, `&&`, `||`, `;` run natively against a 51-name allowlist, `2>&1` / `2>/dev/null` are lifted,
  and only `--shell` runs `bash -c`. **Decided:** v1 takes `argv` or `pipeline` (string arrays),
  never a string, and runs no shell; a timed-out command is killed at its deadline. The goldens'
  string calls map one-to-one onto the argv form (`../conformance/README.md`, "Input-shape
  adapter").
- **Cancel and steer** (`03` §1.6, §1.13). Observable contract only: cancel ends the turn with
  `error {"message":"Cancelled."}` + `done {"reason":"error"}` (FFI return code 4), persists
  nothing of the partial reply, keeps text already emitted, leaves cards pending (auto-rejected on
  the next send). Steer queues text that lands only at the top of the next iteration as its own
  user message plus a `steered` event. v1 polls a host-set cancel flag at every read deadline (at
  most 2 s), between stream events, between tools and at each iteration; it never relies on a
  signal interrupting a read. Goldens: `ffi_cancel`, `ffi_steer_queued`, `ffi_steer_mid_turn`.
  The CLI has neither (no signal handler, no steer input).
- **Concurrency** (`03` §1.5, `04`). Nothing needs real parallelism except wall-clock time on slow
  parallel-safe tools. v1 runs every tool call sequentially in message order, which is one of the
  orders the Rust produces and exactly what its goldens show; results always go back in call order.
  The `generating` heartbeat and cancel polling need a read with a deadline, not a second thread.
  The steer queue and cancel flag are the only state another host thread may touch.
- **Environment** (`12`). Every variable, file and directory the Rust reads or writes, with
  precedence, and the capability list a host provides instead (config values, secret by name,
  session log, wall and monotonic clocks, randomness, HTTP, event sink, log, workdir, fs, spawn).
  The runtime reads no environment, no `$HOME`, no clock of its own.

## Where the Rust looks like accretion rather than design

Each is marked `[accretion]` in its file; v1 copies only what a golden pins.

1. **Three token estimators side by side**, ×4 for slicing, ÷3.8 for the meter, ÷4 for pre-flight,
   plus a meter that learns a ratio and a 3-iteration runway rule (`08`). (The HEAD compaction
   defaults, the soft trigger and the wide-window damping are not on this list: the operator
   confirmed them as a deliberate fix, 15 Dec 2026.)
2. **One iteration counter for everything**: model calls, stream retries, ending-guard nudges and
   interjects all spend `--max-iterations` (`03`).
3. **Four result shapes for "did not run"** and three spellings of a decision
   (`confirm`/`confirmed`/`approve`) (`07`).
4. **`run_command` layers**: stderr-redirect lifting, a `timeout` over 3,600 read as milliseconds, a
   timed-out foreground command handed to the background pool, a `/proc` tag sweep and a cgroup
   OOM note on Linux, two different post-exit drain rules (15 s and 250 ms) (`11`).
5. **Probes everywhere**: window probes on every OpenAI-chat base URL after responses, hosted ones
   included, beside an Ollama `/api/show` probe and an `/api/ps` memory probe (`05`, `08`).
6. **Usage arithmetic that disagrees across wires**: OpenAI-chat adds `cache_creation_input_tokens`
   on top of `prompt_tokens`; the quantum wire drops `cache_write_tokens` and does not add
   `reasoning_tokens`; long-context price bands are computed and never applied; the cache-write
   fallback is 1.25× input in one path and 1.0× in another (`09`).
7. **Retry noise**: `events.rs` documents 2 retry phases, the loop emits 7; a stream replay does not
   retract text already emitted, so the reply appears twice; the quantum wire restarts a tool block
   and emits a second `tool_start` (`01`, `04`).
8. **English-regex guards**: the todo guard and a reasoning-loop watcher calibrated on one model
   (`03`, left out).
9. **ADK shaping by string match**: only the retry phases `stream_replay` and `reasoning_loop` clear
    buffered text; empty "carrier" events; live and stored `functionResponse` differ (`02`).
10. **Stale comments** in several modules contradict the code (subscription lanes write ledger rows;
    the "fleet's shared price table" was replaced; stderr is not interleaved). The spec follows the
    code everywhere and says so where they differ.

Defects found while reading (filed in the fleet ledger against rust_agent; v1 does not copy them):

- **Resume tag mismatch** (`03`): resuming looks for `incomplete-reply` while the ending guard writes
  `reply-incomplete`.
- **Verify exit code** (`03`): a failed verify bounce still exits 1, against its own comment.
- **Quantum token accounting** (`09`): output omits the stream's `reasoning_tokens` and cache writes
  are dropped (filed; the conformance README lists the corrected expectation).
- **Budget message** prints the ceiling to 2 decimals (`$0.0003 of $0.00`, golden `budget`).

## Decided with the operator (15 Dec 2026)

| question | decision | where |
|---|---|---|
| compaction defaults | HEAD (`ebba67ce`): 44,000 / 32,000 / keep 20,000 / summary 24,000, the 84% soft trigger and wide-window damping; a deliberate fix so compaction fires before a long reply can trip the window | `08` §1.4, §1.15 |
| Quantum gateway | stays, as a provider like any other: a base URL and a key | `05` §2 |
| Quantum usage | pinned to the gateway source: `input_tokens` is non-cached and includes cache writes, `cached_tokens` is disjoint, `cache_write_tokens` is a subset of input, stream output excludes reasoning; v1 counts output as `output_tokens + reasoning_tokens` | `09` |
| bus (NATS) transport | an implementation of the host's `http` capability, kept in a private repo beside the bus contract, not in the public first cut; prefer a small purpose-built transport over the two open-source clients | `05` §2.4 |
| shell | `run_command` takes `argv` or `pipeline`, never a string; no shell, no operator parsing; a stage whose first item contains whitespace is refused with a hint | `11` §1.11 |
| Gemini lane | generateContent / streamGenerateContent on the public API with `x-goog-api-key` | `05` §3.1 |
| background jobs | no pool in v1; a timed-out command is killed at its deadline | `11` §1.12 |
| session store | one log per session, one writer per log by construction (no OS locks), fsync once per turn | `10`, `12` §1.8-1.9 |

## Open questions (none blocks starting the build)

1. **Result contracts** (`--output-schema`, `03`): needed by flow nodes in v1?
2. **Attachments** on the FFI `send` (`05` §6): AI Conductor can send images; the CLI cannot.
3. **Price table** (`09` O1-O3, O6): vendor the rate-card files verbatim or carry a reduced table;
   apply long-context bands; keep OpenAI-chat cache-write as additive; what `--max-cost` does on a
   lane that cannot meter.
4. **Probes** (`08` Q7, `05` §1.4): self-hosted only, or hosted providers too as the Rust does.
5. **CLI host features**: verify-on-stop, `--approvals auto` (refuse or read as park), a resume
   under a different `--tools` changing the tool list mid-turn (the Rust does; golden
   `tier_change_mid_turn` records it) (`03`, `07`).
6. **AI Conductor**: does it need interject (cut a live call) or only steer (`03` §1.6)?
7. **Error texts** (`11`): reproduce Rust's I/O messages such as `No such file or directory (os
   error 2)` byte-for-byte (goldens `tool_error`, `builtins_tour` contain them)?
8. **ADK host** (`02`): which host serves the routes, whether to flush buffered text before an
   error, whether spans gain `error.type`, whether spans persist.
9. **Prompt meters** (`08` Q5): in memory per process (Rust; a resumed CLI run starts unanchored)
   or persisted with the session.

## Left out of v1

Each with why. Area files have finer-grained lists.

| left out | why |
|---|---|
| hooks (SessionStart, PreToolUse, …) | a per-repo extension point, not needed to run a turn; trust machinery comes with it |
| MCP | external tool servers and their lifecycle; host-provided tools cover AI Conductor |
| batch | a separate one-call-per-file runner over the same engine |
| chart (`render_chart`) | a UI artifact tool, not agent runtime |
| chronos | git tick commits after tool actions; repository-specific |
| vertex auth | metadata server, service-account JWT, gcloud ADC; v1 Gemini uses an API key |
| qai_auth browser sign-in | an interactive login flow; v1 takes a key from its host |
| route keys / BYO providers / registry overrides / trust records | v1 takes base URL, wire and key name from its host |
| memstore (`memory`, skills) | a persistent memory tool and skill store, separate from turns |
| judge transport and the automatic approval judge (`--approvals auto`) | a second model deciding cards; v1 parks or rejects |
| redaction (tool-result secret firewall) | likely v2: no golden contains secret-shaped text |
| Gemini Live | realtime audio transport |
| eval | a scoring harness over the engine |
| twilio | telephony transport |
| launcher | multi-profile HTTP server; v1 provides the ADK functions, a host serves them |
| HTTP server (SSE event serving) | a host concern; the event JSON is the same |
| the bus lane (`QAI_BUS_URL`) | the gateway is moving to NATS; the transport is a private host module, not public v1 (`05` §2.4) |
| background pool (`run_in_background`, `task_output`, `task_stop`) | Zigix signals are not ready; a timed-out command is killed instead (`11` §1.12) |
| Anthropic Messages, OpenAI Responses, Gemini Interactions dialects | not in the v1 provider list |
| todo guard, reasoning-loop watcher | English-regex and single-model heuristics |
| background jobs parking a foreground turn (`awaiting_job`) | needs a host that outlives the turn |
| interject (cut a live call) | TUI-only today; open question 12 |
| Seatbelt sandbox wrap, root-owned deny record, protected-path posture files | macOS/operator-machine policy; v1 keeps the guard and the workdir fence |
| other builtins (webfetch, search, research, image, subagents, ask, plan, report, multiplex, access, context_status, grounded) | each a product feature on top of the runtime (`11` §1.13) |
| fork (`--fork-from`, `--at-seq`), scopes, effort ladder | session features beyond resume (`10`) |

## Reading order for the builder

`00`, `01`, `04`, `05`, `06`, `03`, then `07`, `08`, `09`, `10`, `11`, `12`, `02`; then
`../conformance/README.md` and one scenario directory end to end (`tool_call_one` is the smallest
complete round).
