# How zntp is tested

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
where a minority lies, vanishes or refuses. [AUDIT.md](../AUDIT.md) has the numbers.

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
