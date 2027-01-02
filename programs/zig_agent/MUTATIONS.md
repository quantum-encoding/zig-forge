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

## The `messages`, `responses` and `interactions` wires

Anchors: the providers' own streamed examples, copied from their documentation into `src/testdata/`
(pages in its README), and the request shapes and usage arithmetic those pages give. Run on
1 Jan 2027 with Zig 0.17.0-p2 on aarch64-macos, in four copies of the tree side by side.

| Mutation | File | Guarded by | Result |
|---|---|---|---|
| `wires-origin-gate`: replay signed blocks to any provider | `src/dialects.zig` | unit | killed: `zig build test` |
| `wires-safe-id`: send a foreign call id as it is | `src/dialects.zig` | unit | killed: `zig build test` |
| `messages-usage-merge`: a later event without a count zeroes it | `src/messages.zig` | unit | killed: `zig build test` |
| `messages-role-merge`: keep neighbouring user messages apart | `src/messages.zig` | unit | killed: `zig build test` |
| `messages-signature`: miss the signature delta | `src/messages.zig` | unit | killed: `zig build test` |
| `messages-terminal`: accept a stream with no `message_stop` | `src/messages.zig` | unit | killed: `zig build test` |
| `messages-binding`: do not ask for edited-history blocks to be dropped | `src/messages.zig` | unit | killed: `zig build test` |
| `messages-first-party`: send `cache_control` to compatible servers | `src/messages.zig` | unit | killed: `zig build test` |
| `responses-usage-write`: count written tokens as fresh too | `src/responses.zig` | unit | killed: `zig build test` |
| `responses-item-replay`: lose the encrypted reasoning item | `src/responses.zig` | unit | killed: `zig build test` |
| `responses-incomplete`: read `incomplete` as a normal end | `src/responses.zig` | unit | killed: `zig build test` |
| `responses-strict`: leave `strict` out | `src/responses.zig` | unit | killed: `zig build test` |
| `responses-call-id`: use the item id for the call id | `src/responses.zig` | unit | killed: `zig build test` |
| `interactions-thoughts-billed`: leave thought tokens out of output | `src/interactions.zig` | unit | killed: `zig build test` |
| `interactions-arguments`: miss the arguments delta | `src/interactions.zig` | unit | killed: `zig build test` |
| `interactions-signature`: miss the thought signature | `src/interactions.zig` | unit | killed: `zig build test` |
| `interactions-result-name`: send a result without its function name | `src/interactions.zig` | unit | killed: `zig build test` |
| `endpoint-userinfo`: accept `https://api.openai.com@elsewhere/` | `src/endpoint.zig` | unit | killed: `zig build test` |
| `endpoint-tls-only`: treat plain http as the provider | `src/endpoint.zig` | unit | killed: `zig build test` |
| `endpoint-suffix`: keep the endpoint path in the base | `src/endpoint.zig` | unit | killed: `zig build test` |

20 of 20 killed; each copy replayed `37/37` after its last restore.

`session-action-owned` (keep the caller's id as the key of a recorded action, `src/session.zig`):
killed by `zig build test`, 1 Jan 2027. The goldens do not catch it: the freed memory is usually
still readable there.

`price-long-ignores-cache` and `price-long-at-threshold` (`src/pricing.zig`): killed by `zig build test`, 1 Jan 2027.

`guard-zigix-names`, `guard-zigit`, `guard-operator-list-names` (`src/guard.zig`), `deny-rule-usual-name`,
`deny-rule-zigix-name` (`src/permissions.zig`), `git-by-zigix-name` (`src/exec.zig`), `grep-regex-case` and
`grep-regex-flag` (`src/builtins.zig`): killed by `zig build test`, 1 Jan 2027.

`git-history-off`, `git-history-push`, `git-config-write`, `git-config-file`, `git-config-read` (`src/guard.zig`) and
`git-history-label` (`src/permissions.zig`): killed by `zig build test`, 1 Jan 2027.
