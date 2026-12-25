# zig_ai_server billing: mutation record

Each row applied one edit from `tests/mutations/billing.json` to a clean copy, ran
`zig build test`, and counts only because the build failed with the named test in
its output. The unmutated tree passes. Zig 0.17.0-p1, 2026-12-23.

**Result: 36 of 36 mutations went red as expected.**

Replay, from `programs/zig_ai_server`:
`zig run ../http_sentinel/tools/mutate.zig -- <zig> <cache-dir> [record.md] [id-prefix]`

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| BILL-cached-at-full | billing | `src/billing.zig` | test | Anthropic's worked example: 50,000 in | red |
| BILL-cached-on-top | billing | `src/billing.zig` | test | Anthropic's worked example: 50,000 in | red |
| BILL-write-at-input | billing | `src/billing.zig` | test | a cache write costs 1.25 times plain input | red |
| BILL-read-unclamped | billing | `src/billing.zig` | test | impossible counts | red |
| BILL-write-unclamped | billing | `src/billing.zig` | test | impossible counts | red |
| BILL-round-down | billing | `src/billing.zig` | test | a fraction of a tick | red |
| BILL-unknown-free | billing | `src/billing.zig` | test | a model without token prices is an error | red |
| BILL-image-model-free | billing | `src/models.zig` | test | a model without token prices is an error | red |
| BILL-missing-charge-refunds | billing | `src/billing.zig` | test | settling: the charge comes off | red |
| BILL-reserve-plain | billing | `src/billing.zig` | test | the reservation covers a prompt | red |
| BILL-no-usage-free | billing | `src/billing.zig` | test | a reply without usage is estimated | red |
| BILL-output-no-usage | billing | `src/billing.zig` | test | a reply without usage is estimated | red |
| BILL-gemini-thoughts | billing | `src/billing.zig` | test | Gemini: the prompt count includes | red |
| BILL-gemini-cached | billing | `src/billing.zig` | test | Gemini: the prompt count includes | red |
| BILL-chat-cached | billing | `src/billing.zig` | test | xAI's usage example | red |
| BILL-chat-reasoning | billing | `src/billing.zig` | test | chat completions: reasoning found only | red |
| BILL-reserve-error | billing | `src/billing.zig` | test | a model without token prices is an error | red |
| RATE-no-cached-rate | billing | `src/models.zig` | test | a provider without a cached rate | red |
| RATE-no-write-rate | billing | `src/models.zig` | test | a provider without a cached rate | red |
| RATE-long-ignored | billing | `src/models.zig` | test | long prompts: the higher rates | red |
| RATE-long-edge | billing | `src/models.zig` | test | long prompts: the higher rates | red |
| RATE-discount-off | billing | `src/models.zig` | test | DeepSeek's usage example | red |
| RATE-peak-hours | billing | `src/models.zig` | test | DeepSeek's peak hours | red |
| RATE-peak-weekday | billing | `src/models.zig` | test | DeepSeek's peak hours | red |
| RATE-2027 | billing | `src/models.zig` | test | Gemini 3.8 Flash is half price | red |
| RETIRED-ignored | billing | `src/models.zig` | test | retired names: refused from their date | red |
| RETIRED-early | billing | `src/models.zig` | test | retired names: refused from their date | red |
| RETIRED-unknown-ok | billing | `src/models.zig` | test | retired names: refused from their date | red |
| TABLE-alias-price | billing | `src/models.csv` | test | an alias the provider still serves | red |
| TABLE-duplicate | billing | `src/models.csv` | test | the tables: rates in order | red |
| TTS-xai-body | billing | `src/audio.zig` | test | speech request bodies | red |
| STT-usage-seconds | billing | `src/audio.zig` | test | transcription cost: by the duration | red |
| VISION-cached | billing | `src/vision.zig` | test | vision cost: cached input | red |
| VISION-no-usage | billing | `src/vision.zig` | test | vision cost: cached input | red |
| LIST-invalid-json | models | `src/models.zig` | test | the model list gives a deprecated model's | red |
| LIST-no-date | models | `src/models.zig` | test | the model list gives a deprecated model's | red |
| STRIPE-any-age | webhook | `src/stripe.zig` | test | a webhook is accepted within five minutes | red |
| STRIPE-unsigned | webhook | `src/stripe.zig` | test | a webhook is accepted within five minutes | red |
| STRIPE-first-v1-only | webhook | `src/stripe.zig` | test | a webhook is accepted within five minutes | red |
| STRIPE-other-scheme | webhook | `src/stripe.zig` | test | a webhook is accepted within five minutes | red |
| MAAS-schema-unchecked | json | `src/vertex.zig` | test | a tool schema that is not one JSON document | red |
| MAAS-tool-choice | json | `src/vertex.zig` | test | tool names, descriptions and the tool choice | red |
| CHAT-tool-name | json | `src/chat.zig` | test | ids, model and tool calls from a provider | red |
| AGENT-arguments-unchecked | json | `src/agent.zig` | test | a tool call becomes one JSON object | red |
| PAY-no-duplicate-check | payments | `src/store/store.zig` | test | a payment credited before a restart | red |
| PAY-credit-while-damaged | payments | `src/store/store.zig` | test | no payment is credited while stored data | red |
| PAY-id-kept-on-error | payments | `src/store/store.zig` | test | a payment that cannot be recorded | red |
| PAY-wal-error-ignored | payments | `src/store/store.zig` | test | a payment that cannot be recorded | red |
| PAY-replayed-twice | payments | `src/store/store.zig` | test | an entry that is in the WAL twice | red |
| PAY-not-in-snapshot | payments | `src/store/store.zig` | test | a snapshot keeps the payments | red |
| PAY-covered-wal-replayed | payments | `src/store/store.zig` | test | a snapshot keeps the payments | red |
| PAY-marker-ignored | payments | `src/store/store.zig` | test | no payment is credited while stored data | red |
| CREDIT-wal-error-ignored | payments | `src/store/store.zig` | test | a payment that cannot be recorded | red |
| WAL-torn-kept | payments | `src/store/wal.zig` | test | a WAL cut anywhere inside the entry | red |
| WAL-cut-at-wrong | payments | `src/store/wal.zig` | test | what a failed append left behind | red |
| WAL-zeros-as-entry | payments | `src/store/wal.zig` | test | a WAL cut anywhere inside the entry | red |
| WAL-damage-as-torn | payments | `src/store/wal.zig` | test | no payment is credited while stored data | red |
| WAL-torn-as-damage | payments | `src/store/wal.zig` | test | a WAL cut anywhere inside the entry | red |
| WAL-unknown-kind | payments | `src/store/wal.zig` | test | an entry of an unknown kind | red |
| WAL-partial-kept | payments | `src/store/wal.zig` | test | an entry that is written in part | red |
| STRIPE-memory-acked | payments | `src/stripe.zig` | test | a completed checkout is credited once | red |
| STRIPE-failure-status | payments | `src/stripe.zig` | test | a completed checkout is credited once | red |
