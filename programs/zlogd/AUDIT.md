# Audit of zlogd

25 December 2026, of commit 27b3283e, by someone who did not write it. The fixes named here are in
the commit that adds this file. Zig 0.17.0 with the forge's patch, Linux 6.1 x86_64.

**Verdict: not yet.** The file format, its writer, reader and verifier, and the message parsers hold
up and nothing found in them is open. For the daemon as a whole work is open on how the space for the
log is shared between senders. Promote after that, for this scope: the zlog format (write, recover,
read, verify), and `zlogd`/`zlog` on x86_64 Linux as a local syslog.

## What was checked, and how

| | |
|---|---|
| README | the first sentence and each claim against the source; the examples and test commands were run |
| Anchors | RFC 5424, RFC 3164 and the kernel's dev-kmsg text fetched again: the checksums in `vectors/README.md` are right. So are those of the captured datagrams and `times.txt` |
| Source | all of it read: parsers against the two RFCs clause by clause, the writer for what each failed call leaves behind, the daemon for privileges, sockets, process numbers and bounds |
| Mutations | the author's 65 and 45 new ones: 110 of 110 red ([MUTATIONS.md](MUTATIONS.md)) |
| Hostile senders | `tools/fuzz_senders.py`: messages built from the grammar and then broken, against a second reading of the RFCs in Python; two runs of 15 minutes, 1,571,479 datagrams became the entries the RFCs ask for |
| Damaged files | `tools/fuzz_damage.py`: bytes, sectors, blocks and files damaged, moved or cut, against a second reader; zlogd then goes on with the log. Two runs of 20 minutes: 57,252 damaged logs, 3,603,235 undamaged entries read from them and kept |
| Full disk | the same tool on a small tmpfs, filled and freed at random: what zlogd says it lost is exactly what is missing. Two runs of 15 minutes: full 4,821 times, 717,076 sent, 577,302 there, 139,774 reported lost |
| As root | `tools/root_test.py`, 19 checks: directories it must refuse, root given up, and units when process numbers are used again |
| Programs | `tools/live_test.py`, 41 checks; `tools/vm_test.py`, 6 power cuts, nothing synced was lost |

The fuzzers ran against ReleaseSafe programs.

## What was fixed

Each has a test that failed before. Where the old code could not compile the test, putting the old
rule back as a mutation shows it.

- JSON output escapes control and reordering characters as text output does.
- A piece of a long line keeps the severity of its line and is not searched for one of its own.
- A socket has its mode from the start; nothing is done to its path afterwards.
- A unit's name goes when its process ends, and stays while another connection for it is open.
- A claimed pid has at most 32 bytes. An address after the timestamp has at most eight groups.
- A log whose numbers are used up refuses entries instead of ending the program.
- `vectors/senders` was missing from the repository, so its tests could not be built from a clone.

## What was not checked

- Zigix, aarch64, macOS, Linux without `pidfd_open` (before 5.3), and file systems other than ext4 and tmpfs.
- Drives that lie about `fsync`.
- Text output leaves invisible characters that neither reorder nor control anything, such as U+00AD.
- Several weeks of running.
