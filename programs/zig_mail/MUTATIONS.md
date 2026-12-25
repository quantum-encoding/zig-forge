# zig_mail mutation record

`tools/mutate.py ZIG WORKDIR [JOBS [NAME...]]` makes one change from `tools/mutations.json` at a
time to a copy of the code and runs the tests on it. A change that does not compile does not count.

Run on 25 December 2026 with the forge's Zig 0.17.0-p2, Debug, Linux x86_64: **61 of 61 were
noticed.** The first run left four (`short-year`, `write-type`, `write-plain`, and
`header-delimiter`, which did not compile); the first three got tests, the last was rewritten.

| mutation | file | result | tests red |
|---|---|---|---|
| `angle-close`: the closing bracket may be missing | `address.zig` | red | address: lists that are not in the grammar |
| `bare-end`: text behind a bare address | `address.zig` | red | address: lists that are not in the grammar |
| `group-end`: a group needs no semicolon | `address.zig` | red | address: lists that are not in the grammar |
| `list-comma`: addresses need no comma between them | `address.zig` | red | address: lists that are not in the grammar |
| `local-control`: controls in a local part | `address.zig` | red | address: lists that are not in the grammar |
| `quoted-words`: encoded words in quoted strings are decoded | `address.zig` | red | address: names |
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
| `word-gap`: the space between encoded words is shown | `encoded_word.zig` | red | address: names; encoded_word: encoded words are at most 75 long and whole; encoded_word: odd words and 1 more |
| `word-join`: neighbours are decoded one by one | `encoded_word.zig` | red | encoded_word: odd words |
| `word-length`: encoded words of 78 characters | `encoded_word.zig` | red | encoded_word: encoded words are at most 75 long and whole |
| `word-underscore`: an underscore stays | `encoded_word.zig` | red | encoded_word: odd words; fuzz_test: RFC examples, damaged; mime_test: RFC 2047 section 8 |
| `blank-fold`: a line of white space ends the field | `header.zig` | red | header: fields; mime_test: RFC 5322 appendix A |
| `comment-escape`: a backslash does not hide a parenthesis | `header.zig` | red | header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `comment-nest`: comments do not nest | `header.zig` | red | address: names; header: comments nest without recursion; mime_test: RFC 5322 appendix A |
| `name-space`: no white space before a colon | `header.zig` | red | header: fields; mime_test: RFC 5322 appendix A |
| `bare-cr`: a bare CR is not reported | `message.zig` | red | mime_test: odd multiparts |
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
| `controls-charset`: and through a charset | `text.zig` | red | encoded_word: odd words |
| `controls`: control characters get into decoded header text | `text.zig` | red | encoded_word: odd words; fuzz_test: RFC examples, damaged; fuzz_test: random text of mail's own pieces and 2 more |
| `utf8-overlong`: overlong UTF-8 is let through | `text.zig` | red | text: ill-formed UTF-8 |
| `utf8-surrogate`: surrogates are let through | `text.zig` | red | text: ill-formed UTF-8 |
