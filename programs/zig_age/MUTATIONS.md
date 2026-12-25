# Mutations

`tools/mutate.py ZIG WORKDIR` breaks the library in one place at a time and runs its tests. Every
check that refuses input is switched off once (shown as `condition -> Error`), and the changes in
`tools/mutations.txt` are made (`old => new`).

25 Dec 2026, x86_64 Linux (e2-standard-4), Zig 0.17.0 with the forge's patch, ReleaseSafe;
`secret` in ReleaseFast. 112 mutations, 110 caught, 2 survived.

The results come from three runs: all of it at 243f5227 (113 mutations), then again what was
changed after that run: `ssh_ed25519` and `secret` at 0128ff9a, and the erasure in `finish` at
558ac557. The command line tools are not covered; `tools/compare_age.py` tests those.

## Survivors

- `armor`, the length of a line: only a line of 65 characters reaches it, and Base64 with padding
  refuses that length anyway. The check stays because a buffer of fixed size comes after it.
- `secret`, `never_inline`: it keeps the frame of the function below the one that erases. With
  this compiler the frames are erased without it too, so no test shows that it is needed.

## What the runs led to

- Tests for: characters over 126 in arguments, text that is no age file at any length, the short
  last line of a stanza, white space on the armor's first line, a write after a failed one,
  SSH keys that are too long, and `finish` by itself.
- The search of the stack for keys did not find what was there, because safety checks overwrite
  `undefined` memory. Repaired, it found copies of the payload key. Keys are on the heap since
  then, and what works with them runs in a frame that is erased.
- Checks that another one made superfluous were removed.

## Results

The test that failed first, and how many more did.

| Place | Change | Caught by |
|---|---|---|
| bech32:53 | `c < 33 or c > 126 -> MalformedBech32` | BIP 173: invalid strings |
| bech32:57 | `lower and upper -> MalformedBech32` | BIP 173: invalid strings |
| bech32:59 | `separator == 0 or text.len - separator - 1 < checksum_length -> MalformedBech32` | BIP 173: invalid strings |
| bech32:63 | `values[c] == 0xff -> MalformedBech32` | BIP 173: invalid strings |
| bech32:66 | `sum.state != 1 -> MalformedBech32` | BIP 173: valid strings (+1) |
| bech32:81 | `n == out.len -> NoSpaceLeft` | BIP 173: conversion between groups of five and eight bits |
| bech32:86 | `bits >= 5 or acc & (@as(u32, 1) << bits) - 1 != 0 -> MalformedBech32` | bits left over must be fewer than five, and zero |
| bech32:66 | `if (sum.state != 1) return error.MalformedBech32; => if (sum.state == 0) return error.MalformedBech32;` | BIP 173: valid strings (+1) |
| bech32:58 | `std.mem.lastIndexOfScalar(u8, text, '1') => std.mem.indexOfScalar(u8, text, '1')` | BIP 173: valid strings (+1) |
| bech32:119 | `const s = sum.state ^ 1; => const s = sum.state ^ 0x2bc830a3;` | BIP 173: conversion between groups of five and eight bits (+4) |
| wrap:30 | `body.len != types.wrapped_length -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+2) |
| wrap:38 | `text.len != std.base64.standard_no_pad.Encoder.calcSize(n) -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should |
| wrap:20 | `pub const zero_nonce: [Aead.nonce_length]u8 = @splat(0); => pub const zero_nonce: [Aead.nonce_length]u8 = @splat(1);` | CCTV: every vector ends as it should and hands out what it should (+5) |
| header:58 | `start == 0 and !std.mem.startsWith(u8, intro, text.items) -> NotAnAgeFile` | errors say what is wrong |
| header:61 | `text.items.len >= limits.bytes -> HeaderTooLarge` | header limits: bytes, stanzas, arguments |
| header:73 | `line.len != mac_line_length or line[3] != ' ' -> MalformedHeader` | CCTV: every vector ends as it should and hands out what it should |
| header:101 | `!std.mem.startsWith(u8, line, "-> ") -> MalformedHeader` | CCTV: every vector ends as it should and hands out what it should (+1) |
| header:102 | `stanzas.items.len == limits.stanzas -> HeaderTooLarge` | header limits: bytes, stanzas, arguments |
| header:106 | `!validArgument(word) -> MalformedHeader` | CCTV: every vector ends as it should and hands out what it should (+2) |
| header:107 | `args.items.len == limits.arguments -> HeaderTooLarge` | header limits: bytes, stanzas, arguments |
| header:112 | `stanzas.items.len == 0 -> MalformedHeader` | errors say what is wrong |
| header:120 | `lines.index == null or line.len > columns -> MalformedHeader` | CCTV: every vector ends as it should and hands out what it should |
| header:90 | `return std.crypto.timing_safe.eql([mac_length]u8, want, h.mac); => return want[0] == want[0];` | CCTV: every vector ends as it should and hands out what it should (+2) |
| header:125 | `if (line.len < columns) return body.items; => if (line.len < columns or line.len == columns) return body.items;` | CCTV: every vector ends as it should and hands out what it should (+2) |
| header:130 | `if (c < 33 or c > 126) return false; => if (c < 33 or c > 127) return false;` | characters of arguments, and what is no text at all |
| header:162 | `if (n < columns / 4 * 3) return; => if (rest.len == 0) return;` | a body ends with a short line, which may be empty |
| header:139 | `wrap.Hkdf.expand(&key, "header", prk); => wrap.Hkdf.expand(&key, "payload", prk);` | CCTV: every vector ends as it should and hands out what it should (+5) |
| header:22 | `stanzas: usize = 1024, => stanzas: usize = 1023,` | header limits: bytes, stanzas, arguments (+1) |
| header:24 | `arguments: usize = 129, => arguments: usize = 128,` | header limits: bytes, stanzas, arguments |
| header:65 | `if (start == 0 and text.items.len >= intro.len) break; => if (start == 1) break;` | characters of arguments, and what is no text at all |
| armor:30 | `!std.mem.eql(u8, try d.textLine(&buf), begin) -> MalformedArmor` | CCTV: every vector ends as it should and hands out what it should (+5) |
| armor:41 | `d.state == .last or text.len == 0 -> MalformedArmor` | CCTV: every vector ends as it should and hands out what it should (+2) |
| armor:81 | `n == buf.len -> MalformedArmor` | CCTV: every vector ends as it should and hands out what it should |
| armor:92 | `!std.ascii.isWhitespace(c) -> MalformedArmor` | CCTV: every vector ends as it should and hands out what it should (+1) |
| armor:44 | `if (n < line_bytes) d.state = .last; => if (n < line_bytes) d.state = .inside;` | CCTV: every vector ends as it should and hands out what it should (+1) |
| armor:11 | `pub const max_whitespace = 1024; => pub const max_whitespace = 1023;` | white space around the armor is allowed up to its limit |
| armor:85 | `if (n > 0 and buf[n - 1] == '\r') n -= 1; => while (n > 0 and buf[n - 1] == '\r') n -= 1;` | CCTV: every vector ends as it should and hands out what it should (+1) |
| armor:86 | `return if (n > columns) error.MalformedArmor else buf[0..n]; => return buf[0..n];` | **survived** |
| armor:37 | `try d.nothingFollows(); => d.nothingFollows() catch {};` | CCTV: every vector ends as it should and hands out what it should (+2) |
| armor:69 | `if (!std.ascii.isWhitespace(c)) return if (line_start) {} else error.MalformedArmor; => if (!std.ascii.isWhitespace(c)) return;` | white space on the armor's own first line is not around it |
| armor:177 | `if (s.len > 0) try s.flushLine(); => try s.flushLine();` | CCTV: encryption writes the vectors, byte for byte |
| x25519:25 | `!std.mem.eql(u8, d.hrp, recipient_hrp) or d.data.len != 32 -> MalformedKey` | keys that are not keys |
| x25519:74 | `!std.mem.eql(u8, d.hrp, identity_hrp) or d.data.len != 32 -> MalformedKey` | CCTV: every vector ends as it should and hands out what it should (+5) |
| x25519:101 | `s.args.len != 1 -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+1) |
| x25519:13 | `const info = "age-encryption.org/v1/X25519"; => const info = "age-encryption.org/v1/x25519";` | CCTV: every vector ends as it should and hands out what it should (+4) |
| x25519:115 | `wrap.Hkdf.extract(&(share.* ++ public.*), shared) => wrap.Hkdf.extract(&(public.* ++ share.*), shared)` | CCTV: every vector ends as it should and hands out what it should (+4) |
| x25519:36 | `.mixing = .classic, => .mixing = .post_quantum,` | recipients that cannot share a file, and none (+1) |
| hybrid:36 | `!std.mem.eql(u8, d.hrp, recipient_hrp) or d.data.len != public_length -> MalformedKey` | keys that are not keys |
| hybrid:37 | `!ml_kem.validateEncapsulationKey768(&.{ .data = r.public[0..kem_public].* }) -> MalformedKey` | keys that are not keys |
| hybrid:107 | `!std.mem.eql(u8, d.hrp, identity_hrp) or d.data.len != 32 -> MalformedKey` | keys that are not keys |
| hybrid:134 | `s.args.len != 1 -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+1) |
| hybrid:19 | `const info = "age-encryption.org/mlkem768x25519"; => const info = "age-encryption.org/v1/mlkem768x25519";` | CCTV: every vector ends as it should and hands out what it should (+4) |
| hybrid:172 | `[_][]const u8{ shared_pq, shared_t, share, public, "\\.//^\\" } => [_][]const u8{ shared_t, shared_pq, share, public, "\\.//^\\" }` | CCTV: every vector ends as it should and hands out what it should (+5) |
| hybrid:172 | `[_][]const u8{ shared_pq, shared_t, share, public, "\\.//^\\" } => [_][]const u8{ shared_pq, shared_t, public, share, "\\.//^\\" }` | CCTV: every vector ends as it should and hands out what it should (+5) |
| hybrid:179 | `const suite = "HPKE\x64\x7a\x00\x01\x00\x03"; => const suite = "HPKE\x64\x7a\x00\x01\x00\x02";` | CCTV: every vector ends as it should and hands out what it should (+5) |
| hybrid:152 | `return combine(&shared_pq, &shared_t, share, id.public[kem_public..]); => return combine(&shared_pq, &shared_pq, share, id.public[kem_public..]);` | CCTV: every vector ends as it should and hands out what it should (+6) |
| hybrid:190 | `.nonce = labeledExpand(12, prk, "base_nonce", context), => .nonce = @splat(0),` | CCTV: every vector ends as it should and hands out what it should (+5) |
| scrypt:31 | `r.passphrase.len == 0 or r.work_factor == 0 or r.work_factor > 30 -> InvalidRecipient` | keys that are not keys |
| scrypt:55 | `stanzas.len != 1 or s.args.len != 2 -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+1) |
| scrypt:59 | `s.body.len != types.wrapped_length -> InvalidStanza` | scrypt: the work limit holds before any work, and a wrong passphrase is no match |
| scrypt:60 | `work_factor > @min(id.max_work_factor, 30) -> WorkFactorTooHigh` | CCTV: every vector ends as it should and hands out what it should (+2) |
| scrypt:71 | `text.len == 0 or text[0] == '0' -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+1) |
| scrypt:72 | `!std.ascii.isDigit(c) -> InvalidStanza` | CCTV: every vector ends as it should and hands out what it should (+2) |
| scrypt:11 | `const label = "age-encryption.org/v1/scrypt"; => const label = "age-encryption.org/v1/Scrypt";` | CCTV: every vector ends as it should and hands out what it should (+4) |
| scrypt:79 | `label ++ salt, .{ => salt ++ label, .{` | CCTV: every vector ends as it should and hands out what it should (+4) |
| scrypt:26 | `.mixing = .alone, => .mixing = .classic,` | recipients that cannot share a file, and none |
| scrypt:72 | `for (text) \|c\| if (!std.ascii.isDigit(c)) return error.InvalidStanza; => for (text) \|c\| if (c == 0) return error.InvalidStanza;` | CCTV: every vector ends as it should and hands out what it should (+2) |
| scrypt:60 | `if (work_factor > @min(id.max_work_factor, 30)) => if (work_factor > id.max_work_factor)` | scrypt: the work limit holds before any work, and a wrong passphrase is no match |
| ssh_ed25519:38 | `!std.mem.eql(u8, words.next() orelse "", stanza_type) -> MalformedKey` | ssh-ed25519: public keys, from both files (+1) |
| ssh_ed25519:41 | `(base64.Decoder.calcSizeForSlice(encoded) catch 0) != blob_length -> MalformedKey` | ssh-ed25519: public keys that are not |
| ssh_ed25519:43 | `!std.mem.startsWith(u8, &bytes, blob_head) -> MalformedKey` | ssh-ed25519: public keys that are not |
| ssh_ed25519:77 | `s.args.len != 2 -> InvalidStanza` | ssh-ed25519: stanzas that are wrong, and those that are another's |
| ssh_ed25519:102 | `wrap.Hkdf.extract(&r.blob(), "") => wrap.Hkdf.extract("", &r.blob())` | ssh-ed25519: files of age 1.4.0 |
| ssh_ed25519:105 | `wrap.Hkdf.extract(&(ephemeral_share.* ++ r.montgomery), &shared) => wrap.Hkdf.extract(&(r.montgomery ++ ephemeral_share.*), &shared)` | ssh-ed25519: files of age 1.4.0 |
| ssh_ed25519:17 | `const info = "age-encryption.org/v1/ssh-ed25519"; => const info = "age-encryption.org/v1/X25519";` | ssh-ed25519: files of age 1.4.0 |
| ssh_ed25519:62 | `hash[0..4]) => hash[4..8])` | ssh-ed25519: files of age 1.4.0 |
| ssh_ed25519:83 | `.mixing = .classic, => .mixing = .post_quantum,` | ssh-ed25519: encryption, also beside others |
| ssh_ed25519:79 | `if (std.mem.eql(u8, s.args[0], &r.fingerprint())) bytes else null; => if (std.mem.eql(u8, s.args[0], &r.fingerprint()) or true) bytes else null;` | ssh-ed25519: stanzas that are wrong, and those that are another's |
| ssh_ed25519:172 | `wrap.open(out, s.body, &key, wrap.zero_nonce) catch false => try wrap.open(out, s.body, &key, wrap.zero_nonce)` | ssh-ed25519: stanzas that are wrong, and those that are another's |
| ssh_ed25519:127 | `.scalar = hash[0..32].*, => .scalar = hash[32..64].*,` | ssh-ed25519: files of age 1.4.0 (+2) |
| file:67 | `recipients.len == 0 -> NoRecipients` | recipients that cannot share a file, and none |
| file:68 | `recipients.len > (header.Limits{}).stanzas -> TooManyRecipients` | as many recipients as readers take, and no more |
| file:70 | `r.mixing != recipients[0].mixing or (r.mixing == .alone and recipients.len > 1) -> IncompatibleRecipients` | recipients that cannot share a file, and none (+1) |
| file:88 | `text.written().len > limits.bytes -> TooManyRecipients` | as many recipients as readers take, and no more |
| file:109 | `e.closed -> WriteFailed` | after a failed write nothing follows, even if the writer works again (+1) |
| file:131 | `e.closed -> WriteFailed` | after a failed write nothing follows, even if the writer works again (+1) |
| file:183 | `h.stanzas.len > 1 and std.mem.eql(u8, s.type, scrypt.stanza_type) -> InvalidStanza` | a scrypt stanza beside others is refused whoever decrypts |
| file:191 | `!h.authentic(&file_key) -> HeaderNotAuthentic` | CCTV: every vector ends as it should and hands out what it should (+2) |
| file:194 | `try source.read(&nonce) != nonce.len -> TruncatedHeader` | CCTV: every vector ends as it should and hands out what it should (+13) |
| file:225 | `n < Aead.tag_length -> TruncatedPayload` | CCTV: every vector ends as it should and hands out what it should |
| file:226 | `n == Aead.tag_length and d.position.chunk > 0 -> EmptyLastChunk` | CCTV: every vector ends as it should and hands out what it should (+1) |
| file:230 | `!d.openAs(sealed, true) -> PayloadNotAuthentic` | CCTV: every vector ends as it should and hands out what it should (+11) |
| file:25 | `n[11] = @intFromBool(last); => n[11] = @intFromBool(last) & 0;` | CCTV: every vector ends as it should and hands out what it should (+5) |
| file:24 | `std.mem.writeInt(u88, n[0..11], p.chunk, .big); => std.mem.writeInt(u88, n[0..11], p.chunk, .little);` | CCTV: every vector ends as it should and hands out what it should (+3) |
| file:113 | `if (e.len == chunk_length) try e.seal(false); => if (e.len == chunk_length) try e.seal(true);` | CCTV: encryption writes the vectors, byte for byte (+2) |
| file:135 | `e.position.chunk += 1; => e.position.chunk += 2;` | CCTV: encryption writes the vectors, byte for byte (+1) |
| file:233 | `d.position.chunk += 1; => d.position.chunk += 0;` | CCTV: every vector ends as it should and hands out what it should (+4) |
| file:229 | `if (n < sealed_length or !d.openAs(sealed, false)) { => if (!d.openAs(sealed, false)) {` | CCTV: every vector ends as it should and hands out what it should (+1) |
| file:231 | `d.state = .last; => d.state = .reading;` | CCTV: every vector ends as it should and hands out what it should (+11) |
| file:215 | `.last => return d.end(), => .last => return null,` | CCTV: every vector ends as it should and hands out what it should (+3) |
| file:217 | `.failed => \|e\| return e, => .failed => return null,` | damage in a later chunk hands out the chunks before it, and then the same error for good |
| file:191 | `if (!h.authentic(&file_key)) return error.HeaderNotAuthentic; => _ = h.authentic(&file_key);` | CCTV: every vector ends as it should and hands out what it should (+2) |
| file:132 | `errdefer e.closed = true; => errdefer e.closed = false;` | after a failed write nothing follows, even if the writer works again |
| file:125 | `e.closed = true; secret.wipe => secret.wipe` | nothing can be written after the end |
| file:183 | `if (h.stanzas.len > 1 and std.mem.eql(u8, s.type, scrypt.stanza_type)) => if (h.stanzas.len > 99 and std.mem.eql(u8, s.type, scrypt.stanza_type))` | a scrypt stanza beside others is refused whoever decrypts |
| file:33 | `wrap.Hkdf.expand(out, "payload", prk); => wrap.Hkdf.expand(out, "Payload", prk);` | CCTV: every vector ends as it should and hands out what it should (+5) |
| file:102 | `e.gpa.destroy(e.secrets); // Of writes that 'finish' did not follow. secret.burnStack(); => e.gpa.destroy(e.secrets);` | keys are gone from the stack after encryption |
| file:124 | `try secret.burning(seal, .{ e, true }); => try e.seal(true);` | keys are gone from the stack after finish, also when it fails |
| secret:17 | `std.crypto.secureZero(u8, &frame); => frame[0] = 0; std.mem.doNotOptimizeAway(&frame);` | burnStack erases what a function left (+1) |
| secret:7 | `std.crypto.secureZero(u8, std.mem.asBytes(ptr)); => std.mem.doNotOptimizeAway(ptr);` | keys are gone from the stack when decryption begins and from memory when it ends |
| secret:23 | `defer burnStack(); return => return` | keys are gone from the stack when decryption begins and from memory when it ends |
| secret:24 | `@call(.never_inline, function => @call(.always_inline, function` | **survived** |
