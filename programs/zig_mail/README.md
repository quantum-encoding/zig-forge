# zig_mail

zig_mail reads and writes Internet mail messages: headers, addresses, dates, and MIME parts in
both directions. It is a Zig library for Zigix, Linux and macOS, with the command line tool
`zmail`. It does not send, receive or authenticate mail.

The library is pure Zig on `std`, without libc and without I/O. The caller gives the allocator,
the date and the randomness. `zig build test` also compiles it for freestanding x86_64 and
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

    zmail show message.eml
    zmail text message.eml
    zmail extract message.eml directory
    zmail write --from ann@a.example --to bob@b.example --subject Hi --attach f.pdf < text

`extract` never writes outside the directory and never replaces a file.

## What is covered

| | |
|---|---|
| RFC 5322 | fields and folding, address lists with groups and the obsolete forms, dates, message identifiers |
| RFC 2045, 2046 | media types, base64, quoted-printable, multiparts, `message/rfc822` |
| RFC 2047 | encoded words, read and written |
| RFC 2231, 2183 | parameters in pieces and with a charset, Content-Disposition |
| RFC 6532 | UTF-8 in headers; written only when asked for |
| Charsets | UTF-8, US-ASCII, ISO 8859, Windows and KOI8 single-byte sets, converted to UTF-8 |

**Writing.** No text, address or parameter can start a new header field: what a field cannot
hold is encoded, or the message is refused. Boundaries come from the caller's randomness, so
that whoever writes a part cannot guess them.

**Reading.** A message with mistakes is read as far as it goes, and `Part.defects` says what was
wrong. Lines end with LF or CRLF. A line that is no field ends the header. An address list that
is not in the grammar is `error.BadAddress`, never a guess. If `From` comes twice, the first is
returned; before a decision about the author, check `Part.count("From") == 1` and
`defects.bare_cr`.

**Limits** (`mail.Limits`): 1 MiB and 2,000 fields a header, 2,000 parts, 32 levels. The time
to read a message grows with its length.

## Not supported

- East Asian charsets (ISO-2022-JP, Shift_JIS, GB18030, Big5, EUC) and UTF-7. The bytes are
  there; the conversion is not.
- Converting domain names between Unicode and punycode.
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
- [MUTATIONS.md](MUTATIONS.md): what the tests notice when the code is broken.

| Text | SHA-256 |
|---|---|
| https://www.rfc-editor.org/rfc/rfc5322.txt | `cb459acca15a2aa895863eaeff6f1d5b9c4ca15578ae3e3706f757787a385969` |
| https://www.rfc-editor.org/rfc/rfc2045.txt | `9bb251635dd37fda97dcce6c08dea019432117a0f1e389051d2ecbf7b76350b0` |
| https://www.rfc-editor.org/rfc/rfc2047.txt | `f3b1356151ae24d616076880115c5ac0c313a88bcbe76d32d0cacf4b5f24f01d` |
| https://www.rfc-editor.org/rfc/rfc2049.txt | `7b3f6345f7c9cfc8f46ec68ef5a651932803b83b475ba6b181d2e9993eab4600` |
| https://www.rfc-editor.org/rfc/rfc2231.txt | `e69cbc8c05097736c5296575e7a2e0cb2a2a09c522640eb40ecc4a9dca56076d` |

## Build

    zig build test            # tests, and the freestanding builds
    zig build                 # zig-out/bin/zmail
