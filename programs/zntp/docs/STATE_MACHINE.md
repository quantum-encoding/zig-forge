# The state machine of zntp

- **Packets** (`packet.zig`): the 48-byte header, extension field framing (RFC 7822).
- **Eras** (`time.zig`): 32-bit NTP seconds are resolved against a fixed floor (a build-time
  date), not the local clock, so a machine that boots in 1970 reads times after February 2036
  correctly. Times are believed for 68 years after the floor; earlier ones are refused.
- **On-wire checks** (`client.zig`): requests carry only a random 64-bit transmit timestamp
  (draft-ietf-ntp-data-minimization), an answer must echo it, counts once, and must have
  consistent timestamps. A forged packet does not cancel the request it failed to match.
- **Kiss-o'-death**: DENY and RSTR stop the server for good, RATE lengthens its interval each
  time. Both must match the outstanding request. From an NTS server a kiss without protection counts
  only if no protected answer comes to the same request; then zntp gets new keys (NTSN, DENY, RSTR)
  or asks less often (RATE).
- **Polling**: four samples 2.1 seconds apart, then every 64 to 1024 s by default; never faster
  than 16 s; a silent server is asked less and less often.
- **Filter and selection** (`filter.zig`, `select.zig`): RFC 5905 sections 10 and 11.2, up to 16
  servers. By default a strict majority of the *configured* servers must agree, so silencing
  honest servers does not hand the clock to the rest. Use at least four. Two names with the same
  address and port have one vote; a machine that answers at several addresses has several. By the
  RFC's midpoint rule servers whose paths are much longer one way than the other may find no majority.
- **The first correction** comes after four samples, when the error bound is still about 1 s. Wrong
  servers within that bound can shift it by as much; the rest is slewed away within the hour.
- **Rough correction** (`Client.correction`): where the raw clock itself is unsteady, as when an
  emulator drops timer ticks, samples contradict each other and no precise estimate exists. If a
  majority still agree within bounds that allow for it, and the clock is wrong by ten times those
  bounds, it is stepped roughly at once and corrected again when a good estimate comes.
- **Discipline** (`discipline.zig`, `frequency.zig`): when to step, slew or refuse, and an
  estimate of the oscillator's error per server. The clock follows these only as far as more servers
  agree than may be wrong.
- **NTS** (`nts.zig`): key establishment request and response, exporter inputs, retry intervals;
  packets with unique identifier, cookies (never sent twice), placeholders and
  AEAD_AES_SIV_CMAC_256 from `std.crypto`. Cookies are not kept on disk.
