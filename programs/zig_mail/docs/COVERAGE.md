# What zig_mail covers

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
| RFC 5321 | SMTP, client and receiver |
| RFC 3207, 1870, 2034, 2920, 6152, 6531 | STARTTLS, SIZE, enhanced status codes, PIPELINING, 8BITMIME, SMTPUTF8, on both sides |
| RFC 4954, 4422 | AUTH, the client's side |
| RFC 5802, 7677, 9266 | SCRAM-SHA-256 and SCRAM-SHA-256-PLUS with `tls-exporter` |
| RFC 4616, 7628 | PLAIN and OAUTHBEARER; also LOGIN and XOAUTH2 |
| RFC 8461 | MTA-STS: the record and the policy read, and MX names matched |
| RFC 9051, 3501 | IMAP4rev2 and IMAP4rev1, the client's side: list, select, status, fetch, search, store, copy, move, expunge, append, idle, and mailboxes made, renamed and removed |

**Writing.** No text, address or parameter can start a new header field: what a field cannot
hold is encoded, or the message is refused. Boundaries come from the caller's randomness, so
that whoever writes a part cannot guess them.

**Reading.** A message with mistakes is read as far as it goes, and `Part.defects` says what was
wrong. Lines end with LF or CRLF. A line that is no field ends the header. An address list that
is not in the grammar is `error.BadAddress`, never a guess; so is one that is not UTF-8 or has control
characters. If `From` comes twice, the first is
returned; before a decision about the author, check `Part.count("From") == 1` and
`defects.bare_cr`.

**Authentication.** A signature is only `pass` if it covers `From` and the whole body (unless
`allow_partial_body` is set) and an RSA key has at least 1024 bits. The first eight signatures are
looked at. `dkim.sign` signs `From`, `Subject` and their like one time more than they occur, so that
none can be added. Every RSA signature is checked before it is handed out. SPF keeps to RFC 7208's
limits: 10 terms with lookups, 2 without an answer, 10 hosts for each `mx` or `ptr`. DMARC asks at
most eight questions for a domain. A DNS that fails is `temperror`, never `pass` or `fail`; in an
ARC chain it is `fail`. Remove fields for which `authres.claims` is true before you add your own.

**SMTP, sending.** A login is only sent over TLS, and with SCRAM the server has to prove that it
knows the password too. What a server sends before it is asked ends the conversation, before
STARTTLS and after. Line ends go out as CRLF and dots are doubled. `error.MaybeSent` means that the connection
broke before the answer to a whole message: it may have been delivered.

**SMTP, receiving.** Only CRLF ends a line, and only CRLF "." CRLF ends a message. A message with
a CR or LF by itself is read to its end and refused, so that no program behind this one sees a second
message in it. A client that speaks out of turn is cut off. Commands, recipients, message size and
mistakes, refused messages among them, are bounded by `smtp_server.Config`; time is not: put a timeout on
the transport.

**IMAP.** Messages are named by unique identifiers only. An answer that makes no sense costs one call
(`error.BadResponse`), a line or literal that cannot be told apart costs the connection. Names and
search words cannot start a new command. `expunge` needs UIDPLUS; without it only `expungeAll` is left, which
also removes what others have marked. A yes that comes before a message was sent whole is
`error.BadResponse`: never delete an original after an error.

Sizes and counts are bounded by `imap.Limits`. In an arena, an answer takes up to 45 times the memory of its text outside literals (measured up to 31 MiB; the worst are
structures with many parameters) and 1.5 times that of a literal, which is set aside when the server
announces it. With the default `Limits.text` of 32 MiB a hostile server can so cost 1.5 GiB and
the literals. Set `text`, `command` and `items` lower where that is too much.

**Limits** (`mail.Limits`): 1 MiB and 2,000 fields a header, 2,000 parts, 32 levels. Signatures and ARC
chains are held to the same header (`dkim.Source`), which is hashed in place: 50 of them take no more
memory than one. The time to read a message grows with its length.
