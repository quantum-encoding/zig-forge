# 06 Tools: the contract, schemas, host-provided tools, results

This file is the seam between the loop and any tool: what a tool declares, how a call is checked
before it runs, how its result is shaped, and how a host (AI Conductor through the C ABI) provides
tools that run in the host. The builtin tools themselves are `11-builtins.md`; whether a call needs
approval is `07-permissions.md`.

## 1. Behaviour

### 1.1 A tool declares (MUST)

| property | meaning | default |
|---|---|---|
| `spec` | `{"name","description","input_schema"}`; `input_schema` a JSON Schema object. This is what every dialect wraps (`05`). | required |
| confirm | the call is staged behind an approval card (07); may depend on the input (a read that runs, a write that waits) | no |
| client-executed | the host runs it; the engine never executes it (§1.6) | no |
| parallel-safe | changes nothing a sibling call could observe (reads, searches); only affects scheduling (03 §1.5) | no |
| describe(input) | one line for the approval card and audit trail | the tool name |
| vet(input) | settle a schema-valid input before staging or running: may rewrite it (a canonical path), or refuse with a text (no card is staged) | accept as is |
| execute(input) | returns a **tool output** (§1.5); never fails, errors are outputs | client tools: §1.6 |

### 1.2 The registry (MUST)

- Tools are kept in insertion order; that order is the order of the `tools` array on every
  request (byte-stable for prompt caching).
- A tool with an empty name is ignored. A second tool with an existing name replaces the first and
  keeps the first one's position.
- The tool list a request carries is fixed per request; a tool that a deny rule covers entirely is
  not offered at all (07).

### 1.3 Unknown tool (MUST)

A call naming no registered tool is an auto call whose result is an error (no card):

`Unknown tool: <name> — nothing by that name is offered here.` then, when any registered name is
within the edit budget, ` Closest real tools: <a>, <b>.` (at most 3), then
` Available: <n1>, <n2>, ….` listing up to 60 names in registry order (`, …` appended when there are
more), or ` No tools are registered in this session.`

Edit distance: Levenshtein over lowercased Unicode scalars. Budget `max(len(name)/4, 2)` (integer
division on the name's byte length). Candidates sorted by (distance, name), taken while within
budget. Golden `tool_error`:

```
Unknown tool: read_fil — nothing by that name is offered here. Closest real tools: read_file. Available: run_command, read_file, write_file, edit_file, glob, grep, list_dir.
```

### 1.4 Input checks, in order (MUST)

1. **Unparsed arguments.** If the input is the `__unparsed_arguments__` marker (`04` §1.3) the call
   is refused with:
   `<name> was not run: its arguments were not valid JSON (<parse error>). Arguments as received<" (start)" if cut>: <received>`
   followed by `\nSend the call again with valid JSON arguments: escape quotes, backslashes and newlines inside strings. For long text, make several smaller edits.`
2. **Unknown tool** → §1.3 (no schema to check).
3. **Coercion** against the schema (string → declared type, only where the schema asks):
   - `integer`/`number`: a string that is exactly a number (after trimming) becomes a JSON number;
     integers stay integers; `"50.0"` for an `integer` becomes `50`; a fractional or ≥ 2^53 value
     for `integer` stays a string; non-finite stays a string.
   - `boolean`: exactly `true` / `false` after trimming.
   - `array` / `object`: a string that parses as JSON of exactly that kind.
   - Recurses through `properties` and `items`. A field declared `string` is never touched.
   (XML-recovered calls carry every value as a string; this is what makes them usable.)
4. **Validation**, the subset: `type`, `required`, `enum`, `const`, `additionalProperties:false`
   (only when the schema has no `allOf anyOf oneOf $ref not if dependentSchemas`), `minimum`,
   `maximum`, `minLength`, `maxLength`, `pattern`, `minItems`, `maxItems`, `items`, nested
   `properties`. Everything else is ignored, never a refusal. A schema with neither `properties`
   nor `required` checks nothing. `integer` accepts a whole-valued float. Every problem is reported
   at once:
   `<tool>: the input does not match the tool's schema — <p1>; <p2>. The call was NOT executed. Re-issue it with input matching the schema.`
   Problem sentences (`<at>` is `the input` for the root, else `` `path` `` with `.` and `[i]`):

   | check | sentence |
   |---|---|
   | type | `<at> must be <a string / a number / an integer / a boolean / an array / an object / a null> but <kind> was given`; kind: `null`, `the boolean v`, `the number v`, `the string "v"`, `an array`, `an object` |
   | enum | `<at> is <v> — allowed values are <v1>, <v2>` |
   | const | `<at> is <v> — the only allowed value is <c>` |
   | minimum / maximum | `<at> is <n> but the minimum is <m>` / `… the maximum is <m>` |
   | minLength | `<at> is <n> character(s) long, shorter than the minimum <m>` (`character` when n = 1) |
   | maxLength | `<at> is <n> characters long, longer than the maximum <m>` |
   | pattern | `<at> is "<v>" which does not match the pattern /<re>/` (an uncompilable pattern checks nothing) |
   | minItems / maxItems | `<at> has <n> item(s), fewer than the minimum <m>` / `<at> has <n> items, more than the maximum <m>` |
   | required | `<at child> is missing (required)` |
   | additionalProperties | ``<at> has no parameter `k1`, `k2` — this tool accepts only a, b, c`` (both lists sorted) |

   Values in sentences: strings quoted, cut to 60 chars + `…`; other JSON compact. A type failure
   stops further checks on that node. Numbers print as their JSON value (`n` in minimum/maximum
   sentences prints as the f64, e.g. `0` → `0`, `1.5` → `1.5`).
   v1: regex `pattern` support is SHOULD; if v1 has no regex engine, a pattern checks nothing (the
   same as an uncompilable one) and that is a documented divergence.
5. **vet** (§1.1): a refusal becomes the result text; no card.

A refused call gets `tool_result` with preview = the refusal wrapped as `{"error":"…"}` (§1.5) and is
recorded as rejected (sent to the model with `is_error` where the wire carries it).

### 1.5 Tool output and the result the model sees (MUST)

A tool returns two views:

- `for_model`: the string that becomes the tool_result content in history and on the wire.
- `for_client`: a JSON value for the host (UI cards). Never sent to the model.

Conventions:
- An error output is `for_client = {"error": "<message>"}` and `for_model` = that object as compact
  JSON (`{"error":"missing.txt: No such file or directory (os error 2)"}`). Detecting an error: the
  client value is an object with an `error` key.
- A plain JSON payload tool may set both views to the same value (`for_model` its compact JSON).
- `tool_result.preview` (host event) = the first 400 Unicode scalars of `for_model`;
  `tool_result.data` = `for_client`.
- History stores, per call, a tool_result block `{tool_use_id, content: for_model, is_error?}`;
  `is_error: true` only for rejected / abandoned / unrecorded calls (03 §1.5). An executed call whose
  output is an error payload is stored **without** `is_error` ([accretion]: kept for parity; the
  model reads the `error` key).
- Size: the runtime does not cut tool results generically; each builtin caps its own output (11),
  and compaction may blank or slice old results in what is **sent** (08). Host-provided results are
  taken as given.

### 1.6 Host-provided (client) tools (MUST: this is AI Conductor's seam)

The host declares tools when it creates the agent. Each declaration (JSON, unknown keys refused):

| key | type | meaning |
|---|---|---|
| `name` | string | tool name |
| `description` | string | sent to the model |
| `input_schema` | object | JSON Schema; validated per §1.4 |
| `confirm` | bool, default false | staged behind an approval card first |
| `describe` | string, optional | fixed approval-card line; default `"<name> <input as compact JSON>"` |
| `primary_arg` | string, optional | the input key a permission rule's argument glob applies to (`run_bash: git push*`); must be a property of the schema, else creation fails with `agent_create client_tools: <name>: primary_arg \`<key>\` is not a property of its input_schema` |

Flow (goldens `ffi_client_tool`, `ffi_approval_allow`, `ffi_approval_deny`, `ffi_steer_mid_turn`):

1. The model calls the tool. After the stream: `usage`, then
   - not confirm-class: `client_tool {id, tool, input}`;
   - confirm-class: `action_staged {id, tool, input, description}`;
   then `done {awaiting_confirmation}`. The blocking send returns.
2. The host runs the tool (after the operator approved, for a card) and answers with a confirm
   request: `{"session_id","action_id":<the call id>,"decision":{"type":"confirm","client_result":{"for_model":"…","for_client":<optional, default {"ok":true}>},"edited_input":<optional>}}`
   or `{"type":"reject","reason":<optional>}`.
3. The engine emits `action_resolved {id, decision:"confirm"|"reject", result}` where `result` is
   `for_client` (confirm) or `{"rejected":true,"reason":<reason>}` (reject), then resumes the turn as a
   new run: `session`, … `done`.
4. What the model sees as the tool result: `for_model` verbatim (confirm), or
   `{"rejected":true,"reason":"<reason>"}` (reject; `is_error`). A confirm with no `client_result`
   gives `{"error":"no client result"}`.

A client tool is never executed by the engine. If something asks it to (a path that should not
exist), the result is `<name> executes in the embedding app; no client result was posted back`.

### 1.7 What v1 does not take from the Rust tool layer

- Tool results pass through a secret-redaction firewall before the model sees them
  (`<<REDACTED_SECRET:…>>` plus a note). Left out of v1, likely v2; goldens contain no secret-shaped
  text, so no golden depends on it.
- On-demand tools (offered only after a skill is read), `offered()` toggles (multiplex),
  typed Anthropic tools (`memory_20250818`), MCP tools, PreToolUse/PostToolUse hooks, the result
  contract's `submit_result`.

## 2. Wire examples

Schema refusal, as the model sees it (from §1.4):

```
{"error":"read_file: the input does not match the tool's schema — `limit` must be an integer but the string \"ten\" was given. The call was NOT executed. Re-issue it with input matching the schema."}
```

FFI create config (the C ABI, `12-host-interface.md`):

```json
{"backend":{"kind":"openai_chat","base_url":"http://127.0.0.1:<PORT>/v1"},
 "default_model":"conf-model",
 "client_tools":[{"name":"run_bash","description":"Run a shell command on the user's Mac.",
   "input_schema":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"],"additionalProperties":false},
   "confirm":true,"primary_arg":"command"}]}
```

Events and the next request after a reject (`ffi_approval_deny`):

```
{"type":"action_staged","id":"call_b","tool":"run_bash","input":{"command":"ls ~"},"description":"run_bash {\"command\":\"ls ~\"}"}
{"type":"done","reason":"awaiting_confirmation"}
{"type":"action_resolved","id":"call_b","decision":"reject","result":{"rejected":true,"reason":"not now"}}
{"type":"session","id":"<UUID_1>","model":"conf-model"}
…
```

```json
{"role":"tool","tool_call_id":"call_b","content":"{\"rejected\":true,\"reason\":\"not now\"}"}
```

## 3. Invariants

1. No tool runs with an input that failed §1.4.
2. Every call gets exactly one result in history, in call order (03).
3. `for_client` never reaches a model request; `for_model` is the only model-facing text.
4. The tools array is identical across the requests of a session unless the offered set changed.
5. A client tool's result is whatever the host posted; the engine adds nothing.

## 4. Numbers

| item | value |
|---|---|
| `tool_result.preview` | first 400 chars of `for_model` |
| unknown-tool roster | 60 names |
| closest-name suggestions | ≤ 3, distance ≤ max(len/4, 2) |
| value excerpt in schema sentences | 60 chars + `…` |
| unparsed-argument excerpt | 1,500 chars |

## 5. Errors

All in §1.3–§1.6; every one is a tool result, none ends the turn.

## 6. Left out of v1

- Secret redaction of tool results (likely v2).
- MCP tools (`mcp__server__tool`), hooks, on-demand/skill-gated tools, typed Anthropic tools,
  `submit_result` / result contracts.
- The FFI's `mcp_servers` config and remote MCP attachment.

## 7. Sources (reviewer only)

- `crates/agent-core/src/tools.rs:1-586` (trait, registry, unknown tool, progress, redaction door,
  unparsed arguments).
- `crates/agent-core/src/schema.rs:1-470`.
- `crates/agent-core/src/agent.rs:990-1060` (confirm door, `no client result`).
- `crates/agent-ffi/src/lib.rs:383-700, 895-1110` (`ClientTool`, `ClientToolCfg`, `ConfirmCfg`,
  `agent_create` registration, `primary_arg` check).
- `crates/agent-core/src/agent_loop.rs:819` (`truncate_chars`), `:3414` (preview 400).
- Goldens: `tool_error`, `ffi_client_tool`, `ffi_approval_allow`, `ffi_approval_deny`.
