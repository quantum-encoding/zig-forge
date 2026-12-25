# Where the expected values come from

| what | source | sha256 |
|---|---|---|
| eras of historic dates; filter statements; selection interval | https://www.rfc-editor.org/rfc/rfc5905.txt sections 6 (figure 4), 10, 11.2.1 | `8b7abd903c60202e2953ee012fefa6916666c3b0c71825c748cdd262024fb268` |
| request contents | https://www.ietf.org/archive/id/draft-ietf-ntp-data-minimization-04.txt | `5ba30906033814dfd7f2cc0ea38ea99eec49298965ad9f6eb4cffb58f7b692c7` |
| extension field lengths | https://www.rfc-editor.org/rfc/rfc7822.txt | `0c0a7b2d6ef27fbd0f27cf25e5b88358e7e9d9614ea83dbf418acd7c3f361f6e` |
| `vectors/chrony.txt` | answers of chronyd 4.9, built from https://chrony-project.org/releases/chrony-4.9.tar.gz | `4924c6f530105bcd5b9e9e33c48a2ae1bfd889222c8480bc41601110efc864d0` (tarball) |

`vectors/chrony.txt` (sha256 `1d1fa7470290221e0f58a9d986d69c643c03079b6e1a46125b604fd48fe3ef05`) is output of
`tools/chrony_anchors.py`, recorded 25 December 2026 on loopback with an unprivileged chronyd
that does not control the clock. It holds one exchange with a chronyd server, and chronyd's
verdict on nine sets of reference clocks with known offsets and error bounds: who has the
majority, and what the time is. No chrony code is in this repository.

Figure 4 of RFC 5905 has three rows (1 Jan -1, 1 Jan 0, 1 Jan 1) whose day numbers and era
offsets contradict each other; they are left out of the test.

The simulated networks (`src/sim.zig`) are this repository's own; they check behaviour, and are
not anchors.
