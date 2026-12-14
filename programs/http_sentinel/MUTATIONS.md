# http_sentinel mutation record

Every regression test and external anchor was checked by breaking the thing it
guards: `tools/mutate.zig` applied each recorded edit from `tests/mutations/*.json`
to a clean copy of commit `f687136c`, ran `zig build unit` (every test root and the
attack suite; the no-C gate's own mutations run `zig build test`), and counted the
mutation only when the build failed **and** its output named the expected test.
Exceptions, noted in their rows: `N1-redirect-limit` was replayed on `342441ad`
after its test was fixed, and the six `API-*` rows (added with their tests)
on `677e314a`. A
mutation that merely stopped the code compiling does not count; such entries were
rewritten until they compiled. After each file's run the unmutated tree passed
`zig build test`. Toolchain: Zig 0.17.0-p1 (`~/.local/zig-0.17.0-p1/zig`).

**Result: 175 of 175 mutations went red as expected.**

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
| N1-redirect-limit | N1 | `src/http_client.zig` | unit | redirect limit | red on 342441ad (on f687136c the mutated client waited forever for a fifth connection; the test now scripts one) |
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
| API-with-options-method | API | `src/http_client.zig` | unit | every *WithOptions and *StreamToWriter entry point | red on 677e314a |
| API-stream-method | API | `src/http_client.zig` | unit | every *WithOptions and *StreamToWriter entry point | red on 677e314a |
| API-postStreaming-status | API | `src/http_client.zig` | unit | postStreaming buffers an event stream | red on 677e314a |
| API-download-hops | API | `src/http_client.zig` | unit | downloadLargeFile follows more redirects than the default three | red on 677e314a |
| API-cert-time | API | `src/http_client.zig` | unit | setCertValidationTime pins the validation clock | red on 677e314a |
| API-captureError | API | `src/http_client.zig` | unit | captureError keeps one copy | red on 677e314a |

## `tests/mutations/adapters.json` — provider adapters and multipart

51 of 51 red; clean tree green.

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
| adapters-m5-openai-schema | M5 | `src/ai/openai.zig` | unit | OpenAI M5: hostile tool schema is refused on the tools and streaming paths | red |
| adapters-m5-grok-schema | M5 | `src/ai/grok.zig` | unit | Grok M5: hostile tool schema is refused on the tools and streaming paths | red |
| adapters-m5-gemini-schema | M5 | `src/ai/gemini.zig` | unit | Gemini M5: hostile tool schema or prior-turn args are refused before sending | red |
| adapters-m5-gemini-args | M5 | `src/ai/gemini.zig` | unit | Gemini M5: hostile tool schema or prior-turn args are refused before sending | red |
| adapters-m5-cloudflare-schema | M5 | `src/ai/cloudflare.zig` | unit | Cloudflare payload M5/H5: hostile strings stay values, input_schema must be an object | red |
| adapters-m7-wiring | M7 | `src/ai/gemini.zig` | unit | Gemini M7: uploadFile refuses a non-Google upload URL before sending the file | red |
| adapters-m7-label-boundary | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-m7-scheme | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-m7-userinfo | M7 | `src/ai/gemini.zig` | unit | Gemini M7: resumable upload URL must be https on googleapis.com | red |
| adapters-h2-identifier-slash | H2 | `src/ai/common.zig` | unit | validateIdentifier H2: ids that would restructure a URL are refused | red |
| adapters-h2-grok-file-id | H2 | `src/ai/grok.zig` | unit | GrokClient H2: deleteFile refuses a file id that would restructure the URL | red |
| adapters-h2-heygen-video-id | H2 | `src/ai/heygen.zig` | unit | HeyGen H2: video_id cannot add query parameters or change the path | red |
| adapters-h2-meshy-task-id | H2 | `src/ai/meshy.zig` | unit | Meshy H2: pollTask URL is limited to known endpoints and one task-id segment | red |
| adapters-h2-meshy-endpoint | H2 | `src/ai/meshy.zig` | unit | Meshy H2: pollTask URL is limited to known endpoints and one task-id segment | red |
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
| adapters-golden-openai-usage | anchor | `src/ai/openai.zig` | unit | OpenAI golden: documented text-input response | red |
| adapters-golden-openai-item-type | anchor | `src/ai/openai.zig` | unit | OpenAI golden: documented web-search response skips the web_search_call item | red |
| adapters-golden-gemini-usage | anchor | `src/ai/gemini.zig` | unit | Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata) | red |
| adapters-golden-gemini-prompt-tokens | anchor | `src/ai/gemini.zig` | unit | Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata) | red |
| adapters-rm-getconversation | anchor | `src/ai/response_manager.zig` | unit | ResponseManager: getConversation, getAllConversationIds, exportConversationJson | red |
| adapters-golden-vertex-usage | anchor | `src/ai/vertex.zig` | unit | Vertex golden: Google-published GenerateContentResponse through the Gemini route | red |
| adapters-golden-vertex-text | anchor | `src/ai/vertex.zig` | unit | Vertex golden: Google-published GenerateContentResponse through the Gemini route | red |

## `tests/mutations/batch.json` — batch, engine, CLI, retry

31 of 31 red; clean tree green.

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
| H6-exponent-clamp | H6 | `src/retry/retry.zig` | unit | safeBackoffMs: hostile huge attempt doesn't overflow | red |
| H6-saturating-mul | H6 | `src/retry/retry.zig` | unit | safeBackoffMs: large base_ms saturates without wrap | red |
| I4-config-rpm | I4 | `src/retry/retry.zig` | unit | rate limit comes from RetryConfig.max_requests_per_minute | red |
| I4-zero-rpm | I4 | `src/retry/retry.zig` | unit | max_requests_per_minute = 0 disables the limiter instead of dividing by zero | red |

## `tests/mutations/streams.json` — provider response parsing (N11)

32 of 32 red; clean tree green.

| id | finding | mutated file | step | expected failure | result |
|---|---|---|---|---|---|
| N11-grok-handler-root | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile Responses API stream events | red |
| N11-grok-completed-usage | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile Responses API stream events | red |
| N11-grok-text-loop | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile upload and stream bodies | red |
| N11-grok-output-array | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-usage-intcast | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-inline-index | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-citations | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile response bodies | red |
| N11-grok-tool-call | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile tool calls | red |
| N11-grok-upload | N11 | `src/ai/grok.zig` | unit | Grok N11: hostile upload and stream bodies | red |
| N11-openai-handler-root | N11 | `src/ai/openai.zig` | unit | OpenAI N11: hostile Responses API stream events | red |
| N11-openai-completed-usage | N11 | `src/ai/openai.zig` | unit | OpenAI N11: hostile Responses API stream events | red |
| N11-openai-text-loop | N11 | `src/ai/openai.zig` | unit | OpenAI N11: a hostile text stream | red |
| N11-openai-tools-root | N11 | `src/ai/openai.zig` | unit | OpenAI N11: hostile tool-call bodies | red |
| N11-openai-tool-call | N11 | `src/ai/openai.zig` | unit | OpenAI N11: hostile tool-call bodies | red |
| N11-output-text-part | N11 | `src/ai/common.zig` | unit | Grok N11: hostile response bodies | red |
| N11-anthropic-event-root | N11 | `src/ai/anthropic.zig` | unit | Anthropic N11: hostile Messages stream events | red |
| N11-anthropic-sse-root | N11 | `src/ai/anthropic.zig` | unit | Anthropic N11: the text-only stream handler | red |
| N11-anthropic-usage-range | N11 | `src/ai/anthropic.zig` | unit | Anthropic N11: hostile Messages stream events | red |
| N11-gemini-first-candidate | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-parts | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-usage-range | N11 | `src/ai/gemini.zig` | unit | Gemini N11: hostile streamGenerateContent | red |
| N11-gemini-text-loop | N11 | `src/ai/gemini.zig` | unit | Gemini N11: a hostile text stream | red |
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
