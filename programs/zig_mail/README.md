# zig_mail

zig_mail reads and writes Internet mail messages (headers, addresses, dates, MIME parts), signs
them with DKIM, seals them with ARC, and checks DKIM, SPF, DMARC and ARC. It sends messages by SMTP,
receives them by SMTP one connection at a time, and reads and changes mailboxes by IMAP. It is a Zig
library for Zigix, Linux and macOS, with the command line tool `zmail`; it is not a mail server:
there is no queue, no delivery and no name lookup.

The library is pure Zig on `std`, without libc and without I/O. The caller gives the allocator,
the date, the randomness, the connections and the answers of the DNS. TLS is in a second module,
`zig_mail_tls`, over the forge's `zig_tls`; any other TLS will do that fits `mail.Transport`. `zig build test` also compiles it for freestanding x86_64 and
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

Sending. `transport` is a `mail.Transport` over your connection:

```zig
var client: mail.smtp.Client = .init(transport);
try client.hello(arena, "h.example");
try client.startTls(arena);
var tls: @import("zig_mail_tls").Secure = undefined;
try tls.open(gpa, transport, &tls_config, null); // checks the server's certificate and name
defer tls.deinit();
client.secured(try tls.transport());
try client.hello(arena, "h.example");
try client.login(arena, .{ .user = "ann", .secret = .{ .password = password } }, entropy);
const outcome = try client.send(arena, .{ .from = "ann@a.example", .to = &.{"bob@b.example"} }, bytes);
// outcome.accepted, and outcome.recipients for each of them
```

Receiving. The handler decides for whom mail is taken; it must say no to domains that are not yours:

```zig
var session: mail.smtp_server.Session = .init(gpa, &.{ .name = "mx.b.example", .starttls = true }, handler, transport);
defer session.deinit();
if (try session.run() == .start_tls) {
    // The handshake, with zig_mail_tls.SecureServer, then:
    session.secured(secure_transport);
    _ = try session.run();
}
```

A mailbox:

```zig
var client: mail.imap.Client = .init(secure_transport);
try client.hello(arena);
try client.login(arena, .{ .user = "ann", .secret = .{ .password = password } }, entropy);
const box = try client.select(arena, .inbox, false); // box.uid_validity, box.exists
const unseen = try client.search(arena, &.{.unseen});
if (unseen.len != 0) for (try client.fetch(arena, unseen, .{ .envelope = true, .sections = &.{.{}} })) |x| {
    // x.uid, x.envelope, and the whole message in x.sections[0]
};
client.logout(arena);
```

The tool:

    zmail show message.eml
    zmail text message.eml
    zmail extract message.eml directory
    zmail write --from ann@a.example --to bob@b.example --subject Hi --attach f.pdf < text
    zmail sign --domain a.example --selector s1 --key key.pem message.eml
    zmail auth --id mx.b.example --zone records.txt --ip 192.0.2.7 --mail-from ann@a.example message.eml
    zmail send --server mx.b.example --address 192.0.2.1 --user ann --password-file pw --to bob@b.example message.eml
    zmail imap --server imap.b.example --address 192.0.2.1 --user bob --password-file pw --mailbox INBOX

`extract` never writes outside the directory and never replaces a file. `auth` asks no name
server: it takes the DNS records from a file.

The standards it follows are listed in [docs/COVERAGE.md](docs/COVERAGE.md), the tests in
[docs/TESTING.md](docs/TESTING.md).

## Not supported

- East Asian charsets (ISO-2022-JP, Shift_JIS, GB18030, Big5, EUC) and UTF-7. The bytes are
  there; the conversion is not.
- Converting domain names between Unicode and punycode.
- `rsa-sha1` signatures (RFC 8301 forbids them) and RSA keys of more than 4096 bits.
- DMARC reports, and `Authentication-Results` read into its parts.
- A DNS client: give one as `dns.Resolver`. DNSSEC is its business.
- TLS below 1.3, because `zig_tls` has none, and client certificates.
- SMTP: CHUNKING/BDAT, DSN, DANE, AUTH in the receiver, and pipelining of DATA. MTA-STS policies are
  not fetched: that takes HTTPS.
- SCRAM with passwords or names that are not ASCII (SASLprep). SCRAM-SHA-1.
- IMAP: CONDSTORE, QRESYNC, COMPRESS, SORT, THREAD, NOTIFY, METADATA, quotas, access lists, namespaces, BINARY, and
  a server.
- Reading or sending a message by SMTP or IMAP in pieces: it has to be in memory.
- S/MIME, OpenPGP, TNEF, uuencode, mbox files, `message/partial`, `message/external-body`.
- Reading a message as a stream: it has to be in memory.
- Cleaning HTML. A part with `text/html` is returned as it came.

## Build

    zig build test            # tests, and the freestanding builds
    zig build                 # zig-out/bin/zmail
