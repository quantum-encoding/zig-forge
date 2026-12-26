# zntp

An NTPv4 client (RFC 5905, client mode only) in pure Zig: a program that sets a Linux or Zigix clock at boot and keeps it right, and the state machine it is built on.

The state machine (`src/root.zig`) does no I/O, reads no clock and allocates nothing; the caller
supplies datagrams, a raw monotonic clock and a random source. It compiles for x86_64 and aarch64
freestanding.

## The program

```sh
zntp query     # show how wrong the clock is; needs no rights, changes nothing (also on macOS)
zntp once      # correct the clock and exit
zntp daemon    # correct the clock, then keep it right
```

It reads `/etc/zntp.conf` if there is one; `zntp.conf.example` lists every setting. Without
servers in it, five public ones of different operators are used: Cloudflare, Netnod, PTB, NPL
and NICT.

`once` and `daemon` start as root and split in two. The network process gives up root (uid 65534,
no capabilities) before it sends anything. The clock process has no sockets; it accepts four
requests over a pipe (step, slew, set frequency, save drift) and checks each: one step of any size to a
time after the floor, unless the clock was right enough to be slewed; then no slew beyond `maxchange`
(1000 s), and steps that together move the clock no further than that in an hour. An offset over 128 ms is stepped
at start; everything later is slewed by the kernel at up to 500 ppm. If the servers later agree on
a change beyond `maxchange`, the clock is left alone and a line is logged; restart zntp to accept it.

A program can be held up for seconds between two system calls. So the wall clock is read between two
readings of the raw one, which bound the error (`clock.zig`), and a clock that was set is read back and set again if
it is off. If no reading is good to 50 ms, nothing is corrected until the next answer.

Where the kernel has no `adjtimex` (Zigix today), the clock cannot be slewed: it is stepped
whenever it is more than 128 ms wrong.

## The state machine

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

## Authenticated time

A server marked `nts` in the configuration (RFC 8915) is asked with Network Time Security or not
at all. The program gets its keys over TLS 1.3 from `../zig_tls` (`src/ke.zig`): the server's
certificate must chain to the system's roots, or to those in `trustedcerts`, and be for the
configured name. When the server says it no longer knows the keys, or eight requests go
unanswered, new ones are established.

```
server time.cloudflare.com nts
server nts.example.net nts ntsport 4460
```

- Certificates are checked against the clock being corrected. Before the build date it is
  certainly wrong and that date is used instead; a machine that boots further off than its
  servers' certificates reach gets no time from them until other servers have set the clock.
  There is no option to skip the check.
- Key establishment takes up to 5 s per server and nothing else happens meanwhile, except that no
  answer is outstanding then.
- The certificates are read once, at start.

## Not supported

- Server, symmetric, broadcast and manycast modes; NTPv3 and older; interleaved mode (RFC 9769).
- Symmetric-key MACs and Autokey. Without NTS, an attacker on the path can forge answers.
- Leap seconds are parsed but not announced to the system.
- NTS server mode, other AEADs, and keeping cookies between runs.
- A user of its own: the default uid 65534 may be shared with other programs, so set `userid`.
- Setting the clock on macOS. Kernel receive timestamps. Noticing a suspend: restart zntp.

## Tests

`zig build test` (78 tests, all passing on 26 December 2026) runs the vectors, key establishment against `zig_tls`'s server in the same process, the simulated networks (lying, silent, lossy and rate-limiting
servers, wrong and drifting clocks, the 2036 wrap), hostile input and the freestanding compile.
`zig build suite --fuzz` fuzzes three paths: plain answers, key establishment answers and protected answers. Sources of the expected values are in
`ANCHORS.md`, the mutation tests in `MUTATIONS.md`.

Last fuzz run, 25 December 2026: 302,507 inputs over the three (`--fuzz=100K`), no crash.

`tools/chrony_nts_query.py` runs `zntp query` against a live chronyd 4.9 with NTS on loopback: 10 of
10 on 25 December 2026. chronyd's own copy of the session keys, opened from a cookie with the key
it dumps, equals what zntp exported; the time is authenticated; an untrusted certificate, a wrong
name or no key establishment gives no time; an answer changed on
its way counts for nothing; new keys follow when the server loses the old ones, also after an outage;
and no request goes out in the clear.

`tools/path_test.py` puts someone on the path between zntp and chronyd: ICMP errors and unprotected
kisses ahead of the real answers, and key establishment that names another configured server. 8 of 8.

`tools/fuzz_model.py` compares zntp's decisions with chronyd's (which sets of clocks have a majority,
and the time), with a second reading of RFC 8915 in Python, and with the truth in simulated networks
where a minority lies, vanishes or refuses. [AUDIT.md](AUDIT.md) has the numbers.

`tools/linux_vm.sh` with `tools/farm.py` runs the program as root on a real Linux kernel in a
throwaway VM whose clock starts in 2020, against three chronyd servers and one that is an hour
wrong. Run on 25 December 2026 (Alpine 3.25.1, aarch64): stepped from 2020 to the right second;
a 19.8 ms error slewed to 11.6 ms in about 16 s; the drift file's frequency in the kernel; the
network process with uid 65534 and no capabilities; both processes gone after one is killed. The same
on x86_64, where 19.6 ms became 11.4 ms.

On Zigix, zinit runs `zntp daemon`. Run on 25 December 2026 under QEMU, x86_64 and aarch64, with
the machine's clock at 2020 and the default servers: the service stepped the clock to the present,
and an HTTPS fetch of letsencrypt.org that failed before `zntp once` returned 200 after it.

The same day a loaded x86_64 guest whose timer lost ticks showed the clock staying at 2020 for as
long as it ran; the rough correction above is the answer to that. With it, and with every system
call traced to the serial port, nine starts in a row from 2020 were right after 7 to 22 s.

On 26 December 2026, in an x86_64 guest under KVM that was held up again and again for eight minutes, the version
before `clock.zig` stepped a right clock by 1.6 to 3.2 s, twice in one run, which left it 1.57 s behind, and three
times in the other. In one run of the present version the clock was stepped at the start only and stayed right to
0.01 s, and the log says that zntp was held up.
