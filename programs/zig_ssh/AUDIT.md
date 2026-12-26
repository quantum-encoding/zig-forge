# Audit, 26 December 2026

By a Claude session that did not write the library, against `ed7f6cc7`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `src`, the programs in `src/cli`, `tools/serve.zig`, `tools/interop.py`, and the tests `hostile`, `fuzz` and `server`; of the other tests, parts. Of `std`, what `zsftp-server` calls to change files.

## Found and mended

| Where | What | Shown by |
|---|---|---|
| `known_hosts`, hashed names | A salt or hash of 28 characters without padding is 21 bytes and went into a buffer of 20: a panic, or without safety checks a byte past the end. The line has to be in the user's own file. | `tools/attack/files.py`; test "a hashed name whose salt or hash is a byte too long" |
| `Transport`, before the login | Anybody could make 4 MiB of answers wait for each connection, by asking and not reading. It is 128 KiB now until the user is known. | `tools/attack/idle.py`; test "a peer that does not read its answers" |
| `zssh`, `zscp`, `zsftp`: keyboard-interactive | A server's question looked like one of the program's own, such as for the passphrase of a key. It begins with `(user@host)` now, as with OpenSSH. | reading; `interop.py`, `asyncssh_interactive` |
| `text` | Some characters without ink were shown as they are, so that two names could look the same. | reading; test "text for a terminal" |
| `channels` | A request that the caller left without an answer ended the program at the next one, by an assertion. It is refused now. Our own programs always answer. | `zig-ssh-attack served`; test "sessions" |

Each has a mutation in `tools/mutations.json`.

## Run

The attacks are in `tools/attack`; `zig build attack` builds the two that are in Zig, always with safety checks.

| Attack | How much | Result |
|---|---|---|
| `zig-ssh-attack mitm`: packets dropped, repeated, swapped, made up and damaged between two of our ends | 2,688,817 connections, 16 processors for 10 minutes | nothing; no loss unnoticed (CVE-2023-48795) |
| `zig-ssh-attack peer`: a peer with the right keys sends any message while keys change | 2,382,309 | nothing |
| `zig-ssh-attack login`: a client sends login and channel messages in any order | 2,235,139, of which 1,035,081 logged in | nobody without a proof; at most 5 MiB |
| `zig-ssh-attack served`: a server does so to our client | 1,712,352, of which 163,706 logged in | the assertion above; after it nothing |
| `matrix.sh`: every message in every state, both ciphers, against OpenSSH 10.2p1 | 14 states, 52 types | see below |
| `sftpdiff.py`: the same requests to `zsftp-server` and OpenSSH's, replies and files compared | 286,810 requests | no end of the program; see below |
| `evil.py`: `zscp` and `zsftp` against a server that lies about names, sizes, kinds and lists | 26,195 | nothing outside of the target, no links, no special modes, no escapes shown, no hanging |
| `files.py`: `known_hosts` and key files, damaged and made up, against ssh-keygen | 54,006 names, 18,002 keys | the first finding; after it, see below |
| `idle.py`: asks before the login and never reads | | memory grew by 2.2 MiB before; now the connection ends |
| `others.sh`: dropbear (30af077) both ways, paramiko 5.1.0 to our server | | work |
| `tools/interop.py`: OpenSSH 10.2p1, asyncssh 2.25.0 | 21 tests | pass |
| `tools/mutate.py` | 136 mutations | all red |

`zig-lens --strict` has no gating finding.

## Where it differs from OpenSSH

- **States.** Once keys are in use, we take IGNORE, DEBUG, UNIMPLEMENTED and PONG messages whose contents are cut short, and answer the types 0 and 255 with UNIMPLEMENTED; OpenSSH closes. Everywhere else where the two differ, we are the stricter.
- **Without strict key exchange** a peer gets AES-GCM only, never ChaCha20-Poly1305. IGNORE, DEBUG and UNIMPLEMENTED may then come during the first exchange, as RFC 4253 allows; anything else that does not belong there ends it.
- **SFTP.** `open` of a directory fails; so does `realpath` of a file with a slash after it. A `setstat` whose size cannot be set changes nothing else, where OpenSSH goes on with the mode. `rename` onto a link that leads nowhere fails, where OpenSSH replaces it. The handle of a closed file stays invalid when its place is used again.
- **Key files** whose public key does not belong to the secret one are refused; `ssh-keygen -y` takes them. A comment with a NUL is taken; ssh-keygen refuses it.

## For whoever builds a server on it

- A user name is any bytes, up to 255 of them, NUL and escapes included; so are commands, `TERM` and the environment. `text.shown` makes them fit for a log.
- Whether a second shell or command on one channel is allowed is for the caller to say.
- A request is to be answered with `reply` before the next call of `next`; one without an answer is refused when the next request comes.
- Time is the caller's: an end to connections that do not log in or do not finish an exchange of keys, late answers to wrong passwords, and a limit on connections at a time.

## Not looked at

- Constant time, by measuring; what the compiler leaves in registers and on the stack.
- The insides of `std.crypto` and of `programs/zig-quantum-encryption`.
- The test suites of OpenSSH, asyncssh and dropbear: only the programs were run against ours.
- macOS, aarch64, builds without a libc, and Zigix.
- Races of `zsftp-server` with other programs that change the same files. It keeps nobody inside a directory: like OpenSSH's, it does what its user may do.
- IGNORE messages alone do not bring new keys about after 1 GiB. The end after 2^32 - 1 packets holds for them too.
