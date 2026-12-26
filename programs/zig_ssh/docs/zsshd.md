# zsshd on zig_ssh

A plan for replacing the protocol code of Zigix's zsshd (`zigix-os/userspace/zsshd`: `ssh.zig` and `crypto.zig`) with `zig_ssh.Server`. What zsshd does with accounts, host keys, terminals and shells stays its own.

## What goes and what stays

| zsshd | Afterwards |
|---|---|
| `ssh.zig`: version, packets, key exchange, service request, login messages, channel messages | `zig_ssh.Server` |
| `crypto.zig` | `std.crypto`, through zig_ssh |
| `loadHostKey`, `readSeed`, `makeSeed` | Stay. The seed file is what `keys.PrivateKey.fromSeed` takes, so the host key does not change |
| `auth.checkPassword`, `isRoot`, `validName`, `fail_delay_ms`, `startSession` | Stay, called on `Event.login` |
| `openPty`, `spawnOnPty`, pipes | Stay, called on `Event.channel.request` |
| Two relay processes for each session | One loop with `ppoll` |

The two relay processes have to go: the state of the ciphers and of the windows is in one `Server`, and two processes cannot share it.

## The loop

One process for each connection, as today. It owns the socket, the pty master or the pipes, and the `Server`.

```
until the connection ends:
    for each event of server.next():
        login      -> auth; server.answer(yes or no)
        opened     -> note the channel
        pty-req    -> openPty; reply
        shell      -> spawn; reply
        exec       -> spawn the login shell with -c and the command; reply
        subsystem  -> "sftp": spawn zsftp-server, over pipes; reply. Refuse others
        window_change -> TIOCSWINSZ on the master
        data       -> write to the master; consumed() for as much as it took
        eof        -> close the shell's stdin, if that is a pipe
        closed     -> close the master
    write the shell's output with channels.write, as much as it takes
    if the shell has ended and its output is written: exit_status, close
    ppoll: the socket (in; out if pendingOutput), the master (in, only while
           channels.write takes everything; out while input waits)
```

Rules the loop must keep:

- **A time limit on logging in.** `Server` has no clock. End the process if it is not `open` after two minutes, by the timeout of `ppoll` and the monotonic clock.
- **The answer to a wrong password comes late**, after `fail_delay_ms`, the same for every reason, as today.
- **Root and passwords:** the refusal of root stays with the caller. So does the check of the name, which is any bytes up to 255.
- **An accepted `key_offer` is no login.** Only `key` and `password` are, and only `Event.open` says that the user is in. Start nothing before it.
- **Public keys** need a place for the authorised ones, which Zigix does not have yet. Until then `public_keys = false`, `passwords = true`.
- **Nothing written to a pty blocks.** Keep what the master does not take and call `consumed` late: the client's window closes by itself.

## Size

`Transport` allocates two receive buffers' worth, 70 KiB, and its output as needed, up to 4 MiB (`max_output`), and to 128 KiB before the login. zsshd has no allocator today; a `FixedBufferAllocator` over 1 MiB with `max_output = 512 << 10` should be enough for one session at a time (`max_sessions = 1`), as output stops at 256 KiB (`channels.write`). To be measured on Zigix.

`Entropy` is `auth.randomBytes`, which must not fail once `randomReady` has said yes: the function that zig_ssh gets ends the process if it does.

## Steps

1. Let zsshd's `build.zig` take `zig_ssh` from the forge, as zntp and zcomp do (`-Dforge`). The core compiles for freestanding x86_64 and aarch64; `zig build test` checks that.
2. Replace `handleConnection` by the loop, passwords only, one session, pty and pipes. Delete `ssh.zig` and `crypto.zig`.
3. Test in QEMU with OpenSSH's `ssh` and with `zssh`: a password, a wrong one, root, a terminal and its size, `exec` with its exit status, 100 MiB each way, `RekeyLimit=1M`, and a connection that says nothing.
4. The same on C4A and C4D.
5. Authorised keys. Then the subsystem `sftp` with `zsftp-server`, which `zscp`, `zsftp` and OpenSSH's scp and sftp use.

Clients need Ed25519 host keys and either strict key exchange or AES-GCM: OpenSSH from 9.6 on, or an older one with `aes256-gcm@openssh.com`.
