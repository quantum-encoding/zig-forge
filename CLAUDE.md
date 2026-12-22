# zig-forge — instructions for AI coding agents

Rules only. The reasons, the incidents behind each rule, wave results and mutation-test
evidence live in `docs/CLAUDE-audit-history.md`. Read that when a rule looks arbitrary.

## Promoting an in-tree library (all four, before any money/key/auth consumer uses it)

1. **External anchors.** Tests whose inputs AND expected outputs come from something the
   author did not write: spec vectors, a third-party service, another implementation's
   goldens. Roundtrip tests (`decode(encode(x)) == x`) do not count; delete them all and every
   public function must still be covered. **Mutation-test each anchor**: break the thing it
   guards, see red, revert, see green, record it. A hash of your own output is a *drift lock*,
   not an anchor; label it so.
2. **The name says the direction.** `zig_X` implements X both ways or is renamed
   (`zig_X_reader`, `zig_X_writer`, `zig_X_to_Y`).
3. **`build.zig` exposes what the name implies** (`addModule`/`addLibrary`) plus a
   `zig build test` target. An executable-only build is not a library.
4. **README first sentence agrees with the source** on verb, direction and scope. Check this
   first; it is the cheapest.

To promote: run the audit against all four, add a row to the table below, add a
`// for X, use zig_Y` line to each consuming project's CLAUDE.md.

## Promoted libraries

| Library | Scope (promoted for exactly this) | Anchor |
|---|---|---|
| `programs/zig_base58` | Base58 / Base58Check (BTC, Tron, Doge, LTC, Ripple, IPFS) | Bitcoin Core `base58_encode_decode.json`, real addresses |
| `programs/zig_csv2json` | One-way CSV/TSV/KV → JSON CLI | RFC 8259 §6, RFC 4180 examples |
| `programs/zig_msgpack` | MessagePack encode + decode, DoS-hardened | Spec opcode vectors, 50k-deep payload |
| `programs/zig_toml` | TOML 1.0.0 parser, read-only | toml-test corpus, spec examples |
| `programs/zig-quantum-encryption/src/ml_dsa.zig` | **ML-DSA-65 only** (not 44/87) | NIST ACVP FIPS 204 KATs, byte-exact |
| `programs/zig-quantum-encryption/src/ml_kem_api.zig` | **ML-KEM-768 only** (not 512/1024) | NIST ACVP FIPS 203 KATs, byte-exact |
| `programs/zig_docx` | **DOCX read + write only**; its XLSX/PDF/RAG surfaces are NOT promoted, and `xlsx.zig` deliberately does not neutralise CSV formula injection (consumer's job, see `src/xlsx.zig:162`) | LibreOffice-authored `.docx` with CPython-derived CRCs/text, APPNOTE + ECMA-376 assertions, tampered negatives, mutation-tested |
| `programs/zig_jwt` | RFC 7519 HMAC sign + verify (HS256/384/512), constant-time compare, `alg:none` refused | RFC 7515 A.1, jwt.io goldens, independent `std.crypto` signer, negatives |
| `programs/zig_darwin_kit` | ObjC block ABI (`Block`), mach time, `AuditToken`, runtime macOS version, `malloc`-owned out-params, NUL-termination | libdispatch copies/invokes the blocks; libbsm `audit_token_to_*`; kernel `CLOCK_UPTIME_RAW`; `getpid`/`uname`; mutation-tested |
| `programs/zig_endpoint_sec` | EndpointSecurity client: `sys` bindings for the macOS 27 SDK (133 structs, 162 event types), `Client`/`Message`/`Event`/`Exec`, version-gated fields, weak imports for post-10.15 APIs | Apple clang `sizeof`/`offsetof`/enumerator table generated from the SDK (`tools/gen_layout_anchors.py`), version gates from the header comments, live `es_new_client` refusal; mutation-tested |
| `programs/http_sentinel` | **HTTP/1.1 client, retry, pool and manifest engine**: `HttpClient` (all methods, buffered / streamed / SSE, deadlines, cancellation, connection reuse), `retry` (what may be resent, Retry-After, jittered backoff, circuit breaker, rate limit), `ClientPool`, `engine` (JSON Lines requests in, results out), redirects (RFC 9110 §15.4, credentials dropped cross-origin, no https→http), `net_policy` SSRF classification + `public_only` resolve-check-pin, `sse`, `ca` PEM trust anchors (no trust-store scan), `encoding/base64`, `multipart`. Its AI-provider, audio and CSV batch surfaces are NOT promoted | RFC 9112/9110 wire vectors over loopback (gzip-tool and CPython-zlib bodies), curl CVE-2018-1000007/2022-27776 redirect rules, IANA special-purpose registries + CPython `ipaddress` + WHATWG URL IPv4 examples, WHATWG SSE examples, RFC 4648 §10, RFC 7578/2046 + curl 8.7.1 captures, ISRG Root X1 vs crt.sh SHA-256, RFC 9112 §6.3/§8/§9 and RFC 9110 §9.2.2/§10.2.3 over a scripted keep-alive server, AWS backoff formulas in virtual time; no-C gate (text + ELF) in `zig build test`; mutation-tested (`MUTATIONS.md`) |

Everything not in this table is unaudited. In new code: never hand-roll Base58, RLP, bech32 or
any binary-serialisation parser for money-touching paths; use a vetted dependency on the Rust
side or wait for the audit. Mark existing hand-rolled parsers `// TODO(audit): migrate to <canonical>`
instead of extending them.

## Libraries other repos link

- `libs.toml` lists every archive another repo links; `scripts/build-consumed-libs.sh [name…]`
  builds, checks and stamps them. Never hand a consumer a plain `zig build` archive (Debug,
  unstamped). A new consumer or archive is a new `libs.toml` row.
- A row's `build` and `sources` are part of the consumer's `baton release` identity: change
  one and every consumer's `release.toml` must change with it, or the script refuses to stamp.
- A new `b.path("../…")` or `.path = "../…"` in a consumed program's build makes the script
  fail until the row's `sources` covers it (`scripts/zig-source-id.sh --deps <dir>`).
- Consumed archives are built only with the patched Zig 0.17.0 (`scripts/patch-zig-0.17.sh`
  installs it to `~/.local/zig-0.17.0-p1` from the official tarball by checksum, plus
  `scripts/zig-0.17.0-ios-nullfile.patch`). The build scripts pick it through
  `scripts/zig-toolchain.sh` (`$ZIG`, else that install, else PATH `zig`) and refuse any other
  Zig; never edit PATH or Homebrew for it. Its identity (`zig version` + the patch's sha256) is
  stamped as `<lib>-toolchain.txt`, which `check-archive-stamp.sh` verifies, so a vanilla-0.17.0
  archive cannot pass for a patched one. Never stamp with a dev build (`~/.local/zig-master`).
- Stamp an archive only through `scripts/stamp-archive.sh` (`<lib>-source-id.txt` +
  `<lib>-toolchain.txt` + `<lib>.a.sha256`), after its last write; gates verify with `scripts/check-archive-stamp.sh`.
  Never track a stamp whose archive is ignored. Prove an Apple archive with
  `scripts/check-apple-archive.sh` (ld64 skips a misaligned member with only a warning).
  `scripts/test-archive-gates.sh` covers all of it.
- Only the program's `zig build lib` step writes an archive at a row's `artifacts` path, and only
  in ReleaseSmall/ReleaseFast (Debug/ReleaseSafe fail with a pointer to the script). Plain
  `zig build` and every other step install under `zig-out/lib/dev/` (endpoint_sec's `xcode` under
  `zig-out/lib/xcode/`), so a local build cannot replace a stamped archive the stamp still calls
  fresh. A new row whose artifact sits in its program's `zig-out/lib/` needs the same `lib` step
  (`programs/simd_crypto_ffi/build.zig`); never `b.installArtifact` the consumed archive.

## Anti-patterns: grep for these before reading a file in detail

`zig-lens --strict programs/<dir>/` catches 1–4. 5–7 are human-review only.

1. **JSON-IN-FMT** — `allocPrint`/`bufPrint` with `{{"key":"{s}"}}`. Unescaped input breaks or
   forges JSON. Use `std.json.Stringify` (`valueAlloc`, or streaming for heterogeneous arrays);
   delete per-file `escapeJson` helpers.
   `grep -nE 'allocPrint|bufPrint'` and inspect for `{{"`, `\":`, `,\"`.
2. **SHELL-CHILD** — `Child` with `/bin/sh -c <built string>`. Use argv-mode `Child.init`; tools
   surfaced to LLMs take `argv: string[]`, never a string; pipes/redirects in native Zig.
   `grep -nE 'process\.Child|"/bin/sh|"sh".*"-c"'`.
3. **EQL-FOR-SECRETS** — `std.mem.eql` on a signature, HMAC, nonce, token or password. Length-check,
   then `std.crypto.timing_safe.eql` on fixed-size arrays. Enum-like strings are fine; suppress
   false positives with `// zig-lens-ignore: EQL-FOR-SECRETS <reason>`.
   `grep -n 'std\.mem\.eql.*u8'`.
4. **TLS verification off** — `MBEDTLS_SSL_VERIFY_NONE`, `SSL_VERIFY_NONE`, `InsecureSkipVerify`,
   rustls `dangerous()`. The scanner sees only the mbedTLS form; grep the rest.
5. **Hand-rolled binary parsers in money paths** — external vectors before promotion; otherwise
   quarantine with the TODO above.
6. **Wall-clock in security checks** — `std.time.timestamp()` for expiry/replay. Inject a `Clock`;
   monotonic for elapsed time; wall-clock only to emit timestamps; bound attacker-supplied
   `issued_at` by server-side skew.
   `grep -nE 'std\.time\.(timestamp|nanoTimestamp)'`.
7. **Hand-rolled libc struct layouts** — local `extern struct Stat` + `extern "c" fn lstat`. On
   x86_64 macOS the unsuffixed symbols are the legacy 32-bit-inode ABI: sizes and inodes read
   garbage, silently, only on Intel. Use `std.c.fstatat` + `std.c.Stat`; one normalised struct per
   tree (`zdedupe/src/pstat.zig`); `dev` as `u64` `(major << 32) | minor`.
   `grep -nE 'extern "c" fn (l?stat|fstat)|extern struct Stat'`.

## Zig 0.17 gotchas agents keep rediscovering

The forge's Zig is 0.17.0 + `scripts/zig-0.17.0-ios-nullfile.patch` (see "Libraries other repos
link"). Until every machine retires 0.16, code stays dual-compatible: the spellings below compile
on both, and nothing 0.17-only lands.

- Official 0.17.0 cannot compile an iOS/visionOS target that reaches `std.debug.print`
  (`std/Io/Threaded.zig: no field named 'fd' in Io.Threaded.NullFile`). The patched toolchain
  fixes it; do not sweep `std.debug.print` out of libraries. Drop the patch when a 0.17.x ships
  the fix (master has it).
- Un-versioned Apple targets floor at macOS 15 / iOS 18 (0.16: 13 / 15). Always version them:
  `aarch64-macos.26.0`, `aarch64-ios.26.0`, `aarch64-ios.26.0-simulator`
  (`aarch64-ios-simulator.26.0` is refused); in build.zig `.os_version_min = .{ .semver = .{ .major = 26, .minor = 0, .patch = 0 } }`.
  26.0 is the fleet floor; an object newer than the app linking it makes ld warn "built for newer".
- `a ** b` array multiplication is removed: `const x: [N]T = @splat(v);` / `@as([N]T, @splat(v))`;
  string repeats via a comptime `repeat()` helper or a literal.
- `@cImport` is removed. Bind libc by hand over `std.c` (`std.c.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true }, mode)`,
  `termios.lflag.ECHO = false`, `tcsetattr(fd, .NOW, &t)`, `std.c.opendir/readdir`), or small
  `extern "c"` decl files (`cognitive_telemetry_kit/cognitive-tools/src/sqlite3.zig`). No
  translate-c package dependency for libc. A header that is itself an anchor may go through
  `b.addTranslateC` in a test module (`zig_endpoint_sec`), which 0.17 deprecates but keeps.
- `std.builtin.OptimizeMode` tags became `.debug/.safe/.fast/.small`; the old names are decls only,
  so `==`, `!=` and switch prongs on `.ReleaseFast` fail. `const Optimize = std.builtin.OptimizeMode;`
  then `Optimize.ReleaseFast`.
- `b.args` is gone (removed outright in 0.17.0, not deprecated):
  `if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |a| run.addArgs(a);`
- `b.getInstallPath`, `b.lib_dir`, `b.install_path` are gone (configure/build split): lazy paths
  `.{ .relative = .{ .base = .install_lib, .sub_path = lib.out_filename } }` behind `@hasDecl`.
  `Step.Fmt` `.paths` takes LazyPaths (`zdedupe/build.zig`).
- Gone from std: `std.meta.Int` (spell the type; `@Int` is an AstGen error on 0.16),
  `Allocator.dupeZ` (`dupeSentinel(u8, s, 0)`), `std.fmt.bufPrintZ` (`bufPrintSentinel(.., 0)`),
  `std.meta.fields` and `@typeInfo(T).@"struct".fields` (0.17 has `field_names`/`field_types`/
  `field_values`; shims in `zig_endpoint_sec/src/reflect.zig`, `zig_pdf_generator/src/json.zig`),
  `std.ascii.indexOfIgnoreCase` (`findIgnoreCase`), `std.hash.crc.Crc32` (use `std.hash.Crc32`).
  `Type.Fn.params` became `param_types` (`zig_darwin_kit/src/block.zig`). `X25519.recoverPublicKey`
  is infallible (shim in `zig-quantum-encryption/src/hybrid.zig`); `std.zig.Ast.parse` takes
  `ParseOptions` (`zig_lens/src/parser.zig`).
- `zig build --global-cache-dir` is gone (`ZIG_GLOBAL_CACHE_DIR`); `--cache-dir` still works. Cache
  manifests are binary (`zig cache-cat`), and 0.17 caches test results: a second
  `zig build test` in the same cache reports fewer tests. Count tests from a fresh `--cache-dir`.
  Never share a `.zig-cache` between 0.16 and 0.17.
- A `--libc` file needs `darwin_sdk_dir=` and, for Linux-OS targets (Android included), a
  non-empty `gcc_dir`/`cc_dir` (`scripts/build-zsss.sh`).
- Host CPU detection names newer cores (`apple_m5`); consumed archives use the baseline CPU via
  `-Dtarget`, so pin `-Dcpu` wherever native tuning matters.
- Bundled compiler-rt renamed its f128 routines (`ceilq` → `ceilf128`) and dropped `__memset`;
  the forge's own C ABIs are unchanged, but a consumer resolving those names from an archive is not.
- `std.builtin` and `@import("builtin").cpu/os/abi` are deprecated for 0.18 (warnings only).
- `std.time.Instant` / `std.time.Timer` do not exist; `std/time.zig` is constants. Use
  `std.c.clock_gettime(.MONOTONIC, &ts)` behind an injected `Clock`
  (`zig_ratelimit/src/compat.zig`, `zig_watch/src/watcher.zig`).
- `std.crypto.random.bytes` → `std.c.arc4random_buf` / `getrandom`; `std.time.sleep` → `std.c.nanosleep`.
- `std.c.stat` does not compile on arm64 macOS; route `stat` and `lstat` through `fstatat`.
- `std.testing.tmpDir` roots under `.zig-cache/tmp` inside the tree, and the chronos tick hook
  runs `git add .`, so hostile fixtures get committed. Use `$TMPDIR` and assert the path is outside
  the repo (`zdedupe/src/testing_scratch.zig`).
- Mach-O archive members are 8-byte aligned now; the repack step is gone. Still prove every Apple
  archive with `scripts/check-apple-archive.sh` (ld64 skips a misaligned member with only a warning).
- `@cImport` of `EndpointSecurity/EndpointSecurity.h` never worked on the macOS 27 SDK; it is bound
  by hand and anchored with `zig_endpoint_sec/tools/gen_layout_anchors.py`. `@Type` reification
  and `std.once` are gone.
- On glibc >= 2.44 / binutils >= 2.47 (current Arch), `crt1.o` carries `.sframe` relocations
  (`R_X86_64_PC64`) that Zig's legacy self-hosted ELF linker rejects (0.17's new ELF linker is
  still off by default, ziglang/zig#31272 open), so every **Debug** artifact that links libc —
  including `zig build test` — dies with `fatal linker error: unhandled relocation type`. Release
  modes use LLD and are fine. Keep `.use_llvm = true, .use_lld = true` on
  `addExecutable`/`addTest`/dynamic `addLibrary` (`zdedupe/build.zig`); ad hoc: `-fllvm -flld`.
- Guardian Shield blocks Zig replacing an existing `.zig-cache/o/<hash>` entry, so rebuilding
  byte-identical sources fails with `failed to rename compilation results … PermissionDenied`.
  It is the environment, not your code: pass a fresh `--cache-dir` outside the repo for that run.
- Apple APIs taking `^` blocks (`es_new_client`, libdispatch, XPC) need a real `Block_literal`:
  use `zig_darwin_kit.Block`. A bare `fn` pointer is dereferenced as a block header and
  crashes or misbehaves.

## Gate

Repo-wide `zig-lens --strict programs/` still carries 5 known gating findings in fleet-owned
files (`chronos_engine/chronos-run.zig`, `guardian_shield/guardian-shield-v9/build.zig`,
`zterm_plex` ctl/zterm). Per-program `--strict` must be clean for anything you touch, and
your program must never add a sixth.
