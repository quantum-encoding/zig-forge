# http_sentinel

http_sentinel is a pure-Zig HTTP/1.1 client library: it sends requests over TCP or TLS through `std.http.Client` and reads the responses (buffered, streamed to a writer, or as server-sent events), with no C and no libc, on Zig 0.17 and 0.16.

The same package also carries clients for AI-provider APIs, a CSV batch runner and the quantum-curl engine, all built on that HTTP client. Those are **not** part of the promoted scope below.

**Developed by [QUANTUM ENCODING LTD](https://quantumencoding.io)**

## Promoted scope

Listed in the forge's "Promoted libraries" table for exactly this, with external anchors for every public function and every anchor mutation-tested:

| Part | Source | Anchored to |
|---|---|---|
| `HttpClient`: GET, POST, PUT, PATCH, DELETE, HEAD, buffered / `*StreamToWriter` / `postSseStream` / `postStreaming` / `postExtractHeader` / `getNoRedirect` / `downloadLargeFile` | `src/http_client.zig` | RFC 9112 §3, §6.2, §7.1 and RFC 9110 §5, §8.4, §9.3.2, §15 over a loopback server (`src/wire_test.zig`, `src/head_status_test.zig`); gzip bytes from the gzip tool, zlib bytes from CPython |
| Redirects | `src/http_client.zig` | RFC 9110 §15.4; curl CVE-2018-1000007 / CVE-2022-27776 credential rules |
| Destination policy (SSRF) | `src/net_policy.zig` | IANA IPv4/IPv6 special-purpose registries (RFC 6890), CPython `ipaddress.is_global`, WHATWG URL IPv4 parser examples (`src/security_test.zig`) |
| Server-sent events | `src/sse.zig` | WHATWG HTML §9.2.6 example streams (`src/tier1_anchors.zig`) |
| Trust anchors from memory | `src/ca.zig`, `HttpClient.setCaBundlePem` | ISRG Root X1 and its crt.sh SHA-256; a filesystem-refusing `std.Io` proves no trust-store scan |
| Base64 | `src/encoding/base64.zig` | RFC 4648 §10 vectors, §4/§5 alphabets, §3.3 rejection |
| multipart/form-data | `src/multipart.zig` | RFC 7578, RFC 2046 boundary grammar, WHATWG HTML escaping, curl 8.7.1 request captures |

Not promoted: `src/ai/*`, `src/audio/*`, `src/batch/*`, `src/engine/*`, `src/retry/*`, `src/pool/client_pool.zig`, `src/model_costs.zig` and the `zig-ai` / `quantum-curl` executables. Every red-team finding in them is fixed and has a regression test (`fixes.md`), but provider coverage is partial: published response goldens exist for Anthropic Messages, OpenAI Responses, Gemini and Vertex only.

## Behaviour that matters for security

- **Headers.** Every outbound header must be an RFC 9110 field line (name = `1*tchar`, value = VCHAR / obs-text / SP / HTAB); anything else fails with `error.InvalidHeader` before a connection is opened. A header that `std.http.Client` also writes (`Host`, `Authorization`, `User-Agent`, `Connection`, `Accept-Encoding`, `Content-Type`) is sent once, with the caller's value.
- **Redirects.** Followed by the client itself, up to `RequestOptions.max_redirects` (default 3; `downloadLargeFile` 10; `getNoRedirect` 0, which hands back the 3xx). 301/302 turn POST into GET, 303 turns anything but HEAD into GET, 307/308 keep method and body. A change of scheme, host or port drops every header except `Accept`, `Accept-Encoding`, `Accept-Language`, `Cache-Control`, `Content-Type`, `Pragma` and `User-Agent`, so API keys never follow a redirect. https → http is refused (`error.InsecureRedirect`); only http and https are followed.
- **Destinations.** `client.address_policy` is `.default` or `.public_only`. Under `.default` the first request goes where the caller points it, and a redirect may not move into a special-purpose address unless the first request already targeted one. Under `.public_only` every hop is resolved, refused if *any* answer is special-purpose, and connected to the exact address that was checked. Special-purpose means the IANA registries' not-globally-reachable blocks plus multicast, reserved, deprecated transition prefixes and all IPv6 outside `2000::/3`; IPv4-mapped and NAT64 addresses are judged by the IPv4 address inside. `net_policy.isPrivateRedirect(url)` is the DNS-free string check.
- **Bodies.** Content-Encoding gzip and deflate are decoded; a body that fails to decode is an error, never returned raw. Buffered reads also verify the gzip CRC-32/ISIZE and zlib Adler-32 trailers, which std reads but does not check. `max_body_size` (default 64 MiB) caps the decoded size and fails with `error.StreamTooLong` rather than truncating.
- **TLS trust.** By default `std.http.Client` loads the system trust store on the first HTTPS request. `setCaBundlePem(pem)` / `setCaBundle(bundle)` replace it and stop that scan; `setCertValidationTime` pins the validation clock.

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

`zig build test` from a fresh `--cache-dir` (0.17 caches test results, so a warm
cache reports fewer) runs 237 tests on both Zig 0.17.0-p1 and 0.16.0: the
library and its inline tests (160), `engine/manifest.zig` (13),
`security_test.zig` SSRF anchors (14), `head_status_test.zig` (1),
`tier1_anchors.zig` (22), `wire_test.zig` loopback anchors (26) and the gate's
own test (1), plus the 11-check `attack-tests` executable and the no-C gate.
No test needs a network or an API key. `MUTATIONS.md` records the replay of
every mutation in `tests/mutations/*.json`.

The live-network tests in `tests/http_client_test.zig` hit `httpbin.org` and are not part of `zig build test`; run them by hand.

## Zigix

`zig build zigix` produces a statically linked, interpreter-free ELF that runs as Zigix userspace through the Linux syscall ABI. On `https://` it hands its compiled-in PEM bundle to `setCaBundlePem`, so the image needs no CA files and no trust-store scan happens. Kernel-side status: [ZIGIX_INTEGRATION.md](ZIGIX_INTEGRATION.md).

## Not finished

Every finding in `findings.md` and every defect found while closing them is
fixed, with the regression test and commit recorded in `fixes.md`. What this
library still does not do:

- Streaming reads (`*StreamToWriter`, `postSseStream`) decode gzip/deflate but
  do not compare the CRC-32/Adler-32 trailer; buffered reads do.
- `RequestOptions.timeout_ns` is accepted and ignored: `std.http.Client` has no
  per-request timeout to wire it to.
- URLs with a bracketed IPv6 literal host cannot be connected (`std.http.Client`
  refuses them); they are classified correctly by `net_policy`.
- Under the `.default` policy the first request resolves through std without
  pinning; only `.public_only` and redirect hops are resolved, checked and pinned.
- Vertex finds `gcloud` / `gcp-token-refresh` through `PATH`.
- Published-response goldens cover Anthropic Messages, OpenAI Responses, Gemini
  and Vertex only; the other provider clients are tested against hostile input
  but not against a published response.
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
| `programs/gcp_auth` | `b.dependency("http_sentinel").module("http-sentinel")` |
| `programs/zig_ai_server` | same; used in `iap.zig`, `stream.zig`, `search.zig`, `gcp.zig` |
| `programs/qai_chat` | `build.zig.zon` dependency |
| `programs/quantum_curl` | `build.zig.zon` dependency (wrapper program) |
| `programs/zig_ai` | `build.zig.zon` dependency |

Update the consumers in the same change as any export-set change, or don't make it.
