# Audit of zig_mail

26 December 2026, of commit 31c1cfaf, by someone who did not write it. The fixes named here are in
the commits before the one that adds this file. Zig 0.17.0 with the forge's patch, Linux x86_64.

**Verdict: promote, for exactly this:** reading and writing messages; DKIM, ARC, SPF and DMARC with the
caller's DNS; the SMTP client; the SMTP receiver as one conversation over the caller's connection,
with a timeout on it; the IMAP client. `zmail` is a tool for trying these.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and the claims about hostile input against the source |
| Source | all of `src/` and `tools/zmail.zig` read, asking what the writer of a message, a DNS record, a client or a server can do |
| Expensive messages | `mail-attack cost`: 27 messages of 1 and 24 MiB: at most 0.4 s and 123 MiB each |
| Signatures | `mail-attack signed`: 1,962,481 signed messages; both canonical forms against a second way of making them, and after a change `pass` if, and only if, what is covered has the same form |
| SMTP receiver | `mail-attack received`: 59,453,599 conversations against a reading of all their bytes at once: the same messages, senders and ends |
| Writing | `mail-attack written`: 62,827,706 messages from hostile strings: refused, or read back with those fields, addresses, parts and names and no others |
| Real messages | `tools/corpus.py`: of the 48 CPython 3.13 keeps, 41 are read alike. The other seven have status reports, which CPython divides further, one boundary on two levels, or empty parts. In 24,966 mixtures both see the same sender |
| The author's partners, new seeds | `tools/compare.py` with CPython 3.13, GMime and Go, 60,000 messages; `tools/compare_auth.py` with dkimpy, OpenDKIM and pyspf: no difference that counts. `tools/suites.py`: the openspf, ARC and Wycheproof suites, 1,150 cases, none wrong. `tools/compare_smtpd.py`: 600 messages from Python, none different |
| Mutations | the author's 265 and 9 new ones: 274 of 274 red ([MUTATIONS.md](MUTATIONS.md)) |

The attacks ran in ReleaseSafe with 6 GB of memory at most.

## What was fixed

Each has a test that failed before.

- DKIM and ARC had no limit on the size of a header, and copied it for every signature: a message of 24 MiB
  took 523 MiB for eight signatures, and an ARC chain can have fifty. The header is now limited to
  1 MiB, as when reading, and hashed in place.
- SMTP receiver: refused messages did not count as mistakes, so that a client could go on with them for ever.
- An address could hold bytes that are not UTF-8, or control characters from U+0080 to U+009F, which
  drive some terminals. Neither is read or written any more.
- `safeFileName` let characters through that turn the direction of text, so that `exe.gpj` can look like
  `jpg.exe`, and some without a width.

## What stays

- Time is the caller's: neither SMTP nor IMAP ends a conversation that is only slow. `zmail` ends one
  that brings less than 1 KiB a second, after five minutes.
- An IMAP server can cost 1.5 GiB with the default `Limits`, as `docs/COVERAGE.md` says.
- PLAIN is used over TLS when the server does not offer SCRAM. A server can ask for up to 2,000,000 rounds
  of PBKDF2.
- Names of mailboxes, flags and attributes come from the IMAP server as they are: do not print them raw.
- `Part.fileName` decodes encoded words also where RFC 2047 has none.
- A subject or name can hold characters that turn the direction of text.

## What was not checked

- `tools/compare_smtp.py` against Postfix and `tools/compare_imap.py` against Dovecot and Stalwart were not
  run again.
- `../zig_tls` under `zig_mail_tls`.
- Side channels of `rsa.zig` when signing.
- Platforms other than Linux x86_64; the freestanding build was only compiled.
