# Audit of zig_jwt

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with the
forge's patches, x86_64 Linux.

## Read

`src/jwt.zig`, `src/lib.zig`, `src/main.zig` and `build.zig`, asking what somebody can do who writes the
token, with and without a key that signs it.

## Found and mended

- **Claims of another type.** An array of small numbers was taken for a string, in `iss`, `sub`, `aud`, `jti` and in the
  header's `alg`: `{"sub":[97,100,109,105,110]}` was "admin" here and an error elsewhere. A number that
  does not fit 64 bits was a string in `aud`. Times could be strings.
- **`null` counted as absent**, so `"exp":null` was a token without an end.
- **An empty key** signed and verified. It is `error.InvalidKey`.
- `Builder` wrote a claim that was not UTF-8 as an array of numbers. It does not sign it.
- Times with a fraction, which RFC 7519 allows, were refused.
- `verify` gave the base64 decoder's errors, which its callers do not know, and "not valid" for want of memory.
  A lifetime near the largest number overflowed.
- `jwt-demo` ended with status 0 when a token was not valid, took HS256 for an algorithm that it did not know, and
  wrote a token's control characters to the terminal.

`alg:none`, another algorithm than the one asked for, `crit`, claims that are there twice, bits and padding too
many in base64, and headers of 8 MB or of great depth were handled well.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 58 of 58, with Zig 0.16.0 too. Six of the seven new tests fail with the old code; the seventh is of allocations that fail |
| Random and damaged tokens, ReleaseSafe, against PyJWT 2.15.1 and a strict reading of its claims | 32.3 million: none accepted that they refuse, and the same claims. What only this library refuses is below |
| A table of 50 or so claims, headers, keys and spellings of base64 against PyJWT and python-jose 3.5.0 | the faults above; what still differs is below |
| 12 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |
| `zig_token_service` | the same 64 tests pass before and after |

Refused here and not by PyJWT: times that are strings or `null`, an `aud` of another type, a `typ` that is not a string, unpaired surrogates (`"\ud800"`), `NaN` and `Infinity`, a registered claim that is
there twice, times above 2^53 that have a fraction or an exponent, any `crit`. Taken here and not by PyJWT: a `kid` that is not a string, which is
not looked at, and `"b64":false` without `crit`.

## Not looked at

`src/bench.zig`. Timing was read, not measured. A key's length is the caller's matter, but for zero.
