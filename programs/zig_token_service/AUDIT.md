# Audit of zig_token_service

26 December 2026, by a session that did not write the code, from commit `ebdfa872`. Zig 0.17.0 with
the forge's patches, x86_64 Linux; the module in Node 18.

## Read

All of `src/` and `web/`, what they use of `zig_jwt` and `zig_bloom`, and the token bucket of
`zig_ratelimit`, asking what somebody can do who sends tokens, names, and tokens to revoke.

## Found and mended

The service:

- A refresh token passed for an access token, for seven days. Tokens have `token_use` now.
- `revokeToken` put anything into the filter, so whoever could call it could fill it until every token was
  refused. It takes only valid tokens, each once.
- Two sessions of one user that began in the same second had the same tokens, and revoking one revoked the
  other. They have a `jti`.
- Tokens without `sub` or `exp` were valid, for a user without a name or for ever. Only a holder of the
  secret can make them.
- Secrets shorter than the 32 bytes of RFC 7518 were taken, and names that are not UTF-8.

The browser's module:

- `verify_token` decoded a header of any length into 256 bytes, before the signature was looked at.
  In the module as it was built, up to 2,744 bytes behind them were overwritten, all in the function's own
  frame; no effect on a result was found. It is an error now.
- `exp` and `sub` were searched for in the text. A token with a space before the colon of `"exp"` never
  expired, and members of an inner object counted for the outer one. std.json's scanner reads them.
- `nbf` and `crit` were ignored, and `exp` was valid for one second too long.
- From 2038 on, expired tokens would have been valid.
- `base58_encode` gave one `1` too many for input of zeros only.
- The secret stayed in the input buffer. A name that begins with a BOM came back without it from
  `token-service.js`. `demo.html` put names from tokens into the page as HTML.

All but those of `web/` have tests in `zig build test` that fail without the change. The one for the BOM was shown
in Node; `demo.html` was read, and not opened in a browser.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Zig 0.17.0-p2 and 0.16.0 | 64 of 64 |
| `tools/tokens.zig`, ReleaseSafe, eight seeds, and `tools/referee.py` in CPython 3.11 | 16,000,000 tokens, no panic, all as the referee says; the service took 822,666 and the module 1,919,278 |
| The same with eight other seeds, after `zig_jwt` refused `crit` and tokens at `exp` itself | 16,000,000 tokens, all as the referee says; 645,594 and 1,917,202 |
| `tools/mutate.py` | 33 of 34 noticed; [MUTATIONS.md](MUTATIONS.md) |
| `zig-lens --strict` | clean |

The referee has two rules that are zig_jwt's own and not the RFC's: an array of small numbers counts as a
string, and so does a number that is too large, for `aud`. Both need the secret.

## Known, and left

What the README names under "What to know before using it": revoked tokens are forgotten at a restart unless
the caller saves and loads them (since 31 December 2026), and may hit others, and there is one rate limit for everybody.

## Not looked at

Several threads, other browsers' engines, times in the service's crypto beyond reading that the comparison
is `timing_safe`, and the parts of the packages that are not used here.
