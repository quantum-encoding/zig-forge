# How zig_ssh is tested

`zig build test` runs, each as a program of its own:

- `anchors`: RFC 4251's examples, the worked example of draft-ietf-sshm-chacha20-poly1305, X25519 points of small order, OpenSSH's test keys.
- `recordings`: what OpenSSH 10.6p2 sent, as server and as client, with both key exchanges and both ciphers, played back to us; and the same with changed bits.
- `transport`, `hostile`: both ends against each other, and peers that break one rule at a time.
- `files`: OpenSSH's own test keys, `known_hosts` and pattern tests, and a key from ssh-keygen with aes256-gcm.
- `login`: the client against a server written message by message, and arbitrary messages in each state.
- `server`: the same for the server.
- `sftp`: an exchange between OpenSSH's sftp and sftp-server, read and written again byte for byte, cut and damaged.
- `cli`: small parts of the programs.
- `fuzz`: damaged recordings, and arbitrary messages under the right keys.

`tools/interop.py` runs `zssh`, `zscp` and `zsftp` against OpenSSH's sshd, sftp-server and ssh-agent and against asyncssh, OpenSSH's ssh and asyncssh against `tools/serve.zig`, and OpenSSH's sftp against `zsftp-server`, on 127.0.0.1 with keys made for the run. It is not part of `zig build test`.

The same runs have been made with the programs built without a libc (x86_64-linux-none) and with those for macOS against its own OpenSSH, there without asyncssh. Nothing has been run on Zigix yet.

`tools/attack` has longer attacks: fuzzers for the transport and both sides of the login (`zig build attack`), every message in every state against OpenSSH, the same requests to two SFTP servers, damaged files against ssh-keygen, and an SFTP server that lies. [AUDIT.md](../AUDIT.md) has their results.

`tools/record.sh` makes new recordings from an OpenSSH you name; a change to what we offer needs that. `tools/mutate.py` breaks the source one check at a time: see [MUTATIONS.md](../MUTATIONS.md). Sources of the test data are in [testdata/README.md](../testdata/README.md).
