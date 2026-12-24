# http_sentinel

http_sentinel is a pure-Zig HTTP/1.1 client library: it sends requests over TCP or TLS through `std.http.Client` and reads the responses (buffered, streamed to a writer, or as server-sent events), with no C and no libc, on Zig 0.17.0 with the forge's patches.

**It needs our patched Zig 0.17.0 and does not compile with the official one.** The standard library of the official release does not check that whoever signed a server's certificate is a certificate authority ([ziglang/zig #35877](https://codeberg.org/ziglang/zig/issues/35877), [#37353](https://codeberg.org/ziglang/zig/issues/37353)), so an HTTPS connection made with it can be intercepted. To install ours, from the root of this repository:

```sh
scripts/patch-zig-0.17.sh                        # to ~/.local/zig-0.17.0-p2; your own Zig is left alone
cd programs/http_sentinel && ~/.local/zig-0.17.0-p2/zig build
```

The script downloads the official 0.17.0, checks it against ziglang.org's checksum and applies the two patches beside it. It needs `curl`, `xz` and `patch`.

On top of the client it has a retry policy, a client pool and a JSON Lines request engine, also promoted. The package also carries clients for AI-provider APIs and a CSV batch runner for them, which are **not** part of the promoted scope below.

**Developed by [QUANTUM ENCODING LTD](https://quantumencoding.io)**

## Promoted scope

Listed in the forge's "Promoted libraries" table for exactly this, with external anchors for every public function and every anchor mutation-tested:

| Part | Source | Anchored to |
|---|---|---|
| `HttpClient`: GET, POST, PUT, PATCH, DELETE, HEAD, buffered / `*StreamToWriter` / `postSseStream` / `postStreaming` / `postExtractHeader` / `getFull` / `getNoRedirect` / `downloadLargeFile` | `src/http_client.zig` | RFC 9112 §3, §6.2, §7.1 and RFC 9110 §5, §8.4, §9.3.2, §15 over a loopback server (`src/wire_test.zig`, `src/head_status_test.zig`); gzip bytes from the gzip tool, zlib bytes from CPython |
| Redirects | `src/http_client.zig` | RFC 9110 §15.4; curl CVE-2018-1000007 / CVE-2022-27776 credential rules |
| Persistent connections, deadlines, cancellation, `request`, `last_outcome` | `src/http_client.zig`, `src/runtime.zig` | RFC 9112 §6.3, §8, §9.2, §9.3 and RFC 9110 §9.2.2, §15.2 over a scripted keep-alive server (`src/connection_test.zig`) |
| `requestStream`: the head first, then the body; `requestStreamFrom`: a request body read while it is sent; bodies as sent; the checks on a response head | `src/http_client.zig` | RFC 9110 §9.3, §15.2, RFC 9112 §4, §7.4 and heads curl's own tests refuse, over the scripted server (`src/stream_test.zig`) |
| Retry-After and HTTP-date | `src/http_date.zig` | RFC 9110 §5.6.7 and §10.2.3 examples; epoch values from BSD `date` |
| Retry policy, backoff, circuit breaker, rate limit | `src/retry/retry.zig` (`retry`) | RFC 9110 §9.2.2, §15.5.9, §15.6.4, RFC 6585 §4, RFC 8470 §5.2; the AWS Architecture Blog backoff formulas; requests counted on the wire, delays checked in virtual time (`src/retry_test.zig`) |
| Client pool | `src/pool/client_pool.zig` (`ClientPool`) | connections and borrowers counted on the wire (`src/engine_test.zig`) |
| Manifest engine | `src/engine/*.zig` (`engine`) | JSON Lines and RFC 8259 §8.1 for the output, RFC 9110 field syntax for the input, the retry rules above on the wire (`src/engine_test.zig`) |
| Destination policy (SSRF) | `src/net_policy.zig` | IANA IPv4/IPv6 special-purpose registries (RFC 6890), CPython `ipaddress.is_global`, WHATWG URL IPv4 parser examples (`src/security_test.zig`); addresses dialled and the TLS server name (RFC 6066 §3) recorded behind a fake resolver (`src/connection_test.zig`) |
| Server-sent events | `src/sse.zig` | WHATWG HTML §9.2.6 example streams (`src/tier1_anchors.zig`) |
| Trust anchors from memory | `src/ca.zig`, `HttpClient.setCaBundlePem` | ISRG Root X1 and its crt.sh SHA-256; a filesystem-refusing `std.Io` proves no trust-store scan |
| Base64 | `src/encoding/base64.zig` | RFC 4648 §10 vectors, §4/§5 alphabets, §3.3 rejection |
| multipart/form-data | `src/multipart.zig` | RFC 7578, RFC 2046 boundary grammar, WHATWG HTML escaping, curl 8.7.1 request captures |

Not promoted: `src/ai/*`, `src/audio/*`, `src/batch/*`, `src/model_costs.zig` and the `zig-ai` executable. Every red-team finding in them is fixed and has a regression test (`fixes.md`), and the request shapes, streams and usage accounting follow the providers' documentation of December 2026. They stay out because no test here has met a live API: published examples cover replies and streams of Anthropic Messages, OpenAI and xAI Responses, Gemini and Vertex, and nothing published covers what a provider refuses.

## The head first, then the body

`requestStream` is for a caller that decides by the status or a header what to do with a body, such as a download tool. It takes any method, calls `Receiver.head` once with the final response's status, field lines, raw bytes, final URL and redirect count, and writes the body to the writer that returns. Null refuses the body and closes the connection.

```zig
fn head(response: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
    if (@intFromEnum(response.status) >= 400) return null;
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx));
    return out;
}

const result = try client.requestStream(.GET, url, &.{}, null, .{ .ctx = out, .head = head }, .{ .timeout_ns = 60 * std.time.ns_per_s });
try out.flush();
if (!result.complete) return error.Refused; // head returned null
```

`Receiver.redirect`, if given, is called with each redirect response, before the client decides whether to follow it. The deadline covers the whole call, and with one `head` runs on another thread while the caller waits. The body's length, last chunk and checksum can only be checked at its end, so write a download to a temporary file and keep it when the call succeeds. `.decode_body = false` asks for no compression and delivers the body as the server sent it, in every call that takes options.

`requestStreamFrom` does the same with a request body that is read while it is sent, such as a file too large for memory. `BodySource.open` returns a reader at the body's first byte and `length` says how many bytes to send:

```zig
const Upload = struct {
    file: std.Io.File,
    io: std.Io,
    buffer: [65536]u8 = undefined,
    reader: std.Io.File.Reader = undefined,

    fn open(ctx: ?*anyopaque) error{BodyUnavailable}!*std.Io.Reader {
        const self: *Upload = @ptrCast(@alignCast(ctx));
        self.reader = self.file.reader(self.io, &self.buffer);
        self.reader.seekTo(0) catch return error.BodyUnavailable;
        return &self.reader.interface;
    }
};
const source: HttpClient.BodySource = .{ .length = size, .ctx = &upload, .open = Upload.open };
const result = try client.requestStreamFrom(.PUT, url, &.{}, source, receiver, .{});
```

`open` is called again when the body has to be sent again: after a 307 or 308, or when a kept connection turned out to be closed and the method may be repeated. A source that cannot start over returns `error.BodyUnavailable`. A reader that fails or ends early is `error.BodyReadFailed` or `error.BodyTooShort`, and the connection is closed.

A server may refuse an upload before it has all of it, say with a 413. If a write then fails, or the server takes in nothing for `RequestOptions.send_stall_ns` (default 60 s) or until just before the call's deadline, sending stops and the answer already there is the response, for every call that sends a body. `last_outcome.body_cut` is then true, the connection is closed, a redirect is handed back instead of followed, and `retry.mayRetry` says no. An early 2xx does not count: the call ends with the error of the write, or `error.Timeout` for a stall. Nothing is read while the body is sent, so over https an answer can still be lost when a server closes in the same instant and its kernel was holding the answer back (no `TCP_NODELAY`).

## Behaviour that matters for security

- **Headers.** Every outbound header must be an RFC 9110 field line (name = `1*tchar`, value = VCHAR / obs-text / SP / HTAB); anything else fails with `error.InvalidHeader` before a connection is opened. A header that `std.http.Client` also writes (`Host`, `Authorization`, `User-Agent`, `Connection`, `Accept-Encoding`, `Content-Type`) is sent once, with the caller's value.
- **Framing.** The client writes `Content-Length` itself. One the caller sets is dropped when it is right and `error.InvalidHeader` when it is not, as is any `Transfer-Encoding`. DELETE may carry a body; GET, HEAD and OPTIONS may not (`error.BodyNotAllowed`).
- **Redirects.** Followed by the client itself, up to `RequestOptions.max_redirects` (default 3; `downloadLargeFile` 10; `getNoRedirect` 0, which hands back the 3xx). 301/302 turn POST into GET, 303 turns anything but HEAD into GET, 307/308 keep method and body. A change of scheme, host or port drops every header except `Accept`, `Accept-Encoding`, `Accept-Language`, `Cache-Control`, `Content-Type`, `Pragma` and `User-Agent`, so API keys never follow a redirect. https → http is refused (`error.InsecureRedirect`); only http and https are followed.
- **Destinations.** `client.address_policy` is `.default` or `.public_only`. Under `.default` the first request goes where the caller points it, and a redirect may not move into a special-purpose address unless the first request already targeted one. Under `.public_only` every hop is resolved, refused if *any* answer is special-purpose, and connected to the exact address that was checked. Special-purpose means the IANA registries' not-globally-reachable blocks plus multicast, reserved, deprecated transition prefixes and all IPv6 outside `2000::/3`; IPv4-mapped and NAT64 addresses are judged by the IPv4 address inside. `net_policy.isPrivateRedirect(url)` is the DNS-free string check.
- **Bodies.** Content-Encoding gzip and deflate are decoded; a body that fails to decode is an error, never returned raw. Every way of reading a body compares the gzip CRC-32/ISIZE and zlib Adler-32 trailers, which std reads but does not check (`error.CorruptBody`), and requires the message to be complete (`error.IncompleteBody`); decoding is `programs/zig_inflate`. Streaming calls hand bytes over before the check, so discard what they delivered when they fail. `max_body_size` (default 64 MiB) caps the decoded size of a buffered body and `max_stream_size` that of a streamed one (default: 1 GiB when compressed, no cap otherwise); past either is `error.StreamTooLong`, never a silent cut.
- **Response heads.** A status that is not three digits, a field line without a colon, and a NUL, CR or LF inside a line are `error.HttpHeadersInvalid`, as in curl; std lets them through. Unlike curl, std also refuses heads whose lines end in a bare LF, folded field lines, and a head over `client.client.read_buffer_size` (8 KiB unless set).
- **Refused certificates.** The error says why: `CertificateHostMismatch`, `CertificateExpired`, `CertificateNotYetValid`, `CertificateNotTrusted` (self-signed, unknown issuer, missing intermediate) or `CertificateInvalid`. Any other handshake failure is `TlsInitializationFailed`. std hides the reason, so a failed handshake is followed by one more to the same host, or the same checked address, that sends no request and only names the failure (at most 10 s; not through a proxy). With several faults a wrong name is reported first; dates are only checked against a known issuer, so an expired certificate from an unknown one is `CertificateNotTrusted`.
- **Random bytes.** Before its first TLS connection a client checks that the system gives random bytes, and otherwise fails with `error.EntropyUnavailable` before connecting; std on its own would go on with keys that can be guessed. A process made by fork needs an Io of its own, or it makes the same keys as its parent. A request made with std's client directly, through the public field `client`, skips the check.
- **TLS trust.** By default `std.http.Client` loads the system trust store on the first HTTPS request. `setCaBundlePem(pem)` / `setCaBundle(bundle)` replace it and stop that scan; `setCertValidationTime` pins the validation clock.
- **What a certificate is not checked for:** revocation, certificate policies, and name constraints that are not marked critical. A certificate with a critical extension std cannot check, critical name constraints included, is refused, so sites under such a constrained authority do not work. This describes the forge's patched Zig (`scripts/patch-zig-0.17.sh`); an unpatched one also accepts a certificate signed by someone who is no certificate authority.

## Behaviour that matters for reliability

- **Nothing is sent twice by accident.** A request that is not idempotent (RFC 9110 §9.2.2) is repeated only when nothing was sent, when the server refused it unprocessed (408, 425, 429, or 503 with a Retry-After), or when the caller vouches for it with `RequestPolicy.idempotent` or an `Idempotency-Key` header. Idempotent requests are also repeated after 500, 502, 503, 504, 529 and lost connections. `HttpClient` itself resends one thing: an idempotent request, once, when a pooled connection turns out to be dead.
- **Waiting.** `retry.RetryEngine.request` waits for the server's Retry-After plus its own backoff, or for the backoff alone: `min(max_delay_ms, base_delay_ms * multiplier^n)` less up to `jitter_factor` of it. When the server asks for more than `max_retry_after_ms`, its response is returned instead.
- **Deadlines.** `RequestOptions.timeout_ns`, or `HttpClient.request_timeout_ns` for every call, bounds the whole call: connect, redirects and body. It needs an Io with concurrency; without one the call fails with `error.ConcurrencyUnavailable` rather than running unbounded. `RequestOptions.connect_timeout_ns` bounds only the opening of each connection (name lookup, connect, TLS handshake) and ends in `error.ConnectTimeout`, with nothing sent on that connection.
- **Cancellation.** Canceling the task that runs a request, a backoff or `Engine.processBatch` interrupts it with `error.Canceled`.
- **Incomplete responses are errors.** A body shorter than its Content-Length is `error.IncompleteBody`.
- **Connections** go back to the pool only after a complete exchange with nothing left over; 204 and 304 responses end at their header section.
- **Threads.** One `HttpClient` serves one thread at a time; `ClientPool`, `RetryEngine` and `Engine` are thread-safe. Clients made with `init` share one process-wide `std.Io.Threaded`.
- **Rate limit.** `max_requests_per_minute` is a token bucket: that many may go at once, then that many per minute.

## No C

`zig build test` runs `tools/no_c_gate.zig`, which fails if any `.zig` or `.zon` file under this directory contains a C import, `extern "c"`, a `std.c` reference, `link_libc = true`, a system-library or libc link, or C source compilation, if any C/C++/Objective-C source or header is present, or if the `zigix` or `recon` ELF has a `PT_INTERP` or `DT_NEEDED` entry. `zig build no-c` runs it alone.

## Build and test

```bash
zig build           # library module, zig-ai, quantum-curl, attack-tests, http-bench, recon
zig build test      # every test root + the attack suite + the no-C gate
zig build no-c      # the no-C gate alone
zig build zigix     # static Zigix demo (-Dzigix-url, -Dzigix-arch, -Dzigix-ca-pem, -Dzigix-cert-epoch-ns)
zig run tools/mutate.zig -- "$(command -v zig)" /tmp/mutate-cache   # replay every recorded mutation
```

`zig build test` runs every test root listed in `build.zig`, the 11-check
`attack-tests` executable and the no-C gate, on the forge's patched Zig 0.17.0.
0.17 caches test results, so count tests from a fresh `--cache-dir`.
`-Dtest-filter=<text>` runs only the tests whose name contains the text.
No test needs a network or an API key. `MUTATIONS.md` records the replay of
every mutation in `tests/mutations/*.json`.

The live-network tests in `tests/http_client_test.zig` hit `httpbin.org` and are not part of `zig build test`; run them by hand.

## Zigix

`zig build zigix` produces a statically linked, interpreter-free ELF that runs as Zigix userspace through the Linux syscall ABI. On `https://` it hands its compiled-in PEM bundle to `setCaBundlePem`, so the image needs no CA files and no trust-store scan happens. Kernel-side status: [ZIGIX_INTEGRATION.md](ZIGIX_INTEGRATION.md).

## Not finished

Every finding in `findings.md` and every defect found while closing them is
fixed, with the regression test and commit recorded in `fixes.md`. What this
library still does not do:

- `http://[::1]/` and other IPv6 addresses in brackets work, without a zone
  (`%25en0`), which is refused.
- Under the `.default` policy the first request resolves through std without
  pinning; only `.public_only` and redirect hops are resolved, checked and pinned.
- Vertex finds `gcloud` / `gcp-token-refresh` through `PATH`.
- Published replies cover Anthropic Messages, OpenAI and xAI Responses, Gemini
  and Vertex. The clients for HeyGen, Meshy, ElevenLabs, Cloudflare and speech
  are tested against bodies written from the providers' field lists, or against
  hostile input only. No provider client is tested against a live API.
- `model_costs` is a table of list prices taken in December 2026. A model that
  is not in it has no price (null), never a guess.
- Zigix kernel gaps #5 and #6 (socket options not applied, small socket buffers)
  are kernel-side; see `ZIGIX_INTEGRATION.md`.

## Consumers / API stability

`http_sentinel` exposes no C ABI. It is a Zig module, `b.addModule("http-sentinel")`, imported as:

```zig
exe_module.addImport(
    "http-sentinel",
    b.dependency("http_sentinel", .{}).module("http-sentinel"),
);
```

The public API is the export set of `src/lib.zig`. In-tree consumers that break if a symbol is renamed, removed or changes signature:

| Consumer | How it depends |
|---|---|
| `programs/http_sentinel_ffi` | none: it wraps `std.http.Client` itself |
| `programs/zig_agent` | `HttpClient.initWithIo` through its `build.zig` |
| `programs/gcp_auth` | `b.dependency("http_sentinel").module("http-sentinel")` |
| `programs/zig_ai_server` | same; used in `iap.zig`, `stream.zig`, `search.zig`, `gcp.zig` |
| `programs/qai_chat` | `build.zig.zon` dependency |
| `programs/quantum_curl` | `build.zig.zon` dependency (wrapper program) |
| `programs/zig_ai` | `build.zig.zon` dependency |
| `programs/zbrowse` | `build.zig.zon` dependency |
| `zig_core_utils/zcurl` | builds `src/lib.zig` as a module; uses `requestStream`, `requestStreamFrom`, `multipart`, `setCaBundlePem`, `address_policy`, `last_outcome` and `client.read_buffer_size` |

Update the consumers in the same change as any export-set change, or don't make it.
