# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the unit suite, and records which
tests turned red. A mutation that does not compile counts as an error, not as caught.

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>
```

Recorded 25 Dec 2026 with the forge's Zig 0.17.0: 114 mutations, 114 red, none survived.

The first run had four survivors. Each was a gap in the tests, and got a test:

- `previous-dropped`: nothing sent a late packet *towards the initiator* across a rekey.
- `forged-response`: no forged response had a valid mac1 and was followed by the real one.
- `rekey-timeout`: nothing sent several packets within the 5 seconds between initiations.
- `window-clear`: the kernel's replay table does not notice blocks left uncleared after a jump.

The audit of 25 Dec 2026 added 49 of these; most had survived the 42 tests there were then, and
23 tests were added for them. Not in the list, because no test can tell them apart:

- Leaving out the wipe of a replaced or completed handshake's keys: Zig 0.17.0 overwrites the whole
  payload when an optional becomes null, in all four build modes. The language does not promise
  that, so the wipes stay.
- The bound on a data counter in `device.zig`, which the replay window checks again.

The Linux layer (`src/linux/`) has no mutations; `tools/interop.py` covers it live.

| mutation | file | result | tests red |
|---|---|---|---|
| `prologue`: the prologue names another protocol | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `mac1-off`: mac1 is not checked | `src/device.zig` | red | 3: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised) |
| `cookie-off`: no cookie is asked for under load | `src/device.zig` | red | 3: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one; device: a source with a cookie still gets only 5 handshakes in a burst; network: under load a cookie is demanded, then honoured, and the source rate limited |
| `limiter-off`: sources with a cookie are not rate limited | `src/device.zig` | red | 1: device: a source with a cookie still gets only 5 handshakes in a burst |
| `load-never-ends`: being under load never ends | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `timestamp-replay`: an initiation may repeat the last timestamp | `src/device.zig` | red | 2: network: handshake messages move the endpoint, refused ones do not; network: replayed, stale and too frequent initiations are refused |
| `initiation-flood`: initiations may follow each other at any rate | `src/device.zig` | red | 1: network: replayed, stale and too frequent initiations are refused |
| `timestamp-rises`: our timestamps follow a clock that goes back | `src/device.zig` | red | 1: network: initiation timestamps rise even when the wall clock goes back |
| `psk`: the responder ignores the preshared key | `src/device.zig` | red | 37: device: a response counts only at the index of a handshake; device: a spent handshake, a replaced session and a removed peer leave no key behind; device: queued packets go before later ones, and packets over the MTU do not go; and 34 more |
| `next-promoted-late`: the responder's new session never becomes current | `src/device.zig` | red | 16: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: a peer without an endpoint that is contacted first does not start a handshake of its own; and 13 more |
| `next-sends-early`: the responder uses its new session before it is confirmed | `src/device.zig` | red | 8: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: a new initiation ends the responder's previous session; and 5 more |
| `previous-dropped`: the old session is dropped at once on a rekey | `src/device.zig` | red | 1: network: packets reordered across a rekey still arrive |
| `forged-response`: a refused response abandons the handshake | `src/device.zig` | red | 1: hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised) |
| `replay-off`: the replay window is not consulted | `src/device.zig` | red | 1: network: roaming follows authenticated packets only |
| `replay-before-auth`: a forged counter marks the window | `src/device.zig` | red | 30: device: queued packets go before later ones, and packets over the MTU do not go; device: the message counter stops at the limit; hostile: every single-bit change of every genuine message is refused and changes nothing; and 27 more |
| `expired-receive`: an expired session still receives | `src/device.zig` | red | 1: network: an expired session neither sends nor receives |
| `expired-send`: an expired session still sends | `src/device.zig` | red | 4: network: an expired session neither sends nor receives; network: erasing old sessions leaves a handshake under way alone; network: initiation timestamps rise even when the wall clock goes back; and 1 more |
| `counter-limit`: the message counter has no limit | `src/device.zig` | red | 1: device: the message counter stops at the limit |
| `roam-before-auth`: the endpoint moves before the packet is authenticated | `src/device.zig` | red | 3: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); network: roaming follows authenticated packets only |
| `no-roaming`: the endpoint never moves on data | `src/device.zig` | red | 1: network: roaming follows authenticated packets only |
| `source-check-off`: the inner source address is not checked | `src/device.zig` | red | 1: network: a packet with a source outside the peer's allowed IPs is dropped |
| `padding-kept`: padding is delivered with the packet | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `padding-dirty`: padding is not zeroed | `src/device.zig` | red | 2: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte; wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte |
| `counter-reuse`: the send counter does not advance | `src/device.zig` | red | 13: device: queued packets go before later ones, and packets over the MTU do not go; hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); and 10 more |
| `rekey-time`: sessions are not renewed by age | `src/device.zig` | red | 8: device: a response counts only at the index of a handshake; device: a spent handshake, a replaced session and a removed peer leave no key behind; fuzz: datagrams; and 5 more |
| `rekey-both`: the responder renews as well | `src/device.zig` | red | 3: network: an initiator that only receives renews before the session would expire; network: an initiator that only receives renews each session, not just the first; network: an unanswered handshake is forgotten after 90 s, though sessions the peer starts go on |
| `rekey-messages`: sessions are not renewed by use | `src/device.zig` | red | 1: device: the message counter stops at the limit |
| `last-minute`: a receiving initiator does not renew | `src/device.zig` | red | 2: network: an initiator that only receives renews before the session would expire; network: an initiator that only receives renews each session, not just the first |
| `rekey-timeout`: initiations are not spaced | `src/device.zig` | red | 2: network: a responder waits 5 s for its answer to be used before it initiates; network: however much is sent, at most one initiation leaves in 5 s |
| `give-up`: retrying stops one attempt early | `src/device.zig` | red | 2: network: after giving up, new traffic gets the full 20 attempts again, 5 to 5.334 s apart; network: unanswered initiations repeat every 5 s, stop after 90 s, and start again with new traffic |
| `give-up-staged`: giving up keeps the queued packets | `src/device.zig` | red | 1: network: unanswered initiations repeat every 5 s, stop after 90 s, and start again with new traffic |
| `keepalive-passive`: received data is never acknowledged by a keepalive | `src/device.zig` | red | 3: network: a keepalive answers received data after 10 s of silence, once; network: keys are erased 540 s after the last handshake; network: one keepalive answers all the data that arrived before it |
| `keepalive-ping-pong`: keepalives are answered too | `src/device.zig` | red | 6: network: a keepalive answers received data after 10 s of silence, once; network: a peer with a persistent keepalive connects as soon as it is given an endpoint; network: erasing old sessions leaves a handshake under way alone; and 3 more |
| `dead-peer`: silence after data is not noticed | `src/device.zig` | red | 1: network: data unanswered for 15 s starts a new handshake |
| `zero-keys`: old keys are kept | `src/device.zig` | red | 1: network: keys are erased 540 s after the last handshake |
| `zero-keys-wipe`: a dropped session's keys stay in memory | `src/device.zig` | red | 1: network: keys are erased 540 s after the last handshake |
| `persistent`: persistent keepalives stop after the first | `src/device.zig` | red | 3: network: a peer with a persistent keepalive connects as soon as it is given an endpoint; network: persistent keepalive brings the tunnel up by itself and holds it; network: timers need no memory |
| `staged-newest`: a full queue drops the newest packet | `src/device.zig` | red | 1: device: the oldest staged packet goes when the queue is full |
| `own-key`: the device may be its own peer | `src/device.zig` | red | 1: device: peers that could never work are refused, limits hold, removal leaves nothing |
| `remove-routes`: a removed peer keeps its routes | `src/device.zig` | red | 1: device: peers that could never work are refused, limits hold, removal leaves nothing |
| `outbox-bound`: the reply queue overwrites its last entry | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `reserved-bytes`: only the first type byte is read | `src/wire.zig` | red | 3: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised); message parser: exact sizes, reserved bytes, unknown types |
| `padding-mtu`: padding may pass the MTU | `src/wire.zig` | red | 1: wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte |
| `whitening`: timestamps carry full precision | `src/wire.zig` | red | 1: TAI64N timestamps: base, whitening and order |
| `cookie-port`: a cookie is not bound to the port | `src/wire.zig` | red | 1: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `cookie-label`: the cookie key uses the mac1 label | `src/cookie.zig` | red | 2: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time; wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte |
| `cookie-ad`: the cookie reply is not bound to the message | `src/cookie.zig` | red | 6: cookies: a sender stops using one, and a receiver changes its secret, after 120 s; device: a source with a cookie still gets only 5 handshakes in a burst; hostile: every single-bit change of every genuine message is refused and changes nothing; and 3 more |
| `cookie-expiry`: a cookie secret never expires | `src/cookie.zig` | red | 2: cookies: a sender stops using one, and a receiver changes its secret, after 120 s; wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `cookie-reuse`: a cookie reply can be taken twice | `src/cookie.zig` | red | 1: device: a source with a cookie still gets only 5 handshakes in a burst |
| `mac2-body`: mac2 leaves out mac1 | `src/cookie.zig` | red | 4: cookies: a sender stops using one, and a receiver changes its secret, after 120 s; device: a source with a cookie still gets only 5 handshakes in a burst; network: under load a cookie is demanded, then honoured, and the source rate limited; and 1 more |
| `window-size`: the window is one packet longer | `src/replay.zig` | red | 1: replay window: wireguard-go replay_test.go / kernel selftest/counter.c |
| `window-clear`: skipped blocks are not cleared | `src/replay.zig` | red | 1: replay window: a jump clears every block it skips, whatever was marked before |
| `trie-common`: a lookup does not compare the prefix | `src/allowed_ips.zig` | red | 4: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; and 1 more |
| `trie-best`: the shortest prefix wins | `src/allowed_ips.zig` | red | 3: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `trie-owner`: any peer may remove a prefix | `src/allowed_ips.zig` | red | 3: allowed IPs agree with a linear search over 2000 random inserts, removals and lookups; allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c; allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `trie-leak`: joining nodes are left behind | `src/allowed_ips.zig` | red | 1: allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c |
| `limit-burst`: bursts of six are allowed | `src/ratelimit.zig` | red | 3: device: a source with a cookie still gets only 5 handshakes in a burst; rate limiter: one slot is held until its source is silent for a second, and tokens stop at five; rate limiter: wireguard-go ratelimiter_test.go |
| `limit-rate`: tokens come back at half the rate | `src/ratelimit.zig` | red | 1: rate limiter: wireguard-go ratelimiter_test.go |
| `config-post-up`: a setting zwg does not carry out is skipped | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-duplicate`: a second PrivateKey replaces the first | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-same-peer`: one key may name two peers | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-no-public-key`: a peer without a public key gets the zero key | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-number`: numbers may have signs and underscores | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-cidr`: a prefix may be longer than its address | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `config-leading-zero`: 10.0.0.01 is an address | `src/config.zig` | red | 1: config: what is wrong, and on which line |
| `init-endpoint`: an initiation does not move the endpoint | `src/device.zig` | red | 2: network: a responder waits 5 s for its answer to be used before it initiates; network: handshake messages move the endpoint, refused ones do not |
| `resp-endpoint`: a response does not move the endpoint | `src/device.zig` | red | 1: network: handshake messages move the endpoint, refused ones do not |
| `resp-next-path`: a response forgets the session the peer started | `src/device.zig` | red | 1: network: when both renew at once, the newest two sessions stay and the old one goes |
| `resp-keep-current`: the session before a double renewal stays reachable | `src/device.zig` | red | 1: network: when both renew at once, the newest two sessions stay and the old one goes |
| `init-keep-previous`: an initiation leaves the previous session | `src/device.zig` | red | 1: network: a new initiation ends the responder's previous session |
| `index-kind`: any index will do for any message | `src/device.zig` | red | 1: device: a response counts only at the index of a handshake |
| `expire-off1`: a session lives through its last instant | `src/device.zig` | red | 1: network: an expired session neither sends nor receives |
| `lastminute-reset`: a receiving initiator renews only once | `src/device.zig` | red | 1: network: an initiator that only receives renews each session, not just the first |
| `retransmit-clear`: retries go on after the handshake | `src/device.zig` | red | 12: network: a keepalive answers received data after 10 s of silence, once; network: a peer with a persistent keepalive connects as soon as it is given an endpoint; network: a peer without an endpoint that is contacted first does not start a handshake of its own; and 9 more |
| `fresh-attempts`: new traffic does not get new attempts | `src/device.zig` | red | 1: network: after giving up, new traffic gets the full 20 attempts again, 5 to 5.334 s apart |
| `no-jitter`: retries have no jitter | `src/device.zig` | red | 2: device: a random index already in use is not given out again; network: after giving up, new traffic gets the full 20 attempts again, 5 to 5.334 s apart |
| `load-off1`: the load threshold is one lower | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `load-window`: the load count is never reset | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `load-before-mac1`: messages without a valid mac1 count as load | `src/device.zig` | red | 1: device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one |
| `index-collide`: an index in use is given out again | `src/device.zig` | red | 1: device: a random index already in use is not given out again |
| `remove-sessions`: a removed peer keeps its session indices | `src/device.zig` | red | 1: network: removing a peer in mid-session and mid-handshake frees its indices |
| `remove-pending`: a removed peer keeps its handshake index | `src/device.zig` | red | 1: network: removing a peer in mid-session and mid-handshake frees its indices |
| `destroy-wipe`: a removed peer's memory keeps its keys | `src/device.zig` | red | 1: device: a spent handshake, a replaced session and a removed peer leave no key behind |
| `too-big`: packets over the MTU are sent | `src/device.zig` | red | 1: device: queued packets go before later ones, and packets over the MTU do not go |
| `queue-jump`: a new packet overtakes the queue | `src/device.zig` | red | 1: device: queued packets go before later ones, and packets over the MTU do not go |
| `refresh-any`: a responder renews too | `src/device.zig` | red | 1: network: a responder does not renew a session because it is old |
| `resp-spacing`: a responder initiates right after answering | `src/device.zig` | red | 1: network: a responder waits 5 s for its answer to be used before it initiates |
| `recv-clears-dead`: received data does not show the peer alive | `src/device.zig` | red | 4: network: a peer without an endpoint that is contacted first does not start a handshake of its own; network: an unanswered handshake is forgotten after 90 s, though sessions the peer starts go on; network: keys are erased 540 s after the last handshake; and 1 more |
| `sent-clears-keepalive`: a keepalive follows data already sent | `src/device.zig` | red | 1: network: ten minutes of traffic lose nothing, and the initiator renews every 120 s |
| `empty-arms-dead`: a keepalive expects an answer | `src/device.zig` | red | 7: network: a keepalive answers received data after 10 s of silence, once; network: a peer with a persistent keepalive connects as soon as it is given an endpoint; network: a peer without an endpoint that is contacted first does not start a handshake of its own; and 4 more |
| `keepalive-off`: a persistent keepalive cannot be turned off | `src/device.zig` | red | 1: network: a peer with a persistent keepalive connects as soon as it is given an endpoint |
| `limit-peers`: one peer too many | `src/device.zig` | red | 1: device: peers that could never work are refused, limits hold, removal leaves nothing |
| `confirm-flush`: the responder's queue waits after confirmation | `src/device.zig` | red | 1: network: confirming a session flushes the responder's queue and ends its own attempts |
| `confirm-complete`: the responder never records completion | `src/device.zig` | red | 3: network: a peer without an endpoint that is contacted first does not start a handshake of its own; network: an unanswered handshake is forgotten after 90 s, though sessions the peer starts go on; network: confirming a session flushes the responder's queue and ends its own attempts |
| `cookie-session-index`: a cookie for a response is not found | `src/device.zig` | red | 1: network: under load a cookie is demanded, then honoured, and the source rate limited |
| `shorter-zero`: a new session does not postpone erasure | `src/device.zig` | red | 1: network: ten minutes of traffic lose nothing, and the initiator renews every 120 s |
| `mac1-half`: half of mac1 is compared | `src/cookie.zig` | red | 2: hostile: every single-bit change of every genuine message is refused and changes nothing; hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised) |
| `mac2-unset-secret`: a mac2 made with the zero secret is accepted | `src/cookie.zig` | red | 2: cookies: a sender stops using one, and a receiver changes its secret, after 120 s; wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `sender-cookie-age`: a sender uses a cookie for ever | `src/cookie.zig` | red | 1: cookies: a sender stops using one, and a receiver changes its secret, after 120 s |
| `cookie-secret-kept`: the cookie secret is never replaced | `src/cookie.zig` | red | 1: cookies: a sender stops using one, and a receiver changes its secret, after 120 s |
| `limit-v6-host`: IPv6 sources are counted by the wrong half | `src/ratelimit.zig` | red | 1: rate limiter: one slot is held until its source is silent for a second, and tokens stop at five |
| `limit-steal`: another source takes over a live slot | `src/ratelimit.zig` | red | 1: rate limiter: one slot is held until its source is silent for a second, and tokens stop at five |
| `limit-family`: IPv4 and IPv6 sources share tokens | `src/ratelimit.zig` | red | 1: rate limiter: one slot is held until its source is silent for a second, and tokens stop at five |
| `limit-cap`: tokens pile up beyond five | `src/ratelimit.zig` | red | 1: rate limiter: one slot is held until its source is silent for a second, and tokens stop at five |
| `inner-v4-short`: an inner IPv4 length under 20 is accepted | `src/wire.zig` | red | 1: inner packets: every wrong length is refused, padding is allowed |
| `inner-v4-long`: an inner IPv4 length may pass the packet | `src/wire.zig` | red | 2: inner packets: every wrong length is refused, padding is allowed; network: a packet that lies about its length is authenticated and still not delivered |
| `inner-v6-long`: an inner IPv6 length may pass the packet | `src/wire.zig` | red | 1: inner packets: every wrong length is refused, padding is allowed |
| `cookie-v6-port`: an IPv6 cookie is not bound to the port | `src/wire.zig` | red | 1: wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time |
| `replay-size-less`: the window is one packet shorter | `src/replay.zig` | red | 2: replay window: a jump clears every block it skips, whatever was marked before; replay window: wireguard-go replay_test.go / kernel selftest/counter.c |
| `pending-expiry`: an unanswered handshake is kept | `src/device.zig` | red | 1: network: an unanswered handshake is forgotten after 90 s, though sessions the peer starts go on |
| `zero-keys-pending`: erasing old sessions ends a handshake under way | `src/device.zig` | red | 1: network: erasing old sessions leaves a handshake under way alone |
| `wait-for-address`: setting an endpoint starts nothing | `src/device.zig` | red | 1: network: a peer with a persistent keepalive connects as soon as it is given an endpoint |
| `wanted-after-complete`: a handshake wanted before one completed still follows it | `src/device.zig` | red | 1: network: a peer without an endpoint that is contacted first does not start a handshake of its own |
| `timer-memory`: the first keepalive allocates | `src/device.zig` | red | 1: network: timers need no memory |
