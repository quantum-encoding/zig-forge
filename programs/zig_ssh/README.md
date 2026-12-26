# zig_ssh

SSH 2 (RFC 4251 to 4254) in pure Zig, client and server, with SFTP version 3, as a core without I/O; and the programs `zssh`, `zscp`, `zsftp` and `zsftp-server`.

## What it does

- **Key exchange:** mlkem768x25519-sha256 (draft-ietf-sshm-mlkem-hybrid-kex) and curve25519-sha256 (RFC 8731), also under its older name. ML-KEM-768 is the forge's own (`programs/zig-quantum-encryption`); everything else comes from `std.crypto`.
- **Host keys:** ssh-ed25519 (RFC 8709). The key may be elsewhere: its holder is given the hash to sign, or the whole exchange, to make the hash itself.
- **Ciphers:** chacha20-poly1305@openssh.com and aes256-gcm@openssh.com. AES comes first where the processor has instructions for it.
- **Strict key exchange**, under its standard and its OpenSSH name. A peer without it can only have AES-GCM: `error.StrictKexRequired`.
- **New keys** after 1 GiB or 2^31 packets in either direction, or when the caller asks (`rekey`). Messages sent meanwhile wait.
- **Logging in** (`client`): publickey with Ed25519, password, and keyboard-interactive (RFC 4256). The signature may come from elsewhere, such as an agent.
- **Letting in** (`server`): publickey with Ed25519, and password. The caller says who may; the signature is checked before it is asked. A yes to a key that was only offered logs nobody in. Refusals (6) and requests (30) are limited.
- **Sessions** (`channels`): a pty, environment, shell, command or subsystem, window sizes, signals, exit status, flow control.
- **Files:** OpenSSH private keys (`key_file`), read and written, with aes256-ctr or aes256-gcm under a passphrase; `known_hosts` with patterns, exceptions, hashed names, ports and `@revoked`.
- **SFTP** (`sftp`): the messages of version 3 for both sides, and OpenSSH's posix-rename, hardlink, fsync, lsetstat and limits.
- **Agent** (`agent`): the keys an agent has, and signatures from it.
- `text` makes what the other side says fit for a terminal.
- EXT_INFO (RFC 8308) with `server-sig-algs`, and OpenSSH's ping.

The core does no I/O, reads no clock and makes no randomness. The caller passes an allocator and `Entropy`. `zig build test` also generates code for freestanding x86_64 and aarch64. `system.zig` has randomness, a clock and descriptor I/O for programs with an operating system.

## zssh

```
zssh [options] [user@]host [command...]
```

`zssh --help` lists the options. It reads no configuration file. Without `-i` it tries the keys of the agent and `~/.ssh/id_ed25519`.

**Host keys.** An unknown host's key is shown and needs a typed `yes`, or `--accept-new`. A host whose key has changed is refused, with both fingerprints and the line of `known_hosts`; no option changes that. So is a revoked key.

**Text from the server** that comes before the session (banner, questions, reasons) is shown with its control characters as `\xNN`. The output of the session itself goes to the terminal as it is, as with any terminal client.

The exit status is the command's, or 255.

## zscp and zsftp

```
zscp [options] [user@]host:path... path
zscp [options] path... [user@]host:path
zsftp [options] [user@]host
```

Both take the options of `zssh` for the host, the keys and the host key. `zscp -r` copies directories, `-c` keeps times and permissions; `zscp` always speaks SFTP, never the old protocol of rcp. `zsftp --help` lists its commands; `zsftp -b` reads them from a pipe and stops at the first that fails.

A server that sends a path, `..` or an empty name as the name of a file ends the copy: nothing is written outside of the target. Links are followed, up to 64 directories deep. Set-user-id, set-group-id and sticky bits are not copied.

## zsftp-server

The server's end, on stdin and stdout, to be started by an SSH server as the subsystem `sftp`, after it has become the user:

```
Subsystem sftp /path/to/zsftp-server
```

It can do what that user can, and confines nobody to a directory. At most 64 files are open at once.

## A server

`tools/serve.zig` is a small one, for the tests: it starts no programs. [docs/zsshd.md](docs/zsshd.md) plans the change of Zigix's zsshd to this library. A server has to keep time itself: end a connection that is not logged in after a while, and answer wrong passwords late.

## What it does not do

- As a server: no keyboard-interactive, no login that needs two methods, no environment from the client unless the caller takes it.
- No copy between two other machines, no resuming, no limit on speed. `zsftp` has no history and no completion.
- SFTP: no version but 3; no copy-data, statvfs, expand-path, home-directory or users-groups-by-id.
- No forwarding: not of ports, sockets, X11 or the agent. A server that opens a channel is refused.
- No changing of a password that the server calls expired.
- `known_hosts`: `@cert-authority` lines are ignored. A host known only by RSA or ECDSA keys counts as unknown, and `zssh` says so.
- Key files: Ed25519 only, one key in a file, and at most 4096 rounds of bcrypt.
- No older algorithms: no RSA, DSA or ECDSA keys, no NIST curves, no finite-field Diffie-Hellman, no CBC, CTR or separate MACs. A server that has only those gets `error.NoCommonAlgorithm`. The three MAC names it sends are for peers that insist on a common one; they are never used.
- No compression, no certificates, no security keys (`sk-`).
- No packet longer than 35000 bytes, the least that RFC 4253 asks for.
- A peer cannot change keys before the user is authenticated, nor make more than 128 KiB of output wait.
- **Audited** by a second Claude session, not by a person: [AUDIT.md](AUDIT.md) says what was tried and what was not. Constant time is inherited from `std.crypto` and the ML-KEM library, and has not been measured here. Secrets are wiped from the structures that hold them; copies the compiler leaves in registers or on the stack are not.

## Use

```zig
var t: ssh.Transport = try .init(gpa, .client, .{ .entropy = ssh.system.entropy });
defer t.deinit();
while (true) {
    while (try t.next()) |event| switch (event) {
        // The server holds this key. Whether it is the right one is yours to say: until
        // `acceptHostKey`, nothing more is sent or read.
        .host_key => |key| if (known(key)) try t.acceptHostKey() else return error.UnknownHost,
        .ready => {}, // `t.send` works from here on
        .message => |payload| {}, // of the layers above; valid until the next call
        .disconnect => return,
    };
    try writeAll(fd, t.pendingOutput());
    t.sent(t.pendingOutput().len);
    const n = try read(fd, t.recvBuffer());
    if (n == 0) return error.Closed;
    t.received(n);
}
```

After an error from `next`, `pendingOutput` holds the goodbye that tells the peer why.

## Tests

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

`tools/attack` has longer attacks: fuzzers for the transport and both sides of the login (`zig build attack`), every message in every state against OpenSSH, the same requests to two SFTP servers, damaged files against ssh-keygen, and an SFTP server that lies. [AUDIT.md](AUDIT.md) has their results.

`tools/record.sh` makes new recordings from an OpenSSH you name; a change to what we offer needs that. `tools/mutate.py` breaks the source one check at a time: see [MUTATIONS.md](MUTATIONS.md). Sources of the test data are in [testdata/README.md](testdata/README.md).
