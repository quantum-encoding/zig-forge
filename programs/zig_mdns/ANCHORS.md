# Where the expected values come from

| what | source | sha256 |
|---|---|---|
| probing, tiebreak (169.254.99.200 and 169.254.200.50), timing, cache rules, legacy answers | https://www.rfc-editor.org/rfc/rfc6762.txt | `ede39b2b619d188d0920ebb18bfcb20f4301b05923a1435e9f8408f47da74196` |
| attributes (section 6), instance names (4.3, 7.1), subtypes | https://www.rfc-editor.org/rfc/rfc6763.txt | `624208b2b36b91809475c0612a9bd168b34a4e2d4fdca8302ba99ffb43de98e7` |
| service names | RFC 6335 section 5.1 | |
| IPv6 addresses as text | RFC 5952 section 4 | |
| an NSEC record outside the restricted form | RFC 4034 section 4.3 | |
| `vectors/messages.txt` | Avahi 0.8-10+deb12u1 (28 messages), python-zeroconf 0.154.1 (6), as read by dnspython 2.9.2 | `25c4407748c9fe7985f72b3ed53bf86cd87b2b8217cabc70a87117a98c9985eb` |

`vectors/messages.txt` holds packets captured on 25 December 2026 between network namespaces on
Debian 12, and every name, type, class, lifetime and data that dnspython finds in them. Make it
again with `tools/avahi.py --keep DIR` and `tools/record.py`. From the records of Avahi's
messages, our writer produces Avahi's bytes, compression included. The flags are compared by
nobody: Avahi leaves out the AA bit that section 18.4 asks for.

## Live

`tools/avahi.py` on the same machine, 25 December 2026: 54 checks against avahi-daemon with its own
clients, python-zeroconf, and questions made by dnspython (`tools/ask.py`), 0 failed. Discovery in
both directions, goodbye in both directions, conflicts over service and host names in both
directions, intervals between queries, known answers in one and in several packets, unicast and
legacy answers, limits on repeated answers.

The simulated links in `src/tests.zig` are this repository's own. They check behaviour against
the text of the RFCs, with several engines on one link, and are not anchors by themselves.
