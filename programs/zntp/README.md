# zntp

An NTPv4 client core (RFC 5905, client mode only) as a pure Zig state machine: it builds requests, checks answers, picks the servers a majority agrees with, and says how to correct the clock.

The core does no I/O, reads no clock and allocates nothing; the caller supplies datagrams, a
raw monotonic clock and a random source. It compiles for x86_64 and aarch64 freestanding.

## What it does

- **Packets** (`packet.zig`): the 48-byte header, extension field framing (RFC 7822).
- **Eras** (`time.zig`): 32-bit NTP seconds are resolved against a fixed floor (a build-time
  date), not the local clock, so a machine that boots in 1970 reads times after February 2036
  correctly. Times are believed for 68 years after the floor; earlier ones are refused.
- **On-wire checks** (`client.zig`): requests carry only a random 64-bit transmit timestamp
  (draft-ietf-ntp-data-minimization), an answer must echo it, counts once, and must have
  consistent timestamps. A forged packet does not cancel the request it failed to match.
- **Kiss-o'-death**: DENY and RSTR stop the server for good, RATE lengthens its interval each
  time. Both must match the outstanding request.
- **Polling**: four samples two seconds apart, then every 64 to 1024 s by default; never faster
  than 16 s; a silent server is asked less and less often.
- **Filter and selection** (`filter.zig`, `select.zig`): RFC 5905 sections 10 and 11.2, up to 16
  servers. By default a strict majority of the *configured* servers must agree, so silencing
  honest servers does not hand the clock to the rest. Use at least four.
- **Discipline** (`discipline.zig`, `frequency.zig`): one step at boot, slewing afterwards, a
  bound of 1000 s on later changes, and a per-server estimate of the oscillator's error.

## Not supported

- Server, symmetric, broadcast and manycast modes; NTPv3 and older; interleaved mode (RFC 9769).
- Symmetric-key MACs and Autokey. Without NTS, an attacker on the path can forge answers.
- Leap seconds are parsed but not announced to the system.
- NTS (RFC 8915) and a program that runs the core are not here yet.

## Tests

`zig build test` runs the vectors, the simulated networks (lying, silent, lossy and rate-limiting
servers, wrong and drifting clocks, the 2036 wrap), hostile input and the freestanding compile.
`zig build test --fuzz` fuzzes the answer path. Sources of the expected values are in
`ANCHORS.md`, the mutation tests in `MUTATIONS.md`.
