# zig_token_service

Issues, verifies and revokes HS256 JWTs for users, in one process, as a Zig library; a module for
browsers signs and verifies such tokens on its own. It puts `zig_jwt`, `zig_uuid`, `zig_ratelimit`,
`zig_bloom`, `zig_metrics` and `zig_base58` together. There is no server in it.

```zig
var service = try TokenService.init(allocator, .{ .secret = secret, .issuer = "my-app" });
defer service.deinit();
const t = try service.issueToken("alice"); // access_token, refresh_token, session_id
defer t.deinit(allocator);
const who = try service.verifyToken(t.access_token); // user_id, expires_at, issued_at
defer who.deinit(allocator);
try service.revokeToken(t.access_token);
try service.revokeToken(t.refresh_token);
```

- The secret has 32 bytes at least and is not copied.
- A token needs `iss`, `sub`, `exp`, and `token_use`: `verifyToken` takes `access` and
  `verifyRefreshToken` takes `refresh`. Both tokens of a session have its id as `jti`.
- `revokeToken` takes only tokens that are valid. Each of the two has to be revoked.

## What to know before using it

- **Revoked tokens are kept in a Bloom filter in memory.** Without `saveRevocations` and
  `loadRevocations` they are valid again after a restart, and other processes do not know them. What
  was revoked since the last save is lost with the process. A valid token is refused by mistake with a probability of
  `false_positive_rate` once `expected_revocations` tokens were revoked, and more often after that;
  nothing is ever taken out.
- **One rate limit holds for everybody**, for issuing and verifying together: 10 a second without
  `rate_limit`. Who sends many wrong tokens keeps others out. Limit by address in front of it.
- Not for several threads at the same time.
- `issueToken` believes its caller: checking passwords comes before it.
- A new refresh token for an old one is not made: that takes `verifyRefreshToken`, `issueToken`
  and `revokeToken`.

## In the browser

`zig build wasm` makes `zig-out/wasm/token_service.wasm`; `web/token-service.js` is its interface and
`web/demo.html` an example. **It is no security boundary**: whoever has the page has the secret, and
the clock is theirs. Tokens for a server have to be made and verified by the server. Its tokens have
no `iss` or `token_use`, so `TokenService` does not take them.

## Checked

`zig build test`; `zig build tokens` and `tokens SEED COUNT | tools/referee.py` compare both with rules
written in Python; `tools/mutate.py` breaks the code and says which tests notice. See
[AUDIT.md](AUDIT.md).
