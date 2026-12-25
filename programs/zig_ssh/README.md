# zig_ssh

SSH 2 (RFC 4251 to 4254) in pure Zig, client and server, as a core without I/O. So far it has the transport layer; user authentication, channels and SFTP are not written yet.

## What it does

- **Key exchange:** mlkem768x25519-sha256 (draft-ietf-sshm-mlkem-hybrid-kex) and curve25519-sha256 (RFC 8731), also under its older name. ML-KEM-768 is the forge's own (`programs/zig-quantum-encryption`); everything else comes from `std.crypto`.
- **Host keys:** ssh-ed25519 (RFC 8709).
- **Ciphers:** chacha20-poly1305@openssh.com and aes256-gcm@openssh.com. AES comes first where the processor has instructions for it.
- **Strict key exchange**, under its standard and its OpenSSH name. A peer without it can only have AES-GCM: `error.StrictKexRequired`.
- **New keys** after 1 GiB or 2^31 packets in either direction, or when the caller asks (`rekey`). Messages sent meanwhile wait.
- EXT_INFO (RFC 8308) with `server-sig-algs`, and OpenSSH's ping.

The core does no I/O, reads no clock and makes no randomness. The caller passes an allocator and `Entropy`. `zig build test` also generates code for freestanding x86_64 and aarch64. `system.zig` has randomness, a clock and descriptor I/O for programs with an operating system.

## What it does not do

- No older algorithms: no RSA, DSA or ECDSA keys, no NIST curves, no finite-field Diffie-Hellman, no CBC, CTR or separate MACs. A server that has only those gets `error.NoCommonAlgorithm`. The three MAC names it sends are for peers that insist on a common one; they are never used.
- No compression, no certificates, no security keys (`sk-`).
- No packet longer than 35000 bytes, the least that RFC 4253 asks for.
- A peer cannot change keys before the user is authenticated.
- **Not audited.** Constant time is inherited from `std.crypto` and the ML-KEM library, and has not been measured here. Secrets are wiped from the structures that hold them; copies the compiler leaves in registers or on the stack are not.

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
- `fuzz`: damaged recordings, and arbitrary messages under the right keys.

`tools/record.sh` makes new recordings from an OpenSSH you name; a change to what we offer needs that. `tools/mutate.py` breaks the source one check at a time: see [MUTATIONS.md](MUTATIONS.md). Sources of the test data are in [testdata/README.md](testdata/README.md).
