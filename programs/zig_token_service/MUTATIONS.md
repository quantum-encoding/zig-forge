# zig_token_service mutation record

`tools/mutate.py ZIG WORKDIR [JOBS]` makes the changes of `tools/mutations.txt` in copies, one at a
time, and runs `zig build test`. Run on 26 December 2026, Zig 0.17.0-p2, Debug, x86_64 Linux.

**33 of 34 were noticed.** The other changes nothing: without the check that a JSON text begins with
`{`, anything else still ends in an error further on, as only `}` ends the loop.

| File | Mutation | Noticed by |
|---|---|---|
| `lib` | `config.secret.len < 32 or => ` | a secret has 32 bytes at least; TokenService rejects empty secret |
| `lib` | ` or !std.unicode.utf8ValidateSlice(user_id)) { => ) {` | a user has to be UTF-8 |
| `lib` | `try builder.setJwtId(id); => _ = id;` | revoking one session leaves another of the same second |
| `lib` | `.refresh => "\"token_use\":\"refresh\"", => .refresh => "\"token_use\":\"access\"",` | a refresh token is no access token, nor the other way round; only tokens of this service get into the filter, and once |
| `lib` | `return self.verifyUse(token, .refresh); => return self.verifyUse(token, .access);` | a refresh token is no access token, nor the other way round |
| `lib` | `try useOf(self.allocator, claims) != use) => use != use)` | a token has to say who, until when and what for; a refresh token is no access token, nor the other way round |
| `lib` | `claims.exp == null or => ` | a token has to say who, until when and what for |
| `lib` | `claims.sub == null or claims.sub.?.len == 0 or => claims.sub == null or` | a token has to say who, until when and what for |
| `lib` | `verifier.now_fn = self.config.now_fn; => ` | anchor: RFC 7515 A.1 spec token verifies through TokenService; expiry is evaluated against the injected clock, not the host clock; a refresh token is no access token, nor the other way round; revoking one session leaves another of the same second; only tokens of this service get into the filter, and once; memory that runs out |
| `lib` | `try verifier.setIssuer(self.config.issuer); => ` | a token from a DIFFERENT issuer signed with the same secret is rejected |
| `lib` | `error.TokenExpired => error.TokenExpired, => error.TokenExpired => error.InvalidToken,` | anchor: RFC 7515 A.1 token expires against the INJECTED clock; expiry is evaluated against the injected clock, not the host clock |
| `lib` | `if (self.revocation_filter.contains(token)) return; => ` | only tokens of this service get into the filter, and once |
| `lib` | `if (use == .access) self.active_sessions.dec(); => if (use != use) {} else self.active_sessions.dec();` | only tokens of this service get into the filter, and once |
| `lib` | `const use = try useOf(self.allocator, claims) orelse return error.InvalidToken; => const use = (useOf(self.allocator, claims) catch null) orelse .refresh;` | memory that runs out |
| `lib` | `errdefer self.allocator.free(session_b58); => ` | memory that runs out |
| `lib` | `errdefer self.allocator.free(access_token); => ` | memory that runs out |
| `wasm_ffi` | `if (input.len % 4 == 1 or input.len / 4 * 3 + (input.len % 4) * 3 / 4 > output.len) return null; => if (input.len % 4 == 1) return null;` | verify_token: headers; Base64URL decode: no more than there is room for |
| `wasm_ffi` | `if (input.len % 4 == 1 or  => if (` | Base64URL decode: no more than there is room for |
| `wasm_ffi` | `if (buf & (@as(u32, 1) << @intCast(bits)) - 1 != 0) return null; => ` | Base64URL decode: no more than there is room for |
| `wasm_ffi` | `return @as(u32, @bitCast(js_get_timestamp())); => return js_get_timestamp();` | the clock after 2038 |
| `wasm_ffi` | `if (slot.* != null) return null; => ` | verify_token: headers; verify_token: claims count where RFC 7519 has them |
| `wasm_ffi` | `if (try s.next() != .end_of_document) return null; => ` | verify_token: claims count where RFC 7519 has them |
| `wasm_ffi` | `if (try s.next() != .object_begin) return null; => _ = try s.next();` | SURVIVED |
| `wasm_ffi` | `"HS256") or crit != null) => "HS256") or (crit != null and false))` | verify_token: headers |
| `wasm_ffi` | `if (!std.mem.eql(u8, asString(alg) orelse "", "HS256") or => if ((alg == null and false) or` | verify_token: a non-HS256 header alg is refused; verify_token: headers |
| `wasm_ffi` | `if (now >= asTime(t) => if (now > asTime(t)` | verify_token: claims count where RFC 7519 has them |
| `wasm_ffi` | `if (now < asTime(t) => if (now <= asTime(t)` | verify_token: claims count where RFC 7519 has them |
| `wasm_ffi` | `const sub = asString(sub_value) orelse return refuse(ERR_VERIFY_FAILED); => const sub = asString(sub_value) orelse "";` | verify_token: claims count where RFC 7519 has them |
| `wasm_ffi` | ` or !std.unicode.utf8ValidateSlice(user_id_ptr[0..user_id_len])) { => ) {` | sign_token: a subject has to be UTF-8 |
| `wasm_ffi` | `std.crypto.secureZero(u8, &g_input_buf); => ` | init: the secret does not stay in the input buffer |
| `wasm_ffi` | `data_len - leading_zeros; => data_len;` | Base58 encode: leading zero bytes map to leading '1's; Base58 encode: only zeros (Bitcoin Core's vector of ten, and others) |
| `wasm_ffi` | `if (diff != 0) { => if (false) {` | verify_token: tampered signature is rejected; verify_token: wrong secret is rejected |
| `wasm_ffi` | `if (expected_len != provided_sig.len) { => if (false) {` | verify_token: a signature of another length |
| `wasm_ffi` | `fn refuse(code: i32) i32 {\n    g_error_code = code;\n    g_result_len = 0; => fn refuse(code: i32) i32 {\n    g_error_code = code;` | verify_token: claims count where RFC 7519 has them |
| `lib` | `try self.revocation_filter.unionWith(&other); => self.revocation_filter.clear();\n        try self.revocation_filter.unionWith(&other);` | revoked tokens stay so after a restart |
