# zig_mail

zig_mail reads and writes Internet mail messages (headers, addresses, dates, MIME parts), signs
them with DKIM, seals them with ARC, and checks DKIM, SPF, DMARC and ARC. It is a Zig library for
Zigix, Linux and macOS, with the command line tool `zmail`. It does not send or receive mail.

The library is pure Zig on `std`, without libc and without I/O. The caller gives the allocator,
the date, the randomness and the answers of the DNS. `zig build test` also compiles it for freestanding x86_64 and
aarch64.

## Use

```zig
const mail = @import("zig_mail");

// Use an arena for everything that is read.
const m = try mail.Message.parse(arena, bytes, .{});
const subject: ?[]const u8 = try m.root().textOf(arena, "Subject");

// Writing: `w` is a std.Io.Writer.
try mail.compose.write(w, &.{
    .from = &.{.{ .name = "Ann", .local = "ann", .domain = "a.example" }},
    .to = &.{.{ .local = "bob", .domain = "b.example" }},
    .subject = "Grüße",
    .date = date, // mail.Date
    .body = .{ .text = .{ .text = "Hello\n" } },
}, .{ .entropy = entropy }); // mail.Entropy, a random generator
```

Checking a message that came in. `resolver` is a `mail.dns.Resolver`, which asks your DNS; use
an arena here too:

```zig
const query: mail.spf.Query = .{ .ip = try .parse("192.0.2.7"), .helo = "mx.a.example", .mail_from = "ann@a.example", .now = now };
const spf = try mail.spf.check(arena, resolver, query);
const signatures = try mail.dkim.verify(arena, bytes, resolver, .{ .now = now });
const chain = try mail.arc.verify(arena, bytes, resolver);

var signers: std.ArrayList([]const u8) = .empty;
for (signatures) |s| if (s.status == .pass and !s.testing) try signers.append(arena, s.domain);
const author = try mail.dmarc.authorDomain(arena, m.root()); // fails unless there is exactly one
const dmarc = try mail.dmarc.check(arena, resolver, .{
    .author = author,
    .spf = if (spf.status == .pass) spf.domain else null,
    .dkim = signers.items,
});
const items = try mail.authres.items(arena, .{
    .spf = .{ .result = spf, .query = query },
    .dkim = signatures,
    .dmarc = .{ .result = dmarc, .author = author },
    .arc = chain,
});
const results = try mail.authres.write(arena, "mx.b.example", items); // Authentication-Results
```

Signing one that goes out, as it goes over the wire (CRLF line ends):

```zig
var key = try mail.dkim.PrivateKey.fromPem(pem);
defer key.wipe();
const field = try mail.dkim.sign(arena, bytes, .{ .domain = "a.example", .selector = "s1", .key = &key, .now = now });
// Send `field`, then `bytes`.
```

The tool:

    zmail show message.eml
    zmail text message.eml
    zmail extract message.eml directory
    zmail write --from ann@a.example --to bob@b.example --subject Hi --attach f.pdf < text
    zmail sign --domain a.example --selector s1 --key key.pem message.eml
    zmail auth --id mx.b.example --zone records.txt --ip 192.0.2.7 --mail-from ann@a.example message.eml

`extract` never writes outside the directory and never replaces a file. `auth` asks no name
server: it takes the DNS records from a file.

## What is covered

| | |
|---|---|
| RFC 5322 | fields and folding, address lists with groups and the obsolete forms, dates, message identifiers |
| RFC 2045, 2046 | media types, base64, quoted-printable, multiparts, `message/rfc822` |
| RFC 2047 | encoded words, read and written |
| RFC 2231, 2183 | parameters in pieces and with a charset, Content-Disposition |
| RFC 6532 | UTF-8 in headers; written only when asked for |
| Charsets | UTF-8, US-ASCII, ISO 8859, Windows and KOI8 single-byte sets, converted to UTF-8 |
| RFC 6376, 8463 | DKIM: `rsa-sha256` and `ed25519-sha256`, signed and checked |
| RFC 7208 | SPF, with macros and explanations |
| RFC 9989 | DMARC, the version that replaces RFC 7489: the policy domain is found in the DNS, without a list of public suffixes |
| RFC 8617 | ARC: chains checked and extended |
| RFC 8601 | Authentication-Results, written; fields that claim to be from this host, recognized |

**Writing.** No text, address or parameter can start a new header field: what a field cannot
hold is encoded, or the message is refused. Boundaries come from the caller's randomness, so
that whoever writes a part cannot guess them.

**Reading.** A message with mistakes is read as far as it goes, and `Part.defects` says what was
wrong. Lines end with LF or CRLF. A line that is no field ends the header. An address list that
is not in the grammar is `error.BadAddress`, never a guess. If `From` comes twice, the first is
returned; before a decision about the author, check `Part.count("From") == 1` and
`defects.bare_cr`.

**Authentication.** A signature is only `pass` if it covers `From` and the whole body (unless
`allow_partial_body` is set) and an RSA key has at least 1024 bits. The first eight signatures are
looked at. `dkim.sign` signs `From`, `Subject` and their like one time more than they occur, so that
none can be added. Every RSA signature is checked before it is handed out. SPF keeps to RFC 7208's
limits: 10 terms with lookups, 2 without an answer, 10 hosts for each `mx` or `ptr`. DMARC asks at
most eight questions for a domain. A DNS that fails is `temperror`, never `pass` or `fail`; in an
ARC chain it is `fail`. Remove fields for which `authres.claims` is true before you add your own.

**Limits** (`mail.Limits`): 1 MiB and 2,000 fields a header, 2,000 parts, 32 levels. The time
to read a message grows with its length.

## Not supported

- East Asian charsets (ISO-2022-JP, Shift_JIS, GB18030, Big5, EUC) and UTF-7. The bytes are
  there; the conversion is not.
- Converting domain names between Unicode and punycode.
- `rsa-sha1` signatures (RFC 8301 forbids them) and RSA keys of more than 4096 bits.
- DMARC reports, and `Authentication-Results` read into its parts.
- A DNS client: give one as `dns.Resolver`. DNSSEC is its business.
- S/MIME, OpenPGP, TNEF, uuencode, mbox files, `message/partial`, `message/external-body`.
- Reading a message as a stream: it has to be in memory.
- Cleaning HTML. A part with `text/html` is returned as it came.

## Evidence

Run on 25 December 2026 with the forge's Zig 0.17.0-p2 on Linux x86_64.

- The examples of RFC 5322 appendix A and RFC 2049 appendix A, taken out of the RFC texts by
  `tools/extract_messages.py`, and the examples inside RFC 2045, 2047 and 2231. The dates were
  checked with GNU date 9.1.
- `tools/compare.py` reads random messages with zig_mail, CPython 3.11, GMime 3.2 and Go 1.19:
  20,000 messages (seeds 2 to 5). On the well-formed half all four agree. On the other half, with
  one to four oddities a message, there is none where zig_mail accepts a `From` in which another
  one sees another address, apart from three known habits of GMime that the tool lists.
- `src/fuzz_test.zig`: 60,000 damaged RFC messages and 150,000 random texts, each placed right
  before an unreadable page; and every allocation failing once.
- The signed message of RFC 8463 appendix A with both its keys (cut out by
  `tools/extract_auth.py`), as it is and changed in many places; the canonical forms of RFC 6376 section
  3.4.5; the macros of RFC 7208 section 7.4; the cases of RFC 9989 appendix B.4 and section 4.10.2.
- `tools/suites.py` and `zig-mail-suite` run the openspf suite for RFC 7208 (203 cases), the
  validation half of the ARC suite (171) and Wycheproof's RSA signatures with SHA-256 for 2048,
  3072 and 4096 bits (776): 1,150 cases, none wrong. The ARC suite is older than RFC 8617; for
  four of its cases the tool wants what the RFC says, and it names them.
- `tools/compare_auth.py`, seeds 1 to 4 with 150 messages, 25 chains and 2,500 policies each.
  Signatures made here are checked by dkimpy 1.1.4 and dkimpy's here, then again
  with one place of the message changed; OpenDKIM 2.11.0 also judges those that are RSA with a
  relaxed header; ARC chains are built by zig_mail and dkimpy in
  turns; random SPF policies are also put to pyspf 2.0.14. Every verdict on a signature or chain
  is the same. The SPF verdicts differ in two ways, which the tool counts: pyspf counts empty
  lookups inside `mx` and `ptr` as well, and refuses a record that includes itself before it
  looks at the terms in front.
- `src/auth_fuzz_test.zig`: 5,000 damaged messages, keys and records before unreadable pages, with
  bounds on the number of DNS questions; and every allocation failing once.
- [MUTATIONS.md](MUTATIONS.md): what the tests notice when the code is broken.

| Text | SHA-256 |
|---|---|
| https://www.rfc-editor.org/rfc/rfc5322.txt | `cb459acca15a2aa895863eaeff6f1d5b9c4ca15578ae3e3706f757787a385969` |
| https://www.rfc-editor.org/rfc/rfc2045.txt | `9bb251635dd37fda97dcce6c08dea019432117a0f1e389051d2ecbf7b76350b0` |
| https://www.rfc-editor.org/rfc/rfc2047.txt | `f3b1356151ae24d616076880115c5ac0c313a88bcbe76d32d0cacf4b5f24f01d` |
| https://www.rfc-editor.org/rfc/rfc2049.txt | `7b3f6345f7c9cfc8f46ec68ef5a651932803b83b475ba6b181d2e9993eab4600` |
| https://www.rfc-editor.org/rfc/rfc2231.txt | `e69cbc8c05097736c5296575e7a2e0cb2a2a09c522640eb40ecc4a9dca56076d` |
| https://www.rfc-editor.org/rfc/rfc6376.txt | `00ae1e26aa19e0b8a6087435a524d23e824e2c31ebd62544dd714923bf8553f0` |
| https://www.rfc-editor.org/rfc/rfc8463.txt | `0075de8a5f839be6df2db4588922ca3781ad2c43b1d5a9d9eca2f0443981c36b` |
| https://www.rfc-editor.org/rfc/rfc7208.txt | `3cca3f2551f50d24a7b6423a7451d285df077863dab4bb261080ee87844f2d5b` |
| https://www.rfc-editor.org/rfc/rfc8617.txt | `8eca988e695d12350ce1f5bf79c6ebf62037a26832a9c95c39d89b8779e43304` |
| https://www.rfc-editor.org/rfc/rfc8601.txt | `5b4508b7c948c1a296ef2e010a2d65f55635adb8a667f70420c4f479265586fb` |
| https://www.rfc-editor.org/rfc/rfc9989.txt | `cdd78e2918a210ca0f1bcd167dfd9e5555a9331506bcea988432793b71fd0c1e` |

The suites are fetched, not kept here:

| Suite | SHA-256 |
|---|---|
| https://raw.githubusercontent.com/sdgathman/pyspf/master/test/rfc7208-tests.yml | `901f561a6e2b1c1590a40a61b1ac7601226fd7045a7aae591a4d25421358d6f9` |
| https://raw.githubusercontent.com/ValiMail/arc_test_suite/master/tests/arc-draft-validation-tests.yml | `629d8a36f685602d2cee08126fae9f00d357141f79c95ecb9d1a61bc5b0c40e4` |
| https://raw.githubusercontent.com/C2SP/wycheproof/main/testvectors_v1/rsa_signature_2048_sha256_test.json | `94a917b01ff50fb874cfc05bf29b4af44868d944a6558201cf18380da93fb393` |
| the same for 3072 bits | `0f5f18cabfaad3e2792e82f7e9882f8999049b456714de924b8a5e202f61ca43` |
| the same for 4096 bits | `957aca128e30bd02c8982f8ca482d6521d16683f4bbc3f193cdfd4c8f04bc667` |

## Build

    zig build test            # tests, and the freestanding builds
    zig build                 # zig-out/bin/zmail
