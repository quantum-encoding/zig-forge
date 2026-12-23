# 09 Usage and cost

What a model call consumed, what it cost, how sure that figure is, and when spend stops a turn.
Covers: canonical per-call usage and how each dialect fills it; the `usage` and `estimate`
events; the rate card, its lookup and the cost formula; reported, estimated, unpriced and
included costs; the dollar ceiling and token budget; every place the Rust estimates tokens.

Verified against goldens already recorded in `../conformance/scenarios/` (`usage_cache`,
`plain_text`, `thinking`, `quantum_plain_text`, `quantum_tool_call`): every figure those carry is
reproduced by the rules below.

## 1. Behaviour

### 1.1 Canonical per-call usage (MUST)

Every dialect reduces its provider's usage object to one shape with four DISJOINT token bands
and one subset:

| Band | Meaning |
|---|---|
| fresh input | prompt tokens billed at the full input rate; the cached prefix is NOT in it |
| cache read | prompt tokens served from the provider's cache |
| cache write | prompt tokens that created a cache entry |
| output | every generated token, reasoning included |
| reasoning | the reasoning share of output; optional, and absent is not 0 |

- **Prompt size** of a call = fresh + cache read + cache write. This is the `context_tokens` of
  the `usage` event and what `tokens_in` accumulates.
- Extras ride beside the bands. The only extra that affects money is `cost_ticks` (1.6).
- A call whose stream carries no usage object at all books all-zero bands (Rust does this; v1
  MUST match). If the model is priced the call books $0.0 as an estimate; if unpriced, $0.0
  unpriced. [accretion] (the usage crate's own rule is "absent is not zero"; the loop drops it.)
- Token counts are copied from the server, never estimated (1.10). A count that is not a
  non-negative JSON integer (float, negative, string) is treated as absent (the Quantum gateway
  instead clamps a negative count to 0).

### 1.2 Per-dialect mapping

Which dialects v1 builds is decided in the dialect spec; for each one it builds, this mapping is
MUST.

**OpenAI chat completions** (`--api-format openai`; also z.ai, DashScope compatible mode,
DeepSeek, Ollama, any OpenAI-compatible endpoint)

- Every request carries `"stream_options": {"include_usage": true}`.
- Any chunk with a non-null `usage` object replaces the held usage; the last one wins.
- Fields are read per FIELD, both spellings, first PRESENT integer wins (a present 0 beats the
  other spelling):

| Band | Read from (in order) |
|---|---|
| wire input (inclusive of cache read) | `prompt_tokens`, else `input_tokens` |
| wire output | `completion_tokens`, else `output_tokens` |
| cache read | `<in-details>.cached_tokens` |
| cache write | top-level `cache_creation_input_tokens`, else `<in-details>.cache_creation_tokens` |
| reasoning | `<out-details>.reasoning_tokens` |
| vendor total | `total_tokens` |

  `<in-details>` is the object `prompt_tokens_details` if that key exists, else
  `input_tokens_details` (chosen per object, not per key: a `prompt_tokens_details` without
  `cached_tokens` does not fall back). `<out-details>` is `completion_tokens_details`, else
  `output_tokens_details`.
- fresh input = wire input − cache read, floored at 0. Cache write is NOT subtracted: it is
  added on top of `prompt_tokens` (golden `usage_cache`: `prompt_tokens` 5000,
  `cached_tokens` 4000, `cache_creation_input_tokens` 600 → fresh 1000, prompt size 5600). [open]
  O3.
- output = wire output, plus reasoning only when "reasoning beside output" is proven: a vendor
  total is present, at least one of wire input/output is present, reasoning > 0, and
  `total_tokens − (wire input + wire output)` equals reasoning exactly (Vertex's OpenAI surface
  for Gemini). Otherwise reasoning is inside output and nothing is added.
- reasoning is recorded whenever `reasoning_tokens` is present, 0 included (golden `thinking`:
  `"reasoning_tokens": 20` inside `completion_tokens` 25).
- No money field is read on this dialect: a `cost_ticks` or `cost` key in `usage` is ignored.
- Ollama's `timings` object (beside `usage` on the final chunk) feeds the optional server
  measurements on `call` (`prefill_tokens`, `prefill_ms`, `gen_tokens`, `gen_ms`); see the
  dialect spec. `model_memory_bytes` comes from the server's `/api/ps`.

**Gemini Interactions** (`--api-format gemini`; this is NOT generateContent)

- Usage arrives once, on the `interaction.completed` or `interaction.incomplete` event, at
  `interaction.usage`.
- fresh = `total_input_tokens` − `total_cached_tokens` (floored at 0); cache read =
  `total_cached_tokens`; cache write = 0 always; output = `total_output_tokens` +
  `total_thought_tokens` (thought tokens are ADDITIVE on this wire); reasoning =
  `total_thought_tokens` only when > 0, else absent (so `call` omits `reasoning_tokens`).
- `total_tool_use_tokens` is already inside input; recorded, never billed. `total_tokens` unused.
- No money field.

**Google generateContent** (Vertex only; unreachable through `--base-url`; SHOULD if v1 builds
Vertex)

- `usageMetadata` is cumulative; the last one seen wins.
- fresh = `promptTokenCount` − `cachedContentTokenCount`; cache read =
  `cachedContentTokenCount`; cache write = 0; output = `candidatesTokenCount` +
  `thoughtsTokenCount`; reasoning = `thoughtsTokenCount` when > 0. `toolUsePromptTokenCount` is
  recorded only.

**Quantum gateway** (a base-URL provider like any other in v1; the Rust reaches it with
`AI_PROVIDER=quantum`, `QUANTUM_BASE_URL`)

- Usage is the `usage` SSE event: `input_tokens`, `output_tokens`, `reasoning_tokens` and
  `cost_ticks` always (0 when nothing to report), `cached_tokens`, `cache_write_tokens`,
  `audio_tokens`, `cached_audio_tokens` only when non-zero.
- **What the gateway means** (verified 15 Dec 2026 in quantum-ai-backend `01ba02c6`: the stream's
  usage writer, the `Usage` type and the cost function): `input_tokens` is the **non-cached**
  prompt, with cache-write tokens folded into it; `cached_tokens` is disjoint from it (cost =
  input × in-rate + cached × cached-rate, with the rate band chosen on input + cached);
  `cache_write_tokens` is a **subset** of `input_tokens` (the gateway bills only the write premium
  on top); `output_tokens` on the stream is the **visible** completion only, and billed output is
  `output_tokens + reasoning_tokens`; audio counts are subsets of input / cached.
- **v1 (MUST):** fresh = `input_tokens − cache_write_tokens`; cache read = `cached_tokens`; cache
  write = `cache_write_tokens`; output = `output_tokens + reasoning_tokens`; reasoning =
  `reasoning_tokens` when > 0. Prompt size (`context_tokens`) = fresh + read + write =
  `input_tokens + cached_tokens`. Cost = `cost_ticks / 1e10` USD (provider-reported).
- **The Rust differs** (filed against rust_agent): it keeps fresh = `input_tokens`, drops
  `cache_write_tokens` (cache write 0) and does not add `reasoning_tokens` to output, so its
  output can be smaller than its own reasoning count (golden `quantum_plain_text`: output 3,
  reasoning 4). Money is unaffected there (cost comes from `cost_ticks`), but token totals are.
  The conformance README lists the corrected expectation for that golden.
- `cost_ticks`: the gateway always sends it, so an absent key is a malformed event; v1 SHOULD treat an
  absent `cost_ticks` as not reported and falls back to the price table (the Rust books $0).

**Anthropic Messages** (`--api-format anthropic`)

- `message_start.message.usage` sets the usage; each `message_delta.usage` merges into it:
  output always replaces; input replaces only when > 0; `cache_read_input_tokens` and
  `cache_creation_input_tokens` replace only when present; every other key merges as an extra
  (later wins).
- fresh = `input_tokens` (Anthropic's is already fresh); cache read = `cache_read_input_tokens`;
  cache write = `cache_creation_input_tokens`; output = `output_tokens`; no reasoning count.
- Because unknown keys survive as extras, a `cost_ticks` key in this usage IS read as reported
  money (1.6). This is the only `--base-url` dialect where it is.

**OpenAI Responses** (`--api-format openai-responses`)

- fresh = `input_tokens` − `input_tokens_details.cached_tokens`; cache read = that
  `cached_tokens`; cache write = `input_tokens_details.cache_write_tokens`; output =
  `output_tokens` (reasoning is a subset); reasoning = `output_tokens_details.reasoning_tokens`
  when > 0.
- xAI's `cost_in_usd_ticks` is kept as an extra but never read as money: only the key
  `cost_ticks` is. [accretion] (the Rust comment calls it authoritative; the code ignores it.)

### 1.3 After each model call: booking and the `usage` event (MUST)

Once the stream has finished and the assistant content is persisted, in this order:

1. Name the seller from the lane (1.5).
2. Look up the price (1.4) for the session's model id on that seller.
3. Decide the bill (1.6).
4. Advance the session counters: `tokens_in` += prompt size, `tokens_out` += output,
   session cost += the booked amount (and, on a subscription lane, the list-price estimate,
   1.7).
5. Hand the host one ledger row (below).
6. Emit `usage`. Tool dispatch, window probing and everything else come after it.

Exactly one `usage` event per completed model call of the turn loop, including a call cut short
by an operator interject (whatever usage arrived; often zero).

No `usage` event for:
- a call discarded mid-stream and re-sent (stream replay after a dropped connection, or a reply
  stopped because its reasoning repeated itself): no usage was received and nothing is booked,
  though the provider bills what it generated. [accretion]
- a compaction call. It IS booked (counters, ledger row with `"compaction": true`, session
  cost), so the next `usage` event's cumulative fields jump by more than its `call`.
- approval/decision judge calls: not metered or booked at all (permissions spec).

Which fields are per call and which cumulative:

| `usage` field | Scope | Value |
|---|---|---|
| `tokens_in` | session, cumulative | Σ prompt size of every booked call in the session's life, seeded from the host's stored session counter at turn start |
| `tokens_out` | session, cumulative | Σ output, same seeding |
| `context_tokens` | this call | prompt size |
| `cache_read` | this call | cache read |
| `cost_usd` | session, cumulative | metered lanes: Σ booked cost, seeded from the host ledger at turn start; subscription lanes: the running list-price estimate (1.7) |
| `cost_is_estimate` | this call | false only when this call's cost was reported |
| `cost_unpriced` | this call | true only when this call had no price |
| `ttft_ms` | this call | ms from sending the request to the first text, thinking or tool block; omitted when the call carried none |
| `call` | this call | the object below, always present from the loop |

| `call` field | Value |
|---|---|
| `model` | the session's model id (as configured, not the id the server echoes) |
| `input_tokens` | fresh input |
| `cache_read`, `cache_write` | the bands |
| `output_tokens` | output, reasoning included |
| `reasoning_tokens` | omitted when the dialect reported none |
| `cost_usd` | this call's booked cost (0 when unpriced or on a subscription lane) |
| `duration_ms` | from the first send of this call's request (retries included) to the end of its response |
| `stop_reason` | canonical stop reason; omitted when absent |
| `prefill_tokens`, `prefill_ms`, `gen_tokens`, `gen_ms`, `model_memory_bytes` | server measurements; each omitted when absent |

The two cost flags describe the LAST call while `cost_usd` is cumulative, so a session that mixed
reported and estimated calls carries one call's label on a mixed total. v1 MUST keep this (goldens
pin it). [accretion]

**Ledger row** (SHOULD; the host stores it, see `12-host-interface.md`): scope, session id,
model, fresh input, output, cache read, cache write, booked cost, duration ms, and a `detail`
object with keys in this order: `cost` `{"estimated": bool, "unpriced": bool}` (always), `lane`
(the seller, or `"quantum"` on the gateway; omitted when none), `advisor`
`{"calls", "model"}` (when the reply used the server-side advisor), `server_tool_use` (the
provider's usage extra of that name, when present), `ttft_ms`, then `reasoning_tokens`,
`stop_reason`, `row_seq` (the assistant row this call wrote), and the five server measurements,
each only when present. Rows are written on subscription lanes too, with cost 0 (the Rust option
comment saying "logs NOTHING" is stale; the code writes the row).

### 1.4 The rate card and price lookup

**What exists.** One rate card is compiled into the binary: the gateway's own data files
(backend commit `b8cf5b1`): `pricing.json`, `scheduled_rates.csv`, `model_aliases.csv` (plus
`modality_rates.csv`, audio only, unused for cost here). Above it sits one override tier: a
price the operator typed for the active provider. Nothing is read from disk at runtime. Rust
comments speak of "the fleet's shared table" over "the compiled floor"; that two-tier design was
replaced by the single compiled card (rust_agent commit `1ab71428`) and the comments are stale.
Code wins.

Whether v1 vendors these data files verbatim or carries a reduced compiled table is [open] O1.
Either way v1 MUST give the same answer as the full card for every model id a golden uses.

**Card schema** (only what the lookup reads). `pricing.json` = `{ "models": [row…],
"seller_rates": { seller: [seller_row…] } }`.

| Row field | Use |
|---|---|
| `id` | the model id; matched after normalisation |
| `provider` | maker name: `Anthropic`, `OpenAI`, `xAI`, `DeepSeek`, `Z.ai`, `Google`, `Qwen`, `Cloudflare`, `Mistral`, … |
| `route` | `direct` or `google-genai` = the maker selling its own model ("maker route"); `vertex-native`, `vertex-maas`, `cloudflare` = resale |
| `rate.unit` | only `per_token` rows price tokens |
| `rate.input_per_m`, `output_per_m`, `cached_per_m`, `cache_write_per_m` | USD per 1,000,000 tokens; a missing band means "no published rate", never free |
| `rate.lane_rates.<lane>` | per-lane exception (`input_per_m`, `output_per_m`, `cached_per_m`); the only lane in use is `google-genai` |
| `rate.tiers[]` with `when: {"dimension": "total_input_tokens", "gt": N}` | long-context band; parsed, never applied by the loop (below) |

`seller_rates.dashscope[]`: `{id, input_per_m, output_per_m, cached_per_m?, cache_write_per_m?}`.
`scheduled_rates.csv`: `#` comments, one header, then `id, effective_from (YYYY-MM-DD, UTC),
input, output, cached, reason, audio_input, audio_cached`; cells like `$1.50`; a blank or zero
cell leaves that band unchanged. `model_aliases.csv`: `#` comments, header, `alias,model`.

**Lookup** (`model` = the session's model id; `seller` from 1.5). First answer wins:

1. **Operator override** (SHOULD): if the host supplied a price for exactly this model string
   (case-sensitive, no normalisation), use it. Its cache bands are absent unless the operator gave
   them (`providers.toml` keys `price_in`, `price_out`, `price_cache_read`, `price_cache_write`;
   both `price_in` and `price_out` are needed for any override).
2. A seller of `ollama` is looked up as "no seller" (the maker's list price).
3. **Alias**: if `model` exactly equals an alias in `model_aliases.csv`, continue with its target
   (`canonical`); else `canonical` = `model`.
4. **Key** = normalise(`canonical`): trim; ASCII-lowercase; drop one trailing `:cloud`; keep only
   the text after the last `/`; then drop one dated pin at the end, tested in this order:
   `-YYYY-MM-DD` (length > 11), `-YYYYMMDD` or `@YYYYMMDD` (length > 9), `-NNNN` (4 digits, length
   > 5). Examples: `ZHIPU/GLM-5.3` → `glm-5.3`; `glm-5.3:cloud` → `glm-5.3`; `gpt-4o-2024-08-06` →
   `gpt-4o`; `claude-haiku-4-5-20251001` → `claude-haiku-4-5`; `qwen3.8-max-0902` →
   `qwen3.8-max`; `glm-5.2` and `qwen3.8-max` unchanged; `gemma3:1b` unchanged (only `:cloud` is
   dropped). A `model@route` suffix never reaches pricing: lane resolution splits it off.
5. **Candidates** = rows whose normalised `id` equals the key, `unit` is `per_token` and
   `input_per_m` is present, in file order.
6. **By seller:**

| Seller | Row used | Lane exception |
|---|---|---|
| none | first candidate on a maker route | none (base rates) |
| `anthropic`, `openai`, `xai`, `deepseek`, `zai` | first candidate whose `provider` is `Anthropic`, `OpenAI`, `xAI`, `DeepSeek`, `Z.ai` respectively, on a maker route | none |
| `gemini` | first candidate with provider `Google` on a maker route | `google-genai` |
| `dashscope` (SHOULD) | the `seller_rates.dashscope` entry whose normalised id equals the key (its four rates verbatim, no schedule); else the `Qwen` maker row | none |
| `vertex` (SHOULD) | the row keyed `vertex-<key>` (any `per_token` row); else a row whose `id` equals `canonical` exactly on route `vertex-maas` or `vertex-native`; else the `Google` maker row | none |
| `cloudflare` (SHOULD) | a row whose `id` equals `canonical` exactly on route `cloudflare`; else, only when `canonical` is `anthropic/…`, `openai/…`, `xai/…` or `google/…`, that maker's row for the bare id (for `anthropic/`, dots become dashes: `claude-opus-5.5` → `claude-opus-5-5`) with every rate × 1.05; else none | none |
| anything else (`moonshot`, an unknown name) | none: unpriced | |

7. **Schedule** (SHOULD): if `scheduled_rates.csv` has a line for the chosen row's exact `id`
   and the host's current UTC date (string compare, `YYYY-MM-DD`) is ≥ its `effective_from`,
   its non-blank input, output and cached replace the row's base rates AND the lane exception's.
8. **Lane exception**: when the seller uses one and the row has it, its present bands replace the
   base bands. Cache write is the row's `cache_write_per_m` × (lane input ÷ base input) when a
   lane input exists and base input > 0, else × 1.
9. The answer is four rates: input, output, cache read (optional), cache write (optional).

Long-context bands are NOT applied: the loop always bills at the base (or lane) rates, whatever
the prompt size. v1 MUST do the same to match goldens. [accretion] [open] O2.

Another seller's row is never borrowed: `deepseek-v4-pro` on seller `zai` is unpriced, not
priced at DeepSeek's rate.

**Rows a v1 user hits** (USD per 1M tokens: input / output / cache read / cache write; `—` = not
published). Maker rows unless marked.

| Family | Rows |
|---|---|
| Gemini (`Google`, route `google-genai`; none publish cache write) | `gemini-4-hydrogen` 1.5/7.5/0.075; `gemini-4-neon` 3/15/0.15; `gemini-4-argon`, `gemini-4-carbon` 4/20/0.2 (lane `google-genai` 2/10/0.1, ended by schedule 2026-12-01); `gemini-3.6-flash`, `gemini-3.7-flash`, `gemini-3.8-flash` 1.5/7.5/0.15 (lane `google-genai` 0.75/3.75/0.075 until the schedule's 2027-01-01, which sets both to 1.5/7.5/0.15); `gemini-3.5-flash` 1.5/9/0.15; `gemini-3.5-flash-lite` 0.3/2.5/0.03; `gemini-3.1-flash-lite` 0.25/1.5/0.025; `gemini-3.1-pro-preview` 2/12/0.2 (band >200k: 4/18/0.4); `gemini-3-flash-preview` 0.5/3/0.05; `gemini-2.5-pro` 1.25/10/0.125 (band >200k: 2.5/15/0.25); `gemini-2.5-flash` 0.3/2.5/0.03; `gemini-2.5-flash-lite` 0.1/0.4/0.01; `gemini-flash-latest` 1.5/9/0.15; `gemini-flash-lite-latest` 0.25/1.5/0.025; alias `gemini-pro-latest` → `gemini-3.1-pro-preview` |
| DeepSeek (`DeepSeek`, `direct`) | `deepseek-chat`, `deepseek-reasoner`, `deepseek-flash`, `deepseek-v4-flash` 0.3/1.2/0.006/—; `deepseek-v4-pro` 1.32/3.96/0.044/—; alias `deepseek-latest` → `deepseek-v4-pro`. Vertex MaaS: `deepseek-ai/deepseek-v4.1-flash-maas` 0.3/1.2/0.03/— |
| GLM (`Z.ai`, `direct`) | `glm-5.3` 1.4/4.4/0.26/—; `glm-5.3-flash` 0.15/0.5/0.03/—; `glm-5.2`, `glm-5.1` 1.4/4.4; `glm-5-turbo` 1.2/4; `glm-5` 1/3.2; `glm-5v-turbo` 1.2/4; `glm-4.7`, `glm-4.6`, `glm-4.5` 0.6/2.2; `glm-4.7-flashx` 0.07/0.4; `glm-4.6v` 0.3/0.9; `glm-4.6v-flashx` 0.04/0.4; `glm-4.5-air` 0.2/1.1; `glm-4.5-airx` 1.1/4.5; `glm-4.5-x` 2.2/8.9; `glm-4-32b-0414-128k` 0.14/0.14; alias `glm-latest` → `glm-5.3` |
| Qwen (`Qwen`, `direct`) | `qwen3.8-max-0902` (key `qwen3.8-max`; aliases `qwen3.8-max`, `qwen3.8-max-2026-09-02`) 2/6/0.25/—; `qwen4-max` 1.5/4.5/0.075/—; `qwen3.8-flash` 0.15/0.47/0.016/—; `qwen3.7-plus` 0.4/1.6/0.04; `qwen3.6-flash` 0.25/1.5/0.025; `qwen3-coder-plus` 1/5/0.1; `qwen3-coder-flash` 0.3/1.5/0.03; `qwen-turbo` 0.05/0.2/0.005; `qwen-vl-max` 0.8/3.2/0.08; `qwen3.5-omni-plus` 1.4/8.3; `qwen3.5-omni-flash` 0.4/2.2; `qwen3-omni-flash` 0.43/3.06; `qwen-omni-turbo` 0.07/0.63; `dashscope-glm-5.2` 1.4/4.4 |
| DashScope seller rates (seller `dashscope` only) | `qwen4-max` 1.5/4.5/0.075/1.875; `qwen3.8-max` 2/6/0.25/2.5; `qwen3.8-flash` 0.15/0.47/0.016/0.2; `qwen3.8-27b` 0.5/3/0.1/—; `qwen3-coder-next` 0.8/4/—/—; `glm-5.3` 1.4/4.4/0.26/—; `glm-5.2` 1.4/4.4/0.28/—; `glm-5.2-fast` 2.8/8.8/0.56/—; `glm-5.1` 1.4/4.4/0.26/—; `kimi-k3` 3/15/0.3/—; `deepseek-v4-pro` 2.4/4.8/0.2/— |
| Kimi | no maker row and no `moonshot` mapping: unpriced on Moonshot's API and on any maker lookup. Priced only as DashScope's `kimi-k3` (above) or Cloudflare's `@cf/moonshotai/kimi-k2.6` 0.95/4/0.16/— |
| gpt-oss | not on the card: unpriced on every lane |
| Cloudflare (`cloudflare`) | `@cf/zai-org/glm-5.2` 1.4/4.4/0.26; `@cf/google/gemma-4-26b-a4b-it` 0.1/0.3; `@cf/meta/llama-3.3-70b-instruct-fp8-fast` 0.293/2.253; `@cf/nvidia/nemotron-3-120b-a12b` 0.5/1.5 |
| Golden examples elsewhere | `gpt-6-astra` 10/50/1/12.5 (alias `gpt-latest`); `gpt-5.6-luna` 0.2/1.2/0.02/0.25; `claude-opus-5-5` 4/20/0.2/5; `claude-fable-5-1` 10/50/0.25/12.5; `grok-4.7` 2/6/0.5/— |

The card carries 228 rows (167 `per_token`) plus 11 seller rates; the rest (Anthropic, OpenAI,
xAI, Vertex Claude, media) follow the same schema.

### 1.5 Seller from the lane (MUST)

The seller comes from the backend, never from the model id.

| Lane | Seller |
|---|---|
| Anthropic API, no custom base URL | `anthropic` |
| Vertex | `vertex` |
| Cloudflare | `cloudflare` |
| Quantum gateway | none (its receipt prices the call; the ledger row's `lane` is `quantum`) |
| OpenAI chat, OpenAI Responses, Gemini Interactions, Anthropic with a base URL | from the URL, below |

URL rule: lowercase the whole URL, then the first substring match wins: `dashscope` or
`maas.aliyuncs.com` → `dashscope`; `api.deepseek.com` → `deepseek`; `api.grok.com` or `api.x.ai` → `xai`;
`anthropic.com` → `anthropic`; `api.openai.com` → `openai`; `aiplatform.googleapis.com` →
`vertex`; `generativelanguage.googleapis.com` → `gemini`; `api.z.ai` → `zai`; `moonshot` →
`moonshot`; `cloudflare.com` → `cloudflare`; `ollama.com` or a local host → `ollama`; else none.
A local host is the host part (after `http://`/`https://`, up to `/` or `:`, or inside `[…]`)
equal to `localhost`, `127.0.0.1`, `0.0.0.0`, `::1`, or ending in `.localhost`.

Consequence for goldens: `--base-url http://127.0.0.1:PORT/...` is seller `ollama`, priced at the
maker's base list price (no lane exception), and metered (the endpoint lane is never a
subscription lane). An unrecognised host (seller none) is priced the same way, at the maker's
list price. [accretion] (a Rust comment says an unrecognised host "is never guessed into another
seller's price"; the lookup with no seller returns the maker's.)

### 1.6 Cost source: the bill (MUST)

Decided per call, first match wins:

1. **Included**: the lane is a subscription lane (1.7). Books $0. Flags: estimate true, unpriced
   false, even when no price exists.
2. **Reported**: the call's usage extras hold `cost_ticks` as a non-negative integer (or any
   JSON number). USD = ticks ÷ 10,000,000,000 (10^10 ticks = $1, the gateway ledger's scale).
   Authoritative: no table may override it, it applies even when the model is unpriced, and a
   present 0 means the call settled free. Flags: estimate false, unpriced false. A
   non-numeric value (`"lots"`) is ignored and the next rule applies. A negative number would
   book negative dollars (unguarded in Rust).
3. **Unknown**: no price from 1.4. Books $0. Flags: estimate true, unpriced true.
4. **Estimated**: books the formula below. Flags: estimate true, unpriced false.

**Formula** (f64 throughout, evaluated in exactly this order, one division at the end, so v1
reproduces the Rust bits):

```
cost = ( fresh × input
       + cache_read  × (cache_read_rate  if published else input)
       + cache_write × (cache_write_rate if published else input × 1.25)
       + output × output_rate ) ÷ 1,000,000
```

The fallbacks are meant as upper bounds (every published write rate on the card is 1.25 × its
input, except DashScope's `qwen3.8-flash`, 0.2 on 0.15). The Rust also computes whether a
fallback was used and then discards it. [accretion] A second pricing path in the Rust (fleet usage readers, not the loop) falls back
to 1.0 × input for writes; the loop's 1.25 is the one on the wire. [accretion]

**Worked example A** (golden `usage_cache`, OpenAI chat, `--base-url` 127.0.0.1, model
`deepseek-chat` → 0.3 / 1.2 / 0.006 / —). Wire: `prompt_tokens` 5000, `completion_tokens` 7,
`total_tokens` 5007, `prompt_tokens_details.cached_tokens` 4000,
`cache_creation_input_tokens` 600. Bands: fresh 1000, read 4000, write 600, output 7.
Cost = (1000×0.3 + 4000×0.006 + 600×0.375 + 7×1.2) ÷ 10^6 = (300 + 24 + 225 + 8.4) ÷ 10^6 =
**0.0005574**. `context_tokens` 5600.

**Worked example B** (every band published). Model `gpt-6-astra` (10 / 50 / 1 / 12.5) on a local
OpenAI-chat endpoint. Wire: `prompt_tokens` 12000, `completion_tokens` 800, `total_tokens`
12800, `prompt_tokens_details.cached_tokens` 10000, `cache_creation_input_tokens` 1000,
`completion_tokens_details.reasoning_tokens` 300. Total balances, so reasoning is inside output.
Bands: fresh 2000, read 10000, write 1000, output 800, reasoning 300. Cost = (20000 + 10000 +
12500 + 40000) ÷ 10^6 = **0.0825**. `context_tokens` 13000.

**Worked example C** (Gemini Interactions). Model `gemini-4-hydrogen` (1.5 / 7.5 / 0.075 / —).
Usage: `total_input_tokens` 12000, `total_cached_tokens` 10000, `total_output_tokens` 500,
`total_thought_tokens` 300. Bands: fresh 2000, read 10000, write 0, output 800, reasoning 300.
Cost = (3000 + 750 + 0 + 6000) ÷ 10^6 = **0.00975**.

**Worked example D** (reported, golden `quantum_plain_text`). `cost_ticks` 15000 → **1.5e-6**
USD, `cost_is_estimate` false, whatever the card says.

### 1.7 Subscription lanes (SHOULD)

A flat-fee or own-hardware lane (the host says so; in Rust the lanes named `ollama`, `local`,
`ollama-cloud`) books no money: every call is Included. Instead a display-only running estimate
rides `usage.cost_usd`:

- Seeded when the turn opens: (session `tokens_in` × input + session `tokens_out` × output) ÷
  10^6 at the lane's price; 0 when unpriced. Cache bands are ignored here, while the per-call
  growth below prices them. [accretion]
- Each call adds the formula's value when a price exists, else nothing.
- `call.cost_usd` is 0, `cost_is_estimate` true, `cost_unpriced` false.
- The estimate never reaches the ledger or the dollar ceiling.

### 1.8 Pre-flight estimate (SHOULD)

When a new user message starts a turn (not on a resume after a confirmation or job):

- input_tokens = ceil(chars ÷ 3.8) + 1,600 per base64 image block, where chars = the character
  count of the user message's content blocks serialised as compact JSON with every image's
  base64 `data` string removed. A plain-text message P with nothing to escape has
  27 + len(P) chars (`[{"type":"text","text":""}]` is 27). Documents (PDFs) are not images:
  their base64 counts as characters.
- approx_cost = input_tokens × input rate ÷ 10^6, using the same seller and price lookup as the
  loop. No price → no event.
- Emitted only when approx_cost > 0.10 USD (strict). Order: `session`, then `estimate`, then the
  loop's events. Not configurable from the CLI.

To make a golden emit it: model `gpt-6-astra` ($10/M input) on a local endpoint with a
40,000-character ASCII prompt → chars 40,027 → `input_tokens` 10534, `approx_cost` 0.10534
(assuming the CLI passes the prompt through unchanged as the message text).

### 1.9 Budgets (MUST)

Both checks run at the top of every loop iteration, after queued operator messages are folded
in and BEFORE the model call; nothing is checked mid-call. The call that crosses a limit always
completes, is booked and emits its `usage`; its tools run; the next iteration stops. A turn whose
last call ends with `end_turn` is never stopped by budget.

1. **Token budget** (host-set per session; absent or 0 = none): when session `tokens_out` ≥
   budget → `error` "Session token budget reached — raise it in Settings to continue." then
   `done` `{"reason":"budget"}`.
2. **Dollar ceiling** (`--max-cost USD`, else the host's `AGENT_MAX_COST_USD`; absent or ≤ 0 =
   none): when the session's booked cost ≥ ceiling → `error` "Session cost ceiling reached
   ($<spent to 4 places> of $<ceiling to 2 places>) — raise --max-cost / AGENT_MAX_COST_USD to
   continue." then `done` `{"reason":"budget"}`. Booked cost is seeded from the host's ledger
   total for the session, so a resumed session that is already over stops before any model call
   (`session`, optional `estimate`, `error`, `done`).

Booked cost counts Reported and Estimated calls only: unpriced calls and subscription lanes add
nothing, so they can never trip the ceiling. [open] O6.

Parsing the ceiling: trim, strip leading `$` characters, parse a decimal float; it must be finite
and > 0. A bad `--max-cost` is an argument error ("--max-cost needs a positive dollar amount, got
'<v>'"); a bad environment value silently means no ceiling. The flag beats the environment.

### 1.10 Where the Rust estimates tokens

Every token count on `usage`, `call`, the ledger and the `--json` report comes from the server's
usage object. v1 MUST NOT estimate any of them. The Rust estimates only where no server count can
exist yet:

| Where | Rule | v1 |
|---|---|---|
| `estimate` event | ceil(chars ÷ 3.8), 1,600 per image | SHOULD, as 1.8 |
| history size for compaction triggers and plans; context-file and hand-off budgets | ceil(chars ÷ 3.8), 1,600 per image; calibrated against the server's reported prompt size after each call | owned by the compaction/context spec |
| `generating.est_tokens`, `tool_input_progress.est_tokens` | streamed chars ÷ 4 (integer), plus quiet time at the observed rate | display only, owned by the streaming spec; always labelled an estimate |

### 1.11 Host inputs

| Input | Rust source | Used for |
|---|---|---|
| today's UTC date `YYYY-MM-DD` | system clock, per lookup | scheduled rate changes |
| dollar ceiling | `--max-cost`, else env `AGENT_MAX_COST_USD` | 1.9 |
| token budget | per-session setting from the embedding app | 1.9 |
| operator price override | `providers.toml` of the active provider | 1.4 step 1 |
| subscription lane flag | resolved lane name | 1.6, 1.7 |
| lane kind and base URL | lane configuration | 1.5 |
| session `tokens_in` / `tokens_out` at turn start | stored session record | cumulative fields |
| session booked cost at turn start | sum of the ledger's `cost_usd` for the session | cumulative `cost_usd`, ceiling |
| monotonic time | process clock | `ttft_ms`, `duration_ms` |

### 1.12 Open questions [open]

- **O1** Vendor the gateway's card files verbatim into v1 (exact parity, but someone must sync
  them), or compile a reduced table (which rows)?
- **O2** Long-context bands: keep the Rust's base-rate-only bill (matches goldens; under-bills a
  >200k/272k prompt by up to 2×) or apply the band once the prompt size exceeds it?
- **O3** OpenAI chat: cache write is added on top of `prompt_tokens`. Right for the sellers v1
  targets, or is their `prompt_tokens` already inclusive of cache writes?
- ~~O4~~, ~~O5~~ Resolved 15 Dec 2026 against the gateway source (above).
- **O6** Unpriced calls and subscription lanes never advance the dollar ceiling. Keep, or refuse
  `--max-cost` on a lane that cannot meter?

## 2. Wire examples

Masks: `<MS>` for `ttft_ms` and `duration_ms`. The goldens below are as recorded.

OpenAI chat, priced, cache read and write (`usage_cache`, model `deepseek-chat`):

```
{"type":"usage","tokens_in":5600,"tokens_out":7,"context_tokens":5600,"cache_read":4000,"cost_usd":0.0005574,"cost_is_estimate":true,"cost_unpriced":false,"ttft_ms":<MS>,"call":{"model":"deepseek-chat","input_tokens":1000,"cache_read":4000,"cache_write":600,"output_tokens":7,"cost_usd":0.0005574,"duration_ms":<MS>,"stop_reason":"end_turn"}}
```

OpenAI chat, unpriced model, reasoning reported (`thinking`, model `conf-model`):

```
{"type":"usage","tokens_in":130,"tokens_out":25,"context_tokens":130,"cache_read":0,"cost_usd":0.0,"cost_is_estimate":true,"cost_unpriced":true,"ttft_ms":<MS>,"call":{"model":"conf-model","input_tokens":130,"cache_read":0,"cache_write":0,"output_tokens":25,"reasoning_tokens":20,"cost_usd":0.0,"duration_ms":<MS>,"stop_reason":"end_turn"}}
```

Quantum gateway, two calls (`quantum_tool_call`): cumulative fields grow, `call` does not.

```
{"type":"usage","tokens_in":2000,"tokens_out":15,"context_tokens":2000,"cache_read":0,"cost_usd":3e-6,"cost_is_estimate":false,"cost_unpriced":false,"ttft_ms":<MS>,"call":{"model":"gemini-3.8-flash","input_tokens":2000,"cache_read":0,"cache_write":0,"output_tokens":15,"cost_usd":3e-6,"duration_ms":<MS>,"stop_reason":"tool_use"}}
{"type":"usage","tokens_in":6000,"tokens_out":21,"context_tokens":4000,"cache_read":1900,"cost_usd":3.9e-6,"cost_is_estimate":false,"cost_unpriced":false,"ttft_ms":<MS>,"call":{"model":"gemini-3.8-flash","input_tokens":2100,"cache_read":1900,"cache_write":0,"output_tokens":6,"cost_usd":9e-7,"duration_ms":<MS>,"stop_reason":"end_turn"}}
```

The gateway `usage` frame of golden `quantum_plain_text` (books fresh 1200, read 1000, output 3,
reasoning 4, $1.5e-6 reported):

```
data: {"type":"usage","input_tokens":1200,"output_tokens":3,"reasoning_tokens":4,"cached_tokens":1000,"cost_ticks":15000}

```

Pre-flight estimate (1.8):

```
{"type":"estimate","input_tokens":10534,"approx_cost":0.10534}
```

Ceiling reached at the top of the second iteration (`--max-cost 0.000001`; the first call booked
3e-6 and asked for a tool, whose events come first):

```
{"type":"error","message":"Session cost ceiling reached ($0.0000 of $0.00) — raise --max-cost / AGENT_MAX_COST_USD to continue."}
{"type":"done","reason":"budget"}
```

`--json` report `usage` block (the CLI host's summary of one run): `input` and `output` are the
run's deltas of `tokens_in`/`tokens_out`; `cache_read` is the sum of per-call `cache_read`;
`cost_usd` is the sum of each event's `cost_usd` minus the previous event's (seeded from the
stored session on `--session`); `cost_unpriced` is true if any call was.

```
"usage":{"input":6000,"output":21,"cache_read":1900,"cost_usd":3.9e-6,"cost_unpriced":false}
```

Numbers are JSON numbers that parse to the identical f64; Rust prints the shortest round-trip
form (`3e-6`, `0.0005574`, `0.0`). The harness re-serialises, so notation is free, the value is
not.

## 3. Invariants

- Per-call fields (`context_tokens`, `cache_read`, `cost_is_estimate`, `cost_unpriced`,
  `ttft_ms`, everything in `call`) never carry session totals; `tokens_in`, `tokens_out` and
  `cost_usd` never carry one call's figure (except on the first call of a fresh session, where
  they coincide).
- `call.input_tokens + call.cache_read + call.cache_write == context_tokens`.
- Between two consecutive `usage` events of one session with no compaction call between them:
  Δ`tokens_in` = `context_tokens`, Δ`tokens_out` = `call.output_tokens`, and on a metered lane
  Δ`cost_usd` = `call.cost_usd` (f64 addition).
- `cost_unpriced` true ⇒ `cost_is_estimate` true and `call.cost_usd` = 0.
- `cost_is_estimate` false ⇔ the call carried `cost_ticks` and the lane is not a subscription
  lane.
- `call.reasoning_tokens` ≤ `call.output_tokens` whenever reported.
- A price is never borrowed from another seller; an unknown price is never a guess and never $0
  presented as a price.
- `done{"reason":"budget"}` is always immediately preceded by its `error`.

## 4. Numbers

| What | Value |
|---|---|
| ticks per USD | 10,000,000,000 |
| rate unit | USD per 1,000,000 tokens |
| cache-read fallback | 1.0 × input rate |
| cache-write fallback | 1.25 × input rate |
| Cloudflare third-party fee | × 1.05 on every rate |
| pre-flight chars per token | 3.8 (ceil) |
| pre-flight tokens per image | 1,600 |
| pre-flight threshold | 0.10 USD, strict greater-than |
| progress chars per token | 4 (integer division) |
| ceiling message formats | spent to 4 decimals, ceiling to 2, correctly rounded |
| card size | 228 rows, 167 `per_token`, 11 DashScope seller rates, card from gateway `b8cf5b1` |
| scheduled changes | 8; for chat rows on a maker lookup with no lane they change no value |
| long-context thresholds on the card (unused by the loop) | `total_input_tokens` > 200,000 (Gemini Pro, Grok), > 272,000 (GPT 5.4+), > 100,000 (Claude Haiku 5.5; 99,999 on Vertex) |

## 5. Errors

- Malformed or missing usage: never an error; the call books zero bands (1.1).
- `cost_ticks` that is not a number: ignored, falls back to the table.
- Unpriced model: not an error; `cost_unpriced` true and the money is unknown.
- `--max-cost` unparsable or ≤ 0: argument error before the run (exact text in 1.9).
- Budget stops: `error` + `done{"reason":"budget"}` (1.9); the `--json` report then has
  `"ok": false` and `"outcome": "budget"`.

## 6. Left out of v1

- Media meters (video seconds, image tiers, TTS characters, transcription seconds): agent turns
  never produce them.
- Audio input rates (`modality_rates.csv`): the loop never prices audio.
- The usage parser's diagnostics (vendor-total reconciliation messages, impossible-cache warnings,
  inconsistent text/reasoning split, unrecognised-shape detection): they only feed a debug log.
  v1 keeps only the reasoning-beside-output test that changes `output`.
- DashScope `plugins.search.count` (per-call search fees): parsed, never priced.
- Long-context band application, unless O2 says otherwise.
- The rate card's non-cost answers (context windows, output ceilings, chat-model lists, Claude
  ordering, deprecated-model replacements, maker-of-model): other spec areas or the TUI.
- Re-pricing stored rows at read time (fleet usage readers): not the runtime's job.
- Quantum `/chat/estimate` reservation: unused by the loop.

## 7. Sources (reviewer only)

- 1.1 canonical shape: `crates/agent-core/src/types.rs:335-386` (`Usage`, `total_input`);
  zero usage default: `dialects/openai_chat.rs:765-777`, `stream.rs:385-390`.
- 1.2 OpenAI chat: `dialects/openai_chat.rs:284` (`include_usage`), `:578-583`, `:801-838`
  (`usage_from_chat`); field rules `crates/token-usage/src/lib.rs:151-196` (`TokenUsage::parse`),
  `:227-243` (`reasoning_is_additional`, `generated`), `:341-349` (`pick`). Interactions:
  `dialects/gemini_interactions.rs:627-630`, `:745-777`. generateContent:
  `dialects/generate_content.rs:407-408`, `:667-686`. Quantum: `dialects/quantum.rs:772-787`;
  SDK decode `quantum-sdk-rs@9b5b1aa src/chat.rs:990-999` (`cost_ticks.unwrap_or(0)`), doc
  `:463-470`. Anthropic: `stream.rs:161-166`, `:385-390`, `:552-569` (`replace_usage_snapshot`).
  Responses: `dialects/openai_responses.rs:792-848`. `--api-format gemini` → Interactions:
  `driver.rs:1253-1256`, `backend.rs:992-997`.
- 1.3: `agent_loop.rs:2257-2410` (booking, `InteractionRecord`, `AgentEvent::Usage`),
  `:851-855` (`reasoning_tokens`), `:861-925` (`recorded_lane`, `build_detail`), `:3617-3676`
  (`record_compaction_usage`), `:2040-2215` (replays and reasoning-loop cut skip booking),
  `:660-663` (`ttft_ms`), `:1710` (`started`); `events.rs:84-128` (`CallUsage`), `:310-362`
  (`Usage` event).
- 1.4: `crates/model-pricing/src/lib.rs:41-46` (embedded files), `:159-204` (`book`),
  `:240-249` (`dollars`), `:301-419` (`rates_on`), `:424` (`CLOUDFLARE_CREDIT_FEE`),
  `:448-457` (`maker_for`), `:604-606` (`is_maker_route`), `:611-692` (`resolve`,
  `apply_scheduled`), `:859-900` (`normalise`, `strip_pin`), `:283-295` (`for_input`, never
  called outside the crate); `options.rs:35-40`, `:355-370` (`AgentOptions::price`);
  `byo.rs:229-247` (`price_from`), `:563-575` (`apply_price_overrides`); data
  `crates/model-pricing/data/{pricing.json,scheduled_rates.csv,model_aliases.csv,SOURCE}`;
  stale two-tier comments `events.rs:344-346`, `backend.rs:267-268`, `:322-325`, `byo.rs:559`;
  replaced in commit `1ab71428`. Second write fallback: `model-pricing/src/usage.rs:71-80`.
- 1.5: `seller.rs:14-35`; `model-pricing/src/lib.rs:905-949` (`seller_for_url`, `is_local`).
- 1.6: `backend.rs:238-296` (`Bill`), `:298-319` (`provider_cost_usd`), `:333-368`
  (`call_bill`, `reported_cost_usd`); tests `:2780-2930`; loop test
  `tests/loop_units.rs:2121-2168`.
- 1.7: `options.rs:57-64`, `agent.rs:1561-1572` (`seeded_estimate`), `agent_loop.rs:2286-2289`,
  `:2385-2389`; flat-rate names `driver.rs:576-578`; endpoint lane never flat
  `agent-cli/src/lib.rs:1744`.
- 1.8: `agent.rs:752-768`, `:800-808`; `backend.rs:379-433` (`estimate_text_tokens`,
  `IMAGE_ESTIMATE_TOKENS`, `estimate_content_tokens`, `tally_images`); `options.rs:197`
  (threshold 0.1); `agent.rs:1779-1810` (`build_user_content`).
- 1.9: `agent_loop.rs:1474-1509`, `:4014-4019` (`fail`); `options.rs:66-70`, `:227-238`
  (`max_cost_from_env`, `parse_max_cost`); `agent-cli/src/lib.rs:588-592`, `:2172`.
- 1.10: `compaction.rs:135-150`, `agent_loop.rs:640-656`, `:760`, `events.rs:185-215`,
  `context_files.rs:248-257`, `carryover.rs:88`.
- 2 `--json`: `agent-cli/src/lib.rs:1122-1137`, `:2297-2313`, `:3008-3024`, `:3241-3257`;
  journal `:3120-3170`.
