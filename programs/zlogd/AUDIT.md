# Audit of zlogd

25 December 2026, of commit 27b3283e, by someone who did not write it. The fixes named here are in
the commit that adds this file and in the one that gives users a log of their own. Zig 0.17.0 with
the forge's patch, Linux 6.1 x86_64; the numbers are of the version with two logs.

**Verdict: promote, for exactly this:** the zlog format as a library (write, recover, read, verify),
and `zlogd` and `zlog` on x86_64 Linux as a local syslog. Not promoted: Zigix, macOS and aarch64 as
platforms.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and each claim against the source; the examples and test commands were run |
| Anchors | RFC 5424, RFC 3164 and the kernel's dev-kmsg text fetched again: the checksums in `vectors/README.md` are right. So are those of the captured datagrams and `times.txt` |
| Source | all of it read: parsers against the two RFCs clause by clause, the writer for what each failed call leaves behind, the daemon for privileges, sockets, process numbers and bounds |
| Mutations | the author's 65 and 64 new ones: 129 of 129 red ([MUTATIONS.md](MUTATIONS.md)) |
| Hostile senders | `tools/fuzz_senders.py`: messages built from the grammar and then broken, against a second reading of the RFCs in Python; two runs of 15 minutes, 1,760,224 datagrams became the entries the RFCs ask for |
| Damaged files | `tools/fuzz_damage.py`: bytes, sectors, blocks and files damaged, moved or cut, against a second reader; zlogd then goes on with the log. Two runs of 15 minutes: 32,040 damaged logs, 1,984,755 undamaged entries read from them and kept |
| Full disk | the same tool on a small tmpfs, filled and freed at random: what zlogd says it lost is exactly what is missing. 15 minutes: full 2,810 times, 421,118 sent, 341,143 there, 79,975 reported lost |
| Two logs | `tools/fuzz_merge.py`: pairs of logs with up to five boots and wrong clocks, written by a program of its own; `zlog` prints them in the order they were made, whole, with `-n`, and with old files gone; two runs of 15 minutes, 194,773 pairs with 11,660,963 entries |
| Space | in the tests, in virtual time: 20 users that send without pause remove nothing of the system's; one user, or one with a range of 65536 uids, fills no more than its share a day, with messages of 10 bytes, 1000 bytes and 32 KiB |
| As root | `tools/root_test.py`, 19 checks: directories it must refuse, root given up, and units when process numbers are used again |
| Programs | `tools/live_test.py`, 52 checks; `tools/vm_test.py`, 30 power cuts, nothing synced was lost, and on Linux 7.3.9 a process with a unit's old number does not get its name, also with a descriptor attached to its message |

The fuzzers ran against ReleaseSafe programs. After the long runs only the receiving of descriptors
changed; all tests, mutations of that file and a short run of each fuzzer were repeated.

## What was fixed

Each has a test that failed before. Where the old code could not compile the test, putting the old
rule back as a mutation shows it.

- JSON output escapes control and reordering characters as text output does.
- A piece of a long line keeps the severity of its line and is not searched for one of its own.
- A socket has its mode from the start; nothing is done to its path afterwards.
- The system's entries and those of ordinary users are in two logs with limits of their own, and each
  user has a share of the second for a day. `zlog` reads both as one.
- A datagram has a unit's name only if it came from the registered process itself, where the kernel
  can tell (see the README).
- Losses are reported at most once a minute.
- A unit's name goes when its process ends, and stays while another connection for it is open.
- A claimed pid has at most 32 bytes. An address after the timestamp has at most eight groups.
- A log whose numbers are used up refuses entries instead of ending the program.
- `vectors/senders` was missing from the repository, so its tests could not be built from a clone.

## What was not checked

- Zigix, aarch64, macOS, Linux without `pidfd_open` (before 5.3), and file systems other than ext4 and tmpfs.
- Drives that lie about `fsync`.
- Text output leaves invisible characters that neither reorder nor control anything, such as U+00AD.
- Several weeks of running. The limits by the day were tested in virtual time.
