# Audit of zerve

25 Dec 2026, starting from commit `27b3283e`. The auditor did not write the program.

**Verdict: not yet promoted.** The HTTP/1.1 core is sound for a server that stands behind
nothing or behind a proxy, within the scope of the README. What is missing for a promotion is
listed under "Not checked".

## What it is

An HTTP/1.1 server core with one handler function. It serves no files, so there is no path to
traverse and no symlink to follow; it does not speak HTTP/2, so nothing is translated between
the two versions.

## Checked

- All of `src/` read against RFC 9112 and the parts of RFC 9110 that decide framing: message
  grammar, request targets, `Host`, `Content-Length`, `Transfer-Encoding`, `Connection`,
  `Expect`, content after `HEAD`, 204 and 304.
- 33 tests, on Linux x86_64 in Debug, ReleaseSafe and ReleaseFast and on macOS arm64 in Debug.
  The parser tests name the clause that decides each case; the examples of RFC 9112 §3.2 are
  used as printed.
- `tools/wire_probe.py`: 19 checks against the running server. 3 of 19 passed before, 19 now.
- `tools/diff_node.py`: generated requests, one to four on a connection, malformed in one place
  or several, sent to zerve and to Node 18's parser (llhttp, strict). In 159,095 connections,
  60,695 requests accepted by zerve, none was framed differently. zerve accepts what Node does
  not in two cases: methods outside Node's fixed list, and a request that follows an HTTP/1.0
  one with `keep-alive`.
- 31 mutations of the checks that matter, all caught. Two survived at first and showed a
  missing test each; a third showed a check that could not be reached, which was removed.
- Out of descriptors (150 connections, 100 allowed): 0% CPU while waiting, 370% before.

## Changed

- The parser takes only what the grammar allows, and refuses instead of repairing.
- `Transfer-Encoding` is answered with an error status; lengths of any size are safe.
- `HEAD`, 204 and 304 answers end with the head.
- Every step of a connection has one time limit in all. Progress does not extend it.
- Half-closed clients are answered. `100 Continue` is sent. The answer to a refused request
  arrives although the client is still sending.
- `Server.run` returns an error when it cannot listen, or when `host` is not an IPv4 address.
- `max_connections` is 4096 per worker unless set. A stopped server closes its connections.

## Not checked

- `zig_tls`, which has an audit of its own, and certificate reloading, which is being written.
- The macOS event loop under load; Linux arm64; Zigix.
- Fairness between connections on one worker: a handler that takes long holds up its worker.
