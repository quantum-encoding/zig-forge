# How zig_mail is tested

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
- The conversation of RFC 5321 appendix D.1 from both sides, RFC 4954 section 4.1, RFC 7677
  section 3, RFC 8461 section 3.2, and the answers of RFC 9051 sections 7.5.2 and 8 and RFC 3501
  section 5.1.3.
- `tools/compare_smtp.py`: 381 random messages handed to Postfix 3.7 (no login, SCRAM-SHA-256,
  PLAIN and LOGIN against Dovecot 2.3's passwords, with and without TLS). What Postfix delivered is what was sent.
- `tools/compare_smtpd.py`, seeds 1 to 3: 900 messages from Python's smtplib, half of them over TLS, and
  900 written by hand with odd line ends. The 646 with a bare CR or LF are refused, all others arrive as
  Python's reading of RFC 5321 has them.
- `tools/compare_imap.py`: random messages and mailbox names put into and read from Dovecot 2.3.19,
  Dovecot 2.4.1 (also with SCRAM-SHA-256-PLUS) and Stalwart 0.11.8 (IMAP4rev2) by zig_mail and by
  Python's imaplib and email: messages, parts, sections, flags, copies and moves are the same. Stalwart's
  COPYUID can pair the wrong messages, for imaplib too; the tool says when it does. Dovecot
  2.4 refuses the login when its offer of SCRAM-SHA-256-PLUS is hidden from the client, as it should.
- `src/net_fuzz_test.zig`: 60,000 damaged conversations in pieces of all sizes, 60,000 damaged
  structures, policies and challenges before an unreadable page; and every allocation failing once.
- `tools/corpus.py`: the messages CPython keeps for its own tests, read by CPython 3.13 too, and mixtures
  of them.
- `zig build attack -Doptimize=ReleaseSafe`, `zig-out/bin/mail-attack`: expensive messages; signed messages
  changed and canonical forms made a second way; SMTP conversations against a reading of all their
  bytes at once; messages composed from hostile strings.
- [AUDIT.md](../AUDIT.md): what somebody else attacked, found and left.
- [MUTATIONS.md](../MUTATIONS.md): what the tests notice when the code is broken.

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
| https://www.rfc-editor.org/rfc/rfc5321.txt | `7d560eddff1b213c17d4e1e5f95005728b2f05bc2b3947f0fcc91717c6707634` |
| https://www.rfc-editor.org/rfc/rfc4954.txt | `6bf118f556749d08d1bfae92cefbdebf6084324ceba262a87af1efbe0e16d50a` |
| https://www.rfc-editor.org/rfc/rfc7677.txt | `81490224a838bf5da7bfcce53e4ec1b1d2f69717c43c600111dec6652a386c71` |
| https://www.rfc-editor.org/rfc/rfc8461.txt | `31296488efa6ce89fb3a8a26a17ffe3b75f9379acc709aa5f82af6c9ae71283e` |
| https://www.rfc-editor.org/rfc/rfc9051.txt | `acf52a50eb748ea21b5ffdcb31c761d3fbba6242d53d4f53c2555de039c5c3cf` |
| https://www.rfc-editor.org/rfc/rfc3501.txt | `4437974dde85859f2391f32215295e7b20ce157c3bd2adbe7e5b443e990f15cf` |

The suites are fetched, not kept here:

| Suite | SHA-256 |
|---|---|
| https://raw.githubusercontent.com/sdgathman/pyspf/master/test/rfc7208-tests.yml | `901f561a6e2b1c1590a40a61b1ac7601226fd7045a7aae591a4d25421358d6f9` |
| https://raw.githubusercontent.com/ValiMail/arc_test_suite/master/tests/arc-draft-validation-tests.yml | `629d8a36f685602d2cee08126fae9f00d357141f79c95ecb9d1a61bc5b0c40e4` |
| https://raw.githubusercontent.com/C2SP/wycheproof/main/testvectors_v1/rsa_signature_2048_sha256_test.json | `94a917b01ff50fb874cfc05bf29b4af44868d944a6558201cf18380da93fb393` |
| the same for 3072 bits | `0f5f18cabfaad3e2792e82f7e9882f8999049b456714de924b8a5e202f61ca43` |
| the same for 4096 bits | `957aca128e30bd02c8982f8ca482d6521d16683f4bbc3f193cdfd4c8f04bc667` |
