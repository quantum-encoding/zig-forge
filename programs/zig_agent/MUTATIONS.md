# Mutation tests

The anchors are the 37 recorded scenarios in `conformance/` (requests, events, results and ADK
files from `rust_agent`, another implementation) and the spec tables the unit tests copy (spec 01 §2
float spellings measured on serde_json, spec 08 §4 trigger table, spec 04 §1.5 entity order). Each
mutation below breaks one behaviour an anchor guards; the anchor must turn red, and the restored
tree must replay 37/37 green.

Replay: `python3 tools/mutate.py <zig> <cache-dir> [id …]` (entries in `tools/mutations.json`). It
applies one mutation, builds, replays the guarding scenarios (and runs `zig build test` when the
guards name `unit`), restores the file, and at the end rebuilds and replays all 37.

Run on 15 Dec 2026 with Zig 0.17.0-p1 on aarch64-macos. A compile error does not count as a kill.

| Mutation | File | Guarded by | Result |
|---|---|---|---|
| `openai-stream-options`: drop `stream_options` from the openai_chat body | `src/dialects.zig` | `plain_text` | killed: `plain_text` |
| `quantum-idempotency-key`: rename the header | `src/dialects.zig` | `quantum_plain_text` | killed: `quantum_plain_text` |
| `gemini-key-header`: `x-goog-api-key` → `x-goog-key` | `src/dialects.zig` | `gemini_plain_text` | killed: `gemini_plain_text` |
| `json-integral-float`: `3.0` spelled `3` | `src/json.zig` | `plain_text`, unit (spec 01 §2) | killed: `zig build test` only (no golden holds a nonzero integral float) |
| `json-zero-float`: `0.0` spelled `0` | `src/json.zig` | `plain_text` | killed: `plain_text` |
| `guard-inline-program`: reword the inline-code refusal | `src/guard.zig` | `approval_allow` | killed: `approval_allow` |
| `display-quoting`: quote card words with `"` | `src/permissions.zig` | `approval_allow` | killed: `approval_allow` |
| `compaction-soft-84`: soft trigger at 95% | `src/compaction.zig` | 3 compaction scenarios, unit (spec 08 §4 table) | killed: `zig build test` only (the scenarios cross the hard trigger) |
| `retry-cap`: one send, no retry | `src/agent.zig` | `provider_retry` | killed: `provider_retry` |
| `cost-ceiling-text`: reword the budget stop | `src/agent.zig` | `budget` | killed: `budget` |
| `probe-max-model-len`: read the wrong `/v1/models` field | `src/agent.zig` | `context_exceeded` | killed: `context_exceeded` |
| `usage-cached-tokens`: read the wrong cache field | `src/dialects.zig` | `usage_cache` | killed: `usage_cache` |
| `stream-final-progress`: no final `tool_input_progress` at block stop | `src/stream.zig` | `tool_call_one` | killed: `tool_call_one` |
| `xml-amp-entity`: leave `&amp;` encoded | `src/xml.zig` | `xml_tool_recovery`, unit (spec 04 §1.5) | killed: `zig build test` only (the golden holds no entity) |
| `exec-allowlist-text`: reword the allowlist refusal | `src/exec.zig` | `builtins_tour` | killed: `builtins_tour` |
| `reject-reason`: reword the operator's rejection | `cli/main.zig` | `approval_deny` | killed: `approval_deny` |
| `resume-usage-baseline`: count a resumed turn from the run's start | `cli/main.zig` | `approval_allow` | killed: `approval_allow` |
| `pricing-gemini-flash`: input rate 1.5 → 1.25 | `src/pricing.zig` | `gemini_plain_text`, `gemini_tool_call` | killed: both |
| `adk-finish-reason`: `STOP` → `END` | `src/adk.zig` | `adk_plain_text` | killed: `adk_plain_text` |
| `ffi-rc-cancelled`: return 3 on cancel | `src/ffi.zig` | `ffi_cancel` | killed: `ffi_cancel` |
| `replay-loopback-guard`: accept any URL | `conformance/replay.zig` | unit | killed: `zig build test` |

21 of 21 killed; after the last restore the full replay printed `37/37`.

The first sweep reported three survivors against the goldens alone (`json-integral-float`,
`compaction-soft-84`, `xml-amp-entity`): no golden exercises those lines. Each is held by a unit
test whose expected values are copied from the spec table named above, and each turns that test
red. `pricing-gemini-flash` first matched three rows of the rate card; its site now names the model.
