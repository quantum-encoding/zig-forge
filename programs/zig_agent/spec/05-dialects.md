# 05 Dialects: request bodies, headers, auth, stream decoding, errors

The runtime speaks six wires. Each dialect encodes the canonical request (history of `user`/`assistant`
messages made of text, thinking, tool_use and tool_result blocks, plus tool specs and limits) into
its provider's request, and decodes the provider's stream into the canonical events of
`04-streaming.md`. Nothing else in the runtime knows which wire is in use.

| dialect | providers | reached in the Rust by |
|---|---|---|
| `openai_chat` | Ollama local (`http://127.0.0.1:11434/v1`) and cloud (`https://ollama.com/v1`), DeepSeek (`https://api.deepseek.com`), z.ai (`https://api.z.ai/api/paas/v4`), Moonshot, DashScope compatible mode, Splash (`http://127.0.0.1:8000/v1`), the operator's own nodes, any OpenAI-compatible base URL | `--base-url URL --api-format openai` |
| `quantum` | the Quantum gateway (`https://api.quantumencoding.ai`), one key for every model | `AI_PROVIDER=quantum` with `QUANTUM_API_KEY` (else `QAI_API_KEY`); `QUANTUM_BASE_URL` overrides the base. **v1 (decided 15 Dec 2026): a provider like any other**, configured by a base URL and a key; nothing else about it is special |
| `generate_content` | Google Gemini | Rust: only on its Vertex lane. v1: the public Gemini API, see §3.1 [open] |
| `messages` | Anthropic, and servers with an Anthropic-compatible endpoint (DeepSeek and z.ai under `/anthropic`) | §9 |
| `responses` | OpenAI, xAI, and servers with `/v1/responses` | §10 |
| `interactions` | Google Gemini's Interactions API | §11 |

The base URL picks the wire (§8). Sections 9 to 11 are written from the providers' public
documentation, not from the Rust.

## 1. `openai_chat`

### 1.1 Request

`POST {base_url}/chat/completions`. `base_url` is used as given minus trailing `/`, and carries its
version segment (`…/v1`); it must start `http://` or `https://`.

Headers, in this order: `content-type: application/json`; `authorization: Bearer <key>` only when
a key is configured (a local server runs keyless; every other v1 wire needs a key). No user-agent
is sent.

Body, keys in this order:

| key | value |
|---|---|
| `model` | model id |
| `stream` | `true` |
| `stream_options` | `{"include_usage":true}` |
| `max_tokens` | the call's output cap (`08-compaction.md` §clamp; 128,000 for a model the registry does not know) |
| `messages` | below |
| `reasoning_effort` | only when the run has an effort (`low`/`high`/`max`, passed through) |
| `thinking` | only when the lane sets a thinking object (GLM `{"type":"enabled",…}`), verbatim |
| `tools` | only when tools are offered: `[{"type":"function","function":{"name","description","parameters"}}]` in registry order; `parameters` is the tool's JSON schema verbatim |
| `tool_choice` | `"none"` only on the final allowed iteration (`03-loop.md`); never sent otherwise |

`messages`, in history order:

- The system prompt, if any, as the first message `{"role":"system","content":<text>}` (several
  system blocks joined with `\n\n`). With no context files the Rust sends **no** system message at
  all (golden `plain_text`).
- A mid-history system message: `{"role":"system","content":<text>}` (skipped when empty).
- Assistant message: `content` = its text blocks joined with `\n`; `tool_calls` = one
  `{"id","type":"function","function":{"name","arguments":<compact JSON of the input>}}` per call in
  block order. `content` is `null` when the text is empty and there are tool calls, `""` when the
  text is empty and there are none but there is thinking. A message with no text, no calls and no
  thinking is skipped. Thinking (blocks joined with `\n`) rides as `reasoning_content` (see 1.4).
  Key order: `role`, `content`, `reasoning_content`, `tool_calls`.
- User message: first one `{"role":"tool","tool_call_id":<id>,"content":<text>}` per tool result,
  in block order (a non-string result content is sent as compact JSON text); this wire has no
  error flag, so `is_error` is not sent. Then, if the message has text (joined with `\n`),
  `{"role":"user","content":<text>}`.
- Recovered XML calls replay as normal `tool_calls` beside the original text (golden
  `xml_tool_recovery`).

Example, second request of `tool_call_one` (tools elided):

```json
{"model":"conf-model","stream":true,"stream_options":{"include_usage":true},"max_tokens":128000,
 "messages":[{"role":"user","content":"What is in notes.txt?"},
  {"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"notes.txt\"}"}}]},
  {"role":"tool","tool_call_id":"call_1","content":"alpha\nbeta\ngamma"}],
 "tools":[…]}
```

### 1.2 Stream

SSE (`04` §1.1); event names are not used. Each frame's data is one JSON chunk; `[DONE]` (after
trimming) ends the message; non-JSON data is skipped; EOF without `[DONE]` also ends it cleanly.

| chunk content | canonical effect |
|---|---|
| first chunk | `message_start {id: chunk.id or "", model: chunk.model or ""}` |
| `error` (non-null) | stream error with that object |
| `usage` (non-null, any chunk; last wins) | the call's usage (09) |
| `timings` object (llama-server / Ollama) | local prefill/gen stats (09) |
| `choices[0].finish_reason` | remembered |
| `choices[0].delta.reasoning_content` (or `reasoning`, `04` §1.8) non-empty | thinking block (opened once) + thinking delta |
| `choices[0].delta.content` non-empty string | text block (opened once) + text delta |
| `choices[0].delta.tool_calls[]` | tool blocks per `04` §1.4 |

At the end: close open blocks in index order, then `message_delta {stop_reason, usage}`,
`message_stop`. Stop reason: `tool_calls`/`function_call` → `tool_use`; `length`/
`max_output_tokens` → `max_tokens`; `content_filter` → `refusal`; anything else (including `stop`
and none) → `tool_use` if any tool call streamed, else `end_turn`.

### 1.3 Errors and retries

- Non-2xx: `api error <status>: <body, first 2,000 chars>`; 429/5xx retried per `04` §1.7 with
  `Retry-After`.
- Send failure: `http: error sending request for url (<url>): <cause>`, not retried. The cause is
  the transport's own name for it (`ConnectionRefused`, `TlsInitializationFailed`).
- 400 bodies the loop recognises (context overflow, output cap, window headroom): `08-compaction.md`.

### 1.4 Ollama-specific behaviour

- Before the first call for a model on a base URL whose path is exactly `/v1` (no query), the Rust
  sends `POST {origin}/api/show {"model":<id>}` (3 s timeout) to learn whether the server is Ollama
  (`modelfile`, `details`, `model_info` or `capabilities` in the answer) and how it wants thinking
  replayed: Ollama's own renderer reads `reasoning`; a Jinja template containing both `{%` and
  `</think>` wants it inline as `<think>\n…\n</think>\n\n` before the text. `https://ollama.com` is
  known to read `reasoning` without asking. Anything else: `reasoning_content`.
- After each call on a known Ollama server (not ollama.com), `GET {origin}/api/ps` (2 s) for the
  model's resident size (09).
- Served-window probes (`/api/ps`, `/v1/models`, `/props`): `08-compaction.md`.

v1: SHOULD keep the `/api/show` replay choice (it moves the prompt-cache hit rate from ~25% to
~98% on Ollama Jinja models, measured upstream). [open] whether v1 probes at all; the goldens
record these requests as **side** exchanges which a replayer answers by path, so a v1 that does not
send them still conforms.

## 2. `quantum`

### 2.1 Request

`POST {base}/qai/v1/chat`, base default `https://api.quantumencoding.ai`.

Headers in order: `content-type: application/json`, `accept: text/event-stream`,
`idempotency-key: <fresh UUID v4 per send>`, `authorization: Bearer <key>`, `x-api-key: <key>`
(the key goes in both).

Body keys in this order, absent ones omitted: `model`, `messages`, `tools`, `tool_choice`,
`stream` (`true`), `max_tokens`, `reasoning_effort`, `provider_options`.

- `messages`:
  - system prompt first: `{"role":"system","content":<text>}`;
  - a mid-history system message becomes `{"role":"user","content":"<system-context>TEXT</system-context>"}`
    (the gateway replaces, not appends, its system prompt);
  - assistant with no tool calls: `{"role":"assistant","content":<text>}`; with tool calls:
    `{"role":"assistant","content_blocks":[{"type":"text","text":<text>}?, {"type":"tool_use","id","name","input",<"thought_signature">?}…]}`;
    thinking is never sent; a thinking-only message is skipped;
  - each tool result: `{"role":"tool","content":<text>,"tool_call_id":<id>}`, plus
    `"is_error":true` after `tool_call_id` for an error result; then the user text, if any, as
    `{"role":"user","content":<text>}`.
- `tools`: `[{"name","description","parameters"}]` (+ `"strict":true` for result contracts, out).
- `tool_choice`: `auto` / `any` / `none` / a tool name, from the canonical choice; omitted when none.

Example (`quantum_tool_call`, second request, tools elided):

```json
{"model":"gemini-3.8-flash","messages":[{"role":"user","content":"What is in notes.txt?"},
 {"role":"assistant","content_blocks":[{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path":"notes.txt"},"thought_signature":"c2lnLTE="}]},
 {"role":"tool","content":"alpha\nbeta\ngamma","tool_call_id":"toolu_1"}],
 "tools":[…],"stream":true,"max_tokens":65536}
```

### 2.2 Stream

Line-based, not frame-based: every line beginning exactly `data: ` (with the space) is one event;
other lines are ignored; a trailing line without `\n` at EOF still counts. `data: [DONE]` ends the
stream. A `data:` line that is not JSON is an `error` event `parse SSE: <reason>`.

| `type` | fields | canonical effect |
|---|---|---|
| `content_delta` | `delta.text` | text delta (ignored if empty) |
| `thinking_delta` | `delta.text` | thinking delta |
| `tool_use_start` | `id`, `name` | tool block start |
| `tool_use_input_delta` | `id`, `partial_json` | input fragment (an unknown id starts a block) |
| `tool_use_complete` | `id`, `name`, `input` | `04` §1.4 |
| `tool_use` | `id`, `name`, `input`, `thought_signature`? | `04` §1.4 |
| `usage` | `input_tokens`, `output_tokens`, `cost_ticks`, `cached_tokens`?, `cache_write_tokens`?, `reasoning_tokens`? | usage snapshot (09): fresh input = `input_tokens`, cache read = `cached_tokens`, provider cost = `cost_ticks` |
| `error`, `invalid_request`, `rate_limit` | `message` | stream error `{"type":<type>,"message":…}` (replayed per `04` §1.7; golden `quantum_stream_error`) |
| `heartbeat` | | keep-alive only |
| `session`, `citations`, `thought_signature`, others | | ignored |

At `[DONE]` or EOF: close open blocks (a held tool call is completed with its authoritative input),
then `message_delta {stop_reason: tool_use if any tool block was seen, else end_turn}`,
`message_stop`. The gateway never reports `max_tokens` or `refusal`.

### 2.3 Errors

Non-2xx: `api error <status>: qai: <status> <code>: <message>` (+ ` (request_id=<id>)` when the
response had `X-QAI-Request-Id`). `<code>`/`<message>` come from `{"error":{"message","type","code"}}`
(code = `code`, else `type`, else the HTTP reason phrase), or the flat `{"error":"<code>","message"}`,
else code = reason phrase and message = the body. Observed:
`api error 500: qai: 500 Internal Server Error: fake provider: script exhausted`.
The streaming send is single-attempt inside the client; 429/5xx are retried by the loop (`04` §1.7).

### 2.4 The same wire over the bus (NATS): next, not in the first cut

The gateway is moving from public HTTPS to a NATS bus (the Rust has the lane behind
`--features bus`). For v1's design only this matters:

- **It is a transport, not a dialect.** The bus carries the same `POST /qai/v1/chat` request body
  as §2.1, and the reply's chunks are the same stream as §2.2. v1 needs no new dialect, only a
  second implementation of the host's `http` capability (`12` §1.8): request in; status, headers
  and a streamed body out; cancel on early close.
- The transport needs a NATS client with message headers, token auth in `CONNECT`, per-request
  reply subjects, and TLS 1.3 with a hybrid post-quantum key exchange and a bundled CA.
- The wire contract itself (subjects, sign-in, reply framing, retry rules) is private; the
  operator hands it to whoever builds the transport.

Zig building blocks checked on 15 Dec 2026 (read, not built):

| | `lalinsky/nats.zig` | `g41797/nats` |
|---|---|---|
| licence | Apache-2.0 | MIT |
| Zig | ≥ 0.16 (uses `std.Io`) | ≥ 0.15 |
| last change | Oct 2026, tested against nats-server 2.15 | Jan 2026 |
| size | ~15k lines, pure Zig | ~6k lines, pure Zig (libc only on Windows) |
| headers, `auth_token`, inbox prefix, no-responders | yes, yes (with a token callback), yes, yes | yes, yes, not seen, partly |
| TLS | `lalinsky/tls.zig` (fork of tls.zig) | `std.crypto.tls` |
| WebSocket (`wss://`) | no | no |
| concurrency | reader and flusher as `io.concurrent` tasks: needs threads or an evented `std.Io` | `std.Thread` |

Gaps either way: neither has a WebSocket transport; restricting TLS to the hybrid group has to be
confirmed in the TLS library (Zig 0.17's `std.crypto.tls.Client` offers `x25519_ml_kem768` among
other groups); on Zigix the client needs threads or an evented I/O backend.

**Decided (operator, 15 Dec 2026):** the bus transport is an implementation of the host's `http`
capability and lives outside zig-forge, in a private repo beside the bus contract; it is not part
of v1's public first cut. When it is built, prefer a small purpose-built transport on Zig 0.17's
`std.crypto.tls` (TLS-first on the server/node port, hybrid group only, single-threaded friendly
for Zigix) over pulling in either client above.

## 3. `generate_content`

### 3.1 Request

URL and auth:
- **Rust (Vertex):** `POST {origin}/v1/projects/{project}/locations/{region}/publishers/google/models/{model}:streamGenerateContent?alt=sse`
  with `authorization: Bearer <OAuth access token>`; origin `https://aiplatform.googleapis.com` for
  region `global`, else `https://{region}-aiplatform.googleapis.com`. Recorded against the fake
  server with the token from a metadata endpoint (goldens `gemini_*`).
- **v1 (decided, operator, 15 Dec 2026):** the public API with an API key:
  `POST {base}/models/{model}:streamGenerateContent?alt=sse`, base
  `https://generativelanguage.googleapis.com/v1beta`, header `x-goog-api-key: <GEMINI_API_KEY>`.
  Same body, same stream. Not observed in the Rust (its key-based Gemini lane uses the Interactions
  API, which is out of v1), so no golden pins the URL; the replayer matches generate_content
  requests on `:streamGenerateContent` and compares bodies only.

Headers: `content-type: application/json`, then the auth header.

Body keys in order: `systemInstruction` (only with a system prompt: `{"parts":[{"text":<text>}]}`),
`contents`, `tools`, `toolConfig`, `generationConfig`.

- `contents`: `{"role":"user"|"model","parts":[…]}`; consecutive messages with the same role merge
  into one; messages with no parts are skipped; a mid-history system message is a user text part.
- Model parts, in block order:
  - text: `{"text":…}`, plus `"thoughtSignature"` if the block carried one; an empty text block is
    kept only when signed;
  - thinking: only a **signed** thought is replayed, as `{"text":…,"thought":true,"thoughtSignature":…}`;
  - tool call: `{"functionCall":{"name","args":<input object or {}>,"id"?},"thoughtSignature"?}`.
    `id` only when the server issued one. When a call carries no signature and it is the **first**
    call of the message, the part gets `"thoughtSignature":"skip_thought_signature_validator"`.
- User parts: first one `{"functionResponse":{"name":<the call's name>,"response":{"output"|"error":<text>},"id"?}}`
  per tool result in block order (`error` when the result is an error), then any images a tool
  result carried as `inlineData`, then the text, then inline media.
- `tools`: `[{"functionDeclarations":[{"name","description","parametersJsonSchema"}…]}]`.
  `parametersJsonSchema` is the schema verbatim (`parameters` would reject `additionalProperties`).
- `toolConfig`: `{"functionCallingConfig":{"mode":"NONE"}}` only with tools and tool_choice none.
- `generationConfig`: `{"maxOutputTokens":N}` plus, unless the bare model id starts `gemini-1` or
  `gemini-2.0`, `"thinkingConfig":{"includeThoughts":true}` with `"thinkingLevel":<EFFORT in upper
  case>` when the run has an effort.

Example (`gemini_tool_call`, second request, tools elided):

```json
{"contents":[{"role":"user","parts":[{"text":"What is in notes.txt?"}]},
 {"role":"model","parts":[{"functionCall":{"name":"read_file","args":{"path":"notes.txt"}},"thoughtSignature":"c2lnLWdj"}]},
 {"role":"user","parts":[{"functionResponse":{"name":"read_file","response":{"output":"alpha\nbeta\ngamma"}}}]}],
 "tools":[{"functionDeclarations":[…]}],"generationConfig":{"maxOutputTokens":65536,"thinkingConfig":{"includeThoughts":true}}}
```

### 3.2 Stream

SSE frames (`04` §1.1); each `data` is one whole `GenerateContentResponse` chunk; unparseable frames
are skipped; EOF ends the message.

| chunk content | effect |
|---|---|
| `error` | stream error with that object |
| first chunk | `message_start {id: responseId (else a hex ns timestamp), model: modelVersion}` |
| `usageMetadata` | cumulative; the last one is the call's usage (09) |
| `promptFeedback.blockReason` R | finish reason `PROMPT_R` |
| `candidates[0].content.parts[]` | per part: `functionCall` → a whole tool block (`04` §1.4) carrying the part's signature and server id; text with `thought:true` → thinking (an unsigned one joins the open thinking block, a signed one gets its own block); other text → text block; a part with only a signature (no text) is kept as an empty signed text block |
| `candidates[0].finishReason` | remembered |

Stop reason: `MAX_TOKENS` → `max_tokens`; `SAFETY`, `RECITATION`, `BLOCKLIST`,
`PROHIBITED_CONTENT`, `SPII`, `IMAGE_SAFETY` or any `PROMPT_*` → `refusal`; otherwise `tool_use` if
a function call arrived, else `end_turn`. `MALFORMED_FUNCTION_CALL` is a stream error (`04` §5).
Usage: fresh input = `promptTokenCount − cachedContentTokenCount`, cache read =
`cachedContentTokenCount`, output = `candidatesTokenCount + thoughtsTokenCount`, reasoning =
`thoughtsTokenCount` when > 0; no cache-write field exists on this wire.

### 3.3 Errors

As openai_chat: non-2xx `api error <status>: <body>`; 429/5xx retried by the loop.

## 4. Invariants

1. Tool results are always sent before any user text of the same canonical message, in call order.
2. A tool call's id round-trips unchanged; the next request names exactly the ids the model issued
   (or the recovered `xmltool_…` ids).
3. Thought signatures round-trip on the block they arrived with (quantum `thought_signature`,
   generate_content `thoughtSignature`).
4. The `tools` array has the same bytes on every request of a session (prompt-cache stability),
   except when the offered set changes (a tier change, `07`).
5. A key is only ever sent to the base URL its lane names.

## 5. Numbers

| item | value |
|---|---|
| default `max_tokens` for an unknown model | 128,000 (`--max-output-tokens` / `agent.max_output_tokens` override) |
| registry examples seen in goldens | `gemini-3.8-flash` 65,536 |
| `/api/show` timeout | 3 s |
| `/api/ps` timeout | 2 s |
| error body kept | 2,000 chars |

## 6. Left out of v1

- Anthropic Messages (`/v1/messages`), including Claude on Vertex and Cloudflare: not in the v1
  provider list.
- OpenAI Responses (`/responses`, OpenAI and xAI): ditto; its reasoning-item replay is the source of
  `retry{reasoning_replay}`.
- Gemini Interactions (`/v1beta/interactions`): the Rust's key-based Gemini lane; v1 uses
  generateContent instead [open].
- Vertex auth (metadata server, service-account JWT, gcloud ADC) and the Vertex OpenAI-compatible
  surface (`x-goog-api-key` vs bearer, `extra_content.google.thought_signature`).
- Route registry, BYO `providers.toml`, `route_keys`, trust records for overridden routes, the
  `--driver`/`--route` lane selection: v1 takes a base URL, a wire and a key name from its host.
- The quantum bus transport (`QAI_BUS_URL`) and `/login` session tokens.
- Attachments (image, audio, video, document blocks) on every wire [open]: AI Conductor's FFI
  `send` accepts attachments; the CLI does not. The encodings exist above as one line each in the
  Rust (openai `image_url`/`video_url` data URLs; quantum `content_blocks` `image`; generate_content
  `inlineData`/`fileData`) and can be added without changing anything else.

## 7. Sources (reviewer only)

- `crates/agent-core/src/dialects/openai_chat.rs:1-1048`; `dialects/mod.rs` (`system_text`,
  `function_tools`, `map_finish_reason`).
- `crates/agent-core/src/dialects/quantum.rs:1-837`; quantum-sdk-rs @ 9b5b1aa
  `src/chat.rs:27-160, 686-1022`, `src/client.rs:711-850`, `src/error.rs:90-104`.
- `crates/agent-core/src/dialects/generate_content.rs:1-741`; `vertex.rs:684-690` (URL);
  `driver.rs:1166-1260` (`ApiFormat`, `endpoint_backend`); `provider-catalog/src/lib.rs` (base URLs).
- Goldens: `plain_text`, `tool_call_one`, `xml_tool_recovery`, `quantum_*`, `gemini_*`.

## 8. Base URL to wire

`endpoint.resolve(base_url, format?)` gives the dialect, the base the endpoint path is appended to,
and the variable the key is read from. An explicit format always wins. Otherwise, in order:

1. **The path names it**, on any host: a URL ending in `/chat/completions`, `/responses`, `/messages`,
   `/interactions` or `/qai/v1/chat` is that wire, and the suffix is removed; one ending in
   `/anthropic` is `messages`.
2. **The host names it**, over `https` and by exact host name only:

| host | wire | path when the URL has none | key |
|---|---|---|---|
| `api.anthropic.com` | `messages` | | `ANTHROPIC_API_KEY` |
| `api.openai.com` | `responses` | `/v1` | `OPENAI_API_KEY` |
| `generativelanguage.googleapis.com` | `interactions` | `/v1beta` | `GEMINI_API_KEY` |
| `api.quantumencoding.ai` | `quantum` | | `QUANTUM_API_KEY` |
| `api.x.ai`, `api.grok.com` | `responses` | `/v1` | `XAI_API_KEY` |
| `api.deepseek.com` | `openai_chat` | | `DEEPSEEK_API_KEY` |
| `api.z.ai` | `openai_chat` | `/api/paas/v4` | `ZAI_API_KEY` |
| `api.moonshot.ai` | `openai_chat` | `/v1` | `MOONSHOT_API_KEY` |
| `dashscope.aliyuncs.com`, `dashscope-intl.aliyuncs.com` | `openai_chat` | `/compatible-mode/v1` | `DASHSCOPE_API_KEY` |
| `ollama.com` | `openai_chat` | `/v1` | `OLLAMA_API_KEY` |

3. Anything else is `openai_chat`.

A URL with a user name, a query, a fragment or a backslash is refused. On a host the table does not
name, `messages`, `responses` and `interactions` read a key only from a variable the host program
names.

**Signed blocks stay with their issuer.** A signature, an encrypted reasoning item or a redacted
thinking block is stored with its origin, `<dialect>:<host>`, and is sent back only to that origin;
the text and tool calls around it go to any provider. Blocks stored with no origin are replayed by
the wires of sections 1 to 3 only. When a provider answers 400 about replayed reasoning, the request
is sent once more without it, and the rest of the run leaves it out.

On `messages` and `responses`, a tool-call id that is not `[A-Za-z0-9_-]{1,64}` is sent as
`call_` + 32 hex digits of its SHA-256, on the call and on its result alike.

## 9. `messages`

`POST {base}/v1/messages` (`{base}/messages` when the base ends in `/v1`), with `x-api-key` and
`anthropic-version: 2026-10-21`. `system`, `max_tokens`, `stream: true`, `tools` with
`input_schema`, and `tool_choice: {"type":"none"}` on the final allowed iteration. No sampling
parameters: that API version refuses them.

- Neighbouring messages of one role are merged; tool results come first in their message; blank text
  is left out; a system row becomes `<system-context>` text in a user message.
- Claude models from Opus 4.6 and Sonnet 4.6 on get `thinking: {"type":"adaptive","display":"summarized"}`,
  and `output_config.effort` when the run has an effort.
- On `api.anthropic.com` only: `cache_control` at the top level, `eager_input_streaming` on tools,
  and, on models that bind thinking to its conversation, `thinking.block_binding` set to drop a block
  whose history was edited, since compaction edits it.
- Usage counts are cumulative: each event replaces the counts it carries. Only `message_stop`
  completes a reply; an `error` event fails it.

## 10. `responses`

`POST {base}/responses` with a bearer key. Stateless: `store: false`, and the whole history is in
`input`. The system prompt is the first input message (`developer` on OpenAI's reasoning models,
else `system`), because newer models place `instructions` after the input and never cache it. Tools
carry `strict: false`; left out, the API rewrites the schema.

- Reasoning models get `include: ["reasoning.encrypted_content"]`, and OpenAI's also
  `reasoning.summary: "auto"`. A reasoning item is sent back as it came, and only before the item it
  led to.
- `response.output_item.done` is authoritative over the deltas before it.
- `response.completed`, `.incomplete` and `.failed` end a reply; a body that stops before one was cut.
- `input_tokens` holds the cached and the written tokens: fresh = input − cached − written.

## 11. `interactions`

`POST {base}/interactions` with `x-goog-api-key`. Stateless: `store: false`, and the steps go back in
`input` (`user_input`, `thought` with its signature, `model_output`, `function_call`,
`function_result`). Effort becomes `thinking_level`; `max` is sent as `xhigh` and `none` as `minimal`.
`interaction.completed` or `.incomplete` ends a reply. Thought tokens are added to the output.
