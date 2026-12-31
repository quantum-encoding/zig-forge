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

## Tests and details

`zig build test` runs the tests.

- [The state machine](docs/STATE_MACHINE.md)
- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

## Not supported

- Server, symmetric, broadcast and manycast modes; NTPv3 and older; interleaved mode (RFC 9769).
- Symmetric-key MACs and Autokey. Without NTS, an attacker on the path can forge answers.
- Leap seconds are parsed but not announced to the system.
- NTS server mode, other AEADs, and keeping cookies between runs.
- A user of its own: the default uid 65534 may be shared with other programs, so set `userid`.
- Setting the clock on macOS. Kernel receive timestamps. Noticing a suspend: restart zntp.
