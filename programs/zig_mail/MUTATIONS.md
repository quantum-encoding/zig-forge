# zig_mail mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [NAME...]]` makes one change from `tools/mutations.json` at a
time to a copy of the code and runs the tests on it. A change that does not compile does not count.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, Debug, Linux x86_64: **132 of 132 are
noticed.** On the way there some were not: `short-year`, `write-type` and `write-plain` in the
reading and writing of messages; in the authentication code the limits of tag lists, the padding,
length and key checks of `rsa.zig`, which until then only the comparison with other programs
covered, and rules of DKIM, ARC, SPF and DMARC that only the fetched suites covered. They got tests
of their own. `dmarc-org` was run again after the full run, with the test it lacked.

| mutation | file | result | tests red |
|---|---|---|---|
| `angle-close`: the closing bracket may be missing | `address.zig` | red | address: lists that are not in the grammar |
| `bare-end`: text behind a bare address | `address.zig` | red | address: lists that are not in the grammar |
| `group-end`: a group needs no semicolon | `address.zig` | red | address: lists that are not in the grammar |
| `list-comma`: addresses need no comma between them | `address.zig` | red | address: lists that are not in the grammar; auth_test: the author's domain |
| `local-control`: controls in a local part | `address.zig` | red | address: lists that are not in the grammar |
| `quoted-words`: encoded words in quoted strings are decoded | `address.zig` | red | address: names |
| `arc-closed`: a set is added to a closed chain | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-cv`: cv is not looked at | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-instance`: instance 0 and 51 | `arc.zig` | red | auth_test: chains that are well signed and still wrong |
| `arc-message`: the newest signature is not checked | `arc.zig` | red | auth_test: chains that are well signed and still wrong; auth_test: signed, sealed and verified |
| `arc-partial`: older signatures may have l= | `arc.zig` | red | auth_test: an older signature over a part of the body does not count |
| `arc-results-cr`: results may hold controls | `arc.zig` | red | auth_test: signed, sealed and verified |
| `arc-results`: results may hold another field | `arc.zig` | red | auth_test: signed, sealed and verified |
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
| `write-domain`: any domain is written | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header; mime_test: what the writer refuses |
| `write-eight-bit`: eight-bit content is not declared | `compose.zig` | red | mime_test: bodies written |
| `write-encoded-look`: text that looks encoded is written as it is | `compose.zig` | red | mime_test: a message written |
| `write-field-name`: a field may have any name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header; mime_test: what the writer refuses |
| `write-fold`: lines are never folded | `compose.zig` | red | mime_test: bodies written |
| `write-id`: any message identifier | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-local`: controls in a local part are written | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-message-cr`: an attached message may hold bare CRs | `compose.zig` | red | mime_test: what the writer refuses |
| `write-name`: controls in a name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-param-name`: any parameter name | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
| `write-param`: controls in a parameter | `compose.zig` | red | mime_test: nothing a caller passes makes a new line in a header |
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
| `sign-domain`: any domain is written | `dkim.zig` | red | auth_test: signed, sealed and verified |
| `sign-once`: a second From can be added | `dkim.zig` | red | auth_test: signed, sealed and verified |
| `signature-count`: any number of signatures | `dkim.zig` | red | auth_test: signatures as others make them |
| `weak-key`: 512 bits are enough | `dkim.zig` | red | auth_test: RFC 8463: changed messages and keys |
| `dmarc-below`: the suffix is the organization | `dmarc.zig` | red | auth_test: RFC 9989 appendix B.4 |
| `dmarc-dns`: a failing DNS is a failing message | `dmarc.zig` | red | auth_test: DMARC policies |
| `dmarc-from-cr`: a bare CR in the header | `dmarc.zig` | red | auth_test: the author's domain |
| `dmarc-from-many`: of two authors the last | `dmarc.zig` | red | auth_test: the author's domain |
| `dmarc-from`: of two From fields the first | `dmarc.zig` | red | auth_test: the author's domain |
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
| `blank-fold`: a line of white space ends the field | `header.zig` | red | header: fields; mime_test: RFC 5322 appendix A |
| `comment-escape`: a backslash does not hide a parenthesis | `header.zig` | red | header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `comment-nest`: comments do not nest | `header.zig` | red | address: names; header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `name-space`: no white space before a colon | `header.zig` | red | auth_test: RFC 6376 section 3.4.5; auth_test: RFC 8463: changed messages and keys; header: fields and 1 more |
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
| `header-bound`: a header of any length | `message.zig` | red | mime_test: limits |
| `header-delimiter`: a delimiter does not end a header | `message.zig` | red | mime_test: odd multiparts |
| `parts-bound`: any number of parts | `message.zig` | red | mime_test: limits |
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
| `controls-charset`: and through a charset | `text.zig` | red | encoded_word: odd words |
| `controls`: control characters get into decoded header text | `text.zig` | red | encoded_word: odd words; fuzz_test: RFC examples, damaged; fuzz_test: random text of mail's own pieces and 2 more |
| `utf8-overlong`: overlong UTF-8 is let through | `text.zig` | red | text: ill-formed UTF-8 |
| `utf8-surrogate`: surrogates are let through | `text.zig` | red | text: ill-formed UTF-8 |
