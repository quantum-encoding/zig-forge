# http_sentinel mutation record

Every regression test and external anchor was checked by breaking the thing it
guards: `tools/mutate.zig` applied each recorded edit from `tests/mutations/*.json`
to a clean copy, built and ran the test root that holds the expected test (the no-C
gate's own mutations run `zig build test`), and counted the mutation only when the
build failed **and** its output named that test. A mutation that merely stopped the
code compiling does not count. After each group the unmutated tree passed
`zig build test`. Toolchain: Zig 0.17.0-p1, 2026-12-23.

The replay ran in groups by id prefix. The first pass caught 299 of 307. The eight
others showed two missing tests, three missing assertions or inputs, and three entries
aimed at the wrong test or at unused code. Those were corrected and their seven
groups (`CF-`, `GE-`, `RE-`, `N11-`, `X-`, `BATCH-`, `ENG-`) replayed in full.
`BATCH-queue` then depended on thread timing, so its edit now sleeps between the read
and the write.

Entries for speech models and prices were added, and the ones whose code changed
replayed, on the same day.

**Result: 322 of 322 mutations went red as expected.**

Replay: `zig run tools/mutate.zig -- <zig> <cache-dir> [record.md] [file.json | id-prefix]`
from `programs/http_sentinel`.

## `tests/mutations/core.json` — HTTP core, SSRF, SSE, CA, base64, no-C gate

61 of 61 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| H4-prefix-len | H4 | `src/net_policy.zig` | unit | block edges | red |
| H4-cgnat-row | H4 | `src/net_policy.zig` | unit | IANA IPv4 special-purpose registry: Globally Reachable=False | red |
| H4-linklocal-row | H4 | `src/net_policy.zig` | unit | IANA IPv4 special-purpose registry: Globally Reachable=False | red |
| H4-v4mapped | H4 | `src/net_policy.zig` | unit | CPython ipaddress golden: global addresses are allowed | red |
| H4-nat64-embedded | H4 | `src/net_policy.zig` | unit | IANA IPv6 special-purpose registry: Globally Reachable=True | red |
| H4-global-unicast | H4 | `src/net_policy.zig` | unit | IANA IPv6 special-purpose registry: Globally Reachable=False | red |
| H4-6to4-row | H4 | `src/net_policy.zig` | unit | CPython ipaddress golden: every non-global address is refused | red |
| H4-octal | H4 | `src/net_policy.zig` | unit | WHATWG URL IPv4 parser | red |
| H4-hex | H4 | `src/net_policy.zig` | unit | WHATWG URL IPv4 parser | red |
| H4-shorthand | H4 | `src/net_policy.zig` | unit | WHATWG URL IPv4 parser | red |
| H4-trailing-dot-name | H4 | `src/net_policy.zig` | unit | H4 bypass table | red |
| H4-single-label | H4 | `src/net_policy.zig` | unit | H4 bypass table | red |
| H4-internal-suffix | H4 | `src/net_policy.zig` | unit | H4 bypass table | red |
| H4-percent-host | H4 | `src/net_policy.zig` | unit | H4 bypass table | red |
| H4-rebinding-all-answers | H4 | `src/net_policy.zig` | unit | H4: resolver answers are refused if any one is special-purpose | red |
| H4-every-entry-point | H4 | `src/http_client.zig` | unit | H4: public_only refuses a special-purpose target on every entry point | red |
| L3-tchar | L3 | `src/http_client.zig` | unit | RFC 9110 §5.6.2: a header name is exactly 1*tchar | red |
| L3-value-ctl | L3 | `src/http_client.zig` | unit | RFC 9110 §5.5: a header value | red |
| L3-validate-call | L3 | `src/http_client.zig` | unit | refused before any connection | red |
| N1-cross-origin-strip | N1 | `src/http_client.zig` | unit | CVE-2022-27776 | red |
| N1-origin-port | N1 | `src/http_client.zig` | unit | CVE-2022-27776 | red |
| N1-redirect-303 | N1 | `src/http_client.zig` | unit | 303 turns POST into GET | red |
| N1-redirect-307 | N1 | `src/http_client.zig` | unit | 307 and 308 keep the method and the body | red |
| N1-content-fields | N1 | `src/http_client.zig` | unit | 303 turns POST into GET | red |
| N1-redirect-limit | N1 | `src/http_client.zig` | unit | redirect limit | red |
| N1-no-redirect | N1 | `src/http_client.zig` | unit | redirect limit | red |
| N1-downgrade | N1 | `src/http_client.zig` | unit | https may not fall back to http | red |
| N2-duplicate-std-headers | N2 | `src/http_client.zig` | unit | a caller header std also emits is sent once | red |
| M4-trailer | M4 | `src/http_client.zig` | unit | M4: a gzip body that fails to decode | red |
| M4-raw-body | M4 | `src/http_client.zig` | unit | M4: a gzip body that fails to decode | red |
| M4-zlib-trailer | M4 | `src/http_client.zig` | unit | RFC 9110 §8.4.1.2 deflate | red |
| body-cap | I3 | `src/http_client.zig` | unit | max_body_size: an oversized body is an error | red |
| Z3-no-fs-scan | Z3 | `src/http_client.zig` | unit | an HTTPS request never reads the filesystem trust store | red |
| Z3-bundle-replaced | Z3 | `src/http_client.zig` | unit | an HTTPS request never reads the filesystem trust store | red |
| HEAD-status | HEAD | `src/http_client.zig` | unit | HEAD reports the server's real status | red |
| RFC9112-content-length | RFC9112 | `src/http_client.zig` | unit | a POST body is framed by a Content-Length | red |
| RFC9112-extra-headers | RFC9112 | `src/http_client.zig` | unit | request-line is method SP origin-form | red |
| SSE-done-stops | SSE | `src/http_client.zig` | unit | postSseStream: WHATWG example streams | red |
| SSE-error-capture | SSE | `src/http_client.zig` | unit | an error status captures the body | red |
| SSE-stream-decoding | SSE | `src/http_client.zig` | unit | the *StreamToWriter family | red |
| SSE-join-lf | SSE | `src/sse.zig` | unit | WHATWG SSE example 1 | red |
| SSE-one-space | SSE | `src/sse.zig` | unit | WHATWG SSE example 2 | red |
| SSE-cr-eol | SSE | `src/sse.zig` | unit | end-of-line = CRLF / LF / CR | red |
| SSE-bom | SSE | `src/sse.zig` | unit | end-of-line = CRLF / LF / CR | red |
| SSE-eof-discard | SSE | `src/sse.zig` | unit | last block needs a blank line | red |
| SSE-event-name | SSE | `src/sse.zig` | unit | the event field names the event | red |
| CA-expired-skip | Z3 | `src/ca.zig` | unit | a certificate past its Not After is skipped | red |
| CA-no-blocks | Z3 | `src/ca.zig` | unit | malformed blocks are errors | red |
| CA-missing-end | Z3 | `src/ca.zig` | unit | malformed blocks are errors | red |
| B64-alphabet | B64 | `src/encoding/base64.zig` | unit | RFC 4648 §4/§5 alphabets | red |
| B64-standard | B64 | `src/encoding/base64.zig` | unit | RFC 4648 §10: base64 encode and decode | red |
| B64-len-url | B64 | `src/encoding/base64.zig` | unit | §5 + §3.2: base64url without padding | red |
| NOC-extern-c | NOC | `src/sse.zig` | test | no-c-gate: FAIL | red |
| NOC-link-libc | NOC | `build.zig` | test | no-c-gate: FAIL | red |
| NOC-elf-interp | NOC | `build.zig` | test | PT_INTERP=true | red |
| API-with-options-method | API | `src/http_client.zig` | unit | every *WithOptions and *StreamToWriter entry point | red |
| API-stream-method | API | `src/http_client.zig` | unit | every *WithOptions and *StreamToWriter entry point | red |
| API-postStreaming-status | API | `src/http_client.zig` | unit | postStreaming buffers an event stream | red |
| API-download-hops | API | `src/http_client.zig` | unit | downloadLargeFile follows more redirects than the default three | red |
| API-cert-time | API | `src/http_client.zig` | unit | setCertValidationTime pins the validation clock | red |
| API-captureError | API | `src/http_client.zig` | unit | captureError keeps one copy | red |

## `tests/mutations/retry.json` — connections, deadlines, retry, pool, engine, batch runner

84 of 84 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| CONN-bodyless-status | K1 | `src/http_client.zig` | unit | 204 and 304 end at the header section | red |
| CONN-204 | K1 | `src/http_client.zig` | unit | 204 and 304 end at the header section | red |
| CONN-interim | K2 | `src/http_client.zig` | unit | interim 1xx responses are skipped | red |
| CONN-interim-cap | K2 | `src/http_client.zig` | unit | an endless run of 1xx responses | red |
| CONN-resend | K3 | `src/http_client.zig` | unit | is resent once on a new one | red |
| CONN-resend-post | K3 | `src/http_client.zig` | unit | a POST that may have reached the server is never resent | red |
| CONN-resend-twice | K3 | `src/http_client.zig` | unit | an automatic resend that fails is not itself resent | red |
| CONN-poisoned | K4 | `src/http_client.zig` | unit | a connection that failed mid-exchange is not reused | red |
| CONN-excess-bytes | K5 | `src/http_client.zig` | unit | bytes after a complete response are never read | red |
| CONN-redirect-drain | K6 | `src/http_client.zig` | unit | a redirect whose body never ends | red |
| CONN-incomplete-buffered | K7 | `src/http_client.zig` | unit | a body shorter than its Content-Length | red |
| CONN-incomplete-stream | K7 | `src/http_client.zig` | unit | a body shorter than its Content-Length | red |
| CONN-incomplete-sse | K7 | `src/http_client.zig` | unit | a body shorter than its Content-Length | red |
| TIME-client-default | K8 | `src/http_client.zig` | unit | a silent server ends the call with error.Timeout | red |
| TIME-cancel-lost | K9 | `src/http_client.zig` | unit | canceling the task that runs a request | red |
| OUT-sent-before-connect | K10 | `src/http_client.zig` | unit | a refused connection sent nothing | red |
| OUT-sent-reset-per-hop | K10 | `src/http_client.zig` | unit | a POST answered 303 counts as sent | red |
| OUT-date-clock | K10 | `src/http_client.zig` | unit | status and Retry-After of the final response | red |
| OUT-retry-after | K10 | `src/http_client.zig` | unit | status and Retry-After of the final response | red |
| RUN-refcount | K11 | `src/runtime.zig` | unit | clients made by init share one runtime | red |
| API-request-body | K12 | `src/http_client.zig` | unit | every method of RFC 9110 §9.3 the engine sends | red |
| DATE-two-digit-year | D | `src/http_date.zig` | unit | an rfc850 year over 50 years ahead | red |
| DATE-asctime | D | `src/http_date.zig` | unit | the three example dates name the same instant | red |
| DATE-leap | D | `src/http_date.zig` | unit | HTTP-date: calendar edges | red |
| DATE-month-length | D | `src/http_date.zig` | unit | HTTP-date: anything else is refused | red |
| RA-overflow | D | `src/http_date.zig` | unit | Retry-After: hostile values | red |
| RA-past-date | D | `src/http_date.zig` | unit | both Retry-After examples | red |
| RETRY-idempotent-put | R1 | `src/http_client.zig` | unit | the idempotent methods are the safe ones | red |
| RETRY-idempotent-patch | R1 | `src/http_client.zig` | unit | the idempotent methods are the safe ones | red |
| RETRY-post-after-error | R1 | `src/retry/retry.zig` | unit | a POST is sent once when its fate is unknown | red |
| RETRY-post-after-5xx | R1 | `src/retry/retry.zig` | unit | a POST is sent once when its fate is unknown | red |
| RETRY-post-503 | R1 | `src/retry/retry.zig` | unit | a POST is sent once when its fate is unknown | red |
| RETRY-429 | R1 | `src/retry/retry.zig` | unit | a POST is repeated when refused unprocessed | red |
| RETRY-idempotency-key | R1 | `src/retry/retry.zig` | unit | a POST is repeated when refused unprocessed | red |
| RETRY-permanent-error | R1 | `src/retry/retry.zig` | unit | a non-idempotent request is repeated only if nothing was sent | red |
| RETRY-attempts | R2 | `src/retry/retry.zig` | unit | when attempts run out the last response is returned | red |
| RETRY-execute-attempts | R2 | `src/retry/retry.zig` | unit | execute: attempts are bounded | red |
| RETRY-backoff-cap | R3 | `src/retry/retry.zig` | unit | AWS backoff formula | red |
| RETRY-backoff-nan | R3 | `src/retry/retry.zig` | unit | extreme settings give the cap | red |
| RETRY-backoff-exponent | R3 | `src/retry/retry.zig` | unit | request sleeps the jittered backoff | red |
| RETRY-jitter | R3 | `src/retry/retry.zig` | unit | AWS backoff formula | red |
| RETRY-after-ignored | R4 | `src/retry/retry.zig` | unit | Retry-After is a lower bound | red |
| RETRY-after-limit | R4 | `src/retry/retry.zig` | unit | Retry-After is a lower bound | red |
| RETRY-cancel-swallowed | R5 | `src/retry/retry.zig` | unit | cancellation during a backoff | red |
| CB-threshold | R6 | `src/retry/retry.zig` | unit | opens at the threshold | red |
| CB-single-probe | R6 | `src/retry/retry.zig` | unit | opens at the threshold | red |
| CB-status-pure | R6 | `src/retry/retry.zig` | unit | opens at the threshold | red |
| CB-neutral | R6 | `src/retry/retry.zig` | unit | a probe that says nothing about the service | red |
| CB-client-errors | R6 | `src/retry/retry.zig` | unit | client errors do not | red |
| CB-mid-loop | R6 | `src/retry/retry.zig` | unit | an open circuit sends nothing | red |
| RL-spacing | R7 | `src/retry/retry.zig` | unit | rate limiter: the burst passes | red |
| RL-burst | R7 | `src/retry/retry.zig` | unit | rate limiter: the burst passes | red |
| RL-zero | R7 | `src/retry/retry.zig` | unit | rate limiter: 0 disables it | red |
| RL-lock | R7 | `src/retry/retry.zig` | unit | concurrent use loses no token | red |
| POOL-reuse | P | `src/pool/client_pool.zig` | unit | a released client comes back | red |
| POOL-cap | P | `src/pool/client_pool.zig` | unit | idle ones are capped | red |
| POOL-exclusive | P | `src/pool/client_pool.zig` | unit | ClientPool: concurrent borrowers | red |
| POOL-policy-reset | P | `src/pool/client_pool.zig` | unit | settings, errors and unchecked connections | red |
| POOL-policy-connections | P | `src/pool/client_pool.zig` | unit | settings, errors and unchecked connections | red |
| POOL-error-kept | P | `src/pool/client_pool.zig` | unit | settings, errors and unchecked connections | red |
| POOL-anchors | P | `src/pool/client_pool.zig` | unit | trust anchors apply to every client | red |
| ENG-shared-queue | E | `src/engine/core.zig` | unit | every request gets one line | red |
| ENG-timeout | E | `src/engine/core.zig` | unit | timeout_ms bounds a request, and a slow one | red |
| ENG-cancel | E | `src/engine/core.zig` | unit | canceling the batch interrupts requests | red |
| ENG-short-write | E | `src/engine/core.zig` | unit | a writer that takes a few bytes | red |
| ENG-output-error | E | `src/engine/core.zig` | unit | a writer that takes a few bytes | red |
| ENG-retry-count | E | `src/engine/core.zig` | unit | retries: a GET survives a 503 | red |
| MAN-utf8 | E | `src/engine/manifest.zig` | unit | a body that is not UTF-8 | red |
| MAN-cut | E | `src/engine/manifest.zig` | unit | a long body is cut at a character boundary | red |
| MAN-truncated-flag | E | `src/engine/manifest.zig` | unit | a long body is cut at a character boundary | red |
| BATCH-billed | B | `src/batch/executor.zig` | unit | repeats a request the provider refused | red |
| BATCH-5xx | B | `src/batch/executor.zig` | unit | repeats a request the provider refused | red |
| BATCH-timeout | B | `src/batch/executor.zig` | unit | BatchExecutor: timeout_ms bounds a request | red |
| BATCH-queue | B | `src/batch/executor.zig` | unit | every request ends as one result | red |
| CSV-quoted-newline | B | `src/batch/csv_parser.zig` | unit | quoted line breaks stay in the field | red |
| CSV-row-id | B | `src/batch/csv_parser.zig` | unit | ids are record positions | red |
| CSV-nan | B | `src/batch/csv_parser.zig` | unit | ids are record positions | red |
| CSV-unclosed | B | `src/batch/csv_parser.zig` | unit | an unclosed quote fails the file | red |
| PIN-tls-name | additive | `src/http_client.zig` | unit | public_only over https: dialled at the checked address | red |
| PIN-resolve-again | additive | `src/http_client.zig` | unit | public_only: every hop is resolved, checked, and dialled | red |
| PIN-first-hop-only | additive | `src/http_client.zig` | unit | public_only: every hop is resolved, checked, and dialled | red |
| FULL-borrowed | additive | `src/http_client.zig` | unit | getFull: every field line in order | red |
| FULL-case | additive | `src/http_client.zig` | unit | getFull: every field line in order | red |
| FULL-leak | additive | `src/http_client.zig` | unit | getFull: nothing leaks | red |

## `tests/mutations/batch.json` — request engine input and output

27 of 27 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| H3-absolute | H3 | `src/batch/writer.zig` | unit | validateOutputPath: absolute, drive and UNC paths refused | red |
| H3-dotdot | H3 | `src/batch/writer.zig` | unit | validateOutputPath: .. components refused with either separator | red |
| H3-exclusive | H3 | `src/batch/writer.zig` | unit | writeResultsIn: existing file is not overwritten | red |
| H3-final-symlink | H3 | `src/batch/writer.zig` | unit | writeResultsIn: symlink as the output file is refused, its target untouched | red |
| H3-parent-symlink | H3 | `src/batch/writer.zig` | unit | writeResultsIn: symlinked parent directory is refused | red |
| L4-writer-relative | L4 | `src/batch/writer.zig` | unit | writeResultsIn: relative path under the base directory is written | red |
| L4-csv-relative | L4 | `src/batch/csv_parser.zig` | unit | parseFileIn: relative path resolves against the base directory | red |
| N-csv-blind-free | csv parseRow (new) | `src/batch/csv_parser.zig` | unit | a row rejected before its prompt is read is skipped, not freed blind | red |
| N-csv-header-leak | csv parseContent (new) | `src/batch/csv_parser.zig` | unit | parse simple CSV | red |
| N-csv-dup-column-leak | csv parseRow (new) | `src/batch/csv_parser.zig` | unit | a repeated prompt column keeps the last value without leaking | red |
| L4-manifest-relative | L4 | `src/engine/manifest.zig` | unit | loadJsonLinesFile: relative manifest path resolves against the base directory | red |
| C3-missing-id | C3 | `src/engine/manifest.zig` | unit | parseRequestManifest: missing id rejected, not panicked | red |
| C3-wrong-type | C3 | `src/engine/manifest.zig` | unit | parseRequestManifest: id with wrong type rejected | red |
| C3-negative-int | C3 | `src/engine/manifest.zig` | unit | parseRequestManifest: negative timeout_ms rejected | red |
| C3-clamp | C3 | `src/engine/manifest.zig` | unit | parseRequestManifest: huge max_retries clamped, not wrapped | red |
| C3-header-type | C3 | `src/engine/manifest.zig` | unit | parseRequestManifest: header with non-string value rejected | red |
| L1-id-escape | L1 | `src/engine/manifest.zig` | unit | ResponseManifest.toJsonString: hostile id is escaped, output is one line | red |
| M6-name | M6 | `src/engine/core.zig` | unit | validateManifestHeaders: names outside RFC 9110 tchar refused | red |
| M6-value | M6 | `src/engine/core.zig` | unit | validateManifestHeaders: CR, LF, NUL and DEL in values refused | red |
| M6-before-retry | M6 | `src/engine/core.zig` | unit | Engine: manifest line with an invalid header name is refused per request, not retried | red |
| I2-engine-concurrency | I2 | `src/engine/core.zig` | unit | Engine.processBatch: concurrency 0 and above the cap refused | red |
| I2-batch-retry | I2 | `src/batch/executor.zig` | unit | BatchExecutor.execute: concurrency and retry_count bounds refused before any request | red |
| I2-batch-concurrency | I2 | `src/batch/executor.zig` | unit | BatchExecutor.execute: concurrency and retry_count bounds refused before any request | red |
| M1-prefix | M1 | `src/batch/types.zig` | unit | quoteCsvField: OWASP CSV Injection escaped-output examples | red |
| M1-control-leads | M1 | `src/batch/types.zig` | unit | quoteCsvField: every OWASP formula-initiating character is neutralised | red |
| M1-full-width | M1 | `src/batch/types.zig` | unit | quoteCsvField: every OWASP formula-initiating character is neutralised | red |
| M1-rfc4180-dquote | M1 | `src/batch/types.zig` | unit | quoteCsvField: RFC 4180 | red |

## `tests/mutations/adapters.json` — provider clients: injection, credentials, published replies

49 of 49 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| adapters-mp-quote | C4 | `src/multipart.zig` | unit | multipart anchor: curl 8.7.1 bytes for a filename containing a double quote | red |
| adapters-mp-cr | C4 | `src/multipart.zig` | unit | multipart anchor: curl 8.7.1 bytes for CR, LF and quote in name and filename | red |
| adapters-mp-lf | C4 | `src/multipart.zig` | unit | multipart anchor: WHATWG escapes only LF, CR and double quote | red |
| adapters-mp-overescape | C4 | `src/multipart.zig` | unit | multipart anchor: WHATWG escapes only LF, CR and double quote | red |
| adapters-mp-delimiter | C4/L2 | `src/multipart.zig` | unit | multipart RFC 2046: delimiter inside content is refused | red |
| adapters-mp-fixed-boundary | L2 | `src/multipart.zig` | unit | multipart L2: build draws a fresh RFC 2046 boundary per body | red |
| adapters-mp-grammar | L2 | `src/multipart.zig` | unit | multipart RFC 2046 boundary grammar | red |
| adapters-mp-ctype | C4 | `src/multipart.zig` | unit | multipart: part content type must be a header value | red |
| adapters-stt-static-boundary | C4/L2 | `src/audio/openai_stt.zig` | unit | OpenAISTTClient C4/L2: hostile filename stays inside its part, boundary is per-request | red |
| adapters-grok-static-boundary | C4/L2 | `src/ai/grok.zig` | unit | GrokClient C4/L2: upload filename is escaped and the boundary is per-request | red |
| adapters-m5-object-check | M5 | `src/ai/common.zig` | unit | writeJsonObject M5: text that is not exactly one JSON object is refused | red |
| adapters-m5-raw-splice | M5 | `src/ai/common.zig` | unit | writeJsonObject M5: text that is not exactly one JSON object is refused | red |
| adapters-m5-anthropic-schema | M5 | `src/ai/anthropic.zig` | unit | Anthropic M5: hostile tool schema or prior-turn arguments are refused before sending | red |
| adapters-m5-anthropic-args | M5 | `src/ai/anthropic.zig` | unit | Anthropic M5: hostile tool schema or prior-turn arguments are refused before sending | red |
| adapters-m5-openai-schema | M5 | `src/ai/responses.zig` | unit | OpenAI M5: hostile tool schema is refused on the tools and streaming paths | red |
| adapters-m5-gemini-schema | M5 | `src/ai/generate_content.zig` | unit | Gemini M5: hostile tool schema or prior-turn args are refused before sending | red |
| adapters-m5-gemini-args | M5 | `src/ai/generate_content.zig` | unit | Gemini M5: hostile tool schema or prior-turn args are refused before sending | red |
| adapters-m5-cloudflare-schema | M5 | `src/ai/cloudflare.zig` | unit | Cloudflare payload M5/H5: hostile strings stay values, input_schema must be an object | red |
| adapters-m7-wiring | M7 | `src/ai/gemini.zig` | unit | Gemini M7: uploadFile refuses a non-Google upload URL before sending the file | red |
| adapters-m7-label-boundary | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-m7-scheme | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-m7-userinfo | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-h2-identifier-slash | H2 | `src/ai/common.zig` | unit | validateIdentifier H2: ids that would restructure a URL are refused | red |
| adapters-h2-grok-file-id | H2 | `src/ai/grok.zig` | unit | GrokClient H2: deleteFile refuses a file id that would restructure the URL | red |
| adapters-h2-heygen-video-id | H2 | `src/ai/heygen.zig` | unit | HeyGen H2: an id cannot change the path or add a query | red |
| adapters-h2-meshy-task-id | H2 | `src/ai/meshy.zig` | unit | Meshy H2: a task id is one path segment | red |
| adapters-h2-elevenlabs-voice | H2 | `src/ai/elevenlabs.zig` | unit | ElevenLabs H2: voice id cannot override output_format or leave its segment | red |
| adapters-h2-cloudflare-account | H2 | `src/ai/cloudflare.zig` | unit | Cloudflare H2: account_id must be a single path segment | red |
| adapters-h2-gemini-model | H2 | `src/ai/gemini.zig` | unit | Gemini H2: a model name that would restructure the URL never reaches the wire | red |
| adapters-h2-dot-segments | H2 | `src/ai/common.zig` | unit | validateModelName: URL-injection attempts rejected | red |
| adapters-c1-location | C1 | `src/ai/vertex.zig` | unit | VertexClient C1: init refuses a location or project that would change the token's host | red |
| adapters-c1-project | C1 | `src/ai/vertex.zig` | unit | VertexClient C1: init refuses a location or project that would change the token's host | red |
| adapters-h1-gemini-key-in-url | H1 | `src/ai/gemini.zig` | unit | Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata) | red |
| adapters-h1-google-tts-key-in-url | H1 | `src/audio/google_tts.zig` | unit | GoogleTTS H1: API key travels in x-goog-api-key, never the URL | red |
| adapters-h5-google-tts-speaker | H5 | `src/audio/google_tts.zig` | unit | GoogleTTS H5: a speaker name cannot inject JSON into the request | red |
| adapters-h5-openai-tts-instructions | H5 | `src/audio/openai_tts.zig` | unit | OpenAITTS H5: instructions with control characters stay one valid JSON string | red |
| adapters-h5-response-manager-export | H5 | `src/ai/response_manager.zig` | unit | ResponseManager: getConversation, getAllConversationIds, exportConversationJson | red |
| adapters-l4-relative-path | L4 | `src/ai/common.zig` | unit | loadImageFromFile L4: relative and absolute paths both load | red |
| adapters-m3-argv | M3 | `src/ai/vertex.zig` | unit | VertexClient M3: the token command is an argv, never shell text | red |
| adapters-golden-anthropic-usage | anchor | `src/ai/anthropic.zig` | unit | Anthropic golden: documented basic response (msg_01XFDUDYJgAACzvnptvVoYEL) | red |
| adapters-golden-anthropic-stop | anchor | `src/ai/anthropic.zig` | unit | Anthropic golden: documented max_tokens response (msg_01Q8Faay6S7QPTvEUUQARt7h) | red |
| adapters-golden-anthropic-types | anchor | `src/ai/common.zig` | unit | Anthropic response with wrong JSON types is InvalidResponse, not a panic | red |
| adapters-golden-openai-usage | anchor | `src/ai/responses.zig` | unit | OpenAI golden: documented text-input response | red |
| adapters-golden-openai-item-type | anchor | `src/ai/responses.zig` | unit | OpenAI golden: documented web-search response skips the web_search_call item | red |
| adapters-golden-gemini-usage | anchor | `src/ai/generate_content.zig` | unit | Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata) | red |
| adapters-golden-gemini-prompt-tokens | anchor | `src/ai/generate_content.zig` | unit | Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata) | red |
| adapters-rm-getconversation | anchor | `src/ai/response_manager.zig` | unit | ResponseManager: getConversation, getAllConversationIds, exportConversationJson | red |
| adapters-golden-vertex-usage | anchor | `src/ai/generate_content.zig` | unit | Vertex golden: Google-published GenerateContentResponse through the Gemini route | red |
| adapters-golden-vertex-text | anchor | `src/ai/generate_content.zig` | unit | Vertex golden: Google-published GenerateContentResponse through the Gemini route | red |

## `tests/mutations/streams.json` — provider clients: hostile replies

31 of 31 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| N11-grok-handler-root | N11 | `src/ai/responses.zig` | unit | Grok N11: hostile Responses API stream events | red |
| N11-grok-completed-usage | N11 | `src/ai/common.zig` | unit | Grok N11: hostile Responses API stream events | red |
| N11-grok-text-loop | N11 | `src/ai/responses.zig` | unit | Grok N11: hostile upload and stream bodies | red |
| N11-grok-output-array | N11 | `src/ai/responses.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-usage-intcast | N11 | `src/ai/common.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-inline-index | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-citations | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-tool-call | N11 | `src/ai/responses.zig` | unit | Grok N11: hostile tool calls | red |
| N11-grok-upload | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile upload and stream bodies | red |
| N11-openai-handler-root | N11 | `src/ai/responses.zig` | unit | OpenAI N11: hostile Responses API stream events | red |
| N11-openai-completed-usage | N11 | `src/ai/common.zig` | unit | OpenAI N11: hostile Responses API stream events | red |
| N11-openai-text-loop | N11 | `src/ai/responses.zig` | unit | OpenAI N11: a hostile text stream | red |
| N11-openai-tools-root | N11 | `src/ai/exchange.zig` | unit | OpenAI N11: hostile tool-call bodies | red |
| N11-openai-tool-call | N11 | `src/ai/responses.zig` | unit | OpenAI N11: hostile tool-call bodies | red |
| N11-output-text-part | N11 | `src/ai/responses.zig` | unit | Grok N11: hostile response bodies | red |
| N11-anthropic-event-root | N11 | `src/ai/anthropic.zig` | unit | Anthropic N11: hostile Messages stream events | red |
| N11-anthropic-usage-range | N11 | `src/ai/common.zig` | unit | Anthropic N11: hostile Messages stream events | red |
| N11-gemini-first-candidate | N11 | `src/ai/generate_content.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-parts | N11 | `src/ai/generate_content.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-usage-range | N11 | `src/ai/common.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-text-loop | N11 | `src/ai/generate_content.zig` | unit | Gemini N11: a hostile text stream | red |
| N11-gemini-embed-partial | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile embeddings | red |
| N11-gemini-embed-values | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile embeddings | red |
| N11-gemini-embed-item | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile embeddings | red |
| N11-gemini-file-status | N11 | `src/ai/gemini.zig` | unit | Gemini N11: a hostile file-status body | red |
| N11-cloudflare-root | N11 | `src/ai/cloudflare.zig` | unit | Cloudflare N11 | red |
| N11-cloudflare-slot-bound | N11 | `src/ai/cloudflare.zig` | unit | Cloudflare N11 | red |
| N11-cloudflare-u32-range | N11 | `src/ai/cloudflare.zig` | unit | Cloudflare N11 | red |
| N11-towav-cast | N11 | `src/audio/types.zig` | unit | toWav N11 | red |
| N11-towav-add | N11 | `src/audio/types.zig` | unit | toWav N11 | red |
| N11-total-tokens | N11 | `src/ai/common.zig` | unit | totalTokens N11 | red |

## `tests/mutations/dialects.json` — provider clients: request shapes, streams, usage, prices, media

70 of 70 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| AN-cached-input | wire | `src/ai/anthropic.zig` | unit | Anthropic usage, published: cached tokens | red |
| AN-two-stops | wire | `src/ai/anthropic.zig` | unit | Anthropic stream, published: text, one tool call | red |
| AN-delta-usage | wire | `src/ai/anthropic.zig` | unit | Anthropic stream, published: text, one tool call | red |
| AN-signature | wire | `src/ai/anthropic.zig` | unit | Anthropic stream, published: the thinking block | red |
| AN-thinking-dropped | wire | `src/ai/anthropic.zig` | unit | a buffered reply with reasoning keeps the whole turn | red |
| AN-error-event | wire | `src/ai/anthropic.zig` | unit | Anthropic stream, published error event | red |
| AN-temperature | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-top-p | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-effort-place | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-effort-none | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-is-error | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-choice-required | wire | `src/ai/anthropic.zig` | unit | Messages request: tool choice, effort | red |
| AN-interrupted | wire | `src/ai/anthropic.zig` | unit | every provider: a stream that stops before its message ended | red |
| X-replay-provider | wire | `src/ai/common.zig` | unit | a turn is replayed only to the provider that wrote it | red |
| X-interrupted | wire | `src/ai/exchange.zig` | unit | every provider: a stream that stops before its message ended | red |
| X-stream-error | wire | `src/ai/exchange.zig` | unit | Anthropic stream, published error event | red |
| X-error-body | wire | `src/ai/exchange.zig` | unit | Anthropic stream, published error event | red |
| X-failure-body | wire | `src/ai/exchange.zig` | unit | every provider: an unknown model | red |
| X-404-model | wire | `src/ai/exchange.zig` | unit | every provider: an unknown model | red |
| X-status-402 | wire | `src/ai/exchange.zig` | unit | errorFromResponse: every status | red |
| X-status-529 | wire | `src/ai/exchange.zig` | unit | errorFromResponse: every status | red |
| X-timeout-stream | wire | `src/ai/exchange.zig` | unit | timeout_ms bounds one call | red |
| X-timeout-restore | wire | `src/ai/exchange.zig` | unit | timeout_ms bounds one call | red |
| X-abort-is-error | wire | `src/ai/exchange.zig` | unit | every provider: stopping from the callback | red |
| RE-text-twice | wire | `src/ai/responses.zig` | unit | OpenAI stream, published: text arrives once | red |
| RE-args-twice | wire | `src/ai/responses.zig` | unit | OpenAI stream, published function call: the arguments arrive once | red |
| RE-start-twice | wire | `src/ai/responses.zig` | unit | OpenAI stream, published function call: the arguments arrive once | red |
| RE-item-only-call | wire | `src/ai/responses.zig` | unit | Responses stream: a call that comes only as a finished item | red |
| RE-reasoning-replay | wire | `src/ai/responses.zig` | unit | Responses stream: a call that comes only as a finished item | red |
| RE-buffered-replay | wire | `src/ai/responses.zig` | unit | a buffered reply with reasoning keeps the whole turn | red |
| RE-call-id | wire | `src/ai/responses.zig` | unit | OpenAI function call, published | red |
| RE-xai-reasoning | wire | `src/ai/responses.zig` | unit | xAI response, published | red |
| RE-incomplete | wire | `src/ai/responses.zig` | unit | Responses: an incomplete reply | red |
| RE-refusal | wire | `src/ai/responses.zig` | unit | Responses: an incomplete reply | red |
| RE-failed | wire | `src/ai/responses.zig` | unit | Responses: an incomplete reply | red |
| RE-attachment-shape | wire | `src/ai/responses.zig` | unit | Responses request: attachments | red |
| RE-strict | wire | `src/ai/responses.zig` | unit | Responses request: attachments | red |
| RE-xai-instructions | wire | `src/ai/responses.zig` | unit | Responses stream: a call that comes only as a finished item | red |
| RE-temperature | wire | `src/ai/responses.zig` | unit | Responses request: attachments | red |
| RE-container | wire | `src/ai/responses.zig` | unit | Responses request: attachments | red |
| GE-signature | wire | `src/ai/generate_content.zig` | unit | Gemini, published: a signed function call | red |
| GE-result-name | wire | `src/ai/generate_content.zig` | unit | Gemini, published: a signed function call | red |
| GE-thought-text | wire | `src/ai/generate_content.zig` | unit | Gemini stream: thoughts stay out of the text | red |
| GE-thought-bill | wire | `src/ai/generate_content.zig` | unit | Gemini stream: thoughts stay out of the text | red |
| GE-call-id | wire | `src/ai/generate_content.zig` | unit | Gemini stream: thoughts stay out of the text | red |
| GE-no-content | wire | `src/ai/generate_content.zig` | unit | Gemini: a reply stopped before any content | red |
| GE-interrupted | wire | `src/ai/generate_content.zig` | unit | every provider: a stream that stops before its message ended | red |
| GE-mid-stream-error | wire | `src/ai/generate_content.zig` | unit | Gemini stream: an error object in the middle | red |
| CF-interrupted | wire | `src/ai/cloudflare.zig` | unit | Cloudflare: a cut stream is StreamInterrupted | red |
| CO-loose-prefix | wire | `src/model_costs.zig` | unit | an unknown model has no price | red |
| CO-provider | wire | `src/model_costs.zig` | unit | an unknown model has no price | red |
| CO-cache-read | wire | `src/model_costs.zig` | unit | Anthropic's worked example | red |
| CO-long | wire | `src/model_costs.zig` | unit | long prompts: the higher price | red |
| CO-long-edge | wire | `src/model_costs.zig` | unit | long prompts: the higher price | red |
| CO-peak | wire | `src/model_costs.zig` | unit | a price that depends on the hour | red |
| HG-path | wire | `src/ai/heygen.zig` | unit | HeyGen v3: agent session | red |
| HG-null-voice | wire | `src/ai/heygen.zig` | unit | HeyGen v3: agent session | red |
| ME-created | wire | `src/ai/meshy.zig` | unit | Meshy v2: create gives the task id | red |
| ME-texture-model | wire | `src/ai/meshy.zig` | unit | Meshy v2: create gives the task id | red |
| STT-languages | wire | `src/audio/openai_stt.zig` | unit | OpenAI transcription: gpt-transcribe takes | red |
| TTS-double-wav | wire | `src/audio/types.zig` | unit | Gemini speech: a WAV file | red |
| TTS-openai-clock | speech | `src/audio/openai_tts.zig` | unit | OpenAI speech after the shutdown | red |
| TTS-google-clock | speech | `src/audio/google_tts.zig` | unit | Gemini 2.5 speech after the shutdown | red |
| STT-transcribe-clock | speech | `src/audio/openai_stt.zig` | unit | OpenAI transcription after the shutdown | red |
| STT-translate-clock | speech | `src/audio/openai_stt.zig` | unit | OpenAI transcription after the shutdown | red |
| TTS-no-reason | speech | `src/audio/openai_tts.zig` | unit | OpenAI speech after the shutdown | red |
| TTS-early | speech | `src/audio/types.zig` | unit | shutdown dates: usable until | red |
| TTS-default-old | speech | `src/audio/types.zig` | unit | shutdown dates: usable until | red |
| TTS-style-spoken | speech | `src/audio/google_tts.zig` | unit | Gemini 3.8 speech: style and speaker | red |
| TTS-speaker-spoken | speech | `src/audio/google_tts.zig` | unit | Gemini 3.8 speech: style and speaker | red |
