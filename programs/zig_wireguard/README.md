# zig_wireguard

`zig_wireguard` is a userspace WireGuard: the whole protocol as a Zig module without I/O (both
sides of the handshake, transport data, cookies, timers, allowed IPs and roaming), a strict
reader for wg-quick style files, and `zwg`, a single-threaded Linux program that runs one
interface over a TUN device.

It has not had the forge's independent promotion audit. The core compiles freestanding: no OS
calls, no libc; the caller passes in the allocator, clocks, random source and datagrams. The
handshake is `../zig_noise`; every primitive is `std.crypto`'s.

```sh
zig build                 # zig-out/bin/zwg (Linux)
zig build test            # everything below except the live runs
zig build unit -Dllvm --fuzz=60K -Dtest-filter=datagrams                 # Zig's fuzzer
python3 -I tools/mutate.py <zig> <work-dir>                              # MUTATIONS.md
python3 -I tools/interop.py <zwg> <wg> <wireguard-go|-> [--soak]         # live, in namespaces
python3 -I tools/config_compare.py <zwg> <wg>                            # config files against wg
```

Built and tested with the forge's patched Zig 0.17.0 on x86_64 Linux only.

## zwg

```
zwg up wg0.conf          create interface wg0 and run it until SIGINT or SIGTERM
zwg check wg0.conf       say what is wrong with the file
zwg showconf wg0.conf    print it as `wg showconf` would (private keys included)
zwg genkey | zwg pubkey
```

`up` stays in the foreground and needs CAP_NET_ADMIN in its network namespace. The interface, its
addresses and its routes disappear when it stops. `SIGUSR1` prints each peer's state and the
counts of dropped packets by reason.

Settings: `PrivateKey`, `ListenPort`, `FwMark`, `Address`, `MTU`, `Table` (`auto` or `off`);
`PublicKey`, `PresharedKey`, `AllowedIPs`, `Endpoint` (numeric only), `PersistentKeepalive`.
With `Table = auto` each allowed IP gets a route in the main table. Anything else is an error
naming the line, because a `PostUp` that is skipped quietly may be somebody's firewall.

## The module

```zig
const wg = @import("zig_wireguard");
var device = try wg.Device.init(gpa, .{ .private_key = key, .random = random });
const peer = try device.addPeer(now, .{ .public_key = theirs, .endpoint = endpoint });
try device.addAllowedIp(peer, .{ .ip = .{ .v4 = .{ 10, 0, 0, 2 } }, .cidr = 32 });
```

Then call `receive` for each datagram, `send` for each packet, `tick` when `nextDeadline()` has
passed, and after each of these `pollTransmit` until it returns null. `src/linux/tunnel.zig` is a
complete example. Give `receive` an output buffer as large as the input one. `Now.mono` should
count time asleep (Linux: `CLOCK_BOOTTIME`), or keys outlive a suspend.

Bounds: peers, allowed IPs, staged packets per peer (128), queued handshake replies (64) and the
rate-limit table are all fixed or capped by `Options`. `tick` and `nextDeadline` visit every peer.

## Anchors

Run by `zig build test` (42 tests):

| what | source | result |
|---|---|---|
| 4 whole sessions recorded from wireguard-go, all secrets included, with and without PSK: initiation, response, 6 data messages and a cookie exchange each | `vectors/wireguard-go.json`, sha256 `0f7957ac03e716f6ebbb42d63163840dd0fd911aa451bc5e88c51ed510cdb688`, made by `tools/make_golden.sh` from [wireguard-go @ b3bc704e](https://git.zx2c4.com/wireguard-go/commit/?id=b3bc704ef0ee21a36298601a9e1e5ff90377ac52) | reproduced byte for byte as initiator and as responder |
| replay window table and 6 bulk tests | `replay/replay_test.go` there, from the kernel's selftest | all rows |
| allowed IPs, IPv4 and IPv6 | `device/allowedips_test.go` there, from the kernel's selftest | all rows but the ones that remove with a nil peer |
| handshake rate limiter | `ratelimiter/ratelimiter_test.go` there | 11 rows × 14 addresses |

Live, by `tools/interop.py`, in unprivileged namespaces. Run on 25 Dec 2026 with an optimised
`zwg`, Linux 7.3.10, wireguard-go b3bc704e and wireguard-tools ba8556ce:

| other side | checks passed |
|---|---|
| the kernel's WireGuard | 13 of 13 |
| wireguard-go | 13 of 13 |
| another `zwg` | 13 of 13 |

They cover: IPv4 and IPv6 outside and inside, with and without PSK, either side initiating, packet
sizes from 28 to 1420 bytes, 32 MiB of TCP each way with equal SHA-256, mismatched PSKs, roaming of
either side, a spoofed inner source, and a clean exit.

With `--soak`, against each of the three: 1000 pings over 200 seconds, across the rekey that
came 120 to 121 seconds after the first handshake, and none lost.

By `tools/config_compare.py`: 39 of 39 files are taken or refused as `wg setconf` does, with the
same meaning; 7 that `wg` takes are refused on purpose; of 3000 generated addresses, zwg took the
1281 inet_pton takes, with equal values, and refused all 600 it tried of the rest.

Not anchored outside: the timer behaviour (tested on a simulated network against the constants in
the whitepaper and wireguard-go) and being under load against a live peer (the cookie messages
themselves are in the recorded sessions).

Hostile input: a flipped bit in every byte of each kind of message, and 3000 random or damaged
datagrams (200,000 in an optimised build), must change no session, move no endpoint and deliver
nothing, after which the genuine messages must still work. Zig's fuzzer ran the datagram target
121,129 times without a failure, reaching 1101 distinct paths.

## Not supported

- macOS, Windows, and Zigix: only the Linux program exists; the core has no OS calls.
- The `wg` tool's control socket. A running `zwg` cannot be reconfigured.
- wg-quick's `DNS`, `PreUp`, `PostUp`, `PreDown`, `PostDown`, `SaveConfig` and numeric `Table`,
  host names as endpoints, and default routes with `Table = auto` (they need policy routing).
- Path MTU discovery, ICMP errors for packets without a route, and copying ECN or DSCP bits.
- Speed: one thread, one packet per system call, no offloads. The live runs moved 165 to 477
  Mbit/s on a busy machine, which is no benchmark.

## Differences from the reference implementations

- When both sides initiate at once, both handshakes complete; wireguard-go and the kernel drop one.
- A handshake from an unknown peer costs two Diffie-Hellman operations, not one, because the
  first message is read whole before the peer is looked up. It still needs a valid mac1.
- An initiation's timestamp always rises, even if the wall clock goes back while running.
- Under load the rate-limit table has a fixed 4096 slots. A source whose slot is held by another
  active one is refused until that one has been silent for a second.
