# http_sentinel — fixes record

Status of every finding in `findings.md` (C1–L5, I1–I4) and of the defects
found while closing them (N1–N11), checked against the code on 2026-12-14.

- **Status**: *fixed* (closed in this branch), *already fixed* (closed by an
  earlier commit; the test named here pins it), *removed* (the code is gone),
  *documented* (a limit stated in the README, not a defect).
- **Commit**: the commit that closed it.
- **Test**: the regression test that fails without the fix. Every one was
  mutation-tested: `tests/mutations/*.json` holds the mutation that restores
  the bug and the test it must turn red; `MUTATIONS.md` is the replay record
  (`zig run tools/mutate.zig -- <zig> <cache-dir>`).

Test files: `src/security_test.zig` (SSRF anchors), `src/tier1_anchors.zig`
(no-socket anchors), `src/wire_test.zig` (loopback wire anchors),
`src/head_status_test.zig`, and the inline tests of each source file.

## Findings from findings.md

| ID | Status | Commit | Test(s) | Mutation(s) |
|---|---|---|---|---|
| C1 Vertex `location` host injection | already fixed | 74940b03 | `validateGcpLocation: known regions accepted, hostile strings rejected`; `VertexClient C1: init refuses a location or project that would change the token's host` | adapters-c1-location, adapters-c1-project |
| C2 `ConnectionPool.deinit` use-after-free | removed | dc735de1 | `pool/pool.zig` deleted: it did not compile on Zig 0.16 or 0.17 (`std.ArrayList(T).init`, `http.Client.Connection{ .stream }`), no consumer used it, and its fix in c97c957e could never run | — |
| C3 quantum_curl manifest panics | already fixed | 23e75300, b798f6de | `parseRequestManifest: missing id rejected, not panicked`, `… id with wrong type rejected`, `… negative timeout_ms rejected`, `… huge max_retries clamped, not wrapped`, `… header with non-string value rejected` | C3-missing-id, C3-wrong-type, C3-negative-int, C3-clamp, C3-header-type |
| C4 multipart filename injection | fixed | 29fca41a | `multipart anchor: curl 8.7.1 bytes for a filename containing a double quote`, `multipart anchor: curl 8.7.1 bytes for CR, LF and quote in name and filename`, `multipart anchor: WHATWG escapes only LF, CR and double quote`, `OpenAISTTClient C4/L2: …`, `GrokClient C4/L2: …` | adapters-mp-quote, -mp-cr, -mp-lf, -mp-overescape, -mp-ctype, -stt-static-boundary, -grok-static-boundary |
| H1 API key in the URL (Gemini, Google TTS) | already fixed | 74940b03 | `Gemini golden: Google-published GenerateContentResponse …` (asserts the key is in `x-goog-api-key` and not the URL on the wire), `GoogleTTS H1: API key travels in x-goog-api-key, never the URL` | adapters-h1-gemini-key-in-url, adapters-h1-google-tts-key-in-url |
| H2 URL path/query injection via ids | fixed (model names already fixed in 74940b03) | 29fca41a | `validateIdentifier H2: …`, `GrokClient H2: …`, `HeyGen H2: …`, `Meshy H2: …`, `ElevenLabs H2: …`, `Cloudflare H2: …`, `Gemini H2: …`, `validateModelName: URL-injection attempts rejected` (now also `.`/`..` segments) | adapters-h2-* (8) |
| H3 `--output` path traversal / symlinks | fixed | 7a4815fa | `validateOutputPath: absolute, drive and UNC paths refused`, `… .. components refused with either separator`, `writeResultsIn: existing file is not overwritten`, `… symlink as the output file is refused, its target untouched`, `… symlinked parent directory is refused` | H3-absolute, H3-dotdot, H3-exclusive, H3-final-symlink, H3-parent-symlink |
| H4 SSRF guard incomplete, redirects only | fixed | dc735de1, 4ac47f0d, c0d00d39 | `IANA IPv4/IPv6 special-purpose registry: …` (4 tests), `CPython ipaddress golden: …` (2), `WHATWG URL IPv4 parser: …`, `block edges: …`, `H4 bypass table: every listed SSRF bypass is refused`, `H4: public_only refuses a special-purpose target on every entry point, before connecting`, `H4: resolver answers are refused if any one is special-purpose (DNS rebinding)`, `H4: the connection goes to the address that was checked` | H4-* (15) |
| H5 JSON injection | fixed (provider payloads moved to `std.json.Stringify` in 75a4385d; residual sites in google_tts, openai_tts, cloudflare, response_manager fixed here) | 75a4385d, 29fca41a | `GoogleTTS H5: …`, `OpenAITTS H5: …`, `Cloudflare payload M5/H5: …`, `ResponseManager: getConversation, …` | adapters-h5-* (3) |
| H6 retry backoff overflow | already fixed | b798f6de | `safeBackoffMs: hostile huge attempt doesn't overflow`, `safeBackoffMs: large base_ms saturates without wrap` | H6-exponent-clamp, H6-saturating-mul |
| M1 CSV formula injection | fixed | 7a4815fa | `quoteCsvField: OWASP CSV Injection escaped-output examples`, `… every OWASP formula-initiating character is neutralised`, `quoteCsvField: RFC 4180 …` | M1-prefix, M1-control-leads, M1-full-width, M1-rfc4180-dquote |
| M2 `ConnectionPool` key leak | removed | dc735de1 | see C2 | — |
| M3 token command through a shell | fixed | 29fca41a | `VertexClient M3: the token command is an argv, never shell text` | adapters-m3-argv |
| M4 gzip failure returned raw bytes | fixed | dc735de1 | `M4: a gzip body that fails to decode is an error, never the raw bytes` | M4-trailer, M4-raw-body, M4-zlib-trailer |
| M5 raw tool JSON spliced into requests | fixed | 29fca41a | `writeJsonObject M5: …`, `Anthropic M5: …`, `OpenAI M5: …`, `Grok M5: …`, `Gemini M5: …`, `Cloudflare payload M5/H5: …` | adapters-m5-* (8) |
| M6 manifest header names unvalidated | fixed | 7a4815fa | `validateManifestHeaders: names outside RFC 9110 tchar refused`, `… CR, LF, NUL and DEL in values refused`, `Engine: manifest line with an invalid header name is refused per request, not retried` | M6-name, M6-value, M6-before-retry |
| M7 resumable upload URL trusted | fixed | 29fca41a | `Gemini M7: resumable upload URL must be https on googleapis.com`, `Gemini M7: uploadFile refuses a non-Google upload URL before sending the file` | adapters-m7-* (4) |
| L1 manifest `id` not escaped | already fixed | b798f6de | `ResponseManifest.toJsonString: hostile id is escaped, output is one line`, `ResponseManifest.toJson: …` | L1-id-escape |
| L2 fixed multipart boundaries | fixed | 29fca41a | `multipart L2: build draws a fresh RFC 2046 boundary per body`, `multipart RFC 2046 boundary grammar`, `multipart RFC 2046: delimiter inside content is refused` | adapters-mp-fixed-boundary, -mp-grammar, -mp-delimiter |
| L3 header names not checked against tchar | fixed | dc735de1 | `RFC 9110 §5.6.2: a header name is exactly 1*tchar`, `RFC 9110 §5.5: a header value is VCHAR / obs-text / SP / HTAB, nothing else`, `RFC 9110 §5.1/§5.5: headers that are not field lines are refused before any connection` | L3-tchar, L3-value-ctl, L3-validate-call |
| L4 `openDirAbsolute` on relative paths | fixed | 7a4815fa, 29fca41a | `writeResultsIn: relative path under the base directory is written`, `parseFileIn: relative path resolves against the base directory`, `loadJsonLinesFile: relative manifest path …`, `loadImageFromFile L4: relative and absolute paths both load` | L4-writer-relative, L4-csv-relative, L4-manifest-relative, adapters-l4-relative-path |
| L5 dead BearSSL `@cImport` module | already fixed | 057e3c0c (file deleted) | the no-C gate (`zig build no-c`, part of `zig build test`) fails on any `@cImport` | NOC-extern-c, NOC-link-libc, NOC-elf-interp |
| I1 pool used libc time | removed | dc735de1 | see C2; the no-C gate covers the claim | NOC-* |
| I2 unbounded retry/timeout/concurrency | fixed | 7a4815fa | `Engine.processBatch: concurrency 0 and above the cap refused`, `BatchExecutor.execute: concurrency and retry_count bounds refused before any request` (manifest caps were already in place: C3 tests) | I2-engine-concurrency, I2-batch-retry, I2-batch-concurrency |
| I3 64 MiB default body cap | documented (README "Bodies"; `RequestOptions.max_body_size` on every `*WithOptions` call) | dc735de1 | `max_body_size: an oversized body is an error, never silently truncated` (the cap applies after decoding) | body-cap |
| I4 hard-coded 200 rpm | fixed | 7a4815fa | `RetryEngine: rate limit comes from RetryConfig.max_requests_per_minute`, `… = 0 disables the limiter instead of dividing by zero` | I4-config-rpm, I4-zero-rpm |

## Defects found while closing them

| ID | Defect | Status | Commit | Test(s) | Mutation(s) |
|---|---|---|---|---|---|
| N1 | Redirects: every entry point passed a zero-length redirect buffer, so any redirect failed with `HttpRedirectLocationOversize`; `downloadLargeFile` caught that and fell back to a plain GET, so its SSRF check never ran. Had std followed them, `extra_headers` (where every API key lives) would have gone to any host. Now: one request core follows redirects itself (RFC 9110 §15.4 method rules), drops every header but Accept, Accept-Encoding, Accept-Language, Cache-Control, Content-Type, Pragma and User-Agent on a change of scheme, host or port (curl CVE-2018-1000007 / CVE-2022-27776 semantics), refuses https→http, and checks each hop against the address policy. | fixed | dc735de1, a2ef4065, 52e4d780 | `RFC 9110 §15.4.3: 302 with a relative Location …`, `… §15.4.8/§15.4.9: 307 and 308 keep the method and the body`, `… §15.4.4 + §15.4: 303 turns POST into GET …`, `… §15.4.2/§15.4.3: 301 and 302 turn POST into GET`, `curl CVE-2022-27776 / CVE-2018-1000007: a redirect to another port drops every credential header`, `redirect limit: …`, `redirect targets: https may not fall back to http …` | N1-* (8) |
| N2 | A caller header that std also emits (User-Agent, Accept-Encoding, Content-Type, Authorization, Host, Connection) went out twice: zig_ai's veo download asked for `Accept-Encoding: identity` and the server saw `gzip, deflate` first. | fixed | dc735de1 | `RFC 9110 §5.3: a caller header std also emits is sent once, with the caller's value` | N2-duplicate-std-headers |
| N3 | std's gzip/zlib decoder reads the CRC-32/ISIZE and Adler-32 trailers but never compares them. Buffered reads now verify them (RFC 1952 §2.3.1, RFC 1950 §2.2). | fixed | dc735de1 | `M4: …` (corrupted CRC), `RFC 9110 §8.4.1.2 deflate: a zlib stream from CPython is decoded` | M4-trailer, M4-zlib-trailer |
| N4 | `setCaBundle` was discarded: std scans the system trust store and swaps it in whenever its validation time is unset, so the supplied anchors were replaced on the first HTTPS request, after a filesystem scan. Zigix gap #3. | fixed | dc735de1, 4b35af06 | `setCaBundlePem: an HTTPS request never reads the filesystem trust store` (and its control), `PEM: …` (3) | Z3-no-fs-scan, Z3-bundle-replaced, CA-* |
| N5 | SSE: each `data:` line was its own event, CR-only line ends and a leading BOM were not handled, trailing spaces were trimmed, an event without a blank line was dispatched, and a long line or read error ended the stream silently. Now WHATWG HTML §9.2.6. | fixed | dc735de1 | `WHATWG SSE example 1–4`, `… end-of-line = CRLF / LF / CR …`, `… the event field names the event …`, `postSseStream: WHATWG example streams arrive as events over a chunked response`, `postSseStream: an error status captures the body …` | SSE-* (10) |
| N6 | Public functions that never compiled because nothing called them: `ClientPool.createClient`, `ResponseManager` (managed `ArrayList.init`), the whole of `pool.zig`. `lib.zig` now imports every file in its test block and each has a test that calls it. | fixed | dc735de1, 29fca41a | `ClientPool: each worker owns its own client, freed on deinit`, `ResponseManager: getConversation, …` | adapters-rm-getconversation |
| N7 | `csv_parser`: a row rejected before its prompt was read freed an undefined pointer (crash); header names and repeated prompt columns leaked. | fixed | 7a4815fa | `… a row rejected before its prompt is read is skipped, not freed blind`, `parse simple CSV`, `… a repeated prompt column keeps the last value without leaking` | N-csv-blind-free, N-csv-header-leak, N-csv-dup-column-leak |
| N8 | `quantum-curl -c 0` looped forever; no upper bound. | fixed | 7a4815fa | `Engine.processBatch: concurrency 0 and above the cap refused` | I2-engine-concurrency |
| N9 | Gemini and Vertex reported input tokens 0 and output = total tokens. | fixed | 29fca41a | `Gemini golden: …`, `Vertex golden: …` | adapters-golden-gemini-*, adapters-golden-vertex-* |
| N10 | Meshy `authHeader` returned a pointer into its own stack frame. | fixed | 29fca41a | `Meshy H2: …` (drives the header onto the wire) | adapters-h2-meshy-task-id |
| N11 | Provider responses read unchecked (`.?`, wrong-tag union access, unchecked `@intCast`; about 200 sites in grok, openai, anthropic, gemini): a malformed or hostile upstream panicked in Debug and was undefined behaviour in release builds. Now read through `common.json*` checked accessors; upstream integers range-checked. Also fixed: `embedContent` freed uninitialised results and turned non-numbers into 0.0; `toWav` and `totalTokens` overflowed. | fixed | 29fca41a | `Grok N11: hostile Responses API stream events`, `… hostile response bodies`, `… hostile tool calls`, `… hostile upload and stream bodies`; `OpenAI N11: hostile Responses API stream events`, `… hostile tool-call bodies`, `… a hostile text stream`; `Anthropic N11: hostile Messages stream events`; `Gemini N11: hostile streamGenerateContent`, `… a hostile text stream`, `… hostile embeddings`, `… a hostile file-status body`; `Cloudflare N11 …`; `toWav N11 …`; `totalTokens N11 …` | streams.json (31) |

## Second pass: connections, retry, pool, engine, batch

Checked on 2026-12-22. Mutations are in `tests/mutations/retry.json`.

| ID | Defect | Test(s) | Mutation(s) |
|---|---|---|---|
| K1 | A 204, or a 304 with a Content-Length, on a kept-alive connection was read to the end of the connection: the call hung until the server closed. | `RFC 9112 §6.3 rule 1: …` | CONN-bodyless-status, CONN-204 |
| K2 | An interim 1xx other than 100 (such as 103 Early Hints) was returned as the final response. | `RFC 9110 §15.2: …`, `an endless run of 1xx …` | CONN-interim* |
| K3 | An idempotent request that met a pooled connection the server had already closed failed. It is resent once on a new connection; other methods never are. | `RFC 9112 §9.3.1: …`, `RFC 9110 §9.2.2: …` (2) | CONN-resend* |
| K4 | A connection whose request could not be written in full, or whose response head did not parse, went back to the pool. | `a connection that failed mid-exchange is not reused` | CONN-poisoned |
| K5 | Bytes after a complete response would have been read as the answer to the next request. | `RFC 9112 §9.2: …` | CONN-excess-bytes |
| K6 | Following a redirect first read its body without a limit. | `a redirect whose body never ends …` | CONN-redirect-drain |
| K7 | A body cut short of its Content-Length was returned as a success. | `RFC 9112 §8: …` | CONN-incomplete-* |
| K8 | `timeout_ns` was accepted and ignored, and so were the manifest's `timeout_ms` and `BatchConfig.timeout_ms`. | `timeout_ns: …` (2), `timeout_ms bounds a request …` (2) | TIME-client-default, ENG-timeout, BATCH-timeout |
| K9 | Cancellation surfaced as `ReadFailed`, or was swallowed by a sleep or a DNS check. | `canceling the task …`, `cancellation during a backoff …`, `canceling the batch …` | TIME-cancel-lost, RETRY-cancel-swallowed, ENG-cancel |
| K10 | Nothing told a caller whether a failed request might have been applied, and Retry-After was dropped. Now `HttpClient.last_outcome`. | `last_outcome: …` (3) | OUT-* |
| K11 | Every client had its own `std.Io.Threaded`, whose `deinit` restores the SIGPIPE and SIGIO handlers it found. Clients freed in creation order left the others without them, so the next write to a closed socket ended the process. | `clients made by init share one runtime …` | RUN-refcount |
| R1 | Retries ignored the method: the engine and the batch runner resent a POST after any failure. | `RFC 9110 §9.2.2: a POST is sent once …`, `mayRetry: …` (2), `retries: …`, `BatchExecutor: repeats …` | RETRY-*, BATCH-billed, BATCH-5xx |
| R2 | `max_attempts = 0` returned an undefined error. | `execute: attempts are bounded …` | RETRY-*attempts |
| R3 | The first retry waited twice the base delay, jitter could exceed the cap, and the engine and batch backoffs had none. | `AWS backoff formula: …`, `backoffDelayMs: …` | RETRY-backoff-*, RETRY-jitter |
| R4 | Retry-After was not read. | `RFC 9110 §10.2.3: …` | RETRY-after-* |
| R6 | The circuit breaker let every caller through when half open, counted an operation rather than its attempts, counted client errors, was changed by asking for its status, and was not consulted again between attempts. | `circuit breaker: …` (3) | CB-* |
| R7 | A caller told to wait for the rate limiter went ahead without a token, and at once when the wait was over 5 s. | `rate limiter: …` (3) | RL-* |
| P | `ClientPool` pooled nothing: it made a new client for every borrower. | `ClientPool: …` (4) | POOL-* |
| E1 | The engine ran in waves, so one slow request held up the rest; it made a client per attempt, so no connection was reused; it retried permanent errors; HEAD and OPTIONS always failed. | `every request gets one line …`, `every manifest method …`, `timeout_ms bounds …` | ENG-shared-queue, ENG-retry-count |
| E2 | If a worker thread could not be started, `processBatch` returned while the others still used its memory. | by construction: `std.Io.Group` is awaited on every path | — |
| E3 | A response body that was not UTF-8 gave an invalid JSON line, a long one was cut inside a character, and a short write lost the rest of the line. | `RFC 8259 §8.1: …`, `a long body …`, `a writer that takes a few bytes …` | MAN-*, ENG-short-write, ENG-output-error |
| E4 | `quantum-curl` wrote its results to stderr. | by hand | — |
| B1 | The CSV reader split records at line breaks inside quoted fields, numbered requests by valid rows rather than by row, and accepted `nan` as a temperature. | `RFC 4180 §2.6 …`, `parseContent: …` (2) | CSV-* |
| B2 | A result that could not be stored, or whose text could not be copied, was dropped after it had been paid for. | `BatchExecutor: every request ends as one result …` | BATCH-queue |

## Third pass: provider clients

Checked on 2026-12-23 against the providers' documentation; no live API was
called. Tests are in `src/ai_wire_test.zig` and `src/model_costs.zig`,
mutations in `tests/mutations/dialects.json`.

| ID | Defect | Test(s) | Mutation(s) |
|---|---|---|---|
| A1 | `temperature` was always sent. Current Claude and GPT-6 models refuse it. It and `top_p` are now sent only when the caller changes them. | `Messages request: …`, `Responses request: …` | AN-temperature, AN-top-p, RE-temperature |
| A2 | Signed or encrypted reasoning was dropped, so the next request of a tool loop failed or lost it. `AIMessage.provider_content` carries the turn and goes back only to the provider that wrote it. | `Anthropic stream, published: the thinking block …`, `Gemini, published: a signed function call …`, `Responses stream: …`, `a turn is replayed only …` | AN-signature, AN-thinking-dropped, GE-signature, RE-reasoning-replay, X-replay-provider |
| A3 | Usage lost cached input tokens (Anthropic) and reasoning tokens (Gemini, xAI). | `Anthropic usage, published: …`, `Gemini stream: …`, `xAI response, published: …` | AN-cached-input, GE-thought-bill, RE-xai-reasoning |
| A4 | A stream that was cut, or that reported an error, ended as a success. It is now `StreamInterrupted` or the reported error. | `every provider: a stream that stops …`, `Anthropic stream, published error event …` | X-interrupted, X-stream-error, AN-interrupted, GE-interrupted, CF-interrupted |
| A5 | Events larger than a fixed buffer (16 or 128 KB) were dropped without a word. | `every provider: an event larger …` | — |
| A6 | A function call that came only as a finished item, with no deltas before it, was never delivered. The tests also hold each call and text to one delivery. | `OpenAI stream, published …` (2), `Responses stream: …` | RE-text-twice, RE-args-twice, RE-item-only-call |
| A7 | Attachments, tool choice, effort and MCP fields had shapes the APIs do not take. | `Messages request: …`, `Responses request: …` | AN-effort-place, AN-choice-required, RE-attachment-shape, RE-strict, RE-container |
| A8 | Most default models had been retired, and Vertex's `global` location had the wrong host. | `… config helpers name …`, `Vertex endpoints: …` | — |
| A9 | A model with no known price cost 0, and similar names shared a price. The cost is now null, and names match exactly or as a dated snapshot. | `an unknown model has no price …`, `long prompts: …`, `a price that depends on the hour …` | CO-* |
| A10 | HeyGen v1/v2 and Meshy v1 endpoints are past or near their end. The clients use v3 and v2. | `HeyGen v3: …`, `Meshy v2: …` | HG-*, ME-* |
| A11 | Speech models near their end were the defaults; a WAV reply was wrapped in a second WAV header. | `OpenAI transcription: …`, `Gemini speech: …` | STT-languages, TTS-double-wav |
| A12 | A speech or transcription model that its provider has shut down would have failed with a vague upstream error. Each now carries its shutdown date and is refused from that day with the replacement named. | `shutdown dates: …`, `OpenAI speech after the shutdown …`, `Gemini 2.5 speech after …`, `OpenAI transcription after …` | TTS-*-clock, STT-*-clock, TTS-early, TTS-default-old |
| A13 | Gemini 3.8 reads out speaker names and directions left in the text. They go in `speechMetadata`. | `Gemini 3.8 speech: …` | TTS-style-spoken, TTS-speaker-spoken |

## Not finished, or limits that stay

These are not open findings; they are the edges of what this branch
vouches for, and the README states them.

- **Streaming paths do not verify gzip/zlib trailers.** `*StreamToWriter`
  and `postSseStream` decode with std's decoder, which detects malformed
  deflate data but not a CRC-32/Adler-32 mismatch; only buffered reads
  compare the trailer. Over TLS the record MAC covers integrity anyway.
- **IPv6 literal URLs** (`http://[2606:4700::1]/`) cannot be connected:
  std's `HostName` refuses the bracketed form. They are classified
  correctly; `public_only` pins resolved IPv6 addresses fine.
- **DNS pinning applies only where a hop is checked**: every hop under
  `public_only`, redirect hops under `default`. A first request under
  `default` resolves through std as before.
- **`gcloud` / `gcp-token-refresh` are found through `PATH`** (M3 accepted
  part): the command is a fixed argv, but a writable directory early in
  `PATH` can still shadow it.
- **No provider client has met a live API here.** Published replies cover
  Anthropic Messages, OpenAI and xAI Responses, Gemini and Vertex; the
  others are tested against bodies written from field lists or against
  hostile input. That is why the AI adapters are outside the promoted scope.
- **Zigix kernel gaps #5 (socket options accepted but not applied) and
  #6 (small socket buffers)** are kernel-side and open; see
  `ZIGIX_INTEGRATION.md`. The client needs nothing further for HTTPS.
