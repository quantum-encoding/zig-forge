# zig_mail mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [NAME...]]` makes one change from `tools/mutations.json` at a
time to a copy of the code and runs the tests on it. A change that does not compile does not count.

Run on 26 December 2026 with the forge's Zig 0.17.0-p2, Debug, Linux x86_64: **274 of 274 are
noticed.** On the way there some were not: `short-year`, `write-type` and `write-plain` in the
reading and writing of messages; in the authentication code the limits of tag lists, the padding,
length and key checks of `rsa.zig`, which until then only the comparison with other programs
covered, and rules of DKIM, ARC, SPF and DMARC that only the fetched suites covered. They got tests
of their own. `dmarc-org` was run again after the full run, with the test it lacked.

The mutations of the network code (`line`, `sasl`, `smtp`, `smtp_server`, `mta_sts`, `imap`,
`imap_data`) were run in groups. Some of them were not noticed at first, among them what follows the
go-ahead of STARTTLS and the places where an IMAP client waits before a literal: the tests passed
for another reason. Those tests were made stricter, and these mutations run again. After a review the
literals and limits of `imap` changed; the 18 mutations of what changed, four of them new, were run
again on that code.

| mutation | file | result | tests red |
|---|---|---|---|
| `angle-close`: the closing bracket may be missing | `address.zig` | red | address: lists that are not in the grammar |
| `bare-end`: text behind a bare address | `address.zig` | red | address: lists that are not in the grammar |
| `domain-plain`: controls and bytes that are not UTF-8 in a domain | `address.zig` | red | address: lists that are not in the grammar |
| `group-end`: a group needs no semicolon | `address.zig` | red | address: lists that are not in the grammar |
| `list-comma`: addresses need no comma between them | `address.zig` | red | address: lists that are not in the grammar; auth_test: the author's domain |
| `local-control`: controls in a local part | `address.zig` | red | address: lists that are not in the grammar |
| `quoted-words`: encoded words in quoted strings are decoded | `address.zig` | red | address: names |
| `arc-before`: a seal is checked without the sets before it | `arc.zig` | red | auth_test: a large header costs its size once, however many signatures cover it; auth_test: an older signature over a part of the body does not count; auth_test: chains that are well signed and still wrong and 1 more |
| `arc-closed`: a set is added to a closed chain | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-cv`: cv is not looked at | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-instance`: instance 0 and 51 | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-message`: the newest signature is not checked | `arc.zig` | red | auth_test: chains that are well signed and still wrong; auth_test: signed, sealed and verified |
| `arc-partial`: older signatures may have l= | `arc.zig` | red | auth_test: an older signature over a part of the body does not count |
| `arc-results`: results may hold another field | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-results-cr`: results may hold controls | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-seal-h`: h= in a seal | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-seal-signed`: a signature over a seal | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-seals`: seals are not checked | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-twice`: a set may have two seals | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `results-claims`: a comment hides the host | `authres.zig` | red | auth_test: Authentication-Results |
| `results-control`: controls in values | `authres.zig` | red | auth_test: Authentication-Results |
| `results-keyword`: any method and result | `authres.zig` | red | auth_test: Authentication-Results |
| `results-quote`: values are not quoted | `authres.zig` | red | auth_test: Authentication-Results |
| `base64-tail`: the last bytes of unpadded base64 are lost | `codec.zig` | red | codec: base64, RFC 4648 section 10, and damage |
| `qp-dot`: a line may start with a dot | `codec.zig` | red | codec: written quoted-printable keeps its promises; mime_test: what the writer refuses |
| `qp-from`: a line may start with From | `codec.zig` | red | codec: written quoted-printable keeps its promises |
| `qp-trailing`: white space at the end of a line is kept | `codec.zig` | red | codec: quoted-printable |
| `qp-width`: lines of 77 characters | `codec.zig` | red | codec: written quoted-printable keeps its promises |
| `write-domain`: any domain is written | `compose.zig` | red | mime_test: what the writer refuses |
| `write-eight-bit`: eight-bit content is not declared | `compose.zig` | red | mime_test: bodies written |
| `write-encoded-look`: text that looks encoded is written as it is | `compose.zig` | red | mime_test: a message written |
| `write-field-name`: a field may have any name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header; mime_test: what the writer refuses |
| `write-fold`: lines are never folded | `compose.zig` | red | mime_test: bodies written |
| `write-id`: any message identifier | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-local`: controls and bytes that are not UTF-8 in an address are written | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header; mime_test: what the writer refuses |
| `write-message-cr`: an attached message may hold bare CRs | `compose.zig` | red | mime_test: what the writer refuses |
| `write-name`: controls in a name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-param`: controls in a parameter | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-param-name`: any parameter name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-plain`: a line with a dot goes out as it is | `compose.zig` | red | mime_test: what the writer refuses |
| `write-quote`: quotes are not escaped | `compose.zig` | red | mime_test: a message written; mime_test: bodies written |
| `write-reserved`: a field may come twice | `compose.zig` | red | mime_test: what the writer refuses |
| `write-structured`: a structured value may hold controls | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-subject`: a subject may hold anything | `compose.zig` | red | mime_test: a message written; mime_test: nothing a caller passes makes a new line in a header |
| `write-type`: any media type | `compose.zig` | red | mime_test: what the writer refuses |
| `leap`: 1900 was a leap year | `date.zig` | red | date: dates |
| `short-year`: 49 is 1949 | `date.zig` | red | date: dates |
| `zone-sign`: the zone has the wrong sign | `date.zig` | red | date: dates; mime_test: RFC 5322 appendix A |
| `body-empty`: empty lines at the end count | `dkim.zig` | red | auth_test: RFC 6376 section 3.4.5; auth_test: RFC 8463 appendix A; auth_test: RFC 8463: changed messages and keys |
| `body-hash`: the body is not compared | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `body-short`: a body shorter than l= | `dkim.zig` | red | the suite hung |
| `expiry`: signatures do not expire | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys; auth_test: signed, sealed and verified |
| `from-signed`: From need not be signed | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `header-order`: the topmost field is taken | `dkim.zig` | red | auth_test: chains that are well signed and still wrong; auth_test: signatures as others make them |
| `header-taken`: a field may be taken twice | `dkim.zig` | red | auth_test: RFC 8463 appendix A; auth_test: RFC 8463: changed messages and keys |
| `identity`: i= may be anywhere | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `key-hash`: a key for SHA-1 only | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `key-many`: the last of several keys | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `key-service`: a key for another service | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `key-strict`: t=s is not looked at | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `partial-body`: l= is as good as none | `dkim.zig` | red | auth_test: signatures as others make them |
| `relaxed-fold`: the white space of a fold is lost | `dkim.zig` | red | auth_test: RFC 6376 section 3.4.5; auth_test: RFC 8463 appendix A; auth_test: RFC 8463: changed messages and keys |
| `relaxed-start`: white space in front of a value counts | `dkim.zig` | red | auth_test: RFC 6376 section 3.4.5; auth_test: RFC 8463 appendix A; auth_test: RFC 8463: changed messages and keys |
| `sign-domain`: any domain is written | `dkim.zig` | red | auth_test: signed, sealed and verified |
| `sign-once`: a second From can be added | `dkim.zig` | red | auth_test: signed, sealed and verified |
| `signature-count`: any number of signatures | `dkim.zig` | red | auth_test: signatures as others make them |
| `signed-header-bound`: signatures over a header of any size | `dkim.zig` | red | auth_test: a header over 1 MiB is not looked at |
| `weak-key`: 512 bits are enough | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `dmarc-below`: the suffix is the organization | `dmarc.zig` | red | auth_test: RFC 9989 appendix B.4 |
| `dmarc-dns`: a failing DNS is a failing message | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-from`: of two From fields the first | `dmarc.zig` | red | auth_test: the author's domain |
| `dmarc-from-cr`: a bare CR in the header | `dmarc.zig` | red | auth_test: the author's domain |
| `dmarc-from-many`: of two authors the last | `dmarc.zig` | red | auth_test: the author's domain |
| `dmarc-jump`: every label is asked | `dmarc.zig` | red | auth_test: RFC 9989 appendix B.4 |
| `dmarc-np`: np is for all subdomains | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-org`: what is below is aligned | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-sp`: sp is not looked at | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-stop`: psd does not end the walk | `dmarc.zig` | red | auth_test: RFC 9989 appendix B.4 |
| `dmarc-strict`: strict is relaxed | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-testing`: t=y is not looked at | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-two`: the last of two records | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-version`: v=dmarc1 | `dmarc.zig` | red | auth_test: DMARC policies |
| `within-dot`: xb.c is within b.c | `dns.zig` | red | auth_test: RFC 8463: changed messages and keys; dns: names |
| `word-gap`: the space between encoded words is shown | `encoded_word.zig` | red | address: names; encoded_word: encoded words are at most 75 long and whole; encoded_word: odd words and 1 more |
| `word-join`: neighbours are decoded one by one | `encoded_word.zig` | red | encoded_word: odd words |
| `word-length`: encoded words of 78 characters | `encoded_word.zig` | red | encoded_word: encoded words are at most 75 long and whole |
| `word-underscore`: an underscore stays | `encoded_word.zig` | red | encoded_word: odd words; fuzz_test: RFC examples, damaged; mime_test: RFC 2047 section 8 |
| `blank-fold`: a line of white space ends the field | `header.zig` | red | auth_test: a large header costs its size once, however many signatures cover it; header: fields; mime_test: RFC 5322 appendix A |
| `comment-escape`: a backslash does not hide a parenthesis | `header.zig` | red | header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `comment-nest`: comments do not nest | `header.zig` | red | address: names; header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `name-space`: no white space before a colon | `header.zig` | red | auth_test: RFC 6376 section 3.4.5; auth_test: RFC 8463: changed messages and keys; header: fields and 1 more |
| `im-append-cr`: a bare CR in a message | `imap.zig` | red | imap: appending and idling |
| `im-append-empty`: an empty message | `imap.zig` | red | imap: appending and idling |
| `im-append-lf`: LF is sent as it is | `imap.zig` | red | imap: appending and idling |
| `im-bye`: BYE is passed over | `imap.zig` | red | imap: messages |
| `im-charset`: no CHARSET | `imap.zig` | red | imap: searching |
| `im-charset-stop`: CHARSET moves no literal | `imap.zig` | red | imap: searching |
| `im-command`: any number of answers | `imap.zig` | red | imap: limits of IMAP |
| `im-copy-order`: COPYUID sorted | `imap.zig` | red | imap: messages |
| `im-copyuid`: lists of different length | `imap.zig` | red | imap: messages |
| `im-crlf`: line ends in quoted strings | `imap.zig` | red | imap: a yes before everything was sent; imap: mailboxes |
| `im-early-yes`: a yes before the message was sent | `imap.zig` | red | imap: a yes before everything was sent |
| `im-esearch-tag`: another command's ESEARCH | `imap.zig` | red | imap: searching |
| `im-esearch-uid`: numbers of the other kind | `imap.zig` | red | imap: searching |
| `im-expunge-0`: EXPUNGE of what is not there | `imap.zig` | red | imap: messages; net_fuzz_test: damaged conversations |
| `im-expunge-count`: EXPUNGE does not count | `imap.zig` | red | imap: messages |
| `im-failure`: nonsense is passed over | `imap.zig` | red | imap: messages; imap: searching |
| `im-finish`: a yes without the server's signature | `imap.zig` | red | imap: logging in to IMAP |
| `im-go`: a go-ahead nobody asked for | `imap.zig` | red | imap: messages |
| `im-group-stop`: a group moves no literal | `imap.zig` | red | imap: searching |
| `im-items`: any number of messages | `imap.zig` | red | imap: limits of IMAP |
| `im-kept`: an answer's memory is used again | `imap.zig` | red | imap: mailboxes; imap: messages; net_fuzz_test: running out of memory in a conversation |
| `im-keyword`: any keyword | `imap.zig` | red | imap: searching |
| `im-known`: capabilities from before the login count | `imap.zig` | red | imap: logging in to IMAP |
| `im-literal-end`: the end of a literal is the head of another | `imap.zig` | red | imap: mailboxes; imap: messages |
| `im-login-disabled`: LOGIN although it is disabled | `imap.zig` | red | imap: logging in to IMAP |
| `im-merge`: only the last answer on a message | `imap.zig` | red | imap: limits of searches, copies and text; imap: messages |
| `im-minus`: LITERAL- of any length | `imap.zig` | red | imap: appending and idling |
| `im-move`: MOVE that the server has not | `imap.zig` | red | imap: messages |
| `im-name`: controls in names | `imap.zig` | red | imap: mailboxes |
| `im-nul`: NUL in literals | `imap.zig` | red | imap: mailboxes |
| `im-quote`: quotes are not escaped | `imap.zig` | red | imap: mailboxes; imap: searching |
| `im-range`: empty and wrong ranges | `imap.zig` | red | imap: messages |
| `im-ranges`: any number of ranges | `imap.zig` | red | imap: limits of searches, copies and text |
| `im-response`: answers of any size | `imap.zig` | red | imap: limits of IMAP |
| `im-search`: controls in searches | `imap.zig` | red | imap: searching |
| `im-secure`: a password in the clear | `imap.zig` | red | imap: logging in to IMAP |
| `im-select-state`: a refused SELECT leaves the old one | `imap.zig` | red | imap: mailboxes |
| `im-shown`: controls in names to show | `imap.zig` | red | imap: mailboxes; net_fuzz_test: damaged conversations; net_fuzz_test: running out of memory in a conversation |
| `im-stop`: the literal is sent after a refusal | `imap.zig` | red | imap: a yes before everything was sent; imap: appending and idling; imap: mailboxes |
| `im-tag`: any tag ends the command | `imap.zig` | red | imap: logging in to IMAP; imap: messages |
| `im-text`: controls in the server's text | `imap.zig` | red | imap: mailboxes; imap: messages |
| `im-text-limit`: any amount of text | `imap.zig` | red | imap: limits of searches, copies and text |
| `im-text-reset`: the text of all commands together | `imap.zig` | red | imap: limits of searches, copies and text |
| `im-tls-injected`: what follows the go-ahead is kept | `imap.zig` | red | imap: STARTTLS in IMAP |
| `im-tls-preauth`: let in before TLS | `imap.zig` | red | imap: STARTTLS in IMAP |
| `im-tls-state`: after STARTTLS it goes on in the clear | `imap.zig` | red | imap: STARTTLS in IMAP |
| `im-uidplus`: EXPUNGE by others' marks | `imap.zig` | red | imap: messages |
| `im-uids`: messages nobody asked for | `imap.zig` | red | imap: messages |
| `im-wait`: literals never wait | `imap.zig` | red | imap: a yes before everything was sent; imap: appending and idling; imap: mailboxes and 2 more |
| `im-date`: dates that cannot be written | `imap_data.zig` | red | imap_data: ranges, dates and flags |
| `im-depth`: structures of any depth | `imap_data.zig` | red | imap_data: structures, RFC 9051 section 7.5.2 |
| `im-echo`: fields nobody asked for | `imap_data.zig` | red | imap_data: sections |
| `im-field`: any field name in a section | `imap_data.zig` | red | imap_data: sections |
| `im-find-0`: part 0 | `imap_data.zig` | red | imap_data: structures, RFC 9051 section 7.5.2 |
| `im-find-end`: a part that is not there | `imap_data.zig` | red | imap_data: structures, RFC 9051 section 7.5.2 |
| `im-flag`: any flag | `imap_data.zig` | red | imap_data: ranges, dates and flags |
| `im-literal`: a literal longer than the answer | `imap_data.zig` | red | imap_data: sections; net_fuzz_test: damaged pieces of the protocols |
| `im-origin`: a piece from elsewhere | `imap_data.zig` | red | imap_data: sections |
| `im-quoted-end`: a quoted string over lines | `imap_data.zig` | red | imap_data: sections |
| `im-range-0`: 0 in a range | `imap_data.zig` | red | imap_data: ranges, dates and flags |
| `im-uid-0`: the identifier 0 | `imap_data.zig` | red | imap_data: sections |
| `im-utf7-canon`: names with two spellings | `imap_data.zig` | red | imap_data: names, RFC 3501 section 5.1.3; net_fuzz_test: damaged pieces of the protocols |
| `im-utf7-odd`: half a character in a name | `imap_data.zig` | red | net_fuzz_test: damaged pieces of the protocols |
| `line-cr`: a CR in a line | `line.zig` | red | line: lines; smtp_server: commands |
| `line-length`: a full buffer is read into | `line.zig` | red | line: lines; smtp: answers |
| `line-lf`: a LF alone ends a line | `line.zig` | red | line: lines; smtp: answers; smtp_server: commands |
| `ln-into-bare`: lineInto takes a bare CR or LF | `line.zig` | red | imap: logging in to IMAP; imap: messages; line: lines |
| `ln-into-max`: lineInto takes any length | `line.zig` | red | imap: limits of IMAP; imap: limits of searches, copies and text; line: lines |
| `bare-cr`: a bare CR is not reported | `message.zig` | red | auth_test: the author's domain; mime_test: odd multiparts |
| `delimiter-end`: the line end before a delimiter belongs to the part | `message.zig` | red | mime_test: RFC 2049 appendix A; mime_test: RFC 5322 appendix A; mime_test: bodies written and 1 more |
| `delimiter-outer`: the outer multipart is asked first | `message.zig` | red | mime_test: RFC 2049 appendix A; mime_test: bodies written; mime_test: odd multiparts |
| `delimiter-prefix`: a longer line is a delimiter | `message.zig` | red | mime_test: odd multiparts |
| `depth`: any depth | `message.zig` | red | mime_test: limits |
| `digest`: parts of a digest are text | `message.zig` | red | mime_test: odd multiparts |
| `encoded-message`: an encoded message is opened | `message.zig` | red | mime_test: odd multiparts |
| `fields-bound`: any number of fields | `message.zig` | red | mime_test: limits |
| `file-name-device`: device names of Windows | `message.zig` | red | message: file names |
| `file-name-hidden`: a file name may start with a dot | `message.zig` | red | message: file names |
| `file-name-path`: a file name may hold a directory | `message.zig` | red | fuzz_test: random text of mail's own pieces; message: file names |
| `file-name-turned`: characters that hide what a file name is | `message.zig` | red | message: file names |
| `header-bound`: a header of any length | `message.zig` | red | mime_test: limits |
| `header-delimiter`: a delimiter does not end a header | `message.zig` | red | mime_test: odd multiparts |
| `parts-bound`: any number of parts | `message.zig` | red | mime_test: limits |
| `sts-mx`: enforce without a host | `mta_sts.zig` | red | mta_sts: RFC 8461 sections 3.1 and 3.2 |
| `sts-two`: of two records the last | `mta_sts.zig` | red | mta_sts: RFC 8461 sections 3.1 and 3.2 |
| `sts-version`: any version | `mta_sts.zig` | red | mta_sts: RFC 8461 sections 3.1 and 3.2 |
| `sts-wildcard`: * stands for several labels | `mta_sts.zig` | red | mta_sts: RFC 8461 sections 3.1 and 3.2 |
| `sts-wildcard-mx`: any pattern | `mta_sts.zig` | red | mta_sts: RFC 8461 sections 3.1 and 3.2 |
| `param-extended`: the plain value counts before the extended one | `param.zig` | red | param: parameters |
| `param-first`: of two parameters the last counts | `param.zig` | red | param: parameters |
| `param-gap`: a gap in the sections is jumped | `param.zig` | red | mime_test: RFC 2049 appendix A; mime_test: bodies written; mime_test: limits and 2 more |
| `param-zero`: sections may have leading zeros | `param.zig` | red | param: parameters |
| `rsa-check`: a wrong signature gets out | `rsa.zig` | red | rsa: paddings that are not the one |
| `rsa-der-length`: a DER length past the end | `rsa.zig` | red | auth_test: RFC 8463: changed messages and keys; rsa: keys that are none |
| `rsa-der-tail`: bytes behind the key | `rsa.zig` | red | rsa: keys that are none |
| `rsa-exponent`: an exponent of one | `rsa.zig` | red | rsa: keys that are none |
| `rsa-length`: signatures of another length | `rsa.zig` | red | rsa: paddings that are not the one |
| `rsa-padding`: only the hash is compared | `rsa.zig` | red | rsa: paddings that are not the one |
| `rsa-small`: private keys of any size | `rsa.zig` | red | rsa: keys that are none |
| `sasl-control`: controls in passwords | `sasl.zig` | red | sasl: the other mechanisms |
| `sasl-token`: a token is sent as a password | `sasl.zig` | red | sasl: the other mechanisms |
| `scram-count`: one iteration is enough | `sasl.zig` | red | sasl: RFC 7677 section 3 |
| `scram-count-max`: any number of iterations | `sasl.zig` | red | sasl: RFC 7677 section 3 |
| `scram-escape`: commas in names | `sasl.zig` | red | sasl: the other mechanisms |
| `scram-finish`: a yes without the signature | `sasl.zig` | red | imap: logging in to IMAP; net_fuzz_test: damaged pieces of the protocols; sasl: RFC 7677 section 3 and 1 more |
| `scram-nonce`: the server's nonce is not compared | `sasl.zig` | red | sasl: RFC 7677 section 3 |
| `scram-nonce-own`: the server may add nothing | `sasl.zig` | red | sasl: RFC 7677 section 3 |
| `scram-server`: the server's signature is not compared | `sasl.zig` | red | sasl: RFC 7677 section 3 |
| `scram-y`: a missing offer is not told | `sasl.zig` | red | sasl: the other mechanisms |
| `login-clear`: passwords over an open connection | `smtp.zig` | red | smtp: STARTTLS and logging in |
| `smtp-address`: addresses are not checked | `smtp.zig` | red | smtp: what a message or an address may not do; smtp_server: commands |
| `smtp-codes`: codes that change in an answer | `smtp.zig` | red | smtp: answers |
| `smtp-cr`: bare CRs are sent | `smtp.zig` | red | smtp: what a message or an address may not do |
| `smtp-dot`: dots are not doubled | `smtp.zig` | red | smtp: RFC 5321 appendix D.1; smtp: dots and line ends |
| `smtp-eight`: eight bits without an offer | `smtp.zig` | red | smtp: what a message or an address may not do |
| `smtp-go`: the message without a go-ahead | `smtp.zig` | red | smtp: answers |
| `smtp-group`: all recipients at once | `smtp.zig` | red | smtp: pipelining |
| `smtp-lines`: answers without end | `smtp.zig` | red | smtp: answers |
| `smtp-long`: lines of any length | `smtp.zig` | red | smtp: what a message or an address may not do |
| `smtp-maybe`: a lost answer is a refusal | `smtp.zig` | red | smtp: answers |
| `smtp-name`: any name in EHLO | `smtp.zig` | red | smtp: what a message or an address may not do |
| `smtp-nobody`: DATA without a recipient | `smtp.zig` | red | smtp: answers |
| `smtp-pipelining`: pipelining without an offer | `smtp.zig` | red | smtp: pipelining |
| `smtp-quoted`: line ends in quoted local parts | `smtp.zig` | red | smtp: what a message or an address may not do |
| `smtp-text`: controls in answers | `smtp.zig` | red | smtp: answers |
| `smtp-unasked`: answers before the question | `smtp.zig` | red | smtp: answers |
| `starttls-ignored`: after STARTTLS it goes on in the clear | `smtp.zig` | red | smtp: STARTTLS and logging in |
| `starttls-injected`: what follows the go-ahead is kept | `smtp.zig` | red | smtp: STARTTLS and logging in |
| `starttls-missing`: STARTTLS without an offer | `smtp.zig` | red | smtp: STARTTLS and logging in |
| `rx-address`: addresses are not checked | `smtp_server.zig` | red | smtp_server: commands |
| `rx-bare-cr`: a CR alone is let through | `smtp_server.zig` | red | smtp_server: only CRLF . CRLF ends a message |
| `rx-bare-dot-cr`: a dot and a CR alone | `smtp_server.zig` | red | smtp_server: only CRLF . CRLF ends a message |
| `rx-bare-lf`: a LF alone starts a line | `smtp_server.zig` | red | smtp_server: commands; smtp_server: only CRLF . CRLF ends a message |
| `rx-bare-lf-kept`: a LF alone is let through | `smtp_server.zig` | red | smtp_server: commands; smtp_server: only CRLF . CRLF ends a message |
| `rx-browser`: a browser may go on | `smtp_server.zig` | red | smtp_server: commands |
| `rx-code`: the handler's code is not checked | `smtp_server.zig` | red | smtp_server: commands |
| `rx-control`: controls in commands | `smtp_server.zig` | red | smtp_server: commands |
| `rx-dots`: dots stay doubled | `smtp_server.zig` | red | smtp_server: RFC 5321 appendix D.1, received; smtp_server: limits and answers not waited for; smtp_server: only CRLF . CRLF ends a message |
| `rx-early-data`: the message before the go-ahead | `smtp_server.zig` | red | smtp_server: limits and answers not waited for |
| `rx-early-hello`: commands behind EHLO | `smtp_server.zig` | red | smtp_server: limits and answers not waited for |
| `rx-early-tls`: commands behind STARTTLS | `smtp_server.zig` | red | smtp_server: STARTTLS, received |
| `rx-endless`: reading without end | `smtp_server.zig` | red | smtp_server: limits and answers not waited for |
| `rx-errors`: any number of bad commands | `smtp_server.zig` | red | smtp_server: commands |
| `rx-forgive`: errors are never forgotten | `smtp_server.zig` | red | smtp_server: commands |
| `rx-guess`: guessing addresses is free | `smtp_server.zig` | red | smtp_server: commands |
| `rx-helo`: any name in EHLO | `smtp_server.zig` | red | net_fuzz_test: damaged conversations; smtp_server: commands |
| `rx-id`: any identifier in Received | `smtp_server.zig` | red | smtp_server: STARTTLS, received |
| `rx-idle`: any number of commands | `smtp_server.zig` | red | smtp_server: commands |
| `rx-lf`: CRLF . LF ends a message | `smtp_server.zig` | red | smtp_server: only CRLF . CRLF ends a message |
| `rx-nobody`: DATA without a recipient | `smtp_server.zig` | red | net_fuzz_test: damaged conversations; smtp_server: commands |
| `rx-recipients`: any number of recipients | `smtp_server.zig` | red | smtp_server: commands |
| `rx-refuse`: a bare CR or LF is taken | `smtp_server.zig` | red | smtp_server: commands; smtp_server: only CRLF . CRLF ends a message |
| `rx-refused`: refused messages are free | `smtp_server.zig` | red | smtp_server: commands |
| `rx-relay`: the handler is not asked | `smtp_server.zig` | red | smtp_server: RFC 5321 appendix D.1, received; smtp_server: commands |
| `rx-reply`: line ends in answers | `smtp_server.zig` | red | smtp_server: RFC 5321 appendix D.1, received; smtp_server: commands |
| `rx-size`: messages of any size | `smtp_server.zig` | red | net_fuzz_test: damaged conversations; smtp_server: limits and answers not waited for |
| `rx-tls-again`: STARTTLS inside TLS | `smtp_server.zig` | red | smtp_server: STARTTLS, received |
| `rx-tls-forget`: what was said before TLS counts | `smtp_server.zig` | red | smtp_server: STARTTLS, received |
| `rx-tls-need`: mail without TLS | `smtp_server.zig` | red | smtp_server: STARTTLS, received |
| `rx-utf8`: UTF-8 addresses unasked | `smtp_server.zig` | red | smtp_server: commands |
| `spf-expand`: macros grow without end | `spf.zig` | red | auth_test: SPF: work is bounded |
| `spf-explain-control`: explanations hold controls | `spf.zig` | red | auth_test: SPF: work is bounded |
| `spf-explain-included`: the explanation of an included record | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-hosts`: an mx with any number of hosts | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-include-none`: including nothing is no match | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-lookups`: any number of lookups | `spf.zig` | red | auth_fuzz_test: damaged messages and records; auth_test: SPF: work is bounded |
| `spf-mapped`: ::ffff:1.2.3.4 is IPv6 | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208; spf: addresses |
| `spf-prefix`: prefixes count whole bytes | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-ptr-forward`: names of the client are believed | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-toplabel`: any last label | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-two`: the last of two records | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-version`: v=spf10 is v=spf1 | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `spf-void`: any number of empty answers | `spf.zig` | red | auth_test: SPF: the rules of RFC 7208 |
| `number-long`: numbers of any length | `tags.zig` | red | tags: tag lists |
| `tag-control`: controls in values | `tags.zig` | red | tags: tag lists |
| `tag-count`: any number of tags | `tags.zig` | red | tags: tag lists |
| `tag-twice`: a tag may come twice | `tags.zig` | red | auth_test: RFC 8463: changed messages and keys; tags: tag lists |
| `controls`: control characters get into decoded header text | `text.zig` | red | encoded_word: odd words; fuzz_test: RFC examples, damaged; fuzz_test: random text of mail's own pieces and 6 more |
| `controls-charset`: and through a charset | `text.zig` | red | encoded_word: odd words |
| `plain-c1`: C1 controls in an address | `text.zig` | red | address: lists that are not in the grammar; mime_test: what the writer refuses |
| `plain-utf8`: ill-formed UTF-8 in an address | `text.zig` | red | address: lists that are not in the grammar; fuzz_test: RFC examples, damaged; mime_test: what the writer refuses |
| `utf8-overlong`: overlong UTF-8 is let through | `text.zig` | red | text: ill-formed UTF-8 |
| `utf8-surrogate`: surrogates are let through | `text.zig` | red | text: ill-formed UTF-8 |
