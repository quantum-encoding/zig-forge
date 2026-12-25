# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the unit suite, and records which
tests turned red. A mutation that does not compile counts as an error, not as caught.

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>
```

Recorded 25 Dec 2026 with the forge's Zig 0.17.0: 65 mutations, 65 red, none survived.

The first run had four survivors. Each was a gap in the tests, and got a test:

- `previous-dropped`: nothing sent a late packet *towards the initiator* across a rekey.
- `forged-response`: no forged response had a valid mac1 and was followed by the real one.
- `rekey-timeout`: nothing sent several packets within the 5 seconds between initiations.
- `window-clear`: the kernel's replay table does not notice blocks left uncleared after a jump.

The Linux layer (`src/linux/`) has no mutations; `tools/interop.py` covers it live.

| mutation | file | result | tests red |
|---|---|---|---|
| `prologue`: the prologue names another protocol | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `mac1-off`: mac1 is not checked | `src/device.zig` | red | 3: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised) |
| `cookie-off`: no cookie is asked for under load | `src/device.zig` | red | 3: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one; device: a source with a cookie still gets only 5 handshakes in a burst; network: under load a cookie is demanded, then honoured, and the source rate limited |
| `limiter-off`: sources with a cookie are not rate limited | `src/device.zig` | red | 1: device: a source with a cookie still gets only 5 handshakes in a burst |
| `load-never-ends`: being under load never ends | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `timestamp-replay`: an initiation may repeat the last timestamp | `src/device.zig` | red | 1: network: replayed, stale and too frequent initiations are refused |
| `initiation-flood`: initiations may follow each other at any rate | `src/device.zig` | red | 1: network: replayed, stale and too frequent initiations are refused |
| `timestamp-rises`: our timestamps follow a clock that goes back | `src/device.zig` | red | 1: network: initiation timestamps rise even when the wall clock goes back |
| `psk`: the responder ignores the preshared key | `src/device.zig` | red | 20: device: the message counter stops at the limit; fuzz: datagrams; hostile: every single-bit change of every genuine message is refused and changes nothing; and 17 more |
| `next-promoted-late`: the responder's new session never becomes current | `src/device.zig` | red | 10: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: an expired session neither sends nor receives; and 7 more |
| `next-sends-early`: the responder uses its new session before it is confirmed | `src/device.zig` | red | 3: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: packets reordered across a rekey still arrive |
| `previous-dropped`: the old session is dropped at once on a rekey | `src/device.zig` | red | 1: network: packets reordered across a rekey still arrive |
| `forged-response`: a refused response abandons the handshake | `src/device.zig` | red | 1: hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised) |
| `replay-off`: the replay window is not consulted | `src/device.zig` | red | 1: network: roaming follows authenticated packets only |
| `replay-before-auth`: a forged counter marks the window | `src/device.zig` | red | 19: device: the message counter stops at the limit; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); and 16 more |
| `expired-receive`: an expired session still receives | `src/device.zig` | red | 1: network: an expired session neither sends nor receives |
| `expired-send`: an expired session still sends | `src/device.zig` | red | 2: network: an expired session neither sends nor receives; network: initiation timestamps rise even when the wall clock goes back |
| `counter-limit`: the message counter has no limit | `src/device.zig` | red | 1: device: the message counter stops at the limit |
| `roam-before-auth`: the endpoint moves before the packet is authenticated | `src/device.zig` | red | 3: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: roaming follows authenticated packets only |
| `no-roaming`: the endpoint never moves on data | `src/device.zig` | red | 1: network: roaming follows authenticated packets only |
| `source-check-off`: the inner source address is not checked | `src/device.zig` | red | 1: network: a packet with a source outside the peer's allowed IPs is dropped |
| `padding-kept`: padding is delivered with the packet | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `padding-dirty`: padding is not zeroed | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `counter-reuse`: the send counter does not advance | `src/device.zig` | red | 8: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: a packet with a source outside the peer's allowed IPs is dropped; and 5 more |
| `rekey-time`: sessions are not renewed by age | `src/device.zig` | red | 5: fuzz: datagrams; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); and 2 more |
| `rekey-both`: the responder renews as well | `src/device.zig` | red | 1: network: an initiator that only receives renews before the session would expire |
| `rekey-messages`: sessions are not renewed by use | `src/device.zig` | red | 1: device: the message counter stops at the limit |
| `last-minute`: a receiving initiator does not renew | `src/device.zig` | red | 1: network: an initiator that only receives renews before the session would expire |
| `rekey-timeout`: initiations are not spaced | `src/device.zig` | red | 1: network: however much is sent, at most one initiation leaves in 5 s |
| `give-up`: retrying stops one attempt early | `src/device.zig` | red | 1: network: unanswered initiations repeat every 5 s, stop after 90 s, and start again with new traffic |
| `give-up-staged`: giving up keeps the queued packets | `src/device.zig` | red | 1: network: unanswered initiations repeat every 5 s, stop after 90 s, and start again with new traffic |
| `keepalive-passive`: received data is never acknowledged by a keepalive | `src/device.zig` | red | 2: network: a keepalive answers received data after 10 s of silence, once; network: keys are erased 540 s after the last handshake |
| `keepalive-ping-pong`: keepalives are answered too | `src/device.zig` | red | 3: network: a keepalive answers received data after 10 s of silence, once; network: keys are erased 540 s after the last handshake; network: persistent keepalive brings the tunnel up by itself and holds it |
| `dead-peer`: silence after data is not noticed | `src/device.zig` | red | 1: network: data unanswered for 15 s starts a new handshake |
| `zero-keys`: old keys are kept | `src/device.zig` | red | 1: network: keys are erased 540 s after the last handshake |
| `zero-keys-wipe`: a dropped session's keys stay in memory | `src/device.zig` | red | 1: network: keys are erased 540 s after the last handshake |
| `persistent`: persistent keepalives stop after the first | `src/device.zig` | red | 1: network: persistent keepalive brings the tunnel up by itself and holds it |
| `staged-newest`: a full queue drops the newest packet | `src/device.zig` | red | 1: device: the oldest staged packet goes when the queue is full |
| `own-key`: the device may be its own peer | `src/device.zig` | red | 1: device: peers that could never work are refused, limits hold, removal leaves nothing |
| `remove-routes`: a removed peer keeps its routes | `src/device.zig` | red | 1: device: peers that could never work are refused, limits hold, removal leaves nothing |
| `outbox-bound`: the reply queue overwrites its last entry | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `reserved-bytes`: only the first type byte is read | `src/wire.zig` | red | 3: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); message parser: exact sizes, reserved bytes, unknown types |
| `padding-mtu`: padding may pass the MTU | `src/wire.zig` | red | 1: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte |
| `whitening`: timestamps carry full precision | `src/wire.zig` | red | 1: TAI64N timestamps: base, whitening and order |
| `cookie-port`: a cookie is not bound to the port | `src/wire.zig` | red | 1: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `cookie-label`: the cookie key uses the mac1 label | `src/cookie.zig` | red | 2: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time; wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte |
| `cookie-ad`: the cookie reply is not bound to the message | `src/cookie.zig` | red | 5: device: a source with a cookie still gets only 5 handshakes in a burst; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); and 2 more |
| `cookie-expiry`: a cookie secret never expires | `src/cookie.zig` | red | 1: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `cookie-reuse`: a cookie reply can be taken twice | `src/cookie.zig` | red | 1: device: a source with a cookie still gets only 5 handshakes in a burst |
| `mac2-body`: mac2 leaves out mac1 | `src/cookie.zig` | red | 3: device: a source with a cookie still gets only 5 handshakes in a burst; network: under load a cookie is demanded, then honoured, and the source rate limited; wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte |
| `window-size`: the window is one packet longer | `src/replay.zig` | red | 1: replay window: wireguard-go replay_test.go / kernel selftest/counter.c |
| `window-clear`: skipped blocks are not cleared | `src/replay.zig` | red | 1: replay window: a jump clears every block it skips, whatever was marked before |
| `trie-common`: a lookup does not compare the prefix | `src/allowed_ips.zig` | red | 4: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; and 1 more |
| `trie-best`: the shortest prefix wins | `src/allowed_ips.zig` | red | 3: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `trie-owner`: any peer may remove a prefix | `src/allowed_ips.zig` | red | 3: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `trie-leak`: joining nodes are left behind | `src/allowed_ips.zig` | red | 1: allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `limit-burst`: bursts of six are allowed | `src/ratelimit.zig` | red | 2: device: a source with a cookie still gets only 5 handshakes in a burst; rate limiter: wireguard-go ratelimiter_test.go |
| `limit-rate`: tokens come back at half the rate | `src/ratelimit.zig` | red | 1: rate limiter: wireguard-go ratelimiter_test.go |
| `config-post-up`: a setting zwg does not carry out is skipped | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-duplicate`: a second PrivateKey replaces the first | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-same-peer`: one key may name two peers | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-no-public-key`: a peer without a public key gets the zero key | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-number`: numbers may have signs and underscores | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-cidr`: a prefix may be longer than its address | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-leading-zero`: 10.0.0.01 is an address | `src/config.zig` | red | 1: config: what is wrong, and on which line |
